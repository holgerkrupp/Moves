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
    @EnvironmentObject private var captureManager: MovesLocationCaptureManager
    let dayTimeline: DayTimeline
    let isActive: Bool
    @Binding var mapSelection: TimelineMapSelection?

    var body: some View {
        Group {
            if isActive {
                DayTimelinePageContent(
                    dayTimeline: dayTimeline,
                    isActive: isActive,
                    mapSelection: $mapSelection
                )
            } else {
                inactiveState
            }
        }
    }

    private var inactiveState: some View {
        Color.clear
            .frame(maxWidth: .infinity, minHeight: 420)
    }
}

struct DayTimelinePageContent: View {
    @Query(sort: \KnownLocation.name) private var regularPlaceModels: [KnownLocation]
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var undoController: AppUndoController
    @EnvironmentObject private var captureManager: MovesLocationCaptureManager
    let dayTimeline: DayTimeline
    let isActive: Bool
    private static let transientStopMaximumDuration: TimeInterval = 5 * 60
    private static let provisionalPlaceNameResolver = CLGeocoderPlaceNameResolver()

    @AppStorage(TrackingRouteDisplayMode.storageKey) private var routeDisplayMode: TrackingRouteDisplayMode = .reconstructed
    @AppStorage(TimelineDisplayZone.storageKey) private var displayTimeZoneIdentifier = ""
    @State private var provisionalSampleResolvedTitle: String?
    @State private var provisionalSampleResolvedKey: String?
    @State private var presentationCache: DayTimelinePresentationCache
    @State private var presentationGeneration = 0
    @State private var isLoadingPresentation = true
    @State private var isShowingCachedPresentation = false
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

    init(
        dayTimeline: DayTimeline,
        isActive: Bool,
        mapSelection: Binding<TimelineMapSelection?> = .constant(nil)
    ) {
        self.dayTimeline = dayTimeline
        self.isActive = isActive
        _mapSelection = mapSelection
        // Do not fault SwiftData relationships while SwiftUI constructs a page. A nearby
        // cache hit is still displayed immediately; misses are loaded by the task below.
        let rawMode = UserDefaults.standard.string(forKey: TrackingRouteDisplayMode.storageKey) == TrackingRouteDisplayMode.rawOSLocationFixes.rawValue
        let initialCache = DayTimelinePresentationCacheStore.value(for: dayTimeline.dayKey, rawMode: rawMode)
            ?? TimelinePresentationDiskStore.load(
                dayKey: dayTimeline.dayKey,
                dayStart: dayTimeline.dayStart,
                rawMode: rawMode
            )?.timeline
            ?? Self.initialPresentationCache()
        _presentationCache = State(initialValue: initialCache)
    }

    private var liveRouteSnapshot: LiveRouteTrackingSnapshot? {
        guard !isLoadingPresentation else { return nil }
        return liveRouteTrackingSnapshot(for: dayTimeline, captureManager: captureManager)
    }

    private var defersAuxiliaryPresentationUntilRowsPublish: Bool {
        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        return dayTimeline.dayKey == todayKey && isLoadingPresentation
    }

    private var timelineRows: [TimelineEntryRow] {
        var rows = presentationCache.timelineRows

        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        let latestRepresentedDate = rows.map { $0.entry.startDate }.max()
        if dayTimeline.dayKey == todayKey,
           routeDisplayMode != .rawOSLocationFixes,
           let latestSample = presentationCache.latestSample,
           latestRepresentedDate.map({ latestSample.timestamp > $0 }) ?? true {
            let entry = TimelineEntry.sample(
                location: latestSample,
                sampleCount: presentationCache.sampleCount,
                resolvedName: provisionalSampleTitle(for: latestSample)
            )
            rows.append(TimelineEntryRow(entry: entry))
        }

        if let liveRouteSnapshot {
            let entry = TimelineEntry.liveRoute(liveRouteSnapshot)
            rows.append(TimelineEntryRow(entry: entry))
        }

        return TimelineRowTimeZones.apply(to: rows)
    }

    private var presentationRefreshKey: String {
        "\(dayTimeline.dayKey)|\(presentationGeneration)"
    }

    private static func makePresentationCache(
        for dayTimeline: DayTimeline,
        source: DayPresentationValueSource,
        mode: TrackingRouteDisplayMode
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

        let timelineRows = entries.map { entry in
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

        return DayTimelinePresentationCache(
            timelineRows: timelineRows,
            transportSummaryMetrics: transportSummaryMetrics(for: source.visibleMoves),
            elevationProfile: DayElevationProfileBuilder.build(
                samples: source.visibleSamples.map {
                    DayElevationSample(timestamp: $0.timestamp, elevationMeters: $0.altitude)
                },
                dayStart: source.window?.start ?? dayTimeline.dayStart,
                dayEnd: source.window?.end
            ),
            latestSample: latestSample,
            sampleCount: source.totalSampleCount,
            omittedMoveCount: omittedMoveCount,
            hasImportedRouteData: source.hasImportedRouteData,
            window: source.window,
            travel: source.travel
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
                    landscapeContent
                } else {
                    portraitContent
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
        .task(id: "presentation|\(presentationRefreshKey)|\(routeDisplayMode.rawValue)") {
            guard !Task.isCancelled else { return }
            isLoadingPresentation = true
            presentationLoadError = nil
            defer {
                if !Task.isCancelled { isLoadingPresentation = false }
            }
            MovesStartupInstrumentation.event("selectedDayPresentationStart")
            let rawMode = routeDisplayMode == .rawOSLocationFixes
            if let cached = DayTimelinePresentationCacheStore.value(for: dayTimeline.dayKey, rawMode: rawMode) {
                presentationCache = cached
                importedDataStatus = cached.hasImportedRouteData
                isLoadingPresentation = false
                isShowingCachedPresentation = false
                MovesStartupInstrumentation.event("selectedDayPresentationEnd")
                markTimelineInteractiveIfNeeded()
            } else if let cached = TimelinePresentationDiskStore.load(
                dayKey: dayTimeline.dayKey,
                dayStart: dayTimeline.dayStart,
                rawMode: rawMode
            )?.timeline {
                presentationCache = cached
                importedDataStatus = cached.hasImportedRouteData
                isLoadingPresentation = false
                isShowingCachedPresentation = !hasShownFreshPresentation
                MovesStartupInstrumentation.event("selectedDayPresentationDiskCacheHit")
                markTimelineInteractiveIfNeeded()
            }

            let state = MovesStartupInstrumentation.signposter.beginInterval("selectedDayPresentationFetchAndBuild")
            let source: DayPresentationValueSource
            do {
                let snapshot = try await DayPresentationValueSourceCache.snapshot(
                    modelContainer: modelContext.container,
                    dayStart: dayTimeline.dayStart,
                    dayKey: dayTimeline.dayKey,
                    generation: presentationGeneration,
                    includeExactCounts: false,
                    includeRouteGeometry: false
                )
                guard !Task.isCancelled else { return }
                source = DayPresentationValueSource(snapshot)
            } catch {
                MovesStartupInstrumentation.signposter.endInterval("selectedDayPresentationFetchAndBuild", state)
                // A newer change superseded this load; its own refresh follows.
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                importedDataStatus = false
                presentationLoadError = error.localizedDescription
                MovesStartupInstrumentation.event("selectedDayPresentationFailed")
                return
            }
            importedDataStatus = source.hasImportedRouteData
            let cache = Self.makePresentationCache(for: dayTimeline, source: source, mode: routeDisplayMode)
            MovesStartupInstrumentation.signposter.endInterval("selectedDayPresentationFetchAndBuild", state)
            guard !Task.isCancelled else { return }
            presentationCache = cache
            // Publish the complete model-free row result before exact counts and route
            // geometry. Reuse the existing in-memory cache; SwiftData remains the only
            // persistence authority for timeline content.
            DayTimelinePresentationCacheStore.store(cache, for: dayTimeline.dayKey, rawMode: rawMode)
            TimelinePresentationDiskStore.save(
                timeline: cache,
                map: nil,
                dayKey: dayTimeline.dayKey,
                dayStart: dayTimeline.dayStart,
                rawMode: rawMode
            )
            isLoadingPresentation = false
            isShowingCachedPresentation = false
            hasShownFreshPresentation = true
            MovesStartupInstrumentation.event("selectedDayPresentationEnd")
            markTimelineInteractiveIfNeeded()

            // Publish row content before constructing route geometry. Keep this
            // follow-up in the same task so navigation cancels it with the page.
            do {
                let geometrySnapshot = try await DayPresentationValueSourceCache.snapshot(
                    modelContainer: modelContext.container,
                    dayStart: dayTimeline.dayStart,
                    dayKey: dayTimeline.dayKey,
                    generation: presentationGeneration,
                    includeExactCounts: false,
                    includeRouteGeometry: true
                )
                guard !Task.isCancelled else { return }
                let geometryCache = Self.makePresentationCache(
                    for: dayTimeline,
                    source: DayPresentationValueSource(geometrySnapshot),
                    mode: routeDisplayMode
                )
                guard !Task.isCancelled else { return }
                DayTimelinePresentationCacheStore.store(geometryCache, for: dayTimeline.dayKey, rawMode: rawMode)
                TimelinePresentationDiskStore.save(
                    timeline: geometryCache,
                    map: nil,
                    dayKey: dayTimeline.dayKey,
                    dayStart: dayTimeline.dayStart,
                    rawMode: rawMode
                )
                presentationCache = geometryCache
            } catch {
                // The already-published rows remain usable if optional route
                // preparation fails or the worker is cancelled.
            }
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
            if await PlaceTimeZoneBackfill.fill(around: dayTimeline.dayStart, in: modelContext) {
                // Zones move day boundaries, so neighboring days reload too.
                TimelineMutationNotifier.didChange(dayKey: nil)
            }
        }
        .task {
            for await notification in TimelineNotificationCoalescer.events(named: .movesLocationSamplesDidChange) {
                guard !Task.isCancelled else { return }
                if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                    guard affectedDayKeys.contains(dayTimeline.dayKey) else { continue }
                    TimelinePresentationCacheInvalidator.invalidate(dayKey: dayTimeline.dayKey)
                } else {
                    TimelinePresentationCacheInvalidator.invalidateAll()
                }
                presentationGeneration &+= 1
            }
        }
        .task {
            for await _ in TimelineNotificationCoalescer.events(named: .movesImportedRouteDataDidChange) {
                guard !Task.isCancelled else { return }
                DayPresentationValueSourceCache.remove(dayKey: dayTimeline.dayKey)
                presentationGeneration &+= 1
            }
        }
        .task {
            // Changes from another device do not say which days they touched.
            for await _ in TimelineNotificationCoalescer.events(named: .movesCloudKitImportObserved) {
                guard !Task.isCancelled else { return }
                TimelinePresentationCacheInvalidator.invalidateAll()
                presentationGeneration &+= 1
            }
        }
        .task {
            for await notification in TimelineNotificationCoalescer.events(named: .movesVisitedPlaceDidChange) {
                guard !Task.isCancelled else { return }
                if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                    guard affectedDayKeys.contains(dayTimeline.dayKey) else { continue }
                    TimelinePresentationCacheInvalidator.invalidate(dayKey: dayTimeline.dayKey)
                } else {
                    TimelinePresentationCacheInvalidator.invalidateAll()
                }
                presentationGeneration &+= 1
            }
        }
        .task {
            for await notification in TimelineNotificationCoalescer.events(
                named: .movesMoveDataDidChange
            ) {
                guard !Task.isCancelled else { return }
                if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                    guard affectedDayKeys.contains(dayTimeline.dayKey) else { continue }
                    TimelinePresentationCacheInvalidator.invalidate(dayKey: dayTimeline.dayKey)
                } else {
                    TimelinePresentationCacheInvalidator.invalidateAll()
                }
                presentationGeneration &+= 1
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
            importedDataStatus = nil
            presentationCache = DayTimelinePresentationCacheStore.value(
                for: dayTimeline.dayKey,
                rawMode: routeDisplayMode == .rawOSLocationFixes
            ) ?? Self.initialPresentationCache()
            mapSelection = nil
        }
        .onChange(of: routeDisplayMode) { _, newMode in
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
                    isTimelineScrollActive: timelineScrollState.isScrolling
                )
            }

            importedDataReviewButton

            ScrollView {
                timelinePanel(usesSelection: true)
                elevationPanel
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onScrollPhaseChange { _, phase in
                timelineScrollState.isScrolling = phase.isScrolling
            }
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

    private var portraitContent: some View {
        ScrollView {
            VStack(spacing: 10) {
                if horizontalSizeClass != .compact,
                   !defersAuxiliaryPresentationUntilRowsPublish {
                    DayMapStrip(
                        dayTimeline: dayTimeline,
                        isActive: isActive,
                        selection: $mapSelection,
                        isTimelineScrollActive: timelineScrollState.isScrolling
                    )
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
        .onScrollPhaseChange { _, phase in
            timelineScrollState.isScrolling = phase.isScrolling
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollingHero(
            height: DayMapStrip.collapsedMapHeight,
            enabled: horizontalSizeClass == .compact
        ) {
            if !defersAuxiliaryPresentationUntilRowsPublish {
                DayMapStrip(
                    dayTimeline: dayTimeline,
                    isActive: isActive,
                    selection: $mapSelection,
                    fillsAvailableSpace: true,
                    usesHeroStyle: true,
                    fullScreenMapState: $isShowingFullScreenMap,
                    isTimelineScrollActive: timelineScrollState.isScrolling
                )
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .overlay(alignment: .top) {
            if horizontalSizeClass == .compact {
                TimelineScrollMapButtonOverlay(
                    scrollState: timelineScrollState,
                    isFullScreen: $isShowingFullScreenMap
                )
            }
        }
    }

    private var landscapeContent: some View {
        LandscapeSplitView {
            if !defersAuxiliaryPresentationUntilRowsPublish {
                DayMapStrip(
                    dayTimeline: dayTimeline,
                    isActive: isActive,
                    selection: $mapSelection,
                    fillsAvailableSpace: true,
                    isTimelineScrollActive: timelineScrollState.isScrolling
                )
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
            .onScrollPhaseChange { _, phase in
                timelineScrollState.isScrolling = phase.isScrolling
            }
            .scrollIndicators(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .top)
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
            } else if usesSelection {
                selectableTimelineList(rows: rows)
            } else {
                timelineList(rows: rows)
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
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
            } else if let presentationLoadError {
                Text("Couldn’t load this day’s timeline.")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                Text(presentationLoadError)
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button("Retry") {
                    self.presentationLoadError = nil
                    presentationGeneration &+= 1
                }
                .buttonStyle(.bordered)
            } else {
                Text("No segments for this day yet.")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))

                if presentationCache.sampleCount > 0 {
                    Text("\(presentationCache.sampleCount) location sample\(presentationCache.sampleCount == 1 ? "" : "s") captured. Waiting for the next visit or move.")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Grant location access above to start recording visits and movement.")
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface()
    }

    private func timelineList(rows: [TimelineEntryRow]) -> some View {
        let lastIndex = rows.count - 1
        return LazyVStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                timelineRow(
                    for: row,
                    isFirst: index == 0,
                    isLast: index == lastIndex
                )
                .timelineDeletionSwipeAction(entry: row.entry) { pendingDeletionEntry = row.entry }
                .timelineContextMenu(entry: row.entry) { pendingDeletionEntry = row.entry }

                timelineGuessBar(for: row.entry)

                if index < lastIndex {
                    Divider()
                        .padding(.leading, 82)
                }
            }
        }
    }

    private func selectableTimelineList(rows: [TimelineEntryRow]) -> some View {
        let lastIndex = rows.count - 1
        return LazyVStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                let row = rows[index]
                HStack(spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            mapSelection = row.entry.mapSelection
                        }
                    } label: {
                        StorylineRow(
                            presentation: row.presentation,
                            isFirst: index == 0,
                            isLast: index == lastIndex,
                            pointOfInterestQuery: pointOfInterestQuery(for: row.entry)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    timelineDetailLink(for: row)
                }
                .timelineDeletionSwipeAction(entry: row.entry) { pendingDeletionEntry = row.entry }
                .timelineContextMenu(entry: row.entry) { pendingDeletionEntry = row.entry }
                .background {
                    if mapSelection == row.entry.mapSelection {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(row.presentation.iconTint.opacity(0.15))
                            .padding(.horizontal, 3)
                            .padding(.vertical, 2)
                    }
                }

                timelineGuessBar(for: row.entry)

                if index < lastIndex {
                    Divider()
                        .padding(.leading, 82)
                }
            }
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
private final class TimelineScrollOffsetState {
    var offset: CGFloat = 0
    var isScrolling = false
}

/// Observes only the scroll value used by the floating control. The parent page
/// and its timeline presentation never read `offset`, so scroll ticks are scoped
/// to this lightweight overlay.
private struct TimelineScrollMapButtonOverlay: View {
    let scrollState: TimelineScrollOffsetState
    @Binding var isFullScreen: Bool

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
        .animation(.easeOut(duration: 0.16), value: buttonOpacity <= 0.01)
    }
}

enum TimelineScrollOverlayPresentation {
    static func buttonOpacity(for scrollOffset: CGFloat) -> CGFloat {
        max(0, 1 - min(max(0, scrollOffset) / 28, 1))
    }
}

enum TimelineMapRawFixPresentation {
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

struct DayElevationPoint: Identifiable, Sendable, Equatable {
    let timestamp: Date
    let elevationMeters: Double

    var id: Date { timestamp }
}

struct DayElevationSegment: Identifiable, Sendable, Equatable {
    let points: [DayElevationPoint]

    var id: String {
        guard let first = points.first, let last = points.last else { return "empty" }
        return "\(first.timestamp.timeIntervalSince1970)-\(last.timestamp.timeIntervalSince1970)"
    }
}

struct DayElevationProfile: Sendable, Equatable {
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
enum TimelinePresentationEpochLedger {
    struct Token: Equatable, Sendable {
        fileprivate let global: UInt64
        fileprivate let day: UInt64
    }

    private static var global: UInt64 = 0
    private static var days: [String: UInt64] = [:]

    static func token(for dayKey: String) -> Token {
        Token(global: global, day: days[dayKey, default: 0])
    }

    static func isCurrent(_ token: Token, for dayKey: String) -> Bool {
        token == self.token(for: dayKey)
    }

    static func invalidate(dayKey: String) {
        days[dayKey, default: 0] &+= 1
    }

    static func invalidateAll() {
        global &+= 1
        days.removeAll(keepingCapacity: true)
    }
}

@MainActor
enum DayPresentationValueSourceCache {
    private struct InFlightSnapshot {
        let id: UUID
        let task: Task<TimelineDaySnapshot, Error>
    }

    private static var entries: [String: TimelineDaySnapshot] = [:]
    private static var inFlight: [String: InFlightSnapshot] = [:]
    private static var usageOrder: [String] = []
    private static let maximumEntryCount = 2

    static func snapshot(
        modelContainer: ModelContainer,
        dayStart: Date,
        dayKey: String,
        generation: Int,
        loadAll: Bool = false,
        includeExactCounts: Bool = true,
        includeRouteGeometry: Bool = true
    ) async throws -> TimelineDaySnapshot {
        let key = "\(dayKey)|\(generation)|\(loadAll ? "all" : "bounded")|counts:\(includeExactCounts)|geometry:\(includeRouteGeometry)"
        let requestEpoch = TimelinePresentationEpochLedger.token(for: dayKey)
        if let cached = entries[key] {
            MovesStartupInstrumentation.event("selectedDaySourceCacheHit")
            touch(key)
            return cached
        }
        let flight: InFlightSnapshot
        if let existing = inFlight[key] {
            MovesStartupInstrumentation.event("selectedDaySourceRequestJoined")
            flight = existing
        } else {
            MovesStartupInstrumentation.event("selectedDaySourceQueryStart")
            flight = InFlightSnapshot(
                id: UUID(),
                task: Task {
                    let worker = await makeBackgroundWorker {
                        TimelineDayPresentationWorker(modelContainer: modelContainer)
                    }
                    try Task.checkCancellation()
                    var snapshot = try await inBackground {
                        try await worker.snapshot(
                            dayStart: dayStart,
                            dayKey: dayKey,
                            loadAll: loadAll,
                            includeExactCounts: includeExactCounts,
                            includeRouteGeometry: includeRouteGeometry
                        )
                    }
                    try Task.checkCancellation()
                    snapshot.moves += await MotionOnlyWalks.moves(for: snapshot, dayKey: dayKey)
                    return snapshot
                }
            )
            inFlight[key] = flight
        }
        do {
            let result = try await flight.task.value
            guard TimelinePresentationEpochLedger.isCurrent(requestEpoch, for: dayKey) else {
                throw CancellationError()
            }

            // Several view tasks can share one snapshot request (the rows, map, and
            // route matcher do this for the selected day). The first waiter to resume
            // publishes the result and removes the in-flight entry. Later waiters must
            // be allowed to consume that same result instead of treating the missing
            // in-flight entry as a stale request.
            if let cached = entries[key] {
                touch(key)
                return cached
            }
            guard inFlight[key]?.id == flight.id else { throw CancellationError() }
            inFlight.removeValue(forKey: key)
            entries[key] = result
            touch(key)
            MovesStartupInstrumentation.event("selectedDaySourceQueryEnd")
            while usageOrder.count > maximumEntryCount {
                entries.removeValue(forKey: usageOrder.removeFirst())
            }
            return result
        } catch {
            if error is CancellationError {
                MovesStartupInstrumentation.event("selectedDaySourceQueryCancelled")
            }
            if inFlight[key]?.id == flight.id {
                inFlight.removeValue(forKey: key)
            }
            throw error
        }
    }

    static func remove(dayKey: String) {
        TimelinePresentationEpochLedger.invalidate(dayKey: dayKey)
        entries = entries.filter { !$0.key.hasPrefix("\(dayKey)|") }
        let staleFlightKeys = inFlight.keys.filter { $0.hasPrefix("\(dayKey)|") }
        for key in staleFlightKeys {
            inFlight.removeValue(forKey: key)?.task.cancel()
        }
        usageOrder.removeAll { $0.hasPrefix("\(dayKey)|") }
    }

    static func removeAll() {
        TimelinePresentationEpochLedger.invalidateAll()
        entries.removeAll(keepingCapacity: true)
        inFlight.values.forEach { $0.task.cancel() }
        inFlight.removeAll(keepingCapacity: true)
        usageOrder.removeAll(keepingCapacity: true)
    }

    private static func touch(_ key: String) {
        usageOrder.removeAll { $0 == key }
        usageOrder.append(key)
    }
}

@MainActor
enum TimelineNotificationCoalescer {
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

private struct DayPresentationSource {
    typealias MoveSources = TimelineMoveSourceFlags

    let resolution: MultiDeviceDayResolution
    let visiblePlaces: [VisitPlace]
    let visibleMoves: [MoveSegment]
    let visibleSamples: [LocationSample]
    let samplesByMoveID: [UUID: [LocationSample]]
    let sourcesByMoveID: [UUID: MoveSources]
    let importedMoveIDs: Set<UUID>
    let hasImportedRouteData: Bool
    let totalMoveCount: Int
    let totalSampleCount: Int
    let carriedOverPlace: VisitPlace?

    init(dayTimeline: DayTimeline, loadAll: Bool = false) {
        let loaded = Self.loadRecords(for: dayTimeline, loadAll: loadAll)
        let samples = loaded.samples
        let resolution = MultiDeviceTimelineResolver.resolve(samples: samples)
        let visibleSamples = samples.filter { resolution.includes($0.deviceIdentifier) }
        let visibleMoves = loaded.moves.filter { resolution.includes($0.deviceIdentifier) }
        let visiblePlaces = loaded.places.filter { resolution.includes($0.deviceIdentifier) }

        var samplesByMoveID: [UUID: [LocationSample]] = [:]
        var sourcesByMoveID: [UUID: MoveSources] = [:]
        var hasImportedRouteData = false

        for sample in visibleSamples {
            if sample.source == .fileRouteImport {
                hasImportedRouteData = true
            }
            guard let moveID = sample.moveSegment?.id else { continue }
            samplesByMoveID[moveID, default: []].append(sample)

            if sample.source.isRouteTrack {
                sourcesByMoveID[moveID, default: []].insert(.routeTracking)
            }
            switch sample.source {
            case .fileRouteImport:
                sourcesByMoveID[moveID, default: []].insert(.imported)
            case .healthWorkoutRoute:
                sourcesByMoveID[moveID, default: []].insert(.healthWorkout)
            default:
                break
            }
        }

        for (moveID, moveSamples) in samplesByMoveID {
            samplesByMoveID[moveID] = TimelinePresentationLimits.routeSamples(from: moveSamples)
        }

        for move in visibleMoves where move.usesImportedRoute {
            sourcesByMoveID[move.id, default: []].insert(.imported)
            hasImportedRouteData = true
        }

        self.resolution = resolution
        self.visiblePlaces = visiblePlaces
        self.visibleMoves = visibleMoves
        self.visibleSamples = visibleSamples
        self.samplesByMoveID = samplesByMoveID
        self.sourcesByMoveID = sourcesByMoveID
        self.importedMoveIDs = Set(
            sourcesByMoveID.compactMap { id, sources in
                sources.contains(.imported) ? id : nil
            }
        )
        self.hasImportedRouteData = hasImportedRouteData || loaded.hasImportedRouteData
        self.totalMoveCount = loaded.totalMoveCount
        self.totalSampleCount = loaded.totalSampleCount
        self.carriedOverPlace = loaded.carriedOverPlace
    }

    private struct LoadedRecords {
        let places: [VisitPlace]
        let moves: [MoveSegment]
        let samples: [LocationSample]
        let totalMoveCount: Int
        let totalSampleCount: Int
        let hasImportedRouteData: Bool
        let carriedOverPlace: VisitPlace?
    }

    private static func loadRecords(for dayTimeline: DayTimeline, loadAll: Bool) -> LoadedRecords {
        guard let context = dayTimeline.modelContext else {
            let allMoves = dayTimeline.moves
            let allPlaces = dayTimeline.places
            let allSamples = dayTimeline.samples
            let moves = loadAll
                ? allMoves.sorted { $0.endDate > $1.endDate }
                : Array(allMoves.sorted { $0.endDate > $1.endDate }.prefix(TimelinePresentationLimits.maxLoadedMoves))
            let places = loadAll
                ? allPlaces.sorted { $0.arrivalDate > $1.arrivalDate }
                : Array(allPlaces.sorted { $0.arrivalDate > $1.arrivalDate }.prefix(TimelinePresentationLimits.maxLoadedPlaces))
            let samples = loadAll
                ? allSamples.sorted { $0.timestamp > $1.timestamp }
                : Array(allSamples.sorted { $0.timestamp > $1.timestamp }.prefix(TimelinePresentationLimits.maxLoadedSamples))
            return LoadedRecords(
                places: places,
                moves: moves,
                samples: samples,
                totalMoveCount: allMoves.count,
                totalSampleCount: allSamples.count,
                hasImportedRouteData: samples.contains { $0.source == .fileRouteImport }
                    || moves.contains(where: { $0.importedRouteData != nil }),
                carriedOverPlace: nil
            )
        }

        let dayStart = dayTimeline.dayStart
        let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart)
            ?? dayStart.addingTimeInterval(24 * 60 * 60)
        let importedSource = LocationSampleSource.fileRouteImport.rawValue

        let movePredicate = #Predicate<MoveSegment> { move in
            move.startDate < dayEnd && move.endDate >= dayStart
        }
        let placePredicate = #Predicate<VisitPlace> { place in
            place.arrivalDate >= dayStart && place.arrivalDate < dayEnd
        }
        let samplePredicate = #Predicate<LocationSample> { sample in
            sample.timestamp >= dayStart && sample.timestamp < dayEnd
        }
        let importedSamplePredicate = #Predicate<LocationSample> { sample in
            sample.timestamp >= dayStart && sample.timestamp < dayEnd
                && sample.sourceRawValue == importedSource
        }

        do {
            MovesStartupInstrumentation.event("todayMoveFetch")
            var moveDescriptor = FetchDescriptor<MoveSegment>(
                predicate: movePredicate,
                sortBy: [SortDescriptor(\MoveSegment.endDate, order: .reverse)]
            )
            if !loadAll {
                moveDescriptor.fetchLimit = TimelinePresentationLimits.maxLoadedMoves + 1
            }

            var placeDescriptor = FetchDescriptor<VisitPlace>(
                predicate: placePredicate,
                sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .reverse)]
            )
            if !loadAll {
                placeDescriptor.fetchLimit = TimelinePresentationLimits.maxLoadedPlaces + 1
            }

            var sampleDescriptor = FetchDescriptor<LocationSample>(
                predicate: samplePredicate,
                sortBy: [SortDescriptor(\LocationSample.timestamp, order: .reverse)]
            )
            if !loadAll {
                sampleDescriptor.fetchLimit = TimelinePresentationLimits.maxLoadedSamples + 1
            }

            var importedDescriptor = FetchDescriptor<LocationSample>(predicate: importedSamplePredicate)
            importedDescriptor.fetchLimit = 1

            let fetchedMoves = try context.fetch(moveDescriptor)
            MovesStartupInstrumentation.event("todayPlaceFetch")
            let fetchedPlaces = try context.fetch(placeDescriptor)
            MovesStartupInstrumentation.event("todayLocationSampleFetch")
            let fetchedSamples = try context.fetch(sampleDescriptor)
            let moves = loadAll
                ? fetchedMoves
                : Array(fetchedMoves.prefix(TimelinePresentationLimits.maxLoadedMoves))
            let places = loadAll
                ? fetchedPlaces
                : Array(fetchedPlaces.prefix(TimelinePresentationLimits.maxLoadedPlaces))
            let samples = loadAll
                ? fetchedSamples
                : Array(fetchedSamples.prefix(TimelinePresentationLimits.maxLoadedSamples))
            let totalMoveCount = loadAll
                ? try context.fetchCount(FetchDescriptor(predicate: movePredicate))
                : fetchedMoves.count
            let totalSampleCount = loadAll
                ? try context.fetchCount(FetchDescriptor(predicate: samplePredicate))
                : fetchedSamples.count
            let hasImportedSamples = try !context.fetch(importedDescriptor).isEmpty
            let hasImportedRouteData = moves.contains { $0.importedRouteData != nil }
                || hasImportedSamples

            var carriedOverPlace: VisitPlace?
            if moves.isEmpty, places.isEmpty, totalSampleCount == 0 {
                var carriedDescriptor = FetchDescriptor<VisitPlace>(
                    predicate: #Predicate { place in
                        place.arrivalDate < dayStart
                    },
                    sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .reverse)]
                )
                carriedDescriptor.fetchLimit = 1
                carriedOverPlace = try context.fetch(carriedDescriptor).first
            }

            return LoadedRecords(
                places: places,
                moves: moves,
                samples: samples,
                totalMoveCount: totalMoveCount,
                totalSampleCount: totalSampleCount,
                hasImportedRouteData: hasImportedRouteData,
                carriedOverPlace: carriedOverPlace
            )
        } catch {
            // Never fault an unbounded relationship as an error fallback. A
            // subsequent bounded task can retry this page.
            return LoadedRecords(
                places: [],
                moves: [],
                samples: [],
                totalMoveCount: 0,
                totalSampleCount: 0,
                hasImportedRouteData: false,
                carriedOverPlace: nil
            )
        }
    }
}

@MainActor
private enum DayPresentationSourceCache {
    private static var entries: [String: DayPresentationSource] = [:]
    private static var keysInUseOrder: [String] = []
    /// This cache only coordinates the timeline and map tasks for the active day. The compact
    /// presentation caches below retain the reusable result without pinning every sample model.
    private static let maximumEntryCount = 2

    static func source(
        for dayTimeline: DayTimeline,
        generation: Int,
        loadAll: Bool = false
    ) -> DayPresentationSource {
        let key = "\(dayTimeline.dayKey)|\(generation)|\(loadAll ? "all" : "bounded")"
        if let entry = entries[key] {
            markRecentlyUsed(key)
            return entry
        }

        let source = DayPresentationSource(dayTimeline: dayTimeline, loadAll: loadAll)
        entries[key] = source
        markRecentlyUsed(key)
        while keysInUseOrder.count > maximumEntryCount {
            entries.removeValue(forKey: keysInUseOrder.removeFirst())
        }
        return source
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

private struct DayTimelinePresentationCache {
    let timelineRows: [TimelineEntryRow]
    let transportSummaryMetrics: [DayTransportSummaryMetric]
    let elevationProfile: DayElevationProfile?
    let latestSample: TimelineSampleSnapshot?
    let sampleCount: Int
    let omittedMoveCount: Int
    let hasImportedRouteData: Bool
    var window: DateInterval? = nil
    var travel: TimelineDayTravel? = nil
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
            let coordinates = Self.compact(route.coordinates, maximumCount: min(120, remainingRoutePoints))
            guard coordinates.count > 1 else { return nil }
            remainingRoutePoints -= coordinates.count
            return Route(
                id: route.id,
                coordinates: coordinates.map(RouteCoordinateStoragePoint.init),
                usesHighAccuracyRouteTracking: route.usesHighAccuracyRouteTracking,
                usesHealthWorkoutRoute: route.usesHealthWorkoutRoute,
                transportModeRawValue: route.transportMode.rawValue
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

    private static func compact(
        _ coordinates: [CLLocationCoordinate2D],
        maximumCount: Int
    ) -> [CLLocationCoordinate2D] {
        guard coordinates.count > maximumCount, maximumCount > 1 else { return coordinates }
        let step = Double(coordinates.count - 1) / Double(maximumCount - 1)
        return (0..<maximumCount).map { coordinates[Int((Double($0) * step).rounded())] }
    }
}

@MainActor
private enum TimelinePresentationDiskStore {
    /// Small files. Enough that browsing back does not evict today's launch preview.
    private static let maximumEntryCount = 32
    private static let maximumDataSize = 512 * 1_024
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    struct Loaded {
        let timeline: DayTimelinePresentationCache?
        let map: DayMapPresentationCache?
    }

    static func load(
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

    static func save(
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

    static func remove(dayKey: String?) {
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

    private static func loadArchive(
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

    private static func timelineCache(from archive: LastKnownTimelinePresentation) -> DayTimelinePresentationCache? {
        let rows = archive.rows.compactMap { row -> TimelineEntryRow? in
            guard let entry = row.entry() else { return nil }
            let flags = TimelineMoveSourceFlags(rawValue: row.sourceFlags)
            return TimelineEntryRow(entry: entry, presentation: TimelineRowPresentation(entry: entry, moveSources: flags))
        }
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
            elevationProfile: nil,
            latestSample: archive.rows.compactMap { $0.sample }.max { $0.timestamp < $1.timestamp },
            sampleCount: archive.sampleCount,
            omittedMoveCount: archive.omittedMoveCount,
            hasImportedRouteData: archive.hasImportedRouteData
        )
    }

    private static func mapCache(from archive: LastKnownMapPresentation?) -> DayMapPresentationCache? {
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
                    transportMode: TransportMode(rawValue: $0.transportModeRawValue) ?? .unknown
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

    private static var bundleIdentifier: String {
        Bundle.main.bundleIdentifier ?? "de.holgerkrupp.Moves"
    }

    private static var scopeToken: String {
        // The installation-scoped identity prevents a cache copied from another
        // Moves installation from being shown. Destructive store recovery purges
        // this cache through the explicit invalidator.
        DeviceIdentityStore.currentIdentifier
    }

    private static var directoryURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MovesTimelinePresentation", isDirectory: true)
            .appendingPathComponent("v\(LastKnownTimelinePresentation.schemaVersion)", isDirectory: true)
    }

    private static func fileURL(dayKey: String, rawMode: Bool) -> URL {
        directoryURL.appendingPathComponent("\(safeDayKey(dayKey))-\(rawMode ? "raw" : "normal").json")
    }

    private static func safeDayKey(_ dayKey: String) -> String {
        String(dayKey.map { $0.isLetter || $0.isNumber ? $0 : "_" })
    }

    private static func prune() {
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

struct DayTransportSummaryMetric: Identifiable {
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

private struct DayMapPresentationCache {
    let placeMarkers: [PlaceMarker]
    let routes: [RenderedRoute]
    let rawLocationFixes: [RawLocationFixMarker]
    let latestSampleCoordinate: CLLocationCoordinate2D?
    let routeRefreshKey: String
    let placeRefreshKey: String
    let latestSampleKey: String
}

private struct RawLocationFixMarker: Identifiable {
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
        id = sample.dedupeKey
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
    private static let diskCacheVersion = "v3"
    private static let maximumDiskEntryCount = 24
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

        let fileURL = diskFileURL(for: key, dayKey: dayKey)
        let image = await Task.detached(priority: .userInitiated) {
            UIImage(contentsOfFile: fileURL.path)
        }.value
        guard let image else { return nil }
        storeInMemory(image, for: key, dayKey: dayKey)
        return image
    }

    static func imageOrGenerate(
        for key: String,
        dayKey: String,
        generate: @escaping @MainActor () async throws -> UIImage
    ) async throws -> UIImage {
        if let cached = await image(for: key, dayKey: dayKey) { return cached }
        let requestID: UUID
        let request: Task<UIImage, Error>
        if var existing = inFlight[key], existing.dayKey == dayKey {
            let consumerID = UUID()
            existing.consumerIDs.insert(consumerID)
            inFlight[key] = existing
            requestID = existing.id
            request = existing.task
            let image = try await waitForSnapshot(
                request, key: key, requestID: requestID, consumerID: consumerID
            )
            store(image, for: key, dayKey: dayKey)
            return image
        } else {
            let id = UUID()
            let consumerID = UUID()
            let task = Task { @MainActor in try await generate() }
            inFlight[key] = InFlightSnapshot(
                id: id,
                dayKey: dayKey,
                task: task,
                consumerIDs: [consumerID]
            )
            inFlightKeysByDay[dayKey, default: []].insert(key)
            requestID = id
            request = task
            let image = try await waitForSnapshot(
                request, key: key, requestID: requestID, consumerID: consumerID
            )
            store(image, for: key, dayKey: dayKey)
            return image
        }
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
        let fileURL = diskFileURL(for: key, dayKey: dayKey)
        let diskEntryLimit = maximumDiskEntryCount

        Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            do {
                try fileManager.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                guard let data = image.pngData() else { return }
                try data.write(to: fileURL, options: .atomic)
                pruneDiskCache(
                    in: fileURL.deletingLastPathComponent(),
                    fileManager: fileManager,
                    maximumEntryCount: diskEntryLimit
                )
            } catch {
                // A disk cache miss only means MapKit renders the snapshot again next time.
            }
        }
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

    /// Disk keys describe the drawn content, so a changed day never shows a stale
    /// image. Files are only deleted when the day's data is deleted.
    static func removePersisted(dayKey: String) {
        let directory = diskFileURL(for: "", dayKey: dayKey).deletingLastPathComponent()
        let prefix = safeDayKey(dayKey) + "-"
        Task.detached(priority: .utility) {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { return }
            for file in files where file.lastPathComponent.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private static func diskFileURL(for key: String, dayKey: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return root
            .appendingPathComponent("DayMapSnapshots", isDirectory: true)
            .appendingPathComponent(diskCacheVersion, isDirectory: true)
            .appendingPathComponent("\(safeDayKey(dayKey))-\(digest).png")
    }

    private static func safeDayKey(_ dayKey: String) -> String {
        String(dayKey.map { $0.isLetter || $0.isNumber ? $0 : "_" })
    }

    nonisolated private static func pruneDiskCache(
        in directory: URL,
        fileManager: FileManager,
        maximumEntryCount: Int
    ) {
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ), files.count > maximumEntryCount else { return }

        let newestFirst = files.sorted { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: resourceKeys).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: resourceKeys).contentModificationDate) ?? .distantPast
            return lhsDate > rhsDate
        }
        for staleFile in newestFirst.dropFirst(maximumEntryCount) {
            try? fileManager.removeItem(at: staleFile)
        }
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
        DayPresentationSourceCache.remove(dayKey: dayKey)
        DayTimelinePresentationCacheStore.remove(dayKey: dayKey)
        DayMapPresentationCacheStore.remove(dayKey: dayKey)
        DayMapSnapshotCache.remove(dayKey: dayKey)
    }

    static func invalidateAll() {
        DayPresentationValueSourceCache.removeAll()
        DayPresentationSourceCache.removeAll()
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
        if let dayKey { DayMapSnapshotCache.removePersisted(dayKey: dayKey) }
    }
}

private struct TimelineFullScreenMapButton: View {
    private static let animation = Animation.spring(response: 0.42, dampingFraction: 0.86)

    let isFullScreen: Bool
    let action: () -> Void

    init(isFullScreen: Binding<Bool>) {
        self.isFullScreen = isFullScreen.wrappedValue
        self.action = {
            withAnimation(Self.animation) {
                isFullScreen.wrappedValue.toggle()
            }
        }
    }

    init(isFullScreen: Bool, action: @escaping () -> Void) {
        self.isFullScreen = isFullScreen
        self.action = action
    }

    var body: some View {
        Button(action: action) {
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
    @EnvironmentObject private var captureManager: MovesLocationCaptureManager
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(MapMarkerDisplaySettings.showsBigMarkersKey) private var showsBigMarkers = false
    @AppStorage(TrackingRouteDisplayMode.storageKey) private var routeDisplayMode: TrackingRouteDisplayMode = .reconstructed
    let dayTimeline: DayTimeline
    let isActive: Bool
    @Binding var selection: TimelineMapSelection?
    let fillsAvailableSpace: Bool
    let usesHeroStyle: Bool
    var isTimelineScrollActive = false
    private let externalFullScreenMapState: Binding<Bool>?
    static let collapsedMapHeight: CGFloat = 180
    private static let collapsedMapCornerRadius: CGFloat = 14
    private static let fullScreenMapAnimation = Animation.spring(response: 0.42, dampingFraction: 0.86)
    private static let expandedMapVerticalMargin: CGFloat = 150

    @State private var camera: MapCameraPosition
    @State private var mapRegion: MKCoordinateRegion
    @State private var historicalRoutes: [RenderedRoute]
    @State private var presentationCache: DayMapPresentationCache
    @State private var presentationGeneration = 0
    @State private var localIsShowingFullScreenMap = false
    @State private var collapsedSnapshotImage: UIImage?
    @State private var collapsedSnapshotKey: String?
    @State private var heroFallbackImage: UIImage?
    @State private var heroFallbackKey: String?
    @State private var heroMapReady = false

    private var placeMarkers: [PlaceMarker] {
        presentationCache.placeMarkers
    }

    private var liveRouteSnapshot: LiveRouteTrackingSnapshot? {
        liveRouteTrackingSnapshot(for: dayTimeline, captureManager: captureManager)
    }

    private var latestSampleCoordinate: CLLocationCoordinate2D? {
        presentationCache.latestSampleCoordinate
    }

    private var historicalRouteCoordinates: [CLLocationCoordinate2D] {
        let moveCoordinates = RawLocationFixPresentation.showsSavedMoveRoutes(in: routeDisplayMode)
            ? historicalRoutes.flatMap { $0.coordinates }
            : []
        guard routeDisplayMode == .rawOSLocationFixes else { return moveCoordinates }
        return moveCoordinates + presentationCache.rawLocationFixes.map(\.coordinate)
    }

    private var cameraRefreshKey: String {
        let liveKey = liveRouteSnapshot?.id ?? "none"
        return [presentationCache.routeRefreshKey, presentationCache.placeRefreshKey, liveKey, presentationCache.latestSampleKey, routeDisplayMode.rawValue].joined(separator: "|")
    }

    private var presentationRefreshKey: String {
        "\(dayTimeline.dayKey)|\(presentationGeneration)"
    }

    init(
        dayTimeline: DayTimeline,
        isActive: Bool,
        selection: Binding<TimelineMapSelection?> = .constant(nil),
        fillsAvailableSpace: Bool = false,
        usesHeroStyle: Bool = false,
        fullScreenMapState: Binding<Bool>? = nil,
        isTimelineScrollActive: Bool = false
    ) {
        self.dayTimeline = dayTimeline
        self.isActive = isActive
        _selection = selection
        self.fillsAvailableSpace = fillsAvailableSpace
        self.usesHeroStyle = usesHeroStyle
        self.isTimelineScrollActive = isTimelineScrollActive
        self.externalFullScreenMapState = fullScreenMapState
        let initialPresentation: DayMapPresentationCache
        let rawMode = UserDefaults.standard.string(forKey: TrackingRouteDisplayMode.storageKey) == TrackingRouteDisplayMode.rawOSLocationFixes.rawValue
        if let cached = DayMapPresentationCacheStore.value(for: dayTimeline.dayKey, rawMode: rawMode) {
            initialPresentation = cached
        } else if let cached = TimelinePresentationDiskStore.load(
            dayKey: dayTimeline.dayKey,
            dayStart: dayTimeline.dayStart,
            rawMode: rawMode
        )?.map {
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
        _historicalRoutes = State(initialValue: initialPresentation.routes)
        _presentationCache = State(initialValue: initialPresentation)
    }

    var body: some View {
        activeMapView
            .frame(
                maxWidth: .infinity,
                maxHeight: fillsAvailableSpace ? .infinity : nil
            )
            .frame(height: fillsAvailableSpace ? nil : (isShowingFullScreenMap ? Self.expandedMapHeight : Self.collapsedMapHeight))
            .clipShape(
                RoundedRectangle(
                    cornerRadius: usesHeroStyle ? 0 : Self.collapsedMapCornerRadius,
                    style: .continuous
                )
            )
            .overlay {
                if !usesHeroStyle {
                    RoundedRectangle(cornerRadius: Self.collapsedMapCornerRadius, style: .continuous)
                        .stroke(MovesPalette.border.opacity(0.8), lineWidth: 1)
                }
            }
            .overlay(alignment: isShowingFullScreenMap ? .topTrailing : .bottomTrailing) {
                if externalFullScreenMapState == nil {
                    TimelineFullScreenMapButton(isFullScreen: fullScreenMapState)
                        .padding(isShowingFullScreenMap ? 18 : 10)
                }
            }
            .shadow(color: .black.opacity(isShowingFullScreenMap ? 0.12 : 0), radius: 18, x: 0, y: 8)
            .animation(Self.fullScreenMapAnimation, value: isShowingFullScreenMap)
            .fullScreenCover(isPresented: fullScreenMapPresentationBinding) {
                fullScreenMapView
            }
            .task(id: "\(cameraRefreshKey)|\(dayTimeline.dayKey)|\(isActive ? 1 : 0)") {
                guard isActive else { return }
                refreshCamera()
            }
            .onChange(of: isActive) { _, isNowActive in
                guard isNowActive else { return }
                refreshCamera(for: selection)
            }
            .onChange(of: selection) { _, newSelection in
                refreshCamera(for: newSelection)
            }
            .onChange(of: dayTimeline.dayKey) { _, _ in
                heroMapReady = false
                heroFallbackImage = nil
                heroFallbackKey = nil
                let cachedPresentation = DayMapPresentationCacheStore.value(
                    for: dayTimeline.dayKey,
                    rawMode: routeDisplayMode == .rawOSLocationFixes
                )
                    ?? TimelinePresentationDiskStore.load(
                        dayKey: dayTimeline.dayKey,
                        dayStart: dayTimeline.dayStart,
                        rawMode: routeDisplayMode == .rawOSLocationFixes
                    )?.map
                    ?? Self.initialPresentationCache(coordinate: nil)
                applyPresentation(cachedPresentation)
                presentationGeneration = 0
            }
            .onChange(of: routeDisplayMode) { _, _ in
                presentationGeneration &+= 1
                DayPresentationValueSourceCache.removeAll()
                DayPresentationSourceCache.removeAll()
            }
            .task {
                for await notification in TimelineNotificationCoalescer.events(named: .movesLocationSamplesDidChange) {
                    guard !Task.isCancelled else { return }
                    if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                        guard affectedDayKeys.contains(dayTimeline.dayKey) else { continue }
                        TimelinePresentationCacheInvalidator.invalidate(dayKey: dayTimeline.dayKey)
                    } else {
                        TimelinePresentationCacheInvalidator.invalidateAll()
                    }
                    presentationGeneration &+= 1
                }
            }
            .task {
                for await _ in TimelineNotificationCoalescer.events(named: .movesImportedRouteDataDidChange) {
                    guard !Task.isCancelled else { return }
                    DayPresentationValueSourceCache.remove(dayKey: dayTimeline.dayKey)
                    presentationGeneration &+= 1
                }
            }
            .task {
                // Changes from another device do not say which days they touched.
                for await _ in TimelineNotificationCoalescer.events(named: .movesCloudKitImportObserved) {
                    guard !Task.isCancelled else { return }
                    TimelinePresentationCacheInvalidator.invalidateAll()
                    presentationGeneration &+= 1
                }
            }
            .task {
                for await notification in TimelineNotificationCoalescer.events(named: .movesVisitedPlaceDidChange) {
                    guard !Task.isCancelled else { return }
                    if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                        guard affectedDayKeys.contains(dayTimeline.dayKey) else { continue }
                        TimelinePresentationCacheInvalidator.invalidate(dayKey: dayTimeline.dayKey)
                    } else {
                        TimelinePresentationCacheInvalidator.invalidateAll()
                    }
                    presentationGeneration &+= 1
                }
            }
            .task {
                for await notification in TimelineNotificationCoalescer.events(
                    named: .movesMoveDataDidChange
                ) {
                    guard !Task.isCancelled else { return }
                    if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                        guard affectedDayKeys.contains(dayTimeline.dayKey) else { continue }
                        TimelinePresentationCacheInvalidator.invalidate(dayKey: dayTimeline.dayKey)
                    } else {
                        TimelinePresentationCacheInvalidator.invalidateAll()
                    }
                    presentationGeneration &+= 1
                }
            }
            .task(id: "presentation|\(presentationRefreshKey)") {
                guard !Task.isCancelled else { return }
                MovesStartupInstrumentation.event("selectedDayMapPresentationStart")
                let rawMode = routeDisplayMode == .rawOSLocationFixes
                if let cached = DayMapPresentationCacheStore.value(for: dayTimeline.dayKey, rawMode: rawMode) {
                    applyPresentation(cached)
                    MovesStartupInstrumentation.event("selectedDayMapPresentationEnd")
                    return
                } else if let cached = TimelinePresentationDiskStore.load(
                    dayKey: dayTimeline.dayKey,
                    dayStart: dayTimeline.dayStart,
                    rawMode: rawMode
                )?.map {
                    applyPresentation(cached)
                    MovesStartupInstrumentation.event("selectedDayMapPresentationDiskCacheHit")
                }
                let state = MovesStartupInstrumentation.signposter.beginInterval("selectedDayMapPresentationFetchAndBuild")
                let cache: DayMapPresentationCache
                do {
                    let snapshot = try await DayPresentationValueSourceCache.snapshot(
                        modelContainer: modelContext.container,
                        dayStart: dayTimeline.dayStart,
                        dayKey: dayTimeline.dayKey,
                        generation: presentationGeneration,
                        includeExactCounts: false,
                        includeRouteGeometry: true
                    )
                    guard !Task.isCancelled else { return }
                    cache = Self.makePresentationCache(
                        for: dayTimeline,
                        source: DayPresentationValueSource(snapshot),
                        generation: presentationGeneration,
                        mode: routeDisplayMode
                    )
                } catch {
                    MovesStartupInstrumentation.signposter.endInterval("selectedDayMapPresentationFetchAndBuild", state)
                    if !(error is CancellationError), !Task.isCancelled {
                        MovesStartupInstrumentation.event("selectedDayMapPresentationFailed")
                    }
                    return
                }
                DayMapPresentationCacheStore.store(
                    cache,
                    for: dayTimeline.dayKey,
                    rawMode: rawMode
                )
                TimelinePresentationDiskStore.save(
                    timeline: nil,
                    map: cache,
                    dayKey: dayTimeline.dayKey,
                    dayStart: dayTimeline.dayStart,
                    rawMode: rawMode
                )
                MovesStartupInstrumentation.signposter.endInterval("selectedDayMapPresentationFetchAndBuild", state)
                applyPresentation(cache)
                MovesStartupInstrumentation.event("selectedDayMapPresentationEnd")
            }
    }

    @ViewBuilder
    private var activeMapView: some View {
        if fillsAvailableSpace || isShowingFullScreenMap {
            mapView
        } else {
            collapsedMapSnapshotView
        }
    }

    private var mapView: some View {
        GeometryReader { proxy in
            if proxy.size.width > 1, proxy.size.height > 1 {
                let size = CGSize(width: proxy.size.width, height: proxy.size.height)
                let fallbackKey = collapsedSnapshotRefreshKey(for: size)
                ZStack {
                    Map(position: $camera, interactionModes: [.pan, .zoom]) {
                        mapContent
                    }
                    .onAppear {
                        MovesStartupInstrumentation.event("mapKitMounted")
                    }
                    if usesHeroStyle,
                       !isShowingFullScreenMap,
                       !heroMapReady {
                        Group {
                            if heroFallbackKey == fallbackKey, let heroFallbackImage {
                                Image(uiImage: heroFallbackImage)
                                    .resizable()
                                    .scaledToFill()
                            }
                        }
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                        .task(id: fallbackKey) {
                            heroMapReady = false
                            heroFallbackImage = await DayMapSnapshotCache.image(
                                for: fallbackKey,
                                dayKey: dayTimeline.dayKey
                            )
                            heroFallbackKey = fallbackKey
                            guard !Task.isCancelled else { return }
                            // A missing snapshot is not a reason to cover MapKit with a
                            // placeholder. Let the recorded route render directly.
                            withAnimation(.easeOut(duration: heroFallbackImage == nil ? 0 : 0.2)) {
                                heroMapReady = true
                            }
                            if !historicalRouteCoordinates.isEmpty
                                || !placeMarkers.isEmpty
                                || latestSampleCoordinate != nil {
                                MovesStartupInstrumentation.event("firstRecordedRouteDisplayed")
                            }
                        }
                    }
                }
            } else {
                Color.clear
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted))
    }

    private var fullScreenMapPresentationBinding: Binding<Bool> {
        Binding(
            get: { fillsAvailableSpace && isShowingFullScreenMap },
            set: { isPresented in
                if !isPresented {
                    fullScreenMapState.wrappedValue = false
                }
            }
        )
    }

    private var fullScreenMapState: Binding<Bool> {
        externalFullScreenMapState ?? $localIsShowingFullScreenMap
    }

    private var isShowingFullScreenMap: Bool {
        fullScreenMapState.wrappedValue
    }

    private var fullScreenMapView: some View {
        ZStack(alignment: .topTrailing) {
            mapView
                .ignoresSafeArea()

            TimelineFullScreenMapButton(isFullScreen: true, action: {
                fullScreenMapState.wrappedValue = false
            })
                .padding(18)
        }
        .background(Color.black)
    }

    private var collapsedMapSnapshotView: some View {
        GeometryReader { proxy in
            let size = CGSize(width: proxy.size.width, height: proxy.size.height)

            ZStack {
                let refreshKey = collapsedSnapshotRefreshKey(for: size)
                if let collapsedSnapshotImage = (collapsedSnapshotKey == refreshKey ? collapsedSnapshotImage : nil)
                    ?? DayMapSnapshotCache.cachedImage(for: refreshKey) {
                    Image(uiImage: collapsedSnapshotImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                } else {
                    // A collapsed map is decorative. Keep its cache miss cheap and
                    // let the snapshot task populate it without constructing a live
                    // SwiftUI Map/MapKit renderer during the first Timeline frame.
                    Color(uiColor: .secondarySystemBackground)
                }
            }
            .task(id: "\(collapsedSnapshotRefreshKey(for: size))|scrolling:\(isTimelineScrollActive)") {
                await refreshCollapsedSnapshot(size: size)
            }
        }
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
                ForEach(Array(liveRouteSnapshot.coordinates.enumerated()), id: \.offset) { index, coordinate in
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

            ForEach(Array(route.coordinateSegments.enumerated()), id: \.offset) { _, coordinates in
                MapPolyline(coordinates: coordinates)
                    .stroke(
                        route.tint.opacity(dimsForOtherSelection ? 0.28 : 0.95),
                        style: .mapRoute(isSelected ? route.lineWidth + 4 : route.lineWidth)
                    )
            }

            ForEach(Array(route.inferredCoordinateSegments.enumerated()), id: \.offset) { _, coordinates in
                MapPolyline(coordinates: coordinates)
                    .stroke(
                        route.shadowTint.opacity(dimsForOtherSelection ? 0.18 : 0.7),
                        style: .mapRoute(route.shadowLineWidth, dash: [8, 6])
                    )
            }
        }

        if let liveRouteSnapshot,
           liveRouteSnapshot.coordinates.count > 1 {
            MapPolyline(coordinates: liveRouteSnapshot.coordinates)
                .stroke(
                    MovesPalette.routeTracking.opacity(selection != nil && !isLiveRouteSelected ? 0.28 : 0.95),
                    style: .mapRoute(isLiveRouteSelected ? 9 : 5)
            )
        }

        ForEach(placeMarkers) { marker in
            let isSelected = selection == .place(marker.id)

            if showsBigMarkers && !isSelected {
                Marker(marker.title, coordinate: marker.coordinate)
                    .tint(MovesPalette.place.opacity(selection == nil ? 1 : 0.35))
            } else {
                Annotation(marker.title, coordinate: marker.coordinate, anchor: .center) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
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
           historicalRouteCoordinates.isEmpty,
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

    private static var expandedMapHeight: CGFloat {
        max(360, windowBounds.height - expandedMapVerticalMargin)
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
            liveRouteSnapshot?.id ?? "none",
            selectionRefreshKey,
            colorScheme == .dark ? "dark" : "light",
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

    @MainActor
    private func refreshCollapsedSnapshot(size: CGSize) async {
        guard !isShowingFullScreenMap, !isTimelineScrollActive, size.width > 1, size.height > 1 else { return }
        guard presentationCache.routeRefreshKey != "initial" else { return }
        let cacheKey = collapsedSnapshotRefreshKey(for: size)
        if let cachedImage = await DayMapSnapshotCache.image(for: cacheKey, dayKey: dayTimeline.dayKey) {
            MovesStartupInstrumentation.event("collapsedMapSnapshotCacheHit")
            collapsedSnapshotImage = cachedImage
            collapsedSnapshotKey = cacheKey
            return
        }

        let snapshotState = MovesStartupInstrumentation.signposter.beginInterval("collapsedMapSnapshotGeneration")
        defer {
            MovesStartupInstrumentation.signposter.endInterval("collapsedMapSnapshotGeneration", snapshotState)
        }
        do {
            let image = try await DayMapSnapshotCache.imageOrGenerate(for: cacheKey, dayKey: dayTimeline.dayKey) {
                try await Self.makeCollapsedSnapshot(
                    region: mapRegion,
                    size: size,
                    scale: Self.screenScale,
                    routes: historicalRoutes,
                    liveRouteSnapshot: liveRouteSnapshot,
                    placeMarkers: placeMarkers,
                    latestSampleCoordinate: latestSampleCoordinate,
                    showsBigMarkers: showsBigMarkers,
                    userInterfaceStyle: colorScheme == .dark ? .dark : .light,
                    selection: selection
                )
            }

            guard !Task.isCancelled else { return }
            collapsedSnapshotImage = image
            collapsedSnapshotKey = cacheKey
            MovesStartupInstrumentation.event("collapsedMapSnapshotGenerated")
        } catch {
            guard !Task.isCancelled else { return }
            collapsedSnapshotImage = nil
            collapsedSnapshotKey = nil
        }
    }

    private static func makeCollapsedSnapshot(
        region: MKCoordinateRegion,
        size: CGSize,
        scale: CGFloat,
        routes: [RenderedRoute],
        liveRouteSnapshot: LiveRouteTrackingSnapshot?,
        placeMarkers: [PlaceMarker],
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

        let snapshotter = MKMapSnapshotter(options: options)
        let snapshot = try await snapshotter.start()

        return renderCollapsedSnapshotOverlay(
            snapshot: snapshot,
            routes: routes,
            liveRouteSnapshot: liveRouteSnapshot,
            placeMarkers: placeMarkers,
            latestSampleCoordinate: latestSampleCoordinate,
            showsBigMarkers: showsBigMarkers,
            selection: selection
        )
    }

    private static func renderCollapsedSnapshotOverlay(
        snapshot: MKMapSnapshotter.Snapshot,
        routes: [RenderedRoute],
        liveRouteSnapshot: LiveRouteTrackingSnapshot?,
        placeMarkers: [PlaceMarker],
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
                strokeRoute(
                    route.coordinates,
                    in: snapshot,
                    color: UIColor(route.tint).withAlphaComponent(dimsForOtherSelection ? 0.28 : 0.95),
                    lineWidth: isSelected ? route.lineWidth + 4 : route.lineWidth
                )
            }

            if let liveRouteSnapshot {
                let isSelected: Bool
                if case .liveRoute = selection { isSelected = true } else { isSelected = false }
                strokeRoute(
                    liveRouteSnapshot.coordinates,
                    in: snapshot,
                    color: UIColor(MovesPalette.routeTracking).withAlphaComponent(selection != nil && !isSelected ? 0.28 : 0.95),
                    lineWidth: isSelected ? 9 : 5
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
               routes.flatMap(\.coordinates).isEmpty,
               (liveRouteSnapshot?.coordinates.isEmpty ?? true),
               let latestSampleCoordinate {
                drawMarker(
                    at: snapshot.point(for: latestSampleCoordinate),
                    in: snapshot.image.size,
                    tint: UIColor(liveRouteSnapshot == nil ? MovesPalette.start : MovesPalette.routeTracking),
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
        lineWidth: CGFloat
    ) {
        guard coordinates.count > 1 else { return }

        let path = UIBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.lineWidth = lineWidth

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

    private static var windowBounds: CGRect {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }

        if let windowScene = windowScenes.first(where: { $0.activationState == .foregroundActive }) {
            return windowScene.windows.first(where: { $0.isKeyWindow })?.bounds
                ?? windowScene.windows.first?.bounds
                ?? windowScene.screen.bounds
        }

        if let windowScene = windowScenes.first {
            return windowScene.windows.first(where: { $0.isKeyWindow })?.bounds
                ?? windowScene.windows.first?.bounds
                ?? windowScene.screen.bounds
        }

        return CGRect(x: 0, y: 0, width: 393, height: 852)
    }

    private static var screenScale: CGFloat {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }

        if let windowScene = windowScenes.first(where: { $0.activationState == .foregroundActive }) {
            return windowScene.screen.scale
        }

        return windowScenes.first?.screen.scale ?? 2
    }

    @MainActor
    private func applyPresentation(_ presentation: DayMapPresentationCache) {
        let region = Self.region(
            for: presentation,
            liveCoordinates: liveRouteSnapshot?.coordinates ?? [],
            mode: routeDisplayMode
        )

        // Commit the camera before exposing the route refresh key. Otherwise the snapshot
        // task can cache a correctly drawn route over MapKit's default Cupertino region.
        mapRegion = region
        camera = .region(region)
        historicalRoutes = presentation.routes
        presentationCache = presentation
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

    @MainActor
    private func refreshCamera() {
        let liveCoordinates = liveRouteSnapshot?.coordinates ?? []
        let allCoordinates = historicalRouteCoordinates
            + liveCoordinates
            + placeMarkers.map(\.coordinate)
        let cameraCoordinates = allCoordinates.isEmpty
            ? presentationCache.latestSampleCoordinate.map { [$0] } ?? []
            : allCoordinates

        if !cameraCoordinates.isEmpty {
            let region = MapRegionFactory.region(for: cameraCoordinates)
            mapRegion = region
            camera = .region(region)
        }
    }

    @MainActor
    private func refreshCamera(for selection: TimelineMapSelection?) {
        let coordinates: [CLLocationCoordinate2D]

        switch selection {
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
        case nil:
            refreshCamera()
            return
        }

        guard !coordinates.isEmpty else { return }
        let region = MapRegionFactory.region(for: coordinates)
        mapRegion = region
        camera = .region(region)
    }

    private static func renderedRoutes(
        source: DayPresentationValueSource,
        displayedMoves: [TimelineMoveSnapshot]
    ) -> [RenderedRoute] {
        displayedMoves
            .sorted(by: { $0.timelineStartDate < $1.timelineStartDate })
            .map { move in
                let sources = source.sourcesByMoveID[move.id] ?? []
                return RenderedRoute(
                    id: move.id.uuidString,
                    coordinates: move.displayedRouteCoordinates.map(\.coordinate),
                    usesHighAccuracyRouteTracking: sources.contains(.routeTracking),
                    usesHealthWorkoutRoute: sources.contains(.healthWorkout),
                    transportMode: move.transportMode
                )
            }
    }

    private static func initialPresentationCache(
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

    private static func makePresentationCache(
        for dayTimeline: DayTimeline,
        source: DayPresentationValueSource,
        generation: Int,
        mode: TrackingRouteDisplayMode
    ) -> DayMapPresentationCache {
        let displayedMoves = displayedMoves(from: source)
        let sortedPlaces = mapPlaces(
            for: dayTimeline,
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
        let rawLocationFixes = TimelineMapRawFixPresentation.fixes(from: source.visibleSamples)
            .map(RawLocationFixMarker.init)

        return DayMapPresentationCache(
            placeMarkers: placeMarkers,
            routes: routes,
            rawLocationFixes: rawLocationFixes,
            latestSampleCoordinate: latestSample?.coordinate,
            routeRefreshKey: "\(dayTimeline.dayKey)|\(generation)",
            placeRefreshKey: placeRefreshKey,
            latestSampleKey: latestSampleKey
        )
    }

    private static func displayedMoves(from source: DayPresentationValueSource) -> [TimelineMoveSnapshot] {
        TimelineValuePresentationLimits.selection(
            from: source.visibleMoves,
            maxImportedMoves: TimelinePresentationLimits.maxMapImportedMoves,
            maxTotalMoves: TimelinePresentationLimits.maxMapMoves,
            importedMoveIDs: source.importedMoveIDs
        ).moves
    }

    private static func mapPlaces(
        for dayTimeline: DayTimeline,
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

struct StorylineRow: View {
    let presentation: TimelineRowPresentation
    let isFirst: Bool
    let isLast: Bool
    var pointOfInterestQuery: StayPointOfInterestQuery? = nil

    @State private var pointOfInterest: StayPointOfInterestSuggestion?

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                Text(presentation.clockText)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                if let zoneText = presentation.zoneText {
                    Text(zoneText)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 56, alignment: .leading)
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
                    .font(.system(size: 16, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.92))

                Text(presentation.subtitleText)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.72))

                if let tertiary = presentation.tertiaryText {
                    Text(tertiary)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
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

enum TimelineTintKind: Equatable {
    case place
    case move
    case routeTracking
    case healthRoute
    case start

    var color: Color {
        switch self {
        case .place: return MovesPalette.place
        case .move: return MovesPalette.move
        case .routeTracking: return MovesPalette.routeTracking
        case .healthRoute: return MovesPalette.healthRoute
        case .start: return MovesPalette.start
        }
    }
}

struct TimelineRowPresentation: Identifiable, Equatable {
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
            if moveSources.contains(.healthWorkout) {
                iconTintKind = .healthRoute
            } else if moveSources.contains(.routeTracking) {
                iconTintKind = .routeTracking
            } else {
                iconTintKind = .move
            }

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
    /// Rebuilds row texts with the local time of the place or leg of each row.
    static func apply(
        to rows: [TimelineEntryRow],
        device: TimeZone = .current,
        fixed: TimeZone? = TimelineDisplayZone.fixed
    ) -> [TimelineEntryRow] {
        let known = rows.map { row -> (start: TimeZone?, end: TimeZone?) in
            if let fixed { return (fixed, fixed) }
            switch row.entry {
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
        return rows.indices.map { index in
            let row = rows[index]
            let zone = zones[index]
            let date = row.entry.startDate
            let marked = TimelineTimeZones.differs(zone.start, device, at: date)
                || previous.map { TimelineTimeZones.differs($0, zone.start, at: date) } == true
            previous = zone.end
            var sources: TimelineMoveSourceFlags = []
            if row.presentation.showsHealthSourceBadge { sources.insert(.healthWorkout) }
            if row.presentation.iconTintKind == .routeTracking { sources.insert(.routeTracking) }
            return TimelineEntryRow(entry: row.entry, presentation: TimelineRowPresentation(
                entry: row.entry,
                moveSources: sources,
                zones: zone,
                zoneText: marked ? TimelineTimeZones.label(zone.start, at: date) : nil,
                deviceZone: device
            ))
        }
    }
}

struct TimelineEntryRow: Identifiable {
    let entry: TimelineEntry
    let presentation: TimelineRowPresentation

    init(entry: TimelineEntry, presentation: TimelineRowPresentation? = nil) {
        self.entry = entry
        self.presentation = presentation ?? TimelineRowPresentation(entry: entry)
    }

    var id: String { presentation.id }
}

enum TimelineEntry: Identifiable {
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
            return "sample-\(location.dedupeKey)-\(location.timestamp.timeIntervalSince1970)"
        case .rawFix(let location):
            return "raw-fix-\(location.dedupeKey)-\(location.timestamp.timeIntervalSince1970)"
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
            return .sample(location.dedupeKey)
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
            if segment.usesHealthWorkoutRoute { return MovesPalette.healthRoute }
            return segment.usesRouteTracking ? MovesPalette.routeTracking : MovesPalette.move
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

struct PlaceMarker: Identifiable {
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
