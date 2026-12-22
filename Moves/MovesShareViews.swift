import CoreLocation
import Foundation
import MapKit
import SwiftData
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Share images

enum MovesShareHeatScale {
    static func intensity(frequency: Int, maximum: Int) -> CGFloat {
        guard frequency > 1 else { return 0 }

        // Keep the scale meaningful even when the selected period only contains
        // a few repetitions, while still adapting to periods with much more data.
        let absolute = min(log2(Double(frequency)) / 4, 1)
        let relative: Double
        if maximum > 1 {
            relative = min(log(Double(frequency)) / log(Double(maximum)), 1)
        } else {
            relative = 0
        }
        return CGFloat(min(max(absolute * 0.8 + relative * 0.2, 0), 1))
    }
}

private struct MovesSharePlace: Identifiable, Sendable {
    let id: String
    let title: String
    let visitCount: Int
    let totalDuration: TimeInterval
    let dayCount: Int
    let latitude: Double
    let longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

private struct MovesShareDay: Identifiable, Sendable {
    let id: String
    let date: Date
    let distanceMeters: CLLocationDistance
    let moveDuration: TimeInterval
    let placeCount: Int
    let moveCount: Int
    let activityScore: Double
}

private struct MovesShareTransport: Identifiable, Sendable {
    let mode: TransportMode
    let distanceMeters: CLLocationDistance
    let duration: TimeInterval
    let segmentCount: Int

    var id: String { mode.rawValue }
}

private struct MovesShareTrack: Identifiable, Sendable {
    let id: UUID
    let transportMode: TransportMode
    let coordinates: [CLLocationCoordinate2D]
    /// The straight line below an inferred flight arc, as in the app's map.
    var shadowCoordinates: [CLLocationCoordinate2D] = []

    /// A flight known only by its ends is drawn as an arc over a faint straight
    /// line, like in the app. Recorded flight tracks are kept as they are.
    init(
        id: UUID,
        transportMode: TransportMode,
        coordinates: [CLLocationCoordinate2D],
        usesDetailedRoute: Bool = false
    ) {
        self.id = id
        self.transportMode = transportMode
        if transportMode == .plane, !usesDetailedRoute,
           PlaneRouteGeometry.lacksRecordedTrack(coordinates),
           let start = coordinates.first, let end = coordinates.last {
            self.coordinates = PlaneRouteGeometry.arcCoordinates(from: coordinates)
            shadowCoordinates = RouteCoordinateOps.crossesAntimeridian(from: start, to: end)
                ? [] : [start, end]
        } else {
            self.coordinates = coordinates
        }
    }

    init(_ track: MovesShareTrack, coordinates: [CLLocationCoordinate2D]) {
        id = track.id
        transportMode = track.transportMode
        self.coordinates = coordinates
        shadowCoordinates = track.shadowCoordinates
    }
}

private struct MovesShareHeatTrack: Identifiable, Sendable {
    let id: UUID
    let coordinates: [CLLocationCoordinate2D]
    let usageCount: Int
}

private struct MovesShareCalendarDay: Identifiable, Sendable {
    let id: String
    let date: Date
    let placeCoordinates: [CLLocationCoordinate2D]
    let tracks: [MovesShareTrack]
    let placeCount: Int
    let moveCount: Int
    let distanceMeters: CLLocationDistance
}

private struct MovesShareArea: Identifiable, Sendable {
    let id: String
    let title: String
    let visitCount: Int
    let places: [MovesSharePlace]
    let framingPaths: [[CLLocationCoordinate2D]]
}

private struct MovesShareSnapshot: Sendable {
    let periodLabel: String
    let recordedDayCount: Int
    let uniquePlaceCount: Int
    let visitCount: Int
    let moveCount: Int
    let totalDistanceMeters: CLLocationDistance
    let totalMoveDuration: TimeInterval
    let totalStepCount: Int
    let longestMoveMeters: CLLocationDistance
    let busiestWeekday: String?
    let topPlaces: [MovesSharePlace]
    let activeDays: [MovesShareDay]
    let transports: [MovesShareTransport]
    let tracks: [MovesShareTrack]
    let heatTracks: [MovesShareHeatTrack]
    let calendarDays: [MovesShareCalendarDay]
    let areas: [MovesShareArea]

    var hasContent: Bool {
        visitCount > 0 || moveCount > 0
    }

    static func make(
        from timelines: [DayTimeline],
        period: MovesSharePeriod,
        periodStart: Date,
        aggregateTracks: [ShareMapAggregateTrack]? = nil,
        now: Date = .now
    ) -> MovesShareSnapshot {
        let calendar = Calendar.autoupdatingCurrent
        let selectedTimelines: [DayTimeline]
        if period != .forever {
            selectedTimelines = timelines.filter {
                period.contains($0.dayStart, periodStart: periodStart, calendar: calendar)
            }
        } else {
            selectedTimelines = timelines
        }

        let recordedDays = selectedTimelines.filter(\.hasRecordedActivity)
        let allPlaces = selectedTimelines.flatMap(\.places)
        let allMoves = selectedTimelines.flatMap(\.moves)

        struct PlaceAccumulator {
            var title: String
            var titlePriority: Int
            var visits = 0
            var duration: TimeInterval = 0
            var dayKeys = Set<String>()
            var latitude: Double
            var longitude: Double
        }

        var placesByCoordinate: [String: PlaceAccumulator] = [:]
        for place in allPlaces {
            let latitudeBucket = Int((place.latitude * 10_000).rounded())
            let longitudeBucket = Int((place.longitude * 10_000).rounded())
            let key = "\(latitudeBucket)|\(longitudeBucket)"
            let userLabel = place.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let autoLabel = place.autoLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateTitle: String
            let candidatePriority: Int

            if let userLabel, !userLabel.isEmpty {
                candidateTitle = userLabel
                candidatePriority = 2
            } else if let autoLabel, !autoLabel.isEmpty {
                candidateTitle = autoLabel
                candidatePriority = 1
            } else {
                candidateTitle = place.displayTitle
                candidatePriority = 0
            }

            var accumulator = placesByCoordinate[key] ?? PlaceAccumulator(
                title: candidateTitle,
                titlePriority: candidatePriority,
                latitude: place.latitude,
                longitude: place.longitude
            )
            if candidatePriority > accumulator.titlePriority {
                accumulator.title = candidateTitle
                accumulator.titlePriority = candidatePriority
            }
            accumulator.visits += 1
            let fallbackDeparture = min(
                now,
                calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: place.arrivalDate)) ?? now
            )
            accumulator.duration += max((place.departureDate ?? fallbackDeparture).timeIntervalSince(place.arrivalDate), 0)
            accumulator.dayKeys.insert(place.dayTimeline?.dayKey ?? DayTimeline.makeDayKey(for: place.arrivalDate))
            placesByCoordinate[key] = accumulator
        }

        let topPlaces = placesByCoordinate.map { key, value in
            MovesSharePlace(
                id: key,
                title: value.title,
                visitCount: value.visits,
                totalDuration: value.duration,
                dayCount: value.dayKeys.count,
                latitude: value.latitude,
                longitude: value.longitude
            )
        }
        .sorted {
            if $0.visitCount == $1.visitCount {
                if $0.totalDuration == $1.totalDuration {
                    return $0.title.localizedStandardCompare($1.title) == .orderedAscending
                }
                return $0.totalDuration > $1.totalDuration
            }
            return $0.visitCount > $1.visitCount
        }

        let activeDays = recordedDays.map { day in
            let distance = day.moves.reduce(0) { $0 + max($1.distanceMeters, 0) }
            let duration = day.moves.reduce(0) { $0 + max($1.timelineDuration, 0) }
            let score = distance + duration / 4 + Double(day.uniqueLocationCount) * 500 + Double(day.moves.count) * 250
            return MovesShareDay(
                id: day.dayKey,
                date: day.dayStart,
                distanceMeters: distance,
                moveDuration: duration,
                placeCount: day.uniqueLocationCount,
                moveCount: day.moves.count,
                activityScore: score
            )
        }
        .sorted {
            if $0.activityScore == $1.activityScore {
                return $0.date > $1.date
            }
            return $0.activityScore > $1.activityScore
        }

        let transports = TransportMode.allCases.compactMap { mode -> MovesShareTransport? in
            guard mode != .stationary else { return nil }
            let moves = allMoves.filter { $0.transportMode == mode }
            guard !moves.isEmpty else { return nil }
            return MovesShareTransport(
                mode: mode,
                distanceMeters: moves.reduce(0) { $0 + max($1.distanceMeters, 0) },
                duration: moves.reduce(0) { $0 + max($1.timelineDuration, 0) },
                segmentCount: moves.count
            )
        }
        .sorted {
            if $0.distanceMeters == $1.distanceMeters {
                return $0.duration > $1.duration
            }
            return $0.distanceMeters > $1.distanceMeters
        }

        let tracks: [MovesShareTrack]
        if let aggregateTracks {
            tracks = aggregateTracks.map {
                MovesShareTrack(
                    id: $0.id,
                    transportMode: $0.transportMode,
                    coordinates: $0.coordinates,
                    usesDetailedRoute: $0.usesDetailedRoute
                )
            }
        } else if period.buildsTracksDirectly {
            tracks = allMoves.compactMap { move -> MovesShareTrack? in
                let fallback = MoveRouteGeometry.rawCoordinates(for: move)
                let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)
                let coordinates = move.manualRouteCoordinates
                    ?? move.cachedRouteCoordinates(for: signature)
                    ?? fallback
                guard coordinates.count > 1 else { return nil }
                return MovesShareTrack(
                    id: move.id,
                    transportMode: move.transportMode,
                    coordinates: coordinates,
                    usesDetailedRoute: move.usesHighAccuracyRouteTracking
                )
            }
        } else {
            tracks = []
        }

        let heatTracks: [MovesShareHeatTrack]
        if !tracks.isEmpty {
            heatTracks = groupedHeatTracks(from: tracks)
        } else {
            heatTracks = groupedHeatTracks(from: allMoves)
        }

        let calendarDays: [MovesShareCalendarDay]
        if period.includesCalendar {
            let tracksByID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
            calendarDays = recordedDays.map { day in
                MovesShareCalendarDay(
                    id: day.dayKey,
                    date: day.dayStart,
                    placeCoordinates: day.places.map(\.coordinate),
                    tracks: day.moves.compactMap { tracksByID[$0.id] }.map {
                        MovesShareTrack($0, coordinates: downsampled($0.coordinates, maximumCount: 90))
                    },
                    placeCount: day.uniqueLocationCount,
                    moveCount: day.moves.count,
                    distanceMeters: day.moves.reduce(0) { $0 + max($1.distanceMeters, 0) }
                )
            }
        } else {
            calendarDays = []
        }

        let weekdayTotals = Dictionary(grouping: activeDays) { day in
            calendar.component(.weekday, from: day.date)
        }
        let busiestWeekdayNumber = weekdayTotals.max { lhs, rhs in
            let leftScore = lhs.value.reduce(0) { $0 + $1.activityScore }
            let rightScore = rhs.value.reduce(0) { $0 + $1.activityScore }
            return leftScore < rightScore
        }?.key
        let busiestWeekday: String?
        if let weekday = busiestWeekdayNumber {
            let symbols = DateFormatter().weekdaySymbols ?? []
            busiestWeekday = symbols.indices.contains(weekday - 1) ? symbols[weekday - 1] : nil
        } else {
            busiestWeekday = nil
        }

        let periodLabel: String
        if period == .forever {
            let sortedDates = recordedDays.map(\.dayStart).sorted()
            if let first = sortedDates.first, let last = sortedDates.last {
                if calendar.isDate(first, inSameDayAs: last) {
                    periodLabel = first.formatted(.dateTime.day().month(.abbreviated).year())
                } else {
                    periodLabel = "\(first.formatted(.dateTime.day().month(.abbreviated).year())) – \(last.formatted(.dateTime.day().month(.abbreviated).year()))"
                }
            } else {
                periodLabel = "No recorded activity"
            }
        } else {
            periodLabel = period.label(for: periodStart, calendar: calendar)
        }

        return MovesShareSnapshot(
            periodLabel: periodLabel,
            recordedDayCount: recordedDays.count,
            uniquePlaceCount: placesByCoordinate.count,
            visitCount: allPlaces.count,
            moveCount: allMoves.count,
            totalDistanceMeters: allMoves.reduce(0) { $0 + max($1.distanceMeters, 0) },
            totalMoveDuration: allMoves.reduce(0) { $0 + max($1.timelineDuration, 0) },
            totalStepCount: allMoves.compactMap(\.stepCount).reduce(0, +),
            longestMoveMeters: allMoves.map(\.distanceMeters).max() ?? 0,
            busiestWeekday: busiestWeekday,
            topPlaces: topPlaces,
            activeDays: activeDays,
            transports: transports,
            tracks: tracks,
            heatTracks: heatTracks,
            calendarDays: calendarDays,
            areas: busiestAreas(
                places: topPlaces,
                routes: tracks.isEmpty ? heatTracks.map(\.coordinates) : tracks.map(\.coordinates)
            )
        )
    }

    private static func busiestAreas(
        places: [MovesSharePlace],
        routes: [[CLLocationCoordinate2D]]
    ) -> [MovesShareArea] {
        ShareMapAreas.busiest(
            places.map { (coordinate: $0.coordinate, weight: $0.visitCount) },
            limit: 6
        )
        .map { indices in
            let areaPlaces = indices.map { places[$0] }
            // The first index is the most visited place, which names the area.
            let main = areaPlaces[0]
            return MovesShareArea(
                id: main.id,
                title: main.title,
                visitCount: areaPlaces.reduce(0) { $0 + $1.visitCount },
                places: areaPlaces,
                framingPaths: ShareMapAreas.surroundings(of: main.coordinate)
                    + areaPlaces.map { [$0.coordinate] }
                    + routes.flatMap { ShareMapAreas.segments(of: $0, near: main.coordinate) }
            )
        }
    }

    private static func groupedHeatTracks(from moves: [MoveSegment]) -> [MovesShareHeatTrack] {
        struct RouteAccumulator {
            var representative: MoveSegment
            var usageCount: Int
        }

        func coordinateKey(_ coordinate: CLLocationCoordinate2D) -> String {
            let latitude = Int((coordinate.latitude * 1_000).rounded())
            let longitude = Int((coordinate.longitude * 1_000).rounded())
            return "\(latitude):\(longitude)"
        }

        var routes: [String: RouteAccumulator] = [:]
        for move in moves {
            guard let start = move.startPlace?.coordinate,
                  let end = move.endPlace?.coordinate else { continue }
            let endpoints = [coordinateKey(start), coordinateKey(end)].sorted()
            let key = endpoints.joined(separator: "|")
            var route = routes[key] ?? RouteAccumulator(representative: move, usageCount: 0)
            route.usageCount += 1

            let currentBytes = route.representative.manualRouteCoordinatesData?.count
                ?? route.representative.routeCacheCoordinatesData?.count
                ?? 0
            let candidateBytes = move.manualRouteCoordinatesData?.count
                ?? move.routeCacheCoordinatesData?.count
                ?? 0
            if candidateBytes > currentBytes {
                route.representative = move
            }
            routes[key] = route
        }

        return routes.values
            .sorted {
                if $0.usageCount == $1.usageCount {
                    return $0.representative.distanceMeters > $1.representative.distanceMeters
                }
                return $0.usageCount > $1.usageCount
            }
            .prefix(160)
            .compactMap { route -> MovesShareHeatTrack? in
                let move = route.representative
                let fallback = MoveRouteGeometry.rawCoordinates(for: move)
                let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)
                let coordinates = move.manualRouteCoordinates
                    ?? move.cachedRouteCoordinates(for: signature)
                    ?? fallback
                guard coordinates.count > 1 else { return nil }
                return MovesShareHeatTrack(
                    id: move.id,
                    coordinates: downsampled(coordinates, maximumCount: 120),
                    usageCount: route.usageCount
                )
            }
    }

    private static func groupedHeatTracks(from tracks: [MovesShareTrack]) -> [MovesShareHeatTrack] {
        struct RouteAccumulator {
            var representative: MovesShareTrack
            var usageCount: Int
        }

        func coordinateKey(_ coordinate: CLLocationCoordinate2D) -> String {
            let latitude = Int((coordinate.latitude * 1_000).rounded())
            let longitude = Int((coordinate.longitude * 1_000).rounded())
            return "\(latitude):\(longitude)"
        }

        var routes: [String: RouteAccumulator] = [:]
        for track in tracks {
            guard let start = track.coordinates.first,
                  let end = track.coordinates.last else { continue }
            let endpoints = [coordinateKey(start), coordinateKey(end)].sorted()
            let key = endpoints.joined(separator: "|")
            var route = routes[key] ?? RouteAccumulator(representative: track, usageCount: 0)
            route.usageCount += 1
            if track.coordinates.count > route.representative.coordinates.count {
                route.representative = track
            }
            routes[key] = route
        }

        return routes.values
            .sorted {
                if $0.usageCount == $1.usageCount {
                    return $0.representative.coordinates.count > $1.representative.coordinates.count
                }
                return $0.usageCount > $1.usageCount
            }
            .prefix(160)
            .map { route in
                MovesShareHeatTrack(
                    id: route.representative.id,
                    coordinates: downsampled(route.representative.coordinates, maximumCount: 160),
                    usageCount: route.usageCount
                )
            }
    }

    private static func downsampled(
        _ coordinates: [CLLocationCoordinate2D],
        maximumCount: Int
    ) -> [CLLocationCoordinate2D] {
        guard coordinates.count > maximumCount, maximumCount > 1 else { return coordinates }
        let step = Double(coordinates.count - 1) / Double(maximumCount - 1)
        return (0..<maximumCount).map { index in
            coordinates[min(Int((Double(index) * step).rounded()), coordinates.count - 1)]
        }
    }
}

private enum MovesShareDesign: String, CaseIterable, Identifiable {
    case overview
    case places
    case placeMap
    case activeDays
    case transport
    case tracks
    case heatMap
    case areas
    case calendar

    var id: Self { self }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .places: return "Top Places"
        case .placeMap: return "Places Map"
        case .activeDays: return "Active Days"
        case .transport: return "Transport Mix"
        case .tracks: return "All Tracks"
        case .heatMap: return "Heat Map"
        case .areas: return "Busiest Areas"
        case .calendar: return "Calendar"
        }
    }
}

private enum MovesShareMapStyle: String, CaseIterable, Identifiable {
    case standard
    case muted
    case satellite
    case hybrid
    case dark

    var id: Self { self }

    var title: String {
        switch self {
        case .standard: return "Map"
        case .muted: return "Muted"
        case .satellite: return "Satellite"
        case .hybrid: return "Hybrid"
        case .dark: return "Dark"
        }
    }

    var symbolName: String {
        switch self {
        case .standard: return "map"
        case .muted: return "map.fill"
        case .satellite: return "globe.americas.fill"
        case .hybrid: return "square.3.layers.3d"
        case .dark: return "moon.stars.fill"
        }
    }

    var mapType: MKMapType {
        switch self {
        case .standard, .dark: return .standard
        case .muted: return .mutedStandard
        case .satellite: return .satellite
        case .hybrid: return .hybrid
        }
    }

    var interfaceStyle: UIUserInterfaceStyle {
        self == .dark ? .dark : .light
    }
}

private enum MovesShareBackground: String, CaseIterable, Identifiable {
    case moves
    case sunrise
    case midnight
    case rainbow
    case light

    var id: Self { self }

    var title: String {
        switch self {
        case .moves: return "Moves"
        case .sunrise: return "Sunrise"
        case .midnight: return "Midnight"
        case .rainbow: return "Rainbow"
        case .light: return "Light"
        }
    }

    var isLight: Bool { self == .light }
}

private enum MovesShareAspect: String, CaseIterable, Identifiable {
    case portrait
    case square
    case landscape

    var id: Self { self }

    var title: String {
        switch self {
        case .portrait: return "Portrait"
        case .square: return "Square"
        case .landscape: return "Landscape"
        }
    }

    var renderSize: CGSize {
        switch self {
        case .portrait: return CGSize(width: 1080, height: 1920)
        case .square: return CGSize(width: 1080, height: 1080)
        case .landscape: return CGSize(width: 1920, height: 1080)
        }
    }

    /// The space the share card leaves for a map. The map is shown completely, so
    /// a small mismatch only adds a margin around it.
    var mapRenderSize: CGSize {
        switch self {
        case .portrait: return CGSize(width: 944, height: 1_540)
        case .square: return CGSize(width: 976, height: 800)
        case .landscape: return CGSize(width: 1_832, height: 844)
        }
    }

    static let areaSpacing: CGFloat = 16

    /// The grid of the busiest areas collage. Only full grids are used.
    func areaGrid(count: Int) -> (columns: Int, rows: Int) {
        switch (self, count) {
        case (.portrait, ...3): return (1, max(count, 1))
        case (.portrait, 4...5): return (2, 2)
        case (.portrait, _): return (2, 3)
        case (_, ...3): return (max(count, 1), 1)
        case (.landscape, 6...): return (3, 2)
        default: return (2, 2)
        }
    }

    func areaTileSize(count: Int) -> CGSize {
        let grid = areaGrid(count: count)
        return CGSize(
            width: ((mapRenderSize.width - Self.areaSpacing * CGFloat(grid.columns - 1)) / CGFloat(grid.columns)).rounded(.down),
            height: ((mapRenderSize.height - Self.areaSpacing * CGFloat(grid.rows - 1)) / CGFloat(grid.rows)).rounded(.down)
        )
    }

    var calendarMapRenderSize: CGSize {
        switch self {
        case .portrait: return CGSize(width: 220, height: 300)
        case .square: return CGSize(width: 220, height: 190)
        case .landscape: return CGSize(width: 260, height: 190)
        }
    }

    var ratio: CGFloat { renderSize.width / renderSize.height }
}

struct MovesShareGalleryView: View {
    @EnvironmentObject private var importedRouteDataSummary: ImportedRouteDataSummaryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    private let showsDismissButton: Bool
    @State private var selectedPeriod: MovesSharePeriod = .day
    @State private var selectedDate: Date
    @State private var shareTitle = "My Moves"
    @State private var background: MovesShareBackground = .moves
    @State private var aspect: MovesShareAspect = .portrait
    @State private var mapStyle: MovesShareMapStyle = .standard
    @State private var snapshot: MovesShareSnapshot?
    @State private var snapshotDataSignature = ""
    @State private var renderedSignature = ""
    @State private var renderedImages: [MovesShareDesign: UIImage] = [:]
    @State private var cachedCalendarMapImages: [String: UIImage] = [:]
    @State private var cachedCalendarMapSignature = ""
    @State private var selectedDesigns = Set<MovesShareDesign>()
    @State private var isRendering = false
    @State private var renderedCount = 0
    @State private var gpxShareFile: GPXShareFile?
    @State private var isPreparingGPX = false
    @State private var shareRequest: ShareImageRequest?
    @State private var isPreparingShare = false
    @State private var isShowingDatePicker = false

    init(initialDate: Date, showsDismissButton: Bool = true) {
        self.showsDismissButton = showsDismissButton
        _selectedDate = State(initialValue: initialDate)
    }

    private var selectedPeriodStart: Date {
        selectedPeriod.start(for: selectedDate)
    }

    private var effectiveTitle: String {
        let trimmed = shareTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "My Moves" : trimmed
    }

    private var availableDesigns: [MovesShareDesign] {
        snapshot.map { availableDesigns(for: $0) } ?? []
    }

    private func availableDesigns(for snapshot: MovesShareSnapshot) -> [MovesShareDesign] {
        MovesShareDesign.allCases.filter { design in
            switch design {
            case .overview: return snapshot.hasContent
            case .places: return !snapshot.topPlaces.isEmpty
            case .placeMap: return !snapshot.topPlaces.isEmpty
            case .activeDays: return !snapshot.activeDays.isEmpty
            case .transport: return !snapshot.transports.isEmpty
            case .tracks: return selectedPeriod.includesAllTracks && !snapshot.tracks.isEmpty
            case .heatMap: return !snapshot.topPlaces.isEmpty || !snapshot.heatTracks.isEmpty
            case .areas: return !snapshot.areas.isEmpty
            case .calendar: return selectedPeriod.includesCalendar && !snapshot.calendarDays.isEmpty
            }
        }
    }

    private var canMoveToNextPeriod: Bool {
        guard selectedPeriod != .forever else { return false }
        return selectedPeriodStart < selectedPeriod.start(for: .now)
    }

    private var renderSignature: String {
        [
            effectiveTitle,
            background.rawValue,
            aspect.rawValue,
            mapStyle.rawValue,
            currentDataSignature
        ].joined(separator: "|")
    }

    private var currentDataSignature: String {
        "\(selectedPeriod.rawValue)|\(selectedPeriodStart.timeIntervalSinceReferenceDate)"
    }

    private var canShareSelection: Bool {
        !isPreparingShare
            && !selectedDesigns.isEmpty
            && selectedDesigns.allSatisfy { renderedImages[$0] != nil }
    }

    var body: some View {
        List {
            Section {
                Picker("Period", selection: $selectedPeriod) {
                    ForEach(MovesSharePeriod.allCases) { period in
                        Text(period.title).tag(period)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 12) {
                    Button {
                        moveSelectedPeriod(by: -1)
                    } label: {
                        Label(String(""), systemImage: "chevron.left")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Move to previous \(selectedPeriod.singularTitle.lowercased())")
                    .disabled(selectedPeriod == .forever)

                    Spacer(minLength: 8)

                    Button {
                        isShowingDatePicker = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "calendar")
                            Text(selectedPeriod.label(for: selectedPeriodStart))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .disabled(selectedPeriod == .forever)
                    .accessibilityLabel("Jump to Date")

                    Spacer(minLength: 8)

                    Button {
                        moveSelectedPeriod(by: 1)
                    } label: {
                        Label(String(""), systemImage: "chevron.right")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Move to next \(selectedPeriod.singularTitle.lowercased())")
                    .disabled(!canMoveToNextPeriod)
                }
            }

            if snapshot == nil {
                HStack(spacing: 12) {
                    ProgressView()
                    Text("Preparing share images…")
                        .foregroundStyle(.secondary)
                }
            } else if snapshot?.hasContent == false {
                ContentUnavailableView(
                    "No Share Images",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text("There are no recorded places or movements in this time span.")
                )
            } else {
                Section {
                    NavigationLink {
                        MovesShareCustomizeView(
                            title: $shareTitle,
                            background: $background,
                            aspect: $aspect,
                            mapStyle: $mapStyle
                        )
                    } label: {
                        Label("Customize", systemImage: "slider.horizontal.3")
                    }
                } footer: {
                    Text("\(effectiveTitle) · \(aspect.title) · \(background.title) · \(mapStyle.title) map")
                }

                Section {
                    if isRendering {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(
                                value: Double(renderedCount),
                                total: Double(max(availableDesigns.count, 1))
                            )
                            Text("Rendering \(renderedCount) of \(availableDesigns.count) share images")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .padding(.vertical, 4)
                    }

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                        spacing: 12
                    ) {
                        ForEach(availableDesigns) { design in
                            MovesSharePreviewTile(
                                title: design.title,
                                image: renderedImages[design],
                                aspectRatio: aspect.ratio,
                                isSelected: selectedDesigns.contains(design),
                                selectAction: { toggleSelection(design) },
                                shareAction: { share([design]) }
                            )
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Designs")
                } footer: {
                    Text("Tap images to select several, or use the share button on a single design. Statistics are calculated entirely on this device.")
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

                Section {
                    if let gpxShareFile {
                        ShareLink(
                            item: gpxShareFile,
                            subject: Text("Moves · \(selectedPeriod.label(for: selectedPeriodStart))"),
                            message: Text("GPX timeline exported from Moves."),
                            preview: SharePreview(gpxShareFile.filename)
                        ) {
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Share GPX")
                                        .foregroundStyle(.primary)
                                    Text(gpxShareFile.filename)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            } icon: {
                                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    } else if isPreparingGPX {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Preparing GPX export…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Label("No GPX data in this time span", systemImage: "map")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("GPX Track")
                } footer: {
                    Text("Includes the visited locations and movement tracks from the selected time span.")
                }
            }
        }
        .navigationTitle("Share Images")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDismissButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }

            ToolbarItem(placement: .primaryAction) {
                Button {
                    share(Array(selectedDesigns))
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .disabled(!canShareSelection)
                .accessibilityLabel("Share Selected Images")
            }
        }
        .task(id: renderSignature) {
            await renderImages()
        }
        .task(id: currentDataSignature) {
            await prepareGPXShareFile()
        }
        .shareImageSheet($shareRequest)
        .sheet(isPresented: $isShowingDatePicker) {
            MovesJumpToDateView(
                daySummaries: importedRouteDataSummary.daySummaries,
                selectedDate: selectedDate,
                onSelectDate: { selectedDate = $0 },
                onDismiss: { isShowingDatePicker = false }
            )
        }
    }

    private func moveSelectedPeriod(by amount: Int) {
        guard selectedPeriod != .forever else { return }
        selectedDate = selectedPeriod.adding(amount, to: selectedPeriodStart)
    }

    private func toggleSelection(_ design: MovesShareDesign) {
        if selectedDesigns.contains(design) {
            selectedDesigns.remove(design)
        } else {
            selectedDesigns.insert(design)
        }
    }

    private func share(_ designs: [MovesShareDesign]) {
        // Keep the on-screen order, independent of the order of selection.
        let images = MovesShareDesign.allCases.compactMap { design -> (name: String, image: UIImage)? in
            guard designs.contains(design), let image = renderedImages[design] else { return nil }
            return (name: "Moves-\(design.rawValue)", image: image)
        }
        guard !images.isEmpty, !isPreparingShare else { return }
        isPreparingShare = true
        Task {
            shareRequest = await ShareImageRequest.make(images)
            isPreparingShare = false
        }
    }

    @MainActor
    private func prepareGPXShareFile() async {
        gpxShareFile = nil
        isPreparingGPX = true
        defer { isPreparingGPX = false }

        let period = selectedPeriod
        let periodStart = selectedPeriodStart
        let container = modelContext.container
        let work = Task<GPXSharePayload?, Never>.detached(priority: .userInitiated) {
            let worker = MovesShareExportWorker(modelContainer: container)
            return try? await worker.makeGPXPayload(for: period, periodStart: periodStart)
        }
        let payload = await withTaskCancellationHandler(
            operation: { await work.value },
            onCancel: { work.cancel() }
        )
        guard !Task.isCancelled, let payload else { return }
        gpxShareFile = GPXShareFile(data: payload.data, filename: payload.filename)
    }

    @MainActor
    private func renderImages() async {
        let signature = renderSignature
        // Returning from a pushed screen restarts the task; keep finished images.
        guard signature != renderedSignature else { return }
        renderedSignature = ""
        isRendering = false
        renderedImages = [:]

        let dataSignature = currentDataSignature
        if snapshotDataSignature != dataSignature {
            snapshot = nil
        }
        // Let navigation and period changes finish before any work starts.
        try? await Task.sleep(for: .milliseconds(150))
        if Task.isCancelled { return }

        let currentSnapshot: MovesShareSnapshot
        if snapshotDataSignature == dataSignature, let snapshot {
            currentSnapshot = snapshot
        } else {
            guard let loaded = await loadSnapshot(), !Task.isCancelled else { return }
            currentSnapshot = loaded
            snapshot = loaded
            snapshotDataSignature = dataSignature
        }
        let designs = availableDesigns(for: currentSnapshot)
        selectedDesigns.formIntersection(Set(designs))
        renderedCount = 0
        isRendering = !designs.isEmpty

        var images: [MovesShareDesign: UIImage] = [:]
        for design in designs {
            if Task.isCancelled { return }
            var mapImage: UIImage? = nil
            var calendarMapImages: [String: UIImage] = [:]
            var areaImages: [String: UIImage] = [:]
            switch design {
            case .placeMap:
                mapImage = await MovesShareMapRenderer.render(
                    snapshot: currentSnapshot,
                    design: .places,
                    size: aspect.mapRenderSize,
                    mapStyle: mapStyle
                )
            case .tracks:
                mapImage = await MovesShareMapRenderer.render(
                    snapshot: currentSnapshot,
                    design: .tracks,
                    size: aspect.mapRenderSize,
                    mapStyle: mapStyle
                )
            case .heatMap:
                mapImage = await MovesShareMapRenderer.render(
                    snapshot: currentSnapshot,
                    design: .heatMap,
                    size: aspect.mapRenderSize,
                    mapStyle: mapStyle
                )
            case .areas:
                let grid = aspect.areaGrid(count: currentSnapshot.areas.count)
                areaImages = await MovesShareMapRenderer.renderAreas(
                    Array(currentSnapshot.areas.prefix(grid.columns * grid.rows)),
                    snapshot: currentSnapshot,
                    size: aspect.areaTileSize(count: currentSnapshot.areas.count),
                    mapStyle: mapStyle
                )
            case .calendar:
                let calendarMapSignature = [dataSignature, aspect.rawValue, mapStyle.rawValue]
                    .joined(separator: "|")
                if cachedCalendarMapSignature == calendarMapSignature {
                    calendarMapImages = cachedCalendarMapImages
                } else {
                    calendarMapImages = await MovesShareMapRenderer.renderCalendarDays(
                        currentSnapshot.calendarDays,
                        size: aspect.calendarMapRenderSize,
                        mapStyle: mapStyle
                    )
                    if Task.isCancelled { return }
                    cachedCalendarMapImages = calendarMapImages
                    cachedCalendarMapSignature = calendarMapSignature
                }
            case .overview, .places, .activeDays, .transport:
                mapImage = nil
            }
            if Task.isCancelled { return }
            let renderer = ImageRenderer(
                content: MovesShareCard(
                    snapshot: currentSnapshot,
                    design: design,
                    title: effectiveTitle,
                    background: background,
                    aspect: aspect,
                    mapImage: mapImage,
                    calendarMapImages: calendarMapImages,
                    areaImages: areaImages
                )
            )
            renderer.scale = 1
            if let image = renderer.uiImage {
                images[design] = image
                renderedImages = images
            }
            renderedCount += 1
            // A short pause, not only a yield, so taps and transitions stay smooth.
            try? await Task.sleep(for: .milliseconds(30))
        }

        if Task.isCancelled { return }
        isRendering = false
        renderedSignature = signature
    }

    /// Fetches and summarizes the timeline on a background model actor.
    private func loadSnapshot() async -> MovesShareSnapshot? {
        let period = selectedPeriod
        let periodStart = selectedPeriodStart
        let container = modelContext.container
        let worker = await makeBackgroundWorker { MovesShareExportWorker(modelContainer: container) }

        if ShareMapAggregateStore.supports(period),
           !(await worker.hasCachedTracks(for: period, periodStart: periodStart)) {
            await ShareMapAggregateBuilder.refresh(period: period, periodStart: periodStart, in: container)
            if Task.isCancelled { return nil }
        }
        return try? await inBackground {
            try await worker.makeSnapshot(for: period, periodStart: periodStart)
        }
    }
}

private struct GPXSharePayload: Sendable {
    let data: Data
    let filename: String
}

/// Confines the background export's SwiftData fetch to a model actor.
@ModelActor
private actor MovesShareExportWorker {
    func hasCachedTracks(for period: MovesSharePeriod, periodStart: Date) -> Bool {
        ShareMapAggregateStore.cachedTracks(for: period, periodStart: periodStart, in: modelContext) != nil
    }

    func makeSnapshot(
        for period: MovesSharePeriod,
        periodStart: Date
    ) throws -> MovesShareSnapshot {
        var descriptor = FetchDescriptor<DayTimeline>(
            sortBy: [SortDescriptor(\.dayStart, order: .forward)]
        )
        if let interval = period.dateInterval(containing: periodStart) {
            let start = interval.start
            let end = interval.end
            descriptor.predicate = #Predicate { $0.dayStart >= start && $0.dayStart < end }
        }
        let aggregateTracks = ShareMapAggregateStore.supports(period)
            ? ShareMapAggregateStore.cachedTracks(for: period, periodStart: periodStart, in: modelContext)
            : nil
        return MovesShareSnapshot.make(
            from: try modelContext.fetch(descriptor),
            period: period,
            periodStart: periodStart,
            aggregateTracks: aggregateTracks
        )
    }

    func makeGPXPayload(
        for period: MovesSharePeriod,
        periodStart: Date
    ) throws -> GPXSharePayload? {
        let descriptor = FetchDescriptor<DayTimeline>(
            sortBy: [SortDescriptor(\.dayStart, order: .forward)]
        )
        let timelines = try modelContext.fetch(descriptor)
        let days = timelines.filter { day in
            (period == .forever || period.contains(day.dayStart, periodStart: periodStart))
                && (!day.places.isEmpty || !day.moves.isEmpty)
        }
        guard !days.isEmpty,
              let payload = TimelineExporter.makePayload(
                  days: days,
                  format: .gpx,
                  fileStem: period.gpxFileStem(for: periodStart)
              ) else {
            return nil
        }
        return GPXSharePayload(data: payload.data, filename: payload.filename)
    }
}

private struct MovesShareCustomizeView: View {
    @Binding var title: String
    @Binding var background: MovesShareBackground
    @Binding var aspect: MovesShareAspect
    @Binding var mapStyle: MovesShareMapStyle

    var body: some View {
        Form {
            Section("Share Image Title") {
                TextField("Title", text: $title)
                Button("Reset to Default") { title = "My Moves" }
            }

            Section("Aspect Ratio") {
                Picker("Aspect Ratio", selection: $aspect) {
                    ForEach(MovesShareAspect.allCases) { aspect in
                        Text(aspect.title).tag(aspect)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section {
                ForEach(MovesShareMapStyle.allCases) { option in
                    Button {
                        mapStyle = option
                    } label: {
                        Label(option.title, systemImage: option.symbolName)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .overlay(alignment: .trailing) {
                                if mapStyle == option {
                                    Image(systemName: "checkmark")
                                        .font(.body.weight(.semibold))
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(mapStyle == option ? Color.accentColor : Color.primary)
                }
            } header: {
                Text("Map Style")
            } footer: {
                Text("Used by Places Map, All Tracks, Heat Map, Busiest Areas, and Calendar.")
            }

            Section("Background") {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(MovesShareBackground.allCases) { option in
                        Button {
                            background = option
                        } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                MovesShareBackgroundView(background: option)
                                    .frame(height: 70)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .stroke(
                                                background == option ? Color.accentColor : Color.secondary.opacity(0.25),
                                                lineWidth: background == option ? 3 : 1
                                            )
                                    }

                                Label(
                                    option.title,
                                    systemImage: background == option ? "checkmark.circle.fill" : "circle"
                                )
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(background == option ? Color.accentColor : Color.primary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .navigationTitle("Customize")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct MovesSharePreviewTile: View {
    let title: String
    let image: UIImage?
    let aspectRatio: CGFloat
    let isSelected: Bool
    let selectAction: () -> Void
    let shareAction: () -> Void

    var body: some View {
        VStack(spacing: 7) {
            Button(action: selectAction) {
                ZStack(alignment: .topTrailing) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.secondary.opacity(0.12))

                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                        } else {
                            ProgressView()
                        }
                    }
                    .aspectRatio(aspectRatio, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.9), isSelected ? Color.accentColor : Color.black.opacity(0.35))
                        .padding(7)
                }
                .padding(7)
                .background(
                    isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: isSelected ? 2.5 : 1)
                }
            }
            .buttonStyle(.plain)

            HStack(spacing: 4) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)

                Spacer(minLength: 2)

                Button(action: shareAction) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
                .disabled(image == nil)
                .accessibilityLabel("Share \(title)")
            }
            .padding(.horizontal, 3)
        }
    }
}

struct MovesActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct MovesShareBackgroundView: View {
    let background: MovesShareBackground

    var body: some View {
        switch background {
        case .moves:
            LinearGradient(
                colors: [
                    Color(red: 0.03, green: 0.16, blue: 0.18),
                    Color(red: 0.03, green: 0.32, blue: 0.29),
                    Color(red: 0.93, green: 0.40, blue: 0.16)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .sunrise:
            LinearGradient(
                colors: [
                    Color(red: 0.25, green: 0.08, blue: 0.30),
                    Color(red: 0.79, green: 0.20, blue: 0.28),
                    Color(red: 1.00, green: 0.68, blue: 0.25)
                ],
                startPoint: .top,
                endPoint: .bottomTrailing
            )
        case .midnight:
            LinearGradient(
                colors: [
                    Color(red: 0.02, green: 0.03, blue: 0.09),
                    Color(red: 0.04, green: 0.12, blue: 0.24),
                    Color(red: 0.14, green: 0.08, blue: 0.28)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .rainbow:
            LinearGradient(
                colors: [.pink, .orange, .yellow, .green, .cyan, .blue, .purple],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .light:
            LinearGradient(
                colors: [
                    Color(red: 0.96, green: 0.98, blue: 0.97),
                    Color(red: 0.88, green: 0.95, blue: 0.93),
                    Color(red: 1.00, green: 0.93, blue: 0.83)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

private enum MovesShareMapDesign: Equatable {
    case places
    case tracks
    case heatMap
}

/// Not main-actor isolated: snapshots and drawing run in the background.
private enum MovesShareMapRenderer {
    static func render(
        snapshot: MovesShareSnapshot,
        design: MovesShareMapDesign,
        size: CGSize,
        mapStyle: MovesShareMapStyle
    ) async -> UIImage? {
        var paths = snapshot.topPlaces.map { [$0.coordinate] }
        switch design {
        case .places:
            break
        case .tracks:
            paths += snapshot.tracks.map(\.coordinates)
        case .heatMap:
            paths += snapshot.heatTracks.map(\.coordinates)
        }

        return await renderMap(
            paths: paths,
            maximumSize: size,
            mapStyle: mapStyle,
            showsBuildings: mapStyle != .satellite
        ) { frame, context in
            if design == .tracks {
                drawTracks(snapshot.tracks, on: frame, context: context)
            }
            if design == .heatMap {
                drawHeatMap(
                    tracks: snapshot.heatTracks,
                    places: snapshot.topPlaces,
                    on: frame,
                    context: context
                )
            } else {
                drawPlaces(
                    snapshot.topPlaces,
                    on: frame,
                    context: context,
                    showsLabels: design == .places
                )
            }
        }
    }

    private static func renderMap(
        paths: [[CLLocationCoordinate2D]],
        maximumSize: CGSize,
        mapStyle: MovesShareMapStyle,
        showsBuildings: Bool,
        overlay: (ShareMapFrame, CGContext) -> Void
    ) async -> UIImage? {
        guard let frame = ShareMapFrame.fitting(paths: paths, maximumSize: maximumSize),
              let base = try? await ShareMapSnapshotter.image(
                  frame: frame,
                  mapType: mapStyle.mapType,
                  interfaceStyle: mapStyle.interfaceStyle,
                  showsBuildings: showsBuildings
              ) else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        var image: UIImage?
        // Resolve label colors for the map's appearance, not the device's.
        UITraitCollection(userInterfaceStyle: mapStyle.interfaceStyle).performAsCurrent {
            image = UIGraphicsImageRenderer(size: frame.size, format: format).image { renderContext in
                base.draw(at: .zero)
                overlay(frame, renderContext.cgContext)
            }
        }
        return image
    }

    static func renderAreas(
        _ areas: [MovesShareArea],
        snapshot: MovesShareSnapshot,
        size: CGSize,
        mapStyle: MovesShareMapStyle
    ) async -> [String: UIImage] {
        var images: [String: UIImage] = [:]
        for area in areas {
            if Task.isCancelled { return images }
            images[area.id] = await renderMap(
                paths: area.framingPaths,
                maximumSize: size,
                mapStyle: mapStyle,
                showsBuildings: mapStyle != .satellite
            ) { frame, context in
                drawTracks(snapshot.tracks, on: frame, context: context)
                drawPlaces(area.places, on: frame, context: context, showsLabels: false)
            }
        }
        return images
    }

    static func renderCalendarDays(
        _ days: [MovesShareCalendarDay],
        size: CGSize,
        mapStyle: MovesShareMapStyle
    ) async -> [String: UIImage] {
        var images: [String: UIImage] = [:]

        for day in days {
            if Task.isCancelled { return images }
            if let image = await renderCalendarDay(day, size: size, mapStyle: mapStyle) {
                images[day.id] = image
            }
            await Task.yield()
        }

        return images
    }

    private static func renderCalendarDay(
        _ day: MovesShareCalendarDay,
        size: CGSize,
        mapStyle: MovesShareMapStyle
    ) async -> UIImage? {
        await renderMap(
            paths: day.tracks.map(\.coordinates) + day.placeCoordinates.map { [$0] },
            maximumSize: size,
            mapStyle: mapStyle,
            showsBuildings: false
        ) { frame, context in
            drawCalendarTracks(day.tracks, on: frame, context: context)
            drawCalendarPlaces(day.placeCoordinates, on: frame, context: context)
        }
    }

    private enum HeatLayer: CaseIterable {
        case yellow
        case orange
        case red
    }

    private struct HeatPath {
        let path: CGPath
        let intensity: CGFloat
    }

    private struct HeatPoint {
        let point: CGPoint
        let intensity: CGFloat
    }

    private static func drawHeatMap(
        tracks: [MovesShareHeatTrack],
        places: [MovesSharePlace],
        on frame: ShareMapFrame,
        context: CGContext
    ) {
        let maximumUsage = max(tracks.map(\.usageCount).max() ?? 1, 1)
        let paths = tracks
            .sorted(by: { $0.usageCount < $1.usageCount })
            .compactMap { track -> HeatPath? in
                guard track.coordinates.count > 1 else { return nil }
                return HeatPath(
                    path: frame.path(for: track.coordinates),
                    intensity: MovesShareHeatScale.intensity(
                        frequency: track.usageCount,
                        maximum: maximumUsage
                    )
                )
            }

        let maximumVisits = max(places.map(\.visitCount).max() ?? 1, 1)
        let canvas = CGRect(origin: .zero, size: frame.size)
        let points = places
            .sorted(by: { $0.visitCount < $1.visitCount })
            .compactMap { place -> HeatPoint? in
                let point = frame.point(for: place.coordinate)
                guard canvas.insetBy(dx: -80, dy: -80).contains(point) else { return nil }
                return HeatPoint(
                    point: point,
                    intensity: MovesShareHeatScale.intensity(
                        frequency: place.visitCount,
                        maximum: maximumVisits
                    )
                )
            }

        context.saveGState()
        defer { context.restoreGState() }
        context.setLineCap(.round)
        context.setLineJoin(.round)

        // Composite the full heat map one color at a time. Drawing red last keeps
        // hot routes and places above every softer yellow/orange halo.
        for layer in HeatLayer.allCases {
            for path in paths {
                strokeHeatPath(path, layer: layer, context: context)
            }
            for point in points {
                drawHeatPoint(point, layer: layer, context: context)
            }
        }
    }

    private static func strokeHeatPath(
        _ heatPath: HeatPath,
        layer: HeatLayer,
        context: CGContext
    ) {
        let color: UIColor
        let width: CGFloat
        switch layer {
        case .yellow:
            color = .systemYellow.withAlphaComponent(0.24 - heatPath.intensity * 0.06)
            width = 36 + heatPath.intensity * 10
        case .orange:
            color = .systemOrange.withAlphaComponent(0.55 * pow(heatPath.intensity, 0.8))
            width = 19 + heatPath.intensity * 9
        case .red:
            color = .systemRed.withAlphaComponent(0.72 * pow(heatPath.intensity, 1.8))
            width = 5 + heatPath.intensity * 10
        }
        context.addPath(heatPath.path)
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(width)
        context.strokePath()
    }

    private static func drawHeatPoint(
        _ heatPoint: HeatPoint,
        layer: HeatLayer,
        context: CGContext
    ) {
        let color: UIColor
        let radiusScale: CGFloat
        switch layer {
        case .yellow:
            color = .systemYellow.withAlphaComponent(0.24 - heatPoint.intensity * 0.06)
            radiusScale = 1
        case .orange:
            color = .systemOrange.withAlphaComponent(0.62 * pow(heatPoint.intensity, 0.85))
            radiusScale = 0.64
        case .red:
            color = .systemRed.withAlphaComponent(0.78 * pow(heatPoint.intensity, 1.9))
            radiusScale = 0.34
        }
        let radius = (30 + heatPoint.intensity * 44) * radiusScale
        let colors = [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors,
            locations: [0, 1]
        ) else { return }
        context.drawRadialGradient(
            gradient,
            startCenter: heatPoint.point,
            startRadius: 0,
            endCenter: heatPoint.point,
            endRadius: radius,
            options: [.drawsAfterEndLocation]
        )
    }

    private static func drawTracks(
        _ tracks: [MovesShareTrack],
        on frame: ShareMapFrame,
        context: CGContext
    ) {
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for track in tracks where track.coordinates.count > 1 {
            let path = frame.path(for: track.coordinates)

            if track.shadowCoordinates.count > 1 {
                context.addPath(frame.path(for: track.shadowCoordinates))
                context.setStrokeColor(trackColor(for: track.transportMode).withAlphaComponent(0.32).cgColor)
                context.setLineWidth(4)
                context.strokePath()
            }

            context.addPath(path)
            context.setStrokeColor(UIColor.black.withAlphaComponent(0.32).cgColor)
            context.setLineWidth(12)
            context.strokePath()

            context.addPath(path)
            context.setStrokeColor(trackColor(for: track.transportMode).cgColor)
            context.setLineWidth(7)
            context.strokePath()
        }
    }

    private static func drawCalendarTracks(
        _ tracks: [MovesShareTrack],
        on frame: ShareMapFrame,
        context: CGContext
    ) {
        context.saveGState()
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for track in tracks where track.coordinates.count > 1 {
            let path = frame.path(for: track.coordinates)

            if track.shadowCoordinates.count > 1 {
                context.addPath(frame.path(for: track.shadowCoordinates))
                context.setStrokeColor(trackColor(for: track.transportMode).withAlphaComponent(0.32).cgColor)
                context.setLineWidth(2.5)
                context.strokePath()
            }

            context.addPath(path)
            context.setStrokeColor(UIColor.black.withAlphaComponent(0.42).cgColor)
            context.setLineWidth(6)
            context.strokePath()

            context.addPath(path)
            context.setStrokeColor(trackColor(for: track.transportMode).cgColor)
            context.setLineWidth(3.5)
            context.strokePath()
        }
        context.restoreGState()
    }

    private static func drawCalendarPlaces(
        _ coordinates: [CLLocationCoordinate2D],
        on frame: ShareMapFrame,
        context: CGContext
    ) {
        let canvas = CGRect(origin: .zero, size: frame.size)

        for coordinate in coordinates {
            let point = frame.point(for: coordinate)
            guard canvas.insetBy(dx: -8, dy: -8).contains(point) else { continue }
            context.setFillColor(UIColor.white.withAlphaComponent(0.96).cgColor)
            context.fillEllipse(in: CGRect(x: point.x - 6, y: point.y - 6, width: 12, height: 12))
            context.setFillColor(UIColor.systemOrange.cgColor)
            context.fillEllipse(in: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8))
        }
    }

    private static func drawPlaces(
        _ places: [MovesSharePlace],
        on frame: ShareMapFrame,
        context: CGContext,
        showsLabels: Bool
    ) {
        let canvas = CGRect(origin: .zero, size: frame.size)
        let markerRadius: CGFloat = showsLabels ? 13 : 9

        for (index, place) in places.reversed().enumerated() {
            let point = frame.point(for: place.coordinate)
            guard canvas.insetBy(dx: -markerRadius, dy: -markerRadius).contains(point) else { continue }

            context.setFillColor(UIColor.white.withAlphaComponent(0.96).cgColor)
            context.fillEllipse(in: CGRect(
                x: point.x - markerRadius - 3,
                y: point.y - markerRadius - 3,
                width: (markerRadius + 3) * 2,
                height: (markerRadius + 3) * 2
            ))
            context.setFillColor(UIColor.systemOrange.cgColor)
            context.fillEllipse(in: CGRect(
                x: point.x - markerRadius,
                y: point.y - markerRadius,
                width: markerRadius * 2,
                height: markerRadius * 2
            ))

            let originalIndex = places.count - index - 1
            if showsLabels, originalIndex < 6 {
                drawLabel(place.title, near: point, in: canvas, context: context)
            }
        }
    }

    private static func drawLabel(
        _ text: String,
        near point: CGPoint,
        in canvas: CGRect,
        context: CGContext
    ) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 20, weight: .semibold),
            .foregroundColor: UIColor.label
        ]
        let constrainedText = String(text.prefix(32))
        let textSize = (constrainedText as NSString).size(withAttributes: attributes)
        let labelSize = CGSize(width: textSize.width + 20, height: textSize.height + 12)
        var origin = CGPoint(x: point.x + 19, y: point.y - labelSize.height / 2)
        if origin.x + labelSize.width > canvas.maxX - 8 {
            origin.x = point.x - labelSize.width - 19
        }
        origin.y = min(max(origin.y, canvas.minY + 8), canvas.maxY - labelSize.height - 8)
        let labelRect = CGRect(origin: origin, size: labelSize)

        context.setFillColor(UIColor.systemBackground.withAlphaComponent(0.92).cgColor)
        context.addPath(UIBezierPath(roundedRect: labelRect, cornerRadius: 10).cgPath)
        context.fillPath()
        (constrainedText as NSString).draw(
            at: CGPoint(x: labelRect.minX + 10, y: labelRect.minY + 6),
            withAttributes: attributes
        )
    }

    private static func trackColor(for mode: TransportMode) -> UIColor {
        switch mode {
        case .stationary, .unknown: return .systemGray
        case .walking: return .systemGreen
        case .running: return .systemOrange
        case .swimming: return .systemCyan
        case .cycling: return .systemTeal
        case .automotive: return .systemBlue
        case .motorcycle: return .systemBlue
        case .train: return .systemPurple
        case .plane: return .systemIndigo
        case .boat: return .systemMint
        }
    }
}

private struct MovesShareCard: View {
    let snapshot: MovesShareSnapshot
    let design: MovesShareDesign
    let title: String
    let background: MovesShareBackground
    let aspect: MovesShareAspect
    let mapImage: UIImage?
    let calendarMapImages: [String: UIImage]
    let areaImages: [String: UIImage]

    private var primary: Color { background.isLight ? .black : .white }
    private var secondary: Color { primary.opacity(background.isLight ? 0.62 : 0.76) }
    private var scale: CGFloat {
        switch aspect {
        case .portrait: return 1
        case .square: return 0.76
        case .landscape: return 0.64
        }
    }
    private var padding: CGFloat { max(68 * scale, 42) }
    private var contentWidth: CGFloat { aspect.renderSize.width - padding * 2 }
    private var contentHeight: CGFloat { aspect.renderSize.height - padding * 2 }

    var body: some View {
        ZStack {
            MovesShareBackgroundView(background: background)

            VStack(alignment: .leading, spacing: scaled(36, minimum: 18)) {
                header

                Group {
                    switch design {
                    case .overview:
                        overviewContent
                    case .places:
                        placesContent
                    case .placeMap, .tracks, .heatMap:
                        mapContent
                    case .areas:
                        areasContent
                    case .calendar:
                        calendarContent
                    case .activeDays:
                        activeDaysContent
                    case .transport:
                        transportContent
                    }
                }
                .frame(width: contentWidth)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .clipped()

                footer
            }
            .frame(width: contentWidth, height: contentHeight, alignment: .topLeading)
        }
        .frame(width: aspect.renderSize.width, height: aspect.renderSize.height)
        .clipped()
        .foregroundStyle(primary)
    }

    private func scaled(_ value: CGFloat, minimum: CGFloat = 0) -> CGFloat {
        max(value * scale, minimum)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: scaled(22, minimum: 12)) {
            VStack(alignment: .leading, spacing: scaled(8, minimum: 5)) {
                Text(title)
                    .font(.system(size: scaled(68, minimum: 38), weight: .black, design: .rounded))
                    .lineLimit(2)
                    .minimumScaleFactor(0.65)

                Text((design == .calendar ? snapshot.periodLabel : design.title).uppercased())
                    .font(.system(size: scaled(23, minimum: 14), weight: .bold, design: .rounded))
                    .tracking(scaled(2.2, minimum: 1.2))
                    .foregroundStyle(secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            Image("M")
                .font(.system(size: scaled(48, minimum: 29), weight: .bold))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(Color("AccentColor"))
                .frame(width: scaled(82, minimum: 50), height: scaled(82, minimum: 50))
                .background(primary.opacity(0.15), in: Circle())
                .overlay { Circle().stroke(primary.opacity(0.22), lineWidth: 2) }
                .fixedSize()
        }
        .frame(width: contentWidth, alignment: .leading)
        .clipped()
    }

    private var overviewContent: some View {
        VStack(alignment: .leading, spacing: scaled(34, minimum: 16)) {
            HStack(spacing: scaled(18, minimum: 10)) {
                metricTile(value: distanceText(snapshot.totalDistanceMeters), label: "distance")
                metricTile(value: "\(snapshot.uniquePlaceCount)", label: "places")
                metricTile(value: "\(snapshot.recordedDayCount)", label: "active days")
            }

            LazyVGrid(
                columns: [GridItem(.flexible()), GridItem(.flexible())],
                spacing: scaled(18, minimum: 10)
            ) {
                detailTile(symbol: "clock.fill", value: durationText(snapshot.totalMoveDuration), label: "moving")
                if snapshot.totalStepCount > 0 {
                    detailTile(symbol: "figure.walk", value: snapshot.totalStepCount.formatted(), label: "recorded steps")
                } else {
                    detailTile(symbol: "arrow.right", value: distanceText(snapshot.longestMoveMeters), label: "longest move")
                }
                detailTile(symbol: "arrow.triangle.swap", value: snapshot.moveCount.formatted(), label: "moves")
                detailTile(symbol: "mappin.and.ellipse", value: snapshot.visitCount.formatted(), label: "visits")
            }

            VStack(spacing: scaled(14, minimum: 8)) {
                if let place = snapshot.topPlaces.first {
                    highlightRow(
                        symbol: "heart.fill",
                        label: "Most visited",
                        value: place.title,
                        detail: "\(place.visitCount) visits"
                    )
                }
                if let day = snapshot.activeDays.first {
                    highlightRow(
                        symbol: "flame.fill",
                        label: "Most active",
                        value: day.date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)),
                        detail: distanceText(day.distanceMeters)
                    )
                }
                if let transport = snapshot.transports.first {
                    highlightRow(
                        symbol: transport.mode.symbolName,
                        label: "Top transport",
                        value: transport.mode.title,
                        detail: distanceText(transport.distanceMeters)
                    )
                }
            }
        }
    }

    private var placesContent: some View {
        let places = Array(snapshot.topPlaces.prefix(aspect == .landscape ? 5 : 7))
        let maximumVisits = max(places.first?.visitCount ?? 1, 1)

        return VStack(alignment: .leading, spacing: scaled(19, minimum: 10)) {
            ForEach(Array(places.enumerated()), id: \.element.id) { index, place in
                rankedBarRow(
                    rank: index + 1,
                    symbol: "mappin.circle.fill",
                    title: place.title,
                    value: "\(place.visitCount) \(place.visitCount == 1 ? "visit" : "visits")",
                    detail: "\(place.dayCount) \(place.dayCount == 1 ? "day" : "days") · \(durationText(place.totalDuration))",
                    progress: Double(place.visitCount) / Double(maximumVisits),
                    color: Color(red: 0.98, green: 0.50, blue: 0.24)
                )
            }
        }
    }

    private var activeDaysContent: some View {
        let days = Array(snapshot.activeDays.prefix(aspect == .landscape ? 5 : 7))
        let maximumScore = max(days.first?.activityScore ?? 1, 1)

        return VStack(alignment: .leading, spacing: scaled(19, minimum: 10)) {
            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                rankedBarRow(
                    rank: index + 1,
                    symbol: "calendar",
                    title: day.date.formatted(.dateTime.weekday(.wide).day().month(.abbreviated).year()),
                    value: distanceText(day.distanceMeters),
                    detail: "\(day.placeCount) places · \(day.moveCount) moves · \(durationText(day.moveDuration))",
                    progress: day.activityScore / maximumScore,
                    color: Color(red: 0.22, green: 0.85, blue: 0.68)
                )
            }
        }
    }

    private var transportContent: some View {
        let transports = Array(snapshot.transports.prefix(aspect == .landscape ? 5 : 7))
        let usesDistance = snapshot.totalDistanceMeters > 0
        let maximum = max(
            transports.map { usesDistance ? $0.distanceMeters : $0.duration }.max() ?? 1,
            1
        )

        return VStack(alignment: .leading, spacing: scaled(26, minimum: 13)) {
            HStack(spacing: scaled(18, minimum: 10)) {
                metricTile(value: distanceText(snapshot.totalDistanceMeters), label: "total distance")
                metricTile(value: durationText(snapshot.totalMoveDuration), label: "time moving")
                metricTile(value: snapshot.busiestWeekday ?? "–", label: "busiest weekday")
            }

            VStack(alignment: .leading, spacing: scaled(19, minimum: 10)) {
                ForEach(Array(transports.enumerated()), id: \.element.id) { index, transport in
                    rankedBarRow(
                        rank: index + 1,
                        symbol: transport.mode.symbolName,
                        title: transport.mode.title,
                        value: distanceText(transport.distanceMeters),
                        detail: "\(transport.segmentCount) segments · \(durationText(transport.duration))",
                        progress: (usesDistance ? transport.distanceMeters : transport.duration) / maximum,
                        color: MovesPalette.transport(transport.mode)
                    )
                }
            }
        }
    }

    private var mapContent: some View {
        Group {
            if let mapImage {
                Image(uiImage: mapImage)
                    .resizable()
                    .aspectRatio(mapImage.size, contentMode: .fit)
            } else {
                Rectangle()
                    .fill(primary.opacity(0.10))
                    .overlay {
                        Image(systemName: "map.fill")
                            .font(.system(size: scaled(90, minimum: 48), weight: .bold))
                            .foregroundStyle(secondary)
                    }
            }
        }
        .overlay(alignment: .topLeading) {
            HStack(spacing: scaled(12, minimum: 8)) {
                if design == .placeMap {
                    mapStatPill(
                        symbol: "mappin.and.ellipse",
                        value: "\(snapshot.uniquePlaceCount) places"
                    )
                    mapStatPill(
                        symbol: "arrow.triangle.2.circlepath",
                        value: "\(snapshot.visitCount) visits"
                    )
                } else if design == .tracks {
                    mapStatPill(
                        symbol: "point.topleft.down.to.point.bottomright.curvepath",
                        value: "\(snapshot.tracks.count) tracks"
                    )
                    mapStatPill(
                        symbol: "arrow.left.and.right",
                        value: distanceText(snapshot.totalDistanceMeters)
                    )
                } else {
                    mapStatPill(
                        symbol: "flame.fill",
                        value: "\(snapshot.visitCount) visits"
                    )
                    mapStatPill(
                        symbol: "point.topleft.down.to.point.bottomright.curvepath",
                        value: "\(snapshot.moveCount) routes"
                    )
                }
            }
            .fixedSize(horizontal: true, vertical: true)
            .padding(.leading, scaled(30, minimum: 18))
            .padding(.top, scaled(30, minimum: 18))
        }
        .clipShape(RoundedRectangle(cornerRadius: scaled(30, minimum: 18), style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: scaled(30, minimum: 18), style: .continuous)
                .stroke(.white.opacity(0.55), lineWidth: scaled(3, minimum: 2))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var areasContent: some View {
        let grid = aspect.areaGrid(count: snapshot.areas.count)
        let size = aspect.areaTileSize(count: snapshot.areas.count)

        return Grid(horizontalSpacing: MovesShareAspect.areaSpacing, verticalSpacing: MovesShareAspect.areaSpacing) {
            ForEach(0..<grid.rows, id: \.self) { row in
                GridRow {
                    ForEach(snapshot.areas.dropFirst(row * grid.columns).prefix(grid.columns)) { area in
                        areaTile(area, size: size)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func areaTile(_ area: MovesShareArea, size: CGSize) -> some View {
        let shape = RoundedRectangle(cornerRadius: scaled(24, minimum: 15), style: .continuous)

        return Group {
            if let image = areaImages[area.id] {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(primary.opacity(0.10))
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(alignment: .topLeading) {
            mapStatPill(
                symbol: "mappin.and.ellipse",
                value: "\(area.visitCount) \(area.visitCount == 1 ? "visit" : "visits") · \(area.title)"
            )
            .padding(scaled(16, minimum: 10))
        }
        .clipShape(shape)
        .overlay { shape.stroke(.white.opacity(0.55), lineWidth: scaled(3, minimum: 2)) }
    }

    private var calendarContent: some View {
        let calendar = Calendar.autoupdatingCurrent
        let monthDate = snapshot.calendarDays.first?.date ?? .now
        let monthStart = calendar.date(
            from: calendar.dateComponents([.year, .month], from: monthDate)
        ) ?? monthDate
        let numberOfDays = calendar.range(of: .day, in: .month, for: monthStart)?.count ?? 0
        let firstWeekday = calendar.component(.weekday, from: monthStart)
        let leadingDayCount = (firstWeekday - calendar.firstWeekday + 7) % 7
        let populatedSlotCount = leadingDayCount + numberOfDays
        let slotCount = max(((populatedSlotCount + 6) / 7) * 7, 35)
        let daysByNumber = Dictionary(
            uniqueKeysWithValues: snapshot.calendarDays.map {
                (calendar.component(.day, from: $0.date), $0)
            }
        )
        let weekdaySymbols = calendar.veryShortStandaloneWeekdaySymbols
        let orderedWeekdays = (0..<7).map {
            weekdaySymbols[(calendar.firstWeekday - 1 + $0) % 7]
        }

        return VStack(spacing: calendarGridSpacing) {
            LazyVGrid(columns: calendarColumns, spacing: calendarGridSpacing) {
                ForEach(Array(orderedWeekdays.enumerated()), id: \.offset) { _, symbol in
                    Text(symbol.uppercased())
                        .font(.system(size: scaled(17, minimum: 10), weight: .bold, design: .rounded))
                        .foregroundStyle(secondary)
                        .frame(maxWidth: .infinity)
                }
            }

            LazyVGrid(columns: calendarColumns, spacing: calendarGridSpacing) {
                ForEach(0..<slotCount, id: \.self) { slot in
                    let dayNumber = slot - leadingDayCount + 1
                    if dayNumber >= 1, dayNumber <= numberOfDays {
                        calendarDayCell(dayNumber: dayNumber, day: daysByNumber[dayNumber])
                    } else {
                        Color.clear
                            .frame(height: calendarCellHeight)
                    }
                }
            }
        }
        .frame(width: contentWidth, alignment: .top)
        .padding(.top, aspect == .portrait ? scaled(120) : scaled(18))
    }

    private var calendarColumns: [GridItem] {
        Array(
            repeating: GridItem(.flexible(), spacing: calendarGridSpacing),
            count: 7
        )
    }

    private var calendarGridSpacing: CGFloat {
        scaled(10, minimum: 6)
    }

    private var calendarCellHeight: CGFloat {
        switch aspect {
        case .portrait: return 174
        case .square: return 100
        case .landscape: return 104
        }
    }

    private func calendarDayCell(dayNumber: Int, day: MovesShareCalendarDay?) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: scaled(12, minimum: 7), style: .continuous)
                .fill(primary.opacity(day == nil ? 0.09 : 0.16))

            if let day, let image = calendarMapImages[day.id] {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            }

            if day != nil {
                LinearGradient(
                    colors: [.black.opacity(0.06), .black.opacity(0.12), .black.opacity(0.82)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

            Text(dayNumber.formatted())
                .font(.system(size: scaled(20, minimum: 12), weight: .black, design: .rounded))
                .foregroundStyle(day == nil ? primary : .white)
                .shadow(color: day == nil ? .clear : .black.opacity(0.55), radius: 2, y: 1)
                .padding(scaled(10, minimum: 6))

            if day == nil {
                Text("No activity")
                    .font(.system(size: scaled(11, minimum: 7), weight: .semibold, design: .rounded))
                    .foregroundStyle(secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .padding(scaled(7, minimum: 4))
            } else if let day {
                VStack(alignment: .leading, spacing: scaled(3, minimum: 1)) {
                    Label(
                        "\(day.moveCount) \(day.moveCount == 1 ? "move" : "moves")",
                        systemImage: "point.topleft.down.to.point.bottomright.curvepath"
                    )
                    Label(
                        "\(day.placeCount) \(day.placeCount == 1 ? "place" : "places")",
                        systemImage: "mappin"
                    )
                }
                .font(.system(size: scaled(12, minimum: 7), weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(scaled(9, minimum: 5))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .frame(height: calendarCellHeight)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: scaled(12, minimum: 7), style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: scaled(12, minimum: 7), style: .continuous)
                .stroke(primary.opacity(0.16), lineWidth: 1)
        }
    }

    private func mapStatPill(symbol: String, value: String) -> some View {
        Label(value, systemImage: symbol)
            .font(.system(size: scaled(19, minimum: 12), weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, scaled(17, minimum: 11))
            .padding(.vertical, scaled(11, minimum: 7))
            .background(.black.opacity(0.58), in: Capsule())
    }

    private func metricTile(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: scaled(5, minimum: 3)) {
            Text(value)
                .font(.system(size: scaled(42, minimum: 23), weight: .black, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.58)
            Text(label.uppercased())
                .font(.system(size: scaled(16, minimum: 10), weight: .bold, design: .rounded))
                .tracking(scaled(1.2, minimum: 0.7))
                .foregroundStyle(secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(scaled(22, minimum: 13))
        .background(primary.opacity(background.isLight ? 0.10 : 0.13), in: RoundedRectangle(cornerRadius: scaled(24, minimum: 15)))
        .overlay {
            RoundedRectangle(cornerRadius: scaled(24, minimum: 15))
                .stroke(primary.opacity(0.15), lineWidth: 2)
        }
    }

    private func detailTile(symbol: String, value: String, label: String) -> some View {
        HStack(spacing: scaled(16, minimum: 9)) {
            Image(systemName: symbol)
                .font(.system(size: scaled(29, minimum: 18), weight: .bold))
                .frame(width: scaled(50, minimum: 30), height: scaled(50, minimum: 30))
                .background(primary.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: scaled(2, minimum: 1)) {
                Text(value)
                    .font(.system(size: scaled(28, minimum: 17), weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text(label)
                    .font(.system(size: scaled(17, minimum: 11), weight: .semibold, design: .rounded))
                    .foregroundStyle(secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(scaled(20, minimum: 12))
        .background(primary.opacity(background.isLight ? 0.08 : 0.10), in: RoundedRectangle(cornerRadius: scaled(20, minimum: 13)))
    }

    private func highlightRow(symbol: String, label: String, value: String, detail: String) -> some View {
        HStack(spacing: scaled(17, minimum: 10)) {
            Image(systemName: symbol)
                .font(.system(size: scaled(27, minimum: 17), weight: .bold))
                .frame(width: scaled(52, minimum: 32), height: scaled(52, minimum: 32))
                .background(primary.opacity(0.13), in: Circle())

            Text(label)
                .font(.system(size: scaled(18, minimum: 12), weight: .semibold, design: .rounded))
                .foregroundStyle(secondary)

            Spacer()

            VStack(alignment: .trailing, spacing: scaled(2, minimum: 1)) {
                Text(value)
                    .font(.system(size: scaled(23, minimum: 15), weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                Text(detail)
                    .font(.system(size: scaled(16, minimum: 10), weight: .semibold, design: .rounded))
                    .foregroundStyle(secondary)
            }
        }
        .padding(.horizontal, scaled(20, minimum: 12))
        .padding(.vertical, scaled(15, minimum: 9))
        .background(primary.opacity(background.isLight ? 0.08 : 0.10), in: RoundedRectangle(cornerRadius: scaled(20, minimum: 13)))
    }

    private func rankedBarRow(
        rank: Int,
        symbol: String,
        title: String,
        value: String,
        detail: String,
        progress: Double,
        color: Color
    ) -> some View {
        HStack(spacing: scaled(17, minimum: 10)) {
            Text(verbatim: "\(rank)")
                .font(.system(size: scaled(25, minimum: 16), weight: .black, design: .rounded))
                .frame(width: scaled(42, minimum: 26))

            Image(systemName: symbol)
                .font(.system(size: scaled(27, minimum: 17), weight: .bold))
                .frame(width: scaled(54, minimum: 33), height: scaled(54, minimum: 33))
                .background(color.opacity(background.isLight ? 0.20 : 0.28), in: Circle())

            VStack(alignment: .leading, spacing: scaled(8, minimum: 4)) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.system(size: scaled(25, minimum: 16), weight: .bold, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                    Spacer(minLength: 12)
                    Text(value)
                        .font(.system(size: scaled(22, minimum: 14), weight: .bold, design: .rounded))
                        .lineLimit(1)
                }

                GeometryReader { geometry in
                    Capsule()
                        .fill(primary.opacity(0.12))
                        .overlay(alignment: .leading) {
                            Capsule()
                                .fill(color)
                                .frame(width: max(geometry.size.width * min(max(progress, 0), 1), scaled(10, minimum: 6)))
                        }
                }
                .frame(height: scaled(13, minimum: 8))

                Text(detail)
                    .font(.system(size: scaled(16, minimum: 10), weight: .semibold, design: .rounded))
                    .foregroundStyle(secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, scaled(20, minimum: 12))
        .padding(.vertical, scaled(17, minimum: 9))
        .background(primary.opacity(background.isLight ? 0.08 : 0.10), in: RoundedRectangle(cornerRadius: scaled(22, minimum: 14)))
    }

    private var footer: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(snapshot.periodLabel)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Made with Moves")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .frame(width: contentWidth)
        .clipped()
        .font(.system(size: scaled(18, minimum: 11), weight: .semibold, design: .rounded))
        .foregroundStyle(secondary)
    }

    private func distanceText(_ meters: CLLocationDistance) -> String {
        Measurement(value: max(meters, 0), unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }

    private func durationText(_ duration: TimeInterval) -> String {
        DurationFormatter.text(for: duration)
    }
}
