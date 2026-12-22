import Foundation
import Combine

private extension Notification.Name {
    static let movesImportQueueStoreDidChange = Notification.Name("Moves.importQueueStoreDidChange")
}

/// Operational state for an import job. These records are deliberately not SwiftData models:
/// queue progress is local device state and must never become part of the CloudKit history schema.
enum ImportJobState: String, Codable, CaseIterable, Sendable {
    case queued
    case acquiring
    case parsing
    case importing
    case postProcessing
    case paused
    case completed
    case needsInformation
    case failed
    case cancelled
}

enum ImportJobPhase: String, Codable, CaseIterable, Sendable {
    case acquiring
    case parsing
    case importing
    case postProcessing
}

struct ImportJobSourceMetadata: Codable, Hashable, Sendable {
    var sourceType: String
    var originalFileNames: [String]
    var sourceIdentifiers: [String]
    var bookmarkData: [Data]

    private enum CodingKeys: String, CodingKey {
        case sourceType, originalFileNames, sourceIdentifiers, bookmarkData
    }

    init(sourceType: String = "route-file", originalFileNames: [String] = [], sourceIdentifiers: [String] = [], bookmarkData: [Data] = []) {
        self.sourceType = sourceType
        self.originalFileNames = originalFileNames
        self.sourceIdentifiers = sourceIdentifiers
        self.bookmarkData = bookmarkData
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceType = try container.decodeIfPresent(String.self, forKey: .sourceType) ?? "route-file"
        originalFileNames = try container.decodeIfPresent([String].self, forKey: .originalFileNames) ?? []
        sourceIdentifiers = try container.decodeIfPresent([String].self, forKey: .sourceIdentifiers) ?? []
        bookmarkData = try container.decodeIfPresent([Data].self, forKey: .bookmarkData) ?? []
    }
}

struct ImportJobCounters: Codable, Hashable, Sendable {
    var itemCount: Int = 0
    var completedItemCount: Int = 0
    var routeCount: Int = 0
    var sampleCount: Int = 0
    var failedItemCount: Int = 0

    var progress: Double? {
        guard itemCount > 0 else { return nil }
        return min(max(Double(completedItemCount) / Double(itemCount), 0), 1)
    }
}

struct ImportJobError: Codable, Hashable, Sendable {
    var message: String
    var isRecoverable: Bool
    var occurredAt: Date
}

/// Local-only recovery state. This is intentionally not a SwiftData model: unresolved
/// imports may contain security-scoped source metadata and staged files and must not enter
/// the CloudKit history schema.
enum ImportRecoveryKind: String, Codable, CaseIterable, Sendable {
    case needsInformation
    case failed
    case duplicate
}

struct ImportRecoveryItem: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    var displayName: String
    var originalFileName: String
    var source: ImportJobSourceMetadata
    var stagedPath: String?
    var configuration: RouteFileImportConfiguration
    var kind: ImportRecoveryKind
    var reason: String
    var fingerprint: ImportFingerprintRecord?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(), displayName: String, originalFileName: String,
        source: ImportJobSourceMetadata = .init(), stagedPath: String? = nil,
        configuration: RouteFileImportConfiguration = .init(),
        kind: ImportRecoveryKind, reason: String, fingerprint: ImportFingerprintRecord? = nil,
        createdAt: Date = .now, updatedAt: Date = .now
    ) {
        self.id = id
        self.displayName = displayName
        self.originalFileName = originalFileName
        self.source = source
        self.stagedPath = stagedPath
        self.configuration = configuration
        self.kind = kind
        self.reason = reason
        self.fingerprint = fingerprint
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

struct ImportRecoveryStore: Sendable {
    static let currentVersion = 1
    private struct Envelope: Codable { var version: Int; var items: [ImportRecoveryItem] }
    let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moves/ImportRecovery.json")
    }

    func load() throws -> [ImportRecoveryItem] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let envelope = try JSONDecoder().decode(Envelope.self, from: Data(contentsOf: fileURL))
        guard envelope.version <= Self.currentVersion else { throw ImportQueueStoreError.unsupportedVersion(envelope.version) }
        return envelope.items
    }

    func save(_ items: [ImportRecoveryItem]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Envelope(version: Self.currentVersion, items: items)).write(to: fileURL, options: .atomic)
    }
}

struct ImportJobRecord: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    var displayName: String
    var source: ImportJobSourceMetadata
    var stagedPath: String?
    var configuration: RouteFileImportConfiguration
    var state: ImportJobState
    var phase: ImportJobPhase?
    var counters: ImportJobCounters
    var createdAt: Date
    var updatedAt: Date
    var lastError: ImportJobError?

    init(
        id: UUID = UUID(),
        displayName: String,
        source: ImportJobSourceMetadata = .init(),
        stagedPath: String? = nil,
        configuration: RouteFileImportConfiguration = .init(),
        state: ImportJobState = .queued,
        phase: ImportJobPhase? = .acquiring,
        counters: ImportJobCounters = .init(),
        createdAt: Date = .now,
        updatedAt: Date = .now,
        lastError: ImportJobError? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.source = source
        self.stagedPath = stagedPath
        self.configuration = configuration
        self.state = state
        self.phase = phase
        self.counters = counters
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastError = lastError
    }

    func upcomingFileNames(limit: Int = 4) -> [String] {
        guard limit > 0, counters.completedItemCount < source.originalFileNames.count else { return [] }
        return Array(source.originalFileNames.dropFirst(counters.completedItemCount).prefix(limit))
    }

    func estimatedCompletionDate(at now: Date = .now) -> Date? {
        guard [.acquiring, .parsing, .importing, .postProcessing].contains(state),
              counters.completedItemCount > 0,
              counters.completedItemCount < counters.itemCount else { return nil }
        let elapsed = now.timeIntervalSince(createdAt)
        guard elapsed > 0 else { return nil }
        let secondsPerFile = elapsed / Double(counters.completedItemCount)
        let remainingFiles = counters.itemCount - counters.completedItemCount
        return now.addingTimeInterval(secondsPerFile * Double(remainingFiles))
    }
}

struct ImportQueueSnapshot: Equatable, Sendable {
    var jobs: [ImportJobRecord]

    var finishedJobs: [ImportJobRecord] {
        jobs.filter { [.completed, .cancelled].contains($0.state) }
    }

    var aggregateProgress: Double? {
        let active = jobs.filter { $0.state != .cancelled }
        guard !active.isEmpty else { return nil }
        let known = active.compactMap { $0.counters.progress }
        guard known.count == active.count else { return nil }
        return known.reduce(0, +) / Double(known.count)
    }

    var unfinishedJobs: [ImportJobRecord] {
        jobs.filter { ![.completed, .cancelled].contains($0.state) }
    }

    var hasVisibleWork: Bool { !unfinishedJobs.isEmpty }

    func prioritizedJobs(limit: Int) -> [ImportJobRecord] {
        guard limit > 0 else { return [] }
        return Array(
            jobs.sorted { lhs, rhs in
                let lhsFinished = [.completed, .cancelled].contains(lhs.state)
                let rhsFinished = [.completed, .cancelled].contains(rhs.state)
                if lhsFinished != rhsFinished { return !lhsFinished }
                return lhs.updatedAt > rhs.updatedAt
            }
            .prefix(limit)
        )
    }
}

/// JSON-backed local queue. `fileURL` is injectable so persistence and migration can be tested
/// without touching the user's Application Support directory.
struct ImportQueueStore: Sendable {
    static let currentVersion = 1
    private struct Envelope: Codable {
        var version: Int
        var jobs: [ImportJobRecord]
    }

    let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moves/ImportQueue.json")
    }

    func load(restoringInterruptedJobs: Bool = true) throws -> [ImportJobRecord] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.version <= Self.currentVersion else { throw ImportQueueStoreError.unsupportedVersion(envelope.version) }
        return restoringInterruptedJobs
            ? envelope.jobs.map(Self.restoreInterruptedJob)
            : envelope.jobs
    }

    func save(_ jobs: [ImportJobRecord]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Envelope(version: Self.currentVersion, jobs: jobs))
        try data.write(to: fileURL, options: .atomic)
        NotificationCenter.default.post(
            name: .movesImportQueueStoreDidChange,
            object: fileURL.standardizedFileURL
        )
    }

    func append(_ job: ImportJobRecord) throws {
        var jobs = try load(restoringInterruptedJobs: false)
        jobs.append(job)
        try save(jobs)
    }

    func remove(id: UUID) throws {
        try save(try load(restoringInterruptedJobs: false).filter { $0.id != id })
    }

    func update(id: UUID, _ update: (inout ImportJobRecord) -> Void) throws {
        var jobs = try load(restoringInterruptedJobs: false)
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        update(&jobs[index])
        try save(jobs)
    }

    private static func restoreInterruptedJob(_ job: ImportJobRecord) -> ImportJobRecord {
        guard job.state == .acquiring || job.state == .parsing || job.state == .importing || job.state == .postProcessing else {
            return job
        }
        var restored = job
        restored.state = .paused
        restored.updatedAt = .now
        return restored
    }
}

enum ImportQueueStoreError: LocalizedError, Sendable {
    case unsupportedVersion(Int)

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version): return "Import queue version \(version) is newer than this app supports."
        }
    }
}

/// Main-actor UI facade. It only coordinates durable records; parsing, staging, and SwiftData
/// work belong to a worker supplied by the importer and must not be added here.
@MainActor
final class ImportCoordinator: ObservableObject {
    private static let finishedRemovalDelay = Duration.seconds(1)

    @Published private(set) var snapshot: ImportQueueSnapshot
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var recoveryItems: [ImportRecoveryItem]

    private let store: ImportQueueStore
    private let recoveryStore: ImportRecoveryStore
    private weak var routeFileImporter: RouteFileImporter?
    private var storeChangeObserver: AnyCancellable?
    private var finishedRemovalTask: Task<Void, Never>?
    private var hasRestoredPersistedState = false
    private var isPersisting = false
    private var lastPersistedAt: ContinuousClock.Instant?

    init(store: ImportQueueStore = ImportQueueStore(), recoveryStore: ImportRecoveryStore = ImportRecoveryStore()) {
        self.store = store
        self.recoveryStore = recoveryStore
        snapshot = ImportQueueSnapshot(jobs: [])
        recoveryItems = []
    }

    func restorePersistedStateIfNeeded() {
        guard !hasRestoredPersistedState else { return }
        hasRestoredPersistedState = true
        var restoredJobs: [ImportJobRecord] = []
        do {
            restoredJobs = try store.load()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        snapshot = ImportQueueSnapshot(jobs: restoredJobs)
        recoveryItems = (try? recoveryStore.load()) ?? []

        let observedFileURL = store.fileURL.standardizedFileURL
        storeChangeObserver = NotificationCenter.default.publisher(for: .movesImportQueueStoreDidChange)
            .filter { ($0.object as? URL)?.standardizedFileURL == observedFileURL }
            .sink { [weak self] _ in
                // Reading back its own write could undo newer progress held in memory.
                if Thread.isMainThread, MainActor.assumeIsolated({ self?.isPersisting == true }) { return }
                Task { @MainActor [weak self] in
                    self?.reloadQueueFromStore()
                }
            }
        scheduleFinishedImportRemoval()
    }

    var jobs: [ImportJobRecord] { snapshot.jobs }

    /// Recovery records are the source of truth for unresolved imports. They remain local
    /// because they can contain security-scoped bookmarks and app-owned staging paths.
    var unresolvedRecoveryItems: [ImportRecoveryItem] {
        recoveryItems.sorted { $0.updatedAt > $1.updatedAt }
    }

    var unresolvedRecoveryCount: Int { recoveryItems.count }
    var missingInformationCount: Int {
        recoveryItems.count { $0.kind == .needsInformation }
    }

    var aggregateProgress: Double? {
        snapshot.aggregateProgress
    }

    /// Views submit route imports here. The importer stays behind this adapter so the
    /// existing durable state and background-task integration remain compatible.
    func attach(routeFileImporter: RouteFileImporter) {
        self.routeFileImporter = routeFileImporter
    }

    @discardableResult
    func enqueueRouteFiles(_ urls: [URL], configuration: RouteFileImportConfiguration) -> Bool {
        restorePersistedStateIfNeeded()
        guard !urls.isEmpty else { return false }
        guard let routeFileImporter else {
            lastErrorMessage = "The route-file importer is unavailable. Close and reopen Moves, then try again."
            return false
        }
        lastErrorMessage = nil
        guard routeFileImporter.start(urls: urls, configuration: configuration) else {
            lastErrorMessage = routeFileImporter.lastErrorMessage
                ?? "The route files could not be added to the import queue."
            return false
        }
        continueInBackground()
        return true
    }

    func resumeRouteImport() {
        guard let routeFileImporter, !routeFileImporter.isImporting else { return }
        routeFileImporter.resume()
        if routeFileImporter.isImporting { continueInBackground() }
    }

    private func continueInBackground() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        RouteFileImportBackgroundTask.startUserInitiated()
        #endif
    }

    func pauseRouteImport() { routeFileImporter?.pause() }
    func cancelRouteImport() { routeFileImporter?.cancel() }

    @discardableResult
    func enqueue(_ job: ImportJobRecord) throws -> UUID {
        restorePersistedStateIfNeeded()
        snapshot.jobs.append(job)
        try persist()
        return job.id
    }

    func update(_ job: ImportJobRecord) throws {
        guard let index = snapshot.jobs.firstIndex(where: { $0.id == job.id }) else { return }
        snapshot.jobs[index] = job
        try persist()
    }

    /// Shows progress at once but writes the queue at most once a second.
    func updateProgress(_ job: ImportJobRecord) {
        guard let index = snapshot.jobs.firstIndex(where: { $0.id == job.id }) else { return }
        snapshot.jobs[index] = job
        if let lastPersistedAt, lastPersistedAt.duration(to: .now) < .seconds(1) { return }
        try? persist()
    }

    func pause(id: UUID) throws { try transition(id: id, to: .paused) }
    func resume(id: UUID) throws { try transition(id: id, to: .queued) }
    func cancel(id: UUID) throws { try transition(id: id, to: .cancelled) }
    func retry(id: UUID) throws { try transition(id: id, to: .queued, clearError: true) }

    @discardableResult
    func removeFinishedImports() throws -> Int {
        let finishedIDs = Set(snapshot.finishedJobs.map(\.id))
        guard !finishedIDs.isEmpty else { return 0 }
        finishedRemovalTask?.cancel()
        finishedRemovalTask = nil
        snapshot.jobs.removeAll { finishedIDs.contains($0.id) }
        try persist()
        return finishedIDs.count
    }

    func addRecovery(_ item: ImportRecoveryItem) throws {
        recoveryItems.removeAll { $0.id == item.id }
        recoveryItems.append(item)
        try recoveryStore.save(recoveryItems)
    }

    func updateRecovery(_ item: ImportRecoveryItem) throws {
        guard let index = recoveryItems.firstIndex(where: { $0.id == item.id }) else { return }
        recoveryItems[index] = item
        try recoveryStore.save(recoveryItems)
    }

    func removeRecovery(id: UUID) throws {
        recoveryItems.removeAll { $0.id == id }
        try recoveryStore.save(recoveryItems)
    }

    func discardRecovery(id: UUID) {
        if let routeFileImporter {
            routeFileImporter.discardFailedImport(id)
        } else {
            try? removeRecovery(id: id)
        }
    }

    private func transition(id: UUID, to state: ImportJobState, clearError: Bool = false) throws {
        guard let index = snapshot.jobs.firstIndex(where: { $0.id == id }) else { return }
        snapshot.jobs[index].state = state
        snapshot.jobs[index].updatedAt = .now
        if clearError { snapshot.jobs[index].lastError = nil }
        try persist()
        scheduleFinishedImportRemoval()
    }

    private func reloadQueueFromStore() {
        do {
            let refreshedSnapshot = ImportQueueSnapshot(
                jobs: try store.load(restoringInterruptedJobs: false)
            )
            if refreshedSnapshot != snapshot {
                snapshot = refreshedSnapshot
            }
            scheduleFinishedImportRemoval()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func scheduleFinishedImportRemoval() {
        guard !snapshot.finishedJobs.isEmpty else {
            finishedRemovalTask?.cancel()
            finishedRemovalTask = nil
            return
        }
        guard finishedRemovalTask == nil else { return }

        finishedRemovalTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.finishedRemovalDelay)
            } catch {
                return
            }
            guard let self else { return }
            self.finishedRemovalTask = nil
            _ = try? self.removeFinishedImports()
        }
    }

    private func persist() throws {
        isPersisting = true
        defer { isPersisting = false }
        lastPersistedAt = .now
        do {
            try store.save(jobs)
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }
}
