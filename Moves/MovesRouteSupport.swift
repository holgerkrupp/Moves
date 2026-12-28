//
//  MovesRouteSupport.swift
//  Raul
//
//  Shared route rendering helpers used by timeline and detail views.
//

import Foundation
import Observation
import SwiftUI
import MapKit
import SwiftData
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// LocationChange.swift is intentionally iOS-only in the target's build phase.
// Keep the routing contract available to the macOS route-cache maintenance code.
#if os(macOS)
@MainActor
protocol InferredMoveRouteMatchingScheduler: AnyObject {
    func scheduleRouteMatching(for move: MoveSegment)
    func scheduleRouteMatching(for request: InferredMoveRouteMatchRequest)
    func schedulePendingRouteMatches(limit: Int)
}

extension InferredMoveRouteMatchingScheduler {
    func scheduleRouteMatching(for request: InferredMoveRouteMatchRequest) {}
}
#endif

extension ProcessInfo {
    var isRunningUnitTests: Bool {
        environment["XCTestConfigurationFilePath"] != nil
    }
}

enum MovesPalette {
    #if canImport(UIKit)
    static let backgroundTop = Color(uiColor: .systemGroupedBackground)
    static let backgroundBottom = Color(uiColor: .secondarySystemGroupedBackground)
    static let card = Color(uiColor: .secondarySystemBackground)
    static let border = Color(uiColor: .separator).opacity(0.45)
    static let rail = Color(uiColor: .separator).opacity(0.75)
    static let textFieldBackground = Color(uiColor: .tertiarySystemBackground)
    static let frostedFill = Color(uiColor: .tertiarySystemFill)
    #else
    static let backgroundTop = Color(nsColor: .windowBackgroundColor)
    static let backgroundBottom = Color(nsColor: .underPageBackgroundColor)
    static let card = Color(nsColor: .controlBackgroundColor)
    static let border = Color(nsColor: .separatorColor).opacity(0.45)
    static let rail = Color(nsColor: .separatorColor).opacity(0.75)
    static let textFieldBackground = Color(nsColor: .textBackgroundColor)
    static let frostedFill = Color(nsColor: .controlBackgroundColor)
    #endif
    static let place = Color("MovesPlace")
    static let move = Color("MovesMove")
    static let start = Color("MovesStart")
    static let routeTracking = Color("MovesRouteTracking")
    #if canImport(UIKit)
    static let healthRoute = Color(uiColor: .systemPink)
    #else
    static let healthRoute = Color(nsColor: .systemPink)
    #endif

    /// The one color for a move, on every map and list, however it was recorded.
    static func transport(_ mode: TransportMode) -> Color {
        Color(transportColorAssetName(for: mode))
    }

    static func transportColorAssetName(for mode: TransportMode) -> String {
        switch mode {
        case .walking, .running:
            return "MovesTransportWalking"
        case .swimming:
            return "MovesTransportBoat"
        case .cycling:
            return "MovesTransportCycling"
        case .automotive:
            return "MovesTransportAutomotive"
        case .motorcycle:
            return "MovesTransportAutomotive"
        case .train:
            return "MovesTransportTrain"
        case .plane:
            return "MovesTransportPlane"
        case .boat:
            return "MovesTransportBoat"
        case .stationary, .unknown:
            return "MovesMove"
        }
    }
}

extension StrokeStyle {
    /// For parts of a route whose course is unknown.
    static let estimatedDash: [CGFloat] = [5, 10]

    /// Map lines need round joins. The default mitred ones grow long spikes where
    /// a route turns back within a few points of screen space.
    static func mapRoute(_ width: CGFloat, dash: [CGFloat] = []) -> StrokeStyle {
        StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash)
    }
}

enum DurationFormatter {
    private static let unitsStyle = Duration.UnitsFormatStyle(
        allowedUnits: [.hours, .minutes],
        width: .abbreviated,
        maximumUnitCount: 2,
        fractionalPart: .hide(rounded: .towardZero)
    )

    private static let extendedUnitsStyle = Duration.UnitsFormatStyle(
        allowedUnits: [.days, .hours, .minutes],
        width: .abbreviated,
        maximumUnitCount: 2,
        fractionalPart: .hide(rounded: .toNearestOrAwayFromZero)
    )

    private static let wideUnitsStyle = Duration.UnitsFormatStyle(
        allowedUnits: [.days, .hours, .minutes],
        width: .wide,
        maximumUnitCount: 2,
        fractionalPart: .hide(rounded: .towardZero)
    )

    static func text(
        for duration: TimeInterval,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        Duration.seconds(max(duration, 0))
            .formatted(unitsStyle.locale(locale))
    }

    static func showsNonzeroMinutes(for duration: TimeInterval) -> Bool {
        max(duration, 0) >= 60
    }

    static func extendedText(
        for duration: TimeInterval,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        Duration.seconds(max(duration, 0))
            .formatted(extendedUnitsStyle.locale(locale))
    }

    static func wideText(
        for duration: TimeInterval,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        Duration.seconds(max(duration, 0))
            .formatted(wideUnitsStyle.locale(locale))
    }
}

enum MovesMeasurementFormatter {
    static func distance(
        meters: Double,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        Measurement(value: max(meters, 0), unit: UnitLength.meters)
            .formatted(
                .measurement(width: .abbreviated, usage: .road)
                    .locale(locale)
            )
    }

    static func accuracy(
        meters: Double,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        Measurement(value: max(meters, 0), unit: UnitLength.meters)
            .formatted(
                .measurement(
                    width: .abbreviated,
                    numberFormatStyle: .number.precision(.fractionLength(1))
                )
                .locale(locale)
            )
    }

    static func speed(
        kilometersPerHour: Double,
        locale: Locale = .autoupdatingCurrent
    ) -> String {
        Measurement(value: max(kilometersPerHour, 0), unit: UnitSpeed.kilometersPerHour)
            .formatted(
                .measurement(
                    width: .abbreviated,
                    numberFormatStyle: .number.precision(.fractionLength(1))
                )
                .locale(locale)
            )
    }
}

struct LiveRouteTrackingSnapshot: Sendable {
    let startDate: Date
    let latestDate: Date
    let sampleCount: Int
    let distanceMeters: CLLocationDistance
    let coordinates: [CLLocationCoordinate2D]
    let coordinateSegments: [[CLLocationCoordinate2D]]

    /// Keep row and map selection identity stable while a recording grows.
    var id: String { String(startDate.timeIntervalSinceReferenceDate) }

    var revision: String {
        [
            Int(startDate.timeIntervalSince1970.rounded()),
            Int(latestDate.timeIntervalSince1970.rounded()),
            sampleCount,
            Int(distanceMeters.rounded())
        ]
        .map(String.init)
        .joined(separator: "|")
    }

    var duration: TimeInterval {
        max(latestDate.timeIntervalSince(startDate), 0)
    }
}

/// Finds the parts of a drawn route that are only a straight line between two recorded points.
enum EstimatedRouteSections {
    static let minimumLength: CLLocationDistance = 250

    /// Index of the first point of each estimated hop. A section that follows the map has points
    /// of its own between the recorded ones, so its hops do not qualify.
    static func hops(
        in route: [CLLocationCoordinate2D], recorded: [CLLocationCoordinate2D]
    ) -> [Int] {
        guard route.count > 1, recorded.count > 1 else { return [] }
        func isRecorded(_ coordinate: CLLocationCoordinate2D) -> Bool {
            recorded.contains {
                abs($0.latitude - coordinate.latitude) < 0.0002
                    && RouteCoordinateOps.distanceMeters(from: $0, to: coordinate) <= 10
            }
        }
        return (0..<(route.count - 1)).filter {
            RouteCoordinateOps.distanceMeters(from: route[$0], to: route[$0 + 1]) >= minimumLength
                && isRecorded(route[$0]) && isRecorded(route[$0 + 1])
        }
    }
}

struct RenderedRoute: Identifiable, Sendable {
    let id: String
    let coordinates: [CLLocationCoordinate2D]
    let usesHighAccuracyRouteTracking: Bool
    let usesHealthWorkoutRoute: Bool
    let transportMode: TransportMode
    let coordinateSegments: [[CLLocationCoordinate2D]]
    let inferredCoordinateSegments: [[CLLocationCoordinate2D]]
    /// Straight lines across parts without a recorded or matched course, drawn dashed.
    let estimatedCoordinateSegments: [[CLLocationCoordinate2D]]
    /// Indices into `coordinates`, see `EstimatedRouteSections`.
    let estimatedHops: [Int]

    init(
        id: String,
        coordinates: [CLLocationCoordinate2D],
        usesHighAccuracyRouteTracking: Bool,
        usesHealthWorkoutRoute: Bool,
        transportMode: TransportMode,
        estimatedHops: [Int] = []
    ) {
        self.id = id
        var valid = RouteCoordinateOps.validCoordinates(coordinates)
        // A flight seen only near its ends is drawn as an arc over its shadow.
        if transportMode == .plane, !usesHighAccuracyRouteTracking, !usesHealthWorkoutRoute,
           PlaneRouteGeometry.lacksRecordedTrack(valid) {
            valid = PlaneRouteGeometry.arcCoordinates(from: valid)
        }
        self.coordinates = valid
        self.usesHighAccuracyRouteTracking = usesHighAccuracyRouteTracking
        self.usesHealthWorkoutRoute = usesHealthWorkoutRoute
        self.transportMode = transportMode
        // Flights have their own arc and shadow.
        let hops = transportMode == .plane || valid.count != coordinates.count
            ? [] : estimatedHops.filter { valid.indices.contains($0) && valid.indices.contains($0 + 1) }.sorted()
        self.estimatedHops = hops
        estimatedCoordinateSegments = hops.flatMap { RouteCoordinateOps.mapPolylineSegments(Array(valid[$0...($0 + 1)])) }
        var start = 0
        var solid: [[CLLocationCoordinate2D]] = []
        for hop in hops + [valid.count - 1] {
            if hop > start { solid += RouteCoordinateOps.mapPolylineSegments(Array(valid[start...hop])) }
            start = hop + 1
        }
        coordinateSegments = solid

        // Plane connectors are presentation-only, never stored as sample points.
        if transportMode == .plane, let start = valid.first, let end = valid.last {
            inferredCoordinateSegments = FlightRenderedGeometry.build(
                fragments: [FlightRouteFragment(coordinates: valid)],
                startCoordinate: start,
                endCoordinate: end
            ).inferredSegments
        } else {
            inferredCoordinateSegments = []
        }
    }

    var shadowCoordinates: [CLLocationCoordinate2D] {
        guard transportMode == .plane,
              !usesHighAccuracyRouteTracking,
              let start = coordinates.first,
              let end = coordinates.last,
              !RouteCoordinateOps.crossesAntimeridian(from: start, to: end) else {
            return []
        }
        return [start, end]
    }

    var tint: Color {
        MovesPalette.transport(transportMode)
    }

    var shadowTint: Color {
        tint.opacity(0.32)
    }

    var lineWidth: CGFloat {
        if usesHighAccuracyRouteTracking {
            return 5
        }

        switch transportMode {
        case .plane:
            return 4.5
        case .train:
            return 4.25
        default:
            return 4
        }
    }

    var shadowLineWidth: CGFloat {
        transportMode == .plane ? 2.5 : 0
    }
}

struct TrackSplitReferencePoint {
    let coordinate: CLLocationCoordinate2D
    let timestamp: Date
}

struct TrackSplitPlan {
    let coordinate: CLLocationCoordinate2D
    let timestamp: Date
    let leadingCoordinates: [CLLocationCoordinate2D]
    let trailingCoordinates: [CLLocationCoordinate2D]
}

/// Builds a stable split from a point on the displayed route. Sample timestamps are
/// projected onto that route so the split time can be interpolated between the two
/// recorded points surrounding the user's selection.
enum TrackSplitPlanner {
    static func makePlan(
        routeCoordinates: [CLLocationCoordinate2D],
        splitSegmentIndex: Int,
        segmentFraction: Double,
        referencePoints: [TrackSplitReferencePoint],
        startDate: Date,
        endDate: Date
    ) -> TrackSplitPlan? {
        guard routeCoordinates.count > 1,
              routeCoordinates.indices.contains(splitSegmentIndex),
              routeCoordinates.indices.contains(splitSegmentIndex + 1),
              startDate < endDate else {
            return nil
        }

        let fraction = min(max(segmentFraction, 0), 1)
        let cumulativeDistances = cumulativeDistances(for: routeCoordinates)
        guard let totalDistance = cumulativeDistances.last, totalDistance > 0 else { return nil }

        let segmentDistance = cumulativeDistances[splitSegmentIndex + 1]
            - cumulativeDistances[splitSegmentIndex]
        let splitDistance = cumulativeDistances[splitSegmentIndex] + segmentDistance * fraction
        guard splitDistance > 0.5, splitDistance < totalDistance - 0.5 else { return nil }

        let coordinate = interpolatedCoordinate(
            from: routeCoordinates[splitSegmentIndex],
            to: routeCoordinates[splitSegmentIndex + 1],
            fraction: fraction
        )
        var timedProgress: [(distance: CLLocationDistance, timestamp: Date)] = [
            (0, startDate),
            (totalDistance, endDate),
        ]
        timedProgress.append(contentsOf: referencePoints.compactMap { reference in
            guard reference.timestamp >= startDate, reference.timestamp <= endDate else { return nil }
            return (
                projectedDistance(
                    of: reference.coordinate,
                    onto: routeCoordinates,
                    cumulativeDistances: cumulativeDistances
                ),
                reference.timestamp
            )
        })
        timedProgress.sort { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            return lhs.timestamp < rhs.timestamp
        }

        let previous = timedProgress.last(where: { $0.distance <= splitDistance })
            ?? (0, startDate)
        let next = timedProgress.first(where: { $0.distance >= splitDistance })
            ?? (totalDistance, endDate)
        let timestamp: Date
        if next.distance - previous.distance > 0.01 {
            let timeFraction = (splitDistance - previous.distance) / (next.distance - previous.distance)
            timestamp = previous.timestamp.addingTimeInterval(
                next.timestamp.timeIntervalSince(previous.timestamp) * timeFraction
            )
        } else {
            timestamp = previous.timestamp
        }
        let boundedTimestamp = min(max(timestamp, startDate), endDate)
        guard boundedTimestamp > startDate, boundedTimestamp < endDate else { return nil }

        var leading = Array(routeCoordinates[...splitSegmentIndex])
        if !coordinatesAreEqual(leading.last, coordinate) {
            leading.append(coordinate)
        }
        var trailing = [coordinate]
        let remainder = routeCoordinates[(splitSegmentIndex + 1)...]
        if let first = remainder.first, coordinatesAreEqual(first, coordinate) {
            trailing.append(contentsOf: remainder.dropFirst())
        } else {
            trailing.append(contentsOf: remainder)
        }

        guard leading.count > 1, trailing.count > 1 else { return nil }
        return TrackSplitPlan(
            coordinate: coordinate,
            timestamp: boundedTimestamp,
            leadingCoordinates: leading,
            trailingCoordinates: trailing
        )
    }

    private static func cumulativeDistances(
        for coordinates: [CLLocationCoordinate2D]
    ) -> [CLLocationDistance] {
        var result: [CLLocationDistance] = [0]
        result.reserveCapacity(coordinates.count)
        for index in 1..<coordinates.count {
            result.append(
                result[index - 1]
                    + RouteCoordinateOps.distanceMeters(
                        from: coordinates[index - 1],
                        to: coordinates[index]
                    )
            )
        }
        return result
    }

    private static func projectedDistance(
        of coordinate: CLLocationCoordinate2D,
        onto route: [CLLocationCoordinate2D],
        cumulativeDistances: [CLLocationDistance]
    ) -> CLLocationDistance {
        var bestDistance = CLLocationDistance.greatestFiniteMagnitude
        var bestProgress: CLLocationDistance = 0

        for index in 0..<(route.count - 1) {
            let fraction = projectedFraction(
                of: coordinate,
                from: route[index],
                to: route[index + 1]
            )
            let projected = interpolatedCoordinate(
                from: route[index],
                to: route[index + 1],
                fraction: fraction
            )
            let distance = RouteCoordinateOps.distanceMeters(from: coordinate, to: projected)
            if distance < bestDistance {
                bestDistance = distance
                let segmentDistance = cumulativeDistances[index + 1] - cumulativeDistances[index]
                bestProgress = cumulativeDistances[index] + segmentDistance * fraction
            }
        }

        return bestProgress
    }

    private static func projectedFraction(
        of point: CLLocationCoordinate2D,
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) -> Double {
        let latitudeScale = cos(((start.latitude + end.latitude) / 2) * .pi / 180)
        let segmentX = longitudeDelta(from: start.longitude, to: end.longitude) * latitudeScale
        let segmentY = end.latitude - start.latitude
        let pointX = longitudeDelta(from: start.longitude, to: point.longitude) * latitudeScale
        let pointY = point.latitude - start.latitude
        let lengthSquared = segmentX * segmentX + segmentY * segmentY
        guard lengthSquared > 0 else { return 0 }
        return min(max((pointX * segmentX + pointY * segmentY) / lengthSquared, 0), 1)
    }

    private static func interpolatedCoordinate(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        fraction: Double
    ) -> CLLocationCoordinate2D {
        let longitude = start.longitude
            + longitudeDelta(from: start.longitude, to: end.longitude) * fraction
        return CLLocationCoordinate2D(
            latitude: start.latitude + (end.latitude - start.latitude) * fraction,
            longitude: normalizedLongitude(longitude)
        )
    }

    private static func longitudeDelta(
        from start: CLLocationDegrees,
        to end: CLLocationDegrees
    ) -> CLLocationDegrees {
        var delta = end - start
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        return delta
    }

    private static func normalizedLongitude(_ longitude: CLLocationDegrees) -> CLLocationDegrees {
        var normalized = longitude.truncatingRemainder(dividingBy: 360)
        if normalized > 180 { normalized -= 360 }
        if normalized < -180 { normalized += 360 }
        return normalized
    }

    private static func coordinatesAreEqual(
        _ lhs: CLLocationCoordinate2D?,
        _ rhs: CLLocationCoordinate2D
    ) -> Bool {
        guard let lhs else { return false }
        return abs(lhs.latitude - rhs.latitude) < 0.000_000_1
            && abs(lhs.longitude - rhs.longitude) < 0.000_000_1
    }
}

#if os(iOS)
struct LiveRouteTrackingFix: Sendable {
    let date: Date
    let coordinate: CLLocationCoordinate2D
}

@MainActor
@Observable
final class LiveRouteTrackingPresentation {
    nonisolated static let maximumDisplayCoordinates = 600
    private static let maximumDays = 5

    private struct Track {
        var sampleCount = 0
        var distance: CLLocationDistance = 0
        var lastDate: Date?
        var lastCoordinate: CLLocationCoordinate2D?
        var coordinates: [CLLocationCoordinate2D] = []
        var displayCoordinates: [CLLocationCoordinate2D] = []
        var coordinateSegments: [[CLLocationCoordinate2D]] = []
        var pointCount = 0
        var samplingStride = 1

        mutating func record(_ fix: LiveRouteTrackingFix) {
            guard CLLocationCoordinate2DIsValid(fix.coordinate),
                  lastDate.map({ fix.date > $0 }) ?? true else { return }
            lastDate = fix.date
            sampleCount += 1
            if let lastCoordinate {
                let step = RouteCoordinateOps.distanceMeters(from: lastCoordinate, to: fix.coordinate)
                guard step >= 4 else { return }
                distance += step
            }
            lastCoordinate = fix.coordinate
            pointCount += 1
            guard (pointCount - 1).isMultiple(of: samplingStride) else { return }
            if coordinates.count >= LiveRouteTrackingPresentation.maximumDisplayCoordinates - 1 {
                coordinates = coordinates.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
                samplingStride *= 2
                guard (pointCount - 1).isMultiple(of: samplingStride) else { return }
            }
            coordinates.append(fix.coordinate)
        }

        mutating func prepareDisplay() {
            displayCoordinates = coordinates
            if let lastCoordinate, let last = coordinates.last,
               lastCoordinate.latitude != last.latitude || lastCoordinate.longitude != last.longitude {
                displayCoordinates.append(lastCoordinate)
            }
            coordinateSegments = RouteCoordinateOps.mapPolylineSegments(displayCoordinates)
        }
    }

    private(set) var startedAt: Date?
    private var tracks: [String: Track] = [:]

    func begin(at date: Date?) {
        startedAt = date
        tracks.removeAll()
    }

    func record(_ fixes: [LiveRouteTrackingFix]) {
        guard let startedAt else { return }
        var updated = tracks
        var affectedDays: Set<String> = []
        for fix in fixes where fix.date >= startedAt {
            let dayKey = DayTimeline.makeDayKey(for: fix.date)
            updated[dayKey, default: Track()].record(fix)
            affectedDays.insert(dayKey)
        }
        guard !affectedDays.isEmpty else { return }
        for dayKey in affectedDays { updated[dayKey]?.prepareDisplay() }
        if updated.count > Self.maximumDays {
            for key in updated.keys.sorted().dropLast(Self.maximumDays) { updated.removeValue(forKey: key) }
        }
        tracks = updated
    }

    func snapshot(dayKey: String, dayStart: Date, endsAt: Date?, now: Date = .now) -> LiveRouteTrackingSnapshot? {
        guard let startedAt, let endsAt, endsAt > now, dayStart <= now,
              let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart),
              startedAt < dayEnd else { return nil }
        let track = tracks[dayKey]
        let start = max(startedAt, dayStart)
        return LiveRouteTrackingSnapshot(
            startDate: start,
            latestDate: max(track?.lastDate ?? start, start),
            sampleCount: track?.sampleCount ?? 0,
            distanceMeters: track?.distance ?? 0,
            coordinates: track?.displayCoordinates ?? [],
            coordinateSegments: track?.coordinateSegments ?? []
        )
    }

    nonisolated static func savedFixes(
        since start: Date,
        before end: Date,
        in container: ModelContainer
    ) async -> [LiveRouteTrackingFix] {
        let device = DeviceIdentityStore.currentIdentifier
        let source = LocationSampleSource.routeTracking.rawValue
        return await inBackground {
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<LocationSample>(
                predicate: #Predicate {
                    $0.timestamp >= start && $0.timestamp < end
                        && $0.sourceRawValue == source && $0.deviceIdentifier == device
                },
                sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
            )
            descriptor.fetchLimit = 2_000
            return (try? context.fetch(descriptor))?.reversed().map {
                LiveRouteTrackingFix(date: $0.timestamp, coordinate: $0.coordinate)
            } ?? []
        }
    }
}
#endif

func liveRouteAnchorCoordinate(
    for dayTimeline: DayTimeline,
    startDate: Date
) -> CLLocationCoordinate2D? {
    // Only a place the session started from. One left earlier would be joined to the first
    // fix by a straight line that nobody travelled.
    dayTimeline.places
        .filter { $0.arrivalDate <= startDate }
        .max { $0.arrivalDate < $1.arrivalDate }
        .flatMap { place in
            guard let departure = place.departureDate else { return place.coordinate }
            return departure >= startDate.addingTimeInterval(-5 * 60) ? place.coordinate : nil
        }
}

func routeDistance(for coordinates: [CLLocationCoordinate2D]) -> CLLocationDistance {
    let coordinates = RouteCoordinateOps.validCoordinates(coordinates)
    guard coordinates.count > 1 else { return 0 }

    return zip(coordinates, coordinates.dropFirst()).reduce(0) { partialResult, pair in
        partialResult + RouteCoordinateOps.distanceMeters(from: pair.0, to: pair.1)
    }
}

/// Where the device was last seen before, and first seen after, a trip without a route.
/// Only for display: these are neither points of the trip nor its start and end.
struct NearbyKnownLocations {
    struct Location {
        let coordinate: CLLocationCoordinate2D
        let date: Date
    }

    var before: Location?
    var after: Location?

    var coordinates: [CLLocationCoordinate2D] { [before, after].compactMap { $0?.coordinate } }

    @MainActor
    init(around move: MoveSegment) {
        guard let context = move.modelContext else { return }
        let start = move.startDate, end = move.endDate, device = move.deviceIdentifier

        var fixesBefore = FetchDescriptor<LocationSample>(predicate: #Predicate {
            $0.timestamp <= start && $0.deviceIdentifier == device
                && $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 250
        }, sortBy: [SortDescriptor(\.timestamp, order: .reverse)])
        fixesBefore.fetchLimit = 1
        var fixesAfter = FetchDescriptor<LocationSample>(predicate: #Predicate {
            $0.timestamp >= end && $0.deviceIdentifier == device
                && $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 250
        }, sortBy: [SortDescriptor(\.timestamp)])
        fixesAfter.fetchLimit = 1
        before = (try? context.fetch(fixesBefore))?.first.map { Location(coordinate: $0.coordinate, date: $0.timestamp) }
        after = (try? context.fetch(fixesAfter))?.first.map { Location(coordinate: $0.coordinate, date: $0.timestamp) }

        // Old fixes outside trips may have been deleted; visits stay.
        if before == nil {
            var visits = FetchDescriptor<VisitPlace>(
                predicate: #Predicate { $0.arrivalDate <= start && $0.deviceIdentifier == device },
                sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
            )
            visits.fetchLimit = 1
            before = (try? context.fetch(visits))?.first.map {
                Location(coordinate: $0.coordinate, date: min($0.departureDate ?? $0.arrivalDate, start))
            }
        }
        if after == nil {
            var visits = FetchDescriptor<VisitPlace>(
                predicate: #Predicate { $0.arrivalDate >= end && $0.deviceIdentifier == device },
                sortBy: [SortDescriptor(\.arrivalDate)]
            )
            visits.fetchLimit = 1
            after = (try? context.fetch(visits))?.first.map { Location(coordinate: $0.coordinate, date: $0.arrivalDate) }
        }

        // A round trip usually has both at the same spot; one marker is enough there.
        if let before, let after,
           RouteCoordinateOps.distanceMeters(from: before.coordinate, to: after.coordinate) < 50 {
            if start.timeIntervalSince(before.date) <= after.date.timeIntervalSince(end) {
                self.after = nil
            } else {
                self.before = nil
            }
        }
    }
}

enum MapRegionFactory {
    static func region(for coordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion {
        let validCoordinates = RouteCoordinateOps.validCoordinates(coordinates)
        guard let first = validCoordinates.first else {
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 37.3349, longitude: -122.0090),
                span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
            )
        }

        var minLat = first.latitude
        var maxLat = first.latitude

        for coordinate in validCoordinates.dropFirst() {
            minLat = min(minLat, coordinate.latitude)
            maxLat = max(maxLat, coordinate.latitude)
        }

        let longitudeBounds = longitudeBounds(for: validCoordinates.map(\.longitude))

        let centerLatitude = min(max((minLat + maxLat) / 2, -89.999), 89.999)
        let center = CLLocationCoordinate2D(
            latitude: centerLatitude,
            longitude: longitudeBounds.center
        )

        // MapKit raises NSInvalidArgumentException instead of returning an error for
        // oversized regions. Keep both spans strictly inside their global limits.
        let maximumLatitudeDelta = max(0.01, min(179, 2 * (90 - abs(centerLatitude))))
        let latitudeDelta = min(max((maxLat - minLat) * 1.5, 0.01), maximumLatitudeDelta)
        let longitudeDelta = min(max(longitudeBounds.delta * 1.5, 0.01), 359)

        return MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: longitudeDelta)
        )
    }

    private static func longitudeBounds(for longitudes: [CLLocationDegrees]) -> (
        center: CLLocationDegrees,
        delta: CLLocationDegrees
    ) {
        guard longitudes.count > 1 else {
            return (normalizedLongitude(longitudes.first ?? 0), 0)
        }

        let sorted = longitudes
            .map { value in value < 0 ? value + 360 : value }
            .sorted()

        var largestGap = -CLLocationDegrees.infinity
        var arcStart = sorted[0]
        for index in sorted.indices {
            let current = sorted[index]
            let next = index == sorted.index(before: sorted.endIndex)
                ? sorted[0] + 360
                : sorted[index + 1]
            let gap = next - current
            if gap > largestGap {
                largestGap = gap
                arcStart = next.truncatingRemainder(dividingBy: 360)
            }
        }

        let delta = max(360 - largestGap, 0)
        return (normalizedLongitude(arcStart + delta / 2), delta)
    }

    private static func normalizedLongitude(_ longitude: CLLocationDegrees) -> CLLocationDegrees {
        var normalized = longitude.truncatingRemainder(dividingBy: 360)
        if normalized > 180 { normalized -= 360 }
        if normalized < -180 { normalized += 360 }
        return normalized
    }
}

enum MoveRouteGeometry {
    private static let routeMatchingVersion = "route-v11-train-transit-only"

    static func rawCoordinates(for move: MoveSegment) -> [CLLocationCoordinate2D] {
        guard !move.isMotionOnlyRoundTrip else { return [] }
        if let importedCoordinates = move.importedRouteCoordinates,
           importedCoordinates.count > 1 {
            return RouteCoordinateOps.dedupeSequentialCoordinates(
                importedCoordinates,
                minimumDistanceMeters: rawCoordinateDedupeDistance(for: move)
            )
        }
        return rawCoordinates(
            for: move,
            samples: move.samples,
            usesHealthWorkoutRoute: move.usesHealthWorkoutRoute
        )
    }

    /// Builds route geometry from an already loaded day sample index. Timeline maps use this
    /// overload so browsing a day does not fault every move's `samples` relationship in turn.
    static func rawCoordinates(
        for move: MoveSegment,
        samples: [LocationSample],
        usesHealthWorkoutRoute: Bool
    ) -> [CLLocationCoordinate2D] {
        guard !move.isMotionOnlyRoundTrip else { return [] }
        // Dense imported tracks are stored as a compact payload on the move rather
        // than as LocationSample rows. Timeline snapshots use this overload to
        // avoid faulting the complete samples relationship, so keep that recorded
        // route available to the snapshot path as well.
        if let importedCoordinates = move.importedRouteCoordinates,
           importedCoordinates.count > 1 {
            return RouteCoordinateOps.dedupeSequentialCoordinates(
                importedCoordinates,
                minimumDistanceMeters: rawCoordinateDedupeDistance(
                    usesHealthWorkoutRoute: usesHealthWorkoutRoute
                )
            )
        }

        // A boundary observation can belong to only one model move. Keep its
        // original coordinate available to both adjacent inferred legs without
        // creating a second GPS sample or a fabricated endpoint visit.
        if !samples.contains(where: { $0.source.isRouteTrack }),
           let anchors = move.reconstructionAnchorCoordinates {
            return RouteCoordinateOps.dedupeSequentialCoordinates(
                anchors, minimumDistanceMeters: rawCoordinateDedupeDistance(usesHealthWorkoutRoute: false)
            )
        }

        // Matched routes are found again by their points, so every caller must see the same
        // ones, whether or not it already thinned a long, partly tracked move.
        let displayed = RouteDisplaySamples.trackGapDistance(
            samples, mode: move.transportMode, source: \.source, timestamp: \.timestamp, coordinate: \.coordinate
        ) != nil
            ? RouteDisplaySamples.capped(samples, limit: TimelineDayPresentationLimits.maxTrackedSamplesPerMove,
                                         source: \.source, timestamp: \.timestamp)
            : samples
        let sampleCoordinates = displayed.preferredRouteDisplaySamples
            .sorted(by: { $0.timestamp < $1.timestamp })
            .map(\.coordinate)

        if usesHealthWorkoutRoute, sampleCoordinates.count > 1 {
            return RouteCoordinateOps.dedupeSequentialCoordinates(
                sampleCoordinates,
                minimumDistanceMeters: rawCoordinateDedupeDistance(
                    usesHealthWorkoutRoute: usesHealthWorkoutRoute
                )
            )
        }

        var coordinates: [CLLocationCoordinate2D] = []
        // A boundary fix shared by two legs is stored with the later one only.
        let ends = move.reconstructionAnchorCoordinates
        if let start = move.startPlace?.coordinate ?? ends?.first {
            coordinates.append(start)
        }
        coordinates.append(contentsOf: sampleCoordinates)
        if let end = move.endPlace?.coordinate ?? ends?.last {
            coordinates.append(end)
        }

        return RouteCoordinateOps.dedupeSequentialCoordinates(
            coordinates,
            minimumDistanceMeters: rawCoordinateDedupeDistance(
                usesHealthWorkoutRoute: usesHealthWorkoutRoute
            )
        )
    }

    static func rawCoordinateDedupeDistance(for move: MoveSegment) -> CLLocationDistance {
        rawCoordinateDedupeDistance(usesHealthWorkoutRoute: move.usesHealthWorkoutRoute)
    }

    private static func rawCoordinateDedupeDistance(
        usesHealthWorkoutRoute: Bool
    ) -> CLLocationDistance {
        usesHealthWorkoutRoute ? 0 : 6
    }

    static func highAccuracyDisplayDedupeDistance(for move: MoveSegment) -> CLLocationDistance {
        move.usesHealthWorkoutRoute ? 0 : 4
    }

    static func cacheSignature(for move: MoveSegment, fallback: [CLLocationCoordinate2D]) -> String {
        cacheSignature(moveID: move.id, transportMode: move.transportMode, startDate: move.timelineStartDate,
                       endDate: move.endDate, fallback: fallback, hasTrackGaps: move.trackGapDistance != nil)
    }

    nonisolated static func cacheSignature(
        moveID: UUID,
        transportMode: TransportMode,
        startDate: Date,
        endDate: Date,
        fallback: [CLLocationCoordinate2D],
        hasTrackGaps: Bool = false
    ) -> String {
        var components: [String] = [
            routeMatchingVersion,
            moveID.uuidString,
            transportMode.rawValue,
            String(Int(startDate.timeIntervalSince1970.rounded())),
            String(Int(endDate.timeIntervalSince1970.rounded())),
            String(fallback.count)
        ]

        // Train routes can follow tracks now; earlier train entries hold straight lines.
        if transportMode == .train {
            components.append("rail-v1")
        }

        // Tracked moves follow roads or paths where tracking paused; earlier entries hold straight lines.
        if hasTrackGaps, RoadRouteMatchingPolicy.shouldMatch(transportMode) {
            let isOnFoot = transportMode == .walking || transportMode == .running
            components.append(isOnFoot ? "foot-gaps-v1" : "road-gaps-v1")
        }

        // Earlier entries for longer trips were found with only six of their points.
        if !hasTrackGaps, fallback.count > 6, transportMode != .train, RoadRouteMatchingPolicy.shouldMatch(transportMode) {
            components.append("all-points-v1")
        }

        components.reserveCapacity(components.count + fallback.count)
        components.append(contentsOf: fallback.map { coordinate in
            let latitude = Int((coordinate.latitude * 10_000).rounded())
            let longitude = Int((coordinate.longitude * 10_000).rounded())
            return "\(latitude):\(longitude)"
        })

        return components.joined(separator: "|")
    }

    static func cacheKey(for move: MoveSegment, fallback: [CLLocationCoordinate2D]) -> Int {
        var hasher = Hasher()
        hasher.combine(routeMatchingVersion)
        hasher.combine(move.id)
        hasher.combine(move.transportMode.rawValue)
        hasher.combine(Int(move.timelineStartDate.timeIntervalSince1970.rounded()))
        hasher.combine(Int(move.endDate.timeIntervalSince1970.rounded()))
        hasher.combine(fallback.count)

        for coordinate in fallback {
            hasher.combine(Int((coordinate.latitude * 10_000).rounded()))
            hasher.combine(Int((coordinate.longitude * 10_000).rounded()))
        }

        return hasher.finalize()
    }
}

enum TrackingRouteDisplayMode: String, CaseIterable, Identifiable {
    case reconstructed
    case rawOSLocationFixes

    static let storageKey = "trackingRouteDisplayMode"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reconstructed: "Normal / Reconstructed Routes"
        case .rawOSLocationFixes: "Raw OS Location Fixes"
        }
    }
}

enum RawLocationFixPresentation {
    static func orderedOSFixes(from samples: [LocationSample]) -> [LocationSample] {
        samples
            .filter { $0.source.isOSLocationFix && CLLocationCoordinate2DIsValid($0.coordinate) }
            .sorted {
                if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                return $0.dedupeKey < $1.dedupeKey
            }
    }

    /// A bounded, chronological list of genuine OS fixes for the interactive timeline.
    /// Imported file routes and derived/interpolated points are not OS observations.
    static func orderedTimelineFixes(from samples: [LocationSample], limit: Int) -> [LocationSample] {
        guard limit > 0 else { return [] }
        return Array(orderedOSFixes(from: samples).suffix(limit))
    }

    static func drawsConnectingGeometry(in mode: TrackingRouteDisplayMode) -> Bool {
        mode == .reconstructed
    }

    /// Saved MoveSegments remain meaningful route geometry in raw-fix mode. This
    /// setting only controls whether we connect loose OS fixes into a route.
    static func showsSavedMoveRoutes(in mode: TrackingRouteDisplayMode) -> Bool {
        switch mode {
        case .reconstructed, .rawOSLocationFixes:
            return true
        }
    }

    static func schedulesRouteMatching(in mode: TrackingRouteDisplayMode) -> Bool {
        mode == .reconstructed
    }
}

enum RoadRouteMatchingPolicy {
    static func shouldMatch(_ transportMode: TransportMode) -> Bool {
        switch transportMode {
        case .walking, .running, .cycling, .automotive, .motorcycle, .train:
            return true
        case .plane, .boat, .swimming, .stationary, .unknown:
            return false
        }
    }
}

struct InferredMoveRouteMatchRequest: Sendable, Hashable {
    let moveID: UUID
    let cacheSignature: String
    let transportMode: TransportMode
    let fallback: [RouteCoordinateStoragePoint]
    /// Set for tracked moves: only hops of at least this length are matched.
    var trackGapDistance: CLLocationDistance? = nil

    var coordinates: [CLLocationCoordinate2D] {
        fallback.map(\.coordinate)
    }
}

@ModelActor
actor InferredMoveRouteMatchingWorker {
    func pendingRequests(limit: Int) -> [InferredMoveRouteMatchRequest] {
        guard limit > 0 else { return [] }

        // Only recent moves are retried here; the timeline schedules matching for
        // any day the user opens. Checking a move reads its samples, so scanning
        // the whole history would hold the store for seconds on every launch.
        let pageSize = 32
        let maximumScannedMoves = 128
        var requests: [InferredMoveRouteMatchRequest] = []
        var offset = 0
        while requests.count < limit, offset < maximumScannedMoves {
            var descriptor = FetchDescriptor<MoveSegment>(
                sortBy: [SortDescriptor(\MoveSegment.endDate, order: .reverse)]
            )
            descriptor.fetchOffset = offset
            descriptor.fetchLimit = pageSize
            guard let moves = try? modelContext.fetch(descriptor), !moves.isEmpty else { break }
            for move in moves where requests.count < limit {
                if let request = Self.makeRequest(for: move), request.fallback.count > 1 {
                    requests.append(request)
                }
            }
            offset += moves.count
        }
        return requests
    }

    /// Returns whether a route was stored for the move.
    @discardableResult
    func match(_ request: InferredMoveRouteMatchRequest, waitsForDirections: Bool = false) async -> Bool {
        var result: (coordinates: [CLLocationCoordinate2D], cacheable: Bool)
        var attempts = 0
        repeat {
            // Directions are limited per minute; sections already found are not requested again.
            if attempts > 0 { try? await Task.sleep(for: .seconds(60)) }
            attempts += 1
            result = await RoadRouteMatcher.matchingResult(
                fallback: request.coordinates,
                transportMode: request.transportMode,
                trackGapDistance: request.trackGapDistance
            )
            guard waitsForDirections, !result.cacheable, request.transportMode != .train, attempts < 4,
                  await DirectionsRequestLimiter.shared.isExhausted() else { break }
        } while !Task.isCancelled

        guard !Task.isCancelled, result.cacheable else { return false }

        let moveID = request.moveID
        let descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.id == moveID
            }
        )
        guard let move = try? modelContext.fetch(descriptor).first,
              !move.hasManualRouteCoordinates,
              !move.usesImportedRoute,
              move.allowsRouteMatching,
              move.transportMode == request.transportMode,
              RoadRouteMatchingPolicy.shouldMatch(move.transportMode),
              let currentFallback = Self.rawCoordinates(for: move),
              MoveRouteGeometry.cacheSignature(for: move, fallback: currentFallback) == request.cacheSignature
        else {
            return false
        }

        // A successful result is stored against the signature, while a transient
        // failure deliberately leaves no persisted entry and remains retryable.
        move.storeSyncedRouteCoordinates(result.coordinates, signature: request.cacheSignature)
        let matchedDistance = routeDistance(for: result.coordinates)
        if matchedDistance.isFinite, matchedDistance > 0 {
            move.distanceMeters = matchedDistance
        }

        do {
            try modelContext.save()
            NotificationCenter.default.post(name: .movesTimelineDidChange, object: nil)
            NotificationCenter.default.post(name: .movesMoveDataDidChange, object: nil, userInfo: [
                "dayKeys": [DayTimeline.makeDayKey(for: move.startDate), DayTimeline.makeDayKey(for: move.endDate)]
            ])
            if let dayKey = move.dayTimeline?.dayKey {
                ExplorationIncrementalHooks.enqueueImportedDays([dayKey])
            }
            return true
        } catch {
            // The raw samples remain authoritative. A later lifecycle pass can
            // safely retry the cache write and matching work.
            return false
        }
    }

    /// Matches older trips, newest first, so that a map of the whole history gets
    /// real routes too. Each call does a little and remembers where it stopped.
    func matchOlderTrips(limit: Int, until deadline: ContinuousClock.Instant) async {
        let defaults = UserDefaults.standard
        let cursorKey = "Moves.routeMatching.allPoints.olderTripsBefore"
        let completedKey = "Moves.routeMatching.allPoints.olderTripsCompletedAt"
        if let completedAt = defaults.object(forKey: completedKey) as? Date,
           Date.now.timeIntervalSince(completedAt) < 7 * 24 * 60 * 60 {
            return
        }

        var attempts = 0
        var scanned = 0
        var consecutiveFailures = 0
        while true {
            let before = defaults.object(forKey: cursorKey) as? Date ?? .distantFuture
            var descriptor = FetchDescriptor<MoveSegment>(
                predicate: #Predicate { $0.endDate < before },
                sortBy: [SortDescriptor(\MoveSegment.endDate, order: .reverse)]
            )
            descriptor.fetchLimit = 32
            guard let moves = try? modelContext.fetch(descriptor) else { return }
            guard !moves.isEmpty else {
                defaults.removeObject(forKey: cursorKey)
                defaults.set(Date.now, forKey: completedKey)
                return
            }
            for move in moves {
                guard attempts < limit, scanned < 200, consecutiveFailures < 3,
                      !Task.isCancelled, ContinuousClock.now < deadline else { return }
                scanned += 1
                let isTrain = move.transportMode == .train
                if !isTrain || RailwayTrackSettings.drawsRoutes(),
                   let request = Self.makeRequest(for: move) {
                    // Leave room for the trips the user is looking at.
                    if isTrain {
                        guard await RailwayTrackEvidenceStore.shared.canLoadTracks() else { return }
                    } else {
                        guard await DirectionsRequestLimiter.shared.hasHeadroom() else { return }
                    }
                    attempts += 1
                    if await match(request) {
                        consecutiveFailures = 0
                    } else if await DirectionsRequestLimiter.shared.isCoolingDown() {
                        return
                    } else {
                        // Skipped trips are tried again on the next pass.
                        consecutiveFailures += 1
                    }
                }
                defaults.set(move.endDate, forKey: cursorKey)
            }
        }
    }

    private static func makeRequest(for move: MoveSegment) -> InferredMoveRouteMatchRequest? {
        guard RoadRouteMatchingPolicy.shouldMatch(move.transportMode),
              !move.hasManualRouteCoordinates,
              !move.usesImportedRoute,
              move.allowsRouteMatching
        else {
            return nil
        }

        let fallback = MoveRouteGeometry.rawCoordinates(for: move)
        guard fallback.count > 1 else { return nil }

        let cacheSignature = MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)
        guard move.cachedRouteCoordinates(for: cacheSignature) == nil else { return nil }

        return InferredMoveRouteMatchRequest(
            moveID: move.id,
            cacheSignature: cacheSignature,
            transportMode: move.transportMode,
            fallback: fallback.map(RouteCoordinateStoragePoint.init),
            trackGapDistance: move.trackGapDistance
        )
    }

    private static func rawCoordinates(for move: MoveSegment) -> [CLLocationCoordinate2D]? {
        let coordinates = MoveRouteGeometry.rawCoordinates(for: move)
        return coordinates.count > 1 ? coordinates : nil
    }
}

@MainActor
final class AutomaticInferredMoveRouteMatchingScheduler: InferredMoveRouteMatchingScheduler {
    private static let maximumConcurrentMatches = 2
    private let modelContainer: ModelContainer
    private var tasks: [InferredMoveRouteMatchRequest: Task<Void, Never>] = [:]
    private var queuedRequests: [InferredMoveRouteMatchRequest] = []
    private var scheduledRequests = Set<InferredMoveRouteMatchRequest>()

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
    }

    func scheduleRouteMatching(for move: MoveSegment) {
        guard !ProcessInfo.processInfo.isRunningUnitTests else { return }
        if promoteCachedRouteIfNeeded(for: move) {
            return
        }
        guard let request = makeRequest(for: move) else { return }
        enqueue(request)
    }

    func scheduleRouteMatching(for request: InferredMoveRouteMatchRequest) {
        guard !ProcessInfo.processInfo.isRunningUnitTests, request.fallback.count > 1 else { return }
        enqueue(request)
    }

    func schedulePendingRouteMatches(limit: Int) {
        guard !ProcessInfo.processInfo.isRunningUnitTests else { return }
        guard limit > 0 else { return }
        let container = modelContainer
        Task { @MainActor [weak self] in
            let worker = await Task.detached(priority: .utility) {
                InferredMoveRouteMatchingWorker(modelContainer: container)
            }.value
            let requests = await inBackground(priority: .utility) { await worker.pendingRequests(limit: limit) }
            guard let self else { return }
            requests.forEach { self.enqueue($0) }
        }
    }

    private func enqueue(_ request: InferredMoveRouteMatchRequest) {
        guard scheduledRequests.insert(request).inserted else { return }

        guard tasks.count < Self.maximumConcurrentMatches else {
            queuedRequests.append(request)
            return
        }

        start(request)
    }

    private func start(_ request: InferredMoveRouteMatchRequest) {
        let container = modelContainer
        let task = Task { @MainActor [weak self] in
            let worker = await Task.detached(priority: .utility) {
                InferredMoveRouteMatchingWorker(modelContainer: container)
            }.value
            await inBackground(priority: .utility) { await worker.match(request, waitsForDirections: true) }
            self?.finish(request)
        }
        tasks[request] = task
    }

    private func finish(_ request: InferredMoveRouteMatchRequest) {
        tasks.removeValue(forKey: request)
        scheduledRequests.remove(request)
        guard tasks.count < Self.maximumConcurrentMatches,
              !queuedRequests.isEmpty else {
            return
        }

        start(queuedRequests.removeFirst())
    }

    private func makeRequest(for move: MoveSegment) -> InferredMoveRouteMatchRequest? {
        guard RoadRouteMatchingPolicy.shouldMatch(move.transportMode),
              !move.hasManualRouteCoordinates,
              !move.usesImportedRoute,
              move.allowsRouteMatching
        else {
            return nil
        }

        let fallback = MoveRouteGeometry.rawCoordinates(for: move)
        guard fallback.count > 1 else { return nil }

        let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)
        guard move.cachedRouteCoordinates(for: signature) == nil else { return nil }
        return InferredMoveRouteMatchRequest(
            moveID: move.id,
            cacheSignature: signature,
            transportMode: move.transportMode,
            fallback: fallback.map(RouteCoordinateStoragePoint.init),
            trackGapDistance: move.trackGapDistance
        )
    }

    private func promoteCachedRouteIfNeeded(for move: MoveSegment) -> Bool {
        guard RoadRouteMatchingPolicy.shouldMatch(move.transportMode),
              !move.hasManualRouteCoordinates,
              !move.usesImportedRoute,
              move.allowsRouteMatching else {
            return false
        }

        let fallback = MoveRouteGeometry.rawCoordinates(for: move)
        guard fallback.count > 1 else { return false }
        let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)
        guard move.promoteCachedRouteCoordinatesToSynced(for: signature) else { return false }

        do {
            try move.modelContext?.save()
            NotificationCenter.default.post(name: .movesTimelineDidChange, object: nil)
            NotificationCenter.default.post(name: .movesMoveDataDidChange, object: move.id, userInfo: [
                "dayKeys": [DayTimeline.makeDayKey(for: move.startDate), DayTimeline.makeDayKey(for: move.endDate)]
            ])
        } catch {
            // The local cache remains available. A later presentation pass can retry promotion.
        }
        return true
    }
}

extension MoveSegment {
    var hasManualRouteCoordinates: Bool {
        manualRouteCoordinatesData != nil
    }

    var manualRouteCoordinates: [CLLocationCoordinate2D]? {
        let coordinates = RouteCoordinateStorage.decode(manualRouteCoordinatesData)
        return coordinates.count > 1 ? coordinates : nil
    }

    var preferredRouteCoordinates: [CLLocationCoordinate2D]? {
        manualRouteCoordinates
    }

    func storeManualRouteCoordinates(_ coordinates: [CLLocationCoordinate2D]) {
        manualRouteCoordinatesData = RouteCoordinateStorage.encode(coordinates)
        forgetFlightPathSource()
    }

    func clearManualRouteCoordinates() {
        manualRouteCoordinatesData = nil
        forgetFlightPathSource()
    }

    private func forgetFlightPathSource() {
        guard var metadata = flightMetadata, metadata.trackSourceIdentifier != nil else { return }
        metadata.trackSourceIdentifier = nil
        flightMetadata = metadata
    }
}

enum RouteCoordinateOps {
    static func validCoordinates(
        _ coordinates: [CLLocationCoordinate2D]
    ) -> [CLLocationCoordinate2D] {
        coordinates.filter(CLLocationCoordinate2DIsValid)
    }

    static func mapPolylineSegments(
        _ coordinates: [CLLocationCoordinate2D]
    ) -> [[CLLocationCoordinate2D]] {
        let coordinates = validCoordinates(coordinates)
        guard let first = coordinates.first else { return [] }
        var segments: [[CLLocationCoordinate2D]] = []
        var current = [first]

        for coordinate in coordinates.dropFirst() {
            if let previous = current.last, crossesAntimeridian(from: previous, to: coordinate) {
                let split = antimeridianSplit(from: previous, to: coordinate)
                current.append(split.edgeCoordinate)
                if current.count > 1 { segments.append(current) }
                current = [split.oppositeEdgeCoordinate, coordinate]
            } else {
                current.append(coordinate)
            }
        }

        if current.count > 1 { segments.append(current) }
        return segments
    }

    static func crossesAntimeridian(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) -> Bool {
        abs(end.longitude - start.longitude) > 180
    }

    private static func antimeridianSplit(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) -> (edgeCoordinate: CLLocationCoordinate2D, oppositeEdgeCoordinate: CLLocationCoordinate2D) {
        var unwrappedEnd = end.longitude
        if unwrappedEnd - start.longitude > 180 {
            unwrappedEnd -= 360
        } else if unwrappedEnd - start.longitude < -180 {
            unwrappedEnd += 360
        }

        let boundary = unwrappedEnd > 180 ? 180.0 : -180.0
        let denominator = unwrappedEnd - start.longitude
        let fraction = denominator == 0
            ? 0.5
            : min(max((boundary - start.longitude) / denominator, 0), 1)
        let latitude = start.latitude + ((end.latitude - start.latitude) * fraction)
        let edge = CLLocationCoordinate2D(latitude: latitude, longitude: boundary)
        let opposite = CLLocationCoordinate2D(latitude: latitude, longitude: -boundary)
        return (edge, opposite)
    }

    static func dedupeSequentialCoordinates(
        _ coordinates: [CLLocationCoordinate2D],
        minimumDistanceMeters: CLLocationDistance
    ) -> [CLLocationCoordinate2D] {
        let coordinates = validCoordinates(coordinates)
        guard let first = coordinates.first else { return [] }

        var deduped: [CLLocationCoordinate2D] = [first]
        deduped.reserveCapacity(coordinates.count)

        for coordinate in coordinates.dropFirst() {
            if distanceMeters(from: deduped[deduped.count - 1], to: coordinate) < minimumDistanceMeters {
                continue
            }
            deduped.append(coordinate)
        }

        if deduped.count == 1,
           let last = coordinates.last,
           distanceMeters(from: first, to: last) > 0 {
            deduped.append(last)
        }

        return deduped
    }

    static func sampleAnchors(
        from coordinates: [CLLocationCoordinate2D],
        maximumCount: Int
    ) -> [CLLocationCoordinate2D] {
        sampleAnchorIndices(from: coordinates, maximumCount: maximumCount)
            .map { coordinates[$0] }
    }

    static func sampleAnchorIndices(
        from coordinates: [CLLocationCoordinate2D],
        maximumCount: Int
    ) -> [Int] {
        guard !coordinates.isEmpty else { return [] }
        guard maximumCount > 1 else { return [coordinates.startIndex] }
        guard coordinates.count > maximumCount else {
            return Array(coordinates.indices)
        }

        let step = Double(coordinates.count - 1) / Double(maximumCount - 1)
        var sampledIndices: [Int] = []
        sampledIndices.reserveCapacity(maximumCount)

        for index in 0..<maximumCount {
            let rawIndex = Int((Double(index) * step).rounded(.toNearestOrAwayFromZero))
            sampledIndices.append(min(rawIndex, coordinates.count - 1))
        }

        var dedupedIndices: [Int] = []
        dedupedIndices.reserveCapacity(sampledIndices.count)

        for index in sampledIndices {
            guard dedupedIndices.last != index else { continue }

            let isEndpoint = index == coordinates.startIndex || index == coordinates.index(before: coordinates.endIndex)
            if !isEndpoint,
               let previousIndex = dedupedIndices.last,
               distanceMeters(from: coordinates[previousIndex], to: coordinates[index]) < 25 {
                continue
            }

            dedupedIndices.append(index)
        }

        let lastIndex = coordinates.index(before: coordinates.endIndex)
        if dedupedIndices.last != lastIndex {
            dedupedIndices.append(lastIndex)
        }

        return dedupedIndices
    }

    static func append(_ coordinates: [CLLocationCoordinate2D], to route: inout [CLLocationCoordinate2D]) {
        guard !coordinates.isEmpty else { return }

        if route.isEmpty {
            route.append(contentsOf: coordinates)
            return
        }

        let first = coordinates[coordinates.startIndex]
        if let last = route.last, distanceMeters(from: last, to: first) < 4 {
            route.append(contentsOf: coordinates.dropFirst())
            return
        }

        route.append(contentsOf: coordinates)
    }

    static func distanceMeters(
        from lhs: CLLocationCoordinate2D,
        to rhs: CLLocationCoordinate2D
    ) -> CLLocationDistance {
        CLLocation(latitude: lhs.latitude, longitude: lhs.longitude)
            .distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
    }
}

enum RouteMatchPlausibility {
    static func isAcceptable(
        _ matched: [CLLocationCoordinate2D],
        comparedTo recorded: [CLLocationCoordinate2D],
        transportMode: TransportMode
    ) -> Bool {
        guard matched.count > 1 else { return false }
        guard recorded.count > 2 else { return true }

        guard routeDistance(for: recorded) >= 50 else { return true }
        guard routeDistance(for: matched) <= maximumDistance(comparedTo: recorded, transportMode: transportMode) else {
            return false
        }

        let maximumDeviation = maximumRecordedPointDeviation(
            recorded,
            from: matched
        )
        return maximumDeviation <= corridorAllowance(for: transportMode)
    }

    /// How long a route may be, given the straight lines between the recorded points.
    static func maximumDistance(
        comparedTo recorded: [CLLocationCoordinate2D], transportMode: TransportMode
    ) -> CLLocationDistance {
        let recordedDistance = routeDistance(for: recorded)
        return max(
            recordedDistance * maximumLengthRatio(
                for: transportMode,
                averageRecordedSegmentDistance: recordedDistance / Double(max(recorded.count - 1, 1))
            ),
            recordedDistance + absoluteLengthAllowance(for: transportMode)
        )
    }

    static func selectionScore(
        for matched: [CLLocationCoordinate2D],
        comparedTo recorded: [CLLocationCoordinate2D]
    ) -> CLLocationDistance {
        guard !recorded.isEmpty else {
            return routeDistance(for: matched)
        }

        let meanDeviation = recorded.reduce(0) { partialResult, coordinate in
            partialResult + minimumDistance(from: coordinate, to: matched)
        } / Double(recorded.count)
        let lengthDifference = abs(routeDistance(for: matched) - routeDistance(for: recorded))
        return meanDeviation + (lengthDifference * 0.05)
    }

    static func accuracyAdjustedDeviation(
        _ observations: [CLLocation], from matched: [CLLocationCoordinate2D]
    ) -> CLLocationDistance {
        observations.reduce(0) { maximum, observation in
            max(maximum, max(0, minimumDistance(from: observation.coordinate, to: matched) - max(observation.horizontalAccuracy, 0)))
        }
    }

    private static func maximumRecordedPointDeviation(
        _ recorded: [CLLocationCoordinate2D],
        from matched: [CLLocationCoordinate2D]
    ) -> CLLocationDistance {
        let intermediatePoints = recorded.dropFirst().dropLast()
        return intermediatePoints.reduce(0) { maximum, coordinate in
            max(maximum, minimumDistance(from: coordinate, to: matched))
        }
    }

    static func minimumDistance(
        from coordinate: CLLocationCoordinate2D,
        to polyline: [CLLocationCoordinate2D]
    ) -> CLLocationDistance {
        guard let first = polyline.first else {
            return .greatestFiniteMagnitude
        }
        guard polyline.count > 1 else {
            return RouteCoordinateOps.distanceMeters(from: coordinate, to: first)
        }

        let point = MKMapPoint(coordinate)
        var minimumDistance = CLLocationDistance.greatestFiniteMagnitude

        for pair in zip(polyline, polyline.dropFirst()) {
            let start = MKMapPoint(pair.0)
            let end = MKMapPoint(pair.1)
            let deltaX = end.x - start.x
            let deltaY = end.y - start.y
            let squaredLength = (deltaX * deltaX) + (deltaY * deltaY)

            let projection: MKMapPoint
            if squaredLength == 0 {
                projection = start
            } else {
                let rawFraction = (
                    ((point.x - start.x) * deltaX) +
                    ((point.y - start.y) * deltaY)
                ) / squaredLength
                let fraction = min(max(rawFraction, 0), 1)
                projection = MKMapPoint(
                    x: start.x + (deltaX * fraction),
                    y: start.y + (deltaY * fraction)
                )
            }

            minimumDistance = min(minimumDistance, point.distance(to: projection))
        }

        return minimumDistance
    }

    private static func maximumLengthRatio(
        for mode: TransportMode,
        averageRecordedSegmentDistance: CLLocationDistance
    ) -> Double {
        switch mode {
        case .walking, .running:
            return 1.45
        case .cycling:
            return 1.5
        case .automotive, .motorcycle:
            // Significant-change tracks can have kilometre-scale gaps. Roads around
            // rivers, harbours, and divided highways may legitimately be longer than
            // the straight chords between those sparse samples.
            return averageRecordedSegmentDistance >= 500 ? 1.75 : 1.5
        case .train:
            return 1.8
        case .swimming, .plane, .boat, .stationary, .unknown:
            return 2
        }
    }

    private static func absoluteLengthAllowance(for mode: TransportMode) -> CLLocationDistance {
        switch mode {
        case .walking, .running:
            return 500
        case .cycling:
            return 800
        case .automotive, .motorcycle:
            return 1_500
        case .train:
            return 3_000
        case .swimming, .plane, .boat, .stationary, .unknown:
            return 1_500
        }
    }

    private static func corridorAllowance(for mode: TransportMode) -> CLLocationDistance {
        switch mode {
        case .walking, .running:
            return 350
        case .cycling:
            return 500
        case .automotive, .motorcycle:
            return 1_000
        case .train:
            return 2_500
        case .swimming, .plane, .boat, .stationary, .unknown:
            return 1_000
        }
    }
}

enum PlaneRouteGeometry {
    /// True when one unobserved hop makes up most of the flight.
    static func lacksRecordedTrack(_ coordinates: [CLLocationCoordinate2D]) -> Bool {
        guard let start = coordinates.first, let end = coordinates.last, coordinates.count > 1 else { return false }
        let longestHop = zip(coordinates, coordinates.dropFirst())
            .map { RouteCoordinateOps.distanceMeters(from: $0, to: $1) }
            .max() ?? 0
        return longestHop > RouteCoordinateOps.distanceMeters(from: start, to: end) / 2
    }

    static func arcCoordinates(from fallback: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard let start = fallback.first, let end = fallback.last else {
            return fallback
        }

        guard RouteCoordinateOps.distanceMeters(from: start, to: end) > 15 else {
            return [start, end]
        }

        if RouteCoordinateOps.crossesAntimeridian(from: start, to: end) {
            return greatCircleCoordinates(from: start, to: end)
        }

        return arcCoordinates(from: start, to: end)
    }

    static func greatCircleCoordinates(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        maximumPointCount: Int = 72
    ) -> [CLLocationCoordinate2D] {
        let startLatitude = start.latitude * .pi / 180
        let endLatitude = end.latitude * .pi / 180
        let startLongitude = start.longitude * .pi / 180
        var longitudeDelta = (end.longitude - start.longitude) * .pi / 180
        if longitudeDelta > .pi { longitudeDelta -= 2 * .pi }
        if longitudeDelta < -.pi { longitudeDelta += 2 * .pi }
        let endLongitude = startLongitude + longitudeDelta

        let startVector = (
            cos(startLatitude) * cos(startLongitude),
            cos(startLatitude) * sin(startLongitude),
            sin(startLatitude)
        )
        let endVector = (
            cos(endLatitude) * cos(endLongitude),
            cos(endLatitude) * sin(endLongitude),
            sin(endLatitude)
        )
        let dot = min(max(
            (startVector.0 * endVector.0)
                + (startVector.1 * endVector.1)
                + (startVector.2 * endVector.2),
            -1
        ), 1)
        let angularDistance = acos(dot)
        let pointCount = min(max(Int(angularDistance * 180 / .pi / 3), 8), maximumPointCount)
        guard angularDistance > 0.000001 else { return [start, end] }

        return (0...pointCount).map { index in
            let fraction = Double(index) / Double(pointCount)
            let scaleStart = sin((1 - fraction) * angularDistance) / sin(angularDistance)
            let scaleEnd = sin(fraction * angularDistance) / sin(angularDistance)
            let x = (scaleStart * startVector.0) + (scaleEnd * endVector.0)
            let y = (scaleStart * startVector.1) + (scaleEnd * endVector.1)
            let z = (scaleStart * startVector.2) + (scaleEnd * endVector.2)
            let latitude = atan2(z, hypot(x, y)) * 180 / .pi
            let longitude = atan2(y, x) * 180 / .pi
            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
    }

    private static func arcCoordinates(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D
    ) -> [CLLocationCoordinate2D] {
        let latitudeDelta = end.latitude - start.latitude
        let longitudeDelta = end.longitude - start.longitude
        let vectorLength = max(hypot(latitudeDelta, longitudeDelta), 0.0001)

        let midpoint = CLLocationCoordinate2D(
            latitude: (start.latitude + end.latitude) / 2,
            longitude: (start.longitude + end.longitude) / 2
        )

        let perpendicular = CLLocationCoordinate2D(
            latitude: -longitudeDelta / vectorLength,
            longitude: latitudeDelta / vectorLength
        )

        let span = max(abs(latitudeDelta), abs(longitudeDelta))
        let curvature = min(max(span * 0.35, 0.02), 20)
        let preferredVerticalDirection = midpoint.latitude >= 0 ? 1.0 : -1.0
        let bendSign = (perpendicular.latitude * preferredVerticalDirection) >= 0 ? 1.0 : -1.0

        var controlLatitude = midpoint.latitude + (perpendicular.latitude * curvature * bendSign)
        let controlLongitude = midpoint.longitude + (perpendicular.longitude * curvature * bendSign)

        // Keep the arch consistently above the shadow line in the north and below in the south.
        if (controlLatitude - midpoint.latitude) * preferredVerticalDirection <= 0 {
            controlLatitude = midpoint.latitude + (preferredVerticalDirection * max(curvature * 0.28, 0.012))
        }

        controlLatitude = min(max(controlLatitude, -85), 85)

        let control = CLLocationCoordinate2D(
            latitude: controlLatitude,
            longitude: controlLongitude
        )

        let pointCount = max(min(Int(span * 14), 84), 28)
        return (0...pointCount).map { index in
            let t = Double(index) / Double(pointCount)
            let inverseT = 1 - t

            let latitude =
                (inverseT * inverseT * start.latitude) +
                (2 * inverseT * t * control.latitude) +
                (t * t * end.latitude)

            let longitude =
                (inverseT * inverseT * start.longitude) +
                (2 * inverseT * t * control.longitude) +
                (t * t * end.longitude)

            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
    }
}

struct FlightRouteFragment: Sendable {
    let coordinates: [CLLocationCoordinate2D]
    let startDate: Date?
    let endDate: Date?

    init(
        coordinates: [CLLocationCoordinate2D],
        startDate: Date? = nil,
        endDate: Date? = nil
    ) {
        self.coordinates = RouteCoordinateOps.validCoordinates(coordinates)
        self.startDate = startDate
        self.endDate = endDate
    }
}

struct FlightRenderedGeometry: Sendable {
    let recordedSegments: [[CLLocationCoordinate2D]]
    let inferredSegments: [[CLLocationCoordinate2D]]

    static func build(
        fragments: [FlightRouteFragment],
        startCoordinate: CLLocationCoordinate2D?,
        endCoordinate: CLLocationCoordinate2D?,
        maximumGap: TimeInterval = 20 * 60
    ) -> FlightRenderedGeometry {
        let ordered = fragments
            .filter { !$0.coordinates.isEmpty }
            .sorted { lhs, rhs in
                switch (lhs.startDate, rhs.startDate) {
                case let (.some(lhsDate), .some(rhsDate)): return lhsDate < rhsDate
                default: return false
                }
            }

        var recorded: [[CLLocationCoordinate2D]] = []
        var inferred: [[CLLocationCoordinate2D]] = []
        var previousEnd = startCoordinate
        var previousEndDate: Date?

        for fragment in ordered {
            let coordinates = RouteCoordinateOps.mapPolylineSegments(fragment.coordinates)
            recorded.append(contentsOf: coordinates)
            guard let first = fragment.coordinates.first,
                  let priorEnd = previousEnd else {
                previousEnd = fragment.coordinates.last
                previousEndDate = fragment.endDate
                continue
            }

            let hasLargeTimeGap: Bool
            if let previousEndDate, let fragmentStart = fragment.startDate {
                hasLargeTimeGap = fragmentStart.timeIntervalSince(previousEndDate) > maximumGap
            } else {
                hasLargeTimeGap = true
            }

            if RouteCoordinateOps.distanceMeters(from: priorEnd, to: first) > 100
                || hasLargeTimeGap {
                inferred.append(contentsOf: RouteCoordinateOps.mapPolylineSegments(
                    PlaneRouteGeometry.greatCircleCoordinates(from: priorEnd, to: first)
                ))
            }
            previousEnd = fragment.coordinates.last
            previousEndDate = fragment.endDate
        }

        if let previousEnd, let endCoordinate,
           RouteCoordinateOps.distanceMeters(from: previousEnd, to: endCoordinate) > 100 {
            inferred.append(contentsOf: RouteCoordinateOps.mapPolylineSegments(
                PlaneRouteGeometry.greatCircleCoordinates(from: previousEnd, to: endCoordinate)
            ))
        } else if ordered.isEmpty, let startCoordinate, let endCoordinate {
            inferred.append(contentsOf: RouteCoordinateOps.mapPolylineSegments(
                PlaneRouteGeometry.greatCircleCoordinates(from: startCoordinate, to: endCoordinate)
            ))
        }

        return FlightRenderedGeometry(recordedSegments: recorded, inferredSegments: inferred)
    }
}

@MainActor
enum ManualRouteGeometry {
    static func waypoints(
        for route: [CLLocationCoordinate2D],
        transportMode: TransportMode
    ) -> [CLLocationCoordinate2D] {
        guard route.count > 1 else { return route }

        if transportMode == .boat {
            return RouteCoordinateOps.sampleAnchors(from: route, maximumCount: 8)
        }

        return RoadRouteMatcher.routeAnchors(for: route, transportMode: transportMode)
    }

    static func editAnchors(
        currentRoute: [CLLocationCoordinate2D],
        draggedCoordinate: CLLocationCoordinate2D,
        transportMode: TransportMode,
        closestIndex: Int
    ) -> [CLLocationCoordinate2D] {
        guard currentRoute.count > 1 else {
            return currentRoute
        }

        var anchors = waypoints(for: currentRoute, transportMode: transportMode)
        let insertionIndex = nearestInsertionIndex(
            in: anchors,
            originalRoute: currentRoute,
            closestIndex: closestIndex
        )
        anchors.insert(draggedCoordinate, at: insertionIndex)
        return RouteCoordinateOps.dedupeSequentialCoordinates(
            anchors,
            minimumDistanceMeters: transportMode == .boat ? 3 : 6
        )
    }

    static func previewAnchors(
        currentRoute: [CLLocationCoordinate2D],
        draggedCoordinate: CLLocationCoordinate2D,
        transportMode: TransportMode,
        closestIndex: Int
    ) -> [CLLocationCoordinate2D] {
        guard currentRoute.count > 1 else {
            return currentRoute
        }

        let anchors = editAnchors(
            currentRoute: currentRoute,
            draggedCoordinate: draggedCoordinate,
            transportMode: transportMode,
            closestIndex: closestIndex
        )

        if transportMode == .boat {
            return splineCoordinates(for: anchors)
        }

        return anchors
    }

    static func committedCoordinates(
        currentRoute: [CLLocationCoordinate2D],
        draggedCoordinate: CLLocationCoordinate2D,
        transportMode: TransportMode,
        closestIndex: Int
    ) async -> [CLLocationCoordinate2D] {
        guard currentRoute.count > 1 else {
            return currentRoute
        }

        if transportMode == .boat {
            return previewAnchors(
                currentRoute: currentRoute,
                draggedCoordinate: draggedCoordinate,
                transportMode: transportMode,
                closestIndex: closestIndex
            )
        }

        let anchors = editAnchors(
            currentRoute: currentRoute,
            draggedCoordinate: draggedCoordinate,
            transportMode: transportMode,
            closestIndex: closestIndex
        )
        return await RoadRouteMatcher.matchedManualCoordinates(
            for: anchors,
            transportMode: transportMode
        )
    }

    private static func nearestInsertionIndex(
        in anchors: [CLLocationCoordinate2D],
        originalRoute: [CLLocationCoordinate2D],
        closestIndex: Int
    ) -> Int {
        guard anchors.count > 1 else { return anchors.endIndex }
        guard !originalRoute.isEmpty else { return anchors.endIndex }

        let clampedIndex = min(max(closestIndex, 0), originalRoute.count - 1)
        let closestCoordinate = originalRoute[clampedIndex]

        let nearestAnchorIndex = anchors.enumerated().min { lhs, rhs in
            RouteCoordinateOps.distanceMeters(from: lhs.element, to: closestCoordinate)
                < RouteCoordinateOps.distanceMeters(from: rhs.element, to: closestCoordinate)
        }?.offset ?? anchors.count / 2

        if nearestAnchorIndex == 0 { return 1 }
        if nearestAnchorIndex >= anchors.count - 1 { return anchors.count - 1 }
        return nearestAnchorIndex
    }

    private static func splineCoordinates(for anchors: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        guard anchors.count > 2 else {
            return anchors
        }

        var coordinates: [CLLocationCoordinate2D] = []
        coordinates.reserveCapacity(anchors.count * 12)

        for index in 0..<(anchors.count - 1) {
            let p0 = anchors[max(index - 1, 0)]
            let p1 = anchors[index]
            let p2 = anchors[index + 1]
            let p3 = anchors[min(index + 2, anchors.count - 1)]

            for step in 0..<12 {
                let t = Double(step) / 12.0
                coordinates.append(catmullRom(p0: p0, p1: p1, p2: p2, p3: p3, t: t))
            }
        }

        if let last = anchors.last {
            coordinates.append(last)
        }

        return RouteCoordinateOps.dedupeSequentialCoordinates(
            coordinates,
            minimumDistanceMeters: 3
        )
    }

    private static func catmullRom(
        p0: CLLocationCoordinate2D,
        p1: CLLocationCoordinate2D,
        p2: CLLocationCoordinate2D,
        p3: CLLocationCoordinate2D,
        t: Double
    ) -> CLLocationCoordinate2D {
        let t2 = t * t
        let t3 = t2 * t

        func value(_ v0: Double, _ v1: Double, _ v2: Double, _ v3: Double) -> Double {
            0.5 * (
                (2 * v1) +
                (-v0 + v2) * t +
                (2 * v0 - 5 * v1 + 4 * v2 - v3) * t2 +
                (-v0 + 3 * v1 - 3 * v2 + v3) * t3
            )
        }

        return CLLocationCoordinate2D(
            latitude: value(p0.latitude, p1.latitude, p2.latitude, p3.latitude),
            longitude: value(p0.longitude, p1.longitude, p2.longitude, p3.longitude)
        )
    }
}

@MainActor
enum RoadRouteMatcher {
    /// Rail classification requires positive infrastructure alignment. The SDK's
    /// transit type provides ETA only, so station names or failed road directions
    /// cannot stand in for railway geometry.
    private static let memo = RouteMatchMemo()
    private static let transientFallbackMemoTTL: TimeInterval = 3 * 60

    static func matchedCoordinates(
        for move: MoveSegment,
        persistResult: Bool = true
    ) async -> [CLLocationCoordinate2D] {
        if move.isMotionOnlyRoundTrip { return move.manualRouteCoordinates ?? [] }
        let coordinates = await resolveDisplayedCoordinates(for: move, persistResult: persistResult)
        if persistResult {
            let displayedDistance = routeDistance(for: coordinates)
            if abs(move.distanceMeters - displayedDistance) > 0.01 {
                move.distanceMeters = displayedDistance
            }
        }
        return coordinates
    }

    /// Resolves a value-only route snapshot. Background exporters use this overload so
    /// network matching never keeps a managed object/context alive across an await.
    static func matchedCoordinates(
        fallback: [CLLocationCoordinate2D],
        transportMode: TransportMode,
        trackGapDistance: CLLocationDistance? = nil
    ) async -> [CLLocationCoordinate2D] {
        await matchingResult(
            fallback: fallback, transportMode: transportMode, trackGapDistance: trackGapDistance
        ).coordinates
    }

    static func matchingResult(
        fallback: [CLLocationCoordinate2D],
        transportMode: TransportMode,
        trackGapDistance: CLLocationDistance? = nil
    ) async -> (coordinates: [CLLocationCoordinate2D], cacheable: Bool) {
        await resolveCoordinates(fallback: fallback, transportMode: transportMode, trackGapDistance: trackGapDistance)
    }

    private static func resolveDisplayedCoordinates(
        for move: MoveSegment,
        persistResult: Bool
    ) async -> [CLLocationCoordinate2D] {
        if let manualCoordinates = move.manualRouteCoordinates {
            return manualCoordinates
        }

        let fallback = MoveRouteGeometry.rawCoordinates(for: move)
        // Imported files already contain the user's detailed route. Re-running them through
        // the road matcher is unnecessary and can rewrite route/cache fields during a view
        // update, which in turn schedules avoidable SwiftData/CloudKit work.
        if move.usesImportedRoute {
            return fallback
        }

        let cacheKey = MoveRouteGeometry.cacheKey(for: move, fallback: fallback)
        let cacheSignature = MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)

        if !move.allowsRouteMatching {
            let coordinates = RouteCoordinateOps.dedupeSequentialCoordinates(
                fallback,
                minimumDistanceMeters: MoveRouteGeometry.highAccuracyDisplayDedupeDistance(for: move)
            )
            await memo.storePersistent(coordinates, for: cacheKey)
            if persistResult {
                move.storeCachedRouteCoordinates(coordinates, signature: cacheSignature)
            }
            return coordinates
        }

        if let cached = move.cachedRouteCoordinates(for: cacheSignature) {
            await memo.storePersistent(cached, for: cacheKey)
            if persistResult, RoadRouteMatchingPolicy.shouldMatch(move.transportMode) {
                move.storeSyncedRouteCoordinates(cached, signature: cacheSignature)
            }
            return cached
        }

        if let cached = await memo.cached(for: cacheKey) {
            switch cached {
            case .persistent(let coordinates):
                if persistResult {
                    storeResolvedCoordinates(coordinates, for: move, signature: cacheSignature)
                }
                return coordinates
            case .transient(let coordinates):
                return coordinates
            }
        }

        if let task = await memo.inFlightTask(for: cacheKey) {
            let result = await task.value
            if result.cacheable {
                await memo.storePersistent(result.coordinates, for: cacheKey)
                if persistResult {
                    storeResolvedCoordinates(result.coordinates, for: move, signature: cacheSignature)
                }
            } else {
                await memo.storeTransient(
                    result.coordinates,
                    for: cacheKey,
                    ttl: transientFallbackMemoTTL
                )
            }
            return result.coordinates
        }

        let transportMode = move.transportMode
        let trackGapDistance = move.trackGapDistance
        let task = Task.detached(priority: .utility) {
            await resolveCoordinates(fallback: fallback, transportMode: transportMode, trackGapDistance: trackGapDistance)
        }
        await memo.setInFlightTask(task, for: cacheKey)

        let result = await task.value
        await memo.setInFlightTask(nil, for: cacheKey)
        if result.cacheable {
            await memo.storePersistent(result.coordinates, for: cacheKey)
            if persistResult {
                storeResolvedCoordinates(result.coordinates, for: move, signature: cacheSignature)
            }
        } else {
            await memo.storeTransient(
                result.coordinates,
                for: cacheKey,
                ttl: transientFallbackMemoTTL
            )
        }
        return result.coordinates
    }

    private static func storeResolvedCoordinates(
        _ coordinates: [CLLocationCoordinate2D],
        for move: MoveSegment,
        signature: String
    ) {
        if RoadRouteMatchingPolicy.shouldMatch(move.transportMode) {
            move.storeSyncedRouteCoordinates(coordinates, signature: signature)
        } else {
            move.storeCachedRouteCoordinates(coordinates, signature: signature)
        }
    }

    static func matchedManualCoordinates(
        for anchors: [CLLocationCoordinate2D],
        transportMode: TransportMode
    ) async -> [CLLocationCoordinate2D] {
        let coordinates = RouteCoordinateOps.dedupeSequentialCoordinates(
            anchors,
            minimumDistanceMeters: 6
        )
        let result = await resolveCoordinates(
            fallback: coordinates,
            transportMode: transportMode,
            visitsEveryPoint: true
        )
        return result.coordinates
    }

    private static func resolveCoordinates(
        fallback: [CLLocationCoordinate2D],
        transportMode: TransportMode,
        visitsEveryPoint: Bool = false,
        trackGapDistance: CLLocationDistance? = nil
    ) async -> (coordinates: [CLLocationCoordinate2D], cacheable: Bool) {
        guard fallback.count > 1 else {
            return (fallback, true)
        }

        if transportMode == .boat {
            return (fallback, true)
        }

        if transportMode == .plane {
            return (PlaneRouteGeometry.arcCoordinates(from: fallback), true)
        }

        if transportMode == .train {
            return await RailwayTrackEvidenceStore.shared.routeAlongTracks(fallback)
        }

        guard !mapTransportTypes(for: transportMode).isEmpty else {
            return (fallback, true)
        }

        let route = await RecordedPathRouting.route(
            through: fallback, transportMode: transportMode,
            gapDistance: trackGapDistance, visitsEveryPoint: visitsEveryPoint
        ) { start, end in
            await directions(from: start, to: end, transportMode: transportMode)
        }
        return (route.coordinates, route.isComplete)
    }

    static func routeAnchors(
        for fallback: [CLLocationCoordinate2D],
        transportMode: TransportMode
    ) -> [CLLocationCoordinate2D] {
        routeAnchorIndices(for: fallback, transportMode: transportMode)
            .map { fallback[$0] }
    }

    static func routeAnchorIndices(
        for fallback: [CLLocationCoordinate2D],
        transportMode: TransportMode
    ) -> [Int] {
        RouteCoordinateOps.sampleAnchorIndices(
            from: fallback,
            maximumCount: anchorLimit(for: transportMode)
        )
    }

    /// The ways the map knows between two points: empty when there is none, `nil` when it
    /// could not be asked now. Answers are kept, so a throttled trip continues where it stopped.
    private static func directions(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        transportMode: TransportMode
    ) async -> [[CLLocationCoordinate2D]]? {
        let key = DirectionsMemo.Key(start: start, end: end, transportMode: transportMode)
        if let known = await DirectionsMemo.shared.routes(for: key) { return known }

        for transportType in mapTransportTypes(for: transportMode) {
            guard !Task.isCancelled, await DirectionsRequestLimiter.shared.reserveSlot() else { return nil }

            let request = MKDirections.Request()
            request.source = mapItem(for: start)
            request.destination = mapItem(for: end)
            request.transportType = transportType
            request.requestsAlternateRoutes = true

            do {
                let routes = try await MKDirections(request: request).calculate().routes
                    .map(\.polyline.allCoordinates).filter { $0.count > 1 }
                if !routes.isEmpty {
                    await DirectionsMemo.shared.store(routes, for: key)
                    return routes
                }
            } catch let error as MKError where error.code == .directionsNotFound || error.code == .placemarkNotFound {
                continue
            } catch {
                _ = await DirectionsRequestLimiter.shared.registerFailure(error)
                return nil
            }
        }
        await DirectionsMemo.shared.store([], for: key)
        return []
    }

    private static func mapItem(for coordinate: CLLocationCoordinate2D) -> MKMapItem {
        if #unavailable(iOS 26.0) {
            return MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        }

        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return MKMapItem(location: location, address: nil)
    }

    private static func mapTransportTypes(for mode: TransportMode) -> [MKDirectionsTransportType] {
        switch mode {
        case .automotive, .motorcycle:
            // Some POI endpoints are not drivable; walking can still anchor to nearby roads/paths.
            return [.automobile, .walking]
        case .walking, .running:
            return [.walking]
        case .cycling:
            // Cycling is not available in every region; walking still gives path snapping.
            return [.cycling, .walking]
        case .train:
            // This SDK exposes transit ETAs, not rail route geometry. Trains are
            // routed along mapped tracks instead, never along a driving route.
            return []
        case .plane:
            return []
        case .swimming, .boat, .stationary, .unknown:
            return []
        }
    }

    private static func anchorLimit(for mode: TransportMode) -> Int {
        switch mode {
        case .walking, .running:
            return 6
        case .cycling:
            return 6
        case .swimming:
            return 4
        case .automotive, .motorcycle:
            return 6
        case .train:
            return 5
        case .plane:
            return 2
        case .boat, .stationary, .unknown:
            return 4
        }
    }
}

/// Draws a trip along streets and paths, guided by every recorded point.
///
/// A section follows the map only if the route passes all points recorded in between. Otherwise
/// it is divided at the point the route misses most, down to single hops. What the map cannot
/// explain keeps its recorded line, without affecting the other sections.
enum RecordedPathRouting {
    /// Bounds the requests for one trip. Longest sections go first.
    static let maximumRequests = 40
    /// Shorter hops say too little about the street they are on.
    static let minimumHop: CLLocationDistance = 25

    typealias Directions = @Sendable (CLLocationCoordinate2D, CLLocationCoordinate2D) async -> [[CLLocationCoordinate2D]]?

    private struct Section {
        let range: ClosedRange<Int>
        var route: [CLLocationCoordinate2D]?
    }

    /// - Parameters:
    ///   - gapDistance: Set for tracked trips: shorter hops were recorded and stay as they are.
    ///   - visitsEveryPoint: The points were placed by hand, so the route leads to each of them.
    /// - Returns: `isComplete` is false when the map could not answer for some section now.
    static func route(
        through points: [CLLocationCoordinate2D],
        transportMode: TransportMode,
        gapDistance: CLLocationDistance? = nil,
        visitsEveryPoint: Bool = false,
        directions: Directions
    ) async -> (coordinates: [CLLocationCoordinate2D], isComplete: Bool) {
        guard points.count > 1 else { return (points, true) }
        var sections = initialSections(points, gapDistance: gapDistance, visitsEveryPoint: visitsEveryPoint)
        var requests = 0
        var isComplete = true

        func length(_ range: ClosedRange<Int>) -> CLLocationDistance { routeDistance(for: Array(points[range])) }

        while let index = sections.indices.filter({ sections[$0].route == nil })
            .max(by: { length(sections[$0].range) < length(sections[$1].range) }) {
            let range = sections[index].range
            let recorded = Array(points[range])
            let direct = RouteCoordinateOps.distanceMeters(from: recorded[0], to: recorded[recorded.count - 1])
            guard requests < maximumRequests, !Task.isCancelled, recorded.count > 2 || direct >= minimumHop else {
                if Task.isCancelled { isComplete = false }
                sections[index].route = recorded
                continue
            }

            var best: [CLLocationCoordinate2D]?
            // A section that ends where it began has no direct route, only a farthest point.
            if direct >= minimumHop {
                requests += 1
                guard let candidates = await directions(recorded[0], recorded[recorded.count - 1]) else {
                    isComplete = false
                    sections[index].route = recorded
                    continue
                }
                best = candidates.min {
                    RouteMatchPlausibility.selectionScore(for: $0, comparedTo: recorded)
                        < RouteMatchPlausibility.selectionScore(for: $1, comparedTo: recorded)
                }
            }

            if let best, recorded.count == 2 {
                // A long way round says less than the straight line.
                sections[index].route = visitsEveryPoint || routeDistance(for: best) <= direct * 3 ? best : recorded
                continue
            }
            guard recorded.count > 2 else {
                sections[index].route = recorded
                continue
            }

            let misses = recorded.dropFirst().dropLast().map { point in
                best.map { RouteMatchPlausibility.minimumDistance(from: point, to: $0) }
                    ?? RouteCoordinateOps.distanceMeters(from: recorded[0], to: point)
            }
            let farthest = misses.indices.max { misses[$0] < misses[$1] } ?? 0
            let passesEveryPoint = misses[farthest] <= tolerance(for: transportMode)
            if let best, passesEveryPoint,
               routeDistance(for: best) <= RouteMatchPlausibility.maximumDistance(
                   comparedTo: recorded, transportMode: transportMode) {
                sections[index].route = best
                continue
            }
            let split = range.lowerBound + 1 + (best != nil && passesEveryPoint ? misses.count / 2 : farthest)
            sections.replaceSubrange(index...index, with: [
                Section(range: range.lowerBound...split), Section(range: split...range.upperBound),
            ])
        }

        var route: [CLLocationCoordinate2D] = []
        for section in sections {
            RouteCoordinateOps.append(section.route ?? Array(points[section.range]), to: &route)
        }
        return (route, isComplete)
    }

    private static func initialSections(
        _ points: [CLLocationCoordinate2D], gapDistance: CLLocationDistance?, visitsEveryPoint: Bool
    ) -> [Section] {
        if visitsEveryPoint { return (1..<points.count).map { Section(range: ($0 - 1)...$0) } }
        guard let gapDistance else { return [Section(range: 0...(points.count - 1))] }
        var sections: [Section] = []
        var lastIsGap = false
        for index in 1..<points.count {
            let isGap = RouteCoordinateOps.distanceMeters(from: points[index - 1], to: points[index]) >= gapDistance
            let start = sections.last.map { isGap == lastIsGap ? $0.range.lowerBound : index - 1 } ?? 0
            if !sections.isEmpty, isGap == lastIsGap { sections.removeLast() }
            sections.append(Section(range: start...index, route: isGap ? nil : Array(points[start...index])))
            lastIsGap = isGap
        }
        return sections
    }

    /// How far a recorded point may lie beside the street that was taken: roughly the
    /// accuracy of an ordinary background fix.
    static func tolerance(for mode: TransportMode) -> CLLocationDistance {
        switch mode {
        case .walking, .running: 75
        case .cycling: 100
        default: 150
        }
    }
}

/// Directions already received, so that a throttled trip does not ask for them again.
actor DirectionsMemo {
    struct Key: Hashable {
        private let values: [Int]
        private let transportMode: TransportMode

        init(start: CLLocationCoordinate2D, end: CLLocationCoordinate2D, transportMode: TransportMode) {
            values = [start.latitude, start.longitude, end.latitude, end.longitude].map { Int(($0 * 100_000).rounded()) }
            self.transportMode = transportMode
        }
    }

    static let shared = DirectionsMemo()
    private var routesByKey: [Key: [[CLLocationCoordinate2D]]] = [:]

    func routes(for key: Key) -> [[CLLocationCoordinate2D]]? { routesByKey[key] }

    func store(_ routes: [[CLLocationCoordinate2D]], for key: Key) {
        if routesByKey.count >= 300 { routesByKey.removeAll() }
        routesByKey[key] = routes
    }
}

actor RouteMatchMemo {
    enum CacheEntry {
        case persistent([CLLocationCoordinate2D])
        case transient([CLLocationCoordinate2D])
    }

    private struct TransientCacheEntry {
        let coordinates: [CLLocationCoordinate2D]
        let expiresAt: Date
    }

    private var cache: [Int: [CLLocationCoordinate2D]] = [:]
    private var transientCache: [Int: TransientCacheEntry] = [:]
    private var inFlightTasks: [
        Int: Task<(coordinates: [CLLocationCoordinate2D], cacheable: Bool), Never>
    ] = [:]

    func cached(for key: Int, now: Date = .now) -> CacheEntry? {
        if let persistent = cache[key] {
            return .persistent(persistent)
        }

        guard let transient = transientCache[key] else {
            return nil
        }

        if transient.expiresAt <= now {
            transientCache.removeValue(forKey: key)
            return nil
        }

        return .transient(transient.coordinates)
    }

    func storePersistent(_ coordinates: [CLLocationCoordinate2D], for key: Int) {
        cache[key] = coordinates
        transientCache.removeValue(forKey: key)
    }

    func storeTransient(
        _ coordinates: [CLLocationCoordinate2D],
        for key: Int,
        ttl: TimeInterval,
        now: Date = .now
    ) {
        guard ttl > 0 else { return }
        transientCache[key] = TransientCacheEntry(
            coordinates: coordinates,
            expiresAt: now.addingTimeInterval(ttl)
        )
    }

    func inFlightTask(
        for key: Int
    ) -> Task<(coordinates: [CLLocationCoordinate2D], cacheable: Bool), Never>? {
        inFlightTasks[key]
    }

    func setInFlightTask(
        _ task: Task<(coordinates: [CLLocationCoordinate2D], cacheable: Bool), Never>?,
        for key: Int
    ) {
        inFlightTasks[key] = task
    }
}

actor DirectionsRequestLimiter {
    static let shared = DirectionsRequestLimiter()

    private let windowDuration: TimeInterval = 60
    private let maxRequestsPerWindow = 42
    private var requestDates: [Date] = []
    private var cooldownUntil: Date?

    func reserveSlot(now: Date = .now) -> Bool {
        prune(now)

        if let cooldownUntil, now < cooldownUntil {
            return false
        }

        guard requestDates.count < maxRequestsPerWindow else {
            return false
        }

        requestDates.append(now)
        return true
    }

    /// Whether background matching may send more requests right now.
    func hasHeadroom(now: Date = .now) -> Bool {
        prune(now)
        return cooldownUntil == nil && requestDates.count < maxRequestsPerWindow / 2
    }

    func isExhausted(now: Date = .now) -> Bool {
        prune(now)
        return cooldownUntil != nil || requestDates.count >= maxRequestsPerWindow
    }

    func isCoolingDown(now: Date = .now) -> Bool {
        prune(now)
        return cooldownUntil != nil
    }

    func registerFailure(_ error: Error, now: Date = .now) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == "GEOErrorDomain" else {
            return false
        }

        var resetAfterSeconds: TimeInterval?
        if let number = nsError.userInfo["timeUntilReset"] as? NSNumber {
            resetAfterSeconds = number.doubleValue
        } else if let value = nsError.userInfo["timeUntilReset"] as? Double {
            resetAfterSeconds = value
        } else if let value = nsError.userInfo["timeUntilReset"] as? Int {
            resetAfterSeconds = Double(value)
        } else if
            let details = nsError.userInfo["details"] as? [[String: Any]],
            let first = details.first,
            let value = first["timeUntilReset"] {
            if let number = value as? NSNumber {
                resetAfterSeconds = number.doubleValue
            } else if let double = value as? Double {
                resetAfterSeconds = double
            } else if let int = value as? Int {
                resetAfterSeconds = Double(int)
            }
        }

        guard nsError.code == -3 || resetAfterSeconds != nil else {
            return false
        }

        let cooldown = max(resetAfterSeconds ?? 60, 1)
        cooldownUntil = now.addingTimeInterval(cooldown)
        return true
    }

    private func prune(_ now: Date) {
        requestDates.removeAll { now.timeIntervalSince($0) >= windowDuration }
        if let cooldownUntil, now >= cooldownUntil {
            self.cooldownUntil = nil
        }
    }
}

extension MKPolyline {
    var allCoordinates: [CLLocationCoordinate2D] {
        guard pointCount > 0 else { return [] }

        var coordinates = Array(
            repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0),
            count: pointCount
        )
        getCoordinates(&coordinates, range: NSRange(location: 0, length: pointCount))
        return coordinates
    }
}

/// OSM infrastructure corroborates a mode; it never supplies recorded GPS,
/// identifies a train service, or claims a timetable-derived journey.
enum RailwayTrackEvidence {
    struct Network: Sendable {
        let railway: [[CLLocationCoordinate2D]]
    }

    struct Bounds: Sendable, Hashable {
        let south: Double
        let west: Double
        let north: Double
        let east: Double

        var queryValue: String {
            [south, west, north, east].map { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), $0) }
                .joined(separator: ",")
        }

        func contains(_ locations: [CLLocation]) -> Bool {
            locations.allSatisfy {
                $0.coordinate.latitude >= south && $0.coordinate.latitude <= north
                    && $0.coordinate.longitude >= west && $0.coordinate.longitude <= east
            }
        }
    }

    enum DecodeError: Error { case invalidResponse, oversizedResponse }

    private struct Response: Decodable {
        let elements: [Element]
        let remark: String?
    }
    private struct Element: Decodable {
        let type: String
        let tags: [String: String]?
        let geometry: [Point?]?
    }
    private struct Point: Decodable {
        let lat: Double?
        let lon: Double?
    }

    private static let activeRail = Set(["rail", "light_rail", "subway", "narrow_gauge"])
    private static let excludedRailService = Set(["yard", "siding", "spur", "crossover"])

    /// Bound both query and output geometry. Round outwards to a coarse grid,
    /// padding the observed area rather than transmitting individual fixes.
    /// Large/antimeridian regions deliberately abstain instead of huge queries.
    static func queryBounds(for locations: [CLLocation]) -> Bounds? {
        let reliable = reliableLocations(locations)
        guard reliable.count >= 4, let first = reliable.first, let last = reliable.last,
              first.distance(from: last) >= 3_000,
              last.timestamp.timeIntervalSince(first.timestamp) >= 3 * 60 else { return nil }
        let latitudes = reliable.map { $0.coordinate.latitude }
        let longitudes = reliable.map { $0.coordinate.longitude }
        guard let minLat = latitudes.min(), let maxLat = latitudes.max(),
              let minLon = longitudes.min(), let maxLon = longitudes.max(),
              maxLon - minLon < 180, minLat > -85, maxLat < 85 else { return nil }
        let bounds = Bounds(
            south: max(-85, floor((minLat - 0.01) * 100) / 100),
            west: max(-180, floor((minLon - 0.01) * 100) / 100),
            north: min(85, ceil((maxLat + 0.01) * 100) / 100),
            east: min(180, ceil((maxLon + 0.01) * 100) / 100)
        )
        let heightKM = (bounds.north - bounds.south) * 111.32
        let widthKM = (bounds.east - bounds.west) * 111.32 * cos((minLat + maxLat) * .pi / 360)
        guard heightKM > 0, widthKM > 0, heightKM <= 120, widthKM <= 120,
              heightKM * widthKM <= 2_500 else { return nil }
        return bounds
    }

    /// One area around the whole trip, or for a long one small areas around
    /// some of its fixes so that the response stays within limits.
    static func searchAreas(for locations: [CLLocation]) -> [Bounds] {
        if let whole = queryBounds(for: locations) { return [whole] }
        let reliable = reliableLocations(locations)
        guard reliable.count >= 6, let first = reliable.first, let last = reliable.last,
              first.distance(from: last) >= 3_000 else { return [] }
        return RouteCoordinateOps.sampleAnchorIndices(from: reliable.map(\.coordinate), maximumCount: 24).map {
            let coordinate = reliable[$0].coordinate
            return Bounds(
                south: floor((coordinate.latitude - 0.005) * 100) / 100,
                west: floor((coordinate.longitude - 0.005) * 100) / 100,
                north: ceil((coordinate.latitude + 0.005) * 100) / 100,
                east: ceil((coordinate.longitude + 0.005) * 100) / 100
            )
        }
    }

    /// Boxes along the whole course of a train trip, for drawing it along its
    /// tracks. `nil` when that would be too much to load.
    static func routingAreas(for coordinates: [CLLocationCoordinate2D]) -> [Bounds]? {
        guard let first = coordinates.first, coordinates.count > 1 else { return nil }
        func box(_ points: [CLLocationCoordinate2D]) -> Bounds {
            let latitudes = points.map(\.latitude), longitudes = points.map(\.longitude)
            let south = latitudes.min() ?? 0, north = latitudes.max() ?? 0
            let west = longitudes.min() ?? 0, east = longitudes.max() ?? 0
            // Tracks bend away from the straight line between sparse fixes.
            let padding = max(0.03, max(north - south, east - west) * 0.15)
            return Bounds(
                south: max(-85, floor((south - padding) * 100) / 100),
                west: max(-180, floor((west - padding) * 100) / 100),
                north: min(85, ceil((north + padding) * 100) / 100),
                east: min(180, ceil((east + padding) * 100) / 100)
            )
        }
        func squareKilometers(_ area: Bounds) -> Double {
            (area.north - area.south) * 111.32
                * (area.east - area.west) * 111.32 * cos((area.north + area.south) * .pi / 360)
        }

        var areas: [Bounds] = []
        var group = [first]
        for next in coordinates.dropFirst() {
            if group.count > 1, let start = group.first, let last = group.last,
               RouteCoordinateOps.distanceMeters(from: start, to: next) > 20_000 {
                areas.append(box(group))
                group = [last]
            }
            group.append(next)
        }
        areas.append(box(group))
        guard areas.count <= 40, areas.reduce(0, { $0 + squareKilometers($1) }) <= 15_000 else { return nil }
        return areas
    }

    /// Service tracks are left out on the server: detection ignores them all,
    /// and no route runs through a yard or spur. Around a city, 16 MB of server
    /// memory is not enough for the rest.
    static func query(for areas: [Bounds], forRouting: Bool = false) -> String {
        let service = forRouting ? "yard|spur" : "yard|siding|spur|crossover"
        let ways = areas.map {
            "way[\"railway\"~\"^(rail|light_rail|subway|narrow_gauge)$\"][\"service\"!~\"^(\(service))$\"](\($0.queryValue));"
        }.joined(separator: "\n  ")
        let limits = forRouting ? "[timeout:25][maxsize:134217728]" : "[timeout:10][maxsize:67108864]"
        return """
        [out:json]\(limits);
        (
          \(ways)
        );
        out tags geom;
        """
    }

    /// Cropped Overpass ways can contain holes. Split at every missing point;
    /// compactMap would invent a connector across omitted geometry.
    static func decode(_ data: Data, includingServiceTracks: Bool = false) throws -> Network {
        guard data.count <= 8 * 1_024 * 1_024 else { throw DecodeError.oversizedResponse }
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.remark?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
              response.elements.count <= 30_000 else { throw DecodeError.invalidResponse }
        var railway: [[CLLocationCoordinate2D]] = []
        var pointCount = 0
        for element in response.elements where element.type == "way" {
            guard let tags = element.tags, let geometry = element.geometry else { continue }
            let railwayType = tags["railway"] ?? ""
            let isRail = activeRail.contains(railwayType)
                && (includingServiceTracks || !excludedRailService.contains(tags["service"] ?? ""))
                && !["abandoned", "disused", "construction"].contains(where: { lifecycle in
                    (tags[lifecycle] != nil && tags[lifecycle] != "no") || tags["\(lifecycle):railway"] != nil
                        || (tags["railway:\(lifecycle)"] != nil && tags["railway:\(lifecycle)"] != "no")
                })
            guard isRail else { continue }
            var segment: [CLLocationCoordinate2D] = []
            func appendSegment() {
                guard segment.count >= 2 else { segment.removeAll(keepingCapacity: true); return }
                railway.append(segment)
                segment.removeAll(keepingCapacity: true)
            }
            for point in geometry {
                guard let point, let latitude = point.lat, let longitude = point.lon else { appendSegment(); continue }
                let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
                guard CLLocationCoordinate2DIsValid(coordinate), latitude.isFinite, longitude.isFinite else {
                    appendSegment(); continue
                }
                pointCount += 1
                guard pointCount <= 250_000 else { throw DecodeError.oversizedResponse }
                segment.append(coordinate)
            }
            appendSegment()
        }
        return Network(railway: railway)
    }

    /// A train stays on the tracks: most accurate fixes of a moving trip must
    /// lie on or right beside one.
    static func supportsTrain(observed: [CLLocation], network: Network) -> Bool {
        let reliable = reliableLocations(observed)
        guard reliable.count >= 6, !network.railway.isEmpty,
              let first = reliable.first, let last = reliable.last else { return false }
        let elapsed = last.timestamp.timeIntervalSince(first.timestamp)
        guard elapsed >= 3 * 60, first.distance(from: last) >= 3_000 else { return false }
        let traveled = zip(reliable, reliable.dropFirst()).reduce(0.0) { $0 + $1.0.distance(from: $1.1) }
        let recordedMotorized = reliable.filter { $0.speed >= 9 }.count >= 2
        guard recordedMotorized || traveled / elapsed >= 5 else { return false }
        let anchors = RouteCoordinateOps.sampleAnchorIndices(from: reliable.map(\.coordinate), maximumCount: 64)
            .map { reliable[$0] }
        let onRail = anchors.filter { anchor in
            network.railway.contains { RouteMatchPlausibility.accuracyAdjustedDeviation([anchor], from: $0) <= 60 }
        }.count
        return Double(onRail) / Double(anchors.count) >= 0.8
    }

    static func reliableLocations(_ locations: [CLLocation]) -> [CLLocation] {
        locations.filter {
            CLLocationCoordinate2DIsValid($0.coordinate) && $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 100
                && $0.timestamp.timeIntervalSinceReferenceDate.isFinite
        }.sorted { $0.timestamp < $1.timestamp }
    }
}

/// The shortest way along mapped tracks between the recorded fixes of a train trip.
enum RailRouteGeometry {
    /// Fixes farther from any track are treated as inaccurate.
    private static let snapDistance: CLLocationDistance = 400

    static func coordinates(
        following fixes: [CLLocationCoordinate2D],
        network: RailwayTrackEvidence.Network
    ) -> [CLLocationCoordinate2D]? {
        guard fixes.count > 1, !network.railway.isEmpty else { return nil }
        let graph = Graph(lines: network.railway)
        let anchors = RouteCoordinateOps.dedupeSequentialCoordinates(fixes, minimumDistanceMeters: 100)
        var result = [anchors[0]]
        var previous = anchors[0]
        var starts = graph.entries(near: anchors[0], within: snapDistance)
        var followedTracks = false

        for (index, fix) in anchors.enumerated().dropFirst() {
            let targets = graph.entries(near: fix, within: snapDistance)
            let isLast = index == anchors.count - 1
            if targets.isEmpty, !isLast { continue }
            let straight = RouteCoordinateOps.distanceMeters(from: previous, to: fix)
            if let path = graph.shortestPath(from: starts, to: targets, limit: straight * 1.8 + 3_000) {
                RouteCoordinateOps.append(path, to: &result)
                followedTracks = true
                if isLast { RouteCoordinateOps.append([fix], to: &result) }
            } else {
                // No connected track: keep the recorded straight line.
                RouteCoordinateOps.append([fix], to: &result)
            }
            previous = fix
            starts = targets
        }
        guard followedTracks else { return nil }
        return RouteCoordinateOps.dedupeSequentialCoordinates(result, minimumDistanceMeters: 6)
    }

    private struct Graph {
        private var coordinates: [CLLocationCoordinate2D] = []
        private var points: [MKMapPoint] = []
        private var edges: [[(node: Int, length: Double)]] = []
        private var segments: [(Int, Int)] = []

        init(lines: [[CLLocationCoordinate2D]]) {
            // Connected ways share a node with identical coordinates.
            var nodes: [SIMD2<Double>: Int] = [:]
            for line in lines {
                var previous: Int?
                for coordinate in line {
                    let key = SIMD2(coordinate.latitude, coordinate.longitude)
                    let node: Int
                    if let existing = nodes[key] {
                        node = existing
                    } else {
                        node = coordinates.count
                        nodes[key] = node
                        coordinates.append(coordinate)
                        points.append(MKMapPoint(coordinate))
                        edges.append([])
                    }
                    if let previous, previous != node {
                        let length = points[previous].distance(to: points[node])
                        edges[previous].append((node, length))
                        edges[node].append((previous, length))
                        segments.append((previous, node))
                    }
                    previous = node
                }
            }
        }

        /// The nodes from which the tracks near a fix can be entered, with the
        /// cost of getting there.
        func entries(near coordinate: CLLocationCoordinate2D, within radius: CLLocationDistance) -> [Int: Double] {
            let point = MKMapPoint(coordinate)
            var result: [Int: Double] = [:]
            for (start, end) in segments {
                let a = points[start], b = points[end]
                let dx = b.x - a.x, dy = b.y - a.y
                let squared = dx * dx + dy * dy
                let fraction = squared > 0
                    ? min(max(((point.x - a.x) * dx + (point.y - a.y) * dy) / squared, 0), 1) : 0
                let projection = MKMapPoint(x: a.x + dx * fraction, y: a.y + dy * fraction)
                let offset = point.distance(to: projection)
                guard offset <= radius else { continue }
                for node in [start, end] {
                    let cost = offset * 2 + projection.distance(to: points[node])
                    result[node] = min(cost, result[node] ?? .greatestFiniteMagnitude)
                }
            }
            return result
        }

        func shortestPath(from starts: [Int: Double], to targets: [Int: Double], limit: Double) -> [CLLocationCoordinate2D]? {
            guard !starts.isEmpty, !targets.isEmpty else { return nil }
            var best = starts
            var parents: [Int: Int] = [:]
            var queue = Queue()
            for (node, cost) in starts { queue.push(cost, node) }
            var end: (node: Int, cost: Double)?

            while let (cost, node) = queue.pop() {
                if cost > limit || end.map({ cost >= $0.cost }) == true { break }
                guard cost <= best[node, default: .greatestFiniteMagnitude] else { continue }
                if let exit = targets[node], cost + exit < end?.cost ?? .greatestFiniteMagnitude {
                    end = (node, cost + exit)
                }
                for edge in edges[node] {
                    let next = cost + edge.length
                    guard next < best[edge.node, default: .greatestFiniteMagnitude] else { continue }
                    best[edge.node] = next
                    parents[edge.node] = node
                    queue.push(next, edge.node)
                }
            }

            guard var node = end?.node else { return nil }
            var path = [coordinates[node]]
            while let parent = parents[node] {
                path.append(coordinates[parent])
                node = parent
            }
            return path.reversed()
        }
    }

    /// A binary min-heap; the standard library has none.
    private struct Queue {
        private var items: [(Double, Int)] = []

        mutating func push(_ cost: Double, _ node: Int) {
            items.append((cost, node))
            var child = items.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard items[child].0 < items[parent].0 else { return }
                items.swapAt(child, parent)
                child = parent
            }
        }

        mutating func pop() -> (Double, Int)? {
            guard !items.isEmpty else { return nil }
            items.swapAt(0, items.count - 1)
            let result = items.removeLast()
            var parent = 0
            while true {
                var child = parent * 2 + 1
                guard child < items.count else { return result }
                if child + 1 < items.count, items[child + 1].0 < items[child].0 { child += 1 }
                guard items[child].0 < items[parent].0 else { return result }
                items.swapAt(child, parent)
                parent = child
            }
        }
    }
}

/// Opt-ins for loading railway tracks.
enum RailwayTrackSettings {
    static let isEnabledKey = "Moves.railway.checksTracksAutomatically"

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: isEnabledKey)
    }

    /// Draw train trips along the tracks. Separate from detection because it
    /// sends areas along older trips too.
    static let drawsRoutesKey = "Moves.railway.drawsRoutesAlongTracks"

    static func drawsRoutes(userDefaults: UserDefaults = .standard) -> Bool {
        userDefaults.bool(forKey: drawsRoutesKey)
    }

    /// The one-time question in the timeline: `nil` until a trip could have been checked.
    enum Question: String { case due, answered }
    static let questionKey = "Moves.railway.question"

    static func noteUncheckedTrip(userDefaults: UserDefaults = .standard) {
        guard userDefaults.string(forKey: questionKey) == nil,
              !isEnabled(userDefaults: userDefaults), !drawsRoutes(userDefaults: userDefaults) else { return }
        userDefaults.set(Question.due.rawValue, forKey: questionKey)
    }

    static func answerQuestion(allows: Bool, userDefaults: UserDefaults = .standard) {
        userDefaults.set(Question.answered.rawValue, forKey: questionKey)
        guard allows else { return }
        userDefaults.set(true, forKey: isEnabledKey)
        userDefaults.set(true, forKey: drawsRoutesKey)
    }
}

/// Optional public-infrastructure lookup, for an explicitly requested repair or
/// with `RailwayTrackSettings` turned on. Other automatic inference can only
/// reuse the bounded in-memory cache.
actor RailwayTrackEvidenceStore {
    static let shared = RailwayTrackEvidenceStore()
    private struct Entry {
        let areas: [RailwayTrackEvidence.Bounds]
        let network: RailwayTrackEvidence.Network
        let createdAt: Date
    }
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration, delegate: RailwayEvidenceRequestDelegate(), delegateQueue: nil)
    }()
    /// Loading the tracks of a whole trip can take most of a minute.
    private let routingSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 90
        return URLSession(configuration: configuration, delegate: RailwayEvidenceRequestDelegate(), delegateQueue: nil)
    }()
    private var entries: [Entry] = []
    private var requestDates: [Date] = []
    private var failureUntil: Date?
    private var fetching = Set<[RailwayTrackEvidence.Bounds]>()

    /// Whether the leg runs on railway tracks, or `nil` when they could not be
    /// compared. `allowsNetwork` permits loading them.
    func followsTracks(_ locations: [CLLocation], allowsNetwork: Bool) async -> Bool? {
        let observed = RailwayTrackEvidence.reliableLocations(locations)
        let areas = RailwayTrackEvidence.searchAreas(for: observed)
        guard !areas.isEmpty else { return nil }
        func covered(by areas: [RailwayTrackEvidence.Bounds]) -> [CLLocation] {
            observed.filter { fix in areas.contains { $0.contains([fix]) } }
        }
        let now = Date.now
        entries.removeAll { now.timeIntervalSince($0.createdAt) >= 24 * 60 * 60 }
        requestDates.removeAll { now.timeIntervalSince($0) >= 60 * 60 }
        if let entry = entries.last(where: { covered(by: $0.areas).count == covered(by: areas).count }) {
            return RailwayTrackEvidence.supportsTrain(observed: covered(by: entry.areas), network: entry.network)
        }
        guard allowsNetwork, !Task.isCancelled, requestDates.count < 12,
              failureUntil.map({ now >= $0 }) ?? true,
              !fetching.contains(areas) else { return nil }
        fetching.insert(areas)
        requestDates.append(now)
        defer { fetching.remove(areas) }
        do {
            let data = try await fetch(query: RailwayTrackEvidence.query(for: areas), session: session)
            try Task.checkCancellation()
            let network = try RailwayTrackEvidence.decode(data)
            entries.append(Entry(areas: areas, network: network, createdAt: now))
            if entries.count > 12 { entries.removeFirst(entries.count - 12) }
            return RailwayTrackEvidence.supportsTrain(observed: covered(by: areas), network: network)
        } catch {
            // No coordinates, device identifiers, or raw response data in logs.
            if !Task.isCancelled { failureUntil = Date.now.addingTimeInterval(5 * 60) }
            return nil
        }
    }

    /// Whether the request limits allow loading tracks right now.
    func canLoadTracks() -> Bool {
        requestDates.removeAll { Date.now.timeIntervalSince($0) >= 60 * 60 }
        return requestDates.count < 12 && failureUntil.map { Date.now >= $0 } ?? true
    }

    /// A train trip drawn along the tracks. `cacheable` is false while the tracks
    /// could not be loaded, so that the trip is tried again.
    func routeAlongTracks(
        _ fallback: [CLLocationCoordinate2D]
    ) async -> (coordinates: [CLLocationCoordinate2D], cacheable: Bool) {
        guard RailwayTrackSettings.drawsRoutes() else { return (fallback, false) }
        guard let areas = RailwayTrackEvidence.routingAreas(for: fallback) else { return (fallback, true) }
        guard !Task.isCancelled, canLoadTracks(), !fetching.contains(areas) else { return (fallback, false) }
        fetching.insert(areas)
        requestDates.append(.now)
        defer { fetching.remove(areas) }
        do {
            let data = try await fetch(
                query: RailwayTrackEvidence.query(for: areas, forRouting: true), session: routingSession)
            try Task.checkCancellation()
            let network = try RailwayTrackEvidence.decode(data, includingServiceTracks: true)
            guard let route = RailRouteGeometry.coordinates(following: fallback, network: network),
                  RouteMatchPlausibility.isAcceptable(route, comparedTo: fallback, transportMode: .train)
            else { return (fallback, true) }
            return (route, true)
        } catch RailwayTrackEvidence.DecodeError.oversizedResponse {
            return (fallback, true)
        } catch {
            if !Task.isCancelled { failureUntil = Date.now.addingTimeInterval(5 * 60) }
            return (fallback, false)
        }
    }

    private func fetch(query: String, session: URLSession) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://overpass-api.de/api/interpreter")!)
        request.httpMethod = "POST"
        request.timeoutInterval = session.configuration.timeoutIntervalForRequest
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Moves/2026.1 (https://github.com/holgerkrupp/Moves)", forHTTPHeaderField: "User-Agent")
        var components = URLComponents()
        components.queryItems = [URLQueryItem(name: "data", value: query)]
        request.httpBody = components.percentEncodedQuery?.data(using: .utf8)
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.expectedContentLength <= 8 * 1_024 * 1_024 else {
            throw RailwayTrackEvidence.DecodeError.invalidResponse
        }
        var data = Data()
        for try await byte in bytes {
            if data.count.isMultiple(of: 16_384) { try Task.checkCancellation() }
            guard data.count < 8 * 1_024 * 1_024 else { throw RailwayTrackEvidence.DecodeError.oversizedResponse }
            data.append(byte)
        }
        return data
    }
}

/// Keep an area query on the disclosed provider; redirects are unavailable evidence.
private final class RailwayEvidenceRequestDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
