import CoreLocation
import CoreTransferable
import Foundation
import Observation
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

/// Hides the pager's own effect behind the toolbar. After a rotation UIKit took the pager for
/// scrolled and drew a pale strip there. `scrollEdgeEffectHidden` does not reach a paged tab view.
private struct PagerTopEdgeEffectHider: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = HiderView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    private final class HiderView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            let ancestors = sequence(first: self as UIView, next: \.superview)
            let pager = ancestors.lazy.compactMap { $0 as? UICollectionView }.first
            pager?.topEdgeEffect.isHidden = true
        }
    }
}

private struct VisibleTimelinePage: Identifiable {
    let index: Int
    let day: DayTimeline

    var id: String { day.dayKey }
}

/// Keeps the launch pager independent of the number of DayTimeline records in the store.
/// SwiftData's unbounded @Query used to fetch every day before the first page could scroll.
@MainActor
@Observable
final class TimelineDayWindowStore {
    nonisolated static let pagerWindowSize = 5
    nonisolated static let recentSidebarWindowSize = 60

    struct LaunchQueryCounts: Equatable {
        var initialRecentWindowFetches = 0
        var explicitWindowReloads = 0
        var loadedTodaySelections = 0
    }

    enum Outcome: Equatable {
        case loaded
        case missing
        case superseded
        case readFailed
    }

    enum RequestKind: Equatable {
        case selection, refresh, prefetch
    }

    private(set) var pagerDays: [DayTimeline] = []
    private(set) var recentDays: [DayTimeline] = []
    /// Hydrated independently so Today can show before the pager index is ready.
    private(set) var todayDay: DayTimeline?
    private(set) var selectedDayKey = ""
    private(set) var focusedPlaceID: UUID?
    private(set) var hasOlderDays = false
    private(set) var hasNewerDays = false
    private(set) var launchQueryCounts = LaunchQueryCounts()

    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private var navigationWorker: TimelineDayNavigationWorker?
    @ObservationIgnored private let requestGate = TimelineDayNavigationRequestGate()
    @ObservationIgnored private var requestKind: RequestKind?
    @ObservationIgnored private var activeRequest: Task<Outcome, Never>?
    @ObservationIgnored private var refreshAfterSelection = false
    @ObservationIgnored private var requiresHydration = false
    @ObservationIgnored private var initialLoadTask: Task<Outcome, Never>?
    @ObservationIgnored private var knownDayKeys = Set<String>()

    // The hook lets tests suspend or fail a read after request ownership has been acquired.
    private let beforeRead: (@MainActor (RequestKind) async throws -> Void)?

    init(beforeRead: (@MainActor (RequestKind) async throws -> Void)? = nil) {
        self.beforeRead = beforeRead
    }

    var isNavigating: Bool { requestKind == .selection }

    func prepare(using modelContext: ModelContext) {
        guard self.modelContext == nil else { return }
        self.modelContext = modelContext
        refreshToday()
    }

    func loadInitial(using modelContext: ModelContext) async {
        MovesStartupInstrumentation.event("initialTimelineWindowLoadStart")
        let state = MovesStartupInstrumentation.signposter.beginInterval("initialTimelineWindowLoad")
        defer { MovesStartupInstrumentation.signposter.endInterval("initialTimelineWindowLoad", state) }
        prepare(using: modelContext)
        if pagerDays.isEmpty {
            if initialLoadTask == nil {
                launchQueryCounts.initialRecentWindowFetches += 1
                initialLoadTask = reloadPreserving(dayKey: todayDay?.dayKey)
            }
            _ = await initialLoadTask?.value
            initialLoadTask = nil
        }
    }

    /// Selects a day already included in the bounded pager without issuing another query.
    @discardableResult
    func selectLoadedDay(dayKey: String) -> Bool {
        guard pagerDays.contains(where: { $0.dayKey == dayKey }) else { return false }
        requestGate.begin()
        activeRequest?.cancel()
        activeRequest = nil
        requestKind = nil
        if dayKey == todayDay?.dayKey {
            launchQueryCounts.loadedTodaySelections += 1
        }
        setSelection(dayKey)
        scheduleDeferredRefreshIfNeeded()
        return true
    }

    @discardableResult
    func navigate(toDayKey dayKey: String) -> Task<Outcome, Never>? {
        if selectLoadedDay(dayKey: dayKey) { return nil }
        let knownDay = recentDays.first(where: { $0.dayKey == dayKey }) ?? (todayDay?.dayKey == dayKey ? todayDay : nil)
        return navigate(to: .dayKey(dayKey, knownDay.map(TimelineDayNavigationMetadata.init)))
    }

    @discardableResult
    func navigate(to date: Date) -> Task<Outcome, Never>? {
        let key = DayTimeline.makeDayKey(for: date)
        if selectLoadedDay(dayKey: key) { return nil }
        return navigate(to: .date(date))
    }

    @discardableResult
    func navigate(toPlaceID placeID: UUID) -> Task<Outcome, Never>? {
        navigate(to: .place(placeID))
    }

    @discardableResult
    func selectAdjacent(older: Bool) -> Task<Outcome, Never>? {
        guard let index = pagerDays.firstIndex(where: { $0.dayKey == selectedDayKey }) else { return nil }
        let adjacent = index + (older ? -1 : 1)
        if pagerDays.indices.contains(adjacent) {
            selectLoadedDay(dayKey: pagerDays[adjacent].dayKey)
            return nil
        }
        return requestAdjacent(older: older, preserving: selectedDayKey, selecting: true)
    }

    func refreshToday(force: Bool = false) {
        guard let modelContext else { return }
        let todayKey = DayTimeline.makeDayKey(for: .now)
        guard force || todayDay?.dayKey != todayKey else { return }
        let descriptor = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == todayKey })
        if let models = try? modelContext.fetch(descriptor) {
            todayDay = Self.preferredDay(among: models)
        }
        if todayDay != nil { MovesStartupInstrumentation.event("todayTimelineHydrated") }
    }

    /// Known-day edits only change the presentation. Imports, sync, and changes
    /// mentioning new day keys may change the sidebar or the pager bounds.
    func refreshIfDayIndexChanged(affectedDayKeys: Set<String>?) {
        if let affectedDayKeys, affectedDayKeys.isSubset(of: knownDayKeys) { return }
        reloadPreserving(dayKey: selectedDayKey)
    }

    @discardableResult
    func reloadPreserving(dayKey: String?, rehydrate: Bool = false) -> Task<Outcome, Never>? {
        requiresHydration = requiresHydration || rehydrate
        guard requestKind != .selection else {
            refreshAfterSelection = true
            return nil
        }
        let key = dayKey.flatMap { $0.isEmpty ? nil : $0 }
        return run(.refresh) { [self] worker, request in
            let result = try await inBackground(priority: .utility) {
                try await worker.preservingWindow(dayKey: key, limit: Self.pagerWindowSize, sidebarLimit: Self.recentSidebarWindowSize)
            }
            guard owns(request) else { return .superseded }
            let preservesSelection = result.window.days.contains { $0.dayKey == key }
            let replacementKey = preservesSelection ? key : result.window.days.last?.dayKey
            try publish(
                result.window, sidebar: result.recentDays, requiredKey: replacementKey,
                forceHydration: requiresHydration
            )
            requiresHydration = false
            // The worker queried by key. A missing key is the only condition that
            // lets this refresh select a fallback. Errors retain visible content.
            if selectedDayKey != replacementKey { setSelection(replacementKey ?? "") }
            MovesStartupInstrumentation.event("initialTimelineWindowLoadEnd")
            return .loaded
        }
    }

    /// A queued prefetch can never supersede a selection or a refresh.
    @discardableResult
    func prefetch(around index: Int) -> Task<Outcome, Never>? {
        guard requestKind == nil, pagerDays.indices.contains(index),
              pagerDays[index].dayKey == selectedDayKey else { return nil }
        if index <= 1, hasOlderDays {
            return requestAdjacent(older: true, preserving: selectedDayKey, selecting: false)
        }
        if index >= pagerDays.count - 2, hasNewerDays {
            return requestAdjacent(older: false, preserving: selectedDayKey, selecting: false)
        }
        return nil
    }

    // Used by the window tests to exercise sliding independently of selecting.
    func loadAdjacentInBackground(older: Bool, preserving dayKey: String) async -> DayTimeline? {
        guard let work = requestAdjacent(older: older, preserving: dayKey, selecting: false),
              await work.value == .loaded else { return nil }
        return older ? pagerDays.first : pagerDays.last
    }

    private enum Destination: Sendable {
        case dayKey(String, TimelineDayNavigationMetadata?)
        case date(Date)
        case place(UUID)
    }

    private func navigate(to destination: Destination) -> Task<Outcome, Never>? {
        run(.selection) { [self] worker, request in
            launchQueryCounts.explicitWindowReloads += 1
            MovesStartupInstrumentation.event("dayTimelineExplicitWindowReload")
            let result = try await inBackground { [limit = Self.pagerWindowSize] in
                switch destination {
                case .dayKey(let key, let knownDay):
                    try await worker.selection(dayKey: key, knownDay: knownDay, limit: limit)
                case .date(let date):
                    try await worker.selection(date: date, limit: limit)
                case .place(let placeID):
                    try await worker.selection(placeID: placeID, limit: limit)
                }
            }
            guard owns(request) else { return .superseded }
            guard let result else { return .missing }
            // A search hit in the existing pager still resolves its owning day
            // in the store, and then reuses the same page identity.
            try publish(result.window, requiredKey: result.selectedDayKey)
            let placeID: UUID?
            if case .place(let id) = destination { placeID = id } else { placeID = nil }
            setSelection(result.selectedDayKey, focusedPlaceID: placeID)
            return .loaded
        }
    }

    private func requestAdjacent(older: Bool, preserving key: String, selecting: Bool) -> Task<Outcome, Never>? {
        guard let edge = older ? pagerDays.first : pagerDays.last else { return nil }
        let edgeDate = edge.dayStart
        return run(selecting ? .selection : .prefetch) { [self] worker, request in
            let result = try await inBackground(priority: selecting ? .userInitiated : .utility) {
                try await worker.adjacentPage(to: edgeDate, older: older)
            }
            guard owns(request) else { return .superseded }
            guard let result else {
                if older { hasOlderDays = false } else { hasNewerDays = false }
                return .missing
            }
            guard let modelContext, let neighbor = try hydrate([result.day], in: modelContext).first else {
                return .readFailed
            }
            var days = pagerDays
            if older { days.insert(neighbor, at: 0) } else { days.append(neighbor) }
            let evictsDay = days.count > Self.pagerWindowSize
            if evictsDay {
                if older { days.removeLast() } else { days.removeFirst() }
            }
            guard days.contains(where: { $0.dayKey == key }) else { return .superseded }
            pagerDays = days
            rememberLoadedDays(reset: false)
            if older {
                hasOlderDays = result.hasMore
                hasNewerDays = hasNewerDays || evictsDay
            } else {
                hasOlderDays = hasOlderDays || evictsDay
                hasNewerDays = result.hasMore
            }
            if selecting { setSelection(neighbor.dayKey) }
            return .loaded
        }
    }

    private func run(
        _ kind: RequestKind,
        operation: @escaping @MainActor (TimelineDayNavigationWorker, TimelineDayNavigationRequestGate.Token) async throws -> Outcome
    ) -> Task<Outcome, Never>? {
        guard kind != .prefetch || requestKind == nil else { return nil }
        let request = requestGate.begin()
        activeRequest?.cancel()
        requestKind = kind
        let task = Task<Outcome, Never> { @MainActor in
            defer {
                if requestGate.isCurrent(request) {
                    activeRequest = nil
                    requestKind = nil
                    if kind == .selection {
                        refreshAfterSelection = refreshAfterSelection || (recentDays.isEmpty && !pagerDays.isEmpty)
                        scheduleDeferredRefreshIfNeeded()
                    }
                }
            }
            guard owns(request) else { return .superseded }
            do {
                try await beforeRead?(kind)
                guard owns(request) else { return .superseded }
                guard let worker = await backgroundNavigationWorker() else { return .readFailed }
                guard owns(request) else { return .superseded }
                return try await operation(worker, request)
            } catch {
                return owns(request) ? .readFailed : .superseded
            }
        }
        activeRequest = task
        return task
    }

    private func owns(_ request: TimelineDayNavigationRequestGate.Token) -> Bool {
        !Task.isCancelled && requestGate.isCurrent(request)
    }

    private func scheduleDeferredRefreshIfNeeded() {
        guard refreshAfterSelection else { return }
        refreshAfterSelection = false
        reloadPreserving(dayKey: selectedDayKey)
    }

    private func setSelection(_ dayKey: String, focusedPlaceID placeID: UUID? = nil) {
        focusedPlaceID = placeID
        selectedDayKey = dayKey
    }

    private func backgroundNavigationWorker() async -> TimelineDayNavigationWorker? {
        if let navigationWorker { return navigationWorker }
        guard let container = modelContext?.container else { return nil }
        let worker = await makeBackgroundWorker { TimelineDayNavigationWorker(modelContainer: container) }
        if navigationWorker == nil { navigationWorker = worker }
        return navigationWorker
    }

    private func publish(
        _ window: TimelineDayNavigationWindow,
        sidebar: [TimelineDayNavigationMetadata]? = nil,
        requiredKey: String? = nil,
        forceHydration: Bool = false
    ) throws {
        guard let modelContext else { throw DayHydrationFailed() }
        let pagerChanged = forceHydration || pagerDays.map(TimelineDayNavigationMetadata.init) != window.days
        let sidebarChanged = sidebar.map { forceHydration || recentDays.map(TimelineDayNavigationMetadata.init) != $0 } ?? false
        if pagerChanged || sidebarChanged {
            let metadata = (pagerChanged ? window.days : []) + (sidebarChanged ? sidebar ?? [] : [])
            let byKey = Dictionary(uniqueKeysWithValues: try hydrate(metadata, in: modelContext).map { ($0.dayKey, $0) })
            let updated = pagerChanged ? window.days.compactMap { byKey[$0.dayKey] }.uniquedByDayKey : pagerDays
            if let requiredKey, !updated.contains(where: { $0.dayKey == requiredKey }) {
                throw DayHydrationFailed()
            }
            if pagerChanged { pagerDays = updated }
            if sidebarChanged, let sidebar { recentDays = sidebar.compactMap { byKey[$0.dayKey] }.uniquedByDayKey }
        } else if let requiredKey, !pagerDays.contains(where: { $0.dayKey == requiredKey }) {
            throw DayHydrationFailed()
        }
        if hasOlderDays != window.hasOlderDays { hasOlderDays = window.hasOlderDays }
        if hasNewerDays != window.hasNewerDays { hasNewerDays = window.hasNewerDays }
        rememberLoadedDays(reset: sidebar != nil)
    }

    private func rememberLoadedDays(reset: Bool) {
        if reset { knownDayKeys = Set(recentDays.map(\.dayKey)) }
        knownDayKeys.formUnion(pagerDays.map(\.dayKey))
        // Bound day metadata bookkeeping as the user browses a large history.
        if knownDayKeys.count > Self.recentSidebarWindowSize * 2 {
            knownDayKeys = Set((recentDays + pagerDays).map(\.dayKey))
        }
    }

    private struct DayHydrationFailed: Error {}

    private func hydrate(_ metadata: [TimelineDayNavigationMetadata], in context: ModelContext) throws -> [DayTimeline] {
        let keys = Set(metadata.map(\.dayKey))
        guard !keys.isEmpty else { return [] }
        let predicate = #Predicate<DayTimeline> { keys.contains($0.dayKey) }
        let models = try context.fetch(FetchDescriptor<DayTimeline>(predicate: predicate))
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
}

private extension Array where Element == DayTimeline {
    var uniquedByDayKey: [Element] {
        var seen = Set<String>()
        return filter { seen.insert($0.dayKey).inserted }
    }
}

/// Asked once, when a trip could have been compared with railway tracks.
private struct RailwayTrackQuestionCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Recognize train rides?", systemImage: "tram.fill")
                .font(.system(size: 14, weight: .semibold, design: .rounded))
            Text("Moves can compare your trips with railway tracks from OpenStreetMap and draw train rides along them. This sends the areas around your trips, including older train rides you open, to overpass-api.de, without times or device identifiers. You can change this in Settings → Tracking.")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Allow") { answer(true) }
                    .buttonStyle(.glassProminent)
                Button("Not Now") { answer(false) }
                    .buttonStyle(.glass)
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface()
    }

    private func answer(_ allows: Bool) {
        withAnimation { RailwayTrackSettings.answerQuestion(allows: allows) }
    }
}

struct ContentView: View {
    @AppStorage(RailwayTrackSettings.questionKey) private var railwayQuestion = ""
    @AppStorage(RailwayTrackSettings.isEnabledKey) private var checksRailwayTracks = false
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var locationServiceSyncManager: LocationServiceSyncManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var timelineWindow = TimelineDayWindowStore()
    @State private var isShowingSettings = false
    @State private var isShowingStatistics = false
    @State private var visitSearchSession = MovesVisitSearchSession()
    @State private var isShowingRouteTrackingSettings = false
    @State private var isShowingDatePicker = false
    @State private var dayHeaderHeight: CGFloat = 56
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
    @State private var didRepairRecentMoveGaps = false
    /// Days whose gaps were already filled since their evidence last changed.
    /// Reconstruction runs on the main actor, so paging must not repeat it.
    @State private var gapFilledDayKeys: Set<String> = []

    /// Keep this projection relationship-free. Checking `hasRecordedActivity` here would
    /// materialize every imported place/move/sample collection before the first map frame.
    private var recordedDayTimelines: [DayTimeline] {
        timelineWindow.pagerDays
    }

    private var selectedDayKey: String { timelineWindow.selectedDayKey }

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
                guard !newKey.isEmpty, newKey != selectedDayKey else { return }
                timelineWindow.selectLoadedDay(dayKey: newKey)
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
            for await change in TimelineNotificationCoalescer.presentationChanges() {
                guard !Task.isCancelled else { return }
                if let affected = change.affectedDayKeys {
                    for dayKey in affected { TimelinePresentationCacheInvalidator.invalidate(dayKey: dayKey) }
                    if change.names.contains(.movesLocationSamplesDidChange) {
                        gapFilledDayKeys.subtract(affected)
                    }
                } else {
                    if !change.names.isDisjoint(with: [.movesImportedRouteDataDidChange, .movesCloudKitImportObserved]) {
                        TimelinePresentationCacheInvalidator.removePersisted(dayKey: nil)
                    } else {
                        TimelinePresentationCacheInvalidator.invalidateAll()
                    }
                    if !change.names.isDisjoint(with: [.movesLocationSamplesDidChange, .movesCloudKitImportObserved]) {
                        gapFilledDayKeys.removeAll()
                    }
                }

                timelineWindow.refreshIfDayIndexChanged(affectedDayKeys: change.affectedDayKeys)
                if change.names.contains(.movesVisitedPlaceDidChange) {
                    VisitedPlaceSpotlightStateStore.enqueue(change.placeIDs)
                    refreshSpotlightIndex()
                }
                if !change.names.isDisjoint(with: [
                    .movesLocationSamplesDidChange, .movesMoveDataDidChange,
                    .movesImportedRouteDataDidChange, .movesCloudKitImportObserved
                ]) {
                    cloudDataPresencePublisher.publishSoon()
                }
            }
        }
        .onAppear {
            let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
            lastForegroundDayKey = todayKey
            timelineWindow.prepare(using: modelContext)
            modelContext.undoManager = undoController.manager
        }
        .task {
            await loadInitialTimeline()
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await MovesStartupMilestone.waitForFirstTimelineInteractive()
            #if DEBUG && targetEnvironment(simulator)
            guard !TimelineSimulatorFixture.skipsLaunchWork else { return }
            #endif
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
            guard !Task.isCancelled, dayKey == selectedDayKey, !timelineWindow.isNavigating,
                  !gapFilledDayKeys.contains(dayKey) else { return }
            #if DEBUG && targetEnvironment(simulator)
            guard !TimelineSimulatorFixture.skipsLaunchWork else { return }
            #endif
            rememberGapRepair(dayKey)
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
            set: { if let key = $0, key != selectedDayKey { timelineWindow.navigate(toDayKey: key) } }
        )
    }

    private var compactTimelineContent: some View {
        ZStack {
            background

            if visibleTimelinePages.isEmpty {
                VStack(spacing: 12) {
                    timelineBanners
                    emptyState
                        .safeAreaPadding(.horizontal, 14)
                }
            } else {
                // Keep one pager hierarchy from the first frame. Today is supplied
                // by the fast launch query while the bounded navigation window is
                // still hydrating. Its page is rebuilt then, but keeps its rows.
                GeometryReader { proxy in
                    let pagerTop = proxy.frame(in: .global).minY - proxy.safeAreaInsets.top
                    TabView(selection: pagerSelection) {
                        ForEach(visibleTimelinePages) { page in
                            let focusedPlaceID: UUID? = page.day.dayKey == selectedDayKey ? timelineWindow.focusedPlaceID : nil
                            // With `.tag`, a page whose position changed lost its identity, and
                            // SwiftUI closed the first sheet or full screen map opened from it.
                            Tab(value: page.day.dayKey) {
                                DayTimelinePage(
                                    dayTimeline: page.day,
                                    isActive: page.day.dayKey == selectedDay?.dayKey,
                                    mapSelection: $timelineMapSelection,
                                    focusedPlaceID: focusedPlaceID
                                )
                                // A paged tab view does not hand its safe area to its pages, and
                                // centers them in it, so they would start below the screen's top.
                                .safeAreaPadding(.top, proxy.safeAreaInsets.top + dayHeaderHeight)
                                .visualEffect { page, pageProxy in
                                    page.offset(y: pagerTop - pageProxy.frame(in: .global).minY)
                                }
                                .background { PagerTopEdgeEffectHider() }
                            }
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    // The days scroll underneath the toolbar and the day header.
                    .ignoresSafeArea(.container, edges: .vertical)
                }
                .overlay(alignment: .top) {
                    VStack(spacing: 12) {
                        timelineBanners
                        dayHeader
                            .safeAreaPadding(.horizontal, 14)
                    }
                    .padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dayHeaderHeight = $0 }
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
                visitSearchSession: visitSearchSession,
                initialDate: selectedDay?.dayStart ?? .now,
                onSelectDay: { date in
                    jumpToDate(date)
                    isShowingStatistics = false
                },
                onOpenVisitInTimeline: { placeID in
                    openPlaceInTimeline(placeID)
                    isShowingStatistics = false
                }
            )
        }
    }

    @ViewBuilder
    private var timelineBanners: some View {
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

            if railwayQuestion == RailwayTrackSettings.Question.due.rawValue, !checksRailwayTracks {
                RailwayTrackQuestionCard()
                    .safeAreaPadding(.horizontal, 14)
            }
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
        GlassEffectContainer {
            HStack(spacing: 4) {
                dayStepButton("Previous Day", systemImage: "chevron.left", isEnabled: canGoOlder, action: selectOlderDay)

                Spacer(minLength: 0)

                if let selectedDay {
                    let date = selectedDay.displayDate
                    let includesYear = !Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
                    Button {
                        isShowingDatePicker = true
                    } label: {
                        Label {
                            Text(date, format: includesYear ? .dateTime.day().month().year() : .dateTime.weekday(.abbreviated).day().month())
                                .multilineTextAlignment(.center)
                        } icon: {
                            Image(systemName: "calendar")
                        }
                        .font(.headline.bold())
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(.capsule)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .accessibilityHint("Opens the date picker")
                }

                Spacer(minLength: 0)

                dayStepButton("Next Day", systemImage: "chevron.right", isEnabled: canGoNewer, action: selectNewerDay)
            }
        }
        .padding(.horizontal, 4)
    }

    private func dayStepButton(
        _ title: LocalizedStringKey,
        systemImage: String,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isEnabled ? .primary : .tertiary)
                .frame(width: 44, height: 44)
                .contentShape(.circle)
                .glassEffect(.regular.interactive(isEnabled), in: .circle)
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "location.slash.circle")
                .font(.system(size: 36, weight: .medium))
                .foregroundStyle(.secondary)

            Text("No timeline yet")
                .font(.headline.bold())

            Text("Recorded visits and moves appear here. You can also import a route file.")
                .font(.subheadline)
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
        await timelineWindow.loadInitial(using: modelContext)
    }

    private func handleSelectedDayChange(from oldKey: String, to newKey: String) {
        timelineMapSelection = nil
        if scenePhase == .active, newKey == todayKey, oldKey != todayKey {
            captureManager.requestLocationFixForTodayTimeline()
        }
        if let index = recordedDayTimelines.firstIndex(where: { $0.dayKey == newKey }) {
            timelineWindow.prefetch(around: index)
        }
    }

    private func openCurrentDay(checkTodayExists: Bool = true) {
        guard !ProcessInfo.processInfo.isRunningForPreviews else { return }
        timelineWindow.prepare(using: modelContext)
        if scenePhase == .active, selectedDayKey == todayKey {
            captureManager.requestLocationFixForTodayTimeline()
        }
        if timelineWindow.selectLoadedDay(dayKey: todayKey) {
            MovesStartupInstrumentation.event("todaySelectedFromLoadedWindow")
            return
        }
        if checkTodayExists, timelineWindow.todayDay?.dayKey != todayKey { ensureCurrentDayExists() }
        timelineWindow.refreshToday()
        timelineWindow.navigate(toDayKey: todayKey)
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
        if selectedDayKey == lastForegroundDayKey, !timelineWindow.isNavigating {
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
        do {
            let duplicateKeys = try await inBackground(priority: .utility) {
                let context = ModelContext(container)
                var descriptor = FetchDescriptor<DayTimeline>()
                descriptor.propertiesToFetch = [\.dayKey, \.dayStart]
                let days = try context.fetch(descriptor)
                var seen = Set<String>()
                var duplicates = Set<String>()
                for day in days {
                    let key = day.dayKey.isEmpty ? DayTimeline.makeDayKey(for: day.dayStart) : day.dayKey
                    if !seen.insert(key).inserted { duplicates.insert(key) }
                }
                return duplicates
            }
            guard !duplicateKeys.isEmpty, !Task.isCancelled, !timelineWindow.isNavigating else { return }
            // Keep reparenting and cascade deletion serialized with location capture.
            let repository = SwiftDataTimelineRepository(modelContext: modelContext)
            guard try repository.mergeDuplicateDayTimelines(onlyDayKeys: duplicateKeys) > 0 else { return }
            TimelinePresentationCacheInvalidator.invalidateAll()
            timelineWindow.refreshToday(force: true)
            timelineWindow.reloadPreserving(dayKey: selectedDayKey, rehydrate: true)
        } catch is CancellationError {
            return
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
        guard !didRepairRecentMoveGaps, VisitGapFillingSettings.isEnabled() else { return }
        let visibleKey = selectedDayKey
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, visibleKey == selectedDayKey, !timelineWindow.isNavigating else { return }
        didRepairRecentMoveGaps = true

        let recentDayKeys = timelineWindow.recentDays.prefix(2).map(\.dayKey)
        for dayKey in recentDayKeys where !gapFilledDayKeys.contains(dayKey) && !hasDeletedRawData(dayKey: dayKey) {
            guard !Task.isCancelled, visibleKey == selectedDayKey, !timelineWindow.isNavigating else { return }
            rememberGapRepair(dayKey)
            _ = await captureManager.fillVisitGaps(onDayWithKey: dayKey)
        }
    }

    private func rememberGapRepair(_ dayKey: String) {
        if gapFilledDayKeys.count >= TimelineDayWindowStore.recentSidebarWindowSize * 2 {
            gapFilledDayKeys.formIntersection((timelineWindow.recentDays + recordedDayTimelines).map(\.dayKey))
        }
        gapFilledDayKeys.insert(dayKey)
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

            openPlaceInTimeline(placeID)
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

    private func selectOlderDay() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            _ = timelineWindow.selectAdjacent(older: true)
        }
    }

    private func selectNewerDay() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            _ = timelineWindow.selectAdjacent(older: false)
        }
    }

    private func jumpToDate(_ date: Date) {
        timelineWindow.prepare(using: modelContext)
        timelineWindow.navigate(to: Calendar.autoupdatingCurrent.startOfDay(for: date))
    }

    private func openPlaceInTimeline(_ placeID: UUID) {
        timelineWindow.prepare(using: modelContext)
        timelineWindow.navigate(toPlaceID: placeID)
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
            timelineWindow.reloadPreserving(dayKey: selectedDayKey, rehydrate: true)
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
