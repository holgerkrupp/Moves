//
//  MovesSettingsView.swift
//  Raul
//
//  Settings screen extracted from ContentView.
//

import Foundation
import Combine
import CloudKitSyncMonitor
import CoreLocation
import ESADesignKit
import HealthKit
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

struct MovesSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var routeWatchFolderManager: RouteWatchFolderManager
    @Query(sort: \DayTimeline.dayStart, order: .forward)
    private var queriedDayTimelines: [DayTimeline]
    @AppStorage(MapMarkerDisplaySettings.showsBigMarkersKey) private var showsBigMarkers = false
    @AppStorage(LandscapeLayoutSettings.controlsOnLeftKey) private var landscapeControlsOnLeft = false
    @AppStorage(DailyTimelineBackup.isEnabledKey) private var dailyBackupIsEnabled = false
    @AppStorage(DailyTimelineBackup.formatKey) private var dailyBackupFormat = DailyTimelineBackupFormat.gpx.rawValue
    @AppStorage(DailyTimelineBackup.usesMonthlyFoldersKey) private var dailyBackupUsesMonthlyFolders = false
    @AppStorage(VisitGapFillingSettings.isEnabledKey) private var automaticallyFillsVisitGaps = VisitGapFillingSettings.defaultIsEnabled

    let dayTimelines: [DayTimeline]
    let selectedDayKey: String
    let captureManager: MovesLocationCaptureManager
    let importCoordinator: ImportCoordinator

    @State private var isExporting = false
    @State private var isBuildingExport = false
    @State private var exportDocument: TimelineExportDocument?
    @State private var exportContentType: UTType = .xml
    @State private var exportFilename = "moves-export"
    @State private var exportMessage = ""
    @State private var isShowingExportMessage = false
    @State private var hasDedupeUndoSnapshot = false
    @State private var isConfirmingHistoricalDeduplication = false
    @State private var isRunningHistoricalDeduplication = false
    @State private var isUndoingHistoricalDeduplication = false
    @State private var maintenanceMessage = ""
    @State private var isShowingMaintenanceMessage = false
    @State private var dailyBackupMessage = ""
    @State private var isShowingDailyBackupMessage = false
    @State private var isRunningDailyBackup = false
    @State private var dailyBackupDidFail = false
    @State private var isShowingRouteFileImporter = false
    @State private var isShowingRouteImportOptions = false
    @State private var routeImportMessage = ""
    @State private var isShowingRouteImportMessage = false
    @State private var routeImportConfiguration = RouteFileImportConfiguration()
    @ObservedObject private var routeFileImporter: RouteFileImporter

    init(
        dayTimelines: [DayTimeline],
        selectedDayKey: String,
        captureManager: MovesLocationCaptureManager,
        routeFileImporter: RouteFileImporter,
        importCoordinator: ImportCoordinator,
        modelContext: ModelContext
    ) {
        self.dayTimelines = dayTimelines
        self.selectedDayKey = selectedDayKey
        self.captureManager = captureManager
        self.importCoordinator = importCoordinator
        _routeFileImporter = ObservedObject(wrappedValue: routeFileImporter)
    }

    private var selectedDay: DayTimeline? {
        availableDayTimelines.first(where: { $0.dayKey == selectedDayKey })
    }

    /// The timeline pager passes only its bounded launch window. Full-history data is
    /// fetched only after this settings screen is opened, where it is needed for export.
    private var availableDayTimelines: [DayTimeline] {
        queriedDayTimelines.isEmpty ? dayTimelines : queriedDayTimelines
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        SettingsAppearanceDetailView(
                            showsBigMarkers: $showsBigMarkers,
                            controlsOnLeft: $landscapeControlsOnLeft
                        )
                    } label: {
                        SettingsMenuRow(
                            title: "Appearance",
                            subtitle: "Route display, map markers, and app icon",
                            systemImage: "paintpalette.fill",
                            tint: .blue
                        )
                    }

                    NavigationLink {
                        MovesHelpIndexView()
                    } label: {
                        SettingsMenuRow(
                            title: String(localized: "Documentation"),
                            subtitle: String(localized: "Guides, features, and troubleshooting"),
                            systemImage: "book.closed.fill",
                            tint: .indigo
                        )
                    }

                    NavigationLink {
                        RegularPlacesSettingsView()
                    } label: {
                        SettingsMenuRow(
                            title: "Regular Places",
                            subtitle: "Manage Home, Work, and other recognized areas",
                            systemImage: "mappin.and.ellipse",
                            tint: MovesPalette.place,
                            status: nil
                        )
                    }

                    NavigationLink {
                        SettingsTrackingDetailView(
                            captureManager: captureManager,
                            automaticallyFillsVisitGaps: $automaticallyFillsVisitGaps
                        )
                    } label: {
                        SettingsMenuRow(
                            title: "Tracking",
                            subtitle: captureManager.isLocationTrackingAvailable
                                ? "Background listening and real route tracking"
                                : "Location tracking is unavailable",
                            systemImage: "location.fill",
                            tint: MovesPalette.routeTracking,
                            status: captureManager.isTemporaryRouteTrackingActive ? "Active" : nil
                        )
                    }
                    .disabled(!captureManager.isLocationTrackingAvailable)

                    NavigationLink {
                        SettingsIntegrationDetailView()
                    } label: {
                        SettingsMenuRow(
                            title: "Integrations",
                            subtitle: "Location servers and flight lookup",
                            systemImage: "arrow.triangle.2.circlepath",
                            tint: .purple
                        )
                    }

                    NavigationLink {
                        SettingsExportDetailView(
                            dayTimelines: availableDayTimelines,
                            isBuildingExport: isBuildingExport,
                            dailyBackupIsEnabled: $dailyBackupIsEnabled,
                            dailyBackupFormat: $dailyBackupFormat,
                            dailyBackupUsesMonthlyFolders: $dailyBackupUsesMonthlyFolders,
                            dailyBackupMessage: $dailyBackupMessage,
                            dailyBackupDidFail: $dailyBackupDidFail,
                            isRunningDailyBackup: $isRunningDailyBackup,
                            export: export,
                            backUpYesterday: backUpYesterday
                        )
                    } label: {
                        SettingsMenuRow(
                            title: "Export & Backup",
                            subtitle: "Save timeline data or back up to iCloud Drive",
                            systemImage: "square.and.arrow.up.fill",
                            tint: .orange
                        )
                    }

                    NavigationLink {
                        SettingsImportDetailView(
                            modelContext: modelContext,
                            routeFileImporter: routeFileImporter,
                            importCoordinator: importCoordinator,
                            isShowingRouteImportOptions: $isShowingRouteImportOptions,
                            routeWatchFolderIsEnabled: routeWatchFolderManager.isEnabled
                        )
                    } label: {
                        SettingsMenuRow(
                            title: "Import",
                            subtitle: routeFileImporter.isImporting
                                ? routeFileImporter.importProgressText
                                : "Routes, workouts, and watch folders",
                            systemImage: "square.and.arrow.down.fill",
                            tint: MovesPalette.routeTracking,
                            status: routeFileImporter.isImporting ? "In progress" : nil
                        )
                    }

                    NavigationLink {
                        maintenanceSettingsDestination
                    } label: {
                        SettingsMenuRow(
                            title: "Data Maintenance",
                            subtitle: "Raw data, deduplication and restore",
                            systemImage: "wrench.and.screwdriver.fill",
                            tint: .gray
                        )
                    }
                } header: {
                    Text("Moves")
                }

#if DEBUG
                Section {
                    NavigationLink {
                        StartupPerformanceDebugView()
                    } label: {
                        SettingsMenuRow(
                            title: "Startup Performance",
                            subtitle: "Launch phases, counters, and large-history check",
                            systemImage: "speedometer",
                            tint: .green
                        )
                    }

                    NavigationLink {
                        ExplorationDebugView()
                    } label: {
                        SettingsMenuRow(
                            title: "Exploration Debug",
                            subtitle: "Prepared map, progress, import, and export",
                            systemImage: "map.fill",
                            tint: .indigo
                        )
                    }

                    NavigationLink {
                        PhotosIntegrationDebugView()
                    } label: {
                        SettingsMenuRow(
                            title: "Photos Integration",
                            subtitle: "Import photo visits and preview location writes",
                            systemImage: "photo.on.rectangle.angled",
                            tint: .pink
                        )
                    }
                } header: {
                    Text("Debug")
                }
#endif

                Section {
                    CloudKitSyncStatusCard()
                } header: {
                    Text("Status")
                }

                Section {
                    CreatedByView(
                        gitURL: URL(string: "https://github.com/holgerkrupp/Moves")
                    )
                    .padding(.vertical, 4)
                } header: {
                    Text("About")
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background {
                LinearGradient(
                    colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }

        .fileExporter(
            isPresented: $isExporting,
            document: exportDocument,
            contentType: exportContentType,
            defaultFilename: exportFilename
        ) { result in
            switch result {
            case .success(let url):
                exportMessage = "Exported to \(url.lastPathComponent)"
            case .failure(let error):
                exportMessage = "Export failed: \(error.localizedDescription)"
            }
            isShowingExportMessage = true
        }
        .sheet(isPresented: $isShowingRouteImportOptions) {
            RouteFileImportOptionsView(configuration: $routeImportConfiguration) {
                isShowingRouteImportOptions = false
                Task { @MainActor in
                    await Task.yield()
                    isShowingRouteFileImporter = true
                }
            }
        }
        .fileImporter(
            isPresented: $isShowingRouteFileImporter,
            allowedContentTypes: RouteFileImportContentTypes.allowed,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { @MainActor in
                    if importCoordinator.enqueueRouteFiles(urls, configuration: routeImportConfiguration) {
                        routeImportMessage = urls.count == 1
                            ? "Added \(urls[0].lastPathComponent) to the import queue."
                            : "Added \(urls.count) files to the import queue."
                    } else {
                        routeImportMessage = importCoordinator.lastErrorMessage
                            ?? "The selected files could not be added to the import queue."
                    }
                    isShowingRouteImportMessage = true
                }
            case .failure(let error):
                routeImportMessage = "File import failed: \(error.localizedDescription)"
                isShowingRouteImportMessage = true
            }
        }
        .onAppear {
            hasDedupeUndoSnapshot = TimelineDeduplicationSnapshotStore.hasSnapshot
            DailyTimelineBackup.scheduleNextRun()
        }
        .onChange(of: dailyBackupIsEnabled) { _, _ in
            if let error = DailyTimelineBackup.scheduleNextRun() {
                dailyBackupMessage = error.localizedDescription
                isShowingDailyBackupMessage = true
            }
        }
        .onChange(of: dailyBackupFormat) { _, _ in
            DailyTimelineBackup.scheduleNextRun()
        }
        .onChange(of: dailyBackupUsesMonthlyFolders) { _, _ in
            DailyTimelineBackup.scheduleNextRun()
        }
        .confirmationDialog(
            "Deduplicate Existing Data?",
            isPresented: $isConfirmingHistoricalDeduplication,
            titleVisibility: .visible
        ) {
            Button("Deduplicate", role: .destructive) {
                runHistoricalDeduplication()
            }

            Button(role: .cancel) {}
        } message: {
            Text("Moves will merge old duplicate places and moves. For duplicate stays at the same location/time, it keeps the one that best fits surrounding moves (or the longer stay if there is no move context). A snapshot is saved first so you can undo.")
        }
        .alert("Export", isPresented: $isShowingExportMessage) {
        } message: {
            Text(exportMessage)
        }
        .alert("Data Maintenance", isPresented: $isShowingMaintenanceMessage) {
        } message: {
            Text(maintenanceMessage)
        }
        .alert("Route File Import", isPresented: $isShowingRouteImportMessage) {
        } message: {
            Text(routeImportMessage)
        }
        .alert("Daily iCloud Backup", isPresented: $isShowingDailyBackupMessage) {
        } message: {
            Text(dailyBackupMessage)
        }
    }

    private func export(_ format: TimelineExportFormat, scope: TimelineExportScope) {
        guard !isBuildingExport else { return }
        let dayKeys: [String]?
        let scopeName: String

        switch scope {
        case .allDays:
            guard !availableDayTimelines.isEmpty else {
                exportMessage = "No timeline data available yet."
                isShowingExportMessage = true
                return
            }
            dayKeys = nil
            scopeName = "all-days"

        case .selectedDay:
            guard let selectedDay else {
                exportMessage = "No day selected for export."
                isShowingExportMessage = true
                return
            }
            dayKeys = [selectedDay.dayKey]
            scopeName = selectedDay.dayKey
        }

        isBuildingExport = true
        // The export reads the store, so it needs edits that are not saved yet.
        try? modelContext.save()
        let container = modelContext.container
        Task {
            defer { isBuildingExport = false }
            let payload = try? await withBackgroundDays(dayKeys: dayKeys, in: container) { days in
                TimelineExporter.makePayload(days: days, format: format, fileStem: "moves-\(scopeName)")
            }
            guard let payload else {
                exportMessage = format == .rawFixesCSV
                    ? "No captured OS location fixes are available for this export."
                    : "Could not build export file."
                isShowingExportMessage = true
                return
            }
            let data = await RawLocationFixExporter.addingMotion(to: payload.data, during: payload.motionInterval,
                                                                  stored: payload.motionEvidence)
            exportDocument = TimelineExportDocument(data: data)
            exportContentType = payload.contentType
            exportFilename = payload.filename
            isExporting = true
        }
    }

    private var maintenanceSettingsDestination: some View {
        SettingsMaintenanceDetailView(
            isRunningDeduplication: $isRunningHistoricalDeduplication,
            isUndoingDeduplication: $isUndoingHistoricalDeduplication,
            hasUndoSnapshot: $hasDedupeUndoSnapshot,
            deduplicate: { isConfirmingHistoricalDeduplication = true },
            undo: undoHistoricalDeduplication
        )
    }

    private func backUpYesterday() {
        guard !isRunningDailyBackup else { return }
        isRunningDailyBackup = true

        let container = modelContext.container
        Task { @MainActor in
            defer { isRunningDailyBackup = false }
            do {
                let url = try await DailyTimelineBackup.saveYesterday(in: container)
                dailyBackupDidFail = false
                dailyBackupMessage = "Saved \(url.lastPathComponent) to iCloud Drive/Moves. It may take a moment to appear in the Files app."
            } catch {
                dailyBackupDidFail = true
                dailyBackupMessage = "Backup failed: \(error.localizedDescription)"
                DailyTimelineBackup.log.error("Manual backup failed: \(String(describing: error), privacy: .public)")
            }
            isShowingDailyBackupMessage = true
        }
    }

    @MainActor
    private func runHistoricalDeduplication() {
        guard !isRunningHistoricalDeduplication, !isUndoingHistoricalDeduplication else { return }

        isRunningHistoricalDeduplication = true

        Task { @MainActor in
            defer { isRunningHistoricalDeduplication = false }

            do {
                let repository = SwiftDataTimelineRepository(modelContext: modelContext)
                let snapshot = try repository.createUndoSnapshot()
                try TimelineDeduplicationSnapshotStore.save(snapshot)

                let report = try repository.runHistoricalDeduplication()
                hasDedupeUndoSnapshot = TimelineDeduplicationSnapshotStore.hasSnapshot

                if report.totalRemovedCount == 0 {
                    maintenanceMessage = "No duplicates were found in existing data. A restore snapshot is still available."
                } else {
                    maintenanceMessage = "Deduplication merged \(report.removedDayTimelineCount) duplicate day record(s), removed \(report.removedPlaceCount) place duplicate(s), and removed \(report.removedMoveCount) move duplicate(s). Duplicate stays now keep the best-fitting entry (or the longer one without move context). You can undo this run from Settings."
                }
            } catch {
                maintenanceMessage = "Deduplication failed: \(error.localizedDescription)"
            }

            isShowingMaintenanceMessage = true
        }
    }

    @MainActor
    private func undoHistoricalDeduplication() {
        guard hasDedupeUndoSnapshot, !isUndoingHistoricalDeduplication, !isRunningHistoricalDeduplication else {
            return
        }

        isUndoingHistoricalDeduplication = true

        Task { @MainActor in
            defer { isUndoingHistoricalDeduplication = false }

            do {
                let snapshot = try TimelineDeduplicationSnapshotStore.load()
                let repository = SwiftDataTimelineRepository(modelContext: modelContext)
                try repository.restoreFromUndoSnapshot(snapshot)
                try TimelineDeduplicationSnapshotStore.clear()
                hasDedupeUndoSnapshot = TimelineDeduplicationSnapshotStore.hasSnapshot
                maintenanceMessage = "Restored the previous timeline snapshot from before deduplication."
            } catch {
                maintenanceMessage = "Could not restore snapshot: \(error.localizedDescription)"
            }

            isShowingMaintenanceMessage = true
        }
    }

}

private struct SettingsMenuRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let tint: Color
    var status: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let status {
                Text(status)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }
}

#if DEBUG
private struct StartupPerformanceDebugView: View {
    private static let events = [
        "appInit", "modelContainerOpenStart", "modelContainerOpenEnd", "modelContainerReady", "currentDayLookup",
        "currentDayCreated", "runtimeReady", "firstContentViewConstruction",
        "initialTimelineWindowLoadStart", "initialTimelineWindowLoadEnd", "todaySelectedFromInitialWindow",
        "selectedDayPresentationStart", "selectedDayPresentationEnd",
        "selectedDayMapPresentationStart", "selectedDayMapPresentationEnd",
        "selectedDaySourceQueryStart", "selectedDaySourceQueryEnd", "selectedDaySourceCacheHit",
        "selectedDaySourceRequestJoined", "selectedDaySourceQueryCancelled",
        "firstTimelineInteractive", "firstRecordedRouteDisplayed", "mapKitMounted",
        "activeServicesStart", "deferredMaintenanceStart",
        "deferredMaintenanceEnd", "todayMoveFetch", "todayPlaceFetch",
        "todayLocationSampleFetch", "devicePresenceRefresh", "devicePresenceFetch",
        "devicePresenceSave", "diagnosticsSnapshotQuery"
    ]

    @State private var benchmark: StartupHistoryBenchmarkResult?
    @State private var isRunningBenchmark = false
    @State private var benchmarkError: String?

    var body: some View {
        List {
            Section(String("Last Launch")) {
                metric("App init → interactive Timeline", interval: "appInit", to: "firstTimelineInteractive")
                metric("Container open", interval: "modelContainerOpenStart", to: "modelContainerOpenEnd")
                metric("Initial bounded day window", interval: "initialTimelineWindowLoadStart", to: "initialTimelineWindowLoadEnd")
                metric("Selected-day presentation", interval: "selectedDayPresentationStart", to: "selectedDayPresentationEnd")
                metric("Selected-day map", interval: "selectedDayMapPresentationStart", to: "selectedDayMapPresentationEnd")
                metric("Container ready → interactive", interval: "modelContainerReady", to: "firstTimelineInteractive")
                metric("Interactive → maintenance complete", interval: "firstTimelineInteractive", to: "deferredMaintenanceEnd")
                ForEach(Self.events, id: \.self) { event in
                    let count = UserDefaults.standard.integer(forKey: "Moves.startup.counter.\(event)")
                    if count > 0 {
                        LabeledContent(event, value: "\(count)")
                    }
                }
            }

            Section(String("Structural Checks")) {
                structuralCheck("Initial recent-day load is bounded", count: "dayTimelineRecentWindowFetch", maximum: 1)
                structuralCheck("Today fallback reloads", count: "dayTimelineExplicitWindowReload", maximum: 0)
                structuralCheck("Presence startup owner", count: "devicePresenceRefresh", maximum: 1)
                structuralCheck("Active-services startup owner", count: "activeServicesStart", maximum: 1)
                structuralCheck("Today move fetch", count: "todayMoveFetch", maximum: 1)
                structuralCheck("Today place fetch", count: "todayPlaceFetch", maximum: 1)
                structuralCheck("Today sample fetch", count: "todayLocationSampleFetch", maximum: 1)
                Text(verbatim: "Counters reset automatically at process launch. Open this screen after Today first becomes interactive.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section(String("Large History Fixture")) {
                Text(verbatim: "Creates 10,000 synthetic day records in a temporary in-memory store, then measures the same bounded newest-days query used by the Timeline pager and a day-key lookup. No personal timeline data is read or changed.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button {
                    Task { await runBenchmark() }
                } label: {
                    if isRunningBenchmark {
                        Label(String("Measuring…"), systemImage: "hourglass")
                    } else {
                        Label(String("Run 10,000-day check"), systemImage: "play.fill")
                    }
                }
                .disabled(isRunningBenchmark)

                if let benchmark {
                    LabeledContent(String("Fixture records"), value: benchmark.recordCount.formatted())
                    LabeledContent(String("Bounded pager rows"), value: benchmark.boundedRowCount.formatted())
                    LabeledContent(String("Fixture insert + save"), value: benchmark.fixtureWriteMilliseconds.formatted(.number.precision(.fractionLength(1))) + " ms")
                    LabeledContent(String("Newest 60 query"), value: benchmark.boundedQueryMilliseconds.formatted(.number.precision(.fractionLength(1))) + " ms")
                    LabeledContent(String("Warm newest 60 query"), value: benchmark.warmBoundedQueryMilliseconds.formatted(.number.precision(.fractionLength(1))) + " ms")
                    LabeledContent(String("Day-key lookup"), value: benchmark.dayKeyQueryMilliseconds.formatted(.number.precision(.fractionLength(1))) + " ms")
                    Label(benchmark.passed ? String("Bounded result passed") : String("Bounded result failed"), systemImage: benchmark.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(benchmark.passed ? .green : .red)
                }
                if let benchmarkError {
                    Text(benchmarkError).font(.footnote).foregroundStyle(.red)
                }
            }

            Section(String("Schema Index Review")) {
                Text(verbatim: "The benchmark records baseline query timings without changing the CloudKit-backed schema. Add an index only after repeated device measurements show a material win and the production migration path is verified.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                Button(String("Reset startup measurements"), role: .destructive) {
                    for event in Self.events {
                        UserDefaults.standard.removeObject(forKey: "Moves.startup.counter.\(event)")
                        UserDefaults.standard.removeObject(forKey: "Moves.startup.time.\(event)")
                    }
                }
            }
        }
        .navigationTitle(String("Startup Performance"))
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func metric(_ title: String, interval start: String, to end: String) -> some View {
        let startTime = UserDefaults.standard.double(forKey: "Moves.startup.time.\(start)")
        let endTime = UserDefaults.standard.double(forKey: "Moves.startup.time.\(end)")
        if startTime > 0, endTime >= startTime {
            LabeledContent(title, value: ((endTime - startTime) * 1_000).formatted(.number.precision(.fractionLength(1))) + " ms")
        }
    }

    private func structuralCheck(_ title: String, count event: String, maximum: Int) -> some View {
        let count = UserDefaults.standard.integer(forKey: "Moves.startup.counter.\(event)")
        let passed = count <= maximum
        return LabeledContent {
            Label(String("\(count) / \(maximum)"), systemImage: passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(passed ? .green : .red)
        } label: {
            Text(title)
        }
    }

    @MainActor
    private func runBenchmark() async {
        isRunningBenchmark = true
        benchmarkError = nil
        defer { isRunningBenchmark = false }
        do {
            let container = try await Task.detached(priority: .utility) {
                let container = try MovesTimelineStore.makeApplicationContainer(isStoredInMemoryOnly: true)
                let worker = StartupHistoryBenchmarkWorker(modelContainer: container)
                return try await worker.run()
            }.value
            benchmark = container
        } catch {
            benchmarkError = error.localizedDescription
        }
    }
}

private struct StartupHistoryBenchmarkResult: Sendable {
    let recordCount: Int
    let boundedRowCount: Int
    let fixtureWriteMilliseconds: Double
    let boundedQueryMilliseconds: Double
    let warmBoundedQueryMilliseconds: Double
    let dayKeyQueryMilliseconds: Double
    let passed: Bool
}

@ModelActor
private actor StartupHistoryBenchmarkWorker {
    func run() throws -> StartupHistoryBenchmarkResult {
        let recordCount = 10_000
        let newestDay = Calendar.current.startOfDay(for: .now)
        let start = Date.now
        for offset in 0..<recordCount {
            guard let date = Calendar.current.date(byAdding: .day, value: -offset, to: newestDay) else { continue }
            modelContext.insert(DayTimeline(dayStart: date))
        }
        try modelContext.save()
        let fixtureMilliseconds = Date.now.timeIntervalSince(start) * 1_000

        var newestDescriptor = FetchDescriptor<DayTimeline>(sortBy: [SortDescriptor(\.dayStart, order: .reverse)])
        newestDescriptor.fetchLimit = TimelineDayWindowStore.recentSidebarWindowSize
        let queryStart = Date.now
        let newestDays = try modelContext.fetch(newestDescriptor)
        let boundedMilliseconds = Date.now.timeIntervalSince(queryStart) * 1_000
        let warmQueryStart = Date.now
        _ = try modelContext.fetch(newestDescriptor)
        let warmBoundedMilliseconds = Date.now.timeIntervalSince(warmQueryStart) * 1_000

        let newestKey = DayTimeline.makeDayKey(for: newestDay)
        let dayPredicate = #Predicate<DayTimeline> { $0.dayKey == newestKey }
        var dayDescriptor = FetchDescriptor<DayTimeline>(predicate: dayPredicate)
        dayDescriptor.fetchLimit = 1
        let lookupStart = Date.now
        let matchingDay = try modelContext.fetch(dayDescriptor).first
        let keyMilliseconds = Date.now.timeIntervalSince(lookupStart) * 1_000

        return StartupHistoryBenchmarkResult(
            recordCount: recordCount,
            boundedRowCount: newestDays.count,
            fixtureWriteMilliseconds: fixtureMilliseconds,
            boundedQueryMilliseconds: boundedMilliseconds,
            warmBoundedQueryMilliseconds: warmBoundedMilliseconds,
            dayKeyQueryMilliseconds: keyMilliseconds,
            passed: newestDays.count == TimelineDayWindowStore.recentSidebarWindowSize
                && matchingDay?.dayKey == newestKey
                && fixtureMilliseconds.isFinite
        )
    }
}
#endif

private struct SettingsAppearanceDetailView: View {
    @Binding var showsBigMarkers: Bool
    @Binding var controlsOnLeft: Bool
    @AppStorage(TrackingRouteDisplayMode.storageKey) private var routeDisplayMode: TrackingRouteDisplayMode = .reconstructed
    @AppStorage(TimelineDisplayZone.storageKey) private var displayTimeZoneIdentifier = ""

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Map") {
                    Toggle("Show big map markers", isOn: $showsBigMarkers)
                    Text("When this is off, maps use small dots so more of the map stays visible.")
                        .settingsHelpText()

                    Divider()

                    Toggle("Controls on left in landscape", isOn: $controlsOnLeft)
                    Text("Places, moves, and edit controls can be swapped to the left for comfortable one-handed use.")
                        .settingsHelpText()
                }

                SettingsCard(title: "Location Display") {
                    Picker("Route display", selection: $routeDisplayMode) {
                        ForEach(TrackingRouteDisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)

                    Text(routeDisplayMode == .rawOSLocationFixes
                         ? "Show individual OS location fixes alongside saved move routes. Raw fixes are not connected to each other."
                         : "Show reconstructed routes alongside visits and movement in the timeline.")
                        .settingsHelpText()
                }

                SettingsCard(title: "Time Zone") {
                    NavigationLink {
                        TimelineTimeZonePicker()
                    } label: {
                        LabeledContent("Show days in") {
                            Text(verbatim: displayTimeZoneIdentifier.isEmpty
                                 ? String(localized: "Automatic") : displayTimeZoneIdentifier)
                        }
                    }
                    Text("Automatic shows each entry in the local time of where you were. A fixed time zone shows all times and day boundaries in that zone.")
                        .settingsHelpText()
                }

                AppIconPickerSection()
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .settingsDetailBackground()
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct TimelineTimeZonePicker: View {
    @AppStorage(TimelineDisplayZone.storageKey) private var selection = ""
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var identifiers: [String] {
        let all = ["UTC"] + TimeZone.knownTimeZoneIdentifiers.filter { $0 != "UTC" && $0 != "GMT" }
        guard !search.isEmpty else { return all }
        return all.filter { $0.replacing("_", with: " ").localizedStandardContains(search) }
    }

    var body: some View {
        List {
            if search.isEmpty {
                row("", title: String(localized: "Automatic"))
            }
            ForEach(identifiers, id: \.self) { identifier in
                row(identifier, title: identifier.replacing("_", with: " "))
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
        .navigationTitle("Time Zone")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ identifier: String, title: String) -> some View {
        Button {
            selection = identifier
            dismiss()
        } label: {
            HStack {
                Text(verbatim: title)
                    .foregroundStyle(.primary)
                Spacer()
                if let zone = TimelineTimeZones.zone(identifier) {
                    Text(verbatim: TimelineTimeZones.label(zone, at: .now))
                        .foregroundStyle(.secondary)
                }
                if selection == identifier {
                    Image(systemName: "checkmark")
                }
            }
        }
        .accessibilityAddTraits(selection == identifier ? .isSelected : [])
    }
}

private struct SettingsTrackingDetailView: View {
    let captureManager: MovesLocationCaptureManager
    @Binding var automaticallyFillsVisitGaps: Bool
    @AppStorage(RailwayTrackSettings.isEnabledKey) private var checksRailwayTracks = false
    @AppStorage(RailwayTrackSettings.drawsRoutesKey) private var drawsRoutesAlongTracks = false
    @AppStorage(MotionRouteTrackingSettings.isEnabledKey) private var startsRouteTrackingOnMovement = MotionRouteTrackingSettings.defaultIsEnabled

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                CloudKitSyncStatusCard()
                MovesSyncDiagnosticsCard()
                MultiDeviceSettingsCard()

                SettingsCard(title: "Background Tracking") {
                    Toggle("Automatically fill missing moves", isOn: $automaticallyFillsVisitGaps)
                    Text("When iOS reports two consecutive visits without movement between them, Moves creates an estimated move from the available location and motion data.")
                        .settingsHelpText()
                }

                SettingsCard(title: "Train Detection") {
                    Toggle("Check railway tracks automatically", isOn: $checksRailwayTracks)
                        .onChange(of: checksRailwayTracks) { RailwayTrackSettings.answerQuestion(allows: false) }
                    Text("Compares newly recorded trips with railway tracks from OpenStreetMap to recognize trains. This sends the areas around your trips (for long trips, small areas that roughly show the course) to overpass-api.de. Requires “Automatically fill missing moves”.")
                        .settingsHelpText()
                    Toggle("Draw train trips along the tracks", isOn: $drawsRoutesAlongTracks)
                    Text("Shows train trips along railway tracks from OpenStreetMap instead of straight lines. This sends areas covering the whole course of each train trip, including older ones, to overpass-api.de. Map data © OpenStreetMap contributors.")
                        .settingsHelpText()
                }

                SettingsCard(title: "Route Tracking") {
                    Toggle("Start when I start moving", isOn: $startsRouteTrackingOnMovement)
                        .onChange(of: startsRouteTrackingOnMovement) {
                            captureManager.updateMovementWatcher()
                        }
                    Text("Moves can start a 30-minute Real Route Tracking session from sustained motion activity, GPS fixes that confirm a walk, or a location update that shows you are driving. It can continue the session while you keep moving. Detailed recording uses more battery, and the first part of a trip may be missing because iOS decides when to deliver updates. The battery and Low Power Mode safeguards still apply.")
                        .settingsHelpText()
                    NavigationLink {
                        RouteTrackingSettingsSheet(captureManager: captureManager)
                    } label: {
                        SettingsNavigationRow(
                            title: "Real Route Tracking",
                            systemImage: "location.viewfinder",
                            status: captureManager.isTemporaryRouteTrackingActive ? "Active" : nil
                        )
                    }
                    .buttonStyle(.plain)

                    Text("Use frequent GPS updates when you need a detailed route. Battery use is higher while it is enabled.")
                        .settingsHelpText()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .settingsDetailBackground()
        .navigationTitle("Tracking")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsIntegrationDetailView: View {
    @EnvironmentObject private var locationServiceSyncManager: LocationServiceSyncManager

    var body: some View {
        List {
            Section {
                ForEach(LocationService.allCases) { service in
                    NavigationLink {
                        LocationServiceSettingsView(service: service)
                    } label: {
                        SettingsMenuRow(
                            title: service.title,
                            subtitle: "Upload recorded points",
                            systemImage: service.systemImage,
                            tint: .purple,
                            status: locationServiceSyncManager.connectionSummary(for: service)
                        )
                    }
                }
            } footer: {
                Text("Optionally upload recorded points to one or more supported cloud or self-hosted location servers.")
            }

            if FlightLookupAccess.isAllowed {
                FlightLookupSettingsSection()
                FlightPathSettingsSection()
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .settingsDetailBackground()
        .navigationTitle("Integrations")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct FlightLookupSettingsSection: View {
    @State private var gateway = AeroDataBoxGateway.rapidAPI
    @State private var key = ""
    @State private var isSaved = false
    @State private var saveFailed = false

    var body: some View {
        Section {
            Picker("Key from", selection: $gateway) {
                ForEach(AeroDataBoxGateway.allCases) { gateway in
                    Text(verbatim: gateway.title).tag(gateway)
                }
            }
            .disabled(isSaved)
            if isSaved {
                Label("Key saved on this device", systemImage: "checkmark.circle.fill")
                Button("Remove Key", role: .destructive) {
                    AeroDataBoxCredentials.remove()
                    isSaved = false
                }
            } else {
                SecureField("API key", text: $key)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Save Key") {
                    let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    isSaved = AeroDataBoxCredentials(gateway: gateway, key: trimmed).save()
                    saveFailed = !isSaved
                    if isSaved { key = "" }
                }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("Get a key", destination: gateway.signupURL)
            }
            if saveFailed {
                Text("The key could not be saved.").foregroundStyle(.red)
            }
        } header: {
            Text("Flight Lookup (AeroDataBox)")
        } footer: {
            Text("Find the flight number of a recorded flight with your own AeroDataBox account. When you search, the approximate start and end of that flight and its departure time are sent to AeroDataBox through the service that issued your key. The provider’s plan, limits and terms apply; free plans are for non-commercial use.")
        }
        .task {
            guard let saved = AeroDataBoxCredentials.load() else { return }
            gateway = saved.gateway
            isSaved = true
        }
    }
}

private struct FlightPathSettingsSection: View {
    @State private var key = ""
    @State private var isSaved = false
    @State private var isChecking = false
    @State private var errorMessage: String?

    var body: some View {
        Section {
            if isSaved {
                Label("Key saved on this device", systemImage: "checkmark.circle.fill")
                Button("Remove Key", role: .destructive) {
                    FlightAwareKey.remove()
                    isSaved = false
                }
            } else {
                SecureField("API key", text: $key)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Check and Save Key") {
                    Task { await checkAndSave() }
                }
                .disabled(isChecking || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Link("Get a key", destination: FlightAwareProvider.signupURL)
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
        } header: {
            Text("Flight Path (FlightAware)")
        } footer: {
            Text("Load the path a plane really flew with your own FlightAware AeroAPI key, from a flight’s actions menu. A search sends the two airport codes and a time window to FlightAware. A Personal key reaches back 10 days and is for personal use; older flights need a Standard plan. FlightAware’s prices and terms apply.")
        }
        .task {
            isSaved = FlightAwareKey.load() != nil
        }
    }

    private func checkAndSave() async {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        isChecking = true
        defer { isChecking = false }
        errorMessage = nil
        do {
            try await FlightAwareProvider(key: trimmed).verifyKey()
            isSaved = FlightAwareKey.save(trimmed)
            if isSaved {
                key = ""
            } else {
                errorMessage = String(localized: "The key could not be saved.")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct SettingsExportDetailView: View {
    let dayTimelines: [DayTimeline]
    let isBuildingExport: Bool
    @Binding var dailyBackupIsEnabled: Bool
    @Binding var dailyBackupFormat: String
    @Binding var dailyBackupUsesMonthlyFolders: Bool
    @Binding var dailyBackupMessage: String
    @Binding var dailyBackupDidFail: Bool
    @Binding var isRunningDailyBackup: Bool
    let export: (TimelineExportFormat, TimelineExportScope) -> Void
    let backUpYesterday: () -> Void
    @State private var isExportingDatabase = false

    private var dailyBackupDescription: String {
        let fileExtension = DailyTimelineBackupFormat(rawValue: dailyBackupFormat)?
            .timelineExportFormat.fileExtension ?? "gpx"
        if dailyBackupUsesMonthlyFolders {
            return "Files are saved to iCloud Drive/Moves/YYYY/MM/Moves-YYYY-MM-DD.\(fileExtension)"
        }
        return "Files are saved to iCloud Drive/Moves/Moves-YYYY-MM-DD.\(fileExtension). iOS runs the backup after midnight when it can."
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                if isBuildingExport {
                    ProgressView("Preparing…")
                }

                SettingsCard(title: "GPX Export") {
                    SettingsActionRow(title: "Selected Day (.gpx)", systemImage: "calendar", isDisabled: dayTimelines.isEmpty || isBuildingExport) {
                        export(.gpx, .selectedDay)
                    }
                    SettingsActionRow(title: "All Days (.gpx)", systemImage: "calendar.badge.clock", isDisabled: dayTimelines.isEmpty || isBuildingExport) {
                        export(.gpx, .allDays)
                    }
                }

                SettingsCard(title: "Raw Location Fixes") {
                    Text("Export captured OS fixes with their original timestamps and accuracy. No interpolated routes or imported geometry. Negative accuracy or speed values mean unavailable. On iPhone, this device's motion activity from about the last seven days is included.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    SettingsActionRow(title: "Selected Day Raw Fixes (.csv)", systemImage: "calendar", isDisabled: dayTimelines.isEmpty || isBuildingExport) {
                        export(.rawFixesCSV, .selectedDay)
                    }
                    SettingsActionRow(title: "All Days Raw Fixes (.csv)", systemImage: "tablecells", isDisabled: dayTimelines.isEmpty || isBuildingExport) {
                        export(.rawFixesCSV, .allDays)
                    }
                }

                SettingsCard(title: "Other Export Formats") {
                    SettingsActionRow(title: "Selected Day (.geojson)", systemImage: "map", isDisabled: dayTimelines.isEmpty || isBuildingExport) {
                        export(.geoJSON, .selectedDay)
                    }
                    SettingsActionRow(title: "All Days (.geojson)", systemImage: "map.fill", isDisabled: dayTimelines.isEmpty || isBuildingExport) {
                        export(.geoJSON, .allDays)
                    }
                    SettingsActionRow(title: "All Days Places+Moves (.csv)", systemImage: "tablecells", isDisabled: dayTimelines.isEmpty || isBuildingExport) {
                        export(.csv, .allDays)
                    }
                }

                SettingsCard(title: "Full Database") {
                    Text("A ZIP with a copy of this device’s SQLite database: every stored record, including your places and location history. It is not encrypted, and data that iCloud has not delivered to this device yet is not included.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    SettingsActionRow(
                        title: isExportingDatabase ? "Preparing…" : "Export Database (.zip)",
                        systemImage: "cylinder.split.1x2",
                        isDisabled: isExportingDatabase
                    ) {
                        isExportingDatabase = true
                    }
                }

                SettingsCard(title: "Daily iCloud Drive Backup") {
                    Toggle("Back up yesterday every night", isOn: $dailyBackupIsEnabled)
                    if dailyBackupIsEnabled {
                        Picker("Format", selection: $dailyBackupFormat) {
                            Text(verbatim: "GPX (.gpx)").tag("gpx")
                            Text(verbatim: "GeoJSON (.geojson)").tag("geoJSON")
                            Text(verbatim: "CSV (.csv)").tag("csv")
                        }
                        Toggle("Organize in year/month folders", isOn: $dailyBackupUsesMonthlyFolders)
                        SettingsActionRow(
                            title: isRunningDailyBackup ? "Backing up…" : "Back up yesterday now",
                            systemImage: "icloud.and.arrow.up",
                            isDisabled: isRunningDailyBackup,
                            action: backUpYesterday
                        )
                    }
                    if !dailyBackupMessage.isEmpty {
                        Text(dailyBackupMessage)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(dailyBackupDidFail ? Color.red : Color.green)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(dailyBackupDescription)
                        .settingsHelpText()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .settingsDetailBackground()
        .modifier(TimelineDatabaseExportModifier(isRequested: $isExportingDatabase))
        .navigationTitle("Export & Backup")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsImportDetailView: View {
    let modelContext: ModelContext
    @ObservedObject var routeFileImporter: RouteFileImporter
    let importCoordinator: ImportCoordinator
    @Binding var isShowingRouteImportOptions: Bool
    let routeWatchFolderIsEnabled: Bool

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Route Sources") {
                    NavigationLink {
                        RouteWatchFolderSettingsView()
                    } label: {
                        SettingsNavigationRow(title: "Automatic route import", systemImage: "folder.badge.gearshape", status: routeWatchFolderIsEnabled ? "On" : nil)
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        HealthWorkoutRouteImportSettingsView()
                    } label: {
                        SettingsNavigationRow(title: "Apple Health workout routes", systemImage: "figure.run", status: HKHealthStore.isHealthDataAvailable() ? nil : "Unavailable")
                    }
                    .buttonStyle(.plain)

                    SettingsActionRow(
                        title: routeFileImporter.isImporting ? "Importing route files…" : "Import route files",
                        systemImage: "square.and.arrow.down",
                        isDisabled: routeFileImporter.isImporting
                    ) {
                        isShowingRouteImportOptions = true
                    }

                    NavigationLink {
                        ImportedRouteDataView(modelContext: modelContext)
                    } label: {
                        SettingsNavigationRow(title: "Manage imported route data", systemImage: "line.3.horizontal.decrease.circle", status: nil)
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        FailedRouteImportsView(importer: routeFileImporter)
                    } label: {
                        SettingsNavigationRow(
                            title: "Failed Imports",
                            systemImage: "calendar.badge.exclamationmark",
                            status: routeFileImporter.failedImports.isEmpty ? nil : routeFileImporter.failedImports.count.formatted()
                        )
                    }
                    .buttonStyle(.plain)
                }

                if routeFileImporter.state != .idle {
                    SettingsCard(title: "Import Progress") {
                        if !routeFileImporter.importPhase.isEmpty {
                            Label(
                                routeFileImporter.importPhase,
                                systemImage: routeFileImporter.importPhase.contains("Naming") ? "mappin.and.ellipse" : "arrow.triangle.2.circlepath"
                            )
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(MovesPalette.routeTracking)
                        }
                        if let progress = routeFileImporter.importProgress {
                            ProgressView(value: progress).tint(MovesPalette.routeTracking)
                        } else {
                            ProgressView().tint(MovesPalette.routeTracking)
                        }
                        Text(routeFileImporter.importProgressText).settingsHelpText()
                        HStack {
                            Button(routeFileImporter.isImporting ? "Pause" : "Resume") {
                                routeFileImporter.isImporting ? importCoordinator.pauseRouteImport() : importCoordinator.resumeRouteImport()
                            }
                            Button("Restart") { routeFileImporter.restart() }
                            Button("Stop Import", role: .destructive) { importCoordinator.cancelRouteImport() }
                        }
                    }
                }

                Text("Imports GPS tracks from running, cycling, walking, and hiking workouts. Existing location points are deduplicated automatically.")
                    .settingsHelpText()
                    .padding(.horizontal, 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .settingsDetailBackground()
        .navigationTitle("Import")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsMaintenanceDetailView: View {
    @Binding var isRunningDeduplication: Bool
    @Binding var isUndoingDeduplication: Bool
    @Binding var hasUndoSnapshot: Bool
    let deduplicate: () -> Void
    let undo: () -> Void
    @AppStorage(RawDataRetention.isEnabledKey) private var deletesOldRawData = false
    @State private var isConfirmingRawDataDeletion = false

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Raw Data") {
                    Toggle("Delete raw data after 30 days", isOn: Binding(
                        get: { deletesOldRawData },
                        set: { isOn in
                            if isOn { isConfirmingRawDataDeletion = true } else { deletesOldRawData = false }
                        }
                    ))
                    .confirmationDialog(
                        "Delete Raw Data After 30 Days?",
                        isPresented: $isConfirmingRawDataDeletion,
                        titleVisibility: .visible
                    ) {
                        Button("Delete Automatically", role: .destructive) { deletesOldRawData = true }
                        Button(role: .cancel) {}
                    } message: {
                        Text("This also applies to your existing history, on all devices that sync with iCloud, and cannot be undone. It starts the next time you open Moves. To keep a copy, export the raw location fixes first.")
                    }
                    Text("Keeps your places and trips, including the shape of recorded routes. Removes location points outside trips, surplus route tracking points and motion history. Older days can then no longer be rebuilt.")
                        .settingsHelpText()
                }

                SettingsCard(title: "Timeline Data") {
                    SettingsActionRow(
                        title: isRunningDeduplication ? "Deduplicating existing data…" : "Deduplicate existing data",
                        systemImage: "wand.and.stars",
                        isDisabled: isRunningDeduplication || isUndoingDeduplication,
                        action: deduplicate
                    )
                    SettingsActionRow(
                        title: isUndoingDeduplication ? "Restoring previous data…" : "Undo last deduplication",
                        systemImage: "arrow.uturn.backward.circle",
                        isDisabled: !hasUndoSnapshot || isRunningDeduplication || isUndoingDeduplication,
                        action: undo
                    )
                    Text("Before deduplication, Moves creates a local snapshot so you can restore the previous state with one tap.")
                        .settingsHelpText()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .settingsDetailBackground()
        .navigationTitle("Data Maintenance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private extension View {
    func settingsHelpText() -> some View {
        font(.system(size: 12, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    func settingsDetailBackground() -> some View {
        background {
            LinearGradient(
                colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
    }
}

private struct CloudKitSyncStatusCard: View {
    @StateObject private var syncMonitor = SyncMonitor.default
    @EnvironmentObject private var diagnostics: MovesSyncDiagnostics
    @State private var copiedDiagnostics = false

    private var isSetupInProgress: Bool {
        if case .inProgress = syncMonitor.setupState { return true }
        return false
    }

    private var isImportInProgress: Bool {
        if case .inProgress = syncMonitor.importState { return true }
        return false
    }

    private var isExportInProgress: Bool {
        if case .inProgress = syncMonitor.exportState { return true }
        return false
    }

    private var isSyncing: Bool {
        isSetupInProgress || isImportInProgress || isExportInProgress
    }

    private var statusText: String {
        if isSetupInProgress {
            return "Preparing iCloud"
        }
        if isImportInProgress && isExportInProgress {
            return "Uploading and downloading"
        }
        if isImportInProgress {
            return "Downloading from iCloud"
        }
        if isExportInProgress {
            return "Uploading to iCloud"
        }
        if let details = diagnostics.lastErrorDetails {
            if details.code == 134419, details.domain == NSCocoaErrorDomain {
                let failures = diagnostics.consecutiveFailureCount(for: details.stage)
                if failures > 2 {
                    return "Repeated sync deferrals — review diagnostics"
                }
                return failures > 1
                    ? "Repeatedly waiting for system scheduling"
                    : "Temporarily deferred by the system"
            }
            if details.disposition == .persistent {
                return "Persistent iCloud sync issue"
            }
            if details.disposition == .retryable {
                return "iCloud sync temporarily deferred"
            }
        }
        switch syncMonitor.syncStateSummary {
        case .error:
            return "iCloud sync needs attention"
        case .unknown:
            return "iCloud sync status unavailable"
        default:
            return syncMonitor.syncStateSummary.description
        }
    }

    private var errors: [(String, MovesSyncDiagnostics.ErrorDetails)] {
        [
            ("Setup", syncMonitor.setupError.map {
                MovesSyncDiagnostics.errorDetails(for: $0, stage: .cloudKitSetup)
            }),
            ("Import", syncMonitor.importError.map {
                MovesSyncDiagnostics.errorDetails(for: $0, stage: .cloudKitImport)
            }),
            ("Export", syncMonitor.exportError.map {
                MovesSyncDiagnostics.errorDetails(for: $0, stage: .cloudKitExport)
            })
        ].compactMap { name, details in details.map { (name, $0) } }
    }

    private var storeFailure: MovesSyncDiagnostics.ErrorDetails? {
        guard let failure = diagnostics.storeOpenFailure else { return nil }
        return MovesSyncDiagnostics.ErrorDetails(
            stage: .cloudKitSetup,
            disposition: MovesSyncDiagnostics.ErrorDisposition(rawValue: failure.disposition.rawValue) ?? .unknown,
            domain: failure.domain,
            code: failure.code,
            message: failure.message,
            recoverySuggestion: "Your local timeline was kept. Retry after fixing the iCloud account or app update.",
            occurredAt: failure.occurredAt
        )
    }

    var body: some View {
        SettingsCard(title: "iCloud Sync") {
            HStack(spacing: 12) {
                Image(systemName: syncMonitor.syncStateSummary.symbolName)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(syncMonitor.syncStateSummary.symbolColor)
                    .frame(width: 24)

                Text(statusText)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))

                Spacer(minLength: 8)

                if isSyncing {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("iCloud sync in progress")
                }
            }

            if errors.isEmpty, let storeFailure {
                syncErrorRow(title: "Store setup", details: storeFailure)
            } else if errors.isEmpty, let lastError = diagnostics.lastErrorDetails {
                syncErrorRow(title: lastError.stage.displayName, details: lastError)
            } else {
                ForEach(errors, id: \.0) { name, details in
                    syncErrorRow(title: name, details: details)
                }
            }

            if !errors.isEmpty || diagnostics.lastErrorDetails != nil || storeFailure != nil {
                HStack(spacing: 10) {
                    Button(storeFailure == nil ? "Refresh Diagnostics" : "Retry Store Setup") {
                        if storeFailure == nil {
                            diagnostics.refreshDiagnostics()
                        } else {
                            NotificationCenter.default.post(name: .movesCloudKitRetryRequested, object: nil)
                        }
                    }
                    .buttonStyle(.bordered)

                    Button(copiedDiagnostics ? "Copied" : "Copy Diagnostics") {
                        copyDiagnostics()
                    }
                    .buttonStyle(.bordered)
                }
            }

            if let coordinationFailure = diagnostics.coordinationFailure {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text("Background coordination: \(coordinationFailure.disposition.title)")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(coordinationFailure.disposition == .retryable ? .orange : .red)
                    Text("Shared background work is deferred; timeline sync remains available.")
                        .font(.system(size: 12, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }

            Text("Shows iCloud activity for this copy of Moves. Other devices sync independently.")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }

    private func syncErrorRow(
        title: String,
        details: MovesSyncDiagnostics.ErrorDetails
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: "\(title): \(details.disposition.title)")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(details.disposition == .retryable ? .orange : .red)
            Text(details.message)
                .font(.system(size: 12, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let domain = details.domain, let code = details.code {
                Text("\(domain) error \(code)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
            if let causes = details.causes {
                ForEach(Array(causes.enumerated()), id: \.offset) { _, cause in
                    Text("Cause: \(cause.domain) error \(cause.code) — \(cause.summary)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let suggestion = details.recoverySuggestion {
                Text(suggestion)
                    .font(.system(size: 11, design: .rounded))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func copyDiagnostics() {
        let report = diagnostics.copyableReport(syncMonitor: syncMonitor)
#if canImport(UIKit)
        UIPasteboard.general.string = report
#elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
#endif
        copiedDiagnostics = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            copiedDiagnostics = false
        }
    }
}

private extension MovesSyncDiagnostics.Stage {
    var displayName: String {
        switch self {
        case .cloudKitSetup: return "Setup"
        case .cloudKitImport: return "Import"
        case .cloudKitExport: return "Export"
        case .localSave: return "Local save"
        case .localTimelineObservedChange: return "Timeline"
        }
    }
}

private struct MultiDeviceSettingsCard: View {
    @AppStorage("Moves.multiDevice.displayName") private var deviceName = ""

    var body: some View {
        SettingsCard(title: "Multiple device") {
            TextField("Custom device name (optional)", text: $deviceName)
                .textInputAutocapitalization(.words)

            Text("Moves uses this device’s system name unless you set a custom name. Matching trips are combined automatically; trips recorded separately on different devices remain separate journeys.")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)

            Text("This device: \(DeviceIdentityStore.displayName)")
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(MovesPalette.routeTracking)
        }
    }
}

struct RouteTrackingSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let captureManager: MovesLocationCaptureManager

    var body: some View {
        NavigationStack {
            ScrollView {
                RouteTrackingSettingsSection(captureManager: captureManager)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 18)
            }
            .background {
                LinearGradient(
                    colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }
            .navigationTitle("Real Route Tracking")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct HealthWorkoutRouteImportSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var healthRouteImportManager: HealthWorkoutRouteAutoImportManager
    @AppStorage(HealthWorkoutRouteImportSettings.isEnabledKey) private var isEnabled = false

    @State private var importMessage = ""
    @State private var isShowingImportMessage = false

    private var isEnabledBinding: Binding<Bool> {
        Binding(
            get: { isEnabled },
            set: {
                isEnabled = $0
                notifySettingsChanged()
            }
        )
    }

    private var isHealthAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                SettingsCard(title: "Apple Health Routes") {
                    Toggle("Use Apple Health workout routes", isOn: isEnabledBinding)
                        .disabled(!isHealthAvailable || healthRouteImportManager.isHistoricalImporting)

                    Text(statusText)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                SettingsCard(title: "Legacy Import") {
                    Button {
                        importAllRoutes()
                    } label: {
                        Label {
                            Text(importAllButtonTitle)
                                .frame(maxWidth: .infinity)
                        } icon: {
                            Image(systemName: importAllButtonSystemImage)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .tint(isImporting ? .red : MovesPalette.routeTracking)
                    .disabled(!isHealthAvailable && !isImporting)

                    if isImporting {
                        ProgressView()
                            .tint(MovesPalette.routeTracking)

                        if !healthRouteImportManager.historicalImportProgressText.isEmpty {
                            Text(healthRouteImportManager.historicalImportProgressText)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(importAllHelpText)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .background {
            LinearGradient(
                colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
        }
        .navigationTitle("Apple Health Routes")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done") {
                    dismiss()
                }
            }
        }
        .alert("Apple Health Routes", isPresented: $isShowingImportMessage) {
        } message: {
            Text(importMessage)
        }
        .onChange(of: healthRouteImportManager.isHistoricalImporting) { wasImporting, isImporting in
            guard wasImporting, !isImporting else { return }
            showHistoricalImportResultIfAvailable()
        }
    }

    private var statusText: String {
        guard isHealthAvailable else {
            return "Health data is not available on this device."
        }

        if isEnabled {
            return "Moves can import supported workout GPS routes from Apple Health. Turn this off to stop future Health route imports."
        }

        return "Turn this on to allow workout route imports. Already imported routes remain in the timeline until you remove or deduplicate timeline data."
    }

    private var importAllButtonTitle: String {
        if isImporting {
            return "Cancel Import"
        }

        if HealthWorkoutRouteImporter.hasInterruptedHistoricalImport {
            return "Resume workout route import"
        }

        return "Import all workout routes"
    }

    private var importAllButtonSystemImage: String {
        isImporting ? "pause.circle.fill" : "tray.and.arrow.down.fill"
    }

    private var importAllHelpText: String {
        if isImporting {
            return "The import keeps running if you leave this screen. If iOS pauses the app in the background, progress is saved and you can resume it here."
        }

        if HealthWorkoutRouteImporter.hasInterruptedHistoricalImport {
            return "A previous historical import was interrupted. Resume continues from the last checked workout instead of starting over."
        }

        return "Import all asks Apple Health for every supported workout route it can return. If iOS pauses the app, progress is saved and you can resume from there."
    }

    private func notifySettingsChanged() {
        NotificationCenter.default.post(
            name: HealthWorkoutRouteImportSettings.didChangeNotification,
            object: nil
        )
    }

    @MainActor
    private func importAllRoutes() {
        if isImporting {
            healthRouteImportManager.cancelHistoricalImport()
            return
        }

        healthRouteImportManager.startHistoricalImportIfNeeded()
    }

    private var isImporting: Bool {
        healthRouteImportManager.isHistoricalImporting
    }

    private func showHistoricalImportResultIfAvailable() {
        if let report = healthRouteImportManager.lastHistoricalImportReport {
            let prefix = report.didResumeInterruptedImport ? "Resumed and imported" : "Imported"
            importMessage = "\(prefix) \(report.routeCount) workout route(s) from \(report.workoutCount) workout(s), covering \(report.sampleCount) GPS point(s). Duplicate location points were merged automatically."
            isShowingImportMessage = true
        } else if let message = healthRouteImportManager.lastHistoricalImportErrorMessage {
            importMessage = message
            isShowingImportMessage = true
        }
    }
}

struct SettingsCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)

            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface()
    }
}

struct SettingsActionRow: View {
    let title: String
    let systemImage: String
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Label(title, systemImage: systemImage)

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .padding(.vertical, 5)
    }
}

private struct SettingsNavigationRow: View {
    let title: String
    let systemImage: String
    let status: String?

    var body: some View {
        HStack(spacing: 12) {
            Label(title, systemImage: systemImage)

            Spacer(minLength: 8)

            if let status {
                Text(status)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, 5)
    }
}

@MainActor
private func routeTrackingBannerData(
    authorizationStatus: CLAuthorizationStatus,
    lastErrorMessage: String?,
    duration: TemporaryRouteTrackingDuration,
    endsAt: Date?,
    stopsAtFiftyPercentBattery: Bool,
    stopsInLowPowerMode: Bool,
    isBackgroundLocationListeningEnabled: Bool,
    context: TrackingStatusBannerContext
) -> TrackingStatusBannerData? {
    if let lastErrorMessage {
        return TrackingStatusBannerData(
            title: "Location tracking error",
            message: lastErrorMessage,
            systemImage: "exclamationmark.triangle.fill",
            tint: .red
        )
    }

    if let endsAt, endsAt > .now {
        switch authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            return TrackingStatusBannerData(
                title: "Real route tracking on",
                message: routeTrackingBannerMessage(
                    duration: duration,
                    stopsAtFiftyPercentBattery: stopsAtFiftyPercentBattery,
                    stopsInLowPowerMode: stopsInLowPowerMode,
                    context: context,
                    authorizationStatus: authorizationStatus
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

    guard context == .settings else {
        return nil
    }

    switch authorizationStatus {
    case .authorizedAlways:
        if !isBackgroundLocationListeningEnabled {
            return TrackingStatusBannerData(
                title: "Background tracking is off",
                message: "Moves will not listen for visits or significant location changes until you turn it on again or start real route tracking.",
                systemImage: "location.slash",
                tint: .secondary
            )
        }

        return TrackingStatusBannerData(
            title: "Background tracking is enabled",
            message: "Moves can record in the background.",
            systemImage: "location.fill",
            tint: MovesPalette.place
        )
    case .authorizedWhenInUse:
        return TrackingStatusBannerData(
            title: "Location access is enabled",
            message: "Moves can read location while open. Grant Always to keep recording in the background.",
            systemImage: "location.fill",
            tint: MovesPalette.start
        )
    case .notDetermined:
        return TrackingStatusBannerData(
            title: "Location access needed",
            message: "Allow location access to start recording on this device.",
            systemImage: "location.slash",
            tint: .secondary,
            buttonTitle: "Allow Location"
        )
    case .denied:
        return TrackingStatusBannerData(
            title: "Location access denied",
            message: "Enable location in Settings if you want Moves to record visits and movement.",
            systemImage: "location.slash",
            tint: .secondary,
            buttonTitle: "Open Settings"
        )
    case .restricted:
        return TrackingStatusBannerData(
            title: "Location access restricted",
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

private func routeTrackingBannerMessage(
    duration: TemporaryRouteTrackingDuration,
    stopsAtFiftyPercentBattery: Bool,
    stopsInLowPowerMode: Bool,
    context: TrackingStatusBannerContext,
    authorizationStatus: CLAuthorizationStatus
) -> String {
    let durationText = duration.availabilityText
    let autoStopText = routeTrackingAutoStopText(
        stopsAtFiftyPercentBattery: stopsAtFiftyPercentBattery,
        stopsInLowPowerMode: stopsInLowPowerMode
    )

    switch authorizationStatus {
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

private func routeTrackingAutoStopText(
    stopsAtFiftyPercentBattery: Bool,
    stopsInLowPowerMode: Bool
) -> String {
    let batteryThreshold = 0.5.formatted(.percent)

    switch (stopsAtFiftyPercentBattery, stopsInLowPowerMode) {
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

private struct RouteTrackingSettingsSection: View {
    @Environment(\.openURL) private var openURL
    let captureManager: MovesLocationCaptureManager

    @State private var routeTrackingDuration: TemporaryRouteTrackingDuration
    @State private var routeTrackingEndsAt: Date?
    @State private var routeTrackingAuthorizationStatus: CLAuthorizationStatus
    @State private var routeTrackingLastErrorMessage: String?
    @State private var routeTrackingStopsAtFiftyPercentBattery: Bool
    @State private var routeTrackingStopsInLowPowerMode: Bool
    @State private var routeTrackingStopNotificationEnabled: Bool
    @State private var isBackgroundLocationListeningEnabled: Bool
    @State private var isShowingNotificationPermissionAlert = false
    @State private var isShowingLocationPermissionAlert = false
    @State private var diagnosticsCopied = false
    init(captureManager: MovesLocationCaptureManager) {
        self.captureManager = captureManager
        _routeTrackingDuration = State(initialValue: captureManager.temporaryRouteTrackingDuration)
        _routeTrackingEndsAt = State(initialValue: captureManager.temporaryRouteTrackingEndsAt)
        _routeTrackingAuthorizationStatus = State(initialValue: captureManager.authorizationStatus)
        _routeTrackingLastErrorMessage = State(initialValue: captureManager.lastErrorMessage)
        _routeTrackingStopsAtFiftyPercentBattery = State(
            initialValue: captureManager.temporaryRouteTrackingStopsAtFiftyPercentBattery
        )
        _routeTrackingStopsInLowPowerMode = State(
            initialValue: captureManager.temporaryRouteTrackingStopsInLowPowerMode
        )
        _routeTrackingStopNotificationEnabled = State(
            initialValue: captureManager.temporaryRouteTrackingStopNotificationEnabled
        )
        _isBackgroundLocationListeningEnabled = State(
            initialValue: captureManager.isBackgroundLocationListeningEnabled
        )
    }

    private var routeTrackingStopsAtBatteryFiftyBinding: Binding<Bool> {
        Binding(
            get: { routeTrackingStopsAtFiftyPercentBattery },
            set: { newValue in
                routeTrackingStopsAtFiftyPercentBattery = newValue
                captureManager.updateTemporaryRouteTrackingAutoStopRules(
                    stopsAtFiftyPercentBattery: newValue,
                    stopsInLowPowerMode: routeTrackingStopsInLowPowerMode
                )
            }
        )
    }

    private var routeTrackingStopsInLowPowerModeBinding: Binding<Bool> {
        Binding(
            get: { routeTrackingStopsInLowPowerMode },
            set: { newValue in
                routeTrackingStopsInLowPowerMode = newValue
                captureManager.updateTemporaryRouteTrackingAutoStopRules(
                    stopsAtFiftyPercentBattery: routeTrackingStopsAtFiftyPercentBattery,
                    stopsInLowPowerMode: newValue
                )
            }
        )
    }

    private var routeTrackingStopNotificationBinding: Binding<Bool> {
        Binding(
            get: { routeTrackingStopNotificationEnabled },
            set: { newValue in
                if newValue {
                    Task { @MainActor in
                        await enableRouteTrackingStopNotifications()
                    }
                } else {
                    routeTrackingStopNotificationEnabled = false
                    captureManager.disableTemporaryRouteTrackingStopNotifications()
                }
            }
        )
    }

    private var bannerData: TrackingStatusBannerData? {
        routeTrackingBannerData(
            authorizationStatus: routeTrackingAuthorizationStatus,
            lastErrorMessage: routeTrackingLastErrorMessage,
            duration: routeTrackingDuration,
            endsAt: routeTrackingEndsAt,
            stopsAtFiftyPercentBattery: routeTrackingStopsAtFiftyPercentBattery,
            stopsInLowPowerMode: routeTrackingStopsInLowPowerMode,
            isBackgroundLocationListeningEnabled: isBackgroundLocationListeningEnabled,
            context: .settings
        )
    }

    private var isRouteTrackingActive: Bool {
        guard let routeTrackingEndsAt else { return false }
        return routeTrackingEndsAt > .now
    }

    @MainActor
    private func enableRouteTrackingStopNotifications() async {
        let result = await captureManager.enableTemporaryRouteTrackingStopNotifications()
        routeTrackingStopNotificationEnabled = true

        if result == .needsSettings {
            isShowingNotificationPermissionAlert = true
        }
    }

    private func performLocationPermissionAction() {
        switch routeTrackingAuthorizationStatus {
        case .notDetermined:
            if isBackgroundLocationListeningEnabled {
                captureManager.requestTrackingAuthorization()
            } else {
                isBackgroundLocationListeningEnabled = true
            }
        case .denied:
            openAppSettings()
        case .authorizedWhenInUse:
            captureManager.requestTrackingAuthorization()
        case .authorizedAlways, .restricted:
            break
        @unknown default:
            break
        }
    }

    private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        openURL(url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let bannerData {
                TrackingStatusBanner(
                    data: bannerData,
                    buttonAction: performLocationPermissionAction
                )
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Tracking Modes")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)

                Toggle(
                    "Listen for location changes",
                    isOn: $isBackgroundLocationListeningEnabled
                )
                .font(.system(size: 15, weight: .semibold, design: .rounded))

                Text("Background tracking uses iOS visit monitoring and significant location changes to record places and movement with low energy use. When this is off, Moves stops background listening until you turn it on again or start temporary route tracking.")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)

            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelSurface()

            VStack(alignment: .leading, spacing: 10) {
                Text("Real Route Tracking")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)

                Text("Use frequent GPS updates for the actual route when you need more detail. Battery use increases while this is on.")
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)

                if captureManager.authorizationStatus == .authorizedAlways ||
                    captureManager.authorizationStatus == .authorizedWhenInUse {
                    if !captureManager.isPreciseLocationAuthorized {
                        Label("Precise Location is off. iOS may reduce route detail.", systemImage: "location.slash")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.orange)
                    }
                }

                DisclosureGroup("Tracking diagnostics") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(captureManager.trackingDiagnostics)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
#if canImport(UIKit)
                            UIPasteboard.general.string = captureManager.trackingDiagnostics
#elseif canImport(AppKit)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(captureManager.trackingDiagnostics, forType: .string)
#endif
                            diagnosticsCopied = true
                        } label: {
                            Label(diagnosticsCopied ? "Copied" : "Copy Diagnostics", systemImage: diagnosticsCopied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.top, 6)
                }
                .font(.system(size: 13, weight: .medium, design: .rounded))

                if routeTrackingAuthorizationStatus == .authorizedAlways ||
                    routeTrackingAuthorizationStatus == .authorizedWhenInUse {
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                        GridRow {
                            Text("Duration")
                                .gridColumnAlignment(.leading)

                            Menu {
                                ForEach(TemporaryRouteTrackingDuration.allCases) { duration in
                                    Button {
                                        routeTrackingDuration = duration
                                    } label: {
                                        if routeTrackingDuration == duration {
                                            Label(duration.title, systemImage: "checkmark")
                                        } else {
                                            Text(duration.title)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(routeTrackingDuration.title)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 11, weight: .semibold))
                                }
                            }
                            .buttonStyle(.bordered)
                            .gridColumnAlignment(.trailing)
                        }

                        GridRow {
                            Text("Turn off at \(0.5.formatted(.percent)) battery")

                            Toggle(isOn: routeTrackingStopsAtBatteryFiftyBinding) {
                                Text("Turn off at \(0.5.formatted(.percent)) battery")
                            }
                                .labelsHidden()
                        }

                        GridRow {
                            Text("Turn off in Low Power Mode")

                            Toggle("Turn off in Low Power Mode", isOn: routeTrackingStopsInLowPowerModeBinding)
                                .labelsHidden()
                        }

                        GridRow {
                            Text("Notify when tracking stops")

                            Toggle("Notify when tracking stops", isOn: routeTrackingStopNotificationBinding)
                                .labelsHidden()
                        }
                    }
                    .font(.system(size: 15, weight: .medium, design: .rounded))

                    Text("These safeguards can end the session early if power gets tight.")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)

                    Text("iOS asks for notification permission the first time. If notifications are blocked, open Settings to allow them.")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)

                    Button {
                        if isRouteTrackingActive {
                            captureManager.disableTemporaryRouteTracking()
                        } else {
                            captureManager.enableTemporaryRouteTracking(duration: routeTrackingDuration)
                        }
                    } label: {
                        Label(
                            isRouteTrackingActive
                            ? "Turn off"
                            : "Enable real route tracking",
                            systemImage: isRouteTrackingActive
                            ? "location.slash"
                            : "location.fill.viewfinder"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .tint(isRouteTrackingActive ? .red : nil)

                    if isRouteTrackingActive {
                        Text("Auto-off \(routeTrackingDuration.availabilityText).")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }

                    if routeTrackingAuthorizationStatus == .authorizedWhenInUse {
                        Text("Always location access is needed to keep this running in the background.")
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Grant location access first to use this feature.")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelSurface()
        }
        .onReceive(captureManager.$temporaryRouteTrackingDuration.removeDuplicates()) { routeTrackingDuration = $0 }
        .onReceive(captureManager.$temporaryRouteTrackingEndsAt.removeDuplicates()) { routeTrackingEndsAt = $0 }
        .onReceive(captureManager.$authorizationStatus.removeDuplicates()) { routeTrackingAuthorizationStatus = $0 }
        .onReceive(captureManager.$lastErrorMessage.removeDuplicates()) { routeTrackingLastErrorMessage = $0 }
        .onReceive(captureManager.$temporaryRouteTrackingStopsAtFiftyPercentBattery.removeDuplicates()) { routeTrackingStopsAtFiftyPercentBattery = $0 }
        .onReceive(captureManager.$temporaryRouteTrackingStopsInLowPowerMode.removeDuplicates()) { routeTrackingStopsInLowPowerMode = $0 }
        .onReceive(captureManager.$temporaryRouteTrackingStopNotificationEnabled.removeDuplicates()) { routeTrackingStopNotificationEnabled = $0 }
        .onReceive(captureManager.$isBackgroundLocationListeningEnabled.removeDuplicates()) { isBackgroundLocationListeningEnabled = $0 }
        .onChange(of: isBackgroundLocationListeningEnabled) { _, isEnabled in
            captureManager.setBackgroundLocationListeningEnabled(isEnabled)
            if isEnabled && routeTrackingAuthorizationStatus == .denied {
                isShowingLocationPermissionAlert = true
            }
        }
        .alert("Location Access Required", isPresented: $isShowingLocationPermissionAlert) {
            Button("Open Settings") {
                openAppSettings()
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Location access was denied. Open Settings to allow Moves to record visits and movement on this device.")
        }
        .alert("Notification Access", isPresented: $isShowingNotificationPermissionAlert) {
            Button("Open Settings") {
                openURL(URL(string: UIApplication.openSettingsURLString)!)
            }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Moves needs notification permission to send a stop alert. You can allow it in Settings.")
        }
    }
}
