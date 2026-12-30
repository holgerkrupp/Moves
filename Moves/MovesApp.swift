//
//  MovesApp.swift
//  Moves
//
//  Created by Holger Krupp on 23.07.24.
//

import SwiftUI
import SwiftData
import CoreLocation
import AppIntents
import CloudKitSyncMonitor
#if canImport(UIKit)
import UIKit
#endif
import UserNotifications

@MainActor
enum MovesStartupMilestone {
    private(set) static var firstTimelineInteractive = false
    private(set) static var deferredMaintenanceComplete = false
    private static var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private static var maintenanceWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    static func markFirstTimelineInteractive() {
        guard !firstTimelineInteractive else { return }
        firstTimelineInteractive = true
        MovesStartupInstrumentation.event("firstTimelineInteractive")
        let pending = Array(waiters.values)
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    static func waitForFirstTimelineInteractive() async {
        guard !firstTimelineInteractive else { return }
        await withCheckedContinuation { continuation in
            if firstTimelineInteractive {
                continuation.resume()
            } else {
                waiters[UUID()] = continuation
            }
        }
    }

    static func markDeferredMaintenanceComplete() {
        guard !deferredMaintenanceComplete else { return }
        deferredMaintenanceComplete = true
        let pending = Array(maintenanceWaiters.values)
        maintenanceWaiters.removeAll()
        pending.forEach { $0.resume() }
    }

    static func waitForDeferredMaintenanceComplete() async {
        guard !deferredMaintenanceComplete else { return }
        await withCheckedContinuation { continuation in
            if deferredMaintenanceComplete {
                continuation.resume()
            } else {
                maintenanceWaiters[UUID()] = continuation
            }
        }
    }
}

final class MovesAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private(set) static var wasLaunchedForLocation = false

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        Self.wasLaunchedForLocation = launchOptions?[.location] != nil
        application.applicationSupportsShakeToEdit = true
        UNUserNotificationCenter.current().delegate = self
        DailyTimelineBackup.registerBackgroundTask()
        ShareMapAggregateBackgroundTask.register()
        RouteFileImportBackgroundTask.register()
        RouteWatchFolderBackgroundTask.register()
        ExplorationPreparationBackgroundTask.register()
        return true
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        resumeExplorationProtectionMigration(application)
    }

    /// Also called when the scene becomes active: a SwiftUI app never receives
    /// `applicationDidBecomeActive`, and preparation waits for this migration.
    func resumeExplorationProtectionMigration(_ application: UIApplication) {
        ExplorationPreparationBackgroundTask.reconcileInterruptedRun()
        guard application.isProtectedDataAvailable else { return }
        Task.detached(priority: .utility) {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            do {
                var complete = false
                while !complete, clock.now < deadline, !Task.isCancelled {
                    complete = try await ExplorationPreparation.runProtectionMigrationBatch()
                    await Task.yield()
                }
                if complete {
                    await MainActor.run { ExplorationPreparationBackgroundTask.schedule() }
                } else if !Task.isCancelled {
                    // A later utility pass continues from the durable inventory cursor.
                    try await Task.sleep(for: .seconds(2))
                    await MainActor.run { self.resumeExplorationProtectionMigration(application) }
                }
            } catch {
                UserDefaults.standard.set(error.localizedDescription, forKey: "Moves.exploration.protectionMigration.lastError")
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }
}

@MainActor
final class AppUndoController: ObservableObject {
    let manager = UndoManager()
}

struct MovesCommandActions {
    let showSettings: () -> Void
    let chooseDate: () -> Void
    let selectToday: () -> Void
    let selectOlderDay: () -> Void
    let selectNewerDay: () -> Void
    let canSelectOlderDay: Bool
    let canSelectNewerDay: Bool
}

private struct MovesCommandActionsKey: FocusedValueKey {
    typealias Value = MovesCommandActions
}

extension FocusedValues {
    var movesCommandActions: MovesCommandActions? {
        get { self[MovesCommandActionsKey.self] }
        set { self[MovesCommandActionsKey.self] = newValue }
    }
}

struct MovesCommands: Commands {
    @FocusedValue(\.movesCommandActions) private var actions

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                actions?.showSettings()
            }
            .keyboardShortcut(",", modifiers: .command)
            .disabled(actions == nil)
        }

        CommandMenu("Timeline") {
            Button("Today") {
                actions?.selectToday()
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(actions == nil)

            Button("Choose Date…") {
                actions?.chooseDate()
            }
            .keyboardShortcut("l", modifiers: .command)
            .disabled(actions == nil)

            Divider()

            Button("Previous Day") {
                actions?.selectOlderDay()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(actions?.canSelectOlderDay != true)

            Button("Next Day") {
                actions?.selectNewerDay()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(actions?.canSelectNewerDay != true)
        }
    }
}

@main
struct MovesApp: App {
    @UIApplicationDelegateAdaptor(MovesAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var runtime = MovesAppRuntime()

    init() {
        #if DEBUG
        MovesStartupInstrumentation.beginLaunch()
        #else
        MovesStartupInstrumentation.event("appInit")
        #endif
        MovesSyncDiagnostics.installEarlyCloudKitEventObservation()
        SyncMonitor.default.startMonitoring()
    }

    nonisolated static func makeModelContainer() throws -> ModelContainer {
        if ProcessInfo.processInfo.environment["MOVES_TEST_IN_MEMORY"] == "1" {
            // The macOS test host otherwise opens the user's real SwiftData
            // store before the test process connects. Keeping this switch
            // environment-driven leaves production storage unchanged while
            // making background/indexing tests isolated and repeatable.
            return try MovesTimelineStore.makeApplicationContainer(isStoredInMemoryOnly: true)
        } else {
            #if targetEnvironment(simulator)
            #if DEBUG
            if let fixture = TimelineSimulatorFixture.requested {
                return try fixture.makeContainer()
            }
            #endif
            return try MovesTimelineStore.makeApplicationContainer(isStoredInMemoryOnly: true)
            #else
            return try MovesTimelineStore.makeApplicationContainer()
            #endif
        }
    }

    nonisolated static func ensureCurrentDayExists(in container: ModelContainer) throws {
        MovesStartupInstrumentation.event("currentDayLookup")
        let context = ModelContext(container)
        let todayStart = Calendar.current.startOfDay(for: .now)
        let todayKey = DayTimeline.makeDayKey(for: todayStart)
        var descriptor = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { day in
                day.dayKey == todayKey
            }
        )
        descriptor.fetchLimit = 1

        guard try context.fetch(descriptor).isEmpty else { return }
        context.insert(DayTimeline(dayStart: todayStart))
        try context.save()
        MovesStartupInstrumentation.event("currentDayCreated")
    }

    var body: some Scene {
        WindowGroup {
            Group {
                switch runtime.preparationState {
                case .loading:
                    MovesLaunchPlaceholder()
                case .ready:
                    if let container = runtime.container {
                        readyContent(container: container)
                    } else {
                        runtimeDependencyFailureView
                    }
                case .failed(let failure):
                    MovesStoreOpenFailureView(
                        failure: failure,
                        retry: {
                            await runtime.retryPreparation()
                        }
                    )
                }
            }
            .task {
                await runtime.prepare()
            }
        }
        #if targetEnvironment(macCatalyst)
        .windowResizability(.contentSize)
        #endif
        .defaultSize(width: 1_100, height: 760)
        .commands {
            MovesCommands()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                ExplorationPreparationBackgroundTask.cancelAfterBackgroundingRun()
                appDelegate.resumeExplorationProtectionMigration(.shared)
                startActiveServices()
                if MovesStartupMilestone.firstTimelineInteractive,
                   !MovesStartupMilestone.deferredMaintenanceComplete {
                    startDeferredServices()
                }
                if MovesStartupMilestone.firstTimelineInteractive { updateExplorationMap() }
            } else {
                runtime.captureManager?.prepareForBackgroundPersistence()
                runtime.didStartActiveServices = false
                runtime.cancelDeferredMaintenance()
                if newPhase == .background, let container = runtime.container {
                    #if DEBUG
                    ExplorationPreparationBackgroundTask.cancelActiveRun()
                    #endif
                    ExplorationPreparationBackgroundTask.runAfterBackgrounding(in: container)
                }
            }
        }
    }

    @ViewBuilder
    private func readyContent(container: ModelContainer) -> some View {
        if let captureManager = runtime.captureManager,
           let healthWorkoutRouteAutoImporter = runtime.healthWorkoutRouteAutoImporter,
           let cloudDataPresencePublisher = runtime.cloudDataPresencePublisher,
           let locationServiceSyncManager = runtime.locationServiceSyncManager,
           let multiDevicePresenceManager = runtime.multiDevicePresenceManager,
           let importCoordinator = runtime.importCoordinator,
           let routeFileImporter = runtime.routeFileImporter,
           let routeWatchFolderManager = runtime.routeWatchFolderManager,
           let importedRouteDataSummary = runtime.importedRouteDataSummary,
           let diagnostics = runtime.syncDiagnostics {
            Group {
                #if targetEnvironment(macCatalyst)
                ContentView()
                    .frame(
                        minWidth: 720,
                        maxWidth: .infinity,
                        minHeight: 520,
                        maxHeight: .infinity
                    )
                #else
                ContentView()
                #endif
            }
            .modelContainer(container)
            .environmentObject(captureManager)
            .environmentObject(runtime.undoController)
            .environmentObject(healthWorkoutRouteAutoImporter)
            .environmentObject(cloudDataPresencePublisher)
            .environmentObject(locationServiceSyncManager)
            .environmentObject(multiDevicePresenceManager)
            .environmentObject(importCoordinator)
            .environmentObject(routeFileImporter)
            .environmentObject(routeWatchFolderManager)
            .environmentObject(importedRouteDataSummary)
            .environmentObject(diagnostics)
            .task {
                startActiveServices()
            }
            .task {
                await MovesStartupMilestone.waitForFirstTimelineInteractive()
                guard !Task.isCancelled else { return }
                startDeferredServices()
                updateExplorationMap()
            }
        } else {
            runtimeDependencyFailureView
        }
    }

    private var runtimeDependencyFailureView: some View {
        runtime.logMissingRequiredDependency()
        return MovesRuntimeDependencyFailureView(retry: {
            await runtime.retryPreparation(force: true)
        })
    }

    private func startActiveServices() {
        #if DEBUG && targetEnvironment(simulator)
        guard !TimelineSimulatorFixture.skipsLaunchWork else { return }
        #endif
        guard scenePhase == .active, runtime.isReady else { return }
        runtime.configureIntentRuntime()
        guard !runtime.didStartActiveServices else { return }
        runtime.didStartActiveServices = true

        guard let captureManager = runtime.captureManager,
              let multiDevicePresenceManager = runtime.multiDevicePresenceManager else { return }

        MovesStartupInstrumentation.event("activeServicesStart")
        runtime.routeFileImporter?.resumeInterruptedImport()
        Task {
            if captureManager.isLocationTrackingAvailable {
                await captureManager.start()
                await multiDevicePresenceManager.refreshPresence()
            }
        }
    }

    /// Reveals what was recorded since the last visit, once the timeline is usable.
    private func updateExplorationMap() {
        #if DEBUG
        #if targetEnvironment(simulator)
        guard !TimelineSimulatorFixture.skipsLaunchWork else { return }
        #endif
        guard scenePhase == .active, !ProcessInfo.processInfo.isRunningUnitTests,
              let container = runtime.container else { return }
        ExplorationPreparationBackgroundTask.updateRecentDaysWhileActive(in: container)
        #endif
    }

    private func startDeferredServices() {
        #if DEBUG && targetEnvironment(simulator)
        guard !TimelineSimulatorFixture.skipsLaunchWork else { return }
        #endif
        guard scenePhase == .active,
              !MovesStartupMilestone.deferredMaintenanceComplete,
              !runtime.didStartDeferredServices,
              let captureManager = runtime.captureManager,
              let healthWorkoutRouteAutoImporter = runtime.healthWorkoutRouteAutoImporter,
              let cloudDataPresencePublisher = runtime.cloudDataPresencePublisher,
              let locationServiceSyncManager = runtime.locationServiceSyncManager,
              let container = runtime.container else { return }

        runtime.startDeferredRuntimeServices()
        cloudDataPresencePublisher.startObserving()
        locationServiceSyncManager.startObserving()
        // As a test host, the app would take over the imports its tests are running.
        if !ProcessInfo.processInfo.isRunningUnitTests {
            runtime.importCoordinator?.restorePersistedStateIfNeeded()
            runtime.routeFileImporter?.restorePersistedStateIfNeeded()
            runtime.routeFileImporter?.resumeInterruptedImport()
        }
        runtime.importedRouteDataSummary?.startObserving()
        MovesStartupInstrumentation.event("deferredMaintenanceStart")
        DailyTimelineBackup.scheduleNextRun()
        ShareMapAggregateBackgroundTask.scheduleNextRun()
        RouteFileImportBackgroundTask.schedule()
        RouteWatchFolderBackgroundTask.schedule()
        ExplorationPreparationBackgroundTask.schedule()
        runtime.routeWatchFolderManager?.scanIfNeeded()
        runtime.deferredMaintenanceTask = Task(priority: .utility) {
            await captureManager.refreshHistoricalBackfill()
            guard !Task.isCancelled else { return }
            captureManager.retryPendingRouteMatches()
            healthWorkoutRouteAutoImporter.refreshInterruptedHistoricalImportState()
            await healthWorkoutRouteAutoImporter.startIfNeeded()
            guard !Task.isCancelled else { return }
            await cloudDataPresencePublisher.publishNow()
            guard !Task.isCancelled else { return }
            await locationServiceSyncManager.syncNewSamplesIfEnabled()
            guard !Task.isCancelled else { return }
            await ImportedTransportModeRefinement.run(in: container)
            guard !Task.isCancelled else { return }
            runtime.startDeferredDiagnostics()
            MovesStartupInstrumentation.event("deferredMaintenanceEnd")
            MovesStartupMilestone.markDeferredMaintenanceComplete()
        }
    }
}

private struct MovesLaunchPlaceholder: View {
    var body: some View {
        ZStack {
            Color("AccentColor")
                .ignoresSafeArea()

            Image("LaunchLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 200, height: 200)
                .accessibilityHidden(true)
        }
    }
}

private struct MovesStoreOpenFailureView: View {
    let failure: MovesStoreOpenFailure
    let retry: () async -> Void

    @State private var copiedDiagnostics = false
    @State private var showsTechnicalDetails = false

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 54))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text("Moves couldn't open your local data")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(failure.message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                LabeledContent("Status", value: dispositionTitle)

                DisclosureGroup("Technical details", isExpanded: $showsTechnicalDetails) {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Attempt", value: failure.attemptedMode.title)
                        LabeledContent("Domain", value: failure.domain ?? "Unknown")
                        LabeledContent("Code", value: failure.code.map(String.init) ?? "Unknown")
                        LabeledContent(
                            "Time",
                            value: failure.occurredAt.formatted(date: .abbreviated, time: .standard)
                        )
                    }
                    .font(.caption)
                    .padding(.top, 8)
                }

                Text(recoveryGuidance)
                    .font(.callout)
                    .foregroundStyle(.secondary)

                VStack(spacing: 12) {
                    Button {
                        Task { await retry() }
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        UIPasteboard.general.string = MovesStoreRecovery.diagnosticsReport(for: failure)
                        copiedDiagnostics = true
                    } label: {
                        Label(
                            copiedDiagnostics ? "Diagnostics Copied" : "Copy Diagnostics",
                            systemImage: copiedDiagnostics ? "checkmark" : "doc.on.doc"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                Text("Retrying never deletes or recreates your local store.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 520)
            .padding(32)
        }
        .background(Color(.systemGroupedBackground))
    }

    private var dispositionTitle: String {
        switch failure.disposition {
        case .retryable: return "Retryable"
        case .persistent: return "Needs attention"
        case .unknown: return "Unknown"
        }
    }

    private var recoveryGuidance: String {
        switch failure.disposition {
        case .retryable:
            return "Check your network connection and iCloud account, then try again. Your local files have not been changed."
        case .persistent:
            return "Restart Moves after checking for app and system updates. If this continues, copy the diagnostics before contacting support."
        case .unknown:
            return "Try again once. If the problem continues, copy the diagnostics before contacting support."
        }
    }
}

private struct MovesRuntimeDependencyFailureView: View {
    let retry: () async -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.orange)
            Text("Moves couldn't prepare its services")
                .font(.title2.bold())
            Text("A required app service is unavailable. Retry preparation to continue.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Retry") {
                Task { await retry() }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum MovesAppPreparationState: Equatable {
    case loading
    case ready
    case failed(MovesStoreOpenFailure)
}

@MainActor
final class MovesAppRuntime: ObservableObject {
    typealias ContainerFactory = @Sendable () throws -> ModelContainer
    typealias DiagnosticsFactory = @MainActor (ModelContainer) -> MovesSyncDiagnostics

    let undoController = AppUndoController()

    @Published private(set) var container: ModelContainer?
    @Published private(set) var isReady = false
    @Published private(set) var storeOpenFailure: MovesStoreOpenFailure?
    @Published private(set) var preparationState: MovesAppPreparationState = .loading
    var didStartActiveServices = false

    private(set) var captureManager: MovesLocationCaptureManager?
    private(set) var watchRouteInbox: WatchRouteInbox?
    private(set) var healthWorkoutRouteAutoImporter: HealthWorkoutRouteAutoImportManager?
    private(set) var cloudDataPresencePublisher: MovesCloudDataPresencePublisher?
    private(set) var syncDiagnostics: MovesSyncDiagnostics?
    private(set) var locationServiceSyncManager: LocationServiceSyncManager?
    private(set) var multiDevicePresenceManager: MultiDevicePresenceManager?
    private(set) var importCoordinator: ImportCoordinator?
    private(set) var routeFileImporter: RouteFileImporter?
    private(set) var routeWatchFolderManager: RouteWatchFolderManager?
    private(set) var importedRouteDataSummary: ImportedRouteDataSummaryStore?

    private var prepareTask: Task<Void, Never>?
    private(set) var didStartDeferredServices = false
    var deferredMaintenanceTask: Task<Void, Never>?
    private var retryObserver: NSObjectProtocol?
    private var didLogMissingRequiredDependency = false
    private let applicationContainerFactory: ContainerFactory
    private let localFallbackContainerFactory: ContainerFactory
    private let diagnosticsFactory: DiagnosticsFactory
    private let initializesServices: Bool

    init(
        applicationContainerFactory: @escaping ContainerFactory = {
            try MovesApp.makeModelContainer()
        },
        localFallbackContainerFactory: @escaping ContainerFactory = {
            try MovesTimelineStore.makeApplicationContainer(
                cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
            )
        },
        initializesServices: Bool = true,
        diagnosticsFactory: @escaping DiagnosticsFactory = {
            MovesSyncDiagnostics(modelContainer: $0)
        }
    ) {
        self.applicationContainerFactory = applicationContainerFactory
        self.localFallbackContainerFactory = localFallbackContainerFactory
        self.initializesServices = initializesServices
        self.diagnosticsFactory = diagnosticsFactory
        storeOpenFailure = MovesStoreRecovery.lastFailure
        retryObserver = NotificationCenter.default.addObserver(
            forName: .movesCloudKitRetryRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.retryPreparation()
            }
        }
    }

    deinit {
        if let retryObserver {
            NotificationCenter.default.removeObserver(retryObserver)
        }
    }

    func retryPreparation(force: Bool = false) async {
        SyncMonitor.default.startMonitoring()
        if let prepareTask {
            await prepareTask.value
        }

        if isReady, storeOpenFailure == nil, !force { return }
        resetPreparedState()
        preparationState = .loading
        await prepare()
    }

    func logMissingRequiredDependency() {
        guard !didLogMissingRequiredDependency else { return }
        didLogMissingRequiredDependency = true
        MovesStartupInstrumentation.event("runtimeRequiredDependencyMissing")
    }

    func startDeferredRuntimeServices() {
        guard !didStartDeferredServices else { return }
        didStartDeferredServices = true
        if container != nil {
            MovesAppShortcuts.updateAppShortcutParameters()
        }
    }

    func configureIntentRuntime() {
        guard !didConfigureIntentRuntime,
              let container,
              let captureManager else { return }
        didConfigureIntentRuntime = true
        MovesIntentRuntime.shared.configure(
            modelContainer: container,
            captureManager: captureManager
        )
    }

    private(set) var didConfigureIntentRuntime = false

    func startDeferredDiagnostics() {
        syncDiagnostics?.startObservingTimeline()
    }

    func cancelDeferredMaintenance() {
        deferredMaintenanceTask?.cancel()
        deferredMaintenanceTask = nil
        didStartDeferredServices = false
        syncDiagnostics?.suspendTimelineObservation()
    }

    func prepare() async {
        guard preparationState == .loading else { return }
        if let prepareTask {
            await prepareTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.prepareTask = nil }
            var attemptedMode = MovesStoreOpenMode.cloudKit
            do {
                let preparationInterval = MovesStartupInstrumentation.signposter.beginInterval("runtimePreparation")
                defer { MovesStartupInstrumentation.signposter.endInterval("runtimePreparation", preparationInterval) }
                let container: ModelContainer
                do {
                    MovesStartupInstrumentation.event("modelContainerOpenStart")
                    let containerOpenState = MovesStartupInstrumentation.signposter.beginInterval("modelContainerOpen")
                    do {
                        let factory = self.applicationContainerFactory
                        container = try await Task.detached(priority: .userInitiated) {
                            try factory()
                        }.value
                    } catch {
                        MovesStartupInstrumentation.signposter.endInterval("modelContainerOpen", containerOpenState)
                        throw error
                    }
                    MovesStartupInstrumentation.event("modelContainerOpenEnd")
                    MovesStartupInstrumentation.signposter.endInterval("modelContainerOpen", containerOpenState)
                    MovesStartupInstrumentation.event("modelContainerReady")
                    MovesStoreRecovery.clear()
                    self.storeOpenFailure = nil
                } catch {
                    self.storeOpenFailure = MovesStoreRecovery.record(
                        error,
                        attemptedMode: .cloudKit
                    )
                    attemptedMode = .localFallback
                    // Open the same store without the CloudKit integration as a
                    // non-destructive fallback. No file is deleted or replaced;
                    // local edits remain available while sync is repaired.
                    let fallbackFactory = self.localFallbackContainerFactory
                    container = try await Task.detached(priority: .utility) {
                        try fallbackFactory()
                    }.value
                }

                if self.initializesServices {
                    #if !targetEnvironment(macCatalyst)
                    try await Task.detached(priority: .utility) {
                        try MovesApp.ensureCurrentDayExists(in: container)
                    }.value
                    #endif

                    let captureManager = MovesStartupInstrumentation.measureConstruction("captureManagerConstruction") {
                        MovesLocationCaptureManager(modelContainer: container)
                    }
                    // WatchConnectivity must be activated during launch so an OS-delivered route
                    // is not lost while the user is still waiting for the first screen.
                    let watchRouteInbox = MovesStartupInstrumentation.measureConstruction("watchInboxConstruction") {
                        WatchRouteInbox(modelContainer: container)
                    }
                    let healthWorkoutRouteAutoImporter = MovesStartupInstrumentation.measureConstruction("healthImporterConstruction") {
                        HealthWorkoutRouteAutoImportManager(modelContainer: container)
                    }
                    let cloudDataPresencePublisher = MovesStartupInstrumentation.measureConstruction("cloudPresenceConstruction") {
                        MovesCloudDataPresencePublisher(modelContainer: container)
                    }
                    let locationServiceSyncManager = MovesStartupInstrumentation.measureConstruction("locationSyncConstruction") {
                        LocationServiceSyncManager(modelContainer: container)
                    }
                    let multiDevicePresenceManager = MovesStartupInstrumentation.measureConstruction("devicePresenceConstruction") {
                        MultiDevicePresenceManager(modelContainer: container)
                    }
                    let routeFileImporter = MovesStartupInstrumentation.measureConstruction("routeImporterConstruction") {
                        RouteFileImportBackgroundTask.sharedImporter { container }
                    }
                    let importCoordinator = routeFileImporter.importCoordinator

                    self.captureManager = captureManager
                    self.watchRouteInbox = watchRouteInbox
                    self.healthWorkoutRouteAutoImporter = healthWorkoutRouteAutoImporter
                    self.cloudDataPresencePublisher = cloudDataPresencePublisher
                    self.locationServiceSyncManager = locationServiceSyncManager
                    self.multiDevicePresenceManager = multiDevicePresenceManager
                    self.importCoordinator = importCoordinator
                    self.routeFileImporter = routeFileImporter
                    self.routeWatchFolderManager = MovesStartupInstrumentation.measureConstruction("watchFolderConstruction") {
                        RouteWatchFolderManager(importer: routeFileImporter)
                    }
                    self.importedRouteDataSummary = MovesStartupInstrumentation.measureConstruction("routeSummaryConstruction") {
                        ImportedRouteDataSummaryStore(modelContainer: container)
                    }

                    if MovesAppDelegate.wasLaunchedForLocation {
                        // A Core Location relaunch can happen while the scene is
                        // still in the background. Start native low-energy
                        // monitoring as soon as the store and capture service are
                        // ready; the active-scene path is not sufficient here.
                        await captureManager.start()
                    }

                }

                let diagnosticsInterval = MovesStartupInstrumentation.signposter.beginInterval("syncDiagnosticsConstruction")
                self.syncDiagnostics = self.diagnosticsFactory(container)
                MovesStartupInstrumentation.signposter.endInterval("syncDiagnosticsConstruction", diagnosticsInterval)

                self.container = container
                isReady = true
                preparationState = .ready
                MovesStartupInstrumentation.event("runtimeReady")
                MovesStartupInstrumentation.event("minimumStateReady")
            } catch {
                let failure = MovesStoreRecovery.record(
                    error,
                    attemptedMode: attemptedMode
                )
                storeOpenFailure = failure
                preparationState = .failed(failure)
            }
        }
        prepareTask = task
        await task.value
    }

    private func resetPreparedState() {
        deferredMaintenanceTask?.cancel()
        deferredMaintenanceTask = nil
        syncDiagnostics?.suspendTimelineObservation()
        container = nil
        captureManager = nil
        watchRouteInbox = nil
        healthWorkoutRouteAutoImporter = nil
        cloudDataPresencePublisher = nil
        syncDiagnostics = nil
        locationServiceSyncManager = nil
        multiDevicePresenceManager = nil
        importCoordinator = nil
        routeFileImporter = nil
        routeWatchFolderManager = nil
        importedRouteDataSummary = nil
        didStartActiveServices = false
        didConfigureIntentRuntime = false
        didStartDeferredServices = false
        isReady = false
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Synthetic data for simulator launches only. Build the in-memory store before
/// publishing it, with no file, network or system location dependencies.
enum TimelineSimulatorFixture: String, Sendable {
    case ordinary
    case dense
    case veryDense = "very-dense"
    /// Raw fixes in a store on disk that later launches reuse. Unlike the others it
    /// runs the work that follows a launch, so that work can be measured.
    case recorded

    static var requested: Self? {
        guard let selection = ProcessInfo.processInfo.environment["MOVES_UI_FIXTURE"] else { return nil }
        return Self(rawValue: selection)
    }

    static var skipsLaunchWork: Bool { requested.map { $0 != .recorded } ?? false }

    func makeContainer(today: Date = .now, calendar: Calendar = .current) throws -> ModelContainer {
        if self == .recorded { return try Self.makeRecordedContainer(today: today, calendar: calendar) }
        let container = try MovesTimelineStore.makeApplicationContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let today = calendar.startOfDay(for: today)
        let currentDay: (moves: Int, fixes: Int) = switch self {
        case .ordinary: (12, 500)
        case .dense: (120, 5_000)
        case .veryDense: (120, 20_000)
        case .recorded: (0, 0)
        }
        let activity: [(moves: Int, fixes: Int)] = [currentDay, (0, 0), (5, 200), (12, 500), (3, 80), (8, 330)]
        let titles = ["Harbor Steps", "Market Hall", "Waterfront Park", "Hilltop Library"]
        for (offset, count) in activity.enumerated() {
            try Task.checkCancellation()
            guard let start = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let day = DayTimeline(dayStart: start)
            context.insert(day)
            guard count.moves > 0 else { continue }

            for index in 0..<count.moves {
                let departure = start.addingTimeInterval(7_200 + Double(index) * 600)
                let arrival = departure.addingTimeInterval(480)
                let latitude = 37.795 + Double(index % 12) * 0.002
                let longitude = -122.395 - Double(offset) * 0.002
                let mode: TransportMode = index.isMultiple(of: 3) ? .cycling : .walking
                let place = VisitPlace(arrivalDate: departure.addingTimeInterval(-120),
                    departureDate: departure, latitude: latitude, longitude: longitude,
                    horizontalAccuracy: 8, userLabel: titles[index % titles.count])
                context.insert(place)
                place.dayTimeline = day

                let key = "simulator-fixture-\(offset)-\(index)"
                let move = MoveSegment(dedupeKey: key, startDate: departure, endDate: arrival,
                    transportMode: mode, distanceMeters: 720, stepCount: mode == .walking ? 900 : nil)
                context.insert(move)
                move.dayTimeline = day
                move.startPlace = place
                let fixCount = count.fixes / count.moves + (index < count.fixes % count.moves ? 1 : 0)
                for fix in 0..<fixCount {
                    let progress = Double(fix) / Double(max(1, fixCount - 1))
                    let coordinate = CLLocationCoordinate2D(
                        latitude: latitude + progress * 0.002,
                        longitude: longitude + progress * 0.008
                    )
                    let location = CLLocation(coordinate: coordinate, altitude: 20, horizontalAccuracy: 8,
                        verticalAccuracy: 10, course: 90, speed: 1.5,
                        timestamp: departure.addingTimeInterval(progress * 480))
                    let sample = LocationSample(location: location, source: .routeTracking, dedupeKey: "\(key)-\(fix)")
                    context.insert(sample)
                    sample.dayTimeline = day
                    sample.moveSegment = move
                }
            }
        }
        try context.save()
        return container
    }

    private static func makeRecordedContainer(today: Date, calendar: Calendar) throws -> ModelContainer {
        let folder = URL.temporaryDirectory.appending(path: "recorded-fixture", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let container = try MovesTimelineStore.makeApplicationContainer(
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none,
            timelineStoreURL: folder.appending(path: "timeline.store"),
            cacheStoreURL: folder.appending(path: "cache.store")
        )
        let context = ModelContext(container)
        guard try context.fetchCount(FetchDescriptor<LocationSample>()) == 0 else { return container }
        let today = calendar.startOfDay(for: today)
        for offset in 0..<60 {
            guard let start = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            let day = DayTimeline(dayStart: start)
            context.insert(day)
            // Trips of 25 minutes with 35 minutes at each stop between them.
            let trips = offset < 2 ? 12 : 3
            let fixesPerTrip = offset < 2 ? 400 : 100
            for trip in 0..<trips {
                let departure = start.addingTimeInterval(Double(trip) * 3_600 + 600)
                for fix in 0..<fixesPerTrip {
                    let progress = Double(fix) / Double(fixesPerTrip - 1)
                    let along = trip.isMultiple(of: 2) ? progress : 1 - progress
                    let location = CLLocation(
                        coordinate: CLLocationCoordinate2D(
                            latitude: 37.76 + along * 0.02 + sin(progress * 40) * 0.0003,
                            longitude: -122.45 + along * 0.02
                        ),
                        altitude: 20, horizontalAccuracy: 8, verticalAccuracy: 10, course: 90, speed: 1.5,
                        timestamp: departure.addingTimeInterval(progress * 1_500)
                    )
                    let sample = LocationSample(location: location, source: .routeTracking,
                                                dedupeKey: "recorded-\(offset)-\(trip)-\(fix)")
                    context.insert(sample)
                    sample.dayTimeline = day
                }
            }
            try context.save()
        }
        return container
    }
}
#endif
