//
//  MovesTimelineViews.swift
//  Raul
//
//  Timeline, map strip, and row rendering extracted from ContentView.
//

import CryptoKit
import Charts
import Combine
import ESADesignKit
import Foundation
import MapKit
import Observation
import SwiftData
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum MapMarkerDisplaySettings {
    static let showsBigMarkersKey = "showBigMapMarkers"
}

struct MapLocationDot: View {
    let tint: Color
    var isSelected = false

    var body: some View {
        ZStack {
            if isSelected {
                Circle()
                    .fill(.white)
                    .frame(width: 24, height: 24)
                    .overlay {
                        Circle()
                            .stroke(tint, lineWidth: 3)
                    }
                    .shadow(color: .black.opacity(0.24), radius: 3, x: 0, y: 1)
            }

            Circle()
                .fill(tint)
                .frame(width: isSelected ? 12 : 8, height: isSelected ? 12 : 8)
                .overlay {
                    Circle()
                        .stroke(.white, lineWidth: 1.5)
                }
                .shadow(color: .black.opacity(0.18), radius: 1, x: 0, y: 1)
        }
    }
}

enum TimelineMapSelection: Equatable {
    case place(UUID)
    case move(UUID)
    case liveRoute(String)
    case sample(String)
}

struct DayTimelinePage: View {
    @AppStorage(TrackingRouteDisplayMode.storageKey) private var routeDisplayMode: TrackingRouteDisplayMode = .reconstructed
    let dayTimeline: DayTimeline
    let isActive: Bool
    @Binding var mapSelection: TimelineMapSelection?
    var focusedPlaceID: UUID? = nil

    var body: some View {
        Group {
            if isActive {
                DayTimelinePageContent(
                    dayTimeline: dayTimeline,
                    isActive: isActive,
                    mapSelection: $mapSelection,
                    focusedPlaceID: focusedPlaceID
                )
            } else {
                TimelineNeighborPreview(
                    rows: DayTimelinePresentationCacheStore.value(
                        for: dayTimeline.dayKey, rawMode: routeDisplayMode == .rawOSLocationFixes
                    )?.timelineRows.prefix(6).map(\.presentation) ?? []
                )
            }
        }
    }
}

@MainActor
private enum TimelineDayScrollAnchors {
    private static var anchors: [String: String] = [:]
    private static var usageOrder: [String] = []

    static func value(for key: String) -> String? { anchors[key] }

    static func store(_ anchor: String, for key: String) {
        anchors[key] = anchor
        usageOrder.removeAll { $0 == key }
        usageOrder.append(key)
        if usageOrder.count > 20 { anchors.removeValue(forKey: usageOrder.removeFirst()) }
    }
}

private struct TimelineNeighborPreview: View {
    let rows: [TimelineRowPresentation]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                StorylineRow(presentation: row, isFirst: row.id == rows.first?.id, isLast: row.id == rows.last?.id)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 420, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct DayTimelinePageContent: View {
    @Query(sort: \KnownLocation.name) private var regularPlaceModels: [KnownLocation]
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorSchemeContrast) private var mapContrast
    @Environment(\.accessibilityReduceTransparency) private var reducesMapTransparency
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var undoController: AppUndoController
    @EnvironmentObject private var captureManager: MovesLocationCaptureManager
    let dayTimeline: DayTimeline
    let isActive: Bool
    let focusedPlaceID: UUID?
    private static let transientStopMaximumDuration: TimeInterval = 5 * 60
    private static let provisionalPlaceNameResolver = CLGeocoderPlaceNameResolver()

    @AppStorage(TrackingRouteDisplayMode.storageKey) private var routeDisplayMode: TrackingRouteDisplayMode = .reconstructed
    @AppStorage(TimelineDisplayZone.storageKey) private var displayTimeZoneIdentifier = ""
    @State private var provisionalSampleResolvedTitle: String?
    @State private var provisionalSampleResolvedKey: String?
    @State private var presentationCache: DayTimelinePresentationCache
    @State private var presentationGeneration = 0
    @State private var scrollPosition = ScrollPosition(idType: String.self)
    @State private var didRestoreScrollAnchor = false
    @State private var didInteractWithScroll = false
    @State private var appliedFocusID: UUID?
    @State private var focusedPlace: TimelinePlaceSnapshot?
    @State private var isLoadingPresentation: Bool
    @State private var isShowingCachedPresentation: Bool
    /// A refresh after this page has shown fresh rows reuses them silently.
    @State private var hasShownFreshPresentation = false
    @State private var presentationLoadError: String?
    @State private var importedDataStatus: Bool?
    @State private var isReviewingImportedData = false
    @State private var isShowingFullScreenMap = false
    // The scroll view writes this reference on every geometry update. Keeping the
    // observed value out of this page's stored state prevents each tick from
    // invalidating the timeline rows, summary, and map subtree.
    @State private var timelineScrollState = TimelineScrollOffsetState()
    @State private var pendingDeletionEntry: TimelineEntry?
    @State private var deletionErrorMessage = ""
    @State private var isShowingDeletionError = false
    @State private var flightMergeAnchor: MoveSegment?
    @Binding private var mapSelection: TimelineMapSelection?
    /// Saved rows shown at launch until fresh ones arrive. The pager rebuilds today's page
    /// once the neighboring days are known, and the new page continues with these.
    private static var launchPreview: (dayKey: String, rawMode: Bool, cache: DayTimelinePresentationCache)?

    init(
        dayTimeline: DayTimeline,
        isActive: Bool,
        mapSelection: Binding<TimelineMapSelection?> = .constant(nil),
        focusedPlaceID: UUID? = nil
    ) {
        self.dayTimeline = dayTimeline
        self.isActive = isActive
        self.focusedPlaceID = focusedPlaceID
        _mapSelection = mapSelection
        // Do not fault SwiftData relationships while SwiftUI constructs a page. A nearby
        // cache hit is still displayed immediately; misses are loaded by the task below.
        let rawMode = UserDefaults.standard.string(forKey: TrackingRouteDisplayMode.storageKey) == TrackingRouteDisplayMode.rawOSLocationFixes.rawValue
        let freshCache = DayTimelinePresentationCacheStore.value(for: dayTimeline.dayKey, rawMode: rawMode)
        let preview = Self.launchPreview.flatMap {
            freshCache == nil && $0.dayKey == dayTimeline.dayKey && $0.rawMode == rawMode ? $0.cache : nil
        }
        _presentationCache = State(initialValue: freshCache ?? preview ?? Self.initialPresentationCache())
        _isLoadingPresentation = State(initialValue: preview == nil)
        _isShowingCachedPresentation = State(initialValue: preview != nil)
    }

    private var liveRouteSnapshot: LiveRouteTrackingSnapshot? {
        guard !isLoadingPresentation else { return nil }
        return captureManager.liveRoutePresentation.snapshot(
            dayKey: dayTimeline.dayKey,
            dayStart: dayTimeline.dayStart,
            endsAt: captureManager.temporaryRouteTrackingEndsAt
        )
    }

    private var usesCompactMapHero: Bool {
        horizontalSizeClass == .compact && mapContrast != .increased && !reducesMapTransparency
    }

    private var defersAuxiliaryPresentationUntilRowsPublish: Bool {
        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        return dayTimeline.dayKey == todayKey && isLoadingPresentation
    }

    private var timelineRows: [TimelineEntryRow] {
        var rows = presentationCache.timelineRows

        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        if let focusedPlace, focusedPlace.id == focusedPlaceID,
           !rows.contains(where: { $0.entry.mapSelection == .place(focusedPlace.id) }) {
            let index = rows.firstIndex { $0.entry.startDate > focusedPlace.arrivalDate } ?? rows.endIndex
            rows.insert(contentsOf: TimelineRowTimeZones.rows(for: [(.place(focusedPlace), [])]), at: index)
        }
        let latestRepresentedDate = rows.last?.entry.startDate
        if dayTimeline.dayKey == todayKey,
           routeDisplayMode != .rawOSLocationFixes,
           let latestSample = presentationCache.latestSample,
           latestRepresentedDate.map({ latestSample.timestamp > $0 }) ?? true {
            let entry = TimelineEntry.sample(
                location: latestSample,
                sampleCount: presentationCache.sampleCount,
                resolvedName: provisionalSampleTitle(for: latestSample)
            )
            rows.append(contentsOf: TimelineRowTimeZones.rows(for: [(entry, [])]))
        }

        if let liveRouteSnapshot {
            let entry = TimelineEntry.liveRoute(liveRouteSnapshot)
            rows.append(contentsOf: TimelineRowTimeZones.rows(for: [(entry, [])]))
        }

        return rows
    }

    private struct PresentationRequest: Hashable {
        let epoch: TimelinePresentationEpochLedger.Token
        let dayKey: String
        let generation: Int
        let mode: TrackingRouteDisplayMode
        let locale: Locale
        let timeZone: String
    }

    private var presentationRequest: PresentationRequest {
        PresentationRequest(epoch: TimelinePresentationEpochLedger.token(for: dayTimeline.dayKey),
                            dayKey: dayTimeline.dayKey, generation: presentationGeneration,
                            mode: routeDisplayMode, locale: locale,
                            timeZone: TimelineDisplayZone.archiveIdentifier)
    }

    private var presentationRefreshKey: String {
        "\(presentationRequest)"
    }

    private static func makePresentationCache(
        for dayTimeline: DayTimeline,
        source: DayPresentationValueSource,
        mode: TrackingRouteDisplayMode,
        elevationProfile: DayElevationProfile? = nil,
        supplementsLoaded: Bool = false
    ) -> DayTimelinePresentationCache {
        // Keep the complete import in SwiftData/iCloud, but bound the interactive phone
        // timeline to a recent window. Rendering one row and one map polyline per imported
        // file makes a large history unusable even though the data itself is valid.
        let displayedMoveSelection = TimelineValuePresentationLimits.selection(
            from: source.visibleMoves,
            maxImportedMoves: TimelinePresentationLimits.maxTimelineImportedMoves,
            maxTotalMoves: TimelinePresentationLimits.maxTimelineMoves,
            importedMoveIDs: source.importedMoveIDs
        )
        let displayedMoves = displayedMoveSelection.moves
        let displayedPlaceIDs = Set(
            displayedMoves.flatMap { [$0.startPlace?.id, $0.endPlace?.id].compactMap { $0 } }
        )
        let incomingPlaceIDs = Set(source.visibleMoves.compactMap { $0.endPlace?.id })
        let outgoingPlaceIDs = Set(source.visibleMoves.compactMap { $0.startPlace?.id })
        let candidatePlaces = displayedMoves.isEmpty
            ? source.visiblePlaces
            : source.visiblePlaces.filter { place in
                displayedPlaceIDs.contains(place.id) || hasExplicitUserLabel(place)
            }

        let places = candidatePlaces
            .filter {
                !shouldHidePlaceFromTimeline(
                    $0,
                    incomingPlaceIDs: incomingPlaceIDs,
                    outgoingPlaceIDs: outgoingPlaceIDs
                )
            }
            .map(TimelineEntry.place)
        let moves = displayedMoves.map(TimelineEntry.move)
        let latestSample = source.visibleSamples.max { $0.timestamp < $1.timestamp }
        let rawFixEntries: [TimelineEntry] = mode == .rawOSLocationFixes
            ? TimelineMapRawFixPresentation.fixes(from: source.visibleSamples).map { .rawFix($0) }
            : []
        var entries = (places + moves + rawFixEntries).sorted {
            if $0.startDate == $1.startDate { return $0.id < $1.id }
            return $0.startDate < $1.startDate
        }

        if let firstMove = displayedMoves.filter({ !$0.isMotionOnly })
            .min(by: { $0.timelineStartDate < $1.timelineStartDate }),
           let startPlace = firstMove.startPlace {
            let hasDayStartPlaceAlready = candidatePlaces.contains(where: { $0.id == startPlace.id })

            if !hasDayStartPlaceAlready {
                let startEntry = TimelineEntry.start(
                    place: startPlace,
                    timestamp: firstMove.timelineStartDate.addingTimeInterval(-1)
                )

                if let firstMoveIndex = entries.firstIndex(where: { entry in
                    if case .move(let move) = entry {
                        return move.id == firstMove.id
                    }
                    return false
                }) {
                    entries.insert(startEntry, at: firstMoveIndex)
                } else {
                    entries.insert(startEntry, at: 0)
                }
            }
        }

        if entries.isEmpty, let carriedOverPlace = source.carriedOverPlace {
            entries.append(.start(place: carriedOverPlace, timestamp: source.window?.start ?? dayTimeline.dayStart))
        }

        let omittedMoveCount = max(
            displayedMoveSelection.omittedCount,
            source.totalMoveCount - displayedMoves.count
        )

        let timelineRows = TimelineRowTimeZones.rows(
            for: entries.map { entry in
                let sources: TimelineMoveSourceFlags
                if case .move(let move) = entry { sources = source.sourcesByMoveID[move.id] ?? [] }
                else { sources = [] }
                return (entry, sources)
            }
        )

        return DayTimelinePresentationCache(
            timelineRows: timelineRows,
            transportSummaryMetrics: transportSummaryMetrics(for: source.visibleMoves),
            elevationProfile: elevationProfile,
            latestSample: latestSample,
            sampleCount: source.totalSampleCount,
            omittedMoveCount: omittedMoveCount,
            hasImportedRouteData: source.hasImportedRouteData,
            window: source.window,
            travel: source.travel,
            supplementsLoaded: supplementsLoaded
        )
    }

    private static func initialPresentationCache() -> DayTimelinePresentationCache {
        DayTimelinePresentationCache(
            timelineRows: [],
            transportSummaryMetrics: [],
            elevationProfile: nil,
            latestSample: nil,
            sampleCount: 0,
            omittedMoveCount: 0,
            hasImportedRouteData: false
        )
    }

    private static func shouldHidePlaceFromTimeline(
        _ place: TimelinePlaceSnapshot,
        incomingPlaceIDs: Set<UUID>,
        outgoingPlaceIDs: Set<UUID>
    ) -> Bool {
        if hasExplicitUserLabel(place) {
            return false
        }

        let hasIncomingMove = incomingPlaceIDs.contains(place.id)
        let hasOutgoingMove = outgoingPlaceIDs.contains(place.id)

        if place.departureDate == nil {
            return hasOutgoingMove
        }

        guard let departureDate = place.departureDate else {
            return false
        }

        let duration = departureDate.timeIntervalSince(place.arrivalDate)
        let isShortTransitStop = duration < Self.transientStopMaximumDuration
        return isShortTransitStop && hasIncomingMove && hasOutgoingMove
    }

    private static func hasExplicitUserLabel(_ place: TimelinePlaceSnapshot) -> Bool {
        !(place.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var transportSummaryMetrics: [DayTransportSummaryMetric] {
        presentationCache.transportSummaryMetrics
    }

    private static func transportSummaryMetrics(for moves: [TimelineMoveSnapshot]) -> [DayTransportSummaryMetric] {
        var valuesByBucket: [DayTransportBucket: DayTransportSummaryValue] = [:]
        for move in moves {
            guard let bucket = DayTransportBucket(move.transportMode) else { continue }
            var value = valuesByBucket[bucket, default: .zero]
            value.duration += move.timelineDuration
            value.distanceMeters += max(move.distanceMeters, 0)
            valuesByBucket[bucket] = value
        }

        return DayTransportBucket.allCases.compactMap { bucket in
            let value = valuesByBucket[bucket, default: .zero]
            let distance = value.distanceMeters
            guard distance > 0 else { return nil }

            return DayTransportSummaryMetric(
                id: bucket.rawValue,
                title: bucket.title,
                symbolName: bucket.symbolName,
                tint: bucket.tint,
                duration: value.duration,
                distanceMeters: distance
            )
        }
    }

    private var hasTransportSummaryData: Bool {
        !transportSummaryMetrics.isEmpty
    }

    var body: some View {
        Group {
            #if targetEnvironment(macCatalyst)
            macContent
            #else
            GeometryReader { proxy in
                if LandscapeLayoutSettings.isLandscapePhone(proxy.size) {
                    landscapeContent(topInset: proxy.safeAreaInsets.top)
                } else {
                    portraitContent(topInset: proxy.safeAreaInsets.top)
                }
            }
            #endif
        }
        .id(dayTimeline.dayKey)
        .ignoresSafeArea(.container, edges: .bottom)
        .onAppear {
            guard isActive else { return }
            MovesStartupInstrumentation.event("firstContentViewConstruction")
        }
        .task(id: provisionalSampleLookupKey) {
            await resolveProvisionalSampleTitle()
        }
        .task(id: presentationRequest) {
            await loadTimelinePresentation(request: presentationRequest)
        }
        .task(id: focusedPlaceID) {
            if let focusedPlaceID {
                let placeID = focusedPlaceID
                let container = modelContext.container
                let result = try? await inBackground {
                    let context = ModelContext(container)
                    var request = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == placeID })
                    request.fetchLimit = 1
                    return try context.fetch(request).first.map(TimelinePlaceSnapshot.init)
                }
                guard !Task.isCancelled else { return }
                focusedPlace = result
            } else {
                focusedPlace = nil
                appliedFocusID = nil
            }
            guard !Task.isCancelled else { return }
            restoreTimelinePosition()
        }
        .task(id: "route-matching|\(presentationRefreshKey)|\(isActive ? 1 : 0)|\(routeDisplayMode.rawValue)|row:\(isLoadingPresentation ? 1 : 0)") {
            guard !isLoadingPresentation,
                  isActive,
                  RawLocationFixPresentation.schedulesRouteMatching(in: routeDisplayMode),
                  !Task.isCancelled else { return }
            do {
                // Start road matching from the selected day page itself. The
                // embedded map can be deferred by the scrolling hero, so its
                // lifecycle must not decide whether first-load matching runs.
                let snapshot = try await DayPresentationValueSourceCache.snapshot(
                    modelContainer: modelContext.container,
                    dayStart: dayTimeline.dayStart,
                    dayKey: dayTimeline.dayKey,
                    generation: presentationGeneration,
                    includeExactCounts: false,
                    includeRouteGeometry: true
                )
                guard !Task.isCancelled else { return }
                let displayedMoves = TimelineValuePresentationLimits.selection(
                    from: snapshot.moves,
                    maxImportedMoves: TimelinePresentationLimits.maxMapImportedMoves,
                    maxTotalMoves: TimelinePresentationLimits.maxMapMoves,
                    importedMoveIDs: snapshot.importedMoveIDs
                ).moves
                let requests = TimelineRouteMatchRequestBuilder.requests(from: displayedMoves)
                captureManager.prepareRouteMatches(for: requests)
            } catch {
                // Keep the raw recorded route visible; the next day/lifecycle
                // pass can retry matching if the snapshot could not be loaded.
            }
        }
        .task(id: "time-zones|\(presentationRefreshKey)|\(isActive ? 1 : 0)|\(isLoadingPresentation ? 1 : 0)") {
            guard isActive, !isLoadingPresentation, !captureManager.isDemoMode else { return }
            if await PlaceTimeZoneBackfill.fill(around: dayTimeline.dayStart, in: modelContext.container) {
                // Zones move day boundaries, so neighboring days reload too.
                TimelineMutationNotifier.didChange(dayKey: nil)
            }
        }
        .onChange(of: displayTimeZoneIdentifier) { _, _ in
            TimelinePresentationCacheInvalidator.invalidateAll()
            presentationGeneration &+= 1
        }
        .onChange(of: regularPlaceModels.map(RegularPlaceDefinitionDTO.init)) { _, _ in
            // Small definition-table changes (including sync) invalidate saved names,
            // without a history scan or a startup reconciliation pass.
            TimelinePresentationCacheInvalidator.removePersisted(dayKey: dayTimeline.dayKey)
            TimelinePresentationCacheInvalidator.invalidateAll()
            presentationGeneration &+= 1
        }
        .onChange(of: dayTimeline.dayKey) { _, _ in
            presentationGeneration = 0
            didRestoreScrollAnchor = false
            didInteractWithScroll = false
            appliedFocusID = nil
            importedDataStatus = nil
            presentationCache = DayTimelinePresentationCacheStore.value(
                for: dayTimeline.dayKey,
                rawMode: routeDisplayMode == .rawOSLocationFixes
            ) ?? Self.initialPresentationCache()
            mapSelection = nil
        }
        .onChange(of: scrollPosition.viewID(type: String.self)) { _, id in
            if let id, scrollPosition.isPositionedByUser {
                TimelineDayScrollAnchors.store(id, for: scrollAnchorKey)
            }
        }
        .onChange(of: routeDisplayMode) { _, newMode in
            didRestoreScrollAnchor = false
            didInteractWithScroll = false
            presentationCache = DayTimelinePresentationCacheStore.value(
                for: dayTimeline.dayKey,
                rawMode: newMode == .rawOSLocationFixes
            ) ?? Self.initialPresentationCache()
            mapSelection = nil
        }
        .sheet(isPresented: $isReviewingImportedData) {
            NavigationStack {
                ImportedRouteDataView(
                    modelContext: modelContext,
                    initialDate: dayTimeline.dayStart
                )
            }
        }
        .confirmationDialog("Delete Entry?", item: $pendingDeletionEntry, titleVisibility: .visible) { entry in
            if case .place(let placeSnapshot) = entry,
               let place = resolvePlace(placeSnapshot.id),
               TimelineDeletion.canMergeAdjacentRoutes(for: place) {
                Button("Delete and Merge Routes", role: .destructive) {
                    delete(entry: entry, mergeAdjacentRoutes: true)
                }
            }
            Button("Delete", role: .destructive) { delete(entry: entry) }
            Button(role: .cancel) {}
        } message: { _ in
            Text("This removes the entry from the timeline. You can undo the deletion afterwards.")
        }
        .alert("Could Not Delete", isPresented: $isShowingDeletionError) {
        } message: {
            Text(deletionErrorMessage)
        }
        .sheet(item: $flightMergeAnchor) { move in
            FlightMergeView(anchor: move)
        }
        .task {
            for await notification in NotificationCenter.default.notifications(named: .movesPresentFlightMerge) {
                guard !Task.isCancelled else { return }
                if let move = notification.object as? MoveSegment {
                    flightMergeAnchor = move
                }
            }
        }
    }

    private func loadTimelinePresentation(request: PresentationRequest) async {
        guard !Task.isCancelled else { return }
        isLoadingPresentation = presentationCache.timelineRows.isEmpty
        presentationLoadError = nil
        defer { if !Task.isCancelled { isLoadingPresentation = false } }
        let rawMode = request.mode == .rawOSLocationFixes
        let dayStart = dayTimeline.dayStart
        if let cached = DayTimelinePresentationCacheStore.value(for: request.dayKey, rawMode: rawMode) {
            presentationCache = cached.reformattedIfNeeded()
            importedDataStatus = cached.hasImportedRouteData
            isLoadingPresentation = false
            isShowingCachedPresentation = false
            markTimelineInteractiveIfNeeded()
            restoreTimelinePosition()
            if cached.supplementsLoaded { return }
        } else if !hasShownFreshPresentation,
                  let cached = await TimelinePresentationDiskStore.load(
                    dayKey: request.dayKey, dayStart: dayStart, rawMode: rawMode
                  )?.timeline {
            guard !Task.isCancelled, request == presentationRequest else { return }
            presentationCache = cached
            Self.launchPreview = (request.dayKey, rawMode, cached)
            importedDataStatus = cached.hasImportedRouteData
            isLoadingPresentation = false
            isShowingCachedPresentation = true
            MovesStartupInstrumentation.event("selectedDayPresentationDiskCacheHit")
            markTimelineInteractiveIfNeeded()
            restoreTimelinePosition()
        }

        MovesStartupInstrumentation.event("selectedDayPresentationStart")
        let state = MovesStartupInstrumentation.signposter.beginInterval("selectedDayPresentationFetchAndBuild")
        let snapshot: TimelineDaySnapshot
        do {
            snapshot = try await DayPresentationValueSourceCache.snapshot(
                modelContainer: modelContext.container, dayStart: dayStart, dayKey: request.dayKey,
                generation: request.generation, includeExactCounts: false, includeRouteGeometry: false
            )
        } catch {
            MovesStartupInstrumentation.signposter.endInterval("selectedDayPresentationFetchAndBuild", state)
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            presentationLoadError = error.localizedDescription
            MovesStartupInstrumentation.event("selectedDayPresentationFailed")
            return
        }
        guard !Task.isCancelled, request == presentationRequest else {
            MovesStartupInstrumentation.signposter.endInterval("selectedDayPresentationFetchAndBuild", state)
            return
        }
        // Elevation and motion-only walks arrive after the rows. Until they do, keep the
        // ones already on screen, so a refresh does not blink them out and back in.
        let keptMotion = MotionOnlyWalks.stillUnexplained(presentationCache.motionOnlyMoves, by: snapshot.moves)
        var provisional = snapshot
        provisional.moves += keptMotion
        let cache = Self.makePresentationCache(
            for: dayTimeline, source: DayPresentationValueSource(provisional), mode: request.mode,
            elevationProfile: presentationCache.elevationProfile
        )
        publish(cache, request: request, persistPreview: false)
        MovesStartupInstrumentation.signposter.endInterval("selectedDayPresentationFetchAndBuild", state)
        MovesStartupInstrumentation.event("selectedDayPresentationEnd")

        // Rows do not wait for GPS elevation work or Core Motion authorization/
        // history. Neither the map nor route matching repeats the motion query.
        async let elevation = inBackground(priority: .utility) {
            DayElevationProfileBuilder.build(
                samples: snapshot.samples.map { DayElevationSample(timestamp: $0.timestamp, elevationMeters: $0.altitude) },
                dayStart: snapshot.window?.start ?? dayStart, dayEnd: snapshot.window?.end
            )
        }
        let motion = await MotionOnlyWalks.moves(for: snapshot, dayKey: request.dayKey)
        let profile = await elevation
        guard !Task.isCancelled, request == presentationRequest else { return }
        var supplemented = snapshot
        supplemented.moves += motion
        let final: DayTimelinePresentationCache
        if motion.isEmpty, keptMotion.isEmpty {
            var value = cache
            value.elevationProfile = profile
            value.supplementsLoaded = true
            final = value
        } else {
            final = Self.makePresentationCache(
                for: dayTimeline, source: DayPresentationValueSource(supplemented), mode: request.mode,
                elevationProfile: profile, supplementsLoaded: true
            )
        }
        publish(final, request: request, persistPreview: true)
    }

    private func publish(_ cache: DayTimelinePresentationCache, request: PresentationRequest, persistPreview: Bool) {
        let rawMode = request.mode == .rawOSLocationFixes
        presentationCache = cache
        importedDataStatus = cache.hasImportedRouteData
        DayTimelinePresentationCacheStore.store(cache, for: request.dayKey, rawMode: rawMode)
        if persistPreview {
            TimelinePresentationDiskStore.save(
                timeline: cache, map: nil, dayKey: request.dayKey, dayStart: dayTimeline.dayStart, rawMode: rawMode
            )
        }
        isLoadingPresentation = false
        isShowingCachedPresentation = false
        hasShownFreshPresentation = true
        Self.launchPreview = nil
        markTimelineInteractiveIfNeeded()
        restoreTimelinePosition()
    }

    private var scrollAnchorKey: String { "\(dayTimeline.dayKey)|\(routeDisplayMode.rawValue)" }

    private func restoreTimelinePosition() {
        guard !timelineScrollState.isScrolling else { return }
        if let id = focusedPlaceID, appliedFocusID != id,
           let target = timelineRows.first(where: { $0.entry.mapSelection == .place(id) }) {
            appliedFocusID = id
            didRestoreScrollAnchor = true
            mapSelection = .place(id)
            scrollPosition.scrollTo(id: target.id, anchor: .center)
        } else if !didRestoreScrollAnchor, !didInteractWithScroll, !presentationCache.timelineRows.isEmpty {
            didRestoreScrollAnchor = true
            if let anchor = TimelineDayScrollAnchors.value(for: scrollAnchorKey),
               presentationCache.timelineRows.contains(where: { $0.id == anchor }) {
                scrollPosition.scrollTo(id: anchor, anchor: .top)
            }
        }
    }

    private func timelineScrollPhaseChanged(_ phase: ScrollPhase) {
        timelineScrollState.isScrolling = phase.isScrolling
        if phase == .tracking || phase == .interacting { didInteractWithScroll = true }
        if phase == .idle { restoreTimelinePosition() }
    }

    private func markTimelineInteractiveIfNeeded() {
        guard isActive else { return }
        MovesStartupMilestone.markFirstTimelineInteractive()
    }

    private var macContent: some View {
        VStack(spacing: 10) {
            if !defersAuxiliaryPresentationUntilRowsPublish {
                DayMapStrip(
                    dayTimeline: dayTimeline,
                    isActive: isActive,
                    selection: $mapSelection,
                    liveRouteSnapshot: liveRouteSnapshot,
                    scrollState: timelineScrollState
                )
                .equatable()
            }

            importedDataReviewButton

            ScrollView {
                timelinePanel(usesSelection: true)
                elevationPanel
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scrollPosition($scrollPosition, anchor: .top)
            .onScrollPhaseChange { _, phase in timelineScrollPhaseChanged(phase) }
            .scrollEdgeEffectStyle(.soft, for: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .safeAreaPadding(.horizontal, 14)
        .safeAreaInset(edge: .bottom, spacing: 10) {
            daySummaryPanel
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
        }
    }

    private func portraitContent(topInset: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 10) {
                if !usesCompactMapHero,
                   !defersAuxiliaryPresentationUntilRowsPublish {
                    DayMapStrip(
                        dayTimeline: dayTimeline,
                        isActive: isActive,
                        selection: $mapSelection,
                        liveRouteSnapshot: liveRouteSnapshot,
                        scrollState: timelineScrollState
                    )
                    .equatable()
                }

                importedDataReviewButton

                timelinePanel(usesSelection: false)

                elevationPanel

                daySummaryPanel
            }
            .safeAreaPadding(.horizontal, 14)
            .safeAreaPadding(.bottom, 24)
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            max(0, geometry.contentOffset.y + geometry.contentInsets.top)
        } action: { _, newOffset in
            timelineScrollState.offset = newOffset
        }
        .scrollPosition($scrollPosition, anchor: .top)
        .onScrollPhaseChange { _, phase in timelineScrollPhaseChanged(phase) }
        .fadesUnderTopBars(height: topInset)
        .scrollingHero(
            height: DayMapStrip.collapsedMapHeight,
            enabled: usesCompactMapHero && !defersAuxiliaryPresentationUntilRowsPublish
        ) {
            if !defersAuxiliaryPresentationUntilRowsPublish {
                DayMapStrip(
                    dayTimeline: dayTimeline,
                    isActive: isActive,
                    selection: $mapSelection,
                    liveRouteSnapshot: liveRouteSnapshot,
                    fillsAvailableSpace: true,
                    usesHeroStyle: true,
                    topInset: topInset,
                    fullScreenMapState: $isShowingFullScreenMap,
                    scrollState: timelineScrollState
                )
                .equatable()
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .overlay(alignment: .top) {
            if usesCompactMapHero && !defersAuxiliaryPresentationUntilRowsPublish {
                TimelineScrollMapButtonOverlay(
                    scrollState: timelineScrollState,
                    isFullScreen: $isShowingFullScreenMap
                )
            }
        }
    }

    private func landscapeContent(topInset: CGFloat) -> some View {
        LandscapeSplitView {
            if !defersAuxiliaryPresentationUntilRowsPublish {
                DayMapStrip(
                    dayTimeline: dayTimeline,
                    isActive: isActive,
                    selection: $mapSelection,
                    liveRouteSnapshot: liveRouteSnapshot,
                    fillsAvailableSpace: true,
                    scrollState: timelineScrollState
                )
                .equatable()
            } else {
                Color.clear
            }
        } controlPane: {
            ScrollView {
                VStack(spacing: 10) {
                    HStack {
                        Text("Places & Moves")
                            .font(.system(size: 17, weight: .bold, design: .rounded))

                        Spacer()

                        LandscapePaneSideButton()
                    }
                    .padding(.horizontal, 4)

                    timelinePanel(usesSelection: true)

                    elevationPanel

                    importedDataReviewButton

                    daySummaryPanel
                }
                .safeAreaPadding(.bottom, 12)
            }
            .scrollPosition($scrollPosition, anchor: .top)
            .onScrollPhaseChange { _, phase in timelineScrollPhaseChanged(phase) }
            .scrollIndicators(.hidden)
            .fadesUnderTopBars(height: topInset)
        }
        .safeAreaPadding(.horizontal, 14)
    }

    private var daySummaryPanel: some View {
        DayTransportSummaryView(
            metrics: transportSummaryMetrics,
            hasData: hasTransportSummaryData
        )
        .panelSurface()
    }

    @ViewBuilder
    private var elevationPanel: some View {
        if let profile = presentationCache.elevationProfile {
            DayElevationProfileView(
                dayStart: presentationCache.window?.start ?? dayTimeline.dayStart,
                customDayEnd: presentationCache.window?.end,
                profile: profile
            )
                .panelSurface()
        }
    }

    @ViewBuilder
    private var importedDataReviewButton: some View {
        if importedDataStatus == true {
            Button {
                isReviewingImportedData = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "tray.and.arrow.down.fill")
                        .foregroundStyle(MovesPalette.routeTracking)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Review imported data")
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                        Text("Review or delete imported routes for this day")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .panelSurface()
        }
    }

    @ViewBuilder
    private func timelinePanel(usesSelection: Bool) -> some View {
        let rows = timelineRows
        let rawFixCount = rows.reduce(into: 0) { count, row in
            if case .rawFix = row.entry { count += 1 }
        }

        VStack(spacing: 0) {
            if let travel = presentationCache.travel {
                TimelineDayTravelBanner(travel: travel)
                Divider()
            }

            if isShowingCachedPresentation {
                Label("Refreshing latest recorded data…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                Divider()
            }

            if routeDisplayMode == .rawOSLocationFixes,
               rawFixCount >= TimelinePresentationLimits.maxTimelineRawFixes {
                Text("Showing the latest \(TimelinePresentationLimits.maxTimelineRawFixes) loaded raw OS location fixes.")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                Divider()
            }

            if presentationCache.omittedMoveCount > 0 {
                let moveCount = displayedMoveCount(in: rows)
                Text("Showing the latest \(moveCount) of \(moveCount + presentationCache.omittedMoveCount) routes.")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                Divider()
            }

            if rows.isEmpty {
                emptyTimelinePanel
            } else {
                timelineList(rows: rows, usesSelection: usesSelection)
            }
        }
        .panelSurface()
    }

    @ViewBuilder
    private func timelineGuessBar(for entry: TimelineEntry) -> some View {
        if case .move(let move) = entry, move.isTransportModeGuess == true {
            TransportModeGuessBar(moveID: move.id, mode: move.transportMode)
                .padding(.leading, 90)
                .padding(.bottom, 8)
        }
    }

    private func displayedMoveCount(in rows: [TimelineEntryRow]) -> Int {
        rows.reduce(into: 0) { count, row in
            if case .move = row.entry {
                count += 1
            }
        }
    }

    private var emptyTimelinePanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isLoadingPresentation {
                ProgressView("Loading…")
                    .font(.headline)
            } else if let presentationLoadError {
                Text("Couldn’t load this day’s timeline.")
                    .font(.headline)
                Text(presentationLoadError)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Retry") {
                    self.presentationLoadError = nil
                    presentationGeneration &+= 1
                }
                .buttonStyle(.bordered)
            } else {
                Text("No segments for this day yet.")
                    .font(.headline)

                if presentationCache.sampleCount > 0 {
                    Text("\(presentationCache.sampleCount) location sample\(presentationCache.sampleCount == 1 ? "" : "s") captured. Waiting for the next visit or move.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Visits and moves appear here as they are recorded or imported.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface()
    }

    private func timelineList(rows: [TimelineEntryRow], usesSelection: Bool) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(rows.enumerated(), id: \.element.id) { index, row in
                timelineRowContainer(row, isFirst: index == 0, isLast: index == rows.count - 1,
                                     usesSelection: usesSelection)
                    .id(row.id)
            }
        }
        .scrollTargetLayout()
    }

    private func timelineRowContainer(
        _ row: TimelineEntryRow, isFirst: Bool, isLast: Bool, usesSelection: Bool
    ) -> some View {
        let highlighted = mapSelection == row.entry.mapSelection && (usesSelection || focusedPlaceID != nil)
        return VStack(spacing: 0) {
            if usesSelection {
                selectableTimelineRow(row, isFirst: isFirst, isLast: isLast)
            } else {
                timelineRow(for: row, isFirst: isFirst, isLast: isLast)
            }
            timelineGuessBar(for: row.entry)
            if !isLast { Divider().padding(.leading, 82) }
        }
        .timelineDeletionSwipeAction(entry: row.entry) { pendingDeletionEntry = row.entry }
        .timelineContextMenu(entry: row.entry) { pendingDeletionEntry = row.entry }
        .background {
            if highlighted {
                RoundedRectangle(cornerRadius: 10)
                    .fill(row.presentation.iconTint.opacity(0.15))
                    .padding(.horizontal, 3)
                    .padding(.vertical, 2)
            }
        }
    }

    private func selectableTimelineRow(_ row: TimelineEntryRow, isFirst: Bool, isLast: Bool) -> some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    mapSelection = row.entry.mapSelection
                }
            } label: {
                StorylineRow(presentation: row.presentation, isFirst: isFirst, isLast: isLast,
                             pointOfInterestQuery: pointOfInterestQuery(for: row.entry))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            timelineDetailLink(for: row)
        }
    }

    @ViewBuilder
    private func timelineDetailLink(for row: TimelineEntryRow) -> some View {
        switch row.entry {
        case .place(let place):
            NavigationLink {
                TimelinePlaceDetailByIDView(id: place.id)
            } label: {
                detailChevron
            }
            .buttonStyle(.plain)

        case .move(let move) where move.isMotionOnlyEpisode == true:
            EmptyView()

        case .move(let move):
            NavigationLink {
                TimelineMoveDetailByIDView(id: move.id)
            } label: {
                detailChevron
            }
            .buttonStyle(.plain)

        case .liveRoute, .start, .sample, .rawFix:
            EmptyView()
        }
    }

    private var detailChevron: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 36, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("Open details")
    }

    @ViewBuilder
    private func timelineRow(for row: TimelineEntryRow, isFirst: Bool, isLast: Bool) -> some View {
        switch row.entry {
        case .place(let place):
            NavigationLink {
                TimelinePlaceDetailByIDView(id: place.id)
            } label: {
                StorylineRow(
                    presentation: row.presentation,
                    isFirst: isFirst,
                    isLast: isLast,
                    pointOfInterestQuery: pointOfInterestQuery(for: row.entry)
                )
            }
            .buttonStyle(.plain)

        case .move(let segment) where segment.isMotionOnlyEpisode == true:
            StorylineRow(presentation: row.presentation, isFirst: isFirst, isLast: isLast)

        case .move(let segment):
            NavigationLink {
                TimelineMoveDetailByIDView(id: segment.id)
            } label: {
                StorylineRow(presentation: row.presentation, isFirst: isFirst, isLast: isLast)
            }
            .buttonStyle(.plain)

        case .liveRoute:
            StorylineRow(presentation: row.presentation, isFirst: isFirst, isLast: isLast)

        case .start:
            StorylineRow(presentation: row.presentation, isFirst: isFirst, isLast: isLast)

        case .sample, .rawFix:
            StorylineRow(presentation: row.presentation, isFirst: isFirst, isLast: isLast)
        }
    }

    private func pointOfInterestQuery(for entry: TimelineEntry) -> StayPointOfInterestQuery? {
        guard case .place(let place) = entry else { return nil }
        return StayPointOfInterestQuery(
            place: place,
            regularPlaces: regularPlaceModels.map(RegularPlaceDefinitionDTO.init)
        )
    }

    private var provisionalSampleLookupKey: String {
        guard let latestSample = presentationCache.latestSample else { return "none" }
        return Self.sampleLookupKey(for: latestSample, sampleCount: presentationCache.sampleCount) + "|\(presentationGeneration)"
    }

    private func provisionalSampleTitle(for sample: TimelineSampleSnapshot) -> String? {
        let key = Self.sampleLookupKey(for: sample, sampleCount: presentationCache.sampleCount)
        guard provisionalSampleResolvedKey == key else { return nil }
        return provisionalSampleResolvedTitle
    }

    @MainActor
    private func resolveProvisionalSampleTitle() async {
        guard let latestSample = presentationCache.latestSample else {
            provisionalSampleResolvedKey = nil
            provisionalSampleResolvedTitle = nil
            return
        }

        let key = Self.sampleLookupKey(for: latestSample, sampleCount: presentationCache.sampleCount)
        provisionalSampleResolvedKey = key
        provisionalSampleResolvedTitle = nil

        let container = modelContext.container
        let worker = await makeBackgroundWorker { RegularPlaceQueryWorker(modelContainer: container) }
        if let localName = try? await inBackground({ try await worker.localName(for: latestSample) }) {
            guard provisionalSampleResolvedKey == key, !Task.isCancelled else { return }
            provisionalSampleResolvedTitle = localName
            return
        }

        guard latestSample.horizontalAccuracy > 0, latestSample.horizontalAccuracy <= 250 else {
            return
        }

        let resolved = await Self.provisionalPlaceNameResolver.resolveName(for: latestSample.coordinate)
        guard provisionalSampleResolvedKey == key else { return }
        provisionalSampleResolvedTitle = resolved?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sampleLookupKey(for sample: TimelineSampleSnapshot, sampleCount: Int) -> String {
        let timestamp = Int(sample.timestamp.timeIntervalSince1970.rounded())
        return "\(sample.dedupeKey)|\(timestamp)|\(sampleCount)"
    }

    private func delete(entry: TimelineEntry, mergeAdjacentRoutes: Bool = false) {
        do {
            switch entry {
            case .place(let placeSnapshot):
                guard let place = resolvePlace(placeSnapshot.id) else { return }
                try TimelineDeletion.delete(
                    place: place,
                    mergeAdjacentRoutes: mergeAdjacentRoutes,
                    in: modelContext,
                    undoManager: undoController.manager
                )
            case .move(let moveSnapshot):
                guard let move = resolveMove(moveSnapshot.id) else { return }
                try TimelineDeletion.delete(move: move, in: modelContext, undoManager: undoController.manager)
            case .sample(let sampleSnapshot, _, _), .rawFix(let sampleSnapshot):
                guard let sample = resolveSample(dedupeKey: sampleSnapshot.dedupeKey, timestamp: sampleSnapshot.timestamp) else { return }
                try TimelineDeletion.delete(sample: sample, in: modelContext, undoManager: undoController.manager)
            case .liveRoute, .start: return
            }
            mapSelection = nil
        } catch {
            deletionErrorMessage = error.localizedDescription
            isShowingDeletionError = true
        }
    }

    private func resolvePlace(_ id: UUID) -> VisitPlace? {
        var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func resolveMove(_ id: UUID) -> MoveSegment? {
        var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func resolveSample(dedupeKey: String, timestamp: Date) -> LocationSample? {
        var descriptor = FetchDescriptor<LocationSample>(predicate: #Predicate {
            $0.dedupeKey == dedupeKey && $0.timestamp == timestamp
        })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }
}

private struct TimelineDayTravelBanner: View {
    let travel: TimelineDayTravel
    @State private var names: (from: String, to: String)?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if travel.startZoneIdentifier != travel.endZoneIdentifier, travel.offsetChange != 0 {
                Label {
                    Text(verbatim: TimelineTimeZones.travelLabel(
                        travel,
                        from: names?.from ?? TimelineTimeZones.fallbackPlaceName(travel.startZoneIdentifier),
                        to: names?.to ?? TimelineTimeZones.fallbackPlaceName(travel.endZoneIdentifier)
                    ))
                } icon: {
                    Image(systemName: "globe")
                }
            }
            ForEach(travel.skippedDayKeys, id: \.self) { key in
                if let date = TimelineDayProjection.midnight(dayKey: key, in: .current) {
                    Label("\(date.formatted(.dateTime.weekday(.wide).day().month(.wide))) was skipped crossing the date line",
                          systemImage: "calendar.badge.minus")
                }
            }
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .task(id: "\(travel.startZoneIdentifier)|\(travel.endZoneIdentifier)") {
            func name(_ latitude: Double?, _ longitude: Double?, zone: String) async -> String {
                if let latitude, let longitude,
                   let locality = await PlaceTimeZoneLookup.shared.info(
                       for: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))?.locality {
                    return locality
                }
                return TimelineTimeZones.fallbackPlaceName(zone)
            }
            names = (
                await name(travel.startLatitude, travel.startLongitude, zone: travel.startZoneIdentifier),
                await name(travel.endLatitude, travel.endLongitude, zone: travel.endZoneIdentifier)
            )
        }
    }
}

/// One tap confirms an uncertain automatic mode; the menu picks another one.
/// Either way it is stored as the user's own choice.
struct TransportModeGuessBar: View {
    @Environment(\.modelContext) private var modelContext
    let moveID: UUID
    let mode: TransportMode

    var body: some View {
        HStack(spacing: 8) {
            if mode != .unknown {
                Button("Confirm \(mode.title)", systemImage: "checkmark") { apply(mode) }
            }
            Menu("Change", systemImage: "arrow.triangle.branch") {
                ForEach(TransportMode.allCases.filter { $0 != .unknown && $0 != .stationary && $0 != mode }) { option in
                    Button(option.title, systemImage: option.symbolName) { apply(option) }
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func apply(_ choice: TransportMode) {
        let moveID = moveID
        var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == moveID })
        descriptor.fetchLimit = 1
        guard let move = try? modelContext.fetch(descriptor).first else { return }
        let changed = move.transportMode != choice
        move.setTransportMode(choice, provenance: .manual)
        if changed { move.clearCachedRouteCoordinates() }
        do {
            try modelContext.save()
            TimelineMutationNotifier.didChange(dayKey: move.dayTimeline?.dayKey, objectID: move.id)
        } catch {
            modelContext.rollback()
        }
    }
}

private struct TimelinePlaceDetailByIDView: View {
    @Environment(\.modelContext) private var modelContext
    let id: UUID

    var body: some View {
        if let place = resolve() {
            PlaceMapDetailView(place: place)
        } else {
            ContentUnavailableView("Visit Unavailable", systemImage: "mappin.slash")
        }
    }

    private func resolve() -> VisitPlace? {
        var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }
}

private struct TimelineMoveDetailByIDView: View {
    @Environment(\.modelContext) private var modelContext
    let id: UUID

    var body: some View {
        if let move = resolve() {
            MoveMapDetailView(segment: move)
        } else {
            ContentUnavailableView("Activity Unavailable", systemImage: "figure.walk.motion")
        }
    }

    private func resolve() -> MoveSegment? {
        var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }
}

@Observable
@MainActor
final class TimelineScrollOffsetState {
    var offset: CGFloat = 0
    var isScrolling = false
}

/// Observes only the scroll value used by the floating control. The parent page
/// and its timeline presentation never read `offset`, so scroll ticks are scoped
/// to this lightweight overlay.
private struct TimelineScrollMapButtonOverlay: View {
    let scrollState: TimelineScrollOffsetState
    @Binding var isFullScreen: Bool
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private var buttonOpacity: CGFloat {
        TimelineScrollOverlayPresentation.buttonOpacity(for: scrollState.offset)
    }

    var body: some View {
        VStack {
            Spacer()

            HStack {
                Spacer()
                TimelineFullScreenMapButton(isFullScreen: $isFullScreen)
                    .padding(10)
                    .opacity(buttonOpacity)
                    .allowsHitTesting(buttonOpacity > 0.01)
                    .accessibilityHidden(buttonOpacity <= 0.01)
            }
        }
        .frame(height: DayMapStrip.collapsedMapHeight)
        .animation(reducesMotion ? nil : .easeOut(duration: 0.16), value: buttonOpacity <= 0.01)
    }
}

enum TimelineScrollOverlayPresentation {
    static func buttonOpacity(for scrollOffset: CGFloat) -> CGFloat {
        max(0, 1 - min(max(0, scrollOffset) / 28, 1))
    }
}

enum TimelineMapRawFixPresentation {
    static func selectionKey(for sample: TimelineSampleSnapshot) -> String {
        "\(sample.deviceIdentifier)|\(sample.dedupeKey)"
    }

    static func fixes(from samples: [LocationSample]) -> [LocationSample] {
        RawLocationFixPresentation.orderedTimelineFixes(
            from: samples,
            limit: TimelinePresentationLimits.maxTimelineRawFixes
        )
    }

    static func fixes(from samples: [TimelineSampleSnapshot]) -> [TimelineSampleSnapshot] {
        Array(
            samples.filter { $0.source.isOSLocationFix && CLLocationCoordinate2DIsValid($0.coordinate) }
                .sorted {
                    if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                    return $0.dedupeKey < $1.dedupeKey
                }
                .suffix(TimelinePresentationLimits.maxTimelineRawFixes)
        )
    }
}

private extension View {
    /// Rows stay visible behind the glass toolbar and day header, but faint enough
    /// that the title and the clock, which have no glass, remain readable.
    func fadesUnderTopBars(height: CGFloat) -> some View {
        scrollEdgeEffectHidden(true, for: .top)
        .mask {
            VStack(spacing: 0) {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.2), location: 0),
                        .init(color: .black.opacity(0.3), location: 0.6),
                        .init(color: .black, location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: height)
                Color.black
            }
            .ignoresSafeArea()
        }
    }
}

private extension View {
    @ViewBuilder
    func timelineDeletionSwipeAction(entry: TimelineEntry, action: @escaping () -> Void) -> some View {
        if entry.isDeletable {
            swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive, action: action) {
                    Label("Delete", systemImage: "trash")
                }
            }
        } else {
            self
        }
    }
}

private extension View {
    func timelineContextMenu(entry: TimelineEntry, requestDelete: @escaping () -> Void) -> some View {
        contextMenu {
            TimelineEntryContextMenu(entry: entry, requestDelete: requestDelete)
        }
    }
}

/// Keep contextual choices local to the selected activity. This mirrors the
/// discoverable, lightweight actions recommended for context menus while
/// leaving longer editing flows in the detail screen.
///
/// The menu is its own view so SwiftUI resolves models and builds export
/// payloads only when the menu opens, not on every timeline row redraw.
private struct TimelineEntryContextMenu: View {
    @Environment(\.modelContext) private var modelContext
    let entry: TimelineEntry
    let requestDelete: () -> Void

    var body: some View {
        Group {
            switch entry {
            case .move(let moveSnapshot):
                if let move = resolveMove(moveSnapshot.id) {
                exportActions(for: move)

                Divider()

                Menu("Activity", systemImage: "figure.walk") {
                    Button("Duplicate Activity", systemImage: "plus.square.on.square") {
                        duplicate(move)
                    }

                    Button("Simplify Route", systemImage: "point.3.connected.trianglepath.dotted") {
                        simplifyRoute(for: move)
                    }
                    .disabled(routeCoordinates(for: move).count < 3)

                    Button("Reset Route Edits", systemImage: "arrow.uturn.backward") {
                        move.clearManualRouteCoordinates()
                        do {
                            try modelContext.save()
                            TimelineMutationNotifier.didChange(dayKey: move.dayTimeline?.dayKey, objectID: move.id)
                        } catch {
                            modelContext.rollback()
                        }
                    }
                    .disabled(!move.hasManualRouteCoordinates)

                    Menu("Change Transport", systemImage: "arrow.triangle.branch") {
                        ForEach(TransportMode.allCases) { mode in
                            Button {
                                move.setTransportMode(mode, provenance: .manual)
                                move.clearCachedRouteCoordinates()
                                do {
                                    try modelContext.save()
                                    if let dayKey = move.dayTimeline?.dayKey {
                                        ExplorationIncrementalHooks.enqueueLiveDay(dayKey)
                                    }
                                    TimelineMutationNotifier.didChange(dayKey: move.dayTimeline?.dayKey, objectID: move.id)
                                } catch {
                                    modelContext.rollback()
                                }
                            } label: {
                                Label(mode.title, systemImage: mode.symbolName)
                            }
                        }
                    }

                    Button(move.isExcludedFromConnectionStatistics ? "Include in Statistics" : "Exclude from Statistics", systemImage: "chart.bar") {
                        move.isExcludedFromConnectionStatistics.toggle()
                        try? modelContext.save()
                    }
                }

                Divider()
                Button("Merge into Flight…", systemImage: "arrow.triangle.merge") {
                    NotificationCenter.default.post(name: .movesPresentFlightMerge, object: move)
                }

                Divider()
                Button("Delete Activity", systemImage: "trash", role: .destructive, action: requestDelete)
                }

            case .place(let placeSnapshot):
                if let place = resolvePlace(placeSnapshot.id) {
                    exportActions(for: place)
                    Divider()
                    Button("Delete Place", systemImage: "trash", role: .destructive, action: requestDelete)
                }

            case .sample, .rawFix:
                Button("Delete Sample", systemImage: "trash", role: .destructive, action: requestDelete)

            case .liveRoute, .start:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func exportActions(for move: MoveSegment) -> some View {
        ForEach(TimelineExportFormat.allCases, id: \.self) { format in
            if let payload = TimelineExporter.makePayload(
                move: move,
                format: format,
                fileStem: "moves-\(move.timelineStartDate.formatted(.iso8601.year().month().day()))-\(move.transportMode.rawValue)"
            ) {
                ShareLink(
                    item: TimelineShareFile(data: payload.data, filename: payload.filename,
                                            motionInterval: payload.motionInterval,
                                            motionEvidence: payload.motionEvidence),
                    preview: SharePreview(payload.filename)
                ) {
                    Label("Export \(format.title)", systemImage: "doc.badge.arrow.up")
                }
            } else {
                Label("Export \(format.title) unavailable", systemImage: "exclamationmark.triangle")
                    .disabled(true)
            }
        }
    }

    @ViewBuilder
    private func exportActions(for place: VisitPlace) -> some View {
        ForEach(TimelineExportFormat.allCases, id: \.self) { format in
            if let payload = TimelineExporter.makePayload(
                place: place,
                format: format,
                fileStem: "moves-\(place.arrivalDate.formatted(.iso8601.year().month().day()))-place"
            ) {
                ShareLink(
                    item: TimelineShareFile(data: payload.data, filename: payload.filename),
                    preview: SharePreview(payload.filename)
                ) {
                    Label("Export \(format.title)", systemImage: "doc.badge.arrow.up")
                }
            }
        }
    }

    private func duplicate(_ move: MoveSegment) {
        let duplicate = MoveSegment(
            dedupeKey: "manual-duplicate-\(UUID().uuidString)",
            startDate: move.startDate,
            endDate: move.endDate,
            transportMode: move.transportMode,
            distanceMeters: move.distanceMeters,
            stepCount: move.stepCount,
            comment: move.comment
        )
        duplicate.deviceIdentifier = move.deviceIdentifier
        duplicate.startPlace = move.startPlace
        duplicate.endPlace = move.endPlace
        duplicate.dayTimeline = move.dayTimeline
        if move.isMotionOnlyRoundTrip {
            duplicate.reconstructionAnchorsData = MoveSegment.motionOnlyReconstructionAnchors
        }

        let route = move.manualRouteCoordinates ?? MoveRouteGeometry.rawCoordinates(for: move)
        if route.count > 1 {
            duplicate.storeManualRouteCoordinates(route)
        }

        modelContext.insert(duplicate)
        do {
            try modelContext.save()
            TimelineMutationNotifier.didChange(dayKey: duplicate.dayTimeline?.dayKey, objectID: duplicate.id)
        } catch {
            modelContext.rollback()
        }
    }

    private func simplifyRoute(for move: MoveSegment) {
        let coordinates = routeCoordinates(for: move)
        guard coordinates.count > 2 else { return }

        // Retain turns that are at least 15 m apart, always keeping both ends.
        // This is intentionally non-destructive: reset returns to the captured route.
        var simplified = [coordinates[0]]
        for coordinate in coordinates.dropFirst().dropLast() {
            if RouteCoordinateOps.distanceMeters(from: simplified[simplified.count - 1], to: coordinate) >= 15 {
                simplified.append(coordinate)
            }
        }
        simplified.append(coordinates[coordinates.count - 1])
        guard simplified.count < coordinates.count else { return }

        move.storeManualRouteCoordinates(simplified)
        do {
            try modelContext.save()
            TimelineMutationNotifier.didChange(dayKey: move.dayTimeline?.dayKey, objectID: move.id)
        } catch {
            modelContext.rollback()
        }
    }

    private func routeCoordinates(for move: MoveSegment) -> [CLLocationCoordinate2D] {
        move.manualRouteCoordinates ?? MoveRouteGeometry.rawCoordinates(for: move)
    }

    private func resolveMove(_ id: UUID) -> MoveSegment? {
        var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func resolvePlace(_ id: UUID) -> VisitPlace? {
        var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }
}

struct DayElevationSample: Sendable, Equatable {
    let timestamp: Date
    let elevationMeters: Double
}

struct DayElevationPoint: Identifiable, Codable, Sendable, Equatable {
    let timestamp: Date
    let elevationMeters: Double

    var id: Date { timestamp }
}

struct DayElevationSegment: Identifiable, Codable, Sendable, Equatable {
    let points: [DayElevationPoint]

    var id: String {
        guard let first = points.first, let last = points.last else { return "empty" }
        return "\(first.timestamp.timeIntervalSince1970)-\(last.timestamp.timeIntervalSince1970)"
    }
}

struct DayElevationProfile: Codable, Sendable, Equatable {
    let segments: [DayElevationSegment]
    let minimumElevationMeters: Double
    let maximumElevationMeters: Double

    var isEmpty: Bool { segments.allSatisfy { $0.points.isEmpty } }

    var yDomain: ClosedRange<Double> {
        guard minimumElevationMeters < maximumElevationMeters else {
            let padding = max(abs(minimumElevationMeters) * 0.05, 10)
            return (minimumElevationMeters - padding)...(maximumElevationMeters + padding)
        }

        let padding = max((maximumElevationMeters - minimumElevationMeters) * 0.12, 10)
        return (minimumElevationMeters - padding)...(maximumElevationMeters + padding)
    }
}

enum DayElevationProfileBuilder {
    static let defaultMaximumPointCount = 180

    static func build(
        samples: [DayElevationSample],
        dayStart: Date,
        dayEnd customDayEnd: Date? = nil,
        maximumPointCount: Int = defaultMaximumPointCount
    ) -> DayElevationProfile? {
        let dayEnd = customDayEnd
            ?? Calendar.autoupdatingCurrent.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 60 * 60)
        let sorted = samples
            .filter {
                $0.timestamp >= dayStart
                    && $0.timestamp < dayEnd
                    && TimelineElevationRules.isTrustworthy($0.elevationMeters)
            }
            .sorted { $0.timestamp < $1.timestamp }

        guard !sorted.isEmpty else { return nil }

        var deduplicated: [DayElevationSample] = []
        deduplicated.reserveCapacity(sorted.count)
        for sample in sorted {
            if let previous = deduplicated.last,
               sample.timestamp.timeIntervalSince(previous.timestamp)
                    <= TimelineElevationRules.duplicateTimestampTolerance {
                deduplicated[deduplicated.count - 1] = sample
            } else {
                deduplicated.append(sample)
            }
        }

        var rawSegments: [[DayElevationPoint]] = [[]]
        for sample in deduplicated {
            if let previous = rawSegments[rawSegments.count - 1].last,
               sample.timestamp.timeIntervalSince(previous.timestamp) > TimelineElevationRules.maximumProfileGap {
                rawSegments.append([])
            }
            rawSegments[rawSegments.count - 1].append(
                DayElevationPoint(
                    timestamp: sample.timestamp,
                    elevationMeters: sample.elevationMeters
                )
            )
        }

        let nonEmptySegments = rawSegments.filter { !$0.isEmpty }
        guard !nonEmptySegments.isEmpty else { return nil }
        let pointBudget = max(maximumPointCount, nonEmptySegments.count * 2)
        let totalPointCount = nonEmptySegments.reduce(0) { $0 + $1.count }
        var budgets = nonEmptySegments.map { segment in
            max(2, Int((Double(segment.count) / Double(totalPointCount) * Double(pointBudget)).rounded()))
        }
        while budgets.reduce(0, +) > pointBudget {
            guard let index = budgets.indices.max(by: { budgets[$0] < budgets[$1] }), budgets[index] > 2 else {
                break
            }
            budgets[index] -= 1
        }

        let segments = zip(nonEmptySegments, budgets).map { points, budget in
            DayElevationSegment(points: downsample(points, maximumPointCount: min(budget, points.count)))
        }
        let elevations = deduplicated.map(\.elevationMeters)
        return DayElevationProfile(
            segments: segments,
            minimumElevationMeters: elevations.min() ?? 0,
            maximumElevationMeters: elevations.max() ?? 0
        )
    }

    private static func downsample(
        _ points: [DayElevationPoint],
        maximumPointCount: Int
    ) -> [DayElevationPoint] {
        guard points.count > maximumPointCount else { return points }
        if maximumPointCount <= 1 {
            return [points[0]]
        }
        if maximumPointCount == 2 {
            return [points[0], points[points.count - 1]]
        }

        var result = [points[0]]
        let interiorCount = maximumPointCount - 2
        let bucketWidth = Double(points.count - 2) / Double(interiorCount)
        for bucketIndex in 0..<interiorCount {
            let start = 1 + Int(floor(Double(bucketIndex) * bucketWidth))
            let end = min(
                points.count - 1,
                1 + Int(floor(Double(bucketIndex + 1) * bucketWidth))
            )
            let bucket = points[start..<max(start + 1, end)]
            if let minimum = bucket.min(by: { $0.elevationMeters < $1.elevationMeters }) {
                result.append(minimum)
            }
            if let maximum = bucket.max(by: { $0.elevationMeters < $1.elevationMeters }) {
                result.append(maximum)
            }
        }
        result.append(points[points.count - 1])

        var unique = result.sorted { $0.timestamp < $1.timestamp }
        var seen = Set<Date>()
        unique.removeAll { !seen.insert($0.timestamp).inserted }
        if unique.count > maximumPointCount {
            let step = Double(unique.count - 1) / Double(maximumPointCount - 1)
            return (0..<maximumPointCount).map { unique[Int((Double($0) * step).rounded())] }
        }
        return unique
    }
}

enum TimelinePresentationLimits {
    /// Imported data remains fully available in SwiftData. These limits only bound the
    /// interactive phone surfaces (rows, markers, and polylines).
    static let maxLoadedMoves = 240
    static let maxLoadedPlaces = 240
    static let maxLoadedSamples = TimelineDayPresentationLimits.maxLoadedSamples
    static let maxRouteSamplesPerMove = 500
    static let maxTimelineImportedMoves = 120
    static let maxTimelineMoves = 180
    static let maxTimelineRawFixes = 500
    static let maxMapImportedMoves = 60
    static let maxMapMoves = 100
    static let maxMapPlaceMarkers = 160

    struct MoveSelection {
        let moves: [MoveSegment]
        let omittedCount: Int
    }

    struct MoveSelectionValue {
        let moves: [TimelineMoveSnapshot]
        let omittedCount: Int
    }

    static func selection(
        from moves: [MoveSegment],
        maxImportedMoves: Int,
        maxTotalMoves: Int,
        importedMoveIDs: Set<UUID>? = nil
    ) -> MoveSelection {
        let importedMoves = moves.filter { move in
            importedMoveIDs?.contains(move.id) ?? move.usesImportedRoute
        }
        let importedIDs: Set<UUID>

        if importedMoves.count > maxImportedMoves {
            importedIDs = Set(
                importedMoves
                    .sorted { $0.timelineStartDate > $1.timelineStartDate }
                    .prefix(maxImportedMoves)
                    .map(\.id)
            )
        } else {
            importedIDs = Set(importedMoves.map(\.id))
        }

        var retained = moves.filter { move in
            let isImported = importedMoveIDs?.contains(move.id) ?? move.usesImportedRoute
            return !isImported || importedIDs.contains(move.id)
        }

        if retained.count > maxTotalMoves {
            let retainedIDs = Set(
                retained
                    .sorted { $0.timelineStartDate > $1.timelineStartDate }
                    .prefix(maxTotalMoves)
                    .map(\.id)
            )
            retained = retained.filter { retainedIDs.contains($0.id) }
        }

        return MoveSelection(
            moves: retained,
            omittedCount: max(0, moves.count - retained.count)
        )
    }

    static func routeSamples(from samples: [LocationSample], limit: Int = maxRouteSamplesPerMove) -> [LocationSample] {
        guard limit > 1, samples.count > limit else { return samples }

        let ordered = samples.sorted { $0.timestamp < $1.timestamp }
        let lastIndex = ordered.count - 1
        let step = Double(lastIndex) / Double(limit - 1)

        return (0..<limit).map { index in
            ordered[Int((Double(index) * step).rounded())]
        }
    }
}

private enum TimelineValuePresentationLimits {
    static func selection(
        from moves: [TimelineMoveSnapshot],
        maxImportedMoves: Int,
        maxTotalMoves: Int,
        importedMoveIDs: Set<UUID>
    ) -> TimelinePresentationLimits.MoveSelectionValue {
        let importedMoves = moves.filter { importedMoveIDs.contains($0.id) }
        let retainedImportedIDs = Set(
            importedMoves.sorted { $0.timelineStartDate > $1.timelineStartDate }
                .prefix(max(maxImportedMoves, 0)).map(\.id)
        )
        var retained = moves.filter { !importedMoveIDs.contains($0.id) || retainedImportedIDs.contains($0.id) }
        if retained.count > maxTotalMoves {
            let retainedIDs = Set(
                retained.sorted { $0.timelineStartDate > $1.timelineStartDate }
                    .prefix(max(maxTotalMoves, 0)).map(\.id)
            )
            retained = retained.filter { retainedIDs.contains($0.id) }
        }
        return TimelinePresentationLimits.MoveSelectionValue(
            moves: retained,
            omittedCount: max(0, moves.count - retained.count)
        )
    }

    static func routeSamples(from samples: [TimelineSampleSnapshot], limit: Int = TimelinePresentationLimits.maxRouteSamplesPerMove) -> [TimelineSampleSnapshot] {
        guard limit > 1, samples.count > limit else { return samples }
        let ordered = samples.sorted { $0.timestamp < $1.timestamp }
        let step = Double(ordered.count - 1) / Double(limit - 1)
        return (0..<limit).map { ordered[Int((Double($0) * step).rounded())] }
    }
}

struct TimelineMoveSourceFlags: OptionSet, Equatable, Sendable {
    let rawValue: UInt8

    static let imported = TimelineMoveSourceFlags(rawValue: 1 << 0)
    static let routeTracking = TimelineMoveSourceFlags(rawValue: 1 << 1)
    static let healthWorkout = TimelineMoveSourceFlags(rawValue: 1 << 2)
}

private struct DayPresentationValueSource {
    let visiblePlaces: [TimelinePlaceSnapshot]
    let visibleMoves: [TimelineMoveSnapshot]
    let visibleSamples: [TimelineSampleSnapshot]
    let sourcesByMoveID: [UUID: TimelineMoveSourceFlags]
    let importedMoveIDs: Set<UUID>
    let hasImportedRouteData: Bool
    let totalMoveCount: Int
    let totalSampleCount: Int
    let carriedOverPlace: TimelinePlaceSnapshot?
    let window: DateInterval?
    let travel: TimelineDayTravel?

    init(_ snapshot: TimelineDaySnapshot) {
        window = snapshot.window
        travel = snapshot.travel
        visiblePlaces = snapshot.places
        visibleMoves = snapshot.moves
        visibleSamples = snapshot.samples
        sourcesByMoveID = snapshot.sourcesByMoveID.mapValues { TimelineMoveSourceFlags(rawValue: $0) }
        importedMoveIDs = snapshot.importedMoveIDs
        hasImportedRouteData = snapshot.hasImportedRouteData
        totalMoveCount = snapshot.totalMoveCount
        totalSampleCount = snapshot.totalSampleCount
        carriedOverPlace = snapshot.carriedOverPlace
    }
}

@MainActor
@Observable
final class TimelinePresentationEpochLedger {
    struct Token: Hashable, Sendable {
        fileprivate let global: UInt64
        fileprivate let day: UInt64
    }

    private static let shared = TimelinePresentationEpochLedger()
    private var global: UInt64 = 0
    private var days: [String: UInt64] = [:]
    private var revision: UInt64 = 0

    static func token(for dayKey: String) -> Token {
        Token(global: shared.global, day: shared.days[dayKey, default: 0])
    }

    static func isCurrent(_ token: Token, for dayKey: String) -> Bool {
        token == self.token(for: dayKey)
    }

    static func invalidate(dayKey: String) {
        shared.revision &+= 1
        if shared.days.count >= 64, shared.days[dayKey] == nil {
            invalidateAll()
        }
        shared.days[dayKey] = shared.revision
    }

    static func invalidateAll() {
        shared.global &+= 1
        shared.days.removeAll(keepingCapacity: true)
    }
}

@MainActor
enum DayPresentationValueSourceCache {
    private struct Key: Hashable, Sendable {
        let container: ObjectIdentifier
        let dayKey: String
        let dayStart: Date
        let epoch: TimelinePresentationEpochLedger.Token
        let loadAll: Bool
        let includeExactCounts: Bool
    }

    private struct Flight {
        let id = UUID()
        let task: Task<TimelineDaySnapshot, Error>
    }

    private struct Revision {
        var rows: TimelineDaySnapshot?
        var geometry: TimelineDaySnapshot?
        var rowFlight: Flight?
        var geometryFlight: Flight?
        var users: Set<UUID> = []
    }

    private static var entries: [Key: Revision] = [:]
    private static var usageOrder: [Key] = []
    private static let maximumEntryCount = 3

    static func snapshot(
        modelContainer: ModelContainer,
        dayStart: Date,
        dayKey: String,
        generation: Int,
        loadAll: Bool = false,
        includeExactCounts: Bool = true,
        includeRouteGeometry: Bool = true
    ) async throws -> TimelineDaySnapshot {
        let key = Key(container: ObjectIdentifier(modelContainer), dayKey: dayKey, dayStart: dayStart,
                      epoch: TimelinePresentationEpochLedger.token(for: dayKey), loadAll: loadAll,
                      includeExactCounts: includeExactCounts)
        try Task.checkCancellation()
        let user = UUID()
        touch(key)
        entries[key, default: Revision()].users.insert(user)
        defer { release(user, from: key) }
        return try await withTaskCancellationHandler {
            let rows = try await loadRows(for: key, modelContainer: modelContainer)
            guard includeRouteGeometry else { return rows }
            return try await loadGeometry(for: key, rows: rows)
        } onCancel: {
            Task { @MainActor in release(user, from: key) }
        }
    }

    private static func loadRows(for key: Key, modelContainer: ModelContainer) async throws -> TimelineDaySnapshot {
        try Task.checkCancellation()
        if let cached = entries[key]?.rows { return cached }
        let flight = entries[key]?.rowFlight ?? Flight(task: Task {
            let worker = await makeBackgroundWorker {
                TimelineDayPresentationWorker(modelContainer: modelContainer)
            }
            return try await inBackground {
                try await worker.snapshot(
                    dayStart: key.dayStart, dayKey: key.dayKey, loadAll: key.loadAll,
                    includeExactCounts: key.includeExactCounts, includeRouteGeometry: false, retainGeometryInputs: true
                )
            }
        })
        entries[key]?.rowFlight = flight
        defer {
            if entries[key]?.rowFlight?.id == flight.id { entries[key]?.rowFlight = nil }
        }
        let rows = try await flight.task.value
        try validate(key)
        entries[key]?.rows = rows
        return rows
    }

    private static func loadGeometry(for key: Key, rows: TimelineDaySnapshot) async throws -> TimelineDaySnapshot {
        try Task.checkCancellation()
        if let cached = entries[key]?.geometry { return cached }
        let flight = entries[key]?.geometryFlight ?? Flight(task: Task {
            try await inBackground { try rows.preparingRouteGeometry() }
        })
        entries[key]?.geometryFlight = flight
        defer {
            if entries[key]?.geometryFlight?.id == flight.id { entries[key]?.geometryFlight = nil }
        }
        let geometry = try await flight.task.value
        try validate(key)
        entries[key]?.geometry = geometry
        return geometry
    }

    private static func release(_ user: UUID, from key: Key) {
        guard entries[key]?.users.remove(user) != nil, entries[key]?.users.isEmpty == true else { return }
        entries[key]?.rowFlight?.task.cancel()
        entries[key]?.rowFlight = nil
        entries[key]?.geometryFlight?.task.cancel()
        entries[key]?.geometryFlight = nil
    }

    static func remove(dayKey: String) {
        TimelinePresentationEpochLedger.invalidate(dayKey: dayKey)
        for key in Array(entries.keys) where key.dayKey == dayKey { remove(key) }
    }

    static func removeAll() {
        TimelinePresentationEpochLedger.invalidateAll()
        for key in Array(entries.keys) { remove(key) }
    }

    private static func validate(_ key: Key) throws {
        try Task.checkCancellation()
        guard entries[key] != nil, TimelinePresentationEpochLedger.isCurrent(key.epoch, for: key.dayKey) else {
            throw CancellationError()
        }
    }

    private static func touch(_ key: Key) {
        usageOrder.removeAll { $0 == key }
        usageOrder.append(key)
        while usageOrder.count > maximumEntryCount { remove(usageOrder[0]) }
    }

    private static func remove(_ key: Key) {
        let entry = entries.removeValue(forKey: key)
        entry?.rowFlight?.task.cancel()
        entry?.geometryFlight?.task.cancel()
        usageOrder.removeAll { $0 == key }
    }
}

@MainActor
enum TimelineNotificationCoalescer {
    struct PresentationChange: Sendable, Equatable {
        let affectedDayKeys: Set<String>?
        let names: Set<Notification.Name>
        let placeIDs: Set<UUID>
    }

    static func presentationChanges() -> AsyncStream<PresentationChange> {
        let names: [Notification.Name] = [
            .movesLocationSamplesDidChange, .movesMoveDataDidChange, .movesVisitedPlaceDidChange,
            .movesImportedRouteDataDidChange, .movesCloudKitImportObserved
        ]
        let (updates, input) = AsyncStream<PresentationChange>.makeStream()
        let producers = names.map { name in
            Task { @MainActor in
                for await notification in NotificationCenter.default.notifications(named: name) {
                    if let change = presentationChange(from: [notification]) { input.yield(change) }
                }
            }
        }
        return AsyncStream { output in
            let consumer = Task { @MainActor in
                var pending: PresentationChange?
                var delivery: Task<Void, Never>?
                defer { delivery?.cancel() }
                for await update in updates {
                    if let batch = pending {
                        pending = PresentationChange(
                            affectedDayKeys: batch.affectedDayKeys.flatMap { oldKeys in
                                update.affectedDayKeys.map { oldKeys.union($0) }
                            },
                            names: batch.names.union(update.names),
                            placeIDs: batch.placeIDs.union(update.placeIDs)
                        )
                    } else {
                        pending = update
                    }
                    guard delivery == nil else { continue }
                    delivery = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        if let batch = pending { output.yield(batch) }
                        pending = nil
                        delivery = nil
                    }
                }
            }
            output.onTermination = { _ in
                producers.forEach { $0.cancel() }
                input.finish()
                consumer.cancel()
            }
        }
    }

    static func presentationChange(from notifications: [Notification]) -> PresentationChange? {
        guard !notifications.isEmpty else { return nil }
        let scopes = notifications.compactMap(affectedDayKeys)
        return PresentationChange(
            affectedDayKeys: scopes.count == notifications.count ? scopes.reduce(into: []) { $0.formUnion($1) } : nil,
            names: Set(notifications.map(\.name)),
            placeIDs: Set(notifications.filter { $0.name == .movesVisitedPlaceDidChange }.flatMap { notification in
                let objectID = (notification.object as? UUID).map { [$0] } ?? []
                let affectedIDs = (notification.userInfo?["objectIDs"] as? [String] ?? []).compactMap(UUID.init(uuidString:))
                return objectID + affectedIDs
            })
        )
    }

    static func events(named name: Notification.Name) -> AsyncStream<Notification> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let cancellable = NotificationCenter.default.publisher(for: name)
                .collect(.byTime(RunLoop.main, .milliseconds(250)))
                .sink { notifications in
                    if let notification = merged(notifications, named: name) {
                        continuation.yield(notification)
                    }
                }
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }

    static func merged(_ notifications: [Notification], named name: Notification.Name) -> Notification? {
        guard let latest = notifications.last else { return nil }
        var userInfo = latest.userInfo ?? [:]
        // One change of unknown scope makes the whole batch unscoped.
        let isUnscoped = notifications.contains { affectedDayKeys(in: $0) == nil }
        let dayKeys = Set(notifications.compactMap {
            $0.userInfo?[TimelineMutationNotifier.dayKeyUserInfoKey] as? String
        }.flatMap { [$0] } + notifications.flatMap {
            $0.userInfo?["dayKeys"] as? [String] ?? []
        })
        if isUnscoped {
            userInfo["dayKeys"] = nil
            userInfo[TimelineMutationNotifier.dayKeyUserInfoKey] = nil
        } else {
            userInfo["dayKeys"] = dayKeys.sorted()
        }
        let objectIDs = Set(notifications.compactMap { $0.object as? UUID })
        if !objectIDs.isEmpty { userInfo["objectIDs"] = objectIDs.map(\.uuidString).sorted() }
        return Notification(name: name, object: latest.object, userInfo: userInfo)
    }

    static func affectedDayKeys(in notification: Notification) -> Set<String>? {
        if let dayKeys = notification.userInfo?["dayKeys"] as? [String], !dayKeys.isEmpty {
            return Set(dayKeys)
        }
        if let dayKey = notification.userInfo?[TimelineMutationNotifier.dayKeyUserInfoKey] as? String {
            return [dayKey]
        }
        return nil
    }
}

private struct DayTimelinePresentationCache: Sendable {
    var timelineRows: [TimelineEntryRow]
    let transportSummaryMetrics: [DayTransportSummaryMetric]
    var elevationProfile: DayElevationProfile?
    let latestSample: TimelineSampleSnapshot?
    let sampleCount: Int
    let omittedMoveCount: Int
    let hasImportedRouteData: Bool
    var window: DateInterval? = nil
    var travel: TimelineDayTravel? = nil
    var supplementsLoaded = false
    var formattingLocale = Locale.current
    var formattingTimeZone = TimelineDisplayZone.archiveIdentifier

    var motionOnlyMoves: [TimelineMoveSnapshot] {
        timelineRows.compactMap { row in
            guard case .move(let move) = row.entry, move.isMotionOnlyEpisode == true else { return nil }
            return move
        }
    }

    func reformattedIfNeeded() -> Self {
        guard formattingLocale != .current || formattingTimeZone != TimelineDisplayZone.archiveIdentifier else { return self }
        var refreshed = self
        refreshed.timelineRows = TimelineRowTimeZones.apply(to: timelineRows)
        refreshed.formattingLocale = .current
        refreshed.formattingTimeZone = TimelineDisplayZone.archiveIdentifier
        return refreshed
    }
}

/// A small, rebuildable last-good presentation. This is deliberately separate from
/// SwiftData: it contains only bounded row values and renderable route geometry, never
/// raw imported payloads or an authoritative history copy.
private struct LastKnownTimelinePresentation: Codable {
    static let schemaVersion = 1

    let schemaVersion: Int
    let bundleIdentifier: String
    let scopeToken: String
    let dayKey: String
    let dayStart: Date
    let timeZoneIdentifier: String
    let rawMode: Bool
    let rows: [LastKnownTimelineRow]
    let summary: [LastKnownSummaryMetric]
    let sampleCount: Int
    let omittedMoveCount: Int
    let hasImportedRouteData: Bool
    var elevationProfile: DayElevationProfile? = nil
    let map: LastKnownMapPresentation?
}

private struct LastKnownTimelineRow: Codable {
    enum Kind: String, Codable {
        case place
        case move
        case start
        case sample
        case rawFix
    }

    let kind: Kind
    let place: TimelinePlaceSnapshot?
    let move: LastKnownMove?
    let sample: TimelineSampleSnapshot?
    let timestamp: Date?
    let sampleCount: Int?
    let resolvedName: String?
    let sourceFlags: UInt8

    init?(row: TimelineEntryRow) {
        switch row.entry {
        case .place(let place):
            kind = .place
            self.place = place
            move = nil
            sample = nil
            timestamp = nil
            sampleCount = nil
            resolvedName = nil
            sourceFlags = 0
        case .move(let move):
            kind = .move
            place = nil
            self.move = LastKnownMove(move)
            sample = nil
            timestamp = nil
            sampleCount = nil
            resolvedName = nil
            var flags: TimelineMoveSourceFlags = []
            if move.usesImportedRoute { flags.insert(.imported) }
            if move.usesRouteTracking { flags.insert(.routeTracking) }
            if move.usesHealthWorkoutRoute { flags.insert(.healthWorkout) }
            sourceFlags = flags.rawValue
        case .start(let place, let timestamp):
            kind = .start
            self.place = place
            move = nil
            sample = nil
            self.timestamp = timestamp
            sampleCount = nil
            resolvedName = nil
            sourceFlags = 0
        case .sample(let sample, let sampleCount, let resolvedName):
            kind = .sample
            place = nil
            move = nil
            self.sample = sample
            timestamp = nil
            self.sampleCount = sampleCount
            self.resolvedName = resolvedName
            sourceFlags = 0
        case .rawFix(let sample):
            kind = .rawFix
            place = nil
            move = nil
            self.sample = sample
            timestamp = nil
            sampleCount = nil
            resolvedName = nil
            sourceFlags = 0
        case .liveRoute:
            return nil
        }
    }

    func entry() -> TimelineEntry? {
        switch kind {
        case .place:
            return place.map(TimelineEntry.place)
        case .move:
            guard let move else { return nil }
            return .move(TimelineMoveSnapshot(lastKnown: move))
        case .start:
            guard let place, let timestamp else { return nil }
            return .start(place: place, timestamp: timestamp)
        case .sample:
            guard let sample else { return nil }
            return .sample(
                location: sample,
                sampleCount: sampleCount ?? 0,
                resolvedName: resolvedName
            )
        case .rawFix:
            return sample.map(TimelineEntry.rawFix)
        }
    }
}

private struct LastKnownMove: Codable {
    let id: UUID
    let deviceIdentifier: String
    let startDate: Date
    let endDate: Date
    let timelineStartDate: Date
    let transportModeRawValue: String
    let distanceMeters: Double
    let stepCount: Int?
    let comment: String?
    let isExcludedFromConnectionStatistics: Bool
    let usesImportedRoute: Bool
    let usesHealthWorkoutRoute: Bool
    let usesRouteTracking: Bool
    let startPlace: TimelinePlaceSnapshot?
    let endPlace: TimelinePlaceSnapshot?
    var startRegularPlaceName: String? = nil
    var endRegularPlaceName: String? = nil
    let dayKey: String?
    var isTransportModeGuess: Bool? = nil
    var isMotionOnlyEpisode: Bool? = nil
    var isMotionOnlyRoundTrip: Bool? = nil

    init(_ move: TimelineMoveSnapshot) {
        isTransportModeGuess = move.isTransportModeGuess
        isMotionOnlyEpisode = move.isMotionOnlyEpisode
        isMotionOnlyRoundTrip = move.isMotionOnlyRoundTrip
        id = move.id
        deviceIdentifier = move.deviceIdentifier
        startDate = move.startDate
        endDate = move.endDate
        timelineStartDate = move.timelineStartDate
        transportModeRawValue = move.transportModeRawValue
        distanceMeters = move.distanceMeters
        stepCount = move.stepCount
        comment = move.comment
        isExcludedFromConnectionStatistics = move.isExcludedFromConnectionStatistics
        usesImportedRoute = move.usesImportedRoute
        usesHealthWorkoutRoute = move.usesHealthWorkoutRoute
        usesRouteTracking = move.usesRouteTracking
        startPlace = move.startPlace
        endPlace = move.endPlace
        startRegularPlaceName = move.startRegularPlaceName
        endRegularPlaceName = move.endRegularPlaceName
        dayKey = move.dayKey
    }
}

private extension TimelineMoveSnapshot {
    init(lastKnown move: LastKnownMove) {
        id = move.id
        deviceIdentifier = move.deviceIdentifier
        startDate = move.startDate
        endDate = move.endDate
        timelineStartDate = move.timelineStartDate
        transportModeRawValue = move.transportModeRawValue
        distanceMeters = move.distanceMeters
        stepCount = move.stepCount
        comment = move.comment
        isExcludedFromConnectionStatistics = move.isExcludedFromConnectionStatistics
        usesImportedRoute = move.usesImportedRoute
        usesHealthWorkoutRoute = move.usesHealthWorkoutRoute
        usesRouteTracking = move.usesRouteTracking
        startPlace = move.startPlace
        endPlace = move.endPlace
        startRegularPlaceName = move.startRegularPlaceName
        endRegularPlaceName = move.endRegularPlaceName
        manualRouteCoordinates = nil
        cachedRouteCoordinates = nil
        rawRouteCoordinates = []
        routeCacheSignature = "last-known-presentation"
        dayKey = move.dayKey
        isTransportModeGuess = move.isTransportModeGuess
        isMotionOnlyEpisode = move.isMotionOnlyEpisode
        isMotionOnlyRoundTrip = move.isMotionOnlyRoundTrip
    }
}

private struct LastKnownSummaryMetric: Codable {
    let id: String
    let duration: TimeInterval
    let distanceMeters: Double
}

private struct LastKnownMapPresentation: Codable {
    struct Route: Codable {
        let id: String
        let coordinates: [RouteCoordinateStoragePoint]
        let usesHighAccuracyRouteTracking: Bool
        let usesHealthWorkoutRoute: Bool
        let transportModeRawValue: String
        var estimatedHops: [Int]? = nil
    }

    struct Marker: Codable {
        let id: UUID
        let title: String
        let coordinate: RouteCoordinateStoragePoint
    }

    struct RawFix: Codable {
        let id: String
        let moveID: UUID?
        let coordinate: RouteCoordinateStoragePoint
        let timestamp: Date
        let horizontalAccuracy: Double
        let sourceRawValue: String
    }

    let placeMarkers: [Marker]
    let routes: [Route]
    let rawLocationFixes: [RawFix]
    let latestSampleCoordinate: RouteCoordinateStoragePoint?
    let routeRefreshKey: String
    let placeRefreshKey: String
    let latestSampleKey: String
}

private extension LastKnownMapPresentation {
    init(_ cache: DayMapPresentationCache) {
        placeMarkers = Array(cache.placeMarkers.prefix(160)).map {
            Marker(id: $0.id, title: $0.title, coordinate: RouteCoordinateStoragePoint($0.coordinate))
        }
        var remainingRoutePoints = 8_000
        routes = cache.routes.compactMap { route in
            guard remainingRoutePoints > 1 else { return nil }
            let kept = Self.compactIndices(route, maximumCount: min(120, remainingRoutePoints))
            let coordinates = kept.map { route.coordinates[$0] }
            guard coordinates.count > 1 else { return nil }
            remainingRoutePoints -= coordinates.count
            return Route(
                id: route.id,
                coordinates: coordinates.map(RouteCoordinateStoragePoint.init),
                usesHighAccuracyRouteTracking: route.usesHighAccuracyRouteTracking,
                usesHealthWorkoutRoute: route.usesHealthWorkoutRoute,
                transportModeRawValue: route.transportMode.rawValue,
                estimatedHops: route.estimatedHops.compactMap { kept.firstIndex(of: $0) }
            )
        }
        // Raw mode is bounded as well; it is a preview, not a second copy of history.
        rawLocationFixes = Array(cache.rawLocationFixes.prefix(320)).map {
            RawFix(
                id: $0.id,
                moveID: $0.moveID,
                coordinate: RouteCoordinateStoragePoint($0.coordinate),
                timestamp: $0.timestamp,
                horizontalAccuracy: $0.horizontalAccuracy,
                sourceRawValue: $0.source.rawValue
            )
        }
        latestSampleCoordinate = cache.latestSampleCoordinate.map(RouteCoordinateStoragePoint.init)
        routeRefreshKey = cache.routeRefreshKey
        placeRefreshKey = cache.placeRefreshKey
        latestSampleKey = cache.latestSampleKey
    }

    /// Evenly spaced points, and both ends of every dashed part.
    private static func compactIndices(_ route: RenderedRoute, maximumCount: Int) -> [Int] {
        let count = route.coordinates.count
        guard count > maximumCount, maximumCount > 1 else { return Array(0..<count) }
        let step = Double(count - 1) / Double(maximumCount - 1)
        let even = (0..<maximumCount).map { Int((Double($0) * step).rounded()) }
        return Set(even + route.estimatedHops.flatMap { [$0, $0 + 1] }).sorted()
    }
}

@MainActor
private enum TimelinePresentationDiskStore {
    private struct Key: Hashable {
        let dayKey: String
        let dayStart: Date
        let rawMode: Bool
    }

    private struct Write: Sendable {
        var timeline: DayTimelinePresentationCache?
        var map: DayMapPresentationCache?
        let epoch: TimelinePresentationEpochLedger.Token
    }

    private static let io = TimelinePresentationDiskIO()
    private static var writes: [Key: Write] = [:]
    private static var pendingFlush: Task<Void, Never>?
    private static var previousIO: Task<Void, Never>?

    static func load(dayKey: String, dayStart: Date, rawMode: Bool) async -> TimelinePresentationDiskIO.Loaded? {
        let epoch = TimelinePresentationEpochLedger.token(for: dayKey)
        await previousIO?.value
        let result = await io.load(dayKey: dayKey, dayStart: dayStart, rawMode: rawMode)
        guard !Task.isCancelled, TimelinePresentationEpochLedger.isCurrent(epoch, for: dayKey) else { return nil }
        return result
    }

    static func save(
        timeline: DayTimelinePresentationCache?,
        map: DayMapPresentationCache?,
        dayKey: String,
        dayStart: Date,
        rawMode: Bool
    ) {
        let key = Key(dayKey: dayKey, dayStart: dayStart, rawMode: rawMode)
        let epoch = TimelinePresentationEpochLedger.token(for: dayKey)
        let pending = writes[key].flatMap { $0.epoch == epoch ? $0 : nil }
        writes[key] = Write(timeline: timeline ?? pending?.timeline, map: map ?? pending?.map, epoch: epoch)
        guard pendingFlush == nil else { return }
        pendingFlush = Task {
            try? await Task.sleep(for: .milliseconds(150))
            let batch = writes
            writes.removeAll(keepingCapacity: true)
            pendingFlush = nil
            enqueue {
                for (key, write) in batch {
                    guard TimelinePresentationEpochLedger.isCurrent(write.epoch, for: key.dayKey) else { continue }
                    await io.save(timeline: write.timeline, map: write.map, dayKey: key.dayKey,
                                  dayStart: key.dayStart, rawMode: key.rawMode)
                }
            }
        }
    }

    static func remove(dayKey: String?) {
        writes = writes.filter { dayKey != nil && $0.key.dayKey != dayKey }
        // Same ordering for pending writes and deletes, even if removal arrives
        // while the disk actor is still serializing an older presentation.
        enqueue { await io.remove(dayKey: dayKey) }
    }

    private static func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = previousIO
        previousIO = Task {
            await previous?.value
            await operation()
        }
    }
}

private actor TimelinePresentationDiskIO {
    /// Small files. Enough that browsing back does not evict today's launch preview.
    private let maximumEntryCount = 32
    private let maximumDataSize = 512 * 1_024
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    struct Loaded: Sendable {
        let timeline: DayTimelinePresentationCache?
        let map: DayMapPresentationCache?
    }

    func load(
        dayKey: String,
        dayStart: Date,
        rawMode: Bool
    ) -> Loaded? {
        guard let archive = try? decoder.decode(
            LastKnownTimelinePresentation.self,
            from: Data(contentsOf: fileURL(dayKey: dayKey, rawMode: rawMode))
        ),
        archive.schemaVersion == LastKnownTimelinePresentation.schemaVersion,
        archive.bundleIdentifier == bundleIdentifier,
        archive.scopeToken == scopeToken,
        archive.dayKey == dayKey,
        archive.rawMode == rawMode,
        archive.timeZoneIdentifier == TimelineDisplayZone.archiveIdentifier,
        abs(archive.dayStart.timeIntervalSince(dayStart)) < 1 else {
            return nil
        }

        return Loaded(timeline: timelineCache(from: archive), map: mapCache(from: archive.map))
    }

    func save(
        timeline: DayTimelinePresentationCache?,
        map: DayMapPresentationCache?,
        dayKey: String,
        dayStart: Date,
        rawMode: Bool
    ) {
        let existing = loadArchive(dayKey: dayKey, dayStart: dayStart, rawMode: rawMode)
        let archive = LastKnownTimelinePresentation(
            schemaVersion: LastKnownTimelinePresentation.schemaVersion,
            bundleIdentifier: bundleIdentifier,
            scopeToken: scopeToken,
            dayKey: dayKey,
            dayStart: dayStart,
            timeZoneIdentifier: TimelineDisplayZone.archiveIdentifier,
            rawMode: rawMode,
            rows: timeline.flatMap { $0.timelineRows.compactMap(LastKnownTimelineRow.init) }
                ?? existing?.rows ?? [],
            summary: timeline.map { $0.transportSummaryMetrics.map {
                LastKnownSummaryMetric(id: $0.id, duration: $0.duration, distanceMeters: $0.distanceMeters)
            }} ?? existing?.summary ?? [],
            sampleCount: timeline?.sampleCount ?? existing?.sampleCount ?? 0,
            omittedMoveCount: timeline?.omittedMoveCount ?? existing?.omittedMoveCount ?? 0,
            hasImportedRouteData: timeline?.hasImportedRouteData ?? existing?.hasImportedRouteData ?? false,
            elevationProfile: timeline.map(\.elevationProfile) ?? existing?.elevationProfile,
            map: map.map(LastKnownMapPresentation.init) ?? existing?.map
        )

        guard let data = try? encoder.encode(archive), data.count <= maximumDataSize else { return }
        var url = fileURL(dayKey: dayKey, rawMode: rawMode)
        do {
            try ExplorationFileStorage.writeAtomically(data, to: url)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
            prune()
        } catch {
            // A stale presentation is disposable; a failed cache write never affects history.
        }
    }

    func remove(dayKey: String?) {
        let fileManager = FileManager.default
        let directory = directoryURL
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for file in files {
            if dayKey == nil || file.lastPathComponent.hasPrefix(safeDayKey(dayKey!) + "-") {
                try? fileManager.removeItem(at: file)
            }
        }
    }

    private func loadArchive(
        dayKey: String,
        dayStart: Date,
        rawMode: Bool
    ) -> LastKnownTimelinePresentation? {
        guard let data = try? Data(contentsOf: fileURL(dayKey: dayKey, rawMode: rawMode)),
              let archive = try? decoder.decode(LastKnownTimelinePresentation.self, from: data),
              archive.schemaVersion == LastKnownTimelinePresentation.schemaVersion,
              archive.bundleIdentifier == bundleIdentifier,
              archive.scopeToken == scopeToken,
              archive.dayKey == dayKey,
              archive.rawMode == rawMode,
              archive.timeZoneIdentifier == TimelineDisplayZone.archiveIdentifier,
              abs(archive.dayStart.timeIntervalSince(dayStart)) < 1 else {
            return nil
        }
        return archive
    }

    private func timelineCache(from archive: LastKnownTimelinePresentation) -> DayTimelinePresentationCache? {
        let rows = TimelineRowTimeZones.rows(for: archive.rows.compactMap { row in
            row.entry().map { ($0, TimelineMoveSourceFlags(rawValue: row.sourceFlags)) }
        })
        guard !rows.isEmpty || archive.sampleCount > 0 else { return nil }
        return DayTimelinePresentationCache(
            timelineRows: rows,
            transportSummaryMetrics: archive.summary.compactMap { metric in
                guard let bucket = DayTransportBucket(rawValue: metric.id) else { return nil }
                return DayTransportSummaryMetric(
                    id: metric.id,
                    title: bucket.title,
                    symbolName: bucket.symbolName,
                    tint: bucket.tint,
                    duration: metric.duration,
                    distanceMeters: metric.distanceMeters
                )
            },
            elevationProfile: archive.elevationProfile,
            latestSample: archive.rows.compactMap { $0.sample }.max { $0.timestamp < $1.timestamp },
            sampleCount: archive.sampleCount,
            omittedMoveCount: archive.omittedMoveCount,
            hasImportedRouteData: archive.hasImportedRouteData
        )
    }

    private func mapCache(from archive: LastKnownMapPresentation?) -> DayMapPresentationCache? {
        guard let archive else { return nil }
        return DayMapPresentationCache(
            placeMarkers: archive.placeMarkers.map {
                PlaceMarker(id: $0.id, title: $0.title, coordinate: $0.coordinate.coordinate)
            },
            routes: archive.routes.map {
                RenderedRoute(
                    id: $0.id,
                    coordinates: $0.coordinates.map(\.coordinate),
                    usesHighAccuracyRouteTracking: $0.usesHighAccuracyRouteTracking,
                    usesHealthWorkoutRoute: $0.usesHealthWorkoutRoute,
                    transportMode: TransportMode(rawValue: $0.transportModeRawValue) ?? .unknown,
                    estimatedHops: $0.estimatedHops ?? []
                )
            },
            rawLocationFixes: archive.rawLocationFixes.map {
                RawLocationFixMarker(
                    id: $0.id,
                    moveID: $0.moveID,
                    coordinate: $0.coordinate.coordinate,
                    timestamp: $0.timestamp,
                    horizontalAccuracy: $0.horizontalAccuracy,
                    source: LocationSampleSource(rawValue: $0.sourceRawValue) ?? .significantChange
                )
            },
            latestSampleCoordinate: archive.latestSampleCoordinate?.coordinate,
            routeRefreshKey: archive.routeRefreshKey,
            placeRefreshKey: archive.placeRefreshKey,
            latestSampleKey: archive.latestSampleKey
        )
    }

    private var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "de.holgerkrupp.Moves"
    }

    private var scopeToken: String {
        // The installation-scoped identity prevents a cache copied from another
        // Moves installation from being shown. Destructive store recovery purges
        // this cache through the explicit invalidator.
        DeviceIdentityStore.currentIdentifier
    }

    private var directoryURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MovesTimelinePresentation", isDirectory: true)
            .appendingPathComponent("v\(LastKnownTimelinePresentation.schemaVersion)", isDirectory: true)
    }

    private func fileURL(dayKey: String, rawMode: Bool) -> URL {
        directoryURL.appendingPathComponent("\(safeDayKey(dayKey))-\(rawMode ? "raw" : "normal").json")
    }

    private func safeDayKey(_ dayKey: String) -> String {
        String(dayKey.map { $0.isLetter || $0.isNumber ? $0 : "_" })
    }

    private func prune() {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), files.count > maximumEntryCount else { return }
        let newestFirst = files.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }
        for file in newestFirst.dropFirst(maximumEntryCount) {
            try? fileManager.removeItem(at: file)
        }
    }
}

@MainActor
private enum DayTimelinePresentationCacheStore {
    private static var entries: [String: DayTimelinePresentationCache] = [:]
    private static var keysInUseOrder: [String] = []
    private static let maximumEntryCount = 12

    private static func cacheKey(dayKey: String, rawMode: Bool) -> String {
        "\(dayKey)|\(rawMode ? "raw" : "normal")"
    }

    static func value(for key: String, rawMode: Bool = false) -> DayTimelinePresentationCache? {
        let storageKey = cacheKey(dayKey: key, rawMode: rawMode)
        guard let entry = entries[storageKey] else { return nil }
        markRecentlyUsed(storageKey)
        return entry
    }

    static func store(_ entry: DayTimelinePresentationCache, for key: String, rawMode: Bool = false) {
        let storageKey = cacheKey(dayKey: key, rawMode: rawMode)
        entries[storageKey] = entry
        markRecentlyUsed(storageKey)
        while keysInUseOrder.count > maximumEntryCount {
            let oldest = keysInUseOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    static func removeAll() {
        entries.removeAll(keepingCapacity: true)
        keysInUseOrder.removeAll(keepingCapacity: true)
    }

    static func remove(dayKey: String) {
        for rawMode in [false, true] {
            let storageKey = cacheKey(dayKey: dayKey, rawMode: rawMode)
            entries.removeValue(forKey: storageKey)
            keysInUseOrder.removeAll { $0 == storageKey }
        }
    }

    private static func markRecentlyUsed(_ key: String) {
        keysInUseOrder.removeAll { $0 == key }
        keysInUseOrder.append(key)
    }
}

struct DayTransportSummaryMetric: Identifiable, Sendable {
    let id: String
    let title: String
    let symbolName: String
    let tint: Color
    let duration: TimeInterval
    let distanceMeters: CLLocationDistance
}

struct DayTransportSummaryValue: Equatable {
    var duration: TimeInterval = 0
    var distanceMeters: CLLocationDistance = 0

    static let zero = DayTransportSummaryValue()
}

enum DayTransportSummaryCalculator {
    static func aggregate(_ moves: [MoveSegment]) -> [DayTransportBucket: DayTransportSummaryValue] {
        var valuesByBucket: [DayTransportBucket: DayTransportSummaryValue] = [:]

        for move in moves {
            guard let bucket = DayTransportBucket(move.transportMode) else { continue }
            var value = valuesByBucket[bucket, default: .zero]
            value.duration += max(move.timelineDuration, 0)
            value.distanceMeters += max(move.distanceMeters, 0)
            valuesByBucket[bucket] = value
        }

        return valuesByBucket
    }
}

enum DayTransportBucket: String, CaseIterable {
    case walking
    case swimming
    case cycling
    case automotive
    case motorcycle
    case train
    case plane
    case boat

    init?(_ mode: TransportMode) {
        switch mode {
        case .walking, .running:
            self = .walking
        case .swimming:
            self = .swimming
        case .cycling:
            self = .cycling
        case .automotive:
            self = .automotive
        case .motorcycle:
            self = .motorcycle
        case .train:
            self = .train
        case .plane:
            self = .plane
        case .boat:
            self = .boat
        case .stationary, .unknown:
            return nil
        }
    }

    var title: String {
        switch self {
        case .walking:
            return "Walking"
        case .swimming:
            return "Swimming"
        case .cycling:
            return "Bike"
        case .automotive:
            return "Car"
        case .motorcycle:
            return "Motorcycle"
        case .train:
            return "Train"
        case .plane:
            return "Plane"
        case .boat:
            return "Boat"
        }
    }

    var symbolName: String {
        switch self {
        case .walking:
            return "figure.walk"
        case .swimming:
            return "figure.pool.swim"
        case .cycling:
            return "figure.outdoor.cycle"
        case .automotive:
            return "car.fill"
        case .motorcycle:
            return "motorcycle.fill"
        case .train:
            return "tram.fill"
        case .plane:
            return "airplane"
        case .boat:
            return "sailboat.fill"
        }
    }

    var transportMode: TransportMode {
        switch self {
        case .walking:
            return .walking
        case .swimming:
            return .swimming
        case .cycling:
            return .cycling
        case .automotive:
            return .automotive
        case .motorcycle:
            return .motorcycle
        case .train:
            return .train
        case .plane:
            return .plane
        case .boat:
            return .boat
        }
    }

    var tint: Color {
        MovesPalette.transport(transportMode)
    }
}

struct DayTransportSummaryView: View {
    let metrics: [DayTransportSummaryMetric]
    let hasData: Bool

    private var totalDuration: TimeInterval {
        metrics.reduce(0) { $0 + $1.duration }
    }

    private var totalDistance: CLLocationDistance {
        metrics.reduce(0) { $0 + $1.distanceMeters }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Day Summary")
                .font(.system(size: 17, weight: .bold, design: .rounded))

            if !hasData {
                Text("No movement summary available yet.")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(metrics) { metric in
                    summaryRow(metric)
                }

                Divider()

                HStack(spacing: 10) {
                    Text("Total")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(DurationFormatter.text(for: totalDuration))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.primary.opacity(0.85))

                    Text(
                        Measurement(value: max(totalDistance, 0), unit: UnitLength.meters)
                            .formatted(.measurement(width: .abbreviated, usage: .road))
                    )
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.85))
                }
            }
        }
    }

    @ViewBuilder
    private func summaryRow(_ metric: DayTransportSummaryMetric) -> some View {
        HStack(spacing: 10) {
            Image(systemName: metric.symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(metric.tint)
                .frame(width: 18)

            Text(metric.title)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(DurationFormatter.text(for: metric.duration))
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.primary.opacity(0.82))

            Text(
                Measurement(value: max(metric.distanceMeters, 0), unit: UnitLength.meters)
                    .formatted(.measurement(width: .abbreviated, usage: .road))
            )
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .foregroundStyle(Color.primary.opacity(0.82))
        }
        .opacity(metric.duration > 0 || metric.distanceMeters > 0 ? 1 : 0.45)
    }
}

private struct DayMapPresentationCache: Sendable {
    let placeMarkers: [PlaceMarker]
    let routes: [RenderedRoute]
    let rawLocationFixes: [RawLocationFixMarker]
    let latestSampleCoordinate: CLLocationCoordinate2D?
    let routeRefreshKey: String
    let placeRefreshKey: String
    let latestSampleKey: String

    func hasCoordinates(in mode: TrackingRouteDisplayMode) -> Bool {
        latestSampleCoordinate != nil || !placeMarkers.isEmpty
            || (RawLocationFixPresentation.showsSavedMoveRoutes(in: mode) && routes.contains { !$0.coordinates.isEmpty })
            || (mode == .rawOSLocationFixes && !rawLocationFixes.isEmpty)
    }
}

private struct RawLocationFixMarker: Identifiable, Sendable {
    let id: String
    let moveID: UUID?
    let coordinate: CLLocationCoordinate2D
    let timestamp: Date
    let horizontalAccuracy: CLLocationAccuracy
    let source: LocationSampleSource

    init(
        id: String,
        moveID: UUID?,
        coordinate: CLLocationCoordinate2D,
        timestamp: Date,
        horizontalAccuracy: CLLocationAccuracy,
        source: LocationSampleSource
    ) {
        self.id = id
        self.moveID = moveID
        self.coordinate = coordinate
        self.timestamp = timestamp
        self.horizontalAccuracy = horizontalAccuracy
        self.source = source
    }

    init(_ sample: LocationSample) {
        id = sample.dedupeKey
        moveID = sample.moveSegment?.id
        coordinate = sample.coordinate
        timestamp = sample.timestamp
        horizontalAccuracy = sample.horizontalAccuracy
        source = sample.source
    }

    init(_ sample: TimelineSampleSnapshot) {
        id = TimelineMapRawFixPresentation.selectionKey(for: sample)
        moveID = sample.moveID
        coordinate = sample.coordinate
        timestamp = sample.timestamp
        horizontalAccuracy = sample.horizontalAccuracy
        source = sample.source
    }

    var description: String {
        let accuracy = horizontalAccuracy.isFinite && horizontalAccuracy >= 0
            ? "±\(Int(horizontalAccuracy.rounded())) m"
            : "accuracy unavailable"
        return "\(source.displayName), \(timestamp.formatted(date: .abbreviated, time: .standard)), \(accuracy)"
    }
}

@MainActor
private enum DayMapPresentationCacheStore {
    private static var entries: [String: DayMapPresentationCache] = [:]
    private static var keysInUseOrder: [String] = []
    private static let maximumEntryCount = 12

    static func value(for key: String, rawMode: Bool = false) -> DayMapPresentationCache? {
        let cacheKey = key + (rawMode ? "|raw" : "|reconstructed")
        guard let entry = entries[cacheKey] else { return nil }
        markRecentlyUsed(cacheKey)
        return entry
    }

    static func store(_ entry: DayMapPresentationCache, for key: String, rawMode: Bool = false) {
        let cacheKey = key + (rawMode ? "|raw" : "|reconstructed")
        entries[cacheKey] = entry
        markRecentlyUsed(cacheKey)
        while keysInUseOrder.count > maximumEntryCount {
            let oldest = keysInUseOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    static func removeAll() {
        entries.removeAll(keepingCapacity: true)
        keysInUseOrder.removeAll(keepingCapacity: true)
    }

    static func remove(dayKey: String) {
        entries = entries.filter { !$0.key.hasPrefix("\(dayKey)|") }
        keysInUseOrder.removeAll { $0.hasPrefix("\(dayKey)|") }
    }

    private static func markRecentlyUsed(_ key: String) {
        keysInUseOrder.removeAll { $0 == key }
        keysInUseOrder.append(key)
    }
}

@MainActor
enum DayMapSnapshotCache {
    private static let io = DayMapSnapshotDiskIO()
    private static var previousIO: Task<Void, Never>?
    private static var purgeRevision = 0
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 12
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    private static var memoryKeysByDay: [String: Set<String>] = [:]
    private static var memoryKeyOrder: [String] = []
    private struct InFlightSnapshot {
        let id: UUID
        let dayKey: String
        let task: Task<UIImage, Error>
        var consumerIDs: Set<UUID>
    }
    private static var inFlight: [String: InFlightSnapshot] = [:]
    private static var inFlightKeysByDay: [String: Set<String>] = [:]

    /// Memory lookup is synchronous so an already-rendered day map can be used in
    /// the first collapsed-map frame, before SwiftUI creates any MapKit view.
    static func cachedImage(for key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    static func image(for key: String, dayKey: String) async -> UIImage? {
        if let image = cache.object(forKey: key as NSString) {
            return image
        }

        let epoch = TimelinePresentationEpochLedger.token(for: dayKey)
        let purge = purgeRevision
        await previousIO?.value
        guard let image = await io.read(key: key, dayKey: dayKey),
              !Task.isCancelled, purge == purgeRevision,
              TimelinePresentationEpochLedger.isCurrent(epoch, for: dayKey) else { return nil }
        storeInMemory(image, for: key, dayKey: dayKey)
        return image
    }

    static func imageOrGenerate(
        for key: String,
        dayKey: String,
        generate: @escaping @MainActor () async throws -> UIImage
    ) async throws -> UIImage {
        let revision = purgeRevision
        let epoch = TimelinePresentationEpochLedger.token(for: dayKey)
        if let cached = await image(for: key, dayKey: dayKey) { return cached }
        try Task.checkCancellation()
        guard revision == purgeRevision, TimelinePresentationEpochLedger.isCurrent(epoch, for: dayKey) else {
            throw CancellationError()
        }
        let consumerID = UUID()
        if var existing = inFlight[key], existing.dayKey == dayKey {
            existing.consumerIDs.insert(consumerID)
            inFlight[key] = existing
            return try await waitForSnapshot(
                existing.task, key: key, requestID: existing.id, consumerID: consumerID
            )
        }

        let id = UUID()
        let task = Task { @MainActor in
            let image = try await generate()
            try Task.checkCancellation()
            guard inFlight[key]?.id == id,
                  TimelinePresentationEpochLedger.isCurrent(epoch, for: dayKey) else {
                throw CancellationError()
            }
            store(image, for: key, dayKey: dayKey)
            return image
        }
        inFlight[key] = InFlightSnapshot(id: id, dayKey: dayKey, task: task, consumerIDs: [consumerID])
        inFlightKeysByDay[dayKey, default: []].insert(key)
        return try await waitForSnapshot(task, key: key, requestID: id, consumerID: consumerID)
    }

    private static func waitForSnapshot(
        _ request: Task<UIImage, Error>,
        key: String,
        requestID: UUID,
        consumerID: UUID
    ) async throws -> UIImage {
        defer { releaseConsumer(for: key, requestID: requestID, consumerID: consumerID) }
        return try await withTaskCancellationHandler {
            let image = try await request.value
            try Task.checkCancellation()
            return image
        } onCancel: {
            Task { @MainActor in
                releaseConsumer(for: key, requestID: requestID, consumerID: consumerID)
            }
        }
    }

    private static func releaseConsumer(for key: String, requestID: UUID, consumerID: UUID) {
        guard var request = inFlight[key], request.id == requestID else { return }
        request.consumerIDs.remove(consumerID)
        if !request.consumerIDs.isEmpty {
            inFlight[key] = request
            return
        }
        inFlight.removeValue(forKey: key)
        inFlightKeysByDay[request.dayKey]?.remove(key)
        if inFlightKeysByDay[request.dayKey]?.isEmpty == true {
            inFlightKeysByDay.removeValue(forKey: request.dayKey)
        }
        request.task.cancel()
    }

    static func store(_ image: UIImage, for key: String, dayKey: String) {
        storeInMemory(image, for: key, dayKey: dayKey)
        enqueueDiskIO { await io.write(image, key: key, dayKey: dayKey) }
    }

    private static func storeInMemory(_ image: UIImage, for key: String, dayKey: String) {
        let pixelCost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        cache.setObject(image, forKey: key as NSString, cost: pixelCost)
        memoryKeyOrder.removeAll { $0 == key }
        memoryKeyOrder.append(key)
        memoryKeysByDay[dayKey, default: []].insert(key)
        while memoryKeyOrder.count > 12 {
            let oldestKey = memoryKeyOrder.removeFirst()
            cache.removeObject(forKey: oldestKey as NSString)
            for indexedDayKey in Array(memoryKeysByDay.keys) {
                memoryKeysByDay[indexedDayKey]?.remove(oldestKey)
                if memoryKeysByDay[indexedDayKey]?.isEmpty == true {
                    memoryKeysByDay.removeValue(forKey: indexedDayKey)
                }
            }
        }
    }

    static func removeAll() {
        cache.removeAllObjects()
        for request in inFlight.values { request.task.cancel() }
        inFlight.removeAll()
        inFlightKeysByDay.removeAll()
        memoryKeysByDay.removeAll()
        memoryKeyOrder.removeAll()
    }

    static func remove(dayKey: String) {
        let keysForDay = memoryKeysByDay.removeValue(forKey: dayKey) ?? []
        for key in keysForDay {
            cache.removeObject(forKey: key as NSString)
        }
        memoryKeyOrder.removeAll { keysForDay.contains($0) }
        for key in inFlightKeysByDay.removeValue(forKey: dayKey) ?? [] {
            inFlight.removeValue(forKey: key)?.task.cancel()
        }
    }

    /// A destructive invalidation is ordered after writes already in flight.
    /// Cancel older generators so their eventual completion cannot restore a file.
    static func removePersisted(dayKey: String?) {
        purgeRevision &+= 1
        if let dayKey { remove(dayKey: dayKey) }
        else { removeAll() }
        enqueueDiskIO { await io.remove(dayKey: dayKey) }
    }

    private static func enqueueDiskIO(_ operation: @escaping @MainActor () async -> Void) {
        let previous = previousIO
        previousIO = Task {
            await previous?.value
            await operation()
        }
    }
}

private actor DayMapSnapshotDiskIO {
    private let maximumEntries = 24

    func read(key: String, dayKey: String) -> UIImage? {
        UIImage(contentsOfFile: fileURL(key: key, dayKey: dayKey).path)
    }

    func write(_ image: UIImage, key: String, dayKey: String) {
        let fileManager = FileManager.default
        let file = fileURL(key: key, dayKey: dayKey)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let data = image.pngData() else { return }
            try data.write(to: file, options: .atomic)
            let dates: Set<URLResourceKey> = [.contentModificationDateKey]
            let files = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(dates), options: .skipsHiddenFiles
            )
            guard files.count > maximumEntries else { return }
            let newest = files.sorted {
                let lhs = (try? $0.resourceValues(forKeys: dates).contentModificationDate) ?? .distantPast
                let rhs = (try? $1.resourceValues(forKeys: dates).contentModificationDate) ?? .distantPast
                return lhs > rhs
            }
            for stale in newest.dropFirst(maximumEntries) { try? fileManager.removeItem(at: stale) }
        } catch {
            // An absent preview is generated on the next view.
        }
    }

    func remove(dayKey: String?) {
        let fileManager = FileManager.default
        let snapshots = URL.cachesDirectory.appending(path: "DayMapSnapshots", directoryHint: .isDirectory)
        // v3 had no installation scope or ordered invalidation.
        try? fileManager.removeItem(at: snapshots.appending(path: "v3"))
        guard let dayKey else {
            try? fileManager.removeItem(at: snapshots)
            return
        }
        let prefix = safeDayKey(dayKey) + "-"
        let files = (try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )) ?? []
        for file in files where file.lastPathComponent.hasPrefix(prefix) {
            try? fileManager.removeItem(at: file)
        }
    }

    private var directory: URL {
        URL.cachesDirectory
            .appending(path: "DayMapSnapshots/v4", directoryHint: .isDirectory)
            .appending(path: DeviceIdentityStore.currentIdentifier, directoryHint: .isDirectory)
    }

    private func fileURL(key: String, dayKey: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(safeDayKey(dayKey))-\(digest).png")
    }

    private func safeDayKey(_ dayKey: String) -> String {
        String(dayKey.map { $0.isLetter || $0.isNumber ? $0 : "_" })
    }
}

@MainActor
enum TimelinePresentationCacheInvalidator {
    static func invalidate(dayKey: String?) {
        guard let dayKey else {
            invalidateAll()
            return
        }
        DayPresentationValueSourceCache.remove(dayKey: dayKey)
        DayTimelinePresentationCacheStore.remove(dayKey: dayKey)
        DayMapPresentationCacheStore.remove(dayKey: dayKey)
        DayMapSnapshotCache.remove(dayKey: dayKey)
    }

    static func invalidateAll() {
        DayPresentationValueSourceCache.removeAll()
        DayTimelinePresentationCacheStore.removeAll()
        DayMapPresentationCacheStore.removeAll()
        DayMapSnapshotCache.removeAll()
    }

    /// Ordinary source notifications keep the last-good disk presentation so the next
    /// launch can show it while authoritative data is revalidated. Destructive edits
    /// call this explicit purge instead.
    static func removePersisted(dayKey: String?) {
        invalidate(dayKey: dayKey)
        TimelinePresentationDiskStore.remove(dayKey: dayKey)
        DayMapSnapshotCache.removePersisted(dayKey: dayKey)
    }
}

private struct TimelineFullScreenMapButton: View {
    private static let animation = Animation.spring(response: 0.42, dampingFraction: 0.86)
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    let isFullScreen: Bool
    let action: () -> Void

    init(isFullScreen: Binding<Bool>) {
        self.isFullScreen = isFullScreen.wrappedValue
        self.action = { isFullScreen.wrappedValue.toggle() }
    }

    init(isFullScreen: Bool, action: @escaping () -> Void) {
        self.isFullScreen = isFullScreen
        self.action = action
    }

    var body: some View {
        Button {
            withAnimation(reducesMotion ? nil : Self.animation, action)
        } label: {
            Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .frame(width: 52, height: 52)
        .contentShape(Circle())
        .frostedCircle(enabled: true)
        .accessibilityLabel(isFullScreen ? "Shrink map" : "Expand map")
        .help(isFullScreen ? "Shrink map" : "Expand map")
    }
}

struct DayMapStrip: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reducesTransparency
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @AppStorage(MapMarkerDisplaySettings.showsBigMarkersKey) private var showsBigMarkers = false
    @AppStorage(TrackingRouteDisplayMode.storageKey) private var routeDisplayMode: TrackingRouteDisplayMode = .reconstructed
    let dayTimeline: DayTimeline
    let isActive: Bool
    @Binding var selection: TimelineMapSelection?
    let liveRouteSnapshot: LiveRouteTrackingSnapshot?
    let fillsAvailableSpace: Bool
    let usesHeroStyle: Bool
    /// How much of the map the toolbar and day header cover.
    let topInset: CGFloat
    /// Read only when a preview image is about to be made. Reading it in `body` would
    /// rebuild the live map and all its routes whenever scrolling starts or stops.
    private let scrollState: TimelineScrollOffsetState?
    private let externalFullScreenMapState: Binding<Bool>?
    /// Compared in `==`, so opening and closing the full screen map always updates this view.
    private let externalIsFullScreen: Bool?
    static let collapsedMapHeight: CGFloat = 180
    private static let collapsedMapCornerRadius: CGFloat = 14

    @State private var camera: MapCameraPosition
    @State private var mapRegion: MKCoordinateRegion
    @State private var presentationCache: DayMapPresentationCache
    @State private var localIsShowingFullScreenMap = false
    @State private var collapsedSnapshotImage: UIImage?
    @State private var collapsedSnapshotDayKey: String?
    @State private var hasFramedData = false
    @State private var pendingCameraSelection: TimelineMapSelection?

    private var placeMarkers: [PlaceMarker] {
        presentationCache.placeMarkers
    }

    private var historicalRoutes: [RenderedRoute] {
        RawLocationFixPresentation.showsSavedMoveRoutes(in: routeDisplayMode) ? presentationCache.routes : []
    }

    private var latestSampleCoordinate: CLLocationCoordinate2D? {
        presentationCache.latestSampleCoordinate
    }

    private var hasHistoricalCoordinates: Bool {
        historicalRoutes.contains { !$0.coordinates.isEmpty }
            || (routeDisplayMode == .rawOSLocationFixes && !presentationCache.rawLocationFixes.isEmpty)
    }

    private var accessibilityPrefersLiveMap: Bool {
        colorSchemeContrast == .increased || reducesTransparency
    }

    private var presentationRefreshKey: String {
        "\(dayTimeline.dayKey)|\(TimelinePresentationEpochLedger.token(for: dayTimeline.dayKey))"
            + "|\(routeDisplayMode.rawValue)|\(isActive)"
    }

    init(
        dayTimeline: DayTimeline,
        isActive: Bool,
        selection: Binding<TimelineMapSelection?> = .constant(nil),
        liveRouteSnapshot: LiveRouteTrackingSnapshot? = nil,
        fillsAvailableSpace: Bool = false,
        usesHeroStyle: Bool = false,
        topInset: CGFloat = 0,
        fullScreenMapState: Binding<Bool>? = nil,
        scrollState: TimelineScrollOffsetState? = nil
    ) {
        self.dayTimeline = dayTimeline
        self.isActive = isActive
        _selection = selection
        self.liveRouteSnapshot = liveRouteSnapshot
        self.fillsAvailableSpace = fillsAvailableSpace
        self.usesHeroStyle = usesHeroStyle
        self.topInset = topInset
        self.scrollState = scrollState
        self.externalFullScreenMapState = fullScreenMapState
        self.externalIsFullScreen = fullScreenMapState?.wrappedValue
        let initialPresentation: DayMapPresentationCache
        let rawMode = UserDefaults.standard.string(forKey: TrackingRouteDisplayMode.storageKey) == TrackingRouteDisplayMode.rawOSLocationFixes.rawValue
        if let cached = DayMapPresentationCacheStore.value(for: dayTimeline.dayKey, rawMode: rawMode) {
            initialPresentation = cached
        } else {
            // Do not fetch SwiftData while SwiftUI constructs the first page.
            // The selected-day task below fills the cache after the first frame.
            initialPresentation = Self.initialPresentationCache(coordinate: nil)
        }
        let initialMode = UserDefaults.standard.string(forKey: TrackingRouteDisplayMode.storageKey)
            .flatMap(TrackingRouteDisplayMode.init(rawValue:)) ?? .reconstructed
        let initialRegion = Self.region(for: initialPresentation, mode: initialMode)
        _camera = State(initialValue: .region(initialRegion))
        _mapRegion = State(initialValue: initialRegion)
        _presentationCache = State(initialValue: initialPresentation)
        _hasFramedData = State(initialValue: initialPresentation.hasCoordinates(in: initialMode))
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let snapshotKey = collapsedSnapshotRefreshKey(for: size)
            mapSurface(size: size, snapshotKey: snapshotKey)
                .task(id: "\(snapshotKey)|\(isShowingFullScreenMap)") {
                    await refreshCollapsedSnapshot(size: size, cacheKey: snapshotKey)
                }
        }
        .frame(maxWidth: .infinity, maxHeight: fillsAvailableSpace ? .infinity : nil)
        .frame(height: fillsAvailableSpace ? nil : Self.collapsedMapHeight)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(.rect(cornerRadius: usesHeroStyle ? 0 : Self.collapsedMapCornerRadius))
        .overlay {
            if !usesHeroStyle {
                RoundedRectangle(cornerRadius: Self.collapsedMapCornerRadius, style: .continuous)
                    .stroke(MovesPalette.border.opacity(0.8), lineWidth: 1)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if externalFullScreenMapState == nil {
                TimelineFullScreenMapButton(isFullScreen: fullScreenMapState)
                    .padding(10)
            }
        }
        .fullScreenCover(isPresented: fullScreenMapState) {
            fullScreenMapView
        }
        .onChange(of: selection, initial: true) { _, newSelection in
            pendingCameraSelection = newSelection
            applyPendingCameraSelection()
        }
        .onChange(of: liveRouteSnapshot?.revision) { _, _ in
            applyPendingCameraSelection()
            fitInitialDataIfNeeded()
        }
        .onChange(of: isShowingFullScreenMap) { _, isFullScreen in
            // Each presentation creates its own map. A camera the user moved holds no
            // region, so the new map would start with MapKit's view of a whole country.
            if isFullScreen {
                camera = .region(mapRegion)
            } else {
                recenterMap()
            }
        }
        .onChange(of: dayTimeline.dayKey) { _, _ in
            collapsedSnapshotImage = nil
            collapsedSnapshotDayKey = nil
            hasFramedData = false
            pendingCameraSelection = nil
            let cached = DayMapPresentationCacheStore.value(
                for: dayTimeline.dayKey,
                rawMode: routeDisplayMode == .rawOSLocationFixes
            ) ?? Self.initialPresentationCache(coordinate: nil)
            presentationCache = cached
            recenterMap()
        }
        .task(id: presentationRefreshKey) {
            await loadPresentation()
        }
    }

    private func loadPresentation() async {
        guard isActive, !Task.isCancelled else { return }
        let dayKey = dayTimeline.dayKey
        let dayStart = dayTimeline.dayStart
        let container = modelContext.container
        let requestEpoch = TimelinePresentationEpochLedger.token(for: dayKey)
        let mode = routeDisplayMode
        let rawMode = mode == .rawOSLocationFixes
        func requestIsCurrent() -> Bool {
            !Task.isCancelled && routeDisplayMode == mode
                && TimelinePresentationEpochLedger.isCurrent(requestEpoch, for: dayKey)
        }

        MovesStartupInstrumentation.event("selectedDayMapPresentationStart")
        defer { MovesStartupInstrumentation.event("selectedDayMapPresentationEnd") }
        if let cached = DayMapPresentationCacheStore.value(for: dayKey, rawMode: rawMode) {
            applyPresentation(cached)
            return
        }
        if presentationCache.routeRefreshKey == "initial",
           let cached = await TimelinePresentationDiskStore.load(dayKey: dayKey, dayStart: dayStart, rawMode: rawMode)?.map,
           requestIsCurrent() {
            applyPresentation(cached)
            MovesStartupInstrumentation.event("selectedDayMapPresentationDiskCacheHit")
        }
        guard requestIsCurrent() else { return }

        let state = MovesStartupInstrumentation.signposter.beginInterval("selectedDayMapPresentationFetchAndBuild")
        defer { MovesStartupInstrumentation.signposter.endInterval("selectedDayMapPresentationFetchAndBuild", state) }
        do {
            let snapshot = try await DayPresentationValueSourceCache.snapshot(
                modelContainer: container,
                dayStart: dayStart,
                dayKey: dayKey,
                generation: 0,
                includeExactCounts: false,
                includeRouteGeometry: true
            )
            let cache = await inBackground {
                Self.makePresentationCache(
                    dayKey: dayKey,
                    source: DayPresentationValueSource(snapshot),
                    epoch: requestEpoch,
                    mode: mode
                )
            }
            guard requestIsCurrent() else { return }
            DayMapPresentationCacheStore.store(cache, for: dayKey, rawMode: rawMode)
            TimelinePresentationDiskStore.save(timeline: nil, map: cache, dayKey: dayKey, dayStart: dayStart, rawMode: rawMode)
            applyPresentation(cache)
        } catch is CancellationError {
            return
        } catch {
            if requestIsCurrent() { MovesStartupInstrumentation.event("selectedDayMapPresentationFailed") }
        }
    }

    @ViewBuilder
    private func mapSurface(size: CGSize, snapshotKey: String) -> some View {
        if size.width > 1, size.height > 1 {
            let lastPreview = collapsedSnapshotDayKey == dayTimeline.dayKey ? collapsedSnapshotImage : nil
            let preview = DayMapSnapshotCache.cachedImage(for: snapshotKey) ?? lastPreview
            if let preview,
               isShowingFullScreenMap || (liveRouteSnapshot == nil && !accessibilityPrefersLiveMap
                   && !fillsAvailableSpace) {
                Image(uiImage: preview)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .accessibilityHidden(true)
            } else if fillsAvailableSpace || accessibilityPrefersLiveMap || liveRouteSnapshot != nil,
                      !isShowingFullScreenMap,
                      hasFramedData {
                // Without coordinates the camera still holds the fallback region.
                mapView
            }
        }
    }

    private var mapView: some View {
        Map(position: $camera, interactionModes: [.pan, .zoom]) {
            mapContent
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted))
        .safeAreaPadding(.top, topInset)
        .onAppear { MovesStartupInstrumentation.event("mapKitMounted") }
        .onMapCameraChange(frequency: .onEnd) { context in
            if camera.positionedByUser {
                pendingCameraSelection = nil
                mapRegion = context.region
            }
        }
    }

    private var fullScreenMapState: Binding<Bool> {
        externalFullScreenMapState ?? $localIsShowingFullScreenMap
    }

    private var isShowingFullScreenMap: Bool {
        fullScreenMapState.wrappedValue
    }

    private var fullScreenMapView: some View {
        ZStack(alignment: .topTrailing) {
            mapView.ignoresSafeArea()

            HStack(spacing: 8) {
                Button("Recenter Map", systemImage: "scope", action: recenterMap)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.glass)
                    .frame(minWidth: 44, minHeight: 44)

                TimelineFullScreenMapButton(isFullScreen: true, action: {
                    fullScreenMapState.wrappedValue = false
                })
            }
            .padding(18)
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    @MapContentBuilder
    private var mapContent: some MapContent {
        if routeDisplayMode == .rawOSLocationFixes {
            ForEach(presentationCache.rawLocationFixes) { fix in
                let isSelected = selection == .sample(fix.id)
                Annotation(fix.description, coordinate: fix.coordinate, anchor: .center) {
                    Button {
                        selection = .sample(fix.id)
                    } label: {
                        Circle()
                            .fill(fix.source == .routeTracking || fix.source == .watchRouteTracking
                                  ? MovesPalette.routeTracking
                                  : MovesPalette.start)
                            .frame(width: isSelected ? 14 : 9, height: isSelected ? 14 : 9)
                            .overlay(Circle().stroke(.white, lineWidth: isSelected ? 3 : 1.5))
                            .shadow(color: .black.opacity(0.25), radius: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Location fix: \(fix.description)")
                }
            }

            if let liveRouteSnapshot {
                ForEach(liveRouteSnapshot.coordinates.enumerated(), id: \.offset) { index, coordinate in
                    Annotation("Live OS fix \(index + 1)", coordinate: coordinate, anchor: .center) {
                        Circle()
                            .fill(MovesPalette.routeTracking)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().stroke(.white, lineWidth: 1.5))
                            .accessibilityLabel("Live Real Route Tracking location fix \(index + 1)")
                    }
                }
            }
        }
        ForEach(historicalRoutes) { route in
            let isSelected = isSelectedRoute(route)
            let dimsForOtherSelection = selection != nil && !isSelected

            if route.shadowCoordinates.count > 1 {
                MapPolyline(coordinates: route.shadowCoordinates)
                    .stroke(
                        route.shadowTint.opacity(dimsForOtherSelection ? 0.2 : 1),
                        style: .mapRoute(isSelected ? route.shadowLineWidth + 4 : route.shadowLineWidth)
                    )
            }

            ForEach(route.coordinateSegments.enumerated(), id: \.offset) { _, coordinates in
                MapPolyline(coordinates: coordinates)
                    .stroke(
                        route.tint.opacity(dimsForOtherSelection ? 0.28 : 0.95),
                        style: .mapRoute(isSelected ? route.lineWidth + 4 : route.lineWidth)
                    )
            }

            ForEach(route.estimatedCoordinateSegments.enumerated(), id: \.offset) { _, coordinates in
                MapPolyline(coordinates: coordinates)
                    .stroke(
                        route.tint.opacity(dimsForOtherSelection ? 0.28 : 0.95),
                        style: .mapRoute(isSelected ? route.lineWidth + 4 : route.lineWidth, dash: StrokeStyle.estimatedDash)
                    )
            }

            ForEach(route.inferredCoordinateSegments.enumerated(), id: \.offset) { _, coordinates in
                MapPolyline(coordinates: coordinates)
                    .stroke(
                        route.shadowTint.opacity(dimsForOtherSelection ? 0.18 : 0.7),
                        style: .mapRoute(route.shadowLineWidth, dash: [8, 6])
                    )
            }
        }

        if let liveRouteSnapshot {
            ForEach(liveRouteSnapshot.coordinateSegments.enumerated(), id: \.offset) { _, coordinates in
                MapPolyline(coordinates: coordinates)
                    .stroke(
                        MovesPalette.routeTracking.opacity(selection != nil && !isLiveRouteSelected ? 0.28 : 0.95),
                        style: .mapRoute(isLiveRouteSelected ? 9 : 5)
                    )
            }
        }

        ForEach(placeMarkers) { marker in
            let isSelected = selection == .place(marker.id)

            if showsBigMarkers && !isSelected {
                Marker(marker.title, coordinate: marker.coordinate)
                    .tint(MovesPalette.place.opacity(selection == nil ? 1 : 0.35))
            } else {
                Annotation(marker.title, coordinate: marker.coordinate, anchor: .center) {
                    Button {
                        withAnimation(reducesMotion ? nil : .easeInOut(duration: 0.2)) {
                            selection = .place(marker.id)
                        }
                    } label: {
                        MapLocationDot(tint: MovesPalette.place, isSelected: isSelected)
                            .opacity(selection != nil && !isSelected ? 0.35 : 1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(marker.title)
                }
            }
        }

        if routeDisplayMode == .reconstructed,
           placeMarkers.isEmpty,
           !hasHistoricalCoordinates,
           (liveRouteSnapshot?.coordinates.isEmpty ?? true),
           let latestSampleCoordinate {
            if showsBigMarkers {
                Marker("Captured location", coordinate: latestSampleCoordinate)
                    .tint(liveRouteSnapshot == nil ? MovesPalette.start : MovesPalette.routeTracking)
            } else {
                Annotation("Captured location", coordinate: latestSampleCoordinate, anchor: .center) {
                    MapLocationDot(
                        tint: liveRouteSnapshot == nil ? MovesPalette.start : MovesPalette.routeTracking,
                        isSelected: isSampleSelected
                    )
                }
            }
        }
    }

    private func isSelectedRoute(_ route: RenderedRoute) -> Bool {
        guard case .move(let id) = selection else { return false }
        return route.id == id.uuidString
    }

    private var isLiveRouteSelected: Bool {
        guard case .liveRoute = selection else { return false }
        return true
    }

    private var isSampleSelected: Bool {
        guard case .sample = selection else { return false }
        return true
    }

    private var collapsedSnapshotRouteKey: String {
        historicalRoutes.map { route in
            let first = route.coordinates.first
            let last = route.coordinates.last
            let firstKey = first.map { "\(Int(($0.latitude * 10_000).rounded())):\(Int(($0.longitude * 10_000).rounded()))" } ?? "none"
            let lastKey = last.map { "\(Int(($0.latitude * 10_000).rounded())):\(Int(($0.longitude * 10_000).rounded()))" } ?? "none"

            return "\(route.id)|\(route.coordinates.count)|\(route.shadowCoordinates.count)|\(firstKey)|\(lastKey)"
        }
        .joined(separator: ",")
    }

    private func collapsedSnapshotRefreshKey(for size: CGSize) -> String {
        [
            dayTimeline.dayKey,
            "\(Int(size.width.rounded()))x\(Int(size.height.rounded()))@\(Int(Self.screenScale.rounded()))",
            mapRegionSnapshotKey,
            presentationCache.routeRefreshKey,
            presentationCache.placeRefreshKey,
            presentationCache.latestSampleKey,
            routeDisplayMode.rawValue,
            selectionRefreshKey,
            colorScheme == .dark ? "dark" : "light",
            "muted",
            Locale.current.identifier,
            showsBigMarkers ? "big" : "small",
            collapsedSnapshotRouteKey
        ]
        .joined(separator: "|")
    }

    private var mapRegionSnapshotKey: String {
        let latitude = Int((mapRegion.center.latitude * 100_000).rounded())
        let longitude = Int((mapRegion.center.longitude * 100_000).rounded())
        let latitudeDelta = Int((mapRegion.span.latitudeDelta * 100_000).rounded())
        let longitudeDelta = Int((mapRegion.span.longitudeDelta * 100_000).rounded())
        return "\(latitude):\(longitude):\(latitudeDelta):\(longitudeDelta)"
    }

    private func refreshCollapsedSnapshot(size: CGSize, cacheKey: String) async {
        guard (!fillsAvailableSpace || usesHeroStyle), !isShowingFullScreenMap,
              !accessibilityPrefersLiveMap,
              liveRouteSnapshot == nil, size.width > 1, size.height > 1,
              hasFramedData else { return }
        while scrollState?.isScrolling == true {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        }
        let dayKey = dayTimeline.dayKey
        let rawFixes = routeDisplayMode == .rawOSLocationFixes ? presentationCache.rawLocationFixes : []
        let state = MovesStartupInstrumentation.signposter.beginInterval("collapsedMapSnapshotGeneration")
        defer { MovesStartupInstrumentation.signposter.endInterval("collapsedMapSnapshotGeneration", state) }
        do {
            let image = try await DayMapSnapshotCache.imageOrGenerate(for: cacheKey, dayKey: dayKey) {
                try await Self.makeCollapsedSnapshot(
                    region: mapRegion,
                    size: size,
                    scale: Self.screenScale,
                    routes: historicalRoutes,
                    placeMarkers: placeMarkers,
                    rawFixes: rawFixes,
                    latestSampleCoordinate: latestSampleCoordinate,
                    showsBigMarkers: showsBigMarkers,
                    userInterfaceStyle: colorScheme == .dark ? .dark : .light,
                    selection: selection
                )
            }
            guard !Task.isCancelled else { return }
            collapsedSnapshotImage = image
            collapsedSnapshotDayKey = dayKey
        } catch {
            // A replacement preview is optional. Keep the last same-day image.
        }
    }

    private static func makeCollapsedSnapshot(
        region: MKCoordinateRegion,
        size: CGSize,
        scale: CGFloat,
        routes: [RenderedRoute],
        placeMarkers: [PlaceMarker],
        rawFixes: [RawLocationFixMarker],
        latestSampleCoordinate: CLLocationCoordinate2D?,
        showsBigMarkers: Bool,
        userInterfaceStyle: UIUserInterfaceStyle,
        selection: TimelineMapSelection?
    ) async throws -> UIImage {
        let options = MKMapSnapshotter.Options()
        options.region = region
        options.size = size
        options.scale = scale
        options.traitCollection = UITraitCollection(userInterfaceStyle: userInterfaceStyle)
        // Same style as the live map in `mapView`.
        options.preferredConfiguration = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)

        let snapshotter = MKMapSnapshotter(options: options)
        let snapshot = try await snapshotter.start()

        return renderCollapsedSnapshotOverlay(
            snapshot: snapshot,
            routes: routes,
            placeMarkers: placeMarkers,
            rawFixes: rawFixes,
            latestSampleCoordinate: latestSampleCoordinate,
            showsBigMarkers: showsBigMarkers,
            selection: selection
        )
    }

    private static func renderCollapsedSnapshotOverlay(
        snapshot: MKMapSnapshotter.Snapshot,
        routes: [RenderedRoute],
        placeMarkers: [PlaceMarker],
        rawFixes: [RawLocationFixMarker],
        latestSampleCoordinate: CLLocationCoordinate2D?,
        showsBigMarkers: Bool,
        selection: TimelineMapSelection?
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = snapshot.image.scale
        format.opaque = true

        return UIGraphicsImageRenderer(size: snapshot.image.size, format: format).image { _ in
            snapshot.image.draw(at: .zero)

            for route in routes {
                let isSelected: Bool
                if case .move(let selectedID) = selection {
                    isSelected = route.id == selectedID.uuidString
                } else {
                    isSelected = false
                }
                let dimsForOtherSelection = selection != nil && !isSelected
                strokeRoute(
                    route.shadowCoordinates,
                    in: snapshot,
                    color: UIColor(route.shadowTint).withAlphaComponent(dimsForOtherSelection ? 0.2 : 1),
                    lineWidth: isSelected ? route.shadowLineWidth + 4 : route.shadowLineWidth
                )
                for (segments, dash) in [(route.coordinateSegments, []), (route.estimatedCoordinateSegments, StrokeStyle.estimatedDash)] {
                    for segment in segments {
                        strokeRoute(
                            segment,
                            in: snapshot,
                            color: UIColor(route.tint).withAlphaComponent(dimsForOtherSelection ? 0.28 : 0.95),
                            lineWidth: isSelected ? route.lineWidth + 4 : route.lineWidth,
                            dash: dash
                        )
                    }
                }
            }

            for fix in rawFixes {
                drawMarker(
                    at: snapshot.point(for: fix.coordinate),
                    in: snapshot.image.size,
                    tint: UIColor(fix.source == .routeTracking || fix.source == .watchRouteTracking
                                   ? MovesPalette.routeTracking : MovesPalette.start),
                    isLarge: false,
                    isSelected: selection == .sample(fix.id),
                    isDimmed: false
                )
            }

            for marker in placeMarkers {
                let isSelected = selection == .place(marker.id)
                drawMarker(
                    at: snapshot.point(for: marker.coordinate),
                    in: snapshot.image.size,
                    tint: UIColor(MovesPalette.place),
                    isLarge: showsBigMarkers,
                    isSelected: isSelected,
                    isDimmed: selection != nil && !isSelected
                )
            }

            if placeMarkers.isEmpty,
               !routes.contains(where: { !$0.coordinates.isEmpty }),
               rawFixes.isEmpty,
               let latestSampleCoordinate {
                drawMarker(
                    at: snapshot.point(for: latestSampleCoordinate),
                    in: snapshot.image.size,
                    tint: UIColor(MovesPalette.start),
                    isLarge: showsBigMarkers,
                    isSelected: selection != nil,
                    isDimmed: false
                )
            }
        }
    }

    private static func strokeRoute(
        _ coordinates: [CLLocationCoordinate2D],
        in snapshot: MKMapSnapshotter.Snapshot,
        color: UIColor,
        lineWidth: CGFloat,
        dash: [CGFloat] = []
    ) {
        guard coordinates.count > 1 else { return }

        let path = UIBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.lineWidth = lineWidth
        if !dash.isEmpty { path.setLineDash(dash, count: dash.count, phase: 0) }

        for (index, coordinate) in coordinates.enumerated() {
            let point = snapshot.point(for: coordinate)
            if index == 0
                || RouteCoordinateOps.crossesAntimeridian(
                    from: coordinates[index - 1],
                    to: coordinate
                ) {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }

        color.setStroke()
        path.stroke()
    }

    private static func drawMarker(
        at point: CGPoint,
        in size: CGSize,
        tint: UIColor,
        isLarge: Bool,
        isSelected: Bool,
        isDimmed: Bool
    ) {
        let diameter: CGFloat = isSelected ? 14 : (isLarge ? 14 : 8)
        let radius = diameter / 2
        let drawingBounds = CGRect(
            x: -diameter,
            y: -diameter,
            width: size.width + diameter * 2,
            height: size.height + diameter * 2
        )
        guard drawingBounds.contains(point) else { return }

        let rect = CGRect(
            x: point.x - radius,
            y: point.y - radius,
            width: diameter,
            height: diameter
        )
        let path = UIBezierPath(ovalIn: rect)
        tint.withAlphaComponent(isDimmed ? 0.32 : 1).setFill()
        path.fill()

        UIColor.white.setStroke()
        path.lineWidth = isLarge ? 2 : 1.5
        path.stroke()

        if isSelected {
            let ringRect = rect.insetBy(dx: -5, dy: -5)
            let ring = UIBezierPath(ovalIn: ringRect)
            UIColor.white.withAlphaComponent(0.96).setStroke()
            ring.lineWidth = 3
            ring.stroke()
            tint.setStroke()
            path.lineWidth = 2
            path.stroke()
        }
    }

    private var selectionRefreshKey: String {
        switch selection {
        case .place(let id): return "place:\(id.uuidString)"
        case .move(let id): return "move:\(id.uuidString)"
        case .liveRoute(let id): return "live:\(id)"
        case .sample(let id): return "sample:\(id)"
        case nil: return "none"
        }
    }

    private static var screenScale: CGFloat {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }

        if let windowScene = windowScenes.first(where: { $0.activationState == .foregroundActive }) {
            return windowScene.screen.scale
        }

        return windowScenes.first?.screen.scale ?? 2
    }

    private func applyPresentation(_ presentation: DayMapPresentationCache) {
        presentationCache = presentation
        applyPendingCameraSelection()
        fitInitialDataIfNeeded()
    }

    private func fitInitialDataIfNeeded() {
        guard !hasFramedData, !camera.positionedByUser else { return }
        if presentationCache.hasCoordinates(in: routeDisplayMode) || liveRouteSnapshot?.coordinates.isEmpty == false {
            // A selected entry may have no coordinates, so frame the day and keep
            // the selection waiting for fuller data.
            let pendingSelection = pendingCameraSelection
            recenterMap()
            pendingCameraSelection = pendingSelection
        }
    }

    private func recenterMap() {
        pendingCameraSelection = nil
        let liveCoordinates = liveRouteSnapshot?.coordinates ?? []
        let region = Self.region(for: presentationCache, liveCoordinates: liveCoordinates, mode: routeDisplayMode)
        mapRegion = region
        camera = .region(region)
        hasFramedData = presentationCache.hasCoordinates(in: routeDisplayMode) || !liveCoordinates.isEmpty
    }

    private static func region(
        for presentation: DayMapPresentationCache,
        liveCoordinates: [CLLocationCoordinate2D] = [],
        mode: TrackingRouteDisplayMode = .reconstructed
    ) -> MKCoordinateRegion {
        let moveCoordinates = RawLocationFixPresentation.showsSavedMoveRoutes(in: mode)
            ? presentation.routes.flatMap(\.coordinates)
            : []
        let displayCoordinates = mode == .rawOSLocationFixes
            ? moveCoordinates + presentation.rawLocationFixes.map(\.coordinate)
            : moveCoordinates
        let coordinates = displayCoordinates
            + liveCoordinates
            + presentation.placeMarkers.map(\.coordinate)
        let cameraCoordinates = coordinates.isEmpty
            ? presentation.latestSampleCoordinate.map { [$0] } ?? []
            : coordinates
        return MapRegionFactory.region(for: cameraCoordinates)
    }

    private func applyPendingCameraSelection() {
        guard let cameraSelection = pendingCameraSelection else { return }
        let coordinates: [CLLocationCoordinate2D]

        switch cameraSelection {
        case .place(let id):
            coordinates = placeMarkers.first(where: { $0.id == id }).map { [$0.coordinate] } ?? []
        case .move(let id):
            if routeDisplayMode == .rawOSLocationFixes {
                let rawFixCoordinates = presentationCache.rawLocationFixes
                    .filter { $0.moveID == id }
                    .map(\.coordinate)
                let moveRouteCoordinates = historicalRoutes
                    .first(where: { $0.id == id.uuidString })?
                    .coordinates ?? []
                coordinates = moveRouteCoordinates + rawFixCoordinates
            } else {
                coordinates = historicalRoutes.first(where: { $0.id == id.uuidString })?.coordinates ?? []
            }
        case .liveRoute:
            coordinates = liveRouteSnapshot?.coordinates ?? []
        case .sample(let sampleID):
            coordinates = presentationCache.rawLocationFixes
                .first(where: { $0.id == sampleID })
                .map { [$0.coordinate] }
                ?? (latestSampleCoordinate.map { [$0] } ?? [])
        }

        guard !coordinates.isEmpty else { return }
        pendingCameraSelection = nil
        hasFramedData = true
        let region = MapRegionFactory.region(for: coordinates)
        mapRegion = region
        camera = .region(region)
    }

    nonisolated private static func renderedRoutes(
        source: DayPresentationValueSource,
        displayedMoves: [TimelineMoveSnapshot]
    ) -> [RenderedRoute] {
        displayedMoves
            .sorted(by: { $0.timelineStartDate < $1.timelineStartDate })
            .map { move in
                let sources = source.sourcesByMoveID[move.id] ?? []
                let coordinates = move.displayedRouteCoordinates.map(\.coordinate)
                let isGiven = move.manualRouteCoordinates != nil || sources.contains(.imported) || sources.contains(.healthWorkout)
                return RenderedRoute(
                    id: move.id.uuidString,
                    coordinates: coordinates,
                    usesHighAccuracyRouteTracking: sources.contains(.routeTracking),
                    usesHealthWorkoutRoute: sources.contains(.healthWorkout),
                    transportMode: move.transportMode,
                    estimatedHops: isGiven ? [] : EstimatedRouteSections.hops(
                        in: coordinates, recorded: move.rawRouteCoordinates.map(\.coordinate)
                    )
                )
            }
    }

    nonisolated private static func initialPresentationCache(
        coordinate: CLLocationCoordinate2D?
    ) -> DayMapPresentationCache {
        DayMapPresentationCache(
            placeMarkers: [],
            routes: [],
            rawLocationFixes: [],
            latestSampleCoordinate: coordinate,
            routeRefreshKey: "initial",
            placeRefreshKey: "initial",
            latestSampleKey: "initial"
        )
    }

    nonisolated private static func makePresentationCache(
        dayKey: String,
        source: DayPresentationValueSource,
        epoch: TimelinePresentationEpochLedger.Token,
        mode: TrackingRouteDisplayMode
    ) -> DayMapPresentationCache {
        let displayedMoves = displayedMoves(from: source)
        let sortedPlaces = mapPlaces(
            source: source,
            displayedMoves: displayedMoves
        )
        let placeMarkers = sortedPlaces.map {
            PlaceMarker(id: $0.id, title: $0.displayTitle, coordinate: $0.coordinate)
        }
        let placeRefreshKey = sortedPlaces.map { place in
            let arrival = Int(place.arrivalDate.timeIntervalSince1970.rounded())
            let departure = Int((place.departureDate ?? place.arrivalDate).timeIntervalSince1970.rounded())
            return "\(place.id.uuidString)|\(arrival)|\(departure)"
        }
        .joined(separator: ",")

        let latestSample = source.visibleSamples
            .filter { CLLocationCoordinate2DIsValid($0.coordinate) }
            .max(by: { $0.timestamp < $1.timestamp })
        let latestSampleKey = latestSample.map { sample in
            "\(Int(sample.timestamp.timeIntervalSince1970.rounded()))|\(sample.sourceRawValue)|\(Int((sample.latitude * 10_000).rounded()))|\(Int((sample.longitude * 10_000).rounded()))"
        } ?? "none"

        let routes = RawLocationFixPresentation.showsSavedMoveRoutes(in: mode)
            ? renderedRoutes(source: source, displayedMoves: displayedMoves)
            : []
        let rawLocationFixes = mode == .rawOSLocationFixes
            ? TimelineMapRawFixPresentation.fixes(from: source.visibleSamples).map(RawLocationFixMarker.init)
            : []

        return DayMapPresentationCache(
            placeMarkers: placeMarkers,
            routes: routes,
            rawLocationFixes: rawLocationFixes,
            latestSampleCoordinate: latestSample?.coordinate,
            routeRefreshKey: "\(dayKey)|\(epoch)",
            placeRefreshKey: placeRefreshKey,
            latestSampleKey: latestSampleKey
        )
    }

    nonisolated private static func displayedMoves(from source: DayPresentationValueSource) -> [TimelineMoveSnapshot] {
        TimelineValuePresentationLimits.selection(
            from: source.visibleMoves,
            maxImportedMoves: TimelinePresentationLimits.maxMapImportedMoves,
            maxTotalMoves: TimelinePresentationLimits.maxMapMoves,
            importedMoveIDs: source.importedMoveIDs
        ).moves
    }

    nonisolated private static func mapPlaces(
        source: DayPresentationValueSource,
        displayedMoves: [TimelineMoveSnapshot]
    ) -> [TimelinePlaceSnapshot] {
        let routePlaces = displayedMoves.flatMap { move in
            [move.startPlace, move.endPlace].compactMap { $0 }
        }
        var placesByID: [UUID: TimelinePlaceSnapshot] = [:]
        let dayPlaces = source.visiblePlaces.isEmpty
            ? [source.carriedOverPlace].compactMap { $0 }
            : source.visiblePlaces

        for place in dayPlaces + routePlaces {
            placesByID[place.id] = place
        }

        let sortedPlaces = placesByID.values
            .filter { CLLocationCoordinate2DIsValid($0.coordinate) }
            .sorted(by: { $0.arrivalDate < $1.arrivalDate })

        guard sortedPlaces.count > TimelinePresentationLimits.maxMapPlaceMarkers else {
            return sortedPlaces
        }
        return Array(sortedPlaces.suffix(TimelinePresentationLimits.maxMapPlaceMarkers))
    }
}

/// The page is re-evaluated when a finger starts to scroll. Without this, that rebuilt the
/// live map with all its routes, and MapKit kept drawing for seconds. The selection binding
/// and the map's own state still update it.
extension DayMapStrip: @MainActor Equatable {
    static func == (lhs: DayMapStrip, rhs: DayMapStrip) -> Bool {
        lhs.dayTimeline === rhs.dayTimeline
            && lhs.isActive == rhs.isActive
            && lhs.liveRouteSnapshot?.revision == rhs.liveRouteSnapshot?.revision
            && lhs.fillsAvailableSpace == rhs.fillsAvailableSpace
            && lhs.usesHeroStyle == rhs.usesHeroStyle
            && lhs.topInset == rhs.topInset
            && lhs.externalIsFullScreen == rhs.externalIsFullScreen
    }
}

struct StorylineRow: View {
    let presentation: TimelineRowPresentation
    let isFirst: Bool
    let isLast: Bool
    var pointOfInterestQuery: StayPointOfInterestQuery? = nil

    @State private var pointOfInterest: StayPointOfInterestSuggestion?
    @ScaledMetric(relativeTo: .caption) private var clockWidth = 56.0

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(presentation.clockText)
                    .font(.caption.weight(.semibold))
                if let zoneText = presentation.zoneText {
                    Text(zoneText)
                        .font(.caption2.weight(.semibold))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: clockWidth, alignment: .leading)
            .padding(.top, 10)

            VStack(spacing: 0) {
                Rectangle()
                    .fill(isFirst ? Color.clear : MovesPalette.rail)
                    .frame(width: 2, height: 12)

                ZStack {
                    Circle()
                        .fill(presentation.iconTint.opacity(0.18))
                        .frame(width: 24, height: 24)
                    Image(systemName: presentation.iconName)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(presentation.iconTint)
                    if presentation.showsHealthSourceBadge {
                        Circle()
                            .fill(MovesPalette.healthRoute)
                            .frame(width: 8, height: 8)
                            .overlay {
                                Circle()
                                    .stroke(MovesPalette.card, lineWidth: 1)
                            }
                            .offset(x: 8, y: -8)
                    }
                }

                Rectangle()
                    .fill(isLast ? Color.clear : MovesPalette.rail)
                    .frame(width: 2)
                    .frame(minHeight: 28, maxHeight: .infinity, alignment: .top)
            }
            .frame(width: 26)
            .frame(maxHeight: .infinity, alignment: .top)

            VStack(alignment: .leading, spacing: 3) {
                Text(presentation.titleText)
                    .font(.headline)
                    .foregroundStyle(Color.primary.opacity(0.92))

                Text(presentation.subtitleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(0.72))

                if let tertiary = presentation.tertiaryText {
                    Text(tertiary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                if let pointOfInterest, pointOfInterestQuery != nil,
                   pointOfInterest.pointOfInterest.name != presentation.titleText {
                    StayPointOfInterestLine(suggestion: pointOfInterest)
                }
            }
            .padding(.leading, 8)
            .padding(.top, 8)
            .padding(.bottom, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: pointOfInterestQuery) {
            guard let query = pointOfInterestQuery else {
                pointOfInterest = nil
                return
            }
            let points = await NearbyPointOfInterestLookup.shared.pointsOfInterest(near: query.coordinate)
            guard !Task.isCancelled else { return }
            pointOfInterest = points.flatMap(query.suggestion(from:))
        }
    }
}

private struct StayPointOfInterestLine: View {
    let suggestion: StayPointOfInterestSuggestion

    var body: some View {
        Label {
            if suggestion.isUnambiguous {
                Text(suggestion.pointOfInterest.name)
            } else {
                Text("Near \(suggestion.pointOfInterest.name)")
            }
        } icon: {
            Image(systemName: suggestion.pointOfInterest.symbolName)
                .accessibilityHidden(true)
        }
        .font(.system(size: 12, weight: .semibold, design: .rounded))
        .foregroundStyle(.secondary)
    }
}

private struct DayElevationProfileView: View {
    let dayStart: Date
    var customDayEnd: Date? = nil
    let profile: DayElevationProfile

    private var dayEnd: Date {
        customDayEnd
            ?? Calendar.autoupdatingCurrent.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 60 * 60)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label("Elevation", systemImage: "mountain.2.fill")
                    .font(.system(size: 14, weight: .bold, design: .rounded))

                Spacer(minLength: 8)

                Text("High \(elevationText(profile.maximumElevationMeters))")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Chart {
                ForEach(profile.segments) { segment in
                    ForEach(segment.points) { point in
                        LineMark(
                            x: .value("Time", point.timestamp),
                            y: .value("Elevation", point.elevationMeters)
                        )
                        .foregroundStyle(MovesPalette.routeTracking)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.linear)
                    }

                    if segment.points.count == 1, let point = segment.points.first {
                        PointMark(
                            x: .value("Time", point.timestamp),
                            y: .value("Elevation", point.elevationMeters)
                        )
                        .foregroundStyle(MovesPalette.routeTracking)
                    }
                }
            }
            .chartXScale(domain: dayStart...dayEnd)
            .chartYScale(domain: profile.yDomain)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 6)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(MovesPalette.rail)
                    AxisTick()
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                        .foregroundStyle(MovesPalette.rail)
                    AxisValueLabel {
                        if let meters = value.as(Double.self) {
                            Text(elevationText(meters))
                        }
                    }
                }
            }
            .frame(height: 150)
            .accessibilityLabel("24-hour elevation profile")
            .accessibilityValue(
                "Highest elevation \(elevationText(profile.maximumElevationMeters))"
            )
        }
    }

    private func elevationText(_ meters: Double) -> String {
        Measurement(value: meters, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }
}

enum TimelineTintKind: Equatable, Sendable {
    case place
    case move(TransportMode)
    case routeTracking
    case start

    var color: Color {
        switch self {
        case .place: return MovesPalette.place
        case .move(let mode): return MovesPalette.transport(mode)
        case .routeTracking: return MovesPalette.routeTracking
        case .start: return MovesPalette.start
        }
    }
}

struct TimelineRowPresentation: Identifiable, Equatable, Sendable {
    let id: String
    let clockText: String
    let titleText: String
    let subtitleText: String
    let tertiaryText: String?
    let iconName: String
    let iconTintKind: TimelineTintKind
    let showsHealthSourceBadge: Bool
    /// Short zone name under the time, when it differs from the previous row or the device.
    let zoneText: String?

    var iconTint: Color { iconTintKind.color }

    init(
        entry: TimelineEntry,
        moveSources: TimelineMoveSourceFlags = [],
        zones: (start: TimeZone, end: TimeZone) = (.current, .current),
        zoneText: String? = nil,
        deviceZone: TimeZone = .current
    ) {
        id = entry.id
        self.zoneText = zoneText
        func timeString(from date: Date) -> String { TimelineTimeZones.time(date, in: zones.start) }

        switch entry {
        case .place(let place):
            clockText = timeString(from: place.arrivalDate)
            titleText = place.displayTitle
            if let departure = place.departureDate {
                let duration = DurationFormatter.text(for: departure.timeIntervalSince(place.arrivalDate))
                subtitleText = place.hasApproximateDuration ? "Approximate stay · \(duration)" : "Stayed \(duration)"
            } else {
                subtitleText = "In progress"
            }
            tertiaryText = nil
            iconName = "mappin.circle.fill"
            iconTintKind = .place
            showsHealthSourceBadge = false

        case .move(let segment):
            let timelineStartDate = segment.timelineStartDate
            clockText = timeString(from: timelineStartDate)
            let start = segment.startEndpointTitle
            let end = segment.endEndpointTitle
            titleText = segment.isMotionOnly ? "\(segment.transportMode.title), location unknown" : "\(start) to \(end)"

            let duration = DurationFormatter.text(for: segment.timelineDuration)
            let distance = Measurement(value: max(segment.distanceMeters, 0), unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .road))
            let modeTitle = segment.isTransportModeGuess == true && segment.transportMode != .unknown
                ? "\(segment.transportMode.title)?" : segment.transportMode.title
            var subtitleDetails = [modeTitle, duration]
            if !segment.isMotionOnly || segment.distanceMeters > 0 { subtitleDetails.append(distance) }
            if moveSources.contains(.healthWorkout) {
                subtitleDetails.append("Apple Health")
            }
            subtitleText = subtitleDetails.joined(separator: "   ")

            var tertiaryDetails: [String] = []
            if let localTimes = Self.localTimesText(for: segment, zones: zones, deviceZone: deviceZone) {
                tertiaryDetails.append(localTimes)
            }
            if let stepCount = segment.stepCount, stepCount > 0 {
                tertiaryDetails.append("\(stepCount.formatted(.number)) steps")
            }
            if segment.isMotionOnly { tertiaryDetails.append(String(localized: "From motion data, no GPS route")) }
            if DurationFormatter.showsNonzeroMinutes(for: segment.timelineDuration),
               !segment.isMotionOnly || segment.distanceMeters > 0 {
                let kilometersPerHour = max(segment.distanceMeters, 0) / segment.timelineDuration * 3.6
                tertiaryDetails.append(MovesMeasurementFormatter.speed(kilometersPerHour: kilometersPerHour))
            }
            tertiaryText = tertiaryDetails.isEmpty ? nil : tertiaryDetails.joined(separator: "   ")
            iconName = segment.transportMode.symbolName
            showsHealthSourceBadge = moveSources.contains(.healthWorkout)
            iconTintKind = .move(segment.transportMode)

        case .liveRoute(let snapshot):
            clockText = timeString(from: snapshot.latestDate)
            titleText = "Live route tracking"
            let duration = DurationFormatter.text(for: snapshot.duration)
            let distance = Measurement(value: max(snapshot.distanceMeters, 0), unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .road))
            subtitleText = snapshot.sampleCount == 0
                ? "Waiting for the first live GPS fix"
                : "\(snapshot.sampleCount) live fixes   \(duration)   \(distance)"
            tertiaryText = snapshot.sampleCount == 0
                ? "Tracking will start as soon as GPS provides the first fix."
                : "Last update \(snapshot.latestDate.formatted(date: .omitted, time: .shortened))"
            iconName = "location.fill.viewfinder"
            iconTintKind = .routeTracking
            showsHealthSourceBadge = false

        case .start(let place, let timestamp):
            clockText = timeString(from: timestamp)
            titleText = "Start at \(place.displayTitle)"
            subtitleText = "Carried over from previous day"
            tertiaryText = nil
            iconName = "sunrise.fill"
            iconTintKind = .start
            showsHealthSourceBadge = false

        case .rawFix(let location):
            clockText = timeString(from: location.timestamp)
            titleText = "OS location fix"
            let accuracy = location.horizontalAccuracy.isFinite && location.horizontalAccuracy >= 0
                ? "±\(Int(location.horizontalAccuracy.rounded())) m"
                : "accuracy unavailable"
            subtitleText = "\(location.source.displayName)   \(TimelineTimeZones.time(location.timestamp, in: zones.start, seconds: true))   \(accuracy)"
            tertiaryText = Self.coordinateString(latitude: location.latitude, longitude: location.longitude)
            iconName = "location.circle.fill"
            iconTintKind = location.source.isRouteTrack ? .routeTracking : .start
            showsHealthSourceBadge = false

        case .sample(let location, let sampleCount, let resolvedName):
            clockText = timeString(from: location.timestamp)
            if location.source == .timelineOpen {
                titleText = "Last observed location"
            } else if let resolvedName,
               !resolvedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                titleText = resolvedName
            } else {
                titleText = Self.coordinateString(latitude: location.latitude, longitude: location.longitude)
            }
            subtitleText = location.source == .timelineOpen
                ? "Provisional · \(location.source.displayName)"
                : "In progress · \(location.source.displayName)"
            tertiaryText = sampleCount == 1
                ? "1 location sample captured"
                : "\(sampleCount) location samples captured"
            iconName = "mappin.circle.fill"
            iconTintKind = .place
            showsHealthSourceBadge = false
        }
    }

    /// Departure and arrival, each on its own local clock. Shown for flights
    /// and for any leg that changes zone.
    static func localTimesText(
        for segment: TimelineMoveSnapshot,
        zones: (start: TimeZone, end: TimeZone),
        deviceZone: TimeZone
    ) -> String? {
        let departure = segment.timelineStartDate
        let arrival = segment.endDate
        let crossesZones = TimelineTimeZones.differs(zones.start, zones.end, at: arrival)
        guard crossesZones || segment.transportMode == .plane else { return nil }
        func text(_ date: Date, _ zone: TimeZone) -> String {
            let time = TimelineTimeZones.time(date, in: zone)
            guard crossesZones || TimelineTimeZones.differs(zone, deviceZone, at: date) else { return time }
            return "\(time) \(TimelineTimeZones.label(zone, at: date))"
        }
        var result = "\(text(departure, zones.start)) → \(text(arrival, zones.end))"
        let departureDay = TimelineDayProjection.dayKey(for: departure, in: zones.start)
        let arrivalDay = TimelineDayProjection.dayKey(for: arrival, in: zones.end)
        if let utc = TimeZone(identifier: "GMT"),
           let from = TimelineDayProjection.midnight(dayKey: departureDay, in: utc),
           let to = TimelineDayProjection.midnight(dayKey: arrivalDay, in: utc) {
            let days = Int((to.timeIntervalSince(from) / 86_400).rounded())
            if days != 0 { result += days > 0 ? " (+\(days))" : " (−\(-days))" }
        }
        return result
    }

    private static func coordinateString(latitude: Double, longitude: Double) -> String {
        let latitudeText = String(format: "%.5f", latitude)
        let longitudeText = String(format: "%.5f", longitude)
        return "\(latitudeText), \(longitudeText)"
    }
}

enum TimelineRowTimeZones {
    static func apply(
        to rows: [TimelineEntryRow], device: TimeZone = .current, fixed: TimeZone? = TimelineDisplayZone.fixed
    ) -> [TimelineEntryRow] {
        self.rows(for: rows.map { row in
            var sources: TimelineMoveSourceFlags = []
            if row.presentation.showsHealthSourceBadge { sources.insert(.healthWorkout) }
            return (row.entry, sources)
        }, device: device, fixed: fixed)
    }

    /// Builds each row once with the clock of its place or leg.
    static func rows(
        for entries: [(TimelineEntry, TimelineMoveSourceFlags)],
        device: TimeZone = .current,
        fixed: TimeZone? = TimelineDisplayZone.fixed
    ) -> [TimelineEntryRow] {
        let known = entries.map { entry, _ -> (start: TimeZone?, end: TimeZone?) in
            if let fixed { return (fixed, fixed) }
            switch entry {
            case .place(let place), .start(let place, _):
                let zone = TimelineTimeZones.zone(place.timeZoneIdentifier)
                return (zone, zone)
            case .move(let move):
                return (TimelineTimeZones.zone(move.startPlace?.timeZoneIdentifier),
                        TimelineTimeZones.zone(move.endPlace?.timeZoneIdentifier))
            case .liveRoute:
                return (device, device)
            case .sample, .rawFix:
                return (nil, nil)
            }
        }
        let zones = TimelineTimeZones.fill(known, device: device)
        var previous: TimeZone?
        return entries.indices.map { index in
            let (entry, sources) = entries[index]
            let zone = zones[index]
            let date = entry.startDate
            let marked = TimelineTimeZones.differs(zone.start, device, at: date)
                || previous.map { TimelineTimeZones.differs($0, zone.start, at: date) } == true
            previous = zone.end
            return TimelineEntryRow(entry: entry, presentation: TimelineRowPresentation(
                entry: entry, moveSources: sources, zones: zone,
                zoneText: marked ? TimelineTimeZones.label(zone.start, at: date) : nil, deviceZone: device
            ))
        }
    }
}

struct TimelineEntryRow: Identifiable, Sendable {
    let entry: TimelineEntry
    let presentation: TimelineRowPresentation

    init(entry: TimelineEntry, presentation: TimelineRowPresentation? = nil) {
        self.entry = entry
        self.presentation = presentation ?? TimelineRowPresentation(entry: entry)
    }

    var id: String { presentation.id }
}

enum TimelineEntry: Identifiable, Sendable {
    case place(TimelinePlaceSnapshot)
    case move(TimelineMoveSnapshot)
    case liveRoute(LiveRouteTrackingSnapshot)
    case start(place: TimelinePlaceSnapshot, timestamp: Date)
    case sample(location: TimelineSampleSnapshot, sampleCount: Int, resolvedName: String?)
    case rawFix(TimelineSampleSnapshot)

    var isDeletable: Bool {
        switch self {
        case .move(let move): move.isMotionOnlyEpisode != true
        case .place, .sample, .rawFix: true
        case .liveRoute, .start: false
        }
    }

    var id: String {
        switch self {
        case .place(let place):
            return "place-\(place.id.uuidString)"
        case .move(let segment):
            return "move-\(segment.id.uuidString)"
        case .liveRoute(let snapshot):
            return "live-\(snapshot.id)"
        case .start(let place, let timestamp):
            return "start-\(place.id.uuidString)-\(timestamp.timeIntervalSince1970)"
        case .sample(let location, _, _):
            return "sample-\(location.deviceIdentifier)-\(location.id)"
        case .rawFix(let location):
            return "raw-fix-\(location.deviceIdentifier)-\(location.id)"
        }
    }

    var mapSelection: TimelineMapSelection {
        switch self {
        case .place(let place):
            return .place(place.id)
        case .move(let segment):
            return .move(segment.id)
        case .liveRoute(let snapshot):
            return .liveRoute(snapshot.id)
        case .start(let place, _):
            return .place(place.id)
        case .sample(let location, _, _), .rawFix(let location):
            return .sample(TimelineMapRawFixPresentation.selectionKey(for: location))
        }
    }

    var startDate: Date {
        switch self {
        case .place(let place):
            return place.arrivalDate
        case .move(let segment):
            return segment.timelineStartDate
        case .liveRoute(let snapshot):
            return snapshot.latestDate
        case .start(_, let timestamp):
            return timestamp
        case .sample(let location, _, _), .rawFix(let location):
            return location.timestamp
        }
    }

    var clockText: String {
        switch self {
        case .place(let place):
            return Self.timeString(from: place.arrivalDate)
        case .move(let segment):
            return Self.timeString(from: segment.timelineStartDate)
        case .liveRoute(let snapshot):
            return Self.timeString(from: snapshot.latestDate)
        case .start(_, let timestamp):
            return Self.timeString(from: timestamp)
        case .sample(let location, _, _), .rawFix(let location):
            return Self.timeString(from: location.timestamp)
        }
    }

    var iconName: String {
        switch self {
        case .place:
            return "mappin.circle.fill"
        case .move(let segment):
            return segment.transportMode.symbolName
        case .liveRoute:
            return "location.fill.viewfinder"
        case .start:
            return "sunrise.fill"
        case .sample:
            return "mappin.circle.fill"
        case .rawFix:
            return "location.circle.fill"
        }
    }

    var iconTint: Color {
        switch self {
        case .place:
            return MovesPalette.place
        case .move(let segment):
            return MovesPalette.transport(segment.transportMode)
        case .liveRoute:
            return MovesPalette.routeTracking
        case .start:
            return MovesPalette.start
        case .sample:
            return MovesPalette.place
        case .rawFix(let location):
            return location.source.isRouteTrack ? MovesPalette.routeTracking : MovesPalette.start
        }
    }

    var showsHealthSourceBadge: Bool {
        switch self {
        case .move(let segment):
            return segment.usesHealthWorkoutRoute
        default:
            return false
        }
    }

    var titleText: String {
        switch self {
        case .start(let place, _):
            return "Start at \(place.displayTitle)"
        case .place(let place):
            return place.displayTitle
        case .move(let segment):
            if segment.isMotionOnly { return "\(segment.transportMode.title), location unknown" }
            let start = segment.startEndpointTitle
            let end = segment.endEndpointTitle
            return "\(start) to \(end)"
        case .liveRoute:
            return "Live route tracking"
        case .rawFix:
            return "OS location fix"
        case .sample(let location, _, let resolvedName):
            if let resolvedName,
               !resolvedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return resolvedName
            }
            return Self.coordinateString(
                latitude: location.latitude,
                longitude: location.longitude
            )
        }
    }

    var subtitleText: String {
        switch self {
        case .start:
            return "Carried over from previous day"

        case .place(let place):
            guard let departure = place.departureDate else {
                return "In progress"
            }
            let duration = DurationFormatter.text(for: departure.timeIntervalSince(place.arrivalDate))
            return place.hasApproximateDuration ? "Approximate stay · \(duration)" : "Stayed \(duration)"

        case .move(let segment):
            let duration = DurationFormatter.text(for: segment.timelineDuration)
            let distance = Measurement(value: max(segment.distanceMeters, 0), unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .road))
            var details = [segment.transportMode.title, duration]
            if !segment.isMotionOnly || segment.distanceMeters > 0 { details.append(distance) }
            if segment.usesHealthWorkoutRoute {
                details.append("Apple Health")
            }
            return details.joined(separator: "   ")
        case .liveRoute(let snapshot):
            let duration = DurationFormatter.text(for: snapshot.duration)
            let distance = Measurement(value: max(snapshot.distanceMeters, 0), unit: UnitLength.meters)
                .formatted(.measurement(width: .abbreviated, usage: .road))

            if snapshot.sampleCount == 0 {
                return "Waiting for the first live GPS fix"
            }

            return "\(snapshot.sampleCount) live fixes   \(duration)   \(distance)"
        case .sample:
            return "In progress"
        case .rawFix(let location):
            let accuracy = location.horizontalAccuracy.isFinite && location.horizontalAccuracy >= 0
                ? "±\(Int(location.horizontalAccuracy.rounded())) m"
                : "accuracy unavailable"
            return "\(location.source.displayName)   \(location.timestamp.formatted(date: .omitted, time: .standard))   \(accuracy)"
        }
    }

    var tertiaryText: String? {
        switch self {
        case .move(let segment):
            var details: [String] = []

            if let stepCount = segment.stepCount, stepCount > 0 {
                details.append("\(stepCount.formatted(.number)) steps")
            }
            if segment.isMotionOnly { details.append(String(localized: "From motion data, no GPS route")) }

            if let averageSpeed = Self.averageSpeedText(for: segment) {
                details.append(averageSpeed)
            }

            return details.isEmpty ? nil : details.joined(separator: "   ")
        case .liveRoute(let snapshot):
            if snapshot.sampleCount == 0 {
                return "Tracking will start as soon as GPS provides the first fix."
            }
            return "Last update \(snapshot.latestDate.formatted(date: .omitted, time: .shortened))"
        case .rawFix(let location):
            return Self.coordinateString(latitude: location.latitude, longitude: location.longitude)
        case .sample(_, let sampleCount, _):
            if sampleCount == 1 {
                return "1 location sample captured"
            }
            return "\(sampleCount) location samples captured"
        default:
            return nil
        }
    }

    private static func averageSpeedText(for segment: TimelineMoveSnapshot) -> String? {
        guard DurationFormatter.showsNonzeroMinutes(for: segment.timelineDuration),
              !segment.isMotionOnly || segment.distanceMeters > 0 else {
            return nil
        }

        let kilometersPerHour = max(segment.distanceMeters, 0) / segment.timelineDuration * 3.6
        return MovesMeasurementFormatter.speed(kilometersPerHour: kilometersPerHour)
    }

    private static func timeString(from date: Date) -> String {
        date.formatted(.dateTime.hour().minute())
    }

    private static func coordinateString(latitude: Double, longitude: Double) -> String {
        let latitudeText = String(format: "%.5f", latitude)
        let longitudeText = String(format: "%.5f", longitude)
        return "\(latitudeText), \(longitudeText)"
    }
}

struct PlaceMarker: Identifiable, Sendable {
    let id: UUID
    let title: String
    let coordinate: CLLocationCoordinate2D
}

#if canImport(UIKit)
@MainActor
final class TimelineScreenshotServiceCoordinator: NSObject, ObservableObject, UIScreenshotServiceDelegate {
    private var currentDayTimeline: DayTimeline?
    private weak var attachedScene: UIWindowScene?
    private weak var attachedScreenshotService: UIScreenshotService?

    func update(dayTimeline: DayTimeline?) {
        currentDayTimeline = dayTimeline
    }

    func attach(to scene: UIWindowScene) {
        guard let screenshotService = scene.screenshotService else { return }

        if attachedScreenshotService !== screenshotService {
            attachedScreenshotService?.delegate = nil
            attachedScreenshotService = screenshotService
        }

        attachedScene = scene
        screenshotService.delegate = self
    }

    func detach() {
        attachedScreenshotService?.delegate = nil
        attachedScreenshotService = nil
        attachedScene = nil
        currentDayTimeline = nil
    }

    func screenshotService(
        _ screenshotService: UIScreenshotService,
        generatePDFRepresentationWithCompletion completionHandler: @escaping (Data?, Int, CGRect) -> Void
    ) {
        guard let dayTimeline = currentDayTimeline else {
            completionHandler(nil, 0, .zero)
            return
        }

        let windowScene = screenshotService.windowScene ?? attachedScene
        Task { @MainActor in
            guard let result = await TimelineScreenshotPDFRenderer.render(
                dayTimeline: dayTimeline,
                windowScene: windowScene
            ) else {
                completionHandler(nil, 0, .zero)
                return
            }
            completionHandler(result.data, result.currentPageIndex, result.visibleRect)
        }
    }
}

struct TimelineScreenshotServiceHost: UIViewRepresentable {
    let coordinator: TimelineScreenshotServiceCoordinator
    let dayTimeline: DayTimeline?

    func makeUIView(context: Context) -> TimelineScreenshotServiceSceneView {
        let view = TimelineScreenshotServiceSceneView()
        view.coordinator = coordinator
        view.update(dayTimeline: dayTimeline)
        return view
    }

    func updateUIView(_ uiView: TimelineScreenshotServiceSceneView, context: Context) {
        uiView.coordinator = coordinator
        uiView.update(dayTimeline: dayTimeline)
    }

    static func dismantleUIView(_ uiView: TimelineScreenshotServiceSceneView, coordinator: ()) {
        uiView.coordinator?.detach()
    }
}

final class TimelineScreenshotServiceSceneView: UIView {
    weak var coordinator: TimelineScreenshotServiceCoordinator?
    private var currentDayTimeline: DayTimeline?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachIfPossible()
    }

    func update(dayTimeline: DayTimeline?) {
        currentDayTimeline = dayTimeline
        coordinator?.update(dayTimeline: dayTimeline)
        attachIfPossible()
    }

    private func attachIfPossible() {
        guard let scene = window?.windowScene else { return }
        coordinator?.update(dayTimeline: currentDayTimeline)
        coordinator?.attach(to: scene)
    }
}

private struct TimelineScreenshotPDFSnapshot {
    let dayStart: Date
    let entries: [TimelineEntryRow]
    let sampleCount: Int
}

private struct TimelineScreenshotPDFDocument: View {
    let snapshot: TimelineScreenshotPDFSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Moves Timeline")
                    .font(.system(size: 24, weight: .bold, design: .rounded))

                Text(snapshot.dayStart, format: .dateTime.weekday(.wide).day().month(.wide).year())
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Divider()

            if snapshot.entries.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No segments for this day yet.")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                    if snapshot.sampleCount > 0 {
                        Text("\(snapshot.sampleCount) location sample\(snapshot.sampleCount == 1 ? "" : "s") captured.")
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(snapshot.entries.indices, id: \.self) { index in
                        let row = snapshot.entries[index]
                        StorylineRow(
                            presentation: row.presentation,
                            isFirst: index == 0,
                            isLast: index == snapshot.entries.count - 1
                        )
                        .fixedSize(horizontal: false, vertical: true)

                        if index < snapshot.entries.count - 1 {
                            Divider()
                                .padding(.leading, 82)
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .systemBackground))
        .environment(\.colorScheme, .light)
    }
}

@MainActor
private enum TimelineScreenshotPDFRenderer {
    struct Result {
        let data: Data?
        let currentPageIndex: Int
        let visibleRect: CGRect
    }

    static func render(dayTimeline: DayTimeline, windowScene: UIWindowScene?) async -> Result? {
        guard let snapshot = try? await makeSnapshot(for: dayTimeline) else { return nil }
        let windowSize = windowScene?.windows.first(where: { $0.isKeyWindow })?.bounds.size
            ?? windowScene?.windows.first?.bounds.size
            ?? CGSize(width: 390, height: 844)
        let pageWidth = max(windowSize.width, 320)
        let pageHeight = max(windowSize.height, 480)
        let pageRect = CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)

        let hostingController = UIHostingController(
            rootView: TimelineScreenshotPDFDocument(snapshot: snapshot)
        )
        hostingController.view.frame = CGRect(x: 0, y: 0, width: pageWidth, height: 1)
        hostingController.view.backgroundColor = .systemBackground
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()

        let fittingSize = hostingController.sizeThatFits(
            in: CGSize(width: pageWidth, height: .greatestFiniteMagnitude)
        )
        let contentHeight = max(fittingSize.height, pageHeight)
        hostingController.view.frame = CGRect(
            x: 0,
            y: 0,
            width: pageWidth,
            height: contentHeight
        )
        hostingController.view.setNeedsLayout()
        hostingController.view.layoutIfNeeded()

        let pageCount = max(Int(ceil(contentHeight / pageHeight)), 1)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let data = renderer.pdfData { context in
            for pageIndex in 0..<pageCount {
                context.beginPage()
                context.cgContext.saveGState()
                context.cgContext.translateBy(x: 0, y: -CGFloat(pageIndex) * pageHeight)
                hostingController.view.layer.render(in: context.cgContext)
                context.cgContext.restoreGState()
            }
        }

        return Result(
            data: data,
            currentPageIndex: 0,
            visibleRect: CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight)
        )
    }

    private static func makeSnapshot(for dayTimeline: DayTimeline) async throws -> TimelineScreenshotPDFSnapshot {
        guard let modelContainer = dayTimeline.modelContext?.container else {
            throw CancellationError()
        }
        let worker = await makeBackgroundWorker {
            TimelineDayPresentationWorker(modelContainer: modelContainer)
        }
        let valueSnapshot = try await inBackground { [dayStart = dayTimeline.dayStart, dayKey = dayTimeline.dayKey] in
            try await worker.snapshot(dayStart: dayStart, dayKey: dayKey, loadAll: true)
        }
        let source = DayPresentationValueSource(valueSnapshot)
        let dayPlaceIDs = Set(source.visiblePlaces.map(\.id))
        let incomingPlaceIDs = Set(source.visibleMoves.compactMap { $0.endPlace?.id })
        let outgoingPlaceIDs = Set(source.visibleMoves.compactMap { $0.startPlace?.id })
        let places = source.visiblePlaces
            .filter { place in
                let hasExplicitLabel = !(place.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                let isShortTransitStop = place.departureDate.map {
                    incomingPlaceIDs.contains(place.id)
                        && outgoingPlaceIDs.contains(place.id)
                        && $0.timeIntervalSince(place.arrivalDate) < 5 * 60
                } ?? false
                return hasExplicitLabel || !isShortTransitStop
            }
            .map(TimelineEntry.place)
        let moves = source.visibleMoves.map(TimelineEntry.move)
        var entries = (places + moves).sorted { $0.startDate < $1.startDate }

        if let firstMove = source.visibleMoves.min(by: { $0.timelineStartDate < $1.timelineStartDate }),
           let startPlace = firstMove.startPlace,
           !dayPlaceIDs.contains(startPlace.id) {
            let startEntry = TimelineEntry.start(
                place: startPlace,
                timestamp: firstMove.timelineStartDate.addingTimeInterval(-1)
            )
            let firstMoveIndex = entries.firstIndex { entry in
                if case .move(let move) = entry { return move.id == firstMove.id }
                return false
            }
            entries.insert(startEntry, at: firstMoveIndex ?? 0)
        }

        if entries.isEmpty, let latestSample = source.visibleSamples.max(by: { $0.timestamp < $1.timestamp }) {
            entries.append(
                .sample(
                    location: latestSample,
                    sampleCount: source.totalSampleCount,
                    resolvedName: nil
                )
            )
        } else if entries.isEmpty, let carriedOverPlace = source.carriedOverPlace {
            entries.append(.start(place: carriedOverPlace, timestamp: source.window?.start ?? dayTimeline.dayStart))
        }

        let rows = entries.map { entry in
            let sources: TimelineMoveSourceFlags
            if case .move(let move) = entry {
                sources = source.sourcesByMoveID[move.id] ?? []
            } else {
                sources = []
            }
            return TimelineEntryRow(
                entry: entry,
                presentation: TimelineRowPresentation(entry: entry, moveSources: sources)
            )
        }

        return TimelineScreenshotPDFSnapshot(
            dayStart: dayTimeline.displayDate,
            entries: TimelineRowTimeZones.apply(to: rows),
            sampleCount: source.totalSampleCount
        )
    }

}
#endif
