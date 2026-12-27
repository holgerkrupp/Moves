//
//  MovesStatisticsSearchView.swift
//  Moves
//
//  Search and aggregate statistics for recorded places and journeys.
//

import Foundation
import CoreLocation
import MapKit
import SwiftData
import SwiftUI
import Observation

/// Statistics hold plain values, never managed models: the history is read off the main
/// thread and stays safe to display after a record is deleted. Screens that edit or map
/// a record look it up by ID.
struct StatisticsVisit: Identifiable, Hashable, Sendable {
    let id: UUID
    let arrivalDate: Date
    let departureDate: Date?
    let latitude: Double
    let longitude: Double
    let userLabel: String?
    let regularPlaceName: String?
    let autoLabel: String?
    let comment: String?
    let displayTitle: String

    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }

    init(_ place: VisitPlace) {
        id = place.id
        arrivalDate = place.arrivalDate
        departureDate = place.departureDate
        latitude = place.latitude
        longitude = place.longitude
        userLabel = place.userLabel
        regularPlaceName = place.regularPlaceName
        autoLabel = place.autoLabel
        comment = place.comment
        displayTitle = place.displayTitle
    }
}

struct StatisticsMove: Identifiable, Hashable, Sendable {
    let id: UUID
    let timelineStartDate: Date
    let endDate: Date
    let distanceMeters: Double
    let transportMode: TransportMode
    let isExcludedFromConnectionStatistics: Bool
    let startPlace: StatisticsVisit?
    let endPlace: StatisticsVisit?

    var timelineDuration: TimeInterval { max(endDate.timeIntervalSince(timelineStartDate), 0) }

    init(_ move: MoveSegment, startPlace: StatisticsVisit?, endPlace: StatisticsVisit?) {
        id = move.id
        timelineStartDate = move.timelineStartDate
        endDate = move.endDate
        distanceMeters = move.distanceMeters
        transportMode = move.transportMode
        isExcludedFromConnectionStatistics = move.isExcludedFromConnectionStatistics
        self.startPlace = startPlace
        self.endPlace = endPlace
    }
}

struct MovesLocationSummary: Identifiable, Sendable {
    let id: String
    let title: String
    /// Newest first.
    let visits: [StatisticsVisit]
    let totalDuration: TimeInterval

    var visitCount: Int { visits.count }
    var averageDuration: TimeInterval { visits.isEmpty ? 0 : totalDuration / Double(visits.count) }
    var latestVisit: StatisticsVisit? { visits.first }
}

struct MovesConnectionJourney: Identifiable, Sendable {
    let legs: [StatisticsMove]
    let id: String

    init(legs: [StatisticsMove]) {
        self.legs = legs
        self.id = legs.map { $0.id.uuidString }.joined(separator: "|")
    }

    var startDate: Date { legs.first?.timelineStartDate ?? .distantPast }
    var endDate: Date { legs.last?.endDate ?? startDate }
    var duration: TimeInterval { max(endDate.timeIntervalSince(startDate), 0) }
    var distanceMeters: Double { legs.reduce(0) { $0 + max($1.distanceMeters, 0) } }
    var isDirect: Bool { legs.count == 1 }
    var isExcludedFromStatistics: Bool {
        legs.first?.isExcludedFromConnectionStatistics == true
    }
    var originTitle: String { legs.first?.startPlace?.displayTitle ?? "Unknown place" }
    var destinationTitle: String { legs.last?.endPlace?.displayTitle ?? "Unknown place" }
}

struct MovesConnectionStatistics {
    let journeys: [MovesConnectionJourney]

    init(journeys: [MovesConnectionJourney]) {
        self.journeys = journeys.filter { !$0.isExcludedFromStatistics }
    }

    var minimumJourney: MovesConnectionJourney? {
        journeys.min { $0.duration < $1.duration }
    }

    var maximumJourney: MovesConnectionJourney? {
        journeys.max { $0.duration < $1.duration }
    }

    var minimumDuration: TimeInterval? { minimumJourney?.duration }
    var maximumDuration: TimeInterval? { maximumJourney?.duration }
    var averageDuration: TimeInterval? {
        guard !journeys.isEmpty else { return nil }
        return journeys.reduce(0) { $0 + $1.duration } / Double(journeys.count)
    }
}

struct MovesStatisticsSnapshot: Sendable {
    let locations: [MovesLocationSummary]
    let visits: [StatisticsVisit]
    let moves: [StatisticsMove]

    static let empty = MovesStatisticsSnapshot(locations: [], visits: [], moves: [])

    private init(locations: [MovesLocationSummary], visits: [StatisticsVisit], moves: [StatisticsMove]) {
        self.locations = locations
        self.visits = visits
        self.moves = moves
    }

    init(dayTimelines: [DayTimeline], now: Date = .now) {
        self.init(
            places: dayTimelines.flatMap(\.places),
            moves: dayTimelines.flatMap(\.moves),
            now: now
        )
    }

    /// Endpoints of the given moves count as visits even if no day lists them.
    init(places: [VisitPlace], moves: [MoveSegment], now: Date = .now) {
        var visitsByID: [UUID: StatisticsVisit] = [:]
        func visit(_ place: VisitPlace) -> StatisticsVisit {
            if let known = visitsByID[place.id] { return known }
            let value = StatisticsVisit(place)
            visitsByID[place.id] = value
            return value
        }
        for place in places { _ = visit(place) }
        var movesByID: [UUID: StatisticsMove] = [:]
        for move in moves {
            movesByID[move.id] = StatisticsMove(
                move,
                startPlace: move.startPlace.map(visit),
                endPlace: move.endPlace.map(visit)
            )
        }
        self = Self.makeSnapshot(visitsByID: visitsByID, movesByID: movesByID, now: now)
    }

    private static func makeSnapshot(
        visitsByID: [UUID: StatisticsVisit],
        movesByID: [UUID: StatisticsMove],
        now: Date
    ) -> Self {
        let allVisits = visitsByID.values.sorted { $0.arrivalDate > $1.arrivalDate }
        let groupedVisits = Dictionary(grouping: allVisits, by: Self.locationKey)

        let locations = groupedVisits.map { key, grouped in
            // `allVisits` is already sorted, and Dictionary(grouping:) preserves the
            // source order in each value array. Avoid sorting every location again.
            let sortedVisits = grouped
            let totalDuration = sortedVisits.reduce(0) { partial, visit in
                let departure = min(visit.departureDate ?? now, now)
                return partial + max(departure.timeIntervalSince(visit.arrivalDate), 0)
            }
            return MovesLocationSummary(
                id: key,
                title: sortedVisits.first?.displayTitle ?? "Unknown place",
                visits: sortedVisits,
                totalDuration: totalDuration
            )
        }
        .sorted {
            if $0.visitCount != $1.visitCount { return $0.visitCount > $1.visitCount }
            if $0.totalDuration != $1.totalDuration { return $0.totalDuration > $1.totalDuration }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }

        let sortedMoves = movesByID.values.sorted { $0.timelineStartDate < $1.timelineStartDate }

        return Self(
            locations: locations,
            visits: allVisits,
            moves: sortedMoves
        )
    }

    func journeys(
        from originKey: String,
        to destinationKey: String,
        includingIndirect: Bool,
        maximumIntermediateStop: TimeInterval = 12 * 60 * 60,
        maximumLegCount: Int = 8
    ) -> [MovesConnectionJourney] {
        guard originKey != destinationKey, maximumLegCount > 0 else { return [] }

        var results: [MovesConnectionJourney] = []
        for startIndex in moves.indices {
            let firstMove = moves[startIndex]
            guard Self.locationKey(firstMove.startPlace) == originKey else { continue }

            var legs = [firstMove]
            guard let firstDestination = Self.locationKey(firstMove.endPlace) else { continue }
            if firstDestination == destinationKey {
                results.append(MovesConnectionJourney(legs: legs))
                continue
            }
            guard includingIndirect else { continue }

            var currentLocationKey = firstDestination
            var nextIndex = moves.index(after: startIndex)
            while nextIndex < moves.endIndex, legs.count < maximumLegCount {
                let nextMove = moves[nextIndex]
                guard Self.locationKey(nextMove.startPlace) == currentLocationKey else { break }

                let stopDuration = nextMove.timelineStartDate.timeIntervalSince(legs.last?.endDate ?? nextMove.timelineStartDate)
                guard stopDuration >= -60, stopDuration <= maximumIntermediateStop else { break }

                legs.append(nextMove)
                guard let nextDestination = Self.locationKey(nextMove.endPlace) else { break }
                if nextDestination == destinationKey {
                    results.append(MovesConnectionJourney(legs: legs))
                    break
                }
                if nextDestination == originKey { break }

                currentLocationKey = nextDestination
                nextIndex = moves.index(after: nextIndex)
            }
        }

        var seen = Set<String>()
        return results
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.startDate > $1.startDate }
    }

    static func locationKey(_ place: VisitPlace) -> String {
        locationKey(StatisticsVisit(place))
    }

    static func locationKey(_ place: StatisticsVisit) -> String {
        if let userLabel = normalized(place.userLabel) {
            return "user:\(userLabel)"
        }
        if let regularPlaceName = normalized(place.regularPlaceName) {
            return "regular:\(regularPlaceName)"
        }
        if let autoLabel = normalized(place.autoLabel) {
            return "auto:\(autoLabel)"
        }

        // Unnamed visits use roughly 100 m buckets. This absorbs normal GPS drift
        // while keeping nearby but distinct named places separate.
        let latitudeBucket = Int((place.latitude * 1_000).rounded())
        let longitudeBucket = Int((place.longitude * 1_000).rounded())
        return "coordinate:\(latitudeBucket)|\(longitudeBucket)"
    }

    static func locationKey(_ place: StatisticsVisit?) -> String? {
        place.map(locationKey)
    }

    private static func normalized(_ label: String?) -> String? {
        guard let label else { return nil }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

}

struct MovesVisitSearchResults: Sendable {
    let locations: [MovesLocationSummary]
    let visits: [StatisticsVisit]

    static let empty = Self(locations: [], visits: [])
}

/// Formats each date once per history, locale and display time zone. Queries
/// visit each record once and derive the corresponding location groups as they go.
struct MovesVisitSearchIndex: Sendable {
    private struct Entry: Sendable {
        let visit: StatisticsVisit
        let group: Int?
        let title: String
        let note: String?
        let date: String
        let numericDate: String
    }

    private let locale: Locale
    private let locations: [MovesLocationSummary]
    private let entries: [Entry]

    init(snapshot: MovesStatisticsSnapshot, locale: Locale = .current, timeZone: TimeZone = .current) throws {
        self.locale = locale
        locations = snapshot.locations
        var groupByVisit: [UUID: Int] = [:]
        for (group, location) in locations.enumerated() {
            try Task.checkCancellation()
            for visit in location.visits { groupByVisit[visit.id] = group }
        }
        let date = Date.FormatStyle(date: .long, time: .shortened, locale: locale, timeZone: timeZone)
        let numericDate = Date.FormatStyle(date: .numeric, time: .shortened, locale: locale, timeZone: timeZone)
        entries = try snapshot.visits.map { visit in
            try Task.checkCancellation()
            return Entry(
                visit: visit, group: groupByVisit[visit.id],
                title: Self.folded(visit.displayTitle, locale: locale),
                note: visit.comment.map { Self.folded($0, locale: locale) },
                date: Self.folded(visit.arrivalDate.formatted(date), locale: locale),
                numericDate: Self.folded(visit.arrivalDate.formatted(numericDate), locale: locale)
            )
        }
    }

    func results(matching query: String) throws -> MovesVisitSearchResults {
        let term = Self.folded(query.trimmingCharacters(in: .whitespacesAndNewlines), locale: locale)
        guard !term.isEmpty else { return .empty }
        var matchedGroups = IndexSet()
        var matches: [StatisticsVisit] = []
        for (index, entry) in entries.enumerated() {
            if index.isMultiple(of: 128) { try Task.checkCancellation() }
            guard entry.title.contains(term) || entry.note?.contains(term) == true
                    || entry.date.contains(term) || entry.numericDate.contains(term) else { continue }
            matches.append(entry.visit)
            if let group = entry.group { matchedGroups.insert(group) }
        }
        return MovesVisitSearchResults(locations: matchedGroups.map { locations[$0] }, visits: matches)
    }

    private static func folded(_ text: String, locale: Locale) -> String {
        text.folding(options: .caseInsensitive, locale: locale)
    }
}

enum MovesVisitSearchRowID: Hashable, Sendable {
    case location(String)
    case visit(UUID)
}

@MainActor
@Observable
final class MovesVisitSearchSession {
    var text = ""
    var visibleRow: MovesVisitSearchRowID?
}

/// Reads the whole history away from the UI. Create it with `makeBackgroundWorker`.
@ModelActor
actor MovesStatisticsWorker {
    func snapshot() throws -> MovesStatisticsSnapshot {
        var placeDescriptor = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { $0.dayTimeline != nil }
        )
        placeDescriptor.relationshipKeyPathsForPrefetching = [\.dayTimeline]
        let places = try modelContext.fetch(placeDescriptor)
        try Task.checkCancellation()
        var moveDescriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { $0.dayTimeline != nil }
        )
        moveDescriptor.relationshipKeyPathsForPrefetching = [\.startPlace, \.endPlace]
        let moves = try modelContext.fetch(moveDescriptor)
        try Task.checkCancellation()
        return MovesStatisticsSnapshot(places: places, moves: moves)
    }
}

/// Record candidates built entirely from the compact per-day cache. The Statistics landing
/// page can therefore render these cards without walking SwiftData sample, move, or place
/// relationships. Detailed model resolution is deliberately left to the destination views.
struct MovesStatisticsRecordIndex: Equatable, Sendable {
    let recordedVisitCount: Int
    let recordedPlaceCount: Int
    let recordedMoveCount: Int
    let maximumElevation: TimelineDaySummary?
    let longestTravelDay: TimelineDaySummary?
    let longestSingleStay: TimelineDaySummary?
    let activityStreakDays: Int

    init(daySummaries: [String: TimelineDaySummary], calendar: Calendar = .autoupdatingCurrent) {
        let ordered = daySummaries.values
            .filter { $0.dayStart != .distantPast }
            .sorted { $0.dayStart < $1.dayStart }

        recordedVisitCount = ordered.reduce(0) { $0 + $1.placeCount }
        recordedPlaceCount = ordered.reduce(0) { $0 + $1.uniquePlaceCount }
        recordedMoveCount = ordered.reduce(0) { $0 + $1.moveCount }

        maximumElevation = ordered
            .filter {
                guard let elevation = $0.maximumElevationMeters else { return false }
                return TimelineElevationRules.isRecordable(elevation)
            }
            .max { lhs, rhs in
                (lhs.maximumElevationMeters ?? -.greatestFiniteMagnitude)
                    < (rhs.maximumElevationMeters ?? -.greatestFiniteMagnitude)
            }
        longestTravelDay = ordered
            .filter { $0.totalDistanceMeters > 0 }
            .max { $0.totalDistanceMeters < $1.totalDistanceMeters }
        longestSingleStay = ordered
            .filter { ($0.longestStayDuration ?? 0) > 0 }
            .max { ($0.longestStayDuration ?? 0) < ($1.longestStayDuration ?? 0) }

        var currentStreak = 0
        var bestStreak = 0
        var previousActiveDay: Date?
        for summary in ordered where summary.hasRecordedActivity {
            if let previousActiveDay,
               calendar.dateComponents([.day], from: previousActiveDay, to: summary.dayStart).day == 1 {
                currentStreak += 1
            } else {
                currentStreak = 1
            }
            bestStreak = max(bestStreak, currentStreak)
            previousActiveDay = summary.dayStart
        }
        activityStreakDays = bestStreak
    }
}

struct MovesStatisticsSearchView: View {
    private enum Section: String, CaseIterable, Identifiable, Hashable {
        case overview = "Statistics"
        case visits = "Visits"
        case connections = "Connections"
        case createShare = "Create & Share"

        var id: String { rawValue }
    }

    private enum ConnectionEndpoint: String, Identifiable {
        case origin
        case destination

        var id: String { rawValue }
    }

    private struct SearchFormat: Equatable, Sendable {
        let revision: Int
        let locale: Locale
        let timeZone: TimeZone
    }

    private struct SearchRequest: Equatable, Sendable {
        let text: String
        let format: SearchFormat
    }

    @Environment(\.modelContext) private var modelContext
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Query(sort: \KnownLocation.name, order: .forward)
    private var knownLocations: [KnownLocation]
    @EnvironmentObject private var importedRouteDataSummary: ImportedRouteDataSummaryStore

    @Bindable private var visitSearchSession: MovesVisitSearchSession
    private let initialDate: Date
    private let onSelectDay: ((Date) -> Void)?
    private let onOpenVisitInTimeline: (UUID) -> Void
    @State private var snapshot = MovesStatisticsSnapshot.empty
    @State private var isLoadingSnapshot = true
    @State private var snapshotRevision = 0
    @State private var snapshotLoad: Task<Void, Never>?
    @State private var loadedSnapshotRevision = 0

    @State private var visitSearchIndex: MovesVisitSearchIndex?
    @State private var indexedFormat: SearchFormat?
    @State private var visitResults = MovesVisitSearchResults.empty
    @State private var publishedSearchText: String?
    @State private var visitScrollPosition = ScrollPosition(idType: MovesVisitSearchRowID.self)
    @State private var originKey: String?
    @State private var destinationKey: String?
    @State private var includesIndirectConnections = true
    @State private var includesReturnTrips = false
    @State private var endpointBeingSelected: ConnectionEndpoint?

    init(
        visitSearchSession: MovesVisitSearchSession,
        initialDate: Date = .now,
        onSelectDay: ((Date) -> Void)? = nil,
        onOpenVisitInTimeline: @escaping (UUID) -> Void
    ) {
        self.visitSearchSession = visitSearchSession
        self.initialDate = initialDate
        self.onSelectDay = onSelectDay
        self.onOpenVisitInTimeline = onOpenVisitInTimeline
    }

    private var visitSearchRequest: SearchRequest {
        SearchRequest(
            text: visitSearchSession.text.trimmingCharacters(in: .whitespacesAndNewlines),
            format: SearchFormat(revision: loadedSnapshotRevision, locale: locale,
                                 timeZone: TimelineDisplayZone.fixed ?? timeZone)
        )
    }

    var body: some View {
        compactWorkspace
        .sheet(item: $endpointBeingSelected) { endpoint in
            LocationSelectionView(
                title: endpoint == .origin ? "Choose Start" : "Choose Destination",
                locations: snapshot.locations,
                selection: endpoint == .origin ? $originKey : $destinationKey
            )
        }
        .task {
            for await change in TimelineNotificationCoalescer.presentationChanges() {
                guard !Task.isCancelled else { return }
                if !change.names.isDisjoint(with: [.movesMoveDataDidChange, .movesVisitedPlaceDidChange,
                                                  .movesImportedRouteDataDidChange, .movesCloudKitImportObserved]) {
                    snapshotRevision &+= 1
                }
            }
        }
        .onAppear(perform: selectCommuteDefaultsIfAvailable)
        .task(id: snapshotRevision) {
            loadSnapshotIfNeeded()
        }
    }

    /// Opening a subpage cancels this view's `.task`s, so the load runs in its own task.
    /// Changes that arrive while it runs trigger another pass instead of restarting it.
    private func loadSnapshotIfNeeded() {
        guard snapshotLoad == nil else { return }
        let container = modelContext.container
        snapshotLoad = Task {
            var revision: Int
            repeat {
                revision = snapshotRevision
                let worker = await makeBackgroundWorker { MovesStatisticsWorker(modelContainer: container) }
                if let rebuilt = try? await inBackground({ try await worker.snapshot() }) {
                    snapshot = rebuilt
                    loadedSnapshotRevision &+= 1
                }
                isLoadingSnapshot = false
                selectCommuteDefaultsIfAvailable()
            } while revision != snapshotRevision
            snapshotLoad = nil
        }
    }

    private var compactWorkspace: some View {
        List {
            SwiftUI.Section("Explore") {
                NavigationLink {
                    sectionContent(for: .overview)
                } label: {
                    Label("Statistics", systemImage: "chart.bar.xaxis")
                }
                NavigationLink {
                    sectionContent(for: .visits)
                } label: {
                    Label("Search Visits", systemImage: "magnifyingglass")
                }
                NavigationLink {
                    sectionContent(for: .connections)
                } label: {
                    Label("Connections", systemImage: "arrow.triangle.branch")
                }
            }

            SwiftUI.Section("Create & Share") {
                NavigationLink {
                    sectionContent(for: .createShare)
                } label: {
                    Label("Create & Share", systemImage: "square.and.arrow.up.on.square")
                }
            }
        }
        .navigationTitle("Statistics & Share")
    }

    @ViewBuilder
    private func sectionContent(for section: Section) -> some View {
        Group {
            switch section {
            case .overview:
                statisticsView
            case .visits:
                visitsView
            case .connections:
                connectionsView
            case .createShare:
                createShareView
            }
        }
        .background {
            LinearGradient(
                colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .navigationTitle(section.rawValue)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var statisticsView: some View {
        let records = MovesStatisticsRecordIndex(daySummaries: importedRouteDataSummary.daySummaries)

        return ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Recorded History") {
                    HStack(spacing: 10) {
                        StatisticsMetricWithIcon(
                            title: "Visits",
                            value: records.recordedVisitCount > 0 ? records.recordedVisitCount.formatted() : snapshot.visits.count.formatted(),
                            systemImage: "mappin.and.ellipse",
                            tint: MovesPalette.place
                        )
                        StatisticsMetricWithIcon(
                            title: "Places",
                            value: records.recordedPlaceCount > 0 ? records.recordedPlaceCount.formatted() : snapshot.locations.count.formatted(),
                            systemImage: "globe.europe.africa.fill",
                            tint: MovesPalette.place
                        )
                        StatisticsMetricWithIcon(
                            title: "Moves",
                            value: records.recordedMoveCount > 0 ? records.recordedMoveCount.formatted() : snapshot.moves.count.formatted(),
                            systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                            tint: MovesPalette.move
                        )
                    }
                }

                SettingsCard(title: "Notable Records") {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                        spacing: 10
                    ) {
                        recordCard(
                            summary: records.maximumElevation,
                            kind: .maximumElevation,
                            title: "Maximum Elevation",
                            value: records.maximumElevation.flatMap { $0.maximumElevationMeters }.map(MovesStatisticsFormatting.elevation) ?? "—",
                            detail: records.maximumElevation?.maximumElevationTimestamp?.formatted(date: .abbreviated, time: .shortened) ?? "No cached elevation yet",
                            systemImage: "mountain.2.fill",
                            tint: MovesPalette.routeTracking
                        )

                        recordCard(
                            summary: records.longestTravelDay,
                            kind: .longestTravelDay,
                            title: "Longest Travel Day",
                            value: records.longestTravelDay.map { MovesStatisticsFormatting.distance($0.totalDistanceMeters) } ?? "—",
                            detail: records.longestTravelDay.map { $0.dayStart.formatted(date: .abbreviated, time: .omitted) } ?? "No travel day yet",
                            systemImage: "figure.walk.motion",
                            tint: MovesPalette.move
                        )

                        recordCard(
                            summary: records.longestSingleStay,
                            kind: .longestSingleStay,
                            title: "Longest Single Stay",
                            value: records.longestSingleStay.flatMap { $0.longestStayDuration }.map(MovesStatisticsFormatting.duration) ?? "—",
                            detail: records.longestSingleStay.flatMap { $0.longestStayStart }.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "No completed stay yet",
                            systemImage: "house.fill",
                            tint: MovesPalette.place
                        )

                        StatisticsRecordCard(
                            title: "Activity Streak",
                            value: records.activityStreakDays > 0 ? "\(records.activityStreakDays) days" : "—",
                            detail: "Consecutive days with recorded activity",
                            systemImage: "flame.fill",
                            tint: .orange
                        )
                    }
                }

                SettingsCard(title: "Most Visited Locations") {
                    if isLoadingSnapshot {
                        ProgressView("Loading…")
                            .frame(maxWidth: .infinity, minHeight: 150)
                    } else if snapshot.locations.isEmpty {
                        ContentUnavailableView(
                            "No Visits Yet",
                            systemImage: "mappin.slash",
                            description: Text("Locations will appear here after Moves records visits.")
                        )
                    } else {
                        ForEach(Array(snapshot.locations.prefix(20).enumerated()), id: \.element.id) { index, location in
                            NavigationLink {
                                KnownLocationEditorView(
                                    knownLocation: knownLocation(for: location),
                                    suggestedLocation: regularPlaceSummary(for: location)
                                )
                            } label: {
                                LocationSummaryRow(location: location, rank: index + 1)
                            }
                            .buttonStyle(.plain)

                            if index < min(snapshot.locations.count, 20) - 1 {
                                Divider()
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 18)
        }
    }

    private var createShareView: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Create") {
                    NavigationLink {
                        MovesHistoryMapView(
                            initialDate: initialDate
                        )
                    } label: {
                        createShareRow(
                            title: "History Map",
                            detail: "Explore every route and visit, then share the exact map framing.",
                            symbol: "map",
                            tint: MovesPalette.place
                        )
                    }
                    .buttonStyle(.plain)

                    Divider()

                    NavigationLink {
                        MovesShareGalleryView(
                            initialDate: initialDate,
                            showsDismissButton: false
                        )
                    } label: {
                        createShareRow(
                            title: "Share Image Studio",
                            detail: "Build visual summaries, maps, and a calendar from a selected period.",
                            symbol: "photo.stack",
                            tint: MovesPalette.move
                        )
                    }
                    .buttonStyle(.plain)
                }

                SettingsCard(title: "Share") {
                    Label("Share Image Studio keeps the familiar image picker and multi-select share sheet.", systemImage: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)

                    Label("History Map opens the same system share sheet after rendering the camera position you chose.", systemImage: "viewfinder")
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                SettingsCard(title: "Choose a Starting Date") {
                    Text("Both tools open at \(initialDate, format: .dateTime.day().month(.abbreviated).year()). Choose another day or period inside the tool whenever you need it.")
                        .font(.system(size: 14, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 18)
        }
    }

    @ViewBuilder
    private func recordCard(
        summary: TimelineDaySummary?,
        kind: StatisticsRecordKind,
        title: String,
        value: String,
        detail: String,
        systemImage: String,
        tint: Color
    ) -> some View {
        if let summary {
            NavigationLink {
                StatisticsRecordDetailView(
                    kind: kind,
                    summary: summary,
                    onSelectDay: onSelectDay
                )
            } label: {
                StatisticsRecordCard(
                    title: title,
                    value: value,
                    detail: detail,
                    systemImage: systemImage,
                    tint: tint
                )
            }
            .buttonStyle(.plain)
        } else {
            StatisticsRecordCard(
                title: title,
                value: value,
                detail: detail,
                systemImage: systemImage,
                tint: tint
            )
        }
    }

    private func createShareRow(
        title: String,
        detail: String,
        symbol: String,
        tint: Color
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 5)
    }

    private var visitsView: some View {
        let request = visitSearchRequest
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                if request.text.isEmpty {
                    SettingsCard(title: "Search Visits") {
                        Label("Search by place, note, or date", systemImage: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        Text("Try a location such as Hamburg, a note, or a date from your history.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if visitResults.locations.isEmpty && visitResults.visits.isEmpty {
                    if publishedSearchText == request.text {
                        ContentUnavailableView.search(text: request.text)
                            .panelSurface()
                    }
                } else {
                    if !visitResults.locations.isEmpty {
                        Text("Locations")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(visitResults.locations) { location in
                            NavigationLink {
                                KnownLocationEditorView(
                                    knownLocation: knownLocation(for: location),
                                    suggestedLocation: regularPlaceSummary(for: location)
                                )
                            } label: {
                                LocationSummaryRow(location: location, rank: nil)
                                    .panelSurface()
                            }
                            .buttonStyle(.plain)
                            .id(MovesVisitSearchRowID.location(location.id))
                        }
                    }

                    if !visitResults.visits.isEmpty {
                        Text("Visits")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(visitResults.visits) { visit in
                            NavigationLink {
                                StatisticsPlaceDestination(placeID: visit.id, openInTimeline: onOpenVisitInTimeline)
                            } label: {
                                VisitSearchResultRow(place: visit, locale: locale, timeZone: request.format.timeZone)
                                    .panelSurface()
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Open in Timeline", systemImage: "calendar.badge.clock") {
                                    onOpenVisitInTimeline(visit.id)
                                }
                            }
                            .id(MovesVisitSearchRowID.visit(visit.id))
                        }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.bottom, 18)
        }
        // Padding here would let a restored scroll position shift the list sideways.
        .contentMargins(.horizontal, 14, for: .scrollContent)
        .scrollPosition($visitScrollPosition, anchor: .top)
        .onChange(of: visitScrollPosition.viewID(type: MovesVisitSearchRowID.self)) { _, id in
            if let id, visitScrollPosition.isPositionedByUser, publishedSearchText == request.text {
                visitSearchSession.visibleRow = id
            }
        }
        .searchable(text: $visitSearchSession.text, prompt: "Location, note, or date")
        .onChange(of: visitSearchSession.text) { _, _ in
            visitSearchSession.visibleRow = nil
        }
        .task(id: request) {
            await runVisitSearch(request)
        }
    }

    private func runVisitSearch(_ request: SearchRequest) async {
        guard !request.text.isEmpty else {
            visitResults = .empty
            publishedSearchText = nil
            return
        }
        guard !isLoadingSnapshot else { return }
        do {
            if publishedSearchText != request.text {
                try await Task.sleep(for: .milliseconds(120))
            }
            let index: MovesVisitSearchIndex
            if let visitSearchIndex, indexedFormat == request.format {
                index = visitSearchIndex
            } else {
                let source = snapshot
                let format = request.format
                index = try await inBackground {
                    try MovesVisitSearchIndex(snapshot: source, locale: format.locale, timeZone: format.timeZone)
                }
                guard !Task.isCancelled, request == visitSearchRequest else { return }
                visitSearchIndex = index
                indexedFormat = request.format
            }
            let text = request.text
            let matches = try await inBackground { try index.results(matching: text) }
            guard !Task.isCancelled, request == visitSearchRequest else { return }
            let isNewQuery = publishedSearchText != text
            visitResults = matches
            publishedSearchText = text
            if isNewQuery {
                if let saved = visitSearchSession.visibleRow {
                    visitScrollPosition.scrollTo(id: saved, anchor: .top)
                } else {
                    visitScrollPosition.scrollTo(edge: .top)
                }
            }
        } catch {
            // Replacing a query or leaving Search cancels pending indexing and filtering.
        }
    }

    private var connectionsView: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Find a Connection") {
                    ConnectionEndpointButton(
                        title: "From",
                        value: locationTitle(for: originKey),
                        systemImage: "circle.fill"
                    ) {
                        endpointBeingSelected = .origin
                    }

                    ConnectionEndpointButton(
                        title: "To",
                        value: locationTitle(for: destinationKey),
                        systemImage: "mappin.circle.fill"
                    ) {
                        endpointBeingSelected = .destination
                    }

                    HStack {
                        Button {
                            swap(&originKey, &destinationKey)
                        } label: {
                            Label("Swap", systemImage: "arrow.up.arrow.down")
                        }
                        .buttonStyle(.bordered)
                        .disabled(originKey == nil && destinationKey == nil)

                        Spacer()
                    }

                    Divider()

                    Toggle("Include indirect connections", isOn: $includesIndirectConnections)
                    Toggle("Include return trips", isOn: $includesReturnTrips)

                    Text("Indirect connections can include up to eight legs and stops of up to \(DurationFormatter.wideText(for: 12 * 60 * 60)). Turn on return trips to calculate two-way commute statistics.")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                connectionResults
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 18)
        }
    }

    private func knownLocation(for summary: MovesLocationSummary) -> KnownLocation? {
        let candidates = knownLocations.compactMap {
            knownLocation -> (location: KnownLocation, matchingVisitCount: Int, nearestDistance: Double)? in
            let matchingVisits = summary.visits.filter { knownLocation.contains($0.coordinate) }
            guard !matchingVisits.isEmpty else { return nil }

            let nearestDistance = matchingVisits
                .map { knownLocation.distance(from: $0.coordinate) }
                .min() ?? .greatestFiniteMagnitude
            return (knownLocation, matchingVisits.count, nearestDistance)
        }

        return candidates.max { lhs, rhs in
            if lhs.matchingVisitCount != rhs.matchingVisitCount {
                return lhs.matchingVisitCount < rhs.matchingVisitCount
            }
            return lhs.nearestDistance > rhs.nearestDistance
        }?.location
    }

    private func regularPlaceSummary(for summary: MovesLocationSummary) -> RegularPlaceSummaryDTO {
        let representative = summary.visits.first
        return RegularPlaceSummaryDTO(
            id: summary.id,
            title: summary.title,
            latitude: representative?.latitude ?? 0,
            longitude: representative?.longitude ?? 0,
            visitCount: summary.visitCount,
            totalDuration: summary.totalDuration,
            latestArrivalDate: representative?.arrivalDate ?? .distantPast
        )
    }

    @ViewBuilder
    private var connectionResults: some View {
        if let originKey, let destinationKey, originKey != destinationKey {
            let forward = snapshot.journeys(
                from: originKey,
                to: destinationKey,
                includingIndirect: includesIndirectConnections
            )
            let reverse = includesReturnTrips
                ? snapshot.journeys(
                    from: destinationKey,
                    to: originKey,
                    includingIndirect: includesIndirectConnections
                )
                : []
            let allJourneys = (forward + reverse).sorted { $0.startDate > $1.startDate }
            let statistics = MovesConnectionStatistics(journeys: allJourneys)
            let journeys = statistics.journeys
            let excludedJourneys = allJourneys.filter(\.isExcludedFromStatistics)

            if allJourneys.isEmpty {
                ContentUnavailableView(
                    "No Connections Found",
                    systemImage: "point.bottomleft.forward.to.point.topright.scurvepath",
                    description: Text("No matching recorded journey exists between these locations.")
                )
                .panelSurface()
            } else {
                if journeys.isEmpty {
                    SettingsCard(title: "Journey Times") {
                        Label("All matching journeys are excluded", systemImage: "chart.bar.xaxis")
                            .foregroundStyle(.secondary)
                        Text("Include a journey below to use it in the minimum, average, and maximum calculations again.")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    SettingsCard(title: "Journey Times") {
                        Text("\(journeys.count) included journey\(journeys.count == 1 ? "" : "s")")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            if let minimumJourney = statistics.minimumJourney {
                                JourneyStatisticLink(title: "Minimum", journey: minimumJourney)
                            }
                            StatisticsMetric(
                                title: "Average",
                                value: MovesStatisticsFormatting.duration(statistics.averageDuration)
                            )
                            if let maximumJourney = statistics.maximumJourney {
                                JourneyStatisticLink(title: "Maximum", journey: maximumJourney)
                            }
                        }
                    }

                    SettingsCard(title: "Matching Journeys") {
                        ForEach(journeys) { journey in
                            NavigationLink {
                                ConnectionJourneyDetailView(journey: journey)
                            } label: {
                                ConnectionJourneyRow(journey: journey)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !excludedJourneys.isEmpty {
                    SettingsCard(title: "Excluded Journeys") {
                        Text("These journeys remain in your timeline but do not affect commute statistics.")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)

                        ForEach(excludedJourneys) { journey in
                            NavigationLink {
                                ConnectionJourneyDetailView(journey: journey)
                            } label: {
                                ConnectionJourneyRow(journey: journey, isExcluded: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        } else {
            SettingsCard(title: "Connection Search") {
                Label("Choose two different locations", systemImage: "arrow.triangle.branch")
                    .foregroundStyle(.secondary)
                Text("You will see when you traveled between them, plus minimum, average, and maximum journey times.")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func locationTitle(for key: String?) -> String? {
        guard let key else { return nil }
        return snapshot.locations.first(where: { $0.id == key })?.title
    }

    private func selectCommuteDefaultsIfAvailable() {
        guard originKey == nil, destinationKey == nil else { return }
        let homeNames = ["home", "zuhause"]
        let workNames = ["work", "office", "arbeit", "büro"]
        originKey = snapshot.locations.first { location in
            homeNames.contains { location.title.localizedCaseInsensitiveContains($0) }
        }?.id
        destinationKey = snapshot.locations.first { location in
            workNames.contains { location.title.localizedCaseInsensitiveContains($0) }
        }?.id
    }
}

private struct StatisticsMetric: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct StatisticsMetricWithIcon: View {
    let title: String
    let value: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(tint)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct StatisticsRecordCard: View {
    let title: String
    let value: String
    let detail: String
    let systemImage: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(detail)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private enum StatisticsRecordKind {
    case maximumElevation
    case longestTravelDay
    case longestSingleStay
}

private struct StatisticsRecordDetailView: View {
    @Environment(\.modelContext) private var modelContext
    let kind: StatisticsRecordKind
    let summary: TimelineDaySummary
    let onSelectDay: ((Date) -> Void)?

    var body: some View {
        Group {
            switch kind {
            case .maximumElevation:
                StatisticsElevationMapView(summary: summary)
            case .longestTravelDay:
                if let dayTimeline = modelContext.existingDay(key: DayTimeline.makeDayKey(for: summary.dayStart)) {
                    DayMapStrip(dayTimeline: dayTimeline, isActive: true)
                        .padding(14)
                } else {
                    recordUnavailable
                }
            case .longestSingleStay:
                if let place = summary.longestStayPlaceID.flatMap(modelContext.existingPlace(id:)) {
                    PlaceMapDetailView(place: place)
                } else {
                    recordUnavailable
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 10) {
            if let onSelectDay {
                Button {
                    onSelectDay(summary.dayStart)
                } label: {
                    Label("Open Timeline Day", systemImage: "calendar.badge.clock")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }
        }
    }

    private var title: String {
        switch kind {
        case .maximumElevation: return "Maximum Elevation"
        case .longestTravelDay: return "Longest Travel Day"
        case .longestSingleStay: return "Longest Single Stay"
        }
    }

    private var recordUnavailable: some View {
        ContentUnavailableView(
            "Record Details Unavailable",
            systemImage: "questionmark.circle",
            description: Text("The compact record is available, but its detailed day data is no longer present.")
        )
    }
}

private struct StatisticsElevationMapView: View {
    let summary: TimelineDaySummary

    private var coordinate: CLLocationCoordinate2D? {
        guard let latitude = summary.maximumElevationLatitude,
              let longitude = summary.maximumElevationLongitude,
              CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: latitude, longitude: longitude)) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var body: some View {
        Group {
            if let coordinate {
                Map(
                    initialPosition: .region(
                        MKCoordinateRegion(
                            center: coordinate,
                            span: MKCoordinateSpan(latitudeDelta: 0.08, longitudeDelta: 0.08)
                        )
                    )
                ) {
                    Annotation("Maximum elevation", coordinate: coordinate) {
                        MapLocationDot(tint: MovesPalette.routeTracking, isSelected: true)
                    }
                }
                .mapStyle(.standard(elevation: .flat, emphasis: .muted))
                .overlay(alignment: .bottomLeading) {
                    if let elevation = summary.maximumElevationMeters {
                        Text(MovesStatisticsFormatting.elevation(elevation))
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .padding(10)
                            .background(.thinMaterial, in: Capsule())
                            .padding(14)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Elevation Location Unavailable",
                    systemImage: "mountain.2",
                    description: Text("This cached elevation record does not include a map coordinate.")
                )
            }
        }
        .frame(minHeight: 280)
    }
}

private struct JourneyStatisticLink: View {
    let title: String
    let journey: MovesConnectionJourney

    var body: some View {
        NavigationLink {
            ConnectionJourneyDetailView(journey: journey)
        } label: {
            StatisticsMetric(
                title: title,
                value: MovesStatisticsFormatting.duration(journey.duration)
            )
            .foregroundStyle(.primary)
            .overlay(alignment: .topTrailing) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct LocationSummaryRow: View {
    let location: MovesLocationSummary
    let rank: Int?

    var body: some View {
        HStack(spacing: 12) {
            if let rank {
                Text(rank.formatted())
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
            }

            Image(systemName: "mappin.circle.fill")
                .font(.title3)
                .foregroundStyle(MovesPalette.place)

            VStack(alignment: .leading, spacing: 3) {
                Text(location.title)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text("\(location.visitCount) visit\(location.visitCount == 1 ? "" : "s") · \(MovesStatisticsFormatting.duration(location.totalDuration)) total")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 5)
    }
}

private struct StatisticsPlaceDestination: View {
    @Environment(\.modelContext) private var modelContext
    let placeID: UUID
    let openInTimeline: (UUID) -> Void

    var body: some View {
        if let place = modelContext.existingPlace(id: placeID) {
            PlaceMapDetailView(place: place)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Open in Timeline", systemImage: "calendar.badge.clock") {
                            openInTimeline(placeID)
                        }
                    }
                }
        } else {
            ContentUnavailableView("Visit Unavailable", systemImage: "mappin.slash")
        }
    }
}

private struct StatisticsMoveDestination: View {
    @Environment(\.modelContext) private var modelContext
    let moveID: UUID

    var body: some View {
        if let move = modelContext.existingMove(id: moveID) {
            MoveMapDetailView(segment: move)
        } else {
            ContentUnavailableView("Journey No Longer Available", systemImage: "arrow.triangle.branch")
        }
    }
}

private struct VisitSearchResultRow: View {
    let place: StatisticsVisit
    let locale: Locale
    let timeZone: TimeZone

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "calendar.badge.clock")
                .foregroundStyle(MovesPalette.place)

            VStack(alignment: .leading, spacing: 3) {
                Text(place.displayTitle)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(MovesStatisticsFormatting.visitInterval(place, locale: locale, timeZone: timeZone))
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                if let comment = place.comment?.trimmingCharacters(in: .whitespacesAndNewlines), !comment.isEmpty {
                    Text(comment)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 6)
    }
}

private struct ConnectionEndpointButton: View {
    let title: String
    let value: String?
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .foregroundStyle(MovesPalette.move)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(value ?? "Choose location")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(value == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }
}

private struct ConnectionJourneyRow: View {
    let journey: MovesConnectionJourney
    var isExcluded = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: journey.isDirect ? "arrow.right.circle.fill" : "arrow.triangle.branch")
                .font(.title3)
                .foregroundStyle(MovesPalette.move)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: "\(journey.originTitle) → \(journey.destinationTitle)")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(journey.startDate.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: "\(MovesStatisticsFormatting.duration(journey.duration)) · \(MovesStatisticsFormatting.distance(journey.distanceMeters)) · \(journey.isDirect ? "Direct" : "\(journey.legs.count) legs")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
            if isExcluded {
                Image(systemName: "chart.bar.xaxis")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 6)
    }
}

private struct LocationSelectionView: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let locations: [MovesLocationSummary]
    @Binding var selection: String?
    @State private var searchText = ""

    private var filteredLocations: [MovesLocationSummary] {
        guard !searchText.isEmpty else { return locations }
        return locations.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        NavigationStack {
            List(filteredLocations) { location in
                Button {
                    selection = location.id
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(location.title)
                                .foregroundStyle(.primary)
                            Text("\(location.visitCount) visit\(location.visitCount == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selection == location.id {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                        }
                    }
                }
            }
            .overlay {
                if filteredLocations.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                }
            }
            .searchable(text: $searchText)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
            }
        }
    }
}

private struct ConnectionJourneyDetailView: View {
    @Environment(\.modelContext) private var modelContext

    let journey: MovesConnectionJourney

    @State private var errorMessage = ""
    @State private var isShowingError = false
    @State private var chosenExclusion: Bool?

    private var isExcluded: Bool {
        chosenExclusion ?? journey.isExcludedFromStatistics
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Journey") {
                    Text(verbatim: "\(journey.originTitle) → \(journey.destinationTitle)")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                    Text(journey.startDate.formatted(date: .complete, time: .shortened))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        StatisticsMetric(title: "Time", value: MovesStatisticsFormatting.duration(journey.duration))
                        StatisticsMetric(title: "Distance", value: MovesStatisticsFormatting.distance(journey.distanceMeters))
                        StatisticsMetric(title: "Legs", value: journey.legs.count.formatted())
                    }
                }

                SettingsCard(title: "Route Legs") {
                    ForEach(journey.legs) { leg in
                        NavigationLink {
                            StatisticsMoveDestination(moveID: leg.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: leg.transportMode.symbolName)
                                    .foregroundStyle(MovesPalette.move)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: "\(leg.startPlace?.displayTitle ?? "Unknown") → \(leg.endPlace?.displayTitle ?? "Unknown")")
                                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.primary)
                                    Text(verbatim: "\(MovesStatisticsFormatting.duration(leg.timelineDuration)) · \(MovesStatisticsFormatting.distance(leg.distanceMeters)) · \(leg.transportMode.title)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                    }
                }

                SettingsCard(title: "Statistics") {
                    if isExcluded {
                        Label("Excluded from commute calculations", systemImage: "chart.bar.xaxis")
                            .foregroundStyle(.secondary)
                        Text("This journey still appears in your timeline and can be included again at any time.")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("If this journey is an inaccurate outlier, exclude it from minimum, average, and maximum commute times without deleting it.")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        setExcluded(!isExcluded)
                    } label: {
                        Label(
                            isExcluded ? "Include in Calculations" : "Exclude from Calculations",
                            systemImage: isExcluded ? "chart.bar.fill" : "chart.bar.xaxis"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(isExcluded ? MovesPalette.move : .red)
                }
            }
            .padding(14)
        }
        .background {
            LinearGradient(
                colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Could Not Update Statistics", isPresented: $isShowingError) {
        } message: {
            Text(errorMessage)
        }
    }

    private func setExcluded(_ excluded: Bool) {
        guard let leg = journey.legs.first, let firstLeg = modelContext.existingMove(id: leg.id) else { return }
        firstLeg.isExcludedFromConnectionStatistics = excluded

        do {
            try modelContext.save()
            chosenExclusion = excluded
        } catch {
            modelContext.rollback()
            errorMessage = error.localizedDescription
            isShowingError = true
        }
    }
}

enum MovesStatisticsFormatting {
    static func duration(_ value: TimeInterval?) -> String {
        guard let value, value.isFinite else { return "—" }
        return DurationFormatter.extendedText(for: value)
    }

    static func distance(_ meters: Double) -> String {
        MovesMeasurementFormatter.distance(meters: meters)
    }

    static func elevation(_ meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }

    static func visitInterval(_ place: StatisticsVisit, locale: Locale, timeZone: TimeZone) -> String {
        let arrival = place.arrivalDate.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone)
        )
        guard let departure = place.departureDate else { return "Since \(arrival)" }
        return "\(arrival) · \(duration(departure.timeIntervalSince(place.arrivalDate)))"
    }
}
