import CoreLocation
import CoreTransferable
import Foundation
import OSLog
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

private enum TrackingPromptAction {
    case requestAuthorization
    case openSettings
}

private enum TimelinePerformanceInstrumentation {
    static let signposter = OSSignposter(
        subsystem: "de.holgerkrupp.Moves",
        category: "TimelinePerformance"
    )
}

private struct TrackingPermissionPrompt {
    let title: String
    let message: String
    let buttonTitle: String?
    let action: TrackingPromptAction?
}

enum TrackingStatusBannerContext {
    case timeline
    case settings
}

enum LandscapeLayoutSettings {
    static let controlsOnLeftKey = "landscapeControlsOnLeft"

    static func isLandscapePhone(_ size: CGSize) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone && size.width > size.height
    }

    static func controlPaneWidth(for size: CGSize) -> CGFloat {
        min(max(size.width * 0.42, 300), 390)
    }
}

struct LandscapeSplitView<MapPane: View, ControlPane: View>: View {
    @AppStorage(LandscapeLayoutSettings.controlsOnLeftKey) private var controlsOnLeft = false

    let spacing: CGFloat
    @ViewBuilder let mapPane: () -> MapPane
    @ViewBuilder let controlPane: () -> ControlPane

    init(
        spacing: CGFloat = 10,
        @ViewBuilder mapPane: @escaping () -> MapPane,
        @ViewBuilder controlPane: @escaping () -> ControlPane
    ) {
        self.spacing = spacing
        self.mapPane = mapPane
        self.controlPane = controlPane
    }

    var body: some View {
        GeometryReader { proxy in
            let controlWidth = LandscapeLayoutSettings.controlPaneWidth(for: proxy.size)

            HStack(spacing: spacing) {
                if controlsOnLeft {
                    controlPane()
                        .frame(width: controlWidth)
                    mapPane()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    mapPane()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    controlPane()
                        .frame(width: controlWidth)
                }
            }
        }
    }
}

struct LandscapePaneSideButton: View {
    @AppStorage(LandscapeLayoutSettings.controlsOnLeftKey) private var controlsOnLeft = false

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) {
                controlsOnLeft.toggle()
            }
        } label: {
            Label(
                controlsOnLeft ? "Put controls on right" : "Put controls on left",
                systemImage: controlsOnLeft
                    ? "rectangle.righthalf.inset.filled"
                    : "rectangle.lefthalf.inset.filled"
            )
            .labelStyle(.iconOnly)
            .frame(width: 36, height: 36)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frostedCircle(enabled: true)
        .accessibilityLabel(controlsOnLeft ? "Put controls on right" : "Put controls on left")
        .help(controlsOnLeft ? "Put controls on right" : "Put controls on left")
    }
}

struct TrackingStatusBannerData {
    let title: String
    let message: String
    let systemImage: String
    let tint: Color

    let buttonTitle: String?
    let buttonRole: ButtonRole?

    init(
        title: String,
        message: String,
        systemImage: String,
        tint: Color,
        buttonTitle: String? = nil,
        buttonRole: ButtonRole? = nil
    ) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.tint = tint
        self.buttonTitle = buttonTitle
        self.buttonRole = buttonRole
    }
}

struct TrackingStatusBanner: View {
    let data: TrackingStatusBannerData
    let buttonAction: (() -> Void)?

    init(
        data: TrackingStatusBannerData,
        buttonAction: (() -> Void)? = nil
    ) {
        self.data = data
        self.buttonAction = buttonAction
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: data.systemImage)
                .foregroundStyle(data.tint)

            VStack(alignment: .leading, spacing: 2) {
                Text(data.title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))

                Text(data.message)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let buttonTitle = data.buttonTitle,
               let buttonAction {
                Button(buttonTitle, role: data.buttonRole) {
                    buttonAction()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface()
    }
}

@MainActor
func trackingStatusBannerData(
    for captureManager: MovesLocationCaptureManager,
    context: TrackingStatusBannerContext
) -> TrackingStatusBannerData? {
    guard captureManager.isLocationTrackingAvailable else { return nil }

    if captureManager.isDemoMode {
        return nil
    }

    if let lastErrorMessage = captureManager.lastErrorMessage {
        return TrackingStatusBannerData(
            title: "Location tracking error",
            message: lastErrorMessage,
            systemImage: "exclamationmark.triangle.fill",
            tint: .red
        )
    }

    if let endsAt = captureManager.temporaryRouteTrackingEndsAt,
       endsAt > .now {
        switch captureManager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            return TrackingStatusBannerData(
                title: "Real route tracking on",
                message: temporaryRouteTrackingBannerMessage(
                    for: captureManager,
                    context: context
                ),
                systemImage: "location.fill.viewfinder",
                tint: MovesPalette.routeTracking,
                buttonTitle: context == .timeline ? "Turn off now" : nil,
                buttonRole: context == .timeline ? .destructive : nil
            )
        case .notDetermined, .denied, .restricted:
            break
        @unknown default:
            break
        }
    }

    if !captureManager.isBackgroundLocationListeningEnabled {
        switch captureManager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            return TrackingStatusBannerData(
                title: "Location tracking is turned off",
                message: "Moves is not listening for visits or significant location changes. Turn it back on in Route Tracking settings.",
                systemImage: "location.slash",
                tint: .secondary
            )
        case .notDetermined, .denied, .restricted:
            break
        @unknown default:
            break
        }
    }

    guard context == .settings else {
        return nil
    }

    switch captureManager.authorizationStatus {
    case .authorizedAlways:
        return TrackingStatusBannerData(
            title: captureManager.trackingStatusText,
            message: "Background tracking is enabled.",
            systemImage: "location.fill",
            tint: MovesPalette.place
        )
    case .authorizedWhenInUse:
        return TrackingStatusBannerData(
            title: captureManager.trackingStatusText,
            message: "Moves can read location while open. Grant Always to keep recording in the background.",
            systemImage: "location.fill",
            tint: MovesPalette.start
        )
    case .notDetermined:
        return TrackingStatusBannerData(
            title: captureManager.trackingStatusText,
            message: "Allow location access to start recording on this device.",
            systemImage: "location.slash",
            tint: .secondary
        )
    case .denied:
        return TrackingStatusBannerData(
            title: captureManager.trackingStatusText,
            message: "Enable location in Settings if you want Moves to record visits and movement.",
            systemImage: "location.slash",
            tint: .secondary
        )
    case .restricted:
        return TrackingStatusBannerData(
            title: captureManager.trackingStatusText,
            message: "This device does not allow location access for Moves.",
            systemImage: "lock.fill",
            tint: .secondary
        )
    @unknown default:
        return TrackingStatusBannerData(
            title: "Unknown location state",
            message: "Moves could not determine the current location permission state.",
            systemImage: "questionmark.circle",
            tint: .secondary
        )
    }
}

@MainActor
private func temporaryRouteTrackingBannerMessage(
    for captureManager: MovesLocationCaptureManager,
    context: TrackingStatusBannerContext
) -> String {
    let durationText = captureManager.temporaryRouteTrackingDuration.availabilityText
    let autoStopText = temporaryRouteTrackingAutoStopText(for: captureManager)

    switch captureManager.authorizationStatus {
    case .authorizedAlways:
        switch context {
        case .timeline:
            return "Frequent GPS updates are enabled \(durationText). Battery use is higher.\(autoStopText)"
        case .settings:
            return "Frequent GPS updates are enabled \(durationText). Battery use is higher and Moves will switch back automatically.\(autoStopText)"
        }
    case .authorizedWhenInUse:
        switch context {
        case .timeline:
            return "Frequent GPS updates are enabled \(durationText) while Moves is open. Battery use is higher. Always is needed for background tracking.\(autoStopText)"
        case .settings:
            return "Frequent GPS updates are enabled \(durationText) while Moves is open. Battery use is higher. Always is needed for background tracking.\(autoStopText)"
        }
    case .notDetermined, .denied, .restricted:
        switch context {
        case .timeline:
            return "Frequent GPS updates are ready once location access is allowed."
        case .settings:
            return "Frequent GPS updates are ready once location access is allowed."
        }
    @unknown default:
        return "Frequent GPS updates are enabled."
    }
}

@MainActor
private func temporaryRouteTrackingAutoStopText(
    for captureManager: MovesLocationCaptureManager
) -> String {
    let stopAtBatteryFifty = captureManager.temporaryRouteTrackingStopsAtFiftyPercentBattery
    let stopInLowPowerMode = captureManager.temporaryRouteTrackingStopsInLowPowerMode
    let batteryThreshold = 0.5.formatted(.percent)

    switch (stopAtBatteryFifty, stopInLowPowerMode) {
    case (true, true):
        return String(localized: " It will also stop if battery reaches \(batteryThreshold) or Low Power Mode turns on.")
    case (true, false):
        return String(localized: " It will also stop if battery reaches \(batteryThreshold).")
    case (false, true):
        return " It will also stop if Low Power Mode turns on."
    case (false, false):
        return ""
    }
}

private struct RouteImportRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
}

private struct VisibleTimelinePage: Identifiable {
    let index: Int
    let day: DayTimeline

    var id: String { day.dayKey }
}

/// Keeps the launch pager independent of the number of DayTimeline records in the store.
/// SwiftData's unbounded @Query used to fetch every day before the first page could scroll.
@MainActor
final class TimelineDayWindowStore: ObservableObject {
    static let pagerWindowSize = 5
    nonisolated static let recentSidebarWindowSize = 60

    struct LaunchQueryCounts: Equatable {
        var initialRecentWindowFetches = 0
        var explicitWindowReloads = 0
        var loadedTodaySelections = 0
    }

    @Published private(set) var pagerDays: [DayTimeline] = []
    @Published private(set) var recentDays: [DayTimeline] = []
    /// Hydrated independently of the bounded pager so Today can publish its first
    /// row while navigation and sidebar metadata are still loading.
    @Published private(set) var todayDay: DayTimeline?
    @Published private(set) var hasOlderDays = false
    @Published private(set) var hasNewerDays = false
    private(set) var launchQueryCounts = LaunchQueryCounts()

    private var modelContext: ModelContext?
    private var navigationWorker: TimelineDayNavigationWorker?
    private let asyncRequestGate = TimelineDayNavigationRequestGate()
    private var initialLoadTask: Task<Void, Never>?

    func loadInitial(using modelContext: ModelContext) async {
        MovesStartupInstrumentation.event("initialTimelineWindowLoadStart")
        let state = MovesStartupInstrumentation.signposter.beginInterval("initialTimelineWindowLoad")
        self.modelContext = modelContext
        // Today must not wait for anything asynchronous.
        hydrateToday(using: modelContext)
        if pagerDays.isEmpty {
            if initialLoadTask == nil {
                launchQueryCounts.initialRecentWindowFetches += 1
                initialLoadTask = Task { @MainActor in
                    defer { initialLoadTask = nil }
                    await reloadLatestInBackground()
                    MovesStartupInstrumentation.event("initialTimelineWindowLoadEnd")
                }
            }
            await initialLoadTask?.value
        }
        MovesStartupInstrumentation.signposter.endInterval("initialTimelineWindowLoad", state)
    }

    private func backgroundNavigationWorker() async -> TimelineDayNavigationWorker? {
        if let navigationWorker { return navigationWorker }
        guard let container = modelContext?.container else { return nil }
        let worker = await makeBackgroundWorker { TimelineDayNavigationWorker(modelContainer: container) }
        if navigationWorker == nil { navigationWorker = worker }
        return navigationWorker
    }

    private func hydrateToday(using modelContext: ModelContext) {
        let todayStart = Calendar.current.startOfDay(for: .now)
        let todayKey = DayTimeline.makeDayKey(for: todayStart)
        let descriptor = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { $0.dayKey == todayKey }
        )
        todayDay = (try? modelContext.fetch(descriptor)).flatMap(Self.preferredDay)
        if todayDay != nil {
            MovesStartupInstrumentation.event("todayTimelineHydrated")
        }
    }

    /// Selects a day already included in the bounded pager without issuing another query.
    @discardableResult
    func selectLoadedDay(dayKey: String) -> Bool {
        guard pagerDays.contains(where: { $0.dayKey == dayKey }) else { return false }
        launchQueryCounts.loadedTodaySelections += 1
        return true
    }

    /// Executes navigation reads on a dedicated SwiftData context. Only the compact
    /// day index crosses the actor boundary; visible models are hydrated by stable key.
    @MainActor
    func reloadLatestInBackground() async {
        guard let worker = await backgroundNavigationWorker(), let modelContext else { return }
        let request = nextAsyncRequest()
        do {
            let result = try await inBackground { [limit = Self.pagerWindowSize, sidebarLimit = Self.recentSidebarWindowSize] in
                try await worker.recentWindowAndDays(limit: limit, sidebarLimit: sidebarLimit)
            }
            guard asyncRequestGate.isCurrent(request) else { return }
            let days = try hydrate(result.window.days, in: modelContext)
            let recent = try hydrate(result.recentDays, in: modelContext)
            guard asyncRequestGate.isCurrent(request) else { return }
            pagerDays = days
            recentDays = recent
            hasOlderDays = result.window.hasOlderDays
            hasNewerDays = result.window.hasNewerDays
        } catch {
            guard asyncRequestGate.isCurrent(request) else { return }
            pagerDays = []
            recentDays = []
            hasOlderDays = false
            hasNewerDays = false
        }
    }

    @MainActor
    func loadWindowInBackground(around date: Date, refreshRecentDays: Bool = false) async -> Bool {
        await loadWindowInBackground(around: date, refreshRecentDays: refreshRecentDays, request: nextAsyncRequest())
    }

    @MainActor
    private func loadWindowInBackground(
        around date: Date,
        refreshRecentDays: Bool,
        request: TimelineDayNavigationRequestGate.Token
    ) async -> Bool {
        guard let worker = await backgroundNavigationWorker(), let modelContext else { return false }
        launchQueryCounts.explicitWindowReloads += 1
        MovesStartupInstrumentation.event("dayTimelineExplicitWindowReload")
        do {
            guard let center = try await inBackground({ try await worker.nearestDay(to: date) }) else { return false }
            guard asyncRequestGate.isCurrent(request) else { return false }
            let window = try await inBackground { [limit = Self.pagerWindowSize] in
                try await worker.window(around: center.dayStart, limit: limit)
            }
            let sidebar = refreshRecentDays
                ? try await inBackground { [limit = Self.recentSidebarWindowSize] in try await worker.newestDays(limit: limit) }
                : nil
            guard asyncRequestGate.isCurrent(request) else { return false }
            let days = try hydrate(window.days, in: modelContext)
            let recent = try sidebar.map { try hydrate($0, in: modelContext) }
            guard asyncRequestGate.isCurrent(request) else { return false }
            pagerDays = days
            if let recent { recentDays = recent }
            hasOlderDays = window.hasOlderDays
            hasNewerDays = window.hasNewerDays
            return !days.isEmpty
        } catch { return false }
    }

    @MainActor
    func loadDayKeyInBackground(_ dayKey: String) async -> Bool {
        let request = nextAsyncRequest()
        guard let worker = await backgroundNavigationWorker() else { return false }
        guard let day = try? await inBackground({ try await worker.day(dayKey: dayKey) }), asyncRequestGate.isCurrent(request) else { return false }
        return await loadWindowInBackground(around: day.dayStart, refreshRecentDays: false, request: request)
    }

    @MainActor
    func loadPlaceDayInBackground(_ placeID: UUID) async -> String? {
        let request = nextAsyncRequest()
        guard let worker = await backgroundNavigationWorker() else { return nil }
        guard let day = try? await inBackground({ try await worker.day(containingPlaceID: placeID) }),
              asyncRequestGate.isCurrent(request),
              await loadWindowInBackground(around: day.dayStart, refreshRecentDays: false, request: request) else { return nil }
        return day.dayKey
    }

    @MainActor
    func loadAdjacentInBackground(older: Bool, preserving dayKey: String) async -> DayTimeline? {
        guard let worker = await backgroundNavigationWorker(), let modelContext,
              let edge = older ? pagerDays.first : pagerDays.last else { return nil }
        let request = nextAsyncRequest()
        do {
            // Fetch one neighbor with an edge-bounded query, then hydrate only that row.
            let probe = try await inBackground { [limit = Self.pagerWindowSize + 2] in
                try await worker.window(around: edge.dayStart, limit: limit)
            }
            let candidate = older
                ? probe.days.last(where: { $0.dayStart < edge.dayStart })
                : probe.days.first(where: { $0.dayStart > edge.dayStart })
            guard let candidate, asyncRequestGate.isCurrent(request) else { return nil }
            let neighbor = try hydrate([candidate], in: modelContext).first
            guard let neighbor, asyncRequestGate.isCurrent(request) else { return nil }
            if older {
                pagerDays.insert(neighbor, at: 0)
                if pagerDays.count > Self.pagerWindowSize { pagerDays.removeLast() }
            } else {
                pagerDays.append(neighbor)
                if pagerDays.count > Self.pagerWindowSize { pagerDays.removeFirst() }
            }
            // The probe is centered on the old edge, so its flags describe the
            // probe's outer bounds. Reconcile those bounds with the pager after
            // insertion and eviction to avoid leaving a stale opposite-edge flag.
            if let first = pagerDays.first, let last = pagerDays.last {
                hasOlderDays = probe.hasOlderDays || (probe.days.first.map { $0.dayStart < first.dayStart } ?? false)
                hasNewerDays = probe.hasNewerDays || (probe.days.last.map { $0.dayStart > last.dayStart } ?? false)
            }
            _ = dayKey // Selection stays key-based while the bounded window slides.
            return neighbor
        } catch { return nil }
    }

    private func nextAsyncRequest() -> TimelineDayNavigationRequestGate.Token {
        asyncRequestGate.begin()
    }

    private func hydrate(_ metadata: [TimelineDayNavigationMetadata], in context: ModelContext) throws -> [DayTimeline] {
        let keys = Set(metadata.map(\.dayKey))
        guard !keys.isEmpty else { return [] }
        let predicate = #Predicate<DayTimeline> { keys.contains($0.dayKey) }
        let models = try context.fetch(FetchDescriptor<DayTimeline>(predicate: predicate))
        // Two devices can each create the same day before they sync, so keys may repeat
        // until `mergeDuplicateDayTimelines` has run.
        let byKey = Dictionary(grouping: models, by: \.dayKey)
        var seen = Set<String>()
        return metadata.compactMap { day in
            guard seen.insert(day.dayKey).inserted else { return nil }
            return byKey[day.dayKey].flatMap(Self.preferredDay)
        }
    }

    /// Shows the copy that holds data while a day still exists twice.
    private static func preferredDay(among days: [DayTimeline]) -> DayTimeline? {
        guard days.count > 1 else { return days.first }
        return days.first(where: \.hasRecordedActivity) ?? days.first
    }

    func refreshToday() {
        if let modelContext { hydrateToday(using: modelContext) }
    }

    /// Replaces every held day after duplicates were merged, because merged copies are deleted.
    func reloadAfterMerge(dayKey: String?) async {
        refreshToday()
        if let dayKey, await loadDayKeyInBackground(dayKey) { return }
        await reloadLatestInBackground()
    }

    func reloadLatest() {
        Task { @MainActor in await reloadLatestInBackground() }
    }

    func reloadPreserving(dayKey: String?) {
        Task { @MainActor in
            if let dayKey, await loadDayKeyInBackground(dayKey) { return }
            await reloadLatestInBackground()
        }
    }

    /// Prefetches beyond the selected page, keeping the selected day stable if the
    /// bounded window has to slide.
    func prefetch(around index: Int) -> Int? {
        guard pagerDays.indices.contains(index) else { return nil }
        let selectedKey = pagerDays[index].dayKey
        Task { @MainActor in
            if index <= 1, hasOlderDays { _ = await loadAdjacentInBackground(older: true, preserving: selectedKey) }
            if let selectedIndex = pagerDays.firstIndex(where: { $0.dayKey == selectedKey }),
               selectedIndex >= pagerDays.count - 2, hasNewerDays {
                _ = await loadAdjacentInBackground(older: false, preserving: selectedKey)
            }
        }
        return index
    }


}

struct ContentView: View {
    @AppStorage(TrackingRouteDisplayMode.storageKey) private var routeDisplayMode: TrackingRouteDisplayMode = .reconstructed
    @EnvironmentObject private var captureManager: MovesLocationCaptureManager
    @EnvironmentObject private var routeFileImporter: RouteFileImporter
    @EnvironmentObject private var importCoordinator: ImportCoordinator
    @EnvironmentObject private var undoController: AppUndoController
    @EnvironmentObject private var cloudDataPresencePublisher: MovesCloudDataPresencePublisher
    @EnvironmentObject private var multiDevicePresenceManager: MultiDevicePresenceManager
    @EnvironmentObject private var importedRouteDataSummary: ImportedRouteDataSummaryStore
    @Environment(\.modelContext) private var modelContext
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var locationServiceSyncManager: LocationServiceSyncManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var selectedDayKey = ""
    @State private var selectedPageIndex = 0
    @StateObject private var timelineWindow = TimelineDayWindowStore()
    @State private var isShowingSettings = false
    @State private var isShowingStatistics = false
    @State private var isShowingRouteTrackingSettings = false
    @State private var isShowingDatePicker = false
    @State private var timelineColumnVisibility = NavigationSplitViewVisibility.all
    @State private var timelineMapSelection: TimelineMapSelection?
    @State private var pendingRouteImportURLs: [URL] = []
    @State private var routeImportFlushTask: Task<Void, Never>?
    @State private var routeImportRequest: RouteImportRequest?
    @State private var droppedRouteImportConfiguration = RouteFileImportConfiguration()
    @State private var isShowingImportQueue = false
    @State private var isFillingSelectedDayGaps = false
    @State private var gapFillResultMessage = ""
    @State private var isShowingGapFillResult = false
    @State private var isConfirmingJourneyReconstruction = false
    @State private var reconstructionDayKey: String?
    @State private var routeImportOpenError: String?
    @State private var isConfirmingDayDeletion = false
    @State private var dayDeletionErrorMessage = ""
    @State private var isShowingDayDeletionError = false
    @StateObject private var timelineScreenshotService = TimelineScreenshotServiceCoordinator()
    @State private var spotlightTask: Task<Void, Never>?
    @State private var widgetSnapshotTask: Task<Void, Never>?
    @State private var lastForegroundDayKey = ""
    @State private var navigationIntentGeneration = 0
    /// Days whose gaps were already filled since their evidence last changed.
    /// Reconstruction runs on the main actor, so paging must not repeat it.
    @State private var gapFilledDayKeys: Set<String> = []

    /// Keep this projection relationship-free. Checking `hasRecordedActivity` here would
    /// materialize every imported place/move/sample collection before the first map frame.
    private var recordedDayTimelines: [DayTimeline] {
        timelineWindow.pagerDays
    }

    private var recordedDaySignature: [String] {
        recordedDayTimelines.map(\.dayKey)
    }

    private var selectedDay: DayTimeline? {
        if !selectedDayKey.isEmpty {
            if let selected = recordedDayTimelines.first(where: { $0.dayKey == selectedDayKey }) {
                return selected
            }
            if selectedDayKey == todayKey {
                return timelineWindow.todayDay
            }
        }
        return recordedDayTimelines.last ?? timelineWindow.todayDay
    }

    private var todayKey: String {
        DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
    }

    /// Before `onAppear` runs, select the newest record so launch never renders an old page.
    /// `MovesApp` creates today's record before the first frame, making this today's index.
    private var displayedPageIndex: Int {
        guard !recordedDayTimelines.isEmpty else { return 0 }
        if let keyedIndex = recordedDayTimelines.firstIndex(where: { $0.dayKey == selectedDayKey }) {
            return keyedIndex
        }
        return recordedDayTimelines.count - 1
    }

    private var pagerSelection: Binding<String> {
        Binding(
            get: { selectedDayKey.isEmpty ? visibleTimelinePages.last?.day.dayKey ?? "" : selectedDayKey },
            set: { newKey in
                guard !newKey.isEmpty else { return }
                selectedDayKey = newKey
            }
        )
    }

    private var canGoOlder: Bool {
        recordedDayTimelines.indices.contains(displayedPageIndex)
            && (displayedPageIndex > 0 || timelineWindow.hasOlderDays)
    }

    private var canGoNewer: Bool {
        recordedDayTimelines.indices.contains(displayedPageIndex)
            && (displayedPageIndex < recordedDayTimelines.count - 1 || timelineWindow.hasNewerDays)
    }

    @MainActor
    private func measureTimelineWindow() {
        let state = TimelinePerformanceInstrumentation.signposter.beginInterval(
            "DayTimeline root query/window",
            "days=\(recordedDayTimelines.count)"
        )
        _ = visibleTimelinePages.count
        TimelinePerformanceInstrumentation.signposter.endInterval(
            "DayTimeline root query/window",
            state
        )
    }

    var body: some View {
        ZStack {
            if usesSplitNavigation {
                timelineSplitWorkspace
            } else {
                NavigationStack {
                    compactTimelineContent
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .background {
            TimelineScreenshotServiceHost(
                coordinator: timelineScreenshotService,
                dayTimeline: selectedDay
            )
        }
        .task {
            // Auxiliary reconciliation starts only after the first Timeline state has
            // had time to become interactive.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, scenePhase == .active else { return }
            importedRouteDataSummary.setProcessingEnabled(true)
        }
        .onAppear {
            measureTimelineWindow()
        }
        .sheet(isPresented: $isShowingSettings) {
            MovesSettingsView(
                dayTimelines: recordedDayTimelines,
                selectedDayKey: selectedDayKey,
                captureManager: captureManager,
                routeFileImporter: routeFileImporter,
                importCoordinator: importCoordinator,
                modelContext: modelContext
            )
        }
        .sheet(isPresented: $isShowingRouteTrackingSettings) {
            RouteTrackingSettingsSheet(captureManager: captureManager)
        }
        .sheet(isPresented: $isShowingDatePicker) {
            datePickerSheet
        }
        .sheet(item: $routeImportRequest) { request in
            RouteFileImportOptionsView(
                configuration: $droppedRouteImportConfiguration,
                actionTitle: request.urls.count == 1 ? "Import Route File" : "Import Route Files",
                actionSystemImage: "square.and.arrow.down"
            ) {
                routeImportRequest = nil
                Task { @MainActor in
                    await Task.yield()
                    if importCoordinator.enqueueRouteFiles(
                        request.urls,
                        configuration: droppedRouteImportConfiguration
                    ) {
                        isShowingImportQueue = true
                    } else {
                        routeImportOpenError = importCoordinator.lastErrorMessage
                            ?? "The route files could not be added to the import queue."
                    }
                }
            }
        }
        .sheet(isPresented: $isShowingImportQueue) {
            ImportQueueView(coordinator: importCoordinator) { _ in
                importCoordinator.resumeRouteImport()
            } onPause: { _ in
                importCoordinator.pauseRouteImport()
            } onCancel: { _ in
                importCoordinator.cancelRouteImport()
            }
            .presentationDetents([.medium, .large])
        }
        .alert(
            "Use this device for tracking?",
            isPresented: $multiDevicePresenceManager.shouldChooseLocationRole
        ) {
            Button("Enable tracking") {
                multiDevicePresenceManager.choose(.tracking, captureManager: captureManager)
            }
            Button("Not Now") {
                multiDevicePresenceManager.choose(.management, captureManager: captureManager)
            }
        } message: {
            Text(multiDevicePresenceManager.promptMessage)
        }
        .confirmationDialog("Reconstruct Day?", isPresented: $isConfirmingJourneyReconstruction, titleVisibility: .visible) {
            Button("Reconstruct Day") { reconstructSelectedDay() }
            Button(role: .cancel) {}
        } message: {
            Text("Re-evaluate automatic movements and inferred stops using saved location and available motion evidence. Existing automatic routes may be replaced. Original fixes, manual edits, comments, imported routes, and Health routes are preserved. Sparse evidence may remain unknown. Railway matching can send map areas to OpenStreetMap via Overpass; for a long trip these are small areas that roughly show its course. Timestamps and device identifiers are not sent.")
        }
        .alert("Repair Timeline", isPresented: $isShowingGapFillResult) {
        } message: {
            Text(gapFillResultMessage)
        }
        .alert(
            "Couldn’t Import Route Files",
            isPresented: Binding(
                get: { routeImportOpenError != nil },
                set: { if !$0 { routeImportOpenError = nil } }
            )
        ) {
        } message: {
            Text(routeImportOpenError ?? "The route file could not be opened.")
        }
        .confirmationDialog("Delete Day?", isPresented: $isConfirmingDayDeletion, titleVisibility: .visible) {
            Button("Delete Day", role: .destructive) { deleteSelectedDay() }
            Button(role: .cancel) {}
        } message: {
            Text("This removes all places, moves, and location samples for the selected day. After a time zone change, this can include entries shown on a neighboring day, or leave some shown here. You can undo the deletion afterwards.")
        }
        .alert("Could Not Delete", isPresented: $isShowingDayDeletionError) {
        } message: {
            Text(dayDeletionErrorMessage)
        }
        .task {
            // Do not derive these maintenance triggers from the complete timeline. A bulk
            // import can contain tens of thousands of related records, and evaluating a
            // body-level signature would materialize and sort all of them on the main actor.
            for await notification in TimelineNotificationCoalescer.events(
                named: .movesLocationSamplesDidChange
            ) {
                guard !Task.isCancelled else { return }
                if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                    gapFilledDayKeys.subtract(affectedDayKeys)
                    for dayKey in affectedDayKeys {
                        TimelinePresentationCacheInvalidator.invalidate(dayKey: dayKey)
                    }
                    if affectedDayKeys.contains(selectedDayKey) {
                        timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                    }
                } else {
                    gapFilledDayKeys.removeAll()
                    TimelinePresentationCacheInvalidator.invalidateAll()
                    timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                }
                cloudDataPresencePublisher.publishSoon()
            }
        }
        .task {
            // Imported data is committed in batches. The importer emits this notification
            // once the batch has reached its durable completion point, so the index is rebuilt
            // once per import instead of once per SwiftData refresh.
            for await _ in NotificationCenter.default.notifications(
                named: .movesImportedRouteDataDidChange
            ) {
                guard !Task.isCancelled else { return }
                TimelinePresentationCacheInvalidator.invalidateAll()
                timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                cloudDataPresencePublisher.publishSoon()
            }
        }
        .task {
            // CloudKit imports can finish after the selected page has already loaded an
            // empty local snapshot. Refresh only after the import transaction reports
            // success so a cold launch cannot leave that temporary snapshot on screen.
            for await _ in NotificationCenter.default.notifications(
                named: .movesCloudKitImportObserved
            ) {
                guard !Task.isCancelled else { return }
                gapFilledDayKeys.removeAll()
                TimelinePresentationCacheInvalidator.invalidateAll()
                timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                cloudDataPresencePublisher.publishSoon()
            }
        }
        .task {
            for await notification in TimelineNotificationCoalescer.events(
                named: .movesVisitedPlaceDidChange
            ) {
                guard !Task.isCancelled else { return }
                let objectIDs = notification.userInfo?["objectIDs"] as? [String] ?? []
                VisitedPlaceSpotlightStateStore.enqueue(objectIDs.compactMap(UUID.init(uuidString:)))
                if objectIDs.isEmpty, let id = notification.object as? UUID {
                    VisitedPlaceSpotlightStateStore.enqueue([id])
                }
                if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                    for dayKey in affectedDayKeys {
                        TimelinePresentationCacheInvalidator.invalidate(dayKey: dayKey)
                    }
                    if affectedDayKeys.contains(selectedDayKey) {
                        timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                    }
                } else {
                    TimelinePresentationCacheInvalidator.invalidateAll()
                    timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                }
                refreshSpotlightIndex()
            }
        }
        .task {
            for await notification in TimelineNotificationCoalescer.events(
                named: .movesMoveDataDidChange
            ) {
                guard !Task.isCancelled else { return }
                if let affectedDayKeys = TimelineNotificationCoalescer.affectedDayKeys(in: notification) {
                    for dayKey in affectedDayKeys {
                        TimelinePresentationCacheInvalidator.invalidate(dayKey: dayKey)
                    }
                    if affectedDayKeys.contains(selectedDayKey) {
                        timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                    }
                } else {
                    TimelinePresentationCacheInvalidator.invalidateAll()
                    timelineWindow.reloadPreserving(dayKey: selectedDayKey)
                }
                cloudDataPresencePublisher.publishSoon()
            }
        }
        .onAppear {
            let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
            lastForegroundDayKey = todayKey
            modelContext.undoManager = undoController.manager
        }
        .task {
            await loadInitialTimeline()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await MovesStartupMilestone.waitForFirstTimelineInteractive()
            await MovesStartupMilestone.waitForDeferredMaintenanceComplete()
            guard !Task.isCancelled, scenePhase == .active else { return }
            MovesStartupInstrumentation.event("deferredTimelineMaintenanceStart")
            await repairRecentMoveGapsIfNeeded()
            await repairDuplicateDayTimelinesIfNeeded()
            refreshSpotlightIndex()
            publishWidgetSnapshot(periods: Set(TimelineWidgetPeriod.allCases))
            cloudDataPresencePublisher.publishSoon()
            MovesStartupInstrumentation.event("deferredTimelineMaintenanceEnd")
            do {
                try await RawDataRetention.deleteOldRawData(
                    in: modelContext.container,
                    uploadedThrough: locationServiceSyncManager.automaticUploadsCompleteThrough
                )
            } catch {
                print("Old raw data not deleted: \(error.localizedDescription)")
            }
        }
        .onChange(of: recordedDaySignature) { _, _ in
            syncSelectedDayIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active {
                publishWidgetSnapshot(periods: Set(TimelineWidgetPeriod.allCases))
                importedRouteDataSummary.setProcessingEnabled(false)
                spotlightTask?.cancel()
                spotlightTask = nil
                return
            }
            importedRouteDataSummary.setProcessingEnabled(true)
            if !showNewDayIfNeeded(), !selectedDayKey.isEmpty, selectedDayKey == lastForegroundDayKey {
                captureManager.requestLocationFixForTodayTimeline()
            }
        }
        .task {
            // Midnight, or a time zone change, while the app stays open.
            for await _ in NotificationCenter.default.notifications(named: .NSCalendarDayChanged) {
                guard !Task.isCancelled else { return }
                // `scenePhase` would keep the value it had when this task started.
                if UIApplication.shared.applicationState == .active { showNewDayIfNeeded() }
            }
        }
        .onOpenURL(perform: handleDeepLink)
        .dropDestination(for: RouteFileDropItem.self) { items, _ in
            enqueueRouteImport(items.map(\.url))
        }
        .task(id: selectedDayKey) {
            let dayKey = selectedDayKey
            guard !dayKey.isEmpty, !gapFilledDayKeys.contains(dayKey),
                  VisitGapFillingSettings.isEnabled(), !hasDeletedRawData(dayKey: dayKey) else { return }
            await MovesStartupMilestone.waitForFirstTimelineInteractive()
            // Let paging settle: swiping past a day must not reconstruct it.
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            gapFilledDayKeys.insert(dayKey)
            _ = await captureManager.fillVisitGaps(onDayWithKey: dayKey)
        }
        .onChange(of: selectedDayKey) { oldKey, newKey in
            handleSelectedDayChange(from: oldKey, to: newKey)
        }
        .overlay {
            ShakeToUndoDetector(undoManager: undoController.manager) {
                handleShakeToUndo()
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .accessibilityHidden(true)
        }
        .focusedSceneValue(
            \.movesCommandActions,
            MovesCommandActions(
                showSettings: { isShowingSettings = true },
                chooseDate: { isShowingDatePicker = true },
                selectToday: { openCurrentDay() },
                selectOlderDay: selectOlderDay,
                selectNewerDay: selectNewerDay,
                canSelectOlderDay: canGoOlder,
                canSelectNewerDay: canGoNewer
            )
        )
    }

    private var usesSplitNavigation: Bool {
        horizontalSizeClass == .regular
    }

    private var timelineSplitWorkspace: some View {
        NavigationSplitView(columnVisibility: $timelineColumnVisibility) {
            recentDatesSidebar
        } detail: {
            NavigationStack {
                compactTimelineContent
            }
        }
        .navigationSplitViewStyle(.balanced)
    }

    private var recentDatesSidebar: some View {
        List(selection: daySidebarSelection) {
            Section("Recent Dates") {
                ForEach(recentDayTimelines) { day in
                    DaySidebarRow(day: day)
                        .tag(day.dayKey)
                        .dayContextMenu(day)
                }
            }
        }
        .navigationTitle("Moves")
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 190, ideal: 240, max: 320)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isShowingDatePicker = true
                } label: {
                    Label("Choose Date", systemImage: "calendar")
                }
            }
        }
    }

    private var recentDayTimelines: [DayTimeline] {
        timelineWindow.recentDays
    }

    private var daySidebarSelection: Binding<String?> {
        Binding(
            get: { selectedDayKey.isEmpty ? nil : selectedDayKey },
            set: { selectedDayKey = $0 ?? selectedDayKey }
        )
    }

    private var compactTimelineContent: some View {
        ZStack {
            background

            VStack(spacing: 12) {
                if captureManager.isLocationTrackingAvailable {
                    if let trackingPermissionPrompt {
                        trackingPermissionBanner(trackingPermissionPrompt)
                            .safeAreaPadding(.horizontal, 14)
                    }

                    if let bannerData = trackingStatusBannerData(
                        for: captureManager,
                        context: .timeline
                    ) {
                        TrackingStatusBanner(
                            data: bannerData,
                            buttonAction: {
                                captureManager.disableTemporaryRouteTracking()
                            }
                        )
                        .safeAreaPadding(.horizontal, 14)
                    }
                }

                if visibleTimelinePages.isEmpty {
                    emptyState
                        .safeAreaPadding(.horizontal, 14)
                } else {
                    dayHeader
                        .safeAreaPadding(.horizontal, 14)
                        .padding(.top, 10)

                    // Keep one pager hierarchy from the first frame. Today is supplied
                    // by the fast launch query while the bounded navigation window is
                    // still hydrating, so its page identity survives that hand-off.
                    TabView(selection: pagerSelection) {
                        ForEach(visibleTimelinePages) { page in
                            DayTimelinePage(
                                dayTimeline: page.day,
                                isActive: page.day.dayKey == selectedDay?.dayKey,
                                mapSelection: $timelineMapSelection
                            )
                            .tag(page.day.dayKey)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .ignoresSafeArea(.container, edges: .bottom)
                }
            }
        }
        .navigationTitle("Moves")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if usesPhoneToolbar {
                ToolbarItem(placement: .topBarLeading) {
                    settingsToolbarButton
                }

                ToolbarItem(placement: .topBarTrailing) {
                    phoneOverflowMenu
                }
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    settingsToolbarButton
                }

                ToolbarItem(placement: .topBarTrailing) {
                    statisticsToolbarLink
                }

                ToolbarItem(placement: .topBarTrailing) {
                    ImportQueueToolbarButton(
                        coordinator: importCoordinator,
                        isPresented: $isShowingImportQueue
                    )
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        rawFixesToolbarToggle
                    } label: {
                        Label("Map", systemImage: "map")
                    }
                    .help("Map display options")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    fillGapsToolbarButton
                }

                ToolbarItem(placement: .topBarTrailing) {
                    deleteDayToolbarButton
                }

            }

            if captureManager.isLocationTrackingAvailable {
                ToolbarItem(placement: .topBarTrailing) {
                    preciseLocationToolbarButton
                }

                ToolbarItem(placement: .topBarTrailing) {
                    routeTrackingToolbarButton
                }
            }
        }
        .navigationDestination(isPresented: $isShowingStatistics) {
            MovesStatisticsSearchView(
                dayTimelines: recordedDayTimelines,
                initialDate: selectedDay?.dayStart ?? .now,
                onSelectDay: { date in
                    jumpToDate(date)
                    isShowingStatistics = false
                }
            )
        }
    }

    /// The window store already bounds the pager. Keeping this projection separate makes the
    /// eager page construction explicit and prevents a future root query from reintroducing
    /// an all-history launch cost.
    private var visibleTimelinePages: [VisibleTimelinePage] {
        if !recordedDayTimelines.isEmpty {
            return recordedDayTimelines.enumerated().map { index, day in
                VisibleTimelinePage(index: index, day: day)
            }
        }
        if let todayDay = timelineWindow.todayDay {
            return [VisibleTimelinePage(index: 0, day: todayDay)]
        }
        return []
    }

    private var usesPhoneToolbar: Bool {
        #if canImport(UIKit)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    private var settingsToolbarButton: some View {
        Button {
            isShowingSettings = true
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .keyboardShortcut(",", modifiers: .command)
        .help("Settings")
    }

    private var statisticsToolbarLink: some View {
        Button {
            isShowingStatistics = true
        } label: {
            Label("Statistics & Share", systemImage: "chart.bar.xaxis")
        }
        .help("Statistics & Share")
    }

    private var rawFixesToolbarToggle: some View {
        Toggle(isOn: showsRawFixes) {
            Label("Show Raw Location Fixes", systemImage: "mappin.and.ellipse")
        }
        .help("Show the individual location fixes iOS delivered on the map")
    }

    private var showsRawFixes: Binding<Bool> {
        Binding(
            get: { routeDisplayMode == .rawOSLocationFixes },
            set: { routeDisplayMode = $0 ? .rawOSLocationFixes : .reconstructed }
        )
    }

    private var fillGapsToolbarButton: some View {
        Menu {
            Button { fillGapsOnSelectedDay() } label: {
                Label("Fill Missing Moves", systemImage: "wand.and.stars")
            }
            Button {
                reconstructionDayKey = selectedDay?.dayKey
                isConfirmingJourneyReconstruction = true
            } label: {
                Label("Reconstruct from Recorded Fixes…", systemImage: "arrow.triangle.2.circlepath")
            }
        } label: {
            if isFillingSelectedDayGaps {
                ProgressView().controlSize(.small)
            } else {
                Label("Repair Timeline", systemImage: "wand.and.stars")
            }
        }
        .disabled(isFillingSelectedDayGaps || selectedDay == nil)
        .help("Fill missing moves or reconstruct the selected day from saved fixes")
    }

    private var deleteDayToolbarButton: some View {
        Button(role: .destructive) {
            isConfirmingDayDeletion = true
        } label: {
            Label("Delete Day", systemImage: "trash")
        }
        .disabled(selectedDay == nil)
        .help("Delete all data for the selected day")
    }

    private var routeTrackingToolbarButton: some View {
        RouteTrackingToolbarButton(
            endsAt: captureManager.temporaryRouteTrackingEndsAt,
            authorizationStatus: captureManager.authorizationStatus,
            tapAction: {
                isShowingRouteTrackingSettings = true
            },
            longPressAction: {
                captureManager.enableTemporaryRouteTracking(
                    duration: captureManager.temporaryRouteTrackingDuration
                )
            }
        )
    }

    private var phoneOverflowMenu: some View {
        Menu {
            statisticsToolbarLink

            ImportQueueToolbarButton(
                coordinator: importCoordinator,
                isPresented: $isShowingImportQueue
            )

            rawFixesToolbarToggle
            fillGapsToolbarButton
            deleteDayToolbarButton
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
        .help("More actions")
    }

    private var preciseLocationToolbarButton: some View {
        Button {
            captureManager.recordPreciseLocationSample()
        } label: {
            if captureManager.isRecordingPreciseLocationSample {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Recording location sample")
            } else {
                Label("Record Location Sample", systemImage: "location.circle")
            }
        }
        .labelStyle(.iconOnly)
        .disabled(captureManager.isRecordingPreciseLocationSample)
        .help("Record one precise location sample")
    }

    private var background: some View {
        LinearGradient(
            colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    private func trackingPermissionBanner(_ prompt: TrackingPermissionPrompt) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "location.circle.fill")
                .foregroundStyle(MovesPalette.start)

            VStack(alignment: .leading, spacing: 2) {
                Text(prompt.title)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))

                Text(prompt.message)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let buttonTitle = prompt.buttonTitle,
               let action = prompt.action {
                Button(buttonTitle) {
                    performTrackingPromptAction(action)
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .panelSurface()
    }

    private var dayHeader: some View {
        HStack(spacing: 10) {
            Button {
                selectOlderDay()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .frostedCircle(enabled: canGoOlder)
            .hoverEffect(.highlight)
            .disabled(!canGoOlder)

            VStack(spacing: 2) {
                if let selectedDay {
                    Button {
                        isShowingDatePicker = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(selectedDay.displayDate, format: .dateTime.weekday(.wide).day().month(.wide))
                }
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.primary.opacity(0.92))
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)

                }
            }
            .frame(maxWidth: .infinity)

            Button {
                selectNewerDay()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .frostedCircle(enabled: canGoNewer)
            .hoverEffect(.highlight)
            .disabled(!canGoNewer)
        }
        .padding(.horizontal, 4)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "location.slash.circle")
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(.secondary)

            Text("No timeline yet")
                .font(.system(size: 18, weight: .bold, design: .rounded))

            Text("Keep Moves running in the background. Visits and movement segments appear as iOS records them.")
                .font(.system(size: 14, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .panelSurface()
    }

    private var trackingPermissionPrompt: TrackingPermissionPrompt? {
        guard captureManager.isLocationTrackingAvailable else { return nil }

        if captureManager.isDemoMode {
            return nil
        }

        // Location permission is only relevant after the user has opted this
        // device into tracking.
        guard captureManager.isTrackingRoleDecided,
              captureManager.isBackgroundLocationListeningEnabled else {
            return nil
        }

        switch captureManager.authorizationStatus {
        case .notDetermined:
            return TrackingPermissionPrompt(
                title: "Enable location tracking",
                message: "Moves needs location access to record your timeline. We will ask for While Using first, then immediately request Always for background tracking.",
                buttonTitle: "Allow Location Access",
                action: .requestAuthorization
            )
        case .authorizedWhenInUse:
            return TrackingPermissionPrompt(
                title: "Allow Always for background tracking",
                message: "We can already read your location while the app is open. Tap below to switch to Always so Moves can keep recording in the background.",
                buttonTitle: "Continue to Always",
                action: .requestAuthorization
            )
        case .denied:
            return TrackingPermissionPrompt(
                title: "Location access is off",
                message: "Moves needs location access to record visits and movement. Open Settings to allow it.",
                buttonTitle: "Open Settings",
                action: .openSettings
            )
        case .restricted:
            return TrackingPermissionPrompt(
                title: "Location access is restricted",
                message: "This device does not allow location access for Moves.",
                buttonTitle: nil,
                action: nil
            )
        case .authorizedAlways:
            return nil
        @unknown default:
            return nil
        }
    }

    private func performTrackingPromptAction(_ action: TrackingPromptAction) {
        switch action {
        case .requestAuthorization:
            captureManager.requestTrackingAuthorization()
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) {
                openURL(url)
            }
        }
    }

    private func loadInitialTimeline() async {
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }
        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        let initialNavigationIntent = navigationIntentGeneration
        await timelineWindow.loadInitial(using: modelContext)
        guard !Task.isCancelled else { return }
        // An early deep link or explicit navigation may have started while the
        // pager/sidebar window was loading. Preserve that newer intent.
        guard initialNavigationIntent == navigationIntentGeneration else { return }
        if timelineWindow.selectLoadedDay(dayKey: todayKey) {
            selectDay(dayKey: todayKey)
            MovesStartupInstrumentation.event("todaySelectedFromInitialWindow")
        } else {
            // Runtime preparation has already checked/created today's row. Only query
            // again when the bounded initial window genuinely did not contain it.
            openCurrentDay(checkTodayExists: false, recordsNavigationIntent: false)
        }
    }

    private func handleSelectedDayChange(from oldKey: String, to newKey: String) {
        timelineMapSelection = nil
        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        if scenePhase == .active, newKey == todayKey, oldKey != todayKey {
            captureManager.requestLocationFixForTodayTimeline()
        }
        if let index = recordedDayTimelines.firstIndex(where: { $0.dayKey == newKey }) {
            selectedPageIndex = index
            _ = timelineWindow.prefetch(around: index)
            return
        }

        Task { @MainActor in
            let loadedDay = await timelineWindow.loadDayKeyInBackground(newKey)
            guard loadedDay,
                  let index = recordedDayTimelines.firstIndex(where: { $0.dayKey == newKey }) else { return }
            selectedPageIndex = index
        }
    }

    private func openCurrentDay(
        checkTodayExists: Bool = true,
        recordsNavigationIntent: Bool = true
    ) {
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }

        if recordsNavigationIntent {
            navigationIntentGeneration &+= 1
        }

        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: .now)
        let todayKey = DayTimeline.makeDayKey(for: todayStart)

        if scenePhase == .active, selectedDayKey == todayKey {
            captureManager.requestLocationFixForTodayTimeline()
        }

        if timelineWindow.selectLoadedDay(dayKey: todayKey) {
            selectDay(dayKey: todayKey)
            MovesStartupInstrumentation.event("todaySelectedFromLoadedWindow")
            return
        }

        let lookupState = MovesStartupInstrumentation.signposter.beginInterval("currentDayFallbackLookup")
        if checkTodayExists {
            ensureCurrentDayExists()
        }
        Task { @MainActor in
            _ = await timelineWindow.loadWindowInBackground(around: todayStart, refreshRecentDays: true)
            MovesStartupInstrumentation.signposter.endInterval("currentDayFallbackLookup", lookupState)
            #if targetEnvironment(macCatalyst)
            // Catalyst is a review/import client. Never manufacture placeholder records while
            // CloudKit is still populating a fresh local store.
            if let todayIndex = recordedDayTimelines.firstIndex(where: { $0.dayKey == todayKey }) {
                selectDay(dayKey: todayKey, index: todayIndex)
            } else if let latestIndex = recordedDayTimelines.indices.last {
                selectDay(dayKey: recordedDayTimelines[latestIndex].dayKey, index: latestIndex)
            }
            #else
            if let todayIndex = recordedDayTimelines.firstIndex(where: { $0.dayKey == todayKey }) {
                selectDay(dayKey: todayKey, index: todayIndex)
            } else if let latestIndex = recordedDayTimelines.indices.last {
                selectDay(dayKey: recordedDayTimelines[latestIndex].dayKey, index: latestIndex)
            }
            #endif
        }
    }

    private func selectDay(dayKey: String, index: Int? = nil) {
        selectedDayKey = dayKey
        if let index {
            selectedPageIndex = index
        } else if let loadedIndex = recordedDayTimelines.firstIndex(where: { $0.dayKey == dayKey }) {
            selectedPageIndex = loadedIndex
        }
    }

    /// Creates today's record when lifecycle services need it without changing the user's
    /// current timeline selection. Initial launch and explicit “Today” actions still call
    /// `openCurrentDay()` to select it intentionally.
    private func ensureCurrentDayExists() {
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }

        #if targetEnvironment(macCatalyst)
        return
        #else
        let todayStart = Calendar.current.startOfDay(for: .now)
        let todayKey = DayTimeline.makeDayKey(for: todayStart)
        MovesStartupInstrumentation.event("currentDayLookup")
        var descriptor = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { day in
                day.dayKey == todayKey
            }
        )
        descriptor.fetchLimit = 1
        guard (try? modelContext.fetch(descriptor).isEmpty) == true else { return }

        modelContext.insert(DayTimeline(dayStart: todayStart))
        do {
            try modelContext.save()
            MovesStartupInstrumentation.event("currentDayCreated")
        } catch {
            print("Failed to create day timelines: \(error.localizedDescription)")
        }
        #endif
    }

    /// Adds today once the date has changed, and moves there if yesterday was open as "today".
    @discardableResult
    private func showNewDayIfNeeded() -> Bool {
        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        guard !lastForegroundDayKey.isEmpty, lastForegroundDayKey != todayKey else { return false }
        ensureCurrentDayExists()
        timelineWindow.refreshToday()
        if selectedDayKey == lastForegroundDayKey {
            openCurrentDay(checkTodayExists: false)
        } else {
            // The day being viewed stays open; today becomes reachable from it.
            timelineWindow.reloadPreserving(dayKey: selectedDayKey)
        }
        lastForegroundDayKey = todayKey
        return true
    }

    private func repairDuplicateDayTimelinesIfNeeded() async {
        let container = modelContext.container
        let hasDuplicates = await inBackground(priority: .utility) {
            var descriptor = FetchDescriptor<DayTimeline>()
            descriptor.propertiesToFetch = [\.dayKey]
            guard let days = try? ModelContext(container).fetch(descriptor) else { return false }
            return Set(days.map(\.dayKey)).count < days.count
        }
        guard hasDuplicates else { return }

        do {
            let repository = SwiftDataTimelineRepository(modelContext: modelContext)
            guard try repository.mergeDuplicateDayTimelines() > 0 else { return }
            TimelinePresentationCacheInvalidator.invalidateAll()
            await timelineWindow.reloadAfterMerge(dayKey: selectedDayKey)
        } catch {
            print("Failed to merge duplicate day timelines: \(error.localizedDescription)")
        }
    }

    /// Summarises today, this week and month (and optionally the year and all time) for the
    /// Moves Today widget, independent of the day currently shown in the timeline.
    private func publishWidgetSnapshot(
        periods: Set<TimelineWidgetPeriod> = [.today, .week, .month]
    ) {
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }

        // Long periods read the whole history, so this runs off the main thread, one update
        // after another. The summary reads the store, so it needs edits not saved yet.
        if modelContext.hasChanges { try? modelContext.save() }
        let container = modelContext.container
        let previous = widgetSnapshotTask
        // Lets the update that starts when Moves is closed finish.
        let activity = BackgroundActivity(name: "Widget summaries")
        widgetSnapshotTask = Task {
            await previous?.value
            let snapshots = await inBackground(priority: .utility) {
                Self.widgetSnapshots(for: periods, in: container)
            }
            TimelineWidgetSnapshotStore.savePeriods(snapshots)
            activity.end()
        }
    }

    nonisolated private static func widgetSnapshots(
        for periods: Set<TimelineWidgetPeriod>,
        in container: ModelContainer
    ) -> [TimelineWidgetPeriod: TimelineWidgetSnapshot] {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let calendar = Calendar.current
        let now = Date.now
        var snapshots: [TimelineWidgetPeriod: TimelineWidgetSnapshot] = [:]

        for period in periods {
            let start: Date?
            let title: String
            switch period {
            case .today:
                start = calendar.startOfDay(for: now)
                title = now.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
            case .week:
                start = calendar.dateInterval(of: .weekOfYear, for: now)?.start
                title = "This week"
            case .month:
                start = calendar.dateInterval(of: .month, for: now)?.start
                title = "This month"
            case .year:
                start = calendar.dateInterval(of: .year, for: now)?.start
                title = now.formatted(.dateTime.year())
            case .total:
                start = nil
                title = "All time"
            }

            var descriptor = FetchDescriptor<DayTimeline>(sortBy: [SortDescriptor(\.dayStart)])
            if let start {
                descriptor.predicate = #Predicate { $0.dayStart >= start }
            }
            guard let days = try? context.fetch(descriptor) else { continue }

            snapshots[period] = .make(
                from: days,
                dayKey: DayTimeline.makeDayKey(for: now),
                title: title
            )
        }

        return snapshots
    }

    private func fillGapsOnSelectedDay() {
        guard let selectedDay, !isFillingSelectedDayGaps else { return }
        guard !explainDeletedRawData(dayKey: selectedDay.dayKey) else { return }
        isFillingSelectedDayGaps = true

        Task { @MainActor in
            let filledGapCount = await captureManager.fillVisitGaps(onDayWithKey: selectedDay.dayKey)
            isFillingSelectedDayGaps = false
            gapFillResultMessage = filledGapCount == 0
                ? "No missing moves were found on this day."
                : "Filled \(filledGapCount) missing move\(filledGapCount == 1 ? "" : "s") on this day."
            isShowingGapFillResult = true
            publishWidgetSnapshot()
            cloudDataPresencePublisher.publishSoon()
        }
    }

    private func hasDeletedRawData(dayKey: String) -> Bool {
        RawDataRetention.isDeleted(dayKey: dayKey)
            && recordedDayTimelines.contains { $0.dayKey == dayKey && !($0.places.isEmpty && $0.moves.isEmpty) }
    }

    private func explainDeletedRawData(dayKey: String) -> Bool {
        guard hasDeletedRawData(dayKey: dayKey) else { return false }
        gapFillResultMessage = "The raw data of this day was deleted after \(RawDataRetention.days) days, so its trips can no longer be rebuilt. The existing places and trips stay as they are."
        isShowingGapFillResult = true
        return true
    }

    private func reconstructSelectedDay() {
        guard let dayKey = reconstructionDayKey, !isFillingSelectedDayGaps else { return }
        guard !explainDeletedRawData(dayKey: dayKey) else { return }
        isFillingSelectedDayGaps = true
        Task { @MainActor in
            defer { isFillingSelectedDayGaps = false }
            do {
                let changed = try await captureManager.reconstructDay(onDayWithKey: dayKey, replacingExisting: true)
                gapFillResultMessage = changed == 0
                    ? "Reconstruction finished using the saved evidence. Original fixes and protected records were preserved."
                    : "Reconstructed \(changed) movement segment\(changed == 1 ? "" : "s") from recorded evidence."
                if captureManager.reconstructionHasProvisionalModes {
                    gapFillResultMessage += " Some transport modes remain uncertain. Railway data may be unavailable or ambiguous."
                }
                publishWidgetSnapshot()
                cloudDataPresencePublisher.publishSoon()
            } catch {
                gapFillResultMessage = "Could not reconstruct the day: \(error.localizedDescription)"
            }
            isShowingGapFillResult = true
        }
    }

    @MainActor
    private func repairRecentMoveGapsIfNeeded() async {
        guard VisitGapFillingSettings.isEnabled() else { return }

        // Repair the window visible in the reported regression without turning launch into
        // a full-history migration. Each repair is idempotent and future visits are handled
        // immediately by DefaultTimelineAssembler.
        let recentDayKeys = recordedDayTimelines.suffix(2).map(\.dayKey)
        for dayKey in recentDayKeys where !hasDeletedRawData(dayKey: dayKey) {
            guard !Task.isCancelled else { return }
            _ = await captureManager.fillVisitGaps(onDayWithKey: dayKey)
        }
    }

    private func refreshSpotlightIndex() {
        guard scenePhase == .active, spotlightTask == nil else { return }
        let container = modelContext.container
        spotlightTask = Task(priority: .utility) { @MainActor in
            do {
                // Search indexing is auxiliary and can contend with SwiftData while the
                // first day's map is being assembled. Give the launch UI a head start.
                try await Task.sleep(for: .seconds(2))
                try Task.checkCancellation()
                while importedRouteDataSummary.isRefreshing {
                    try await Task.sleep(for: .milliseconds(250))
                    try Task.checkCancellation()
                }
                let worker = await makeBackgroundWorker(priority: .utility) {
                    VisitedPlaceSpotlightWorker(modelContainer: container)
                }
                if VisitedPlaceSpotlightStateStore.needsBootstrap {
                    try await VisitedPlaceSpotlightIndexer.beginFullRebuild()
                    var cursor: Date?
                    repeat {
                        try Task.checkCancellation()
                        let page = try await inBackground(priority: .utility) { [cursor] in
                            try await worker.entitiesPage(afterArrivalDate: cursor, limit: 250)
                        }
                        try await VisitedPlaceSpotlightIndexer.index(page.entities)
                        cursor = page.nextArrivalDate
                        if !page.hasMore { break }
                    } while cursor != nil
                    VisitedPlaceSpotlightStateStore.completeBootstrap()
                } else {
                    let dirtyIDs = VisitedPlaceSpotlightStateStore.pendingIDs(limit: 250)
                    guard !dirtyIDs.isEmpty else {
                        self.spotlightTask = nil
                        return
                    }
                    let entities = try await inBackground(priority: .utility) { try await worker.entities(ids: dirtyIDs) }
                    try await VisitedPlaceSpotlightIndexer.delete(ids: dirtyIDs)
                    try await VisitedPlaceSpotlightIndexer.index(entities)
                    VisitedPlaceSpotlightStateStore.remove(dirtyIDs)
                }
            } catch {
                // Spotlight is auxiliary; timeline rendering must not depend on it.
            }
            self.spotlightTask = nil
        }
    }

    private func handleDeepLink(_ url: URL) {
        if url.isFileURL {
            QuickLookRoutePreviewCacheWarmup.warm(url: url)
            if let stagedURL = RouteFileImporter.copyDroppedItem(at: url) {
                enqueueRouteImport([stagedURL])
            } else {
                routeImportOpenError = "\(url.lastPathComponent) could not be opened."
            }
            return
        }

        guard url.scheme?.lowercased() == "moves" else { return }

        switch url.host?.lowercased() {
        case "today":
            openCurrentDay()
        case "tracking":
            if captureManager.isLocationTrackingAvailable {
                isShowingRouteTrackingSettings = true
            }
        case "place":
            guard let identifier = url.pathComponents.dropFirst().first,
                  let placeID = UUID(uuidString: identifier) else { return }

            navigationIntentGeneration &+= 1
            Task { @MainActor in
                guard let dayKey = await timelineWindow.loadPlaceDayInBackground(placeID),
                      let dayIndex = recordedDayTimelines.firstIndex(where: { $0.dayKey == dayKey }) else { return }
                selectedPageIndex = dayIndex
                selectedDayKey = dayKey
            }
        default:
            break
        }
    }

    private func enqueueRouteImport(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingRouteImportURLs.append(contentsOf: urls)
        routeImportFlushTask?.cancel()
        routeImportFlushTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let urls = pendingRouteImportURLs
            guard !urls.isEmpty else { return }
            pendingRouteImportURLs.removeAll()
            droppedRouteImportConfiguration = RouteFileImportConfiguration()
            routeImportRequest = RouteImportRequest(urls: urls)
        }
    }

    private func syncSelectedDayIfNeeded() {
        guard !recordedDayTimelines.isEmpty else {
            selectedPageIndex = 0
            selectedDayKey = ""
            return
        }

        if selectedDayKey.isEmpty {
            selectedPageIndex = recordedDayTimelines.count - 1
            selectedDayKey = recordedDayTimelines[selectedPageIndex].dayKey
            return
        }

        if let selectedIndex = recordedDayTimelines.firstIndex(where: { $0.dayKey == selectedDayKey }) {
            selectedPageIndex = selectedIndex
            return
        }

        if recordedDayTimelines.indices.contains(selectedPageIndex) {
            selectedDayKey = recordedDayTimelines[selectedPageIndex].dayKey
            return
        }

        selectedPageIndex = recordedDayTimelines.count - 1
        selectedDayKey = recordedDayTimelines[selectedPageIndex].dayKey
    }

    private func selectOlderDay() {
        let nextIndex = displayedPageIndex - 1
        if recordedDayTimelines.indices.contains(nextIndex) {
            withAnimation(.easeOut(duration: 0.22)) {
                selectedDayKey = recordedDayTimelines[nextIndex].dayKey
                selectedPageIndex = nextIndex
            }
            return
        }

        guard displayedPageIndex == 0, let selectedKey = selectedDay?.dayKey else { return }
        Task { @MainActor in
            guard let olderDay = await timelineWindow.loadAdjacentInBackground(older: true, preserving: selectedKey) else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                selectedDayKey = olderDay.dayKey
                selectedPageIndex = 0
            }
        }
    }

    private func selectNewerDay() {
        let nextIndex = displayedPageIndex + 1
        if recordedDayTimelines.indices.contains(nextIndex) {
            withAnimation(.easeOut(duration: 0.22)) {
                selectedDayKey = recordedDayTimelines[nextIndex].dayKey
                selectedPageIndex = nextIndex
            }
            return
        }

        guard displayedPageIndex == recordedDayTimelines.count - 1, let selectedKey = selectedDay?.dayKey else { return }
        Task { @MainActor in
            guard let newerDay = await timelineWindow.loadAdjacentInBackground(older: false, preserving: selectedKey) else { return }
            withAnimation(.easeOut(duration: 0.22)) {
                selectedDayKey = newerDay.dayKey
                selectedPageIndex = recordedDayTimelines.firstIndex(where: { $0.dayKey == newerDay.dayKey }) ?? 0
            }
        }
    }

    private func jumpToDate(_ date: Date) {
        navigationIntentGeneration &+= 1
        let calendar = Calendar.autoupdatingCurrent
        let targetStart = calendar.startOfDay(for: date)
        Task { @MainActor in
            guard await timelineWindow.loadWindowInBackground(around: targetStart, refreshRecentDays: false) else { return }
            let closest = recordedDayTimelines.enumerated().min { lhs, rhs in
                let lhsStart = calendar.startOfDay(for: lhs.element.dayStart)
                let rhsStart = calendar.startOfDay(for: rhs.element.dayStart)
                return abs(lhsStart.timeIntervalSince(targetStart)) < abs(rhsStart.timeIntervalSince(targetStart))
            }
            guard let closest else { return }
            selectedPageIndex = closest.offset
            selectedDayKey = closest.element.dayKey
        }
    }

    private var datePickerSheet: some View {
        MovesJumpToDateView(
            daySummaries: importedRouteDataSummary.daySummaries,
            selectedDate: selectedDay?.dayStart ?? .now,
            onSelectDate: jumpToDate,
            onDismiss: { isShowingDatePicker = false }
        )
    }

    @MainActor
    private func handleShakeToUndo() {
        let undoManager = undoController.manager
        guard undoManager.canUndo else { return }
        modelContext.undoManager = undoManager

        undoManager.undo()

        if modelContext.hasChanges {
            do {
                try modelContext.save()
            } catch {
                print("Failed to save undo changes: \(error.localizedDescription)")
            }
        }
    }

    private func deleteSelectedDay() {
        guard let day = selectedDay else { return }
        do {
            try TimelineDeletion.delete(day: day, in: modelContext, undoManager: undoController.manager)
            selectedPageIndex = min(selectedPageIndex, max(recordedDayTimelines.count - 1, 0))
            selectedDayKey = recordedDayTimelines.indices.contains(selectedPageIndex)
                ? recordedDayTimelines[selectedPageIndex].dayKey
                : ""
            timelineMapSelection = nil
        } catch {
            dayDeletionErrorMessage = error.localizedDescription
            isShowingDayDeletionError = true
        }
    }
}

private struct DaySidebarRow: View {
    let day: DayTimeline

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(day.displayDate, format: .dateTime.weekday(.wide).day().month(.abbreviated))
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)

                Spacer(minLength: 4)

            }

            Text("Select to view places and moves")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    func dayContextMenu(_ day: DayTimeline) -> some View {
        contextMenu {
            ForEach(TimelineExportFormat.allCases, id: \.self) { format in
                if let payload = TimelineExporter.makePayload(
                    days: [day],
                    format: format,
                    fileStem: "moves-\(day.dayKey)"
                ) {
                    ShareLink(
                        item: TimelineShareFile(data: payload.data, filename: payload.filename,
                                                motionInterval: payload.motionInterval,
                                                motionEvidence: payload.motionEvidence),
                        preview: SharePreview(payload.filename)
                    ) {
                        Label("Export \(format.title)", systemImage: "doc.badge.arrow.up")
                    }
                }
            }
        }
    }
}

enum TimelineExportScope {
    case allDays
    case selectedDay
}

enum TimelineExportFormat: CaseIterable, Hashable {
    case gpx
    case geoJSON
    case csv
    case rawFixesCSV

    var contentType: UTType {
        switch self {
        case .gpx:
            return .xml
        case .geoJSON:
            return .json
        case .csv, .rawFixesCSV:
            return .commaSeparatedText
        }
    }

    var fileExtension: String {
        switch self {
        case .gpx:
            return "gpx"
        case .geoJSON:
            return "geojson"
        case .csv, .rawFixesCSV:
            return "csv"
        }
    }

    var title: String {
        switch self {
        case .gpx: "GPX"
        case .geoJSON: "GeoJSON"
        case .csv: "CSV"
        case .rawFixesCSV: "Raw Location Fixes (.csv)"
        }
    }
}

struct TimelineExportPayload: Sendable {
    let data: Data
    let filename: String
    let contentType: UTType
    /// Set for raw exports, which also include motion history for this span.
    var motionInterval: DateInterval? = nil
    /// Kept motion evidence for the same interval (raw fix exports only).
    var motionEvidence: [String: [MotionActivityInterval]] = [:]
}

struct TimelineTrackPoint {
    let latitude: Double
    let longitude: Double
    let elevation: Double?
    let timestamp: Date
}

struct TimelineExportDocument: FileDocument {
    static var readableContentTypes: [UTType] = [.xml, .json, .commaSeparatedText]

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct GPXShareFile: Transferable {
    let data: Data
    let filename: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .xml) { file in
            let directory = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )

            let url = directory.appending(path: file.filename)
            try file.data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

/// A temporary export file used by context menus. ShareLink presents the
/// platform's native share/save destination picker on iPhone, iPad, and Mac.
struct TimelineShareFile: Transferable {
    let data: Data
    let filename: String
    var motionInterval: DateInterval? = nil
    /// Kept motion evidence for the same interval (raw fix exports only).
    var motionEvidence: [String: [MotionActivityInterval]] = [:]

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { file in
            let directory = FileManager.default.temporaryDirectory
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appending(path: file.filename)
            let data = await RawLocationFixExporter.addingMotion(to: file.data, during: file.motionInterval,
                                                                  stored: file.motionEvidence)
            try data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

enum TimelineExporter {
    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func makePayload(
        days: [DayTimeline],
        format: TimelineExportFormat,
        fileStem: String
    ) -> TimelineExportPayload? {
        let orderedDays = days.sorted(by: { $0.dayStart < $1.dayStart })

        let exportData: Data?
        switch format {
        case .gpx:
            exportData = gpxData(for: orderedDays)
        case .geoJSON:
            exportData = geoJSONData(for: orderedDays)
        case .csv:
            exportData = csvData(for: orderedDays)
        case .rawFixesCSV:
            exportData = RawLocationFixExporter.csvData(days: orderedDays)
        }

        guard let exportData else { return nil }
        let interval = format == .rawFixesCSV ? motionInterval(for: orderedDays) : nil
        return TimelineExportPayload(
            data: exportData,
            filename: "\(fileStem)\(format == .rawFixesCSV ? "-raw-fixes" : "").\(format.fileExtension)",
            contentType: format.contentType,
            motionInterval: interval,
            motionEvidence: storedMotion(during: interval, context: orderedDays.first?.modelContext)
        )
    }

    private static func storedMotion(
        during interval: DateInterval?, context: ModelContext?
    ) -> [String: [MotionActivityInterval]] {
        guard let interval, let context else { return [:] }
        return (try? MotionEvidenceDay.intervals(in: interval, context: context)) ?? [:]
    }

    /// Pads both ends so that the activity around a day's first and last fix,
    /// such as an overnight stay, is part of the export.
    private static func motionInterval(for days: [DayTimeline]) -> DateInterval? {
        guard let first = days.first, let last = days.last else { return nil }
        let start = first.dayStart.addingTimeInterval(-60 * 60)
        let end = min(last.dayStart.addingTimeInterval(25 * 60 * 60), .now)
        return end > start ? DateInterval(start: start, end: end) : nil
    }

    static func makeMoveGPXPayload(
        move: MoveSegment,
        coordinates: [CLLocationCoordinate2D],
        fileStem: String
    ) -> TimelineExportPayload? {
        let points = routePoints(
            for: coordinates,
            startDate: move.timelineStartDate,
            endDate: move.endDate
        )
        guard points.count > 1 else { return nil }

        let startTitle = move.startPlace?.displayTitle ?? "Unknown start"
        let endTitle = move.endPlace?.displayTitle ?? "Unknown destination"
        let trackName = "\(startTitle) to \(endTitle)"

        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Moves iOS Rebuild" xmlns="http://www.topografix.com/GPX/1/1">
          <metadata>
            <name>\(xmlEscaped(trackName))</name>
            <time>\(iso8601.string(from: move.timelineStartDate))</time>
          </metadata>
        """

        if let startPlace = move.startPlace {
            xml += """

              <wpt lat="\(coordinateString(startPlace.latitude))" lon="\(coordinateString(startPlace.longitude))">
                <name>\(xmlEscaped(startTitle))</name>
                <time>\(iso8601.string(from: move.timelineStartDate))</time>
              </wpt>
            """
        }

        if let endPlace = move.endPlace {
            xml += """

              <wpt lat="\(coordinateString(endPlace.latitude))" lon="\(coordinateString(endPlace.longitude))">
                <name>\(xmlEscaped(endTitle))</name>
                <time>\(iso8601.string(from: move.endDate))</time>
              </wpt>
            """
        }

        xml += """

          <trk>
            <name>\(xmlEscaped(trackName))</name>
            <type>\(xmlEscaped(move.transportMode.title))</type>
        """

        if let comment = move.comment?.trimmingCharacters(in: .whitespacesAndNewlines),
           !comment.isEmpty {
            xml += """

                <desc>\(xmlEscaped(comment))</desc>
            """
        }

        xml += """

            <trkseg>
        """

        for point in points {
            xml += """

              <trkpt lat="\(coordinateString(point.latitude))" lon="\(coordinateString(point.longitude))">
                <time>\(iso8601.string(from: point.timestamp))</time>
              </trkpt>
            """
        }

        xml += """

            </trkseg>
          </trk>
        </gpx>
        """

        guard let data = xml.data(using: .utf8) else { return nil }
        return TimelineExportPayload(
            data: data,
            filename: "\(fileStem).gpx",
            contentType: .xml
        )
    }

    static func makeRawMoveGPXPayload(
        move: MoveSegment,
        samples: [LocationSample],
        fileStem: String
    ) -> TimelineExportPayload? {
        guard !move.isMotionOnlyRoundTrip else { return nil }
        let fixes = samples
            .filter { $0.source.isOSLocationFix && CLLocationCoordinate2DIsValid($0.coordinate) }
            .sorted {
                if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
                return $0.dedupeKey < $1.dedupeKey
            }
        guard fixes.count > 1 else { return nil }

        let startTitle = move.startPlace?.displayTitle ?? "Unknown start"
        let endTitle = move.endPlace?.displayTitle ?? "Unknown destination"
        let trackName = "\(startTitle) to \(endTitle) — Raw location fixes"
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Moves iOS Rebuild" xmlns="http://www.topografix.com/GPX/1/1">
          <metadata>
            <name>\(xmlEscaped(trackName))</name>
            <time>\(iso8601.string(from: fixes[0].timestamp))</time>
          </metadata>
          <trk>
            <name>\(xmlEscaped(trackName))</name>
            <type>\(xmlEscaped(move.transportMode.title))</type>
            <trkseg>
        """

        for fix in fixes {
            xml += "\n      <trkpt lat=\"\(coordinateString(fix.latitude))\" lon=\"\(coordinateString(fix.longitude))\">"
            if fix.altitude.isFinite {
                xml += "<ele>\(elevationString(fix.altitude))</ele>"
            }
            xml += "<time>\(iso8601.string(from: fix.timestamp))</time></trkpt>"
        }

        xml += """

            </trkseg>
          </trk>
        </gpx>
        """

        guard let data = xml.data(using: .utf8) else { return nil }
        return TimelineExportPayload(
            data: data,
            filename: "\(fileStem).gpx",
            contentType: .xml
        )
    }

    /// Creates a portable file for one timeline activity. Keeping this separate
    /// from the day exporter means contextual actions never have to mutate a
    /// model relationship just to serialize a single record.
    static func makePayload(
        move: MoveSegment,
        format: TimelineExportFormat,
        fileStem: String
    ) -> TimelineExportPayload? {
        let title = "\(move.startPlace?.displayTitle ?? "Unknown start") to \(move.endPlace?.displayTitle ?? "Unknown destination")"
        let points = format == .rawFixesCSV ? [] : routePoints(for: move)
        let data: Data?

        switch format {
        case .rawFixesCSV:
            let interval = DateInterval(start: move.timelineStartDate,
                                        end: max(move.timelineStartDate, move.endDate))
            return RawLocationFixExporter.csvData(samples: move.samples).map {
                TimelineExportPayload(data: $0, filename: "\(fileStem)-raw-fixes.csv", contentType: .commaSeparatedText,
                    motionInterval: interval,
                    motionEvidence: storedMotion(during: interval, context: move.modelContext))
            }
        case .gpx:
            guard points.count > 1 else { return nil }
            var xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="Moves" xmlns="http://www.topografix.com/GPX/1/1">
              <trk><name>\(xmlEscaped(title))</name><type>\(xmlEscaped(move.transportMode.title))</type><trkseg>
            """
            for point in points {
                xml += "\n    <trkpt lat=\"\(coordinateString(point.latitude))\" lon=\"\(coordinateString(point.longitude))\">"
                if let elevation = point.elevation, elevation.isFinite { xml += "<ele>\(elevationString(elevation))</ele>" }
                xml += "<time>\(iso8601.string(from: point.timestamp))</time></trkpt>"
            }
            xml += "\n  </trkseg></trk></gpx>"
            data = xml.data(using: .utf8)
        case .geoJSON:
            guard points.count > 1 else { return nil }
            var properties: [String: Any] = [
                "record_type": "move", "title": title, "day_key": move.dayTimeline?.dayKey ?? "",
                "transport_mode": move.transportMode.rawValue,
                "start_time": iso8601.string(from: move.timelineStartDate),
                "end_time": iso8601.string(from: move.endDate), "distance_meters": move.distanceMeters,
            ]
            if let comment = move.comment, !comment.isEmpty { properties["comment"] = comment }
            let feature: [String: Any] = [
                "type": "Feature",
                "geometry": ["type": "LineString", "coordinates": points.map { [$0.longitude, $0.latitude] }],
                "properties": properties,
            ]
            data = try? JSONSerialization.data(withJSONObject: feature, options: [.prettyPrinted, .sortedKeys])
        case .csv:
            let row = [
                "record_type,start_time,end_time,title,day_key,transport_mode,distance_meters,step_count,latitude,longitude,comment",
                ["move", iso8601.string(from: move.timelineStartDate), iso8601.string(from: move.endDate),
                 csvEscaped(title), move.dayTimeline?.dayKey ?? "", move.transportMode.rawValue,
                 String(format: "%.2f", move.distanceMeters), move.stepCount.map(String.init) ?? "", "", "", csvEscaped(move.comment ?? "")].joined(separator: ","),
            ].joined(separator: "\n")
            data = row.data(using: .utf8)
        }

        guard let data else { return nil }
        return TimelineExportPayload(data: data, filename: "\(fileStem).\(format.fileExtension)", contentType: format.contentType)
    }

    static func makePayload(
        place: VisitPlace,
        format: TimelineExportFormat,
        fileStem: String
    ) -> TimelineExportPayload? {
        let data: Data?
        switch format {
        case .rawFixesCSV:
            return nil
        case .gpx:
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="Moves" xmlns="http://www.topografix.com/GPX/1/1">
              <wpt lat="\(coordinateString(place.latitude))" lon="\(coordinateString(place.longitude))"><name>\(xmlEscaped(place.displayTitle))</name><time>\(iso8601.string(from: place.arrivalDate))</time></wpt>
            </gpx>
            """
            data = xml.data(using: .utf8)
        case .geoJSON:
            var properties: [String: Any] = ["record_type": "place", "title": place.displayTitle, "day_key": place.dayTimeline?.dayKey ?? "", "arrival_time": iso8601.string(from: place.arrivalDate)]
            if let departure = place.departureDate { properties["departure_time"] = iso8601.string(from: departure) }
            if let comment = place.comment, !comment.isEmpty { properties["comment"] = comment }
            let feature: [String: Any] = ["type": "Feature", "geometry": ["type": "Point", "coordinates": [place.longitude, place.latitude]], "properties": properties]
            data = try? JSONSerialization.data(withJSONObject: feature, options: [.prettyPrinted, .sortedKeys])
        case .csv:
            let row = [
                "record_type,start_time,end_time,title,day_key,transport_mode,distance_meters,step_count,latitude,longitude,comment",
                ["place", iso8601.string(from: place.arrivalDate), place.departureDate.map(iso8601.string(from:)) ?? "", csvEscaped(place.displayTitle), place.dayTimeline?.dayKey ?? "", "", "", "", coordinateString(place.latitude), coordinateString(place.longitude), csvEscaped(place.comment ?? "")].joined(separator: ","),
            ].joined(separator: "\n")
            data = row.data(using: .utf8)
        }

        guard let data else { return nil }
        return TimelineExportPayload(data: data, filename: "\(fileStem).\(format.fileExtension)", contentType: format.contentType)
    }

    private static func gpxData(for days: [DayTimeline]) -> Data? {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Moves iOS Rebuild" xmlns="http://www.topografix.com/GPX/1/1">
        """

        for day in days {
            let sortedPlaces = day.places.sorted(by: { $0.arrivalDate < $1.arrivalDate })
            for place in sortedPlaces {
                xml += """
                
                  <wpt lat="\(coordinateString(place.latitude))" lon="\(coordinateString(place.longitude))">
                    <name>\(xmlEscaped(place.displayTitle))</name>
                    <time>\(iso8601.string(from: place.arrivalDate))</time>
                  </wpt>
                """
            }

            let sortedMoves = day.moves.sorted(by: { $0.timelineStartDate < $1.timelineStartDate })
            guard !sortedMoves.isEmpty else { continue }

            xml += """
            
              <trk>
                <name>\(xmlEscaped(day.dayKey))</name>
            """

            for move in sortedMoves {
                let points = routePoints(for: move)
                guard points.count > 1 else { continue }

                xml += """
                
                    <trkseg>
                """

                for point in points {
                    xml += """
                    
                      <trkpt lat="\(coordinateString(point.latitude))" lon="\(coordinateString(point.longitude))">
                    """

                    if let elevation = point.elevation, elevation.isFinite {
                        xml += """
                        
                            <ele>\(elevationString(elevation))</ele>
                        """
                    }

                    xml += """
                    
                        <time>\(iso8601.string(from: point.timestamp))</time>
                      </trkpt>
                    """
                }

                xml += """
                
                    </trkseg>
                """
            }

            xml += """
            
              </trk>
            """
        }

        xml += """
        
        </gpx>
        """

        return xml.data(using: .utf8)
    }

    private static func geoJSONData(for days: [DayTimeline]) -> Data? {
        var features: [[String: Any]] = []

        for day in days {
            for place in day.places.sorted(by: { $0.arrivalDate < $1.arrivalDate }) {
                var properties: [String: Any] = [
                    "record_type": "place",
                    "title": place.displayTitle,
                    "arrival_time": iso8601.string(from: place.arrivalDate),
                    "day_key": day.dayKey,
                ]

                if let departureDate = place.departureDate {
                    properties["departure_time"] = iso8601.string(from: departureDate)
                }
                if let userLabel = place.userLabel, !userLabel.isEmpty {
                    properties["user_label"] = userLabel
                }
                if let autoLabel = place.autoLabel, !autoLabel.isEmpty {
                    properties["auto_label"] = autoLabel
                }
                if let comment = place.comment, !comment.isEmpty {
                    properties["comment"] = comment
                }

                let geometry: [String: Any] = [
                    "type": "Point",
                    "coordinates": [place.longitude, place.latitude],
                ]

                features.append([
                    "type": "Feature",
                    "geometry": geometry,
                    "properties": properties,
                ])
            }

            for move in day.moves.sorted(by: { $0.timelineStartDate < $1.timelineStartDate }) {
                let points = routePoints(for: move)
                let coordinates = points.map { [$0.longitude, $0.latitude] }
                guard coordinates.count > 1 else { continue }

                var properties: [String: Any] = [
                    "record_type": "move",
                    "day_key": day.dayKey,
                    "transport_mode": move.transportMode.rawValue,
                    "start_time": iso8601.string(from: move.timelineStartDate),
                    "end_time": iso8601.string(from: move.endDate),
                    "distance_meters": move.distanceMeters,
                    "start_place": move.startPlace?.displayTitle ?? "Unknown start",
                    "end_place": move.endPlace?.displayTitle ?? "Unknown destination",
                ]

                if let stepCount = move.stepCount {
                    properties["step_count"] = stepCount
                }
                if let comment = move.comment, !comment.isEmpty {
                    properties["comment"] = comment
                }

                let geometry: [String: Any] = [
                    "type": "LineString",
                    "coordinates": coordinates,
                ]

                features.append([
                    "type": "Feature",
                    "geometry": geometry,
                    "properties": properties,
                ])
            }
        }

        let collection: [String: Any] = [
            "type": "FeatureCollection",
            "features": features,
        ]

        return try? JSONSerialization.data(
            withJSONObject: collection,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    private static func csvData(for days: [DayTimeline]) -> Data? {
        var rows: [String] = []
        rows.append("record_type,start_time,end_time,title,day_key,transport_mode,distance_meters,step_count,latitude,longitude,comment")

        for day in days {
            for place in day.places.sorted(by: { $0.arrivalDate < $1.arrivalDate }) {
                rows.append(
                    [
                        "place",
                        iso8601.string(from: place.arrivalDate),
                        place.departureDate.map(iso8601.string(from:)) ?? "",
                        csvEscaped(place.displayTitle),
                        day.dayKey,
                        "",
                        "",
                        "",
                        coordinateString(place.latitude),
                        coordinateString(place.longitude),
                        csvEscaped(place.comment ?? ""),
                    ].joined(separator: ",")
                )
            }

            for move in day.moves.sorted(by: { $0.timelineStartDate < $1.timelineStartDate }) {
                let title = "\(move.startPlace?.displayTitle ?? "Unknown start") to \(move.endPlace?.displayTitle ?? "Unknown destination")"
                rows.append(
                    [
                        "move",
                        iso8601.string(from: move.timelineStartDate),
                        iso8601.string(from: move.endDate),
                        csvEscaped(title),
                        day.dayKey,
                        move.transportMode.rawValue,
                        String(format: "%.2f", move.distanceMeters),
                        move.stepCount.map(String.init) ?? "",
                        "",
                        "",
                        csvEscaped(move.comment ?? ""),
                    ].joined(separator: ",")
                )
            }
        }

        return rows.joined(separator: "\n").data(using: .utf8)
    }

    private static func routePoints(for move: MoveSegment) -> [TimelineTrackPoint] {
        if let manualRoute = move.manualRouteCoordinates {
            return routePoints(
                for: manualRoute,
                startDate: move.timelineStartDate,
                endDate: move.endDate
            )
        }
        guard !move.isMotionOnlyRoundTrip else { return [] }

        if let importedPoints = ImportedRoutePayloadCodec.decode(move.importedRouteData),
           importedPoints.count > 1 {
            return importedPoints.map {
                TimelineTrackPoint(
                    latitude: $0.latitude,
                    longitude: $0.longitude,
                    elevation: $0.altitude,
                    timestamp: $0.timestamp
                )
            }
        }

        var points: [TimelineTrackPoint] = []
        points.reserveCapacity(move.samples.count + 2)

        if let startPlace = move.startPlace {
            points.append(
                TimelineTrackPoint(
                    latitude: startPlace.latitude,
                    longitude: startPlace.longitude,
                    elevation: nil,
                    timestamp: move.timelineStartDate
                )
            )
        }

        let sortedSamples = move.samples
            .preferredRouteDisplaySamples
            .sorted(by: { $0.timestamp < $1.timestamp })
        for sample in sortedSamples {
            points.append(
                TimelineTrackPoint(
                    latitude: sample.latitude,
                    longitude: sample.longitude,
                    elevation: sample.altitude,
                    timestamp: sample.timestamp
                )
            )
        }

        if let endPlace = move.endPlace {
            points.append(
                TimelineTrackPoint(
                    latitude: endPlace.latitude,
                    longitude: endPlace.longitude,
                    elevation: nil,
                    timestamp: move.endDate
                )
            )
        }

        let sortedPoints = points.sorted(by: { $0.timestamp < $1.timestamp })
        return dedupeSequentialPoints(in: sortedPoints)
    }

    private static func routePoints(
        for coordinates: [CLLocationCoordinate2D],
        startDate: Date,
        endDate: Date
    ) -> [TimelineTrackPoint] {
        let coordinates = RouteCoordinateOps.dedupeSequentialCoordinates(
            coordinates,
            minimumDistanceMeters: 0.01
        )
        guard coordinates.count > 1 else { return [] }

        let segmentDistances = zip(coordinates, coordinates.dropFirst()).map {
            RouteCoordinateOps.distanceMeters(from: $0.0, to: $0.1)
        }
        let totalDistance = segmentDistances.reduce(0, +)
        let duration = max(endDate.timeIntervalSince(startDate), 0)
        var distanceTravelled: CLLocationDistance = 0

        return coordinates.enumerated().map { index, coordinate in
            if index > 0 {
                distanceTravelled += segmentDistances[index - 1]
            }

            let fraction: Double
            if totalDistance > 0 {
                fraction = distanceTravelled / totalDistance
            } else {
                fraction = Double(index) / Double(coordinates.count - 1)
            }

            return TimelineTrackPoint(
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                elevation: nil,
                timestamp: startDate.addingTimeInterval(duration * fraction)
            )
        }
    }

    private static func dedupeSequentialPoints(in points: [TimelineTrackPoint]) -> [TimelineTrackPoint] {
        guard !points.isEmpty else { return [] }

        var deduped: [TimelineTrackPoint] = []
        deduped.reserveCapacity(points.count)

        var previousKey: String?
        for point in points {
            let key = "\(Int(point.timestamp.timeIntervalSince1970.rounded()))|\(coordinateString(point.latitude))|\(coordinateString(point.longitude))"
            if key == previousKey { continue }
            deduped.append(point)
            previousKey = key
        }

        return deduped
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func csvEscaped(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }

    private static func coordinateString(_ value: Double) -> String {
        String(format: "%.6f", value)
    }

    private static func elevationString(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

struct PanelSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(12)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(MovesPalette.card.opacity(colorScheme == .dark ? 0.88 : 0.92))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(MovesPalette.border, lineWidth: 1)
                    }
            }
    }
}

struct FrostedCircleModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let enabled: Bool

    func body(content: Content) -> some View {
        content
            .foregroundStyle(enabled ? Color.primary.opacity(0.9) : Color.secondary.opacity(0.55))
            .background {
                Circle()
                    .fill(
                        MovesPalette.frostedFill.opacity(
                            enabled
                                ? (colorScheme == .dark ? 0.95 : 1.0)
                                : (colorScheme == .dark ? 0.55 : 0.75)
                        )
                    )
                    .overlay {
                        Circle()
                            .stroke(MovesPalette.border.opacity(enabled ? 0.9 : 0.7), lineWidth: 1)
                    }
                    .glassEffect(.regular, in: Circle())
            }
    }
}

private struct RouteTrackingToolbarButton: View {
    let endsAt: Date?
    let authorizationStatus: CLAuthorizationStatus
    let tapAction: () -> Void
    let longPressAction: () -> Void

    @State private var isPulsing = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remainingSeconds = endsAt.map { $0.timeIntervalSince(context.date) } ?? 0
            let isRunning = remainingSeconds > 0 && isAuthorizedForRealTracking

            HStack(spacing: 5) {
                Image(systemName: "location.fill.viewfinder")
                    .foregroundStyle(isRunning ? .red : Color.primary)
                    .scaleEffect(isRunning && isPulsing ? 1.16 : 1)
                    .opacity(isRunning && isPulsing ? 0.55 : 1)

                if isRunning {
                    Text(routeTrackingCountdownText(for: remainingSeconds))
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                isRunning
                    ? "Real route tracking, \(routeTrackingCountdownText(for: remainingSeconds)) remaining"
                    : "Real Route Tracking"
            )
            .accessibilityHint("Tap to open settings. Touch and hold to start tracking.")
            .accessibilityAddTraits(.isButton)
            .onTapGesture(perform: tapAction)
            .onLongPressGesture(minimumDuration: 0.55, perform: longPressAction)
            .onAppear {
                isPulsing = isRunning
            }
            .onChange(of: isRunning) { _, newValue in
                isPulsing = newValue
            }
            .animation(
                isRunning
                    ? .easeInOut(duration: 1.45).repeatForever(autoreverses: true)
                    : .default,
                value: isPulsing
            )
            .help("Real Route Tracking")
        }
    }

    private var isAuthorizedForRealTracking: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    private func routeTrackingCountdownText(for remainingSeconds: TimeInterval) -> String {
        if remainingSeconds < 60 {
            return "\(max(Int(ceil(remainingSeconds)), 0))s"
        }

        return DurationFormatter.text(for: remainingSeconds)
    }
}

extension View {
    func panelSurface() -> some View {
        modifier(PanelSurfaceModifier())
    }

    func frostedCircle(enabled: Bool) -> some View {
        modifier(FrostedCircleModifier(enabled: enabled))
    }
}

private struct ShakeToUndoDetector: UIViewRepresentable {
    let undoManager: UndoManager
    let onShake: () -> Void

    func makeUIView(context: Context) -> ShakeToUndoView {
        let view = ShakeToUndoView()
        view.managedUndoManager = undoManager
        view.onShake = onShake
        return view
    }

    func updateUIView(_ uiView: ShakeToUndoView, context: Context) {
        uiView.managedUndoManager = undoManager
        uiView.onShake = onShake
    }
}

private final class ShakeToUndoView: UIView {
    var managedUndoManager: UndoManager?
    var onShake: (() -> Void)?
    private var activeObserver: NSObjectProtocol?

    override var undoManager: UndoManager? {
        managedUndoManager
    }

    override var canBecomeFirstResponder: Bool {
        true
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.becomeFirstResponderIfPossible()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let activeObserver {
            NotificationCenter.default.removeObserver(activeObserver)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        becomeFirstResponderIfPossible()
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        becomeFirstResponderIfPossible()
    }

    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        guard motion == .motionShake else {
            super.motionEnded(motion, with: event)
            return
        }

        onShake?()
    }

    private func becomeFirstResponderIfPossible() {
        guard window != nil else { return }
        if !isFirstResponder {
            becomeFirstResponder()
        }
    }
}

/// Keeps the app running briefly after it is closed. The system terminates apps that do not
/// end this in time, so it also ends itself when the time runs out.
@MainActor
private final class BackgroundActivity {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
    }

    func end() {
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

private extension ProcessInfo {
    var isRunningForPreviews: Bool {
        environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        let configuration = ModelConfiguration(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try! ModelContainer(
            for: DayTimeline.self,
            VisitPlace.self,
            KnownLocation.self,
            MoveSegment.self,
            LocationSample.self,
            MovesDeviceProfile.self,
            MotionEvidenceDay.self,
            configurations: configuration
        )

        ContentView()
            .modelContainer(container)
            .environmentObject(MovesLocationCaptureManager(modelContainer: container))
            .environmentObject(AppUndoController())
            .environmentObject(MovesCloudDataPresencePublisher(modelContainer: container))
            .environmentObject(MovesSyncDiagnostics(modelContainer: container))
            .environmentObject(MultiDevicePresenceManager(modelContainer: container))
            .environmentObject(ImportedRouteDataSummaryStore(modelContainer: container))
    }
}
