import CoreLocation
import SwiftData
import XCTest
@testable import Moves

/// Replays the same days with the rules of 14 September 2026 and with the current ones.
///
/// The result is kept in `Documentation/SeptemberComparison.md`. When a rule change alters it, the
/// test writes the new version and fails once: read the diff, then commit it with the change.
/// Raw fix exports placed in `LocalDays` (ignored by git) are compared the same way, in
/// `LocalDays/Report.md`.
@MainActor
final class SeptemberComparisonTests: XCTestCase {
    private static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    func testDifferencesToSeptemberAreTheKnownOnes() async throws {
        let file = Self.root.appending(path: "Documentation/SeptemberComparison.md")
        guard FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path) else {
            throw XCTSkip("The project folder is not reachable from this device")
        }
        var summary = ["| Day | What happened | September | Now |", "| --- | --- | --- | --- |"]
        var details: [String] = []
        for day in ComparisonDay.all {
            let september = day.september()
            let now = try await day.current()
            let actual = day.actual ?? []
            summary.append("| \(day.name) | \(Self.count(actual)) | \(Self.verdict(september, actual)) | \(Self.verdict(now, actual)) |")
            details += ["### \(day.name)", "", "```", "What happened"] + Self.lines(actual, from: day.start)
                + ["September"] + Self.lines(september, from: day.start) + ["Now"] + Self.lines(now, from: day.start) + ["```", ""]
        }
        var routes = ["| Trip | Points | Way taken | September | Now |", "| --- | --- | --- | --- | --- |"]
        for trip in ComparisonRoute.all {
            let september = await trip.september()
            let now = await trip.current()
            routes.append("| \(trip.name) | \(trip.points.count) | \(Int(trip.length.rounded())) m | \(trip.describe(september)) | \(trip.describe(now)) |")
        }
        var lines = [
            "# Comparison with September 2026", "",
            "Written by `SeptemberComparisonTests`; do not edit. September means the rules of commit `6d7b73cd`, in",
            "force on 14 September 2026 and kept in `MovesTests/SeptemberReference.swift`. All days are invented.", "",
            "## Trips", "",
            "A trip is right when its mode matches and it starts and ends within 10 minutes of the real one.", "",
        ]
        lines += summary
        lines += ["", "## Routes", "",
                  "Trips on an invented street grid. *Off by* is the farthest that any part of the way taken lies from the drawn line.", ""]
        lines += routes
        lines += ["", "## Days in detail", "", "Times are hours and minutes since the start of the day's recording.", ""]
        lines += details
        let report = lines.joined(separator: "\n")

        let known = try? String(contentsOf: file, encoding: .utf8)
        if known != report {
            try report.write(to: file, atomically: true, encoding: .utf8)
            XCTFail("The comparison with September changed. Review and commit Documentation/SeptemberComparison.md.")
        }
    }

    func testRecordedDaysAgainstSeptember() async throws {
        let folder = Self.root.appending(path: "LocalDays")
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "csv" }.sorted { $0.path < $1.path }
        guard !files.isEmpty else { throw XCTSkip("No raw fix exports in LocalDays") }
        var report = ["# Recorded days", ""]
        for file in files {
            // Replayed as a whole: the first trip of a day starts at a visit of the evening before.
            let days = ComparisonDay(rawFixes: try String(contentsOf: file, encoding: .utf8), name: file.lastPathComponent)
            func byDay(_ trips: [ComparisonDay.Trip]) -> [String: [ComparisonDay.Trip]] {
                Dictionary(grouping: trips) { DayTimeline.makeDayKey(for: $0.start) }
            }
            let september = byDay(days.september())
            let now = byDay(try await days.current())
            report += ["## \(days.name)", "", "\(days.fixes.count) fixes, \(days.visits.count) visits", ""]
            for key in Set(days.fixes.map { DayTimeline.makeDayKey(for: $0.timestamp) }).union(september.keys).union(now.keys).sorted() {
                report += ["### \(key)", "", "```", "September"] + Self.lines(september[key] ?? [], from: nil)
                    + ["Now"] + Self.lines(now[key] ?? [], from: nil) + ["```", ""]
            }
        }
        try report.joined(separator: "\n").write(to: folder.appending(path: "Report.md"), atomically: true, encoding: .utf8)
    }

    private static func count(_ trips: [ComparisonDay.Trip]) -> String {
        trips.count == 1 ? "1 trip" : "\(trips.count) trips"
    }

    private static func verdict(_ trips: [ComparisonDay.Trip], _ actual: [ComparisonDay.Trip]) -> String {
        let right = actual.filter { real in trips.contains { $0.matches(real) } }.count
        let extra = trips.filter { trip in !actual.contains { trip.matches($0) } }.count
        return "\(right) right" + (extra > 0 ? ", \(extra) wrong" : "") + (right < actual.count ? ", \(actual.count - right) missed" : "")
    }

    private static func lines(_ trips: [ComparisonDay.Trip], from start: Date?) -> [String] {
        guard !trips.isEmpty else { return ["  no trips"] }
        func time(_ date: Date) -> String {
            guard let start else { return date.formatted(.dateTime.hour().minute()) }
            let minutes = Int((date.timeIntervalSince(start) / 60).rounded())
            return String(format: "%d:%02d", minutes / 60, minutes % 60)
        }
        return trips.map { trip in
            "  \(time(trip.start))–\(time(trip.end)) \(trip.mode.rawValue)"
                + (trip.distance.map { String(format: ", %.1f km", $0 / 1_000) } ?? "")
        }
    }
}

/// Everything a phone could observe on one day.
struct ComparisonDay {
    struct Trip {
        let start: Date
        let end: Date
        let mode: TransportMode
        var distance: CLLocationDistance?

        func matches(_ other: Trip) -> Bool {
            mode == other.mode && abs(start.timeIntervalSince(other.start)) <= 600 && abs(end.timeIntervalSince(other.end)) <= 600
        }
    }

    var name: String
    var start: Date
    var visits: [SeptemberReference.Visit] = []
    var fixes: [CLLocation] = []
    var motion: [MotionActivityInterval] = []
    var actual: [Trip]?

    /// iOS reported a visit also as a fix at its arrival, then as now.
    private var visitFixes: [CLLocation] {
        visits.map {
            CLLocation(coordinate: $0.coordinate, altitude: 0, horizontalAccuracy: max($0.accuracy, 20),
                       verticalAccuracy: -1, course: -1, speed: -1, timestamp: $0.arrival)
        }
    }

    func september() -> [Trip] {
        SeptemberReference.trips(visits: visits, fixes: (fixes + visitFixes).sorted { $0.timestamp < $1.timestamp }, motion: motion)
            .map { Trip(start: $0.start, end: $0.end, mode: $0.mode, distance: $0.distance) }
    }

    /// Feeds the day to the app's own pipeline in the order iOS would deliver it.
    @MainActor
    func current() async throws -> [Trip] {
        let context = ModelContext(try MovesTimelineStore.makeApplicationContainer(isStoredInMemoryOnly: true))
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let assembler = DefaultTimelineAssembler(
            repository: repository, motionClassifier: RecordedMotion(motion: motion),
            placeNameResolver: NoPlaceNames(), automaticallyFillsVisitGaps: { true }
        )
        var pending = fixes.sorted { $0.timestamp < $1.timestamp }[...]
        func deliverFixes(until date: Date) throws {
            let due = pending.prefix { $0.timestamp <= date }
            pending = pending.dropFirst(due.count)
            if !due.isEmpty { _ = try repository.appendSamples(from: Array(due), source: .significantChange) }
        }
        for (visit, fix) in zip(visits, visitFixes) {
            try deliverFixes(until: visit.arrival)
            _ = try repository.appendSamples(from: [fix], source: .visit)
            await assembler.ingestVisit(ReplayedVisit(visit))
        }
        try deliverFixes(until: .distantFuture)
        for key in Set((fixes + visitFixes).map { DayTimeline.makeDayKey(for: $0.timestamp) }).sorted() {
            _ = await assembler.fillVisitGaps(onDayWithKey: key)
        }

        let moves = try context.fetch(FetchDescriptor<MoveSegment>())
        let walks = MotionOnlyWalks.candidates(from: motion, excluding: moves.map(MotionOnlyWalks.explainedTime))
            .filter(MotionOnlyWalks.isWorthShowing)
        return (moves.map { Trip(start: $0.startDate, end: $0.endDate, mode: $0.transportMode, distance: $0.distanceMeters) }
            + walks.map { Trip(start: $0.start, end: $0.end, mode: $0.mode, distance: $0.distanceMeters) })
            .sorted { $0.start < $1.start }
    }
}

private struct RecordedMotion: MotionClassifier {
    let motion: [MotionActivityInterval]

    func activityIntervals(from start: Date, to end: Date) async -> [MotionActivityInterval] {
        motion.filter { $0.endDate > start && $0.startDate < end }
    }
    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode {
        TransportEvidenceResolver.resolve(motion: motion, locations: locations, start: start, end: end).mode
    }
    func stepCount(start: Date, end: Date) async -> Int? { nil }
}

private struct NoPlaceNames: PlaceNameResolver {
    func resolveName(for coordinate: CLLocationCoordinate2D) async -> String? { nil }
}

private final class ReplayedVisit: CLVisit {
    private let visit: SeptemberReference.Visit

    init(_ visit: SeptemberReference.Visit) {
        self.visit = visit
        super.init()
    }

    override var coordinate: CLLocationCoordinate2D { visit.coordinate }
    override var horizontalAccuracy: CLLocationAccuracy { visit.accuracy }
    override var arrivalDate: Date { visit.arrival }
    override var departureDate: Date { visit.departure ?? .distantFuture }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - Invented days

extension ComparisonDay {
    private static let origin = CLLocationCoordinate2D(latitude: 52, longitude: 13)
    private static let morning = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000)).addingTimeInterval(7 * 3_600)

    static func coordinate(east: Double, north: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: origin.latitude + north / 111_320,
                               longitude: origin.longitude + east / (111_320 * cos(origin.latitude * .pi / 180)))
    }

    /// Builds a day from what the person did. Positions are kilometres east of home.
    private struct Script {
        var day: ComparisonDay
        private var minute = 0.0
        private var place = 0.0

        init(_ name: String) {
            day = ComparisonDay(name: name, start: ComparisonDay.morning, actual: [])
        }

        private func date(_ minute: Double) -> Date { day.start.addingTimeInterval(minute * 60) }

        private mutating func fix(_ kilometre: Double, at minute: Double, speed: Double) {
            // A few metres of scatter, the same in every run.
            let scatter = Double((day.fixes.count * 37) % 21) - 10
            day.fixes.append(CLLocation(
                coordinate: ComparisonDay.coordinate(east: kilometre * 1_000 + scatter, north: scatter), altitude: 0,
                horizontalAccuracy: 15, verticalAccuracy: 10, course: -1, speed: speed, timestamp: date(minute)
            ))
        }

        mutating func stay(_ minutes: Double, reported: Bool = true, knownDeparture: Bool = true, motion: Bool = true) {
            if reported {
                day.visits.append(.init(arrival: date(minute), departure: knownDeparture ? date(minute + minutes) : nil,
                                        coordinate: ComparisonDay.coordinate(east: place * 1_000, north: 0)))
            }
            if motion { move(.stationary, minutes) }
            fix(place, at: minute + 1, speed: 0)
            fix(place, at: minute + minutes - 6, speed: 0)
            minute += minutes
        }

        /// - Parameter every: Minutes between fixes, or `nil` for none.
        mutating func travel(
            _ mode: TransportMode, to kilometre: Double, _ minutes: Double, every: Double? = 3,
            motion: Bool = true, reportsSpeed: Bool = true, continuesTrip: Bool = false
        ) {
            let speed = abs(kilometre - place) * 1_000 / (minutes * 60)
            if motion { move(mode, minutes) }
            if let every {
                for passed in stride(from: every, to: minutes, by: every) {
                    fix(place + (kilometre - place) * passed / minutes, at: minute + passed, speed: reportsSpeed ? speed : -1)
                }
            }
            var actual = day.actual ?? []
            let start = continuesTrip ? actual.popLast()?.start : nil
            actual.append(Trip(start: start ?? date(minute), end: date(minute + minutes), mode: mode, distance: nil))
            day.actual = actual
            minute += minutes
            place = kilometre
        }

        /// Core Motion repeats itself every few minutes. It never reports trains; it calls them automotive.
        private mutating func move(_ mode: TransportMode, _ minutes: Double) {
            for passed in stride(from: 0, to: minutes, by: 5) {
                day.motion.append(MotionActivityInterval(
                    startDate: date(minute + passed), endDate: date(minute + min(passed + 5, minutes)),
                    mode: mode == .train || mode == .plane ? .automotive : mode, confidence: 3
                ))
            }
        }

        mutating func passBy() { fix(place, at: minute, speed: 1) }

        mutating func pause(_ minutes: Double) {
            move(.stationary, minutes)
            fix(place, at: minute + minutes, speed: 0)
            minute += minutes
        }
    }

    private static func day(_ name: String, _ build: (inout Script) -> Void) -> ComparisonDay {
        var script = Script(name)
        build(&script)
        return script.day
    }

    static let all: [ComparisonDay] = [
        day("Drive to work and back") {
            $0.stay(60); $0.travel(.automotive, to: 15, 25); $0.stay(480); $0.travel(.automotive, to: 0, 25); $0.stay(120)
        },
        day("The same without visits from iOS") {
            $0.stay(60, reported: false); $0.travel(.automotive, to: 15, 25); $0.stay(480, reported: false)
            $0.travel(.automotive, to: 0, 25); $0.stay(120, reported: false)
        },
        day("The same with one visit missing") {
            $0.stay(60); $0.travel(.automotive, to: 15, 25); $0.stay(480, reported: false)
            $0.travel(.automotive, to: 0, 25); $0.stay(120)
        },
        day("Departure not reported") {
            $0.stay(60, knownDeparture: false); $0.travel(.cycling, to: 5, 20); $0.stay(120)
        },
        day("Visits but no fixes on the way") {
            $0.stay(60); $0.travel(.cycling, to: 5, 20, every: nil); $0.stay(120)
        },
        day("Walk to the car, then drive") {
            $0.stay(60); $0.travel(.walking, to: 0.8, 10, every: 2); $0.travel(.automotive, to: 20.8, 25); $0.stay(120)
        },
        day("The same with a fix at the car") {
            $0.stay(60); $0.travel(.walking, to: 0.8, 10, every: 2); $0.passBy()
            $0.travel(.automotive, to: 20.8, 25); $0.stay(120)
        },
        day("Drive with a three minute stop") {
            $0.stay(60); $0.travel(.automotive, to: 8, 12); $0.pause(3)
            $0.travel(.automotive, to: 18, 15, continuesTrip: true); $0.stay(120)
        },
        day("Drive with a 20 minute stop iOS did not report") {
            $0.stay(60); $0.travel(.automotive, to: 8, 12); $0.stay(20, reported: false)
            $0.travel(.automotive, to: 18, 15); $0.stay(120)
        },
        day("Motorway drive") {
            $0.stay(60); $0.travel(.automotive, to: 80, 45); $0.stay(120)
        },
        day("Train ride, tracks not checked") {
            $0.stay(60); $0.travel(.train, to: 80, 45); $0.stay(120)
        },
        day("Walk from home and back") {
            $0.stay(60); $0.travel(.walking, to: 1.5, 20, every: 4)
            $0.travel(.walking, to: 0, 20, every: 4, continuesTrip: true); $0.stay(120)
        },
        day("Walk that only motion noticed") {
            $0.stay(60, reported: false); $0.travel(.walking, to: 0.6, 8, every: nil)
            $0.travel(.walking, to: 0, 8, every: nil, continuesTrip: true); $0.stay(120, reported: false)
        },
        day("Drive without motion history") {
            $0.stay(60, motion: false); $0.travel(.automotive, to: 15, 25, motion: false); $0.stay(120, motion: false)
        },
        day("Flight") {
            $0.stay(60); $0.travel(.plane, to: 1_400, 130, every: nil); $0.stay(120)
        },
    ]

    /// The days of a "Raw Location Fixes" export. It holds the arrival of a visit but not its
    /// departure, so both versions have to infer that. Only the device with most fixes is used.
    init(rawFixes csv: String, name: String) {
        self.init(name: name, start: .distantPast)
        let rows = csv.components(separatedBy: .newlines).dropFirst().filter { !$0.isEmpty }.map { line in
            line.dropFirst().dropLast().components(separatedBy: "\",\"")
        }.filter { $0.count >= 13 }
        let devices = Dictionary(grouping: rows.filter { $0[10] == "location" }, by: { $0[8] })
        guard let device = devices.max(by: { ($0.value.count, $0.key) < ($1.value.count, $1.key) }) else { return }

        for row in device.value {
            guard let seconds = Double(row[1]), let latitude = Double(row[2]), let longitude = Double(row[3]) else { continue }
            let date = Date(timeIntervalSince1970: seconds)
            let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            if row[7] == LocationSampleSource.visit.rawValue {
                visits.append(.init(arrival: date, departure: nil, coordinate: coordinate, accuracy: Double(row[5]) ?? 20))
            } else {
                fixes.append(CLLocation(
                    coordinate: coordinate, altitude: Double(row[4]) ?? 0, horizontalAccuracy: Double(row[5]) ?? -1,
                    verticalAccuracy: -1, course: -1, speed: Double(row[6]) ?? -1, timestamp: date
                ))
            }
        }
        visits.sort { $0.arrival < $1.arrival }

        let updates = rows.filter { $0[8] == device.key && $0[10] == "motion" }.compactMap { row in
            Double(row[1]).map { (date: Date(timeIntervalSince1970: $0), activities: row[11], confidence: row[12]) }
        }.sorted { $0.date < $1.date }
        let moving: [(String, TransportMode)] = [
            ("automotive", .automotive), ("cycling", .cycling), ("running", .running), ("walking", .walking), ("stationary", .stationary),
        ]
        motion = zip(updates, updates.dropFirst()).map { update, next in
            MotionActivityInterval(
                startDate: update.date, endDate: next.date,
                mode: moving.first { update.activities.contains($0.0) }?.1 ?? .unknown,
                confidence: update.confidence == "high" ? 3 : update.confidence == "medium" ? 2 : 1
            )
        }
    }
}

// MARK: - Invented streets

/// A trip on a grid of streets 100 m apart. Corners are given in blocks.
struct ComparisonRoute {
    private typealias Point = SIMD2<Double>

    let name: String
    let mode: TransportMode
    let corners: [(Double, Double)]
    /// Metres between two recorded points; the phone does not wait for corners.
    let spacing: Double
    /// The request the map refuses, counted from one.
    var refused: Int?

    private static func coordinate(_ point: Point) -> CLLocationCoordinate2D {
        ComparisonDay.coordinate(east: point.x, north: point.y)
    }

    /// The way taken, every ten metres.
    private var steps: [Point] {
        let points = corners.map { Point($0.0, $0.1) * 100 }
        var steps = [points[0]]
        for (from, to) in zip(points, points.dropFirst()) {
            let count = Int((max(abs(to.x - from.x), abs(to.y - from.y)) / 10).rounded())
            for step in 1...count { steps.append(from + (to - from) * (Double(step) / Double(count))) }
        }
        return steps
    }

    private var way: [CLLocationCoordinate2D] { steps.map(Self.coordinate) }
    var length: CLLocationDistance { SeptemberReference.length(of: way) }

    var points: [CLLocationCoordinate2D] {
        let way = way
        var indices = Array(stride(from: 0, to: way.count - 1, by: Int(spacing / 10)))
        if (way.count - 1 - (indices.last ?? 0)) * 10 < 50, indices.count > 1 { indices.removeLast() }
        return (indices + [way.count - 1]).map { way[$0] }
    }

    func september() async -> [CLLocationCoordinate2D] {
        let map = StreetMap(refused: refused)
        return await SeptemberReference.route(through: points, transportMode: mode) { await map.directions(from: $0, to: $1) }
    }

    func current() async -> [CLLocationCoordinate2D] {
        let map = StreetMap(refused: refused)
        return await RecordedPathRouting.route(through: points, transportMode: mode) { await map.directions(from: $0, to: $1) }
            .coordinates
    }

    func describe(_ route: [CLLocationCoordinate2D]) -> String {
        let miss = way.map { RouteMatchPlausibility.minimumDistance(from: $0, to: route) }.max() ?? 0
        return "\(Int(SeptemberReference.length(of: route).rounded())) m, off by \(Int(miss.rounded())) m"
    }

    private actor StreetMap {
        private var requests = 0
        private let refused: Int?

        init(refused: Int?) { self.refused = refused }

        /// Like a real map: the three shortest ways along the streets, without knowing which was taken.
        func directions(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> [[CLLocationCoordinate2D]]? {
            requests += 1
            if requests == refused { return nil }
            let from = Self.point(start), to = Self.point(end)
            if from.x == to.x && from.x.truncatingRemainder(dividingBy: 100) == 0
                || from.y == to.y && from.y.truncatingRemainder(dividingBy: 100) == 0 {
                return [[start, end]]
            }
            var ways: [[Point]] = []
            for first in Self.corners(around: from) {
                for last in Self.corners(around: to) {
                    ways.append([from, first, Point(first.x, last.y), last, to])
                    ways.append([from, first, Point(last.x, first.y), last, to])
                }
            }
            return ways.sorted { Self.length($0) < Self.length($1) }.prefix(3).map { $0.map(ComparisonRoute.coordinate) }
        }

        private static func point(_ coordinate: CLLocationCoordinate2D) -> Point {
            let home = ComparisonDay.coordinate(east: 0, north: 0)
            let unit = ComparisonDay.coordinate(east: 1, north: 1)
            return Point(((coordinate.longitude - home.longitude) / (unit.longitude - home.longitude)).rounded(),
                         ((coordinate.latitude - home.latitude) / (unit.latitude - home.latitude)).rounded())
        }

        /// The ends of the block a point lies on.
        private static func corners(around point: Point) -> Set<Point> {
            let low = (point / 100).rounded(.down) * 100, high = (point / 100).rounded(.up) * 100
            return [low, high]
        }

        private static func length(_ way: [Point]) -> Double {
            zip(way, way.dropFirst()).reduce(0) { $0 + abs($1.1.x - $1.0.x) + abs($1.1.y - $1.0.y) }
        }
    }

    private static let roundWalk: [(Double, Double)] = [
        (0, 0), (3, 0), (3, 4), (6, 4), (6, 8), (2, 8), (2, 11), (-3, 11), (-3, 7), (-6, 7), (-6, 2), (-2, 2), (-2, 0), (0, 0),
    ]
    private static let staircase: [(Double, Double)] = (0...24).map { (corner: Int) -> (Double, Double) in
        let east = (corner + 1) / 2, north = corner / 2
        return (Double(east * 4), Double(north * 4))
    }
    private static let detour: [(Double, Double)] = [(0, 0), (10, 0), (10, 10), (20, 10), (20, 0), (30, 0)]

    static let all: [ComparisonRoute] = [
        .init(name: "Walk with one corner, only start and end", mode: .walking, corners: [(0, 0), (6, 0), (6, 5)], spacing: 1_100),
        .init(name: "Round walk, a point every 250 m", mode: .walking, corners: roundWalk, spacing: 250),
        .init(name: "Round walk, a point every 700 m", mode: .walking, corners: roundWalk, spacing: 700),
        .init(name: "Round walk, map refuses the fourth request", mode: .walking, corners: roundWalk, spacing: 250, refused: 4),
        .init(name: "Bicycle ride with a detour, a point every 450 m", mode: .cycling, corners: detour, spacing: 450),
        .init(name: "Drive across town, a point every 500 m", mode: .automotive, corners: staircase, spacing: 500),
        .init(name: "Drive across town, map refuses the fourth request", mode: .automotive, corners: staircase, spacing: 500, refused: 4),
    ]
}
