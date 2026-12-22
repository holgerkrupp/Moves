import CoreLocation
import BackgroundTasks
import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import RouteFileKit
import RoutePreviewKit

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

enum QuickLookRoutePreviewCacheWarmup {
    static func warm(url: URL) {
        Task { @MainActor in
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url),
                  let tracks = try? RouteFileParser.parse(data: data, fileName: url.lastPathComponent),
                  !tracks.isEmpty else { return }
            do {
                let result = try await RoutePreviewRenderer().render(RoutePreviewRequest(
                    tracks: tracks,
                    canvasSize: CGSize(width: 900, height: 560),
                    scale: 1,
                    appearance: .light,
                    background: .map,
                    pointBudget: 8_000
                ))
                try RoutePreviewCache.store(result.image, for: data, appearance: .light)
            } catch {
                // Preview caching is auxiliary; route opening/importing must still work.
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func platformInlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}

struct RouteFileImportReport {
    let fileCount: Int
    let routeCount: Int
    let sampleCount: Int
    let failedFileCount: Int
}

struct RouteFileFailureEntry: Codable, Hashable, Sendable {
    let fileName: String
    let sourceIdentifier: String
    let reason: String
}

struct RouteFileFailureReport: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let displayName: String
    let createdAt: Date
    let attemptedFileCount: Int
    let entries: [RouteFileFailureEntry]

    init(
        id: UUID = UUID(),
        displayName: String,
        createdAt: Date = .now,
        attemptedFileCount: Int,
        entries: [RouteFileFailureEntry]
    ) {
        self.id = id
        self.displayName = displayName
        self.createdAt = createdAt
        self.attemptedFileCount = attemptedFileCount
        self.entries = entries
    }

    func exportData(format: RouteFileFailureReportFormat) -> Data {
        let text: String
        switch format {
        case .text:
            var lines = [
                "Moves route import failed-file report",
                "Import: \(displayName)",
                "Created: \(createdAt.formatted(date: .numeric, time: .standard))",
                "Attempted files: \(attemptedFileCount)",
                "Failed files: \(entries.count)",
                ""
            ]
            lines.append(contentsOf: entries.map { entry in
                "\(entry.fileName)\t\(entry.reason)\t\(entry.sourceIdentifier)"
            })
            text = lines.joined(separator: "\n") + "\n"
        case .csv:
            let header = "file_name,reason,source_identifier"
            let rows = entries.map { entry in
                [entry.fileName, entry.reason, entry.sourceIdentifier]
                    .map(Self.csvField)
                    .joined(separator: ",")
            }
            text = ([header] + rows).joined(separator: "\n") + "\n"
        }
        return Data(text.utf8)
    }

    func exportFilename(format: RouteFileFailureReportFormat) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "moves-failed-files-\(formatter.string(from: createdAt)).\(format.fileExtension)"
    }

    private static func csvField(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

enum RouteFileFailureReportFormat: String, CaseIterable, Identifiable {
    case text
    case csv

    var id: String { rawValue }
    var title: String { self == .text ? "TXT" : "CSV" }
    var contentType: UTType { self == .text ? .plainText : .commaSeparatedText }
    var fileExtension: String { self == .text ? "txt" : "csv" }
}

struct RouteFileFailureReportDocument: FileDocument {
    static var readableContentTypes: [UTType] = [.plainText, .commaSeparatedText]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct FailedRouteImport: Codable, Identifiable, Hashable {
    let id: UUID
    let originalFileName: String
    let storedFileName: String
    let sourceImportIdentifier: String
    let createdAt: Date
    let reason: String
    let configuration: RouteFileImportConfiguration
    var kind: ImportRecoveryKind = .needsInformation
    var fingerprint: ImportFingerprintRecord? = nil
    var source: ImportJobSourceMetadata = .init()
    var stagedPath: String? = nil

    private enum CodingKeys: String, CodingKey {
        case id, originalFileName, storedFileName, sourceImportIdentifier, createdAt, reason, configuration, kind, fingerprint, source, stagedPath
    }

    init(id: UUID, originalFileName: String, storedFileName: String, sourceImportIdentifier: String,
         createdAt: Date, reason: String, configuration: RouteFileImportConfiguration,
         kind: ImportRecoveryKind = .needsInformation, fingerprint: ImportFingerprintRecord? = nil,
         source: ImportJobSourceMetadata = .init(), stagedPath: String? = nil) {
        self.id = id; self.originalFileName = originalFileName; self.storedFileName = storedFileName
        self.sourceImportIdentifier = sourceImportIdentifier; self.createdAt = createdAt; self.reason = reason
        self.configuration = configuration; self.kind = kind; self.fingerprint = fingerprint
        self.source = source; self.stagedPath = stagedPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        originalFileName = try c.decode(String.self, forKey: .originalFileName)
        storedFileName = try c.decode(String.self, forKey: .storedFileName)
        sourceImportIdentifier = try c.decode(String.self, forKey: .sourceImportIdentifier)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        reason = try c.decode(String.self, forKey: .reason)
        configuration = try c.decode(RouteFileImportConfiguration.self, forKey: .configuration)
        kind = try c.decodeIfPresent(ImportRecoveryKind.self, forKey: .kind) ?? .needsInformation
        fingerprint = try c.decodeIfPresent(ImportFingerprintRecord.self, forKey: .fingerprint)
        source = try c.decodeIfPresent(ImportJobSourceMetadata.self, forKey: .source) ?? .init()
        stagedPath = try c.decodeIfPresent(String.self, forKey: .stagedPath)
    }
}

struct ImportedRouteDataFilter {
    var startDate: Date?
    var endDate: Date?
    var transportMode: TransportMode?

    func includes(_ date: Date) -> Bool {
        (startDate == nil || date >= startDate!) && (endDate == nil || date <= endDate!)
    }
}

struct ImportedRouteDataReport {
    let sampleCount: Int
    let moveCount: Int
}

struct ImportedRouteDataSummary: Codable, Equatable, Sendable {
    var sampleCount: Int
    var moveCount: Int

    static let empty = ImportedRouteDataSummary(sampleCount: 0, moveCount: 0)
}

/// Shared validation rules for elevation values used by both the active-day chart and the
/// compact whole-history summaries. GPS altitude can contain sentinel values and corrupt
/// spikes, so those values must never become a false personal record or a misleading line.
enum TimelineElevationRules {
    static let minimumTrustworthyMeters = -500.0
    static let maximumTrustworthyMeters = 10_000.0
    /// Samples at aircraft cruising altitude are valid GPS readings, but they are not
    /// useful as a personal terrain-elevation record.
    static let maximumRecordableMeters = 6_000.0
    static let duplicateTimestampTolerance: TimeInterval = 1
    static let maximumProfileGap: TimeInterval = 20 * 60

    static func isTrustworthy(_ meters: Double) -> Bool {
        meters.isFinite
            && meters >= minimumTrustworthyMeters
            && meters <= maximumTrustworthyMeters
    }

    static func isRecordable(_ meters: Double) -> Bool {
        isTrustworthy(meters) && meters <= maximumRecordableMeters
    }
}

struct TimelineDaySummary: Codable, Equatable, Sendable {
    var dayStart: Date = .distantPast
    var placeCount: Int
    var uniquePlaceCount: Int
    var moveCount: Int
    var sampleCount: Int
    var totalDistanceMeters: Double
    var totalMoveDuration: TimeInterval
    var transportDistanceMeters: [String: Double]
    var transportDuration: [String: TimeInterval]
    var hasImportedRouteData: Bool
    var maximumElevationMeters: Double?
    var maximumElevationTimestamp: Date?
    var maximumElevationLatitude: Double?
    var maximumElevationLongitude: Double?
    var longestStayDuration: TimeInterval?
    var longestStayPlaceID: UUID?
    var longestStayStart: Date?
    var longestStayEnd: Date?

    init(
        dayStart: Date = .distantPast,
        placeCount: Int = 0,
        uniquePlaceCount: Int = 0,
        moveCount: Int = 0,
        sampleCount: Int = 0,
        totalDistanceMeters: Double = 0,
        totalMoveDuration: TimeInterval = 0,
        transportDistanceMeters: [String: Double] = [:],
        transportDuration: [String: TimeInterval] = [:],
        hasImportedRouteData: Bool = false,
        maximumElevationMeters: Double? = nil,
        maximumElevationTimestamp: Date? = nil,
        maximumElevationLatitude: Double? = nil,
        maximumElevationLongitude: Double? = nil,
        longestStayDuration: TimeInterval? = nil,
        longestStayPlaceID: UUID? = nil,
        longestStayStart: Date? = nil,
        longestStayEnd: Date? = nil
    ) {
        self.dayStart = dayStart
        self.placeCount = placeCount
        self.uniquePlaceCount = uniquePlaceCount
        self.moveCount = moveCount
        self.sampleCount = sampleCount
        self.totalDistanceMeters = totalDistanceMeters
        self.totalMoveDuration = totalMoveDuration
        self.transportDistanceMeters = transportDistanceMeters
        self.transportDuration = transportDuration
        self.hasImportedRouteData = hasImportedRouteData
        self.maximumElevationMeters = maximumElevationMeters
        self.maximumElevationTimestamp = maximumElevationTimestamp
        self.maximumElevationLatitude = maximumElevationLatitude
        self.maximumElevationLongitude = maximumElevationLongitude
        self.longestStayDuration = longestStayDuration
        self.longestStayPlaceID = longestStayPlaceID
        self.longestStayStart = longestStayStart
        self.longestStayEnd = longestStayEnd
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dayStart = try container.decodeIfPresent(Date.self, forKey: .dayStart) ?? .distantPast
        placeCount = try container.decodeIfPresent(Int.self, forKey: .placeCount) ?? 0
        uniquePlaceCount = try container.decodeIfPresent(Int.self, forKey: .uniquePlaceCount) ?? placeCount
        moveCount = try container.decodeIfPresent(Int.self, forKey: .moveCount) ?? 0
        sampleCount = try container.decodeIfPresent(Int.self, forKey: .sampleCount) ?? 0
        totalDistanceMeters = try container.decodeIfPresent(Double.self, forKey: .totalDistanceMeters) ?? 0
        totalMoveDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .totalMoveDuration) ?? 0
        transportDistanceMeters = try container.decodeIfPresent([String: Double].self, forKey: .transportDistanceMeters) ?? [:]
        transportDuration = try container.decodeIfPresent([String: TimeInterval].self, forKey: .transportDuration) ?? [:]
        hasImportedRouteData = try container.decodeIfPresent(Bool.self, forKey: .hasImportedRouteData) ?? false
        maximumElevationMeters = try container.decodeIfPresent(Double.self, forKey: .maximumElevationMeters)
        maximumElevationTimestamp = try container.decodeIfPresent(Date.self, forKey: .maximumElevationTimestamp)
        maximumElevationLatitude = try container.decodeIfPresent(Double.self, forKey: .maximumElevationLatitude)
        maximumElevationLongitude = try container.decodeIfPresent(Double.self, forKey: .maximumElevationLongitude)
        longestStayDuration = try container.decodeIfPresent(TimeInterval.self, forKey: .longestStayDuration)
        longestStayPlaceID = try container.decodeIfPresent(UUID.self, forKey: .longestStayPlaceID)
        longestStayStart = try container.decodeIfPresent(Date.self, forKey: .longestStayStart)
        longestStayEnd = try container.decodeIfPresent(Date.self, forKey: .longestStayEnd)
    }

    var hasRecordedActivity: Bool {
        placeCount > 0 || moveCount > 0 || sampleCount > 0
    }

    var activityScore: Double {
        Double(uniquePlaceCount) * 1_200
            + Double(moveCount) * 900
            + totalDistanceMeters
            + totalMoveDuration / 8
    }
}

/// Reconciles the imported-data totals away from the main actor. The sidebar consumes only the
/// small cached result, so saving a large import never causes SwiftUI to materialize every sample
/// and move through an unbounded `@Query`.
@ModelActor
actor ImportedRouteDataSummaryWorker {
    func calculate() throws -> ImportedRouteDataSummary {
        let importedSource = LocationSampleSource.fileRouteImport.rawValue
        let predicate = #Predicate<LocationSample> { sample in
            sample.sourceRawValue == importedSource
        }
        let sampleCount = try modelContext.fetchCount(FetchDescriptor(predicate: predicate))
        var moveIDs = Set<UUID>()
        var fetchOffset = 0
        let batchSize = 2_048

        while fetchOffset < sampleCount {
            try Task.checkCancellation()
            var descriptor = FetchDescriptor<LocationSample>(
                predicate: predicate,
                sortBy: [SortDescriptor(\LocationSample.timestamp), SortDescriptor(\LocationSample.dedupeKey)]
            )
            descriptor.fetchLimit = min(batchSize, sampleCount - fetchOffset)
            descriptor.fetchOffset = fetchOffset
            let batch = try modelContext.fetch(descriptor)
            guard !batch.isEmpty else { break }
            moveIDs.formUnion(batch.compactMap { $0.moveSegment?.id })
            fetchOffset += batch.count
        }

        return ImportedRouteDataSummary(
            sampleCount: sampleCount,
            moveCount: moveIDs.count
        )
    }

    func calculateDaySummaries() throws -> [String: TimelineDaySummary] {
        let timelines = try modelContext.fetch(FetchDescriptor<DayTimeline>())
        var result = [String: TimelineDaySummary]()
        result.reserveCapacity(timelines.count)

        for timeline in timelines {
            result[timeline.dayKey] = TimelineDaySummary(dayStart: timeline.dayStart)
        }

        // Count from the child records instead of the cached inverse arrays on DayTimeline.
        // Imported records are created by assigning their `dayTimeline` relationship, and a
        // freshly-created SwiftData context can temporarily expose an empty inverse collection.
        // Reading the owning relationship also avoids materializing an entire day's route data.
        let batchSize = 2_048
        var locationKeysByDay = [String: Set<String>]()

        let placeCount = try modelContext.fetchCount(FetchDescriptor<VisitPlace>())
        var placeOffset = 0
        while placeOffset < placeCount {
            try Task.checkCancellation()
            var descriptor = FetchDescriptor<VisitPlace>(
                sortBy: [SortDescriptor(\VisitPlace.arrivalDate), SortDescriptor(\VisitPlace.id)]
            )
            descriptor.fetchLimit = min(batchSize, placeCount - placeOffset)
            descriptor.fetchOffset = placeOffset
            let batch = try modelContext.fetch(descriptor)
            guard !batch.isEmpty else { break }
            for place in batch {
                guard let dayKey = place.dayTimeline?.dayKey else { continue }
                var summary = result[dayKey, default: TimelineDaySummary(dayStart: place.dayTimeline?.dayStart ?? .distantPast)]
                summary.placeCount += 1
                let latitudeBucket = Int((place.latitude * 10_000).rounded())
                let longitudeBucket = Int((place.longitude * 10_000).rounded())
                locationKeysByDay[dayKey, default: []].insert("\(latitudeBucket)|\(longitudeBucket)")
                if let departure = place.departureDate {
                    let duration = departure.timeIntervalSince(place.arrivalDate)
                    if duration.isFinite,
                       duration > 0,
                       duration > (summary.longestStayDuration ?? 0) {
                        summary.longestStayDuration = duration
                        summary.longestStayPlaceID = place.id
                        summary.longestStayStart = place.arrivalDate
                        summary.longestStayEnd = departure
                    }
                }
                result[dayKey] = summary
            }
            placeOffset += batch.count
        }

        let moveCount = try modelContext.fetchCount(FetchDescriptor<MoveSegment>())
        var moveOffset = 0
        while moveOffset < moveCount {
            try Task.checkCancellation()
            var descriptor = FetchDescriptor<MoveSegment>(
                sortBy: [SortDescriptor(\MoveSegment.startDate), SortDescriptor(\MoveSegment.id)]
            )
            descriptor.fetchLimit = min(batchSize, moveCount - moveOffset)
            descriptor.fetchOffset = moveOffset
            let batch = try modelContext.fetch(descriptor)
            guard !batch.isEmpty else { break }
            for move in batch {
                guard let dayKey = move.dayTimeline?.dayKey else { continue }
                var summary = result[dayKey, default: TimelineDaySummary(dayStart: move.dayTimeline?.dayStart ?? .distantPast)]
                summary.moveCount += 1
                summary.hasImportedRouteData = summary.hasImportedRouteData || move.importedRouteData != nil
                summary.totalDistanceMeters += max(move.distanceMeters, 0)
                summary.totalMoveDuration += max(move.timelineDuration, 0)
                if let bucket = transportBucketRawValue(for: move.transportMode) {
                    summary.transportDistanceMeters[bucket, default: 0] += max(move.distanceMeters, 0)
                    summary.transportDuration[bucket, default: 0] += max(move.timelineDuration, 0)
                }
                result[dayKey] = summary
            }
            moveOffset += batch.count
        }

        let sampleCount = try modelContext.fetchCount(FetchDescriptor<LocationSample>())
        var sampleOffset = 0
        while sampleOffset < sampleCount {
            try Task.checkCancellation()
            var descriptor = FetchDescriptor<LocationSample>(
                sortBy: [SortDescriptor(\LocationSample.timestamp), SortDescriptor(\LocationSample.dedupeKey)]
            )
            descriptor.fetchLimit = min(batchSize, sampleCount - sampleOffset)
            descriptor.fetchOffset = sampleOffset
            let batch = try modelContext.fetch(descriptor)
            guard !batch.isEmpty else { break }
            for sample in batch {
                guard let dayKey = sample.dayTimeline?.dayKey else { continue }
                var summary = result[dayKey, default: TimelineDaySummary(dayStart: sample.dayTimeline?.dayStart ?? .distantPast)]
                summary.sampleCount += 1
                summary.hasImportedRouteData = summary.hasImportedRouteData
                    || sample.sourceRawValue == LocationSampleSource.fileRouteImport.rawValue
                if TimelineElevationRules.isRecordable(sample.altitude),
                   (summary.maximumElevationMeters == nil
                    || sample.altitude > (summary.maximumElevationMeters ?? -.greatestFiniteMagnitude)) {
                    summary.maximumElevationMeters = sample.altitude
                    summary.maximumElevationTimestamp = sample.timestamp
                    summary.maximumElevationLatitude = sample.latitude
                    summary.maximumElevationLongitude = sample.longitude
                }
                result[dayKey] = summary
            }
            sampleOffset += batch.count
        }
        for (dayKey, keys) in locationKeysByDay {
            result[dayKey, default: TimelineDaySummary()].uniquePlaceCount = keys.count
        }
        return result
    }

    private func transportBucketRawValue(for mode: TransportMode) -> String? {
        switch mode {
        case .walking, .running: return "walking"
        case .swimming: return "swimming"
        case .cycling: return "cycling"
        case .automotive: return "automotive"
        case .motorcycle: return "motorcycle"
        case .train: return "train"
        case .plane: return "plane"
        case .boat: return "boat"
        case .stationary, .unknown: return nil
        }
    }
}

@MainActor
final class ImportedRouteDataSummaryStore: ObservableObject {
    @Published private(set) var summary: ImportedRouteDataSummary
    @Published private(set) var daySummaries: [String: TimelineDaySummary]
    @Published private(set) var isRefreshing = false

    private static let cacheKey = "Moves.importedRouteDataSummary"
    private static let dayCacheKey = "Moves.timelineDaySummaries"
    private let modelContainer: ModelContainer
    private var refreshTask: Task<Void, Never>?
    private var refreshAgain = false
    private var processingEnabled = false
    private var isDirty = true
    private var notificationTasks: [Task<Void, Never>] = []
    private var hasStarted = false

    private let settleDelay: Duration

    init(modelContainer: ModelContainer, settleDelay: Duration = .seconds(15)) {
        self.modelContainer = modelContainer
        self.settleDelay = settleDelay
        self.summary = .empty
        self.daySummaries = [:]
    }

    func startObserving() {
        guard !hasStarted else { return }
        hasStarted = true
        summary = Self.loadCachedSummary()
        daySummaries = Self.loadCachedDaySummaries()
        observeDataChanges()
        if processingEnabled, isDirty {
            refresh()
        }
    }

    deinit {
        refreshTask?.cancel()
        notificationTasks.forEach { $0.cancel() }
    }

    func refresh() {
        isDirty = true
        guard processingEnabled else { return }
        guard refreshTask == nil else {
            refreshAgain = true
            return
        }
        isDirty = false
        let container = modelContainer
        let settleDelay = settleDelay
        isRefreshing = true
        refreshTask = Task { [weak self] in
            defer { self?.finishRefresh() }
            do {
                // Counting reads the whole history and holds the store, which
                // stalls the day's own loads and saves. Let opening the app and
                // a burst of changes settle first.
                try await Task.sleep(for: settleDelay)
                let updated = try await Task.detached(priority: .utility) {
                    let worker = ImportedRouteDataSummaryWorker(modelContainer: container)
                    let imported = try await worker.calculate()
                    let days = try await worker.calculateDaySummaries()
                    return (imported, days)
                }.value
                guard !Task.isCancelled, let self else { return }
                summary = updated.0
                daySummaries = updated.1
                Self.saveCachedSummary(updated.0)
                Self.saveCachedDaySummaries(updated.1)
            } catch is CancellationError {
                return
            } catch {
                // Keep displaying the last successfully reconciled totals.
            }
        }
    }

    /// Auxiliary SwiftData work is owned by the scene lifecycle. While disabled,
    /// notifications only leave a dirty marker; no model actor is started.
    func setProcessingEnabled(_ enabled: Bool) {
        guard processingEnabled != enabled else {
            if enabled, isDirty, refreshTask == nil {
                refresh()
            }
            return
        }

        processingEnabled = enabled
        if !enabled {
            refreshAgain = false
            // Only an interrupted refresh needs repeating. Otherwise every return
            // to the app would read the whole history again.
            if refreshTask != nil { isDirty = true }
            refreshTask?.cancel()
            refreshTask = nil
            return
        }

        if hasStarted, isDirty {
            refresh()
        }
    }

    func cancelRefresh() {
        refreshAgain = false
        isDirty = true
        refreshTask?.cancel()
        refreshTask = nil
    }

    func markDirty() {
        isDirty = true
    }

    private func finishRefresh() {
        refreshTask = nil
        isRefreshing = false
        guard processingEnabled, refreshAgain || isDirty else { return }
        refreshAgain = false
        refresh()
    }

    private func observeDataChanges() {
        let names: [Notification.Name] = [
            .movesImportedRouteDataDidChange,
            .movesLocationSamplesDidChange,
            .movesMoveDataDidChange,
            .movesVisitedPlaceDidChange,
            .movesTimelineDidChange,
            .movesCloudKitImportObserved
        ]
        notificationTasks = names.map { name in
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name) {
                    guard !Task.isCancelled, let self else { return }
                    self.markDirty()
                }
            }
        }
    }

    private static func loadCachedSummary() -> ImportedRouteDataSummary {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let summary = try? JSONDecoder().decode(ImportedRouteDataSummary.self, from: data) else {
            return .empty
        }
        return summary
    }

    private static func loadCachedDaySummaries() -> [String: TimelineDaySummary] {
        guard let data = UserDefaults.standard.data(forKey: dayCacheKey),
              let summaries = try? JSONDecoder().decode([String: TimelineDaySummary].self, from: data) else {
            return [:]
        }
        return summaries
    }

    private static func saveCachedSummary(_ summary: ImportedRouteDataSummary) {
        guard let data = try? JSONEncoder().encode(summary) else { return }
        UserDefaults.standard.set(data, forKey: cacheKey)
    }


    private static func saveCachedDaySummaries(_ summaries: [String: TimelineDaySummary]) {
        guard let data = try? JSONEncoder().encode(summaries) else { return }
        UserDefaults.standard.set(data, forKey: dayCacheKey)
    }
}

extension DayTimeline {
    var hasImportedRouteData: Bool {
        samples.contains { $0.source == .fileRouteImport }
            || moves.contains { move in
                move.importedRouteData != nil
                    || move.samples.contains { $0.source == .fileRouteImport }
            }
    }
}

@MainActor
final class ImportedRouteDataManager: ObservableObject {
    @Published private(set) var report = ImportedRouteDataReport(sampleCount: 0, moveCount: 0)
    @Published private(set) var isRemoving = false

    private let modelContext: ModelContext

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func refresh(using filter: ImportedRouteDataFilter) {
        do {
            let (samples, moves) = try matchingData(for: filter)
            report = ImportedRouteDataReport(sampleCount: samples.count, moveCount: moves.count)
        } catch {
            report = ImportedRouteDataReport(sampleCount: 0, moveCount: 0)
        }
    }

    func remove(using filter: ImportedRouteDataFilter) throws {
        isRemoving = true
        defer { isRemoving = false }
        let (samples, moves) = try matchingData(for: filter)
        try removeImportedRouteRecords(samples: samples, moves: moves, from: modelContext)
        refresh(using: filter)
        NotificationCenter.default.post(name: .movesLocationSamplesDidChange, object: nil)
        NotificationCenter.default.post(name: .movesImportedRouteDataDidChange, object: nil)
    }

    private func matchingData(for filter: ImportedRouteDataFilter) throws -> ([LocationSample], [MoveSegment]) {
        let importedSource = LocationSampleSource.fileRouteImport.rawValue
        let importedSamples: [LocationSample]
        switch (filter.startDate, filter.endDate) {
        case let (start?, end?):
            let predicate = #Predicate<LocationSample> { sample in
                sample.sourceRawValue == importedSource
                    && sample.timestamp >= start && sample.timestamp <= end
            }
            importedSamples = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        case let (start?, nil):
            let predicate = #Predicate<LocationSample> { sample in
                sample.sourceRawValue == importedSource && sample.timestamp >= start
            }
            importedSamples = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        case let (nil, end?):
            let predicate = #Predicate<LocationSample> { sample in
                sample.sourceRawValue == importedSource && sample.timestamp <= end
            }
            importedSamples = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        case (nil, nil):
            let predicate = #Predicate<LocationSample> { sample in
                sample.sourceRawValue == importedSource
            }
            importedSamples = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        }

        let moveIDs = Set(importedSamples.compactMap { $0.moveSegment?.id })
        guard !moveIDs.isEmpty else { return (importedSamples, []) }
        let moves: [MoveSegment]
        if let transportMode = filter.transportMode {
            let modeRawValue = transportMode.rawValue
            let predicate = #Predicate<MoveSegment> { move in
                moveIDs.contains(move.id) && move.transportModeRawValue == modeRawValue
            }
            moves = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        } else {
            let predicate = #Predicate<MoveSegment> { move in
                moveIDs.contains(move.id)
            }
            moves = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        }

        guard filter.transportMode != nil else { return (importedSamples, moves) }
        let modeSampleIDs = Set(moves.flatMap(\.samples).filter { $0.source == .fileRouteImport }.map(\.dedupeKey))
        return (importedSamples.filter { modeSampleIDs.contains($0.dedupeKey) }, moves)
    }
}

struct ImportedRoutePreview: Identifiable, Hashable {
    let id: UUID
    let startDate: Date
    let endDate: Date
    let transportMode: TransportMode
    let distanceMeters: Double
    let sampleCount: Int

    var title: String {
        "\(transportMode.title) · \(MovesMeasurementFormatter.distance(meters: distanceMeters))"
    }
}

@MainActor
final class ImportedRoutePreviewStore: ObservableObject {
    @Published private(set) var routes: [ImportedRoutePreview] = []
    @Published private(set) var isWorking = false
    @Published var errorMessage: String?

    private let modelContext: ModelContext

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func reload(
        startDate: Date?,
        endDate: Date?,
        transportMode: TransportMode?,
        minimumDistance: Double?,
        minimumPoints: Int?,
        searchText: String?,
        sortDescending: Bool
    ) {
        do {
            let search = searchText?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let importedSource = LocationSampleSource.fileRouteImport.rawValue
            let importedPredicate = #Predicate<LocationSample> { sample in
                sample.sourceRawValue == importedSource
            }
            let importedSamples = try modelContext.fetch(FetchDescriptor(predicate: importedPredicate))
            var importedCounts = [UUID: Int]()
            for sample in importedSamples {
                if let moveID = sample.moveSegment?.id {
                    importedCounts[moveID, default: 0] += 1
                }
            }
            let importedMoveIDs = Set(importedCounts.keys)
            let movePredicate = #Predicate<MoveSegment> { move in
                importedMoveIDs.contains(move.id)
            }

            routes = try modelContext.fetch(FetchDescriptor(predicate: movePredicate))
                .filter { move in
                    guard transportMode == nil || move.transportMode == transportMode else { return false }
                    guard startDate == nil || move.endDate >= startDate! else { return false }
                    guard endDate == nil || move.startDate <= endDate! else { return false }
                    guard minimumDistance == nil || move.distanceMeters >= minimumDistance! else { return false }
                    guard minimumPoints == nil || importedCounts[move.id, default: 0] >= minimumPoints! else { return false }
                    guard search.isEmpty || move.transportMode.title.lowercased().contains(search) else { return false }
                    return true
                }
                .map { move in
                    ImportedRoutePreview(
                        id: move.id,
                        startDate: move.startDate,
                        endDate: move.endDate,
                        transportMode: move.transportMode,
                        distanceMeters: move.distanceMeters,
                        sampleCount: importedCounts[move.id, default: 0]
                    )
                }
                .sorted { sortDescending ? $0.startDate > $1.startDate : $0.startDate < $1.startDate }
            errorMessage = nil
        } catch {
            routes = []
            errorMessage = error.localizedDescription
        }
    }

    func remove(routeIDs: Set<UUID>) throws {
        isWorking = true
        defer { isWorking = false }
        let predicate = #Predicate<MoveSegment> { move in
            routeIDs.contains(move.id)
        }
        let moves = try modelContext.fetch(FetchDescriptor(predicate: predicate))
        let importedSamples = moves.flatMap(\.samples).filter { $0.source == .fileRouteImport }
        try removeImportedRouteRecords(samples: importedSamples, moves: moves, from: modelContext)
        NotificationCenter.default.post(name: .movesLocationSamplesDidChange, object: nil)
        NotificationCenter.default.post(name: .movesImportedRouteDataDidChange, object: nil)
    }
}

/// Removes the complete footprint of a file import. Earlier cleanup deleted samples and moves
/// but left their generated endpoint places and empty day containers behind.
private func removeImportedRouteRecords(
    samples: [LocationSample],
    moves: [MoveSegment],
    from modelContext: ModelContext
) throws {
    let movesToDelete = moves.filter { move in
        move.samples.isEmpty || move.samples.allSatisfy { $0.source == .fileRouteImport }
    }
    let moveIDsToDelete = Set(movesToDelete.map(\.id))
    let endpointPlaces = Dictionary(
        movesToDelete
            .flatMap { [$0.startPlace, $0.endPlace].compactMap { $0 } }
            .map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
    )
    let affectedDayKeys = Set(
        samples.compactMap { $0.dayTimeline?.dayKey }
            + movesToDelete.compactMap { $0.dayTimeline?.dayKey }
            + endpointPlaces.values.compactMap { $0.dayTimeline?.dayKey }
    )

    #if os(iOS)
    ShareMapAggregateDirtyPeriods.mark(
        ShareMapAggregateStore.periodKeys(
            for: samples.map(\.timestamp)
                + movesToDelete.flatMap { [$0.startDate, $0.endDate] }
        )
    )
    #endif

    let protectedPlaceIDs = Set(endpointPlaces.values.filter { place in
        (place.incomingMoves + place.outgoingMoves).contains { !moveIDsToDelete.contains($0.id) }
    }.map(\.id))

    samples.forEach(modelContext.delete)
    movesToDelete.forEach(modelContext.delete)
    try modelContext.save()

    for place in endpointPlaces.values where !protectedPlaceIDs.contains(place.id) {
        let hasUserContent = !(place.userLabel?.isEmpty ?? true) || !(place.comment?.isEmpty ?? true)
        if !hasUserContent {
            modelContext.delete(place)
        }
    }
    try modelContext.save()

    let dayKeys = Array(affectedDayKeys)
    let affectedTimelines = try modelContext.fetch(FetchDescriptor<DayTimeline>(
        predicate: #Predicate { dayKeys.contains($0.dayKey) }
    )).filter { !$0.hasRecordedActivity }
    affectedTimelines.forEach(modelContext.delete)
    try modelContext.save()

    let repository = SwiftDataTimelineRepository(modelContext: modelContext)
    _ = try repository.mergeDuplicateDayTimelines()
}

struct ImportedRouteDataView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store: ImportedRoutePreviewStore
    @State private var filterByDate = false
    @State private var startDate = Calendar.current.date(byAdding: .month, value: -1, to: .now) ?? .now
    @State private var endDate = Date.now
    @State private var selectedMode = "all"
    @State private var minimumDistance = ""
    @State private var minimumPoints = ""
    @State private var searchText = ""
    @State private var sortDescending = true
    @State private var selectedIDs = Set<UUID>()
    @State private var confirmation: RemovalTarget?
    @State private var message = ""
    @State private var showingMessage = false

    private enum RemovalTarget: Identifiable, Equatable {
        case selected, filtered
        var id: String { String(describing: self) }
    }

    init(modelContext: ModelContext, initialDate: Date? = nil) {
        _store = StateObject(wrappedValue: ImportedRoutePreviewStore(modelContext: modelContext))
        if let initialDate {
            let dayStart = Calendar.current.startOfDay(for: initialDate)
            _filterByDate = State(initialValue: true)
            _startDate = State(initialValue: dayStart)
            _endDate = State(initialValue: dayStart)
            _sortDescending = State(initialValue: false)
        }
    }

    var body: some View {
        List {
            Section("Filters") {
                Toggle("Limit by date", isOn: $filterByDate)
                if filterByDate {
                    DatePicker("From", selection: $startDate, displayedComponents: .date)
                    DatePicker("To", selection: $endDate, displayedComponents: .date)
                }
                Picker("Transport mode", selection: $selectedMode) {
                    Text("All modes").tag("all")
                    ForEach(TransportMode.allCases) { Text($0.title).tag($0.rawValue) }
                }
                TextField("Minimum distance (km)", text: $minimumDistance)
                TextField("Minimum imported points", text: $minimumPoints)
                TextField("Search mode", text: $searchText)
                Picker("Sort", selection: $sortDescending) {
                    Text("Newest first").tag(true)
                    Text("Oldest first").tag(false)
                }
            }

            Section {
                HStack {
                    Text("\(store.routes.count) matching route(s)")
                    Spacer()
                    Button(selectedIDs.count == store.routes.count ? "Clear selection" : "Select all") {
                        selectedIDs = selectedIDs.count == store.routes.count ? [] : Set(store.routes.map(\.id))
                    }
                }
                if store.routes.isEmpty {
                    ContentUnavailableView("No imported routes", systemImage: "line.3.horizontal.decrease.circle", description: Text("Adjust the filters to preview imported data."))
                } else {
                    ForEach(store.routes) { route in
                        ImportedRoutePreviewRow(route: route, isSelected: selectedIDs.contains(route.id)) {
                            if selectedIDs.contains(route.id) { selectedIDs.remove(route.id) }
                            else { selectedIDs.insert(route.id) }
                        }
                    }
                }
            } header: {
                Text("Preview")
            }

            Section("Remove") {
                Button("Remove selected (\(selectedIDs.count))", role: .destructive) {
                    confirmation = .selected
                }
                .disabled(selectedIDs.isEmpty || store.isWorking)
                Button("Remove all filtered routes", role: .destructive) {
                    confirmation = .filtered
                }
                .disabled(store.routes.isEmpty || store.isWorking)
                Text("Imported GPS samples and routes with no remaining non-imported samples are removed, together with their unused generated endpoint places and empty days.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Manage Imported Data")
        .platformInlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .task { reload() }
        .onChange(of: filterByDate) { _, _ in reload() }
        .onChange(of: startDate) { _, _ in reload() }
        .onChange(of: endDate) { _, _ in reload() }
        .onChange(of: selectedMode) { _, _ in reload() }
        .onChange(of: minimumDistance) { _, _ in reload() }
        .onChange(of: minimumPoints) { _, _ in reload() }
        .onChange(of: searchText) { _, _ in reload() }
        .onChange(of: sortDescending) { _, _ in reload() }
        .alert("Remove imported data?", isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } })) {
            Button("Remove", role: .destructive) {
                let ids = confirmation == .selected ? selectedIDs : Set(store.routes.map(\.id))
                do {
                    try store.remove(routeIDs: ids)
                    selectedIDs.subtract(ids)
                    message = "Removed imported data from \(ids.count) route(s)."
                } catch {
                    message = "Could not remove imported data: \(error.localizedDescription)"
                }
                confirmation = nil
                showingMessage = true
                reload()
            }
            Button(role: .cancel) { confirmation = nil }
        } message: {
            Text("This also removes unused generated endpoint places and empty imported days. Non-imported samples are preserved.")
        }
        .alert("Imported Data", isPresented: $showingMessage) {
        } message: {
            Text(message)
        }
    }

    private func reload() {
        let calendar = Calendar.current
        let start = filterByDate ? calendar.startOfDay(for: startDate) : nil
        let end = filterByDate ? calendar.date(bySettingHour: 23, minute: 59, second: 59, of: endDate) : nil
        store.reload(
            startDate: start,
            endDate: end,
            transportMode: selectedMode == "all" ? nil : TransportMode(rawValue: selectedMode),
            minimumDistance: Double(minimumDistance.replacingOccurrences(of: ",", with: ".")).map { $0 * 1_000 },
            minimumPoints: Int(minimumPoints),
            searchText: searchText,
            sortDescending: sortDescending
        )
        selectedIDs = selectedIDs.intersection(Set(store.routes.map(\.id)))
    }
}

private struct ImportedRoutePreviewRow: View {
    let route: ImportedRoutePreview
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(route.title).font(.body.weight(.medium))
                    Text("\(route.startDate.formatted(date: .abbreviated, time: .shortened)) · \(route.sampleCount) imported points")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: route.transportMode.symbolName)
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

enum RouteFileImportState: String, Codable {
    case idle, running, paused, completed, failed
}

private struct PersistedRouteFileImport: Codable {
    var jobID: UUID?
    var files: [String]
    var nextIndex: Int
    var importedFileCount: Int
    var routeCount: Int
    var sampleCount: Int
    var failedFileCount: Int?
    var skipExistingDates: Bool
    var mappingModeRawValue: String?
    var dedicatedTransportModeRawValue: String?
    var existingDataPolicyRawValue: String?
    var fileHandlingModeRawValue: String?
    var filesAreStaged: Bool? = true
    var accessRoots: [RouteImportAccessRoot]? = nil
    var failureEntries: [RouteFileFailureEntry]? = nil
    var fileSourceIdentifiers: [String]? = nil
    var sourceRoots: [String]? = nil
    var discoveryComplete: Bool? = true
    /// Days this import created, which "skip existing dates" must not mistake for older data.
    var importedDayKeys: [String]? = nil
    var state: RouteFileImportState
    var updatedAt: Date

    var configuration: RouteFileImportConfiguration {
        RouteFileImportConfiguration(
            mappingMode: RouteFileImportMappingMode(rawValue: mappingModeRawValue ?? "automatic") ?? .automatic,
            dedicatedTransportMode: TransportMode(rawValue: dedicatedTransportModeRawValue ?? "unknown") ?? .unknown,
            existingDataPolicy: RouteFileExistingDataPolicy(rawValue: existingDataPolicyRawValue ?? (skipExistingDates ? "skipDate" : "keepExistingData")) ?? .keepExistingData,
            fileHandlingMode: RouteFileImportFileHandlingMode(rawValue: fileHandlingModeRawValue ?? "oneAtATime") ?? .oneAtATime
        )
    }
}

private enum RouteFileImportStore {
    static let stateKey = "Moves.routeFileImport.state"
    static let failedImportsKey = "Moves.routeFileImport.failedImports"
    static let failureReportsKey = "Moves.routeFileImport.failureReports"
    static let taskIdentifier = "de.holgerkrupp.Moves.routeFileImport"

    static var state: PersistedRouteFileImport? {
        get {
            guard let data = UserDefaults.standard.data(forKey: stateKey) else { return nil }
            return try? JSONDecoder().decode(PersistedRouteFileImport.self, from: data)
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: stateKey)
            } else {
                UserDefaults.standard.removeObject(forKey: stateKey)
            }
        }
    }

    static var failedImports: [FailedRouteImport] {
        get {
            guard let data = UserDefaults.standard.data(forKey: failedImportsKey) else { return [] }
            return (try? JSONDecoder().decode([FailedRouteImport].self, from: data)) ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: failedImportsKey)
            }
        }
    }

    static var failureReports: [RouteFileFailureReport] {
        get {
            let fileData = try? Data(contentsOf: failureReportsURL)
            let legacyData = UserDefaults.standard.data(forKey: failureReportsKey)
            guard let data = fileData ?? legacyData else { return [] }
            let reports = (try? JSONDecoder().decode([RouteFileFailureReport].self, from: data)) ?? []
            if fileData == nil, !reports.isEmpty {
                failureReports = reports
                UserDefaults.standard.removeObject(forKey: failureReportsKey)
            }
            return reports
        }
        set {
            let retained = Array(newValue.sorted { $0.createdAt > $1.createdAt }.prefix(10))
            if let data = try? JSONEncoder().encode(retained) {
                try? data.write(to: failureReportsURL, options: .atomic)
            }
        }
    }

    static var failureReportsURL: URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moves/RouteImportReports", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("failure-reports.json")
    }

    static var stagingDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moves/RouteImport", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }


    static var failedImportsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moves/FailedRouteImports", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static var duplicateCandidatesDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moves/RouteImportDuplicates", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    static var fingerprintLedger: ImportFingerprintLedger {
        ImportFingerprintLedger(
            fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Moves/ImportFingerprints.json")
        )
    }
}

private func makeRouteFileImportWorker(
    modelContainer: ModelContainer
) async -> RouteFileImportWorker {
    await Task.detached(priority: .utility) {
        RouteFileImportWorker(modelContainer: modelContainer)
    }.value
}

@MainActor
final class RouteFileImporter: ObservableObject {
    @Published private(set) var state: RouteFileImportState = .idle
    @Published private(set) var importProgress: Double?
    @Published private(set) var importProgressText = ""
    @Published private(set) var lastReport: RouteFileImportReport?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var importPhase = ""
    @Published private(set) var failedImports: [FailedRouteImport]
    @Published private(set) var failureReports: [RouteFileFailureReport]
    @Published private(set) var resolvingFailedImportID: UUID?

    private let modelContainer: ModelContainer
    /// Compatibility facade for the existing Settings UI. Durable queue records are owned by
    /// ImportCoordinator; this class remains responsible only for presenting route-file progress
    /// while its worker is migrated incrementally.
    let importCoordinator: ImportCoordinator
    private var activeJobID: UUID?
    private var importTask: Task<Void, Never>?
    private var shouldPause = false
    private var didRestoreLegacyState = false

    /// Presentation compatibility for the existing Settings screen. The coordinator's
    /// durable recovery records are canonical; this projection keeps older UI components
    /// working while allowing the Mac sidebar to use the same source of truth.
    var recoveryItemsForDisplay: [FailedRouteImport] {
        importCoordinator.unresolvedRecoveryItems.map { item in
            FailedRouteImport(
                id: item.id,
                originalFileName: item.originalFileName,
                storedFileName: item.stagedPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? item.originalFileName,
                sourceImportIdentifier: item.source.sourceIdentifiers.first ?? item.originalFileName,
                createdAt: item.createdAt,
                reason: item.reason,
                configuration: item.configuration,
                kind: item.kind,
                fingerprint: item.fingerprint,
                source: item.source,
                stagedPath: item.stagedPath
            )
        }
    }

    convenience init(modelContext: ModelContext) {
        self.init(modelContext: modelContext, importCoordinator: ImportCoordinator())
    }

    init(modelContext: ModelContext, importCoordinator: ImportCoordinator) {
        self.modelContainer = modelContext.container
        self.importCoordinator = importCoordinator
        self.failedImports = []
        self.failureReports = []
        state = .idle
    }

    func restorePersistedStateIfNeeded() {
        guard !didRestoreLegacyState else { return }
        didRestoreLegacyState = true
        importCoordinator.restorePersistedStateIfNeeded()
        failedImports = RouteFileImportStore.failedImports
        failureReports = RouteFileImportStore.failureReports
        for item in failedImports where !importCoordinator.recoveryItems.contains(where: { $0.id == item.id }) {
            try? importCoordinator.addRecovery(ImportRecoveryItem(
                id: item.id, displayName: item.originalFileName, originalFileName: item.originalFileName,
                source: item.source, stagedPath: item.stagedPath ?? RouteFileImportStore.failedImportsDirectory.path,
                configuration: item.configuration, kind: item.kind, reason: item.reason, createdAt: item.createdAt
            ))
        }
        let persistedState = RouteFileImportStore.state?.state ?? .idle
        activeJobID = RouteFileImportStore.state?.jobID
        state = persistedState == .running ? .paused : persistedState
        if persistedState == .running, var persisted = RouteFileImportStore.state {
            persisted.state = .paused
            RouteFileImportStore.state = persisted
        }
        migrateLegacyQueueStateIfNeeded()
    }

    private func migrateLegacyQueueStateIfNeeded() {
        guard importCoordinator.jobs.isEmpty, let persisted = RouteFileImportStore.state else { return }
        let jobID = UUID()
        let job = ImportJobRecord(
            id: jobID,
            displayName: "Route file import",
            source: ImportJobSourceMetadata(
                originalFileNames: persisted.files.map { URL(fileURLWithPath: $0).lastPathComponent },
                sourceIdentifiers: persisted.files
            ),
            stagedPath: RouteFileImportStore.stagingDirectory.path,
            configuration: persisted.configuration,
            state: persisted.state == .running ? .paused : .queued,
            phase: .importing,
            counters: ImportJobCounters(
                itemCount: persisted.files.count,
                completedItemCount: persisted.nextIndex,
                routeCount: persisted.routeCount,
                sampleCount: persisted.sampleCount,
                failedItemCount: persisted.failedFileCount ?? 0
            ),
            updatedAt: persisted.updatedAt
        )
        _ = try? importCoordinator.enqueue(job)
        var updatedPersisted = persisted
        updatedPersisted.jobID = jobID
        RouteFileImportStore.state = updatedPersisted
    }

    var isImporting: Bool { state == .running }
    var canResume: Bool { state == .paused || state == .failed || (state == .idle && RouteFileImportStore.state != nil) }

    @discardableResult
    func start(urls: [URL], configuration: RouteFileImportConfiguration) -> Bool {
        restorePersistedStateIfNeeded()
        guard !urls.isEmpty else {
            lastErrorMessage = "No route files were selected."
            return false
        }
        guard !isImporting else {
            lastErrorMessage = "Another route-file import is already running."
            return false
        }
        lastErrorMessage = nil
        state = .running
        importProgress = 0
        importPhase = "Preparing files"
        shouldPause = false
        let initialJob = ImportJobRecord(
            displayName: urls.count == 1 ? urls[0].lastPathComponent : "Route file import",
            source: ImportJobSourceMetadata(
                originalFileNames: urls.map(\.lastPathComponent),
                sourceIdentifiers: urls.map(\.path)
            ),
            stagedPath: RouteFileImportStore.stagingDirectory.path,
            configuration: configuration,
            state: .acquiring,
            phase: .acquiring
        )
        activeJobID = try? importCoordinator.enqueue(initialJob)
        replaceImportTask { [weak self] in
            guard let self else { return }
            do {
                let mustStageArchive = urls.contains {
                    $0.pathExtension.caseInsensitiveCompare("zip") == .orderedSame
                }
                let stageFiles = configuration.fileHandlingMode == .stageAll || mustStageArchive
                let persisted = PersistedRouteFileImport(
                    jobID: self.activeJobID,
                    files: [], nextIndex: 0, importedFileCount: 0,
                    routeCount: 0, sampleCount: 0, failedFileCount: 0,
                    skipExistingDates: configuration.existingDataPolicy == .skipDate,
                    mappingModeRawValue: configuration.mappingMode.rawValue,
                    dedicatedTransportModeRawValue: configuration.dedicatedTransportMode.rawValue,
                    existingDataPolicyRawValue: configuration.existingDataPolicy.rawValue,
                    fileHandlingModeRawValue: configuration.fileHandlingMode.rawValue,
                    filesAreStaged: stageFiles,
                    accessRoots: nil,
                    failureEntries: [],
                    fileSourceIdentifiers: [],
                    sourceRoots: urls.map(\.path),
                    discoveryComplete: false,
                    state: .running, updatedAt: .now
                )
                RouteFileImportStore.state = persisted
                RouteFileImportBackgroundTask.schedule()
                try await self.streamSources(
                    urls: urls,
                    stageFiles: stageFiles,
                    resetStaging: true
                )
            } catch is CancellationError {
            } catch _ where Task.isCancelled {
                // Stopping removes the staged files, so later file errors are expected.
            } catch {
                self.failImport(
                    error, jobState: error is RouteImportAcquisitionError ? .needsInformation : .failed
                )
                let recovery = ImportRecoveryItem(
                    displayName: urls.first?.lastPathComponent ?? "Route file import",
                    originalFileName: urls.first?.lastPathComponent ?? "Route file import",
                    source: ImportJobSourceMetadata(
                        originalFileNames: urls.map(\.lastPathComponent), sourceIdentifiers: urls.map(\.path)
                    ), stagedPath: RouteFileImportStore.stagingDirectory.path,
                    configuration: configuration,
                    kind: error is RouteImportAcquisitionError ? .needsInformation : .failed,
                    reason: error.localizedDescription
                )
                try? self.importCoordinator.addRecovery(recovery)
                if !self.failedImports.contains(where: { $0.id == recovery.id }) {
                    self.failedImports.append(FailedRouteImport(
                        id: recovery.id, originalFileName: recovery.originalFileName, storedFileName: "",
                        sourceImportIdentifier: recovery.source.sourceIdentifiers.first ?? "",
                        createdAt: recovery.createdAt, reason: recovery.reason, configuration: recovery.configuration,
                        kind: recovery.kind, source: recovery.source, stagedPath: recovery.stagedPath
                    ))
                    RouteFileImportStore.failedImports = self.failedImports
                }
            }
        }
        return true
    }

    /// Records why the source could not be read. The checkpoint stays, so the import can be
    /// resumed once the source is available again.
    private func failImport(_ error: Error, jobState: ImportJobState) {
        state = .failed
        lastErrorMessage = error.localizedDescription
        importPhase = "Import failed"
        importProgressText = error.localizedDescription
        if var persisted = RouteFileImportStore.state {
            persisted.state = .failed
            persisted.updatedAt = .now
            RouteFileImportStore.state = persisted
        }
        updateActiveJob { job in
            job.state = jobState
            job.phase = nil
            job.lastError = ImportJobError(message: error.localizedDescription, isRecoverable: true, occurredAt: .now)
            job.updatedAt = .now
        }
    }

    @discardableResult
    func start(urls: [URL], skipExistingDates: Bool) -> Bool {
        start(
            urls: urls,
            configuration: RouteFileImportConfiguration(
                existingDataPolicy: skipExistingDates ? .skipDate : .keepExistingData
            )
        )
    }

    func resume() {
        guard !isImporting, let persisted = RouteFileImportStore.state else { return }
        activeJobID = persisted.jobID
        shouldPause = false
        state = .running
        if persisted.discoveryComplete == false, let roots = persisted.sourceRoots, !roots.isEmpty {
            replaceImportTask { [weak self] in
                do {
                    try await self?.streamSources(
                        urls: roots.map { Self.resumableSource(path: $0, accessRoots: persisted.accessRoots ?? []) },
                        stageFiles: persisted.filesAreStaged ?? true,
                        resetStaging: false
                    )
                } catch is CancellationError {
                } catch _ where Task.isCancelled {
                } catch {
                    self?.failImport(error, jobState: .failed)
                }
            }
        } else {
            guard persisted.nextIndex < persisted.files.count else {
                state = persisted.state
                return
            }
            replaceImportTask { [weak self] in await self?.runPersistedImport() }
        }
    }

    /// Runs one import at a time: a stopped import finishes unwinding before the next one
    /// touches the staging folder. Whoever cancels the task has already set the new state,
    /// so a cancelled import must not write its own.
    private func replaceImportTask(_ operation: @escaping @MainActor () async -> Void) {
        let previous = importTask
        previous?.cancel()
        importTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    /// A picked file is only readable after a relaunch through its bookmark.
    private static func resumableSource(path: String, accessRoots: [RouteImportAccessRoot]) -> URL {
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = .withSecurityScope
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        var isStale = false
        guard let bookmark = accessRoots.first(where: { $0.path == path })?.bookmarkData,
              let url = try? URL(resolvingBookmarkData: bookmark, options: options,
                                 relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            return URL(fileURLWithPath: path)
        }
        return url
    }

    func resumeAndWait() async {
        if !isImporting { resume() }
        await importTask?.value
    }

    private func waitForSystemImport() async {
        while let persisted = RouteFileImportStore.state {
            importProgress = Double(persisted.nextIndex) / Double(max(persisted.files.count, 1))
            if persisted.state == .completed {
                state = .completed
                importPhase = "Complete"
                importProgressText = "Import complete"
                return
            }
            if persisted.state == .failed {
                state = .failed
                importPhase = "Import failed"
                return
            }
            if persisted.state == .paused {
                state = .paused
                importPhase = "Paused — progress saved"
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
        }
        state = .completed
        importPhase = "Complete"
    }

    private func streamSources(
        urls: [URL],
        stageFiles: Bool,
        resetStaging: Bool
    ) async throws {
        if resetStaging {
            let staging = RouteFileImportStore.stagingDirectory
            try await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: staging)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            }.value
        }

        let staging = RouteFileImportStore.stagingDirectory
        let configuration = RouteImportAcquisitionConfiguration()
        let acquirer = RouteImportAcquirer(stagingDirectory: staging, configuration: configuration)
        let summary = try await inBackground(priority: .utility) { [weak self] in
            try await acquirer.process(urls: urls, stageFiles: stageFiles) { item in
                guard let self else { throw CancellationError() }
                return try await self.acceptAcquiredFile(item)
            }
        }
        try Task.checkCancellation()

        guard summary.discoveredFileCount > 0 else { throw RouteFileImportError.noFiles }
        guard var persisted = RouteFileImportStore.state else { return }
        persisted.accessRoots = summary.accessRoots
        persisted.discoveryComplete = true
        persisted.updatedAt = .now
        RouteFileImportStore.state = persisted
        if let activeJobID, var job = importCoordinator.jobs.first(where: { $0.id == activeJobID }) {
            job.source.bookmarkData = summary.bookmarkData
            job.counters.itemCount = summary.discoveredFileCount
            job.displayName = summary.discoveredFileCount == 1
                ? (summary.sourceNames.first ?? job.displayName)
                : "Route file import (\(summary.discoveredFileCount) files)"
            job.updatedAt = .now
            try? importCoordinator.update(job)
        }
        await runPersistedImport()
    }

    private func acceptAcquiredFile(
        _ item: RouteImportAcquiredFile
    ) async throws -> RouteImportAcquisitionDisposition {
        try Task.checkCancellation()
        guard var persisted = RouteFileImportStore.state else {
            throw CancellationError()
        }
        // Stop discovering as soon as the user pauses, so a large source waits too.
        if shouldPause {
            persisted.state = .paused
            RouteFileImportStore.state = persisted
            state = .paused
            importPhase = "Paused — progress saved"
            throw CancellationError()
        }

        var sourceIdentifiers = persisted.fileSourceIdentifiers ?? []
        if let index = sourceIdentifiers.firstIndex(of: item.sourceIdentifier) {
            // Rediscovered on resume. A file still waiting to be imported must stay.
            return index < persisted.nextIndex ? .removeStagedFile : .retainStagedFile
        }

        let itemIndex = persisted.files.count
        persisted.files.append(item.url.path)
        sourceIdentifiers.append(item.sourceIdentifier)
        persisted.fileSourceIdentifiers = sourceIdentifiers
        if let accessRoot = item.accessRoot {
            var accessRoots = persisted.accessRoots ?? []
            if !accessRoots.contains(where: { $0.path == accessRoot.path }) {
                accessRoots.append(accessRoot)
            }
            persisted.accessRoots = accessRoots
        }
        persisted.discoveryComplete = false
        persisted.updatedAt = .now
        RouteFileImportStore.state = persisted
        updateActiveJob { job in
            job.source.originalFileNames.append(item.displayName)
            job.source.sourceIdentifiers.append(item.sourceIdentifier)
            if let bookmark = item.accessRoot?.bookmarkData, !job.source.bookmarkData.contains(bookmark) {
                job.source.bookmarkData.append(bookmark)
            }
            job.counters.itemCount = persisted.files.count
            job.updatedAt = .now
        }

        await runPersistedImport()
        try Task.checkCancellation()
        guard let latest = RouteFileImportStore.state else {
            throw CancellationError()
        }
        if latest.state == .paused || latest.state == .failed {
            throw CancellationError()
        }
        return latest.nextIndex > itemIndex ? .removeStagedFile : .retainStagedFile
    }

    func pause() {
        guard isImporting else { return }
        shouldPause = true
        if let activeJobID { try? importCoordinator.pause(id: activeJobID) }
        importProgressText = "Pausing…"
    }

    func restart() {
        guard let persisted = RouteFileImportStore.state else { return }
        importTask?.cancel()
        if let jobID = persisted.jobID {
            // Files finished before the restart are not duplicates of an earlier import.
            try? RouteFileImportStore.fingerprintLedger.removeRecords(checkpointID: jobID)
        }
        var restarted = persisted
        if let roots = persisted.sourceRoots, !roots.isEmpty {
            // Staged copies are deleted as they finish, so read the sources again.
            restarted.files = []
            restarted.fileSourceIdentifiers = []
            restarted.discoveryComplete = false
        }
        restarted.nextIndex = 0
        restarted.importedFileCount = 0
        restarted.routeCount = 0
        restarted.sampleCount = 0
        restarted.failedFileCount = 0
        restarted.failureEntries = []
        restarted.state = .paused
        RouteFileImportStore.state = restarted
        activeJobID = persisted.jobID
        updateActiveJob { job in
            if restarted.files.isEmpty {
                job.source.originalFileNames = []
                job.source.sourceIdentifiers = []
            }
            job.state = .paused
            job.phase = nil
            job.lastError = nil
            job.counters = ImportJobCounters(itemCount: restarted.files.count)
            job.updatedAt = .now
        }
        state = .paused
        importProgress = 0
        importProgressText = "Ready to restart"
    }

    func cancel() {
        importTask?.cancel()
        if let persisted = RouteFileImportStore.state {
            retainFailureReport(for: persisted)
        }
        try? FileManager.default.removeItem(at: RouteFileImportStore.stagingDirectory)
        RouteFileImportStore.state = nil
        if let activeJobID { try? importCoordinator.cancel(id: activeJobID) }
        activeJobID = nil
        state = .idle
        importProgress = nil
        importProgressText = ""
    }

    private func runPersistedImport() async {
        guard var persisted = RouteFileImportStore.state else { return }
        shouldPause = false
        state = .running
        importPhase = "Importing route data"
        persisted.state = .running
        RouteFileImportStore.state = persisted
        updateActiveJob { job in
            job.state = .importing
            job.phase = .importing
            job.lastError = nil
            job.updatedAt = .now
        }
        let worker = await makeRouteFileImportWorker(modelContainer: modelContainer)
        var dirtyAggregatePeriodKeys = Set<String>()
        do {
            while persisted.nextIndex < persisted.files.count {
                try Task.checkCancellation()
                if shouldPause { throw RouteFileImportError.paused }
                await Task.yield()
                try Task.checkCancellation()
                let sourceURL = URL(fileURLWithPath: persisted.files[persisted.nextIndex])
                let sourceIdentifier = persisted.fileSourceIdentifiers?[safe: persisted.nextIndex] ?? sourceURL.path
                let originalFileName = (persisted.filesAreStaged ?? true)
                    ? Self.originalFileName(fromStagedName: sourceURL.lastPathComponent)
                    : sourceURL.lastPathComponent
                importProgressText = "Importing \(persisted.nextIndex + 1) of \(persisted.files.count): \(originalFileName)"
                let workingFile: (url: URL, removeAfterImport: Bool)
                do {
                    workingFile = try prepareWorkingFile(sourceURL, persisted: persisted)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    persisted.failureEntries = (persisted.failureEntries ?? []) + [
                        RouteFileFailureEntry(
                            fileName: originalFileName,
                            sourceIdentifier: sourceIdentifier,
                            reason: error.localizedDescription
                        )
                    ]
                    persisted.failedFileCount = (persisted.failedFileCount ?? 0) + 1
                    completeCurrentFile(&persisted)
                    continue
                }
                defer {
                    if workingFile.removeAfterImport {
                        try? FileManager.default.removeItem(at: workingFile.url)
                    }
                }

                let fingerprint: ImportFingerprintRecord
                do {
                    let hashed = try await Task.detached(priority: .utility) {
                        try RouteImportFingerprinting.hash(file: workingFile.url)
                    }.value
                    try Task.checkCancellation()
                    fingerprint = ImportFingerprintRecord(
                        digest: hashed.digest,
                        byteCount: hashed.byteCount,
                        originalFileName: originalFileName,
                        checkpointID: activeJobID ?? UUID(),
                        completedAt: .now
                    )
                    if let previous = try RouteFileImportStore.fingerprintLedger.matching(
                        digest: fingerprint.digest,
                        byteCount: fingerprint.byteCount
                    ) {
                        let reason = "This file has already been imported as \(previous.originalFileName) on \(previous.completedAt.formatted(date: .abbreviated, time: .shortened))."
                        try quarantineDuplicate(
                            workingFile.url,
                            originalFileName: originalFileName,
                            sourceIdentifier: sourceURL.path,
                            reason: reason,
                            fingerprint: fingerprint,
                            priorImport: previous,
                            configuration: persisted.configuration
                        )
                        persisted.failureEntries = (persisted.failureEntries ?? [])
                        completeCurrentFile(&persisted)
                        continue
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw error
                }

                var parsedDTOs: [RouteTrackDTO]?
                var didImportSuccessfully = false
                do {
                    parsedDTOs = try await Task.detached(priority: .utility) {
                        try Task.checkCancellation()
                        return try RouteTrackParserWorker.parse(url: workingFile.url)
                    }.value
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let reason = error.localizedDescription
                    let entry = RouteFileFailureEntry(
                            fileName: originalFileName,
                            sourceIdentifier: sourceIdentifier,
                        reason: reason
                    )
                    persisted.failureEntries = (persisted.failureEntries ?? []) + [entry]
                    persisted.failedFileCount = (persisted.failedFileCount ?? 0) + 1
                }

                try Task.checkCancellation()
                if let parsedDTOs, parsedDTOs.contains(where: { !$0.hasOriginalTimestamps }) {
                    let reason = "No reliable timestamp could be matched to every route point."
                    let entry = try quarantineFailedImport(
                        workingFile.url,
                        configuration: persisted.configuration,
                        originalFileName: originalFileName,
                            sourceIdentifier: sourceIdentifier,
                        reason: reason,
                        kind: .needsInformation
                    )
                    persisted.failureEntries = (persisted.failureEntries ?? []) + [entry]
                    persisted.failedFileCount = (persisted.failedFileCount ?? 0) + 1
                } else if let parsedDTOs {
                    let configuration = persisted.configuration
                    let importedDayKeys = Set(persisted.importedDayKeys ?? [])
                    let result = try await inBackground(priority: .utility) { [weak self] in
                        try await worker.importTracks(
                            parsedDTOs,
                            configuration: configuration,
                            importedDayKeys: importedDayKeys,
                            shouldPause: {
                                guard let self else { return true }
                                return await MainActor.run { self.shouldPause }
                            }
                        )
                    }
                    try Task.checkCancellation()
                    persisted.routeCount += result.routeCount
                    persisted.sampleCount += result.sampleCount
                    dirtyAggregatePeriodKeys.formUnion(result.dirtyAggregatePeriodKeys)
                    if configuration.existingDataPolicy == .skipDate {
                        persisted.importedDayKeys = importedDayKeys.union(result.importedDayKeys).sorted()
                    }
                    didImportSuccessfully = true
                }
                completeCurrentFile(&persisted)
                if didImportSuccessfully {
                    // The ledger follows the durable per-file checkpoint. A termination before
                    // this write is safe because the repository import is idempotent and the
                    // next resume will retry the item rather than classify it as a duplicate.
                    try RouteFileImportStore.fingerprintLedger.record(fingerprint)
                }
            }
            guard persisted.discoveryComplete ?? true else {
                // Discovery is still feeding the bounded staging window. The producer will
                // call this method again after admitting the next item.
                importProgress = nil
                importProgressText = "Processed \(persisted.nextIndex) route file(s)"
                return
            }

            // Place naming is intentionally outside the import critical path. The durable
            // route data is complete before optional, rate-limited post-processing starts.
            Task.detached(priority: .utility) { await worker.postProcessImportedPlaces() }
            importPhase = "Imported route data"
            lastReport = RouteFileImportReport(
                fileCount: persisted.importedFileCount,
                routeCount: persisted.routeCount,
                sampleCount: persisted.sampleCount,
                failedFileCount: persisted.failedFileCount ?? 0
            )
            retainFailureReport(for: persisted)
            lastErrorMessage = nil
            state = .completed
            if let activeJobID, var job = importCoordinator.jobs.first(where: { $0.id == activeJobID }) {
                job.state = .completed
                job.phase = nil
                job.counters.completedItemCount = job.counters.itemCount
                job.counters.routeCount = persisted.routeCount
                job.counters.sampleCount = persisted.sampleCount
                job.counters.failedItemCount = persisted.failedFileCount ?? 0
                job.updatedAt = .now
                try? importCoordinator.update(job)
            }
            RouteFileImportStore.state = nil
            try? FileManager.default.removeItem(at: RouteFileImportStore.stagingDirectory)
            if (persisted.failedFileCount ?? 0) > 0 {
                importProgressText = "Import complete · \(persisted.failedFileCount ?? 0) failed file(s)"
            } else {
                importProgressText = "Import complete"
            }
            importPhase = "Complete"
            NotificationCenter.default.post(name: .movesLocationSamplesDidChange, object: nil)
            NotificationCenter.default.post(name: .movesImportedRouteDataDidChange, object: nil)
            if persisted.routeCount > 0 {
                #if os(iOS)
                ShareMapAggregateDirtyPeriods.mark(dirtyAggregatePeriodKeys)
                await ShareMapAggregateBuilder.refreshDirty(in: modelContainer)
                #endif
            }
        } catch _ where Task.isCancelled {
            // Stopped or restarted: the persisted state no longer belongs to this run.
        } catch let error where error is RouteFileImportWorker.WorkerError
            || (error as? RouteFileImportError) == .paused {
            persisted.state = .paused
            persisted.updatedAt = .now
            RouteFileImportStore.state = persisted
            RouteFileImportBackgroundTask.schedule()
            state = .paused
            if let activeJobID { try? importCoordinator.pause(id: activeJobID) }
            importProgressText = "Import paused"
            importPhase = "Paused — progress saved"
        } catch is CancellationError {
            persisted.state = .paused
            RouteFileImportStore.state = persisted
            RouteFileImportBackgroundTask.schedule()
            state = .paused
            if let activeJobID { try? importCoordinator.pause(id: activeJobID) }
            importPhase = "Paused — progress saved"
        } catch {
            persisted.state = .failed
            RouteFileImportStore.state = persisted
            retainFailureReport(for: persisted)
            state = .failed
            if let activeJobID, var job = importCoordinator.jobs.first(where: { $0.id == activeJobID }) {
                job.state = .failed
                job.lastError = ImportJobError(message: error.localizedDescription, isRecoverable: true, occurredAt: .now)
                job.updatedAt = .now
                try? importCoordinator.update(job)
            }
            lastErrorMessage = error.localizedDescription
            importPhase = "Import failed"
        }
    }

    private func updateActiveJob(_ update: (inout ImportJobRecord) -> Void) {
        guard let activeJobID,
              var job = importCoordinator.jobs.first(where: { $0.id == activeJobID }) else { return }
        update(&job)
        try? importCoordinator.update(job)
    }

    private func completeCurrentFile(_ persisted: inout PersistedRouteFileImport) {
        persisted.nextIndex += 1
        persisted.importedFileCount = persisted.nextIndex
        persisted.updatedAt = .now
        RouteFileImportStore.state = persisted
        importProgress = (persisted.discoveryComplete ?? true)
            ? Double(persisted.nextIndex) / Double(max(persisted.files.count, 1))
            : nil
        updateActiveJob { job in
            job.state = .importing
            job.phase = .importing
            job.counters.completedItemCount = persisted.importedFileCount
            job.counters.routeCount = persisted.routeCount
            job.counters.sampleCount = persisted.sampleCount
            job.counters.failedItemCount = persisted.failedFileCount ?? 0
            job.updatedAt = .now
        }
    }

    func resolveFailedImport(_ id: UUID, targetDate: Date) async throws {
        guard resolvingFailedImportID == nil,
              let failedImport = recoveryItemsForDisplay.first(where: { $0.id == id }) else { return }
        resolvingFailedImportID = id
        defer { resolvingFailedImportID = nil }

        let url = failedImport.stagedPath.map(URL.init(fileURLWithPath:))
            ?? RouteFileImportStore.failedImportsDirectory.appendingPathComponent(failedImport.storedFileName)
        let parsedDTOs = try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try RouteTrackParserWorker.parse(url: url)
        }.value
        guard !parsedDTOs.isEmpty else { throw RouteFileImportError.noRouteGeometry }

        let retargetedTracks = retarget(parsedDTOs.map { $0.makeImportedTrack() }, to: targetDate)
        let worker = await makeRouteFileImportWorker(modelContainer: modelContainer)
        let retargetedDTOs = retargetedTracks.map { track in
                RouteTrackDTO(
                    points: track.locations.map {
                        RouteTrackPointDTO(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                                           altitude: $0.altitude, timestamp: $0.timestamp)
                    }, transportMode: track.transportMode, hasOriginalTimestamps: track.hasOriginalTimestamps,
                    startsAfterVisitGap: track.startsAfterVisitGap
                )
            }
        let result = try await inBackground(priority: .utility) {
            try await worker.importTracks(retargetedDTOs, configuration: failedImport.configuration,
                                          shouldPause: { false })
        }
        guard result.routeCount > 0 else {
            throw RouteFileImportError.noRoutesImportedForSelectedDate
        }
        removeFailedImport(id, deleteFile: true)
        NotificationCenter.default.post(name: .movesLocationSamplesDidChange, object: nil)
        NotificationCenter.default.post(name: .movesImportedRouteDataDidChange, object: nil)
        #if os(iOS)
        ShareMapAggregateDirtyPeriods.mark(result.dirtyAggregatePeriodKeys)
        await ShareMapAggregateBuilder.refreshDirty(in: modelContainer)
        #endif
    }

    func skipDuplicate(_ id: UUID) {
        guard recoveryItemsForDisplay.first(where: { $0.id == id })?.kind == .duplicate else { return }
        removeFailedImport(id, deleteFile: true)
    }

    func importDuplicate(_ id: UUID) async throws {
        guard let duplicate = recoveryItemsForDisplay.first(where: { $0.id == id }),
              duplicate.kind == .duplicate else { return }
        resolvingFailedImportID = id
        defer { resolvingFailedImportID = nil }
        let url = duplicate.stagedPath.map(URL.init(fileURLWithPath:))
            ?? RouteFileImportStore.duplicateCandidatesDirectory.appendingPathComponent(duplicate.storedFileName)
        let parsedDTOs = try await Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try RouteTrackParserWorker.parse(url: url)
        }.value
        guard !parsedDTOs.isEmpty else { throw RouteFileImportError.noRouteGeometry }
        let worker = await makeRouteFileImportWorker(modelContainer: modelContainer)
        let result = try await inBackground(priority: .utility) {
            try await worker.importTracks(parsedDTOs, configuration: duplicate.configuration,
                                          shouldPause: { false })
        }
        guard result.routeCount > 0 else { throw RouteFileImportError.noRoutesImportedForSelectedDate }
        if let fingerprint = duplicate.fingerprint {
            try RouteFileImportStore.fingerprintLedger.record(ImportFingerprintRecord(
                digest: fingerprint.digest,
                byteCount: fingerprint.byteCount,
                originalFileName: duplicate.originalFileName,
                checkpointID: UUID(),
                completedAt: .now
            ))
        }
        removeFailedImport(id, deleteFile: true)
        NotificationCenter.default.post(name: .movesLocationSamplesDidChange, object: nil)
        NotificationCenter.default.post(name: .movesImportedRouteDataDidChange, object: nil)
    }

    func discardFailedImport(_ id: UUID) {
        removeFailedImport(id, deleteFile: true)
    }

    func retryFailedImport(_ id: UUID) {
        guard let item = importCoordinator.recoveryItems.first(where: { $0.id == id }) else { return }
        let urls = item.source.sourceIdentifiers.map(URL.init(fileURLWithPath:))
        guard !urls.isEmpty else { return }
        // A retry supersedes the current recovery record. If it fails again, start() writes
        // one fresh record, keeping the sidebar count one-per-unresolved-import.
        try? importCoordinator.removeRecovery(id: id)
        failedImports.removeAll { $0.id == id }
        RouteFileImportStore.failedImports = failedImports
        start(urls: urls, configuration: item.configuration)
    }

    func locateFailedImport(_ id: UUID, at url: URL) {
        let source = ImportJobSourceMetadata(
            originalFileNames: [url.lastPathComponent], sourceIdentifiers: [url.path]
        )
        if var item = importCoordinator.recoveryItems.first(where: { $0.id == id }) {
            item.source = source
            item.stagedPath = url.path
            item.updatedAt = .now
            try? importCoordinator.updateRecovery(item)
        }
        if let index = failedImports.firstIndex(where: { $0.id == id }) {
            failedImports[index].source = source
            failedImports[index].stagedPath = url.path
            RouteFileImportStore.failedImports = failedImports
        }
    }

    private func importTracks(
        _ tracks: [ImportedRouteTrack],
        configuration: RouteFileImportConfiguration,
        context: ModelContext,
        repository: SwiftDataTimelineRepository
    ) async throws -> (routeCount: Int, sampleCount: Int) {
        var routeCount = 0
        var sampleCount = 0
        var previousImportedMove: MoveSegment?
        let chronologicalTracks = tracks.sorted {
            ($0.locations.first?.timestamp ?? .distantFuture) < ($1.locations.first?.timestamp ?? .distantFuture)
        }
        for track in chronologicalTracks where track.locations.count >= 2 {
            try Task.checkCancellation()
            if configuration.existingDataPolicy == .skipDate,
               try hasExistingData(for: track.locations, in: context) {
                previousImportedMove = nil
                continue
            }

            let mode = configuration.mappingMode == .dedicatedTransport
                ? configuration.dedicatedTransportMode
                : (configuration.mappingMode == .raw ? .unknown : track.transportMode)
            var chunks = [track.locations]
            if configuration.existingDataPolicy == .expandAroundExisting {
                chunks = try expandedImportChunks(for: track.locations, in: context)
            } else if configuration.existingDataPolicy == .overwriteExisting {
                try removeExistingData(overlapping: track.locations, in: context)
            }
            let importsWholeTrack = chunks.count == 1
                && chunks.first?.count == track.locations.count

            var lastMoveInTrack: MoveSegment?
            for (chunkIndex, chunk) in chunks.enumerated() where chunk.count >= 2 {
                await Task.yield()
                let precedingVisit = importsWholeTrack && chunkIndex == 0 && track.startsAfterVisitGap
                    ? previousImportedMove?.endPlace
                    : nil
                let move = try repository.importRouteTrack(
                    locations: chunk,
                    source: .fileRouteImport,
                    transportMode: mode,
                    resolvePlaceNames: false,
                    continuingFrom: precedingVisit
                )
                if let move {
                    if configuration.mappingMode != .raw {
                        _ = await RoadRouteMatcher.matchedCoordinates(for: move)
                    }
                    routeCount += 1
                    sampleCount += chunk.count
                    lastMoveInTrack = move
                }
            }
            previousImportedMove = importsWholeTrack ? lastMoveInTrack : nil
        }
        return (routeCount, sampleCount)
    }

    private func prepareWorkingFile(
        _ sourceURL: URL,
        persisted: PersistedRouteFileImport
    ) throws -> (url: URL, removeAfterImport: Bool) {
        guard !(persisted.filesAreStaged ?? true) else {
            return (sourceURL, false)
        }

        let matchingRoot = (persisted.accessRoots ?? [])
            .filter { root in
                sourceURL.path == root.path || sourceURL.path.hasPrefix(root.path + "/")
            }
            .max { $0.path.count < $1.path.count }
        let originalRootURL = matchingRoot.map { URL(fileURLWithPath: $0.path) }
        var resolvedRootURL = originalRootURL
        if let bookmarkData = matchingRoot?.bookmarkData {
            var isStale = false
#if os(macOS)
            let resolutionOptions: URL.BookmarkResolutionOptions = .withSecurityScope
#else
            let resolutionOptions: URL.BookmarkResolutionOptions = []
#endif
            resolvedRootURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: resolutionOptions,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        }

        let accessedRoot = resolvedRootURL ?? sourceURL
        let didAccess = accessedRoot.startAccessingSecurityScopedResource()
        defer { if didAccess { accessedRoot.stopAccessingSecurityScopedResource() } }

        let accessibleSource: URL
        if let matchingRoot, let resolvedRootURL, sourceURL.path != matchingRoot.path {
            let relativePath = String(sourceURL.path.dropFirst(matchingRoot.path.count + 1))
            accessibleSource = resolvedRootURL.appendingPathComponent(relativePath)
        } else {
            accessibleSource = resolvedRootURL ?? sourceURL
        }

        let stagingDirectory = RouteFileImportStore.stagingDirectory
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let safeName = sourceURL.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let destination = stagingDirectory.appendingPathComponent("current-\(UUID().uuidString)-\(safeName)")
        do {
            try FileManager.default.copyItem(at: accessibleSource, to: destination)
        } catch {
            throw RouteImportAcquisitionError.sourceUnavailable(sourceURL.path)
        }
        return (destination, true)
    }

    private func retainFailureReport(for persisted: PersistedRouteFileImport) {
        let entries = persisted.failureEntries ?? []
        guard !entries.isEmpty else { return }
        let id = persisted.jobID ?? UUID()
        let displayName = importCoordinator.jobs.first(where: { $0.id == persisted.jobID })?.displayName
            ?? "Route file import"
        let report = RouteFileFailureReport(
            id: id,
            displayName: displayName,
            attemptedFileCount: persisted.importedFileCount,
            entries: entries
        )
        failureReports.removeAll { $0.id == id }
        failureReports.insert(report, at: 0)
        failureReports = Array(failureReports.prefix(10))
        RouteFileImportStore.failureReports = failureReports
    }

    @discardableResult
    private func quarantineFailedImport(
        _ url: URL,
        configuration: RouteFileImportConfiguration,
        originalFileName: String,
        sourceIdentifier: String,
        reason: String,
        kind: ImportRecoveryKind
    ) throws -> RouteFileFailureEntry {
        let entry = RouteFileFailureEntry(
            fileName: originalFileName,
            sourceIdentifier: sourceIdentifier,
            reason: reason
        )
        guard !failedImports.contains(where: { $0.sourceImportIdentifier == sourceIdentifier }) else {
            return entry
        }

        let id = UUID()
        let storedFileName = id.uuidString + "-" + originalFileName
        let destination = RouteFileImportStore.failedImportsDirectory
            .appendingPathComponent(storedFileName)
        try FileManager.default.copyItem(at: url, to: destination)
        let failedImport = FailedRouteImport(
            id: id,
            originalFileName: originalFileName,
            storedFileName: storedFileName,
            sourceImportIdentifier: sourceIdentifier,
            createdAt: .now,
            reason: reason,
            configuration: configuration,
            kind: kind
        )
        failedImports.append(failedImport)
        RouteFileImportStore.failedImports = failedImports
        try? importCoordinator.addRecovery(ImportRecoveryItem(
            id: failedImport.id, displayName: failedImport.originalFileName,
            originalFileName: failedImport.originalFileName,
            source: ImportJobSourceMetadata(originalFileNames: [failedImport.originalFileName], sourceIdentifiers: [sourceIdentifier]),
            stagedPath: destination.path, configuration: configuration, kind: kind,
            reason: failedImport.reason, createdAt: failedImport.createdAt
        ))
        return entry
    }

    private func quarantineDuplicate(
        _ url: URL,
        originalFileName: String,
        sourceIdentifier: String,
        reason: String,
        fingerprint: ImportFingerprintRecord,
        priorImport: ImportFingerprintRecord,
        configuration: RouteFileImportConfiguration
    ) throws {
        let id = UUID()
        let storedFileName = id.uuidString + "-" + originalFileName
        let destination = RouteFileImportStore.duplicateCandidatesDirectory
            .appendingPathComponent(storedFileName)
        try FileManager.default.copyItem(at: url, to: destination)
        let source = ImportJobSourceMetadata(
            originalFileNames: [originalFileName],
            sourceIdentifiers: [sourceIdentifier]
        )
        let recovery = ImportRecoveryItem(
            id: id,
            displayName: originalFileName,
            originalFileName: originalFileName,
            source: source,
            stagedPath: destination.path,
            configuration: configuration,
            kind: .duplicate,
            reason: reason,
            fingerprint: ImportFingerprintRecord(
                digest: fingerprint.digest,
                byteCount: fingerprint.byteCount,
                originalFileName: priorImport.originalFileName,
                checkpointID: priorImport.checkpointID,
                completedAt: priorImport.completedAt
            )
        )
        try importCoordinator.addRecovery(recovery)
        failedImports.append(FailedRouteImport(
            id: id,
            originalFileName: originalFileName,
            storedFileName: storedFileName,
            sourceImportIdentifier: sourceIdentifier,
            createdAt: recovery.createdAt,
            reason: reason,
            configuration: configuration,
            kind: .duplicate,
            fingerprint: recovery.fingerprint,
            source: source,
            stagedPath: destination.path
        ))
        RouteFileImportStore.failedImports = failedImports
    }

    private func removeFailedImport(_ id: UUID, deleteFile: Bool) {
        let failedImport = recoveryItemsForDisplay.first(where: { $0.id == id })
        if deleteFile, let failedImport {
            let url = failedImport.stagedPath.map(URL.init(fileURLWithPath:))
                ?? RouteFileImportStore.failedImportsDirectory.appendingPathComponent(failedImport.storedFileName)
            try? FileManager.default.removeItem(at: url)
        }
        failedImports.removeAll { $0.id == id }
        RouteFileImportStore.failedImports = failedImports
        try? importCoordinator.removeRecovery(id: id)
    }

    private func retarget(
        _ tracks: [ImportedRouteTrack],
        to targetDate: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [ImportedRouteTrack] {
        guard let earliest = tracks.flatMap(\.locations).map(\.timestamp).min(),
              let targetNoon = calendar.date(byAdding: .hour, value: 12, to: calendar.startOfDay(for: targetDate)) else {
            return ImportedRouteTrackSegmentation.split(tracks)
        }
        let offset = targetNoon.timeIntervalSince(earliest)
        return tracks.map { track in
            ImportedRouteTrack(
                locations: track.locations.map { location in
                    CLLocation(
                        coordinate: location.coordinate,
                        altitude: location.altitude,
                        horizontalAccuracy: location.horizontalAccuracy,
                        verticalAccuracy: location.verticalAccuracy,
                        course: location.course,
                        speed: location.speed,
                        timestamp: location.timestamp.addingTimeInterval(offset)
                    )
                },
                transportMode: track.transportMode,
                hasOriginalTimestamps: true,
                startsAfterVisitGap: track.startsAfterVisitGap
            )
        }
    }

    private static func originalFileName(fromStagedName name: String) -> String {
        guard name.count > 37 else { return name }
        let separatorIndex = name.index(name.startIndex, offsetBy: 36)
        let possibleUUID = String(name[..<separatorIndex])
        guard UUID(uuidString: possibleUUID) != nil,
              name[separatorIndex] == "-" else { return name }
        return String(name[name.index(after: separatorIndex)...])
    }

    private func hasExistingData(for locations: [CLLocation], in context: ModelContext) throws -> Bool {
        guard let start = locations.map(\.timestamp).min(),
              let end = locations.map(\.timestamp).max() else { return false }
        let dayStart = Calendar.current.startOfDay(for: start)
        let dayEnd = Calendar.current.startOfDay(for: end)
        let predicate = #Predicate<DayTimeline> { day in
            day.dayStart >= dayStart && day.dayStart <= dayEnd
        }
        return try context.fetch(FetchDescriptor(predicate: predicate)).contains(where: { $0.hasRecordedActivity })
    }

    private func expandedImportChunks(for locations: [CLLocation], in context: ModelContext) throws -> [[CLLocation]] {
        guard let start = locations.map(\.timestamp).min(),
              let end = locations.map(\.timestamp).max() else { return [] }
        let predicate = #Predicate<MoveSegment> { move in
            move.startDate <= end && move.endDate >= start
        }
        let intervals = try context.fetch(FetchDescriptor(predicate: predicate)).map { ($0.startDate, $0.endDate) }
        let available = locations.filter { location in
            !intervals.contains { location.timestamp >= $0.0 && location.timestamp <= $0.1 }
        }
        guard !available.isEmpty else { return [] }
        var chunks: [[CLLocation]] = [[]]
        for location in available {
            if let previous = chunks.last?.last,
               location.timestamp.timeIntervalSince(previous.timestamp) > 10 * 60 {
                chunks.append([])
            }
            chunks[chunks.count - 1].append(location)
        }
        return chunks.filter { $0.count >= 2 }
    }

    private func removeExistingData(overlapping locations: [CLLocation], in context: ModelContext) throws {
        guard let start = locations.map(\.timestamp).min(), let end = locations.map(\.timestamp).max() else { return }
        let movePredicate = #Predicate<MoveSegment> { move in
            move.startDate <= end && move.endDate >= start
        }
        let samplePredicate = #Predicate<LocationSample> { sample in
            sample.timestamp >= start && sample.timestamp <= end
        }
        let moves = try context.fetch(FetchDescriptor(predicate: movePredicate))
        let samples = try context.fetch(FetchDescriptor(predicate: samplePredicate))
        moves.forEach(context.delete)
        samples.forEach(context.delete)
        try context.save()
    }

    private func geocodeImportedPlaces(in context: ModelContext) async throws {
        let places: [VisitPlace]
        do {
            let importedSource = LocationSampleSource.fileRouteImport.rawValue
            let samplePredicate = #Predicate<LocationSample> { sample in
                sample.sourceRawValue == importedSource
            }
            let importedSampleMoveIDs = Set(try context.fetch(FetchDescriptor(predicate: samplePredicate))
                .compactMap { $0.moveSegment?.id })
            let movePredicate = #Predicate<MoveSegment> { move in
                importedSampleMoveIDs.contains(move.id)
            }
            let importedMoveIDs = Set(try context.fetch(FetchDescriptor(predicate: movePredicate)).map(\.id))
            let placePredicate = #Predicate<VisitPlace> { place in
                place.horizontalAccuracy <= 180
            }
            places = try context.fetch(FetchDescriptor(predicate: placePredicate)).filter { place in
                let hasImportedMove = place.dayTimeline?.moves.contains { importedMoveIDs.contains($0.id) } == true
                let hasLabel = !(place.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    || !(place.autoLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                return hasImportedMove && !hasLabel
            }
        } catch {
            return
        }

        guard !places.isEmpty else {
            importProgressText = "No place names need geocoding"
            return
        }

        let resolver = CLGeocoderPlaceNameResolver()
        var labeledPlaceCount = 0
        defer {
            if labeledPlaceCount > 0 {
                try? context.save()
            }
        }
        for (index, place) in places.enumerated() {
            if index > 0 {
                try? await Task.sleep(for: .milliseconds(1_500))
            }
            try Task.checkCancellation()
            if shouldPause { throw RouteFileImportError.paused }
            importProgressText = "Naming place \(index + 1) of \(places.count) (rate-limited)"
            if let name = await resolver.resolveName(for: place.coordinate) {
                place.autoLabel = name
                labeledPlaceCount += 1
                if labeledPlaceCount.isMultiple(of: 100) {
                    try? context.save()
                    await Task.yield()
                }
            }
        }
    }

    private enum RouteFileImportError: LocalizedError {
        case noFiles, paused, invalidArchive
        case noRouteGeometry
        case noRoutesImportedForSelectedDate

        var errorDescription: String? {
            switch self {
            case .noFiles:
                "No supported route files were found."
            case .paused:
                ""
            case .invalidArchive:
                "The ZIP archive could not be opened."
            case .noRouteGeometry:
                "The saved file no longer contains readable route geometry."
            case .noRoutesImportedForSelectedDate:
                "No route was imported for that date. The selected date may already contain timeline data under the original import policy."
            }
        }
    }

    // Kept for compatibility with callers from older screens. All entry points use the same
    // configuration-driven route import pipeline, including the automatic folder importer.
    func importFiles(
        urls: [URL],
        configuration: RouteFileImportConfiguration = .init()
    ) async {
        start(urls: urls, configuration: configuration)
        await importTask?.value
    }

    static func loadDroppedURLs(from providers: [NSItemProvider]) async -> [URL] {
        await withTaskGroup(of: URL?.self, returning: [URL].self) { group in
            for provider in providers {
                group.addTask {
                    await Self.loadDroppedURL(from: provider)
                }
            }

            var urls: [URL] = []
            for await url in group {
                if let url { urls.append(url) }
            }
            return urls
        }
    }

    private static func loadDroppedURL(from provider: NSItemProvider) async -> URL? {
        if let sourceURL = await loadDroppedFileURL(from: provider) {
            return copyDroppedItem(at: sourceURL)
        }

        // File providers do not consistently advertise `public.file-url`. Finder,
        // iCloud Drive, and third-party providers can instead vend only the file's
        // content type. Try every representation that the provider offers and copy
        // it while the temporary representation is still valid.
        for typeIdentifier in provider.registeredTypeIdentifiers where typeIdentifier != UTType.fileURL.identifier {
            if let url = await loadDroppedFileRepresentation(
                from: provider,
                typeIdentifier: typeIdentifier
            ) {
                return url
            }
        }

        return nil
    }

    private static func loadDroppedFileRepresentation(
        from provider: NSItemProvider,
        typeIdentifier: String
    ) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(
                forTypeIdentifier: typeIdentifier
            ) { url, _ in
                continuation.resume(returning: url.flatMap(copyDroppedItem(at:)))
            }
        }
    }

    private static func loadDroppedFileURL(from provider: NSItemProvider) async -> URL? {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            provider.loadItem(
                forTypeIdentifier: UTType.fileURL.identifier,
                options: nil
            ) { item, _ in
                let url: URL?
                if let itemURL = item as? URL {
                    url = itemURL
                } else if let itemURL = item as? NSURL {
                    url = itemURL as URL
                } else if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let path = item as? String {
                    url = URL(string: path).flatMap { $0.isFileURL ? $0 : nil }
                        ?? URL(fileURLWithPath: path)
                } else {
                    url = nil
                }
                continuation.resume(returning: url)
            }
        }
    }

    nonisolated static func copyDroppedItem(at sourceURL: URL) -> URL? {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let dropDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MovesDrop-\(UUID().uuidString)", isDirectory: true)
        let fileName = sourceURL.lastPathComponent.isEmpty
            ? UUID().uuidString
            : sourceURL.lastPathComponent
        let destination = dropDirectory.appendingPathComponent(fileName)

        do {
            try FileManager.default.createDirectory(
                at: dropDirectory,
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: sourceURL, to: destination)
            return destination
        } catch {
            return nil
        }
    }

    private func loadTracks(from url: URL) throws -> [ImportedRouteTrack] {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data = try Data(contentsOf: url)
        let lowercasedName = url.lastPathComponent.lowercased()
        if lowercasedName.hasSuffix(".gpx") || lowercasedName.hasSuffix(".tcx") || lowercasedName.hasSuffix(".kml") {
            return try XMLRouteTrackParser.parse(data: data, fileName: url.lastPathComponent)
        }

        if lowercasedName.hasSuffix(".geojson") || lowercasedName.hasSuffix(".json") {
            return try GeoJSONRouteTrackParser.parse(data: data, fileName: url.lastPathComponent)
        }

        // Last resort: try XML first, then GeoJSON.
        if let xmlTracks = try? XMLRouteTrackParser.parse(data: data, fileName: url.lastPathComponent),
           !xmlTracks.isEmpty {
            return xmlTracks
        }
        if let geoJSONTracks = try? GeoJSONRouteTrackParser.parse(data: data, fileName: url.lastPathComponent),
           !geoJSONTracks.isEmpty {
            return geoJSONTracks
        }

        throw NSError(
            domain: "Moves.RouteFileImport",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Unsupported route format in \(url.lastPathComponent)."]
        )
    }
}

private enum RouteWatchFolderStore {
    static let bookmarkKey = "Moves.routeWatchFolder.bookmark"
    static let folderNameKey = "Moves.routeWatchFolder.name"
    static let enabledKey = "Moves.routeWatchFolder.enabled"
    static let processedFilesKey = "Moves.routeWatchFolder.processedFiles"

    static var bookmarkData: Data? {
        get { UserDefaults.standard.data(forKey: bookmarkKey) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: bookmarkKey)
            } else {
                UserDefaults.standard.removeObject(forKey: bookmarkKey)
            }
        }
    }

    static var folderName: String? {
        get { UserDefaults.standard.string(forKey: folderNameKey) }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue, forKey: folderNameKey)
            } else {
                UserDefaults.standard.removeObject(forKey: folderNameKey)
            }
        }
    }

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var processedFiles: [String: String] {
        get {
            guard let data = UserDefaults.standard.data(forKey: processedFilesKey),
                  let value = try? JSONDecoder().decode([String: String].self, from: data) else {
                return [:]
            }
            return value
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            UserDefaults.standard.set(data, forKey: processedFilesKey)
        }
    }

    static var isConfigured: Bool {
        bookmarkData != nil && isEnabled
    }

    static func clear() {
        bookmarkData = nil
        folderName = nil
        isEnabled = false
        processedFiles = [:]
    }
}

@MainActor
final class RouteWatchFolderManager: ObservableObject {
    @Published private(set) var isScanning = false
    @Published private(set) var lastScanAt: Date?
    @Published private(set) var lastImportedFileCount = 0
    @Published private(set) var lastErrorMessage: String?

    private let importer: RouteFileImporter
    private var scanTask: Task<Void, Never>?

    var isEnabled: Bool {
        RouteWatchFolderStore.isEnabled
    }

    var folderName: String? {
        RouteWatchFolderStore.folderName
    }

    init(importer: RouteFileImporter) {
        self.importer = importer
    }

    func selectFolder(_ url: URL) {
        guard let bookmark = makeBookmark(for: url) else {
            lastErrorMessage = "Moves could not remember access to that folder. Please choose it again."
            return
        }
        RouteWatchFolderStore.bookmarkData = bookmark
        RouteWatchFolderStore.folderName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        RouteWatchFolderStore.isEnabled = true
        RouteWatchFolderStore.processedFiles = [:]
        lastErrorMessage = nil
        RouteWatchFolderBackgroundTask.schedule()
        scanIfNeeded()
    }

    func setEnabled(_ enabled: Bool) {
        RouteWatchFolderStore.isEnabled = enabled
        if enabled {
            RouteWatchFolderBackgroundTask.schedule()
            scanIfNeeded()
        } else {
            RouteWatchFolderBackgroundTask.cancel()
        }
    }

    func clearFolder() {
        scanTask?.cancel()
        scanTask = nil
        RouteWatchFolderStore.clear()
        lastErrorMessage = nil
        RouteWatchFolderBackgroundTask.cancel()
    }

    func scanIfNeeded() {
        guard scanTask == nil else { return }
        scanTask = Task { [weak self] in
            await self?.scan()
            await MainActor.run { [weak self] in
                self?.scanTask = nil
            }
        }
    }

    func scan() async {
        guard RouteWatchFolderStore.isConfigured else { return }
        guard !isScanning else { return }
        guard !importer.isImporting else {
            RouteWatchFolderBackgroundTask.schedule()
            return
        }

        isScanning = true
        lastErrorMessage = nil
        defer {
            isScanning = false
            lastScanAt = .now
            RouteWatchFolderBackgroundTask.schedule()
        }

        guard let folder = resolveFolder() else {
            lastErrorMessage = "The watch folder is no longer available. Choose it again in Settings."
            return
        }

        let didAccess = folder.startAccessingSecurityScopedResource()
        defer {
            if didAccess { folder.stopAccessingSecurityScopedResource() }
        }

        do {
            let discoveredFiles = try discoverFiles(in: folder)
            let processed = RouteWatchFolderStore.processedFiles
            let newFiles = discoveredFiles.filter { processed[$0.relativePath] != $0.signature }
            guard !newFiles.isEmpty else {
                lastImportedFileCount = 0
                return
            }

            try Task.checkCancellation()
            let urls = newFiles.map(\.url)
            guard importer.start(urls: urls, configuration: RouteFileImportConfiguration()) else {
                lastErrorMessage = importer.lastErrorMessage ?? "The route files could not be added to the import queue."
                return
            }
            await importer.resumeAndWait()

            guard importer.state == .completed else {
                lastErrorMessage = importer.lastErrorMessage ?? "The watch-folder import did not complete."
                return
            }

            var updated = processed
            for file in newFiles {
                updated[file.relativePath] = file.signature
            }
            let livePaths = Set(discoveredFiles.map(\.relativePath))
            updated = updated.filter { livePaths.contains($0.key) }
            RouteWatchFolderStore.processedFiles = updated
            lastImportedFileCount = newFiles.count
        } catch is CancellationError {
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private struct DiscoveredFile {
        let url: URL
        let relativePath: String
        let signature: String
    }

    private func resolveFolder() -> URL? {
        guard let data = RouteWatchFolderStore.bookmarkData else { return nil }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        if isStale, let refreshed = makeBookmark(for: url) {
            RouteWatchFolderStore.bookmarkData = refreshed
        }
        return url
    }

    private func makeBookmark(for url: URL) -> Data? {
        (try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )) ?? (try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ))
    }

    private func discoverFiles(in folder: URL) throws -> [DiscoveredFile] {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: folder,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .fileSizeKey,
                .contentModificationDateKey,
                .fileResourceIdentifierKey
            ],
            options: [.skipsHiddenFiles]
        ) else {
            throw RouteImportAcquisitionError.sourceUnavailable(folder.path)
        }

        return try enumerator.compactMap { item -> DiscoveredFile? in
            guard let url = item as? URL,
                  supportedRouteFile(url) else { return nil }

            let values = try url.resourceValues(forKeys: [
                .isRegularFileKey,
                .fileSizeKey,
                .contentModificationDateKey,
                .fileResourceIdentifierKey
            ])
            guard values.isRegularFile == true else { return nil }
            let relativePath = url.path.replacingOccurrences(of: folder.path + "/", with: "")
            let resourceIdentifier = values.fileResourceIdentifier.map { String(describing: $0) } ?? ""
            let size = values.fileSize ?? 0
            let modified = values.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            return DiscoveredFile(
                url: url,
                relativePath: relativePath,
                signature: resourceIdentifier + "|" + String(size) + "|" + String(modified)
            )
        }
        .sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    private func supportedRouteFile(_ url: URL) -> Bool {
        ["gpx", "tcx", "kml", "geojson", "json", "zip"].contains(url.pathExtension.lowercased())
    }
}

struct RouteWatchFolderSettingsView: View {
    @EnvironmentObject private var manager: RouteWatchFolderManager
    @State private var isPickingFolder = false
    @State private var isConfirmingRemoval = false

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { manager.isEnabled },
            set: { manager.setEnabled($0) }
        )
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                RouteWatchFolderSettingsCard(title: "Watch folder") {
                    Toggle("Automatically import new route files", isOn: enabledBinding)
                        .disabled(manager.folderName == nil)

                    Text("Moves keeps the original phone samples, adds detailed GPS files, and prefers the imported route when displaying the move.")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)

                    RouteWatchFolderSettingsActionRow(
                        title: manager.folderName == nil ? "Choose iCloud folder" : "Change folder",
                        systemImage: "folder.badge.plus",
                        isDisabled: manager.isScanning
                    ) {
                        isPickingFolder = true
                    }

                    if let folderName = manager.folderName {
                        Label(folderName, systemImage: "folder.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(MovesPalette.routeTracking)

                        if let lastScanAt = manager.lastScanAt {
                            Text("Last scan: \(lastScanAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if manager.lastImportedFileCount > 0 {
                            Text("Imported \(manager.lastImportedFileCount) new route file(s).")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        }

                        RouteWatchFolderSettingsActionRow(
                            title: manager.isScanning ? "Scanning…" : "Scan now",
                            systemImage: "arrow.clockwise",
                            isDisabled: manager.isScanning
                        ) {
                            manager.scanIfNeeded()
                        }

                        Button("Forget this folder", role: .destructive) {
                            isConfirmingRemoval = true
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if let error = manager.lastErrorMessage {
                        Text(error)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                RouteWatchFolderSettingsCard(title: "How it works") {
                    Text("The folder is scanned when Moves becomes active and opportunistically in the background. iOS may delay background scans, so imports are automatic but not necessarily immediate.")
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
        .navigationTitle("Automatic Route Import")
        .platformInlineNavigationTitle()
        .fileImporter(
            isPresented: $isPickingFolder,
            allowedContentTypes: [.folder]
        ) { result in
            if case .success(let url) = result {
                manager.selectFolder(url)
            }
        }
        .confirmationDialog(
            "Forget watch folder?",
            isPresented: $isConfirmingRemoval,
            titleVisibility: .visible
        ) {
            Button("Forget Folder", role: .destructive) {
                manager.clearFolder()
            }
            Button(role: .cancel) {}
        } message: {
            Text("Moves will stop scanning this folder. Already imported timeline data will remain.")
        }
    }
}

private struct RouteWatchFolderSettingsCard<Content: View>: View {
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

private struct RouteWatchFolderSettingsActionRow: View {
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

struct RouteFileImportOptionsView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var configuration: RouteFileImportConfiguration
    @AppStorage(RouteImportSizeLimit.defaultsKey)
    private var maximumFileMegabytes = RouteImportSizeLimit.standard.rawValue
#if os(macOS)
    @AppStorage(RouteFileImportPreferenceKey.showsMacMenuBarStatus)
    private var showsImportStatusInMenuBar = true
#endif
    let actionTitle: String
    let actionSystemImage: String
    let continueAction: () -> Void

    init(
        configuration: Binding<RouteFileImportConfiguration>,
        actionTitle: String = "Choose files, folder, or ZIP",
        actionSystemImage: String = "folder.badge.plus",
        continueAction: @escaping () -> Void
    ) {
        _configuration = configuration
        self.actionTitle = actionTitle
        self.actionSystemImage = actionSystemImage
        self.continueAction = continueAction
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    RouteImportSourceNotice()

                    ImportOptionsCard(
                        title: "File preparation",
                        subtitle: "Choose how Moves uses temporary storage while importing.",
                        systemImage: "externaldrive"
                    ) {
                        VStack(spacing: 10) {
                            ForEach(RouteFileImportFileHandlingMode.allCases) { mode in
                                ImportOptionChoice(
                                    title: mode.title,
                                    description: fileHandlingDescription(for: mode),
                                    systemImage: fileHandlingSymbol(for: mode),
                                    isSelected: configuration.fileHandlingMode == mode
                                ) {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        configuration.fileHandlingMode = mode
                                    }
                                }
                            }
                        }
                    }

#if os(macOS)
                    ImportOptionsCard(
                        title: "Menu bar progress",
                        subtitle: "Keep import progress and controls available outside the Moves window.",
                        systemImage: "menubar.rectangle"
                    ) {
                        Toggle("Show import status in the menu bar", isOn: $showsImportStatusInMenuBar)
                            .toggleStyle(.switch)
                    }
#endif

                    ImportOptionsCard(
                        title: "Large files",
                        subtitle: "Google Location History (Records.json) is read piece by piece and has no limit. Very large GeoJSON files can run out of memory.",
                        systemImage: "doc.badge.ellipsis"
                    ) {
                        Picker("Largest file to import", selection: $maximumFileMegabytes) {
                            ForEach(RouteImportSizeLimit.allCases) { limit in
                                Text(limit.title).tag(limit.rawValue)
                            }
                        }
                    }

                    ImportOptionsCard(
                        title: "Route mapping",
                        subtitle: "Choose how imported coordinates become routes on your timeline.",
                        systemImage: "map"
                    ) {
                        VStack(spacing: 10) {
                            ForEach(RouteFileImportMappingMode.allCases) { mode in
                                ImportOptionChoice(
                                    title: mode.title,
                                    description: mappingDescription(for: mode),
                                    systemImage: mappingSymbol(for: mode),
                                    isSelected: configuration.mappingMode == mode
                                ) {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        configuration.mappingMode = mode
                                    }
                                }
                            }

                            if configuration.mappingMode == .dedicatedTransport {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Dedicated transport mode")
                                        .font(.subheadline.weight(.semibold))
                                    Picker("Transport mode", selection: $configuration.dedicatedTransportMode) {
                                        ForEach(TransportMode.allCases) { mode in
                                            Label(mode.title, systemImage: mode.symbolName).tag(mode)
                                        }
                                    }
                                    .pickerStyle(.menu)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .padding(.top, 2)
                            }
                        }
                    }

                    ImportOptionsCard(
                        title: "Existing data behaviour",
                        subtitle: "Choose what happens when imported times overlap your timeline.",
                        systemImage: "calendar"
                    ) {
                        VStack(spacing: 10) {
                            ForEach(RouteFileExistingDataPolicy.allCases) { policy in
                                ImportOptionChoice(
                                    title: policy.title,
                                    description: existingDataDescription(for: policy),
                                    systemImage: existingDataSymbol(for: policy),
                                    isSelected: configuration.existingDataPolicy == policy
                                ) {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        configuration.existingDataPolicy = policy
                                    }
                                }
                            }
                        }
                    }

                    Button {
                        continueAction()
                    } label: {
                        Label(actionTitle, systemImage: actionSystemImage)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(MovesPalette.routeTracking, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .shadow(color: MovesPalette.routeTracking.opacity(0.25), radius: 10, y: 5)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
                .padding(16)
            }
            .background {
                LinearGradient(
                    colors: [MovesPalette.backgroundTop, MovesPalette.backgroundBottom],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }
            .navigationTitle("Import Options")
            .platformInlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .cancel) { dismiss() }
                }
            }
        }
    }

    private func mappingDescription(for mode: RouteFileImportMappingMode) -> String {
        switch mode {
        case .automatic:
            "Uses the filename and route metadata to choose a mode. Detailed flight tracks keep their recorded path instead of becoming an arc."
        case .dedicatedTransport:
            "Treats every imported route as the selected mode while keeping the detailed path supplied by the file."
        case .raw:
            "Stores the original GPS points without road or flight map matching."
        }
    }

    private func fileHandlingDescription(for mode: RouteFileImportFileHandlingMode) -> String {
        switch mode {
        case .oneAtATime:
            "Copies one source file, imports it, then removes its temporary copy. Best for very large folders."
        case .stageAll:
            "Copies the full selection before importing. Uses more temporary space, but keeps the whole batch locally available. ZIP archives always use this mode."
        }
    }

    private func fileHandlingSymbol(for mode: RouteFileImportFileHandlingMode) -> String {
        switch mode {
        case .oneAtATime: "doc.badge.arrow.up"
        case .stageAll: "square.stack.3d.up"
        }
    }

    private func existingDataDescription(for policy: RouteFileExistingDataPolicy) -> String {
        switch policy {
        case .keepExistingData:
            "Keeps phone and other existing samples, adds the detailed route, and prefers the imported geometry for display."
        case .skipDate:
            "If a date has timeline data, the route is skipped."
        case .expandAroundExisting:
            "Existing move time ranges are excluded. Remaining points are imported as separate route chunks."
        case .overwriteExisting:
            "Existing moves and samples overlapping each imported route are removed before importing it."
        }
    }

    private func mappingSymbol(for mode: RouteFileImportMappingMode) -> String {
        switch mode {
        case .automatic: "wand.and.stars"
        case .dedicatedTransport: "airplane"
        case .raw: "point.3.connected.trianglepath.dotted"
        }
    }

    private func existingDataSymbol(for policy: RouteFileExistingDataPolicy) -> String {
        switch policy {
        case .keepExistingData: "arrow.triangle.branch"
        case .skipDate: "calendar.badge.exclamationmark"
        case .expandAroundExisting: "arrow.left.and.right"
        case .overwriteExisting: "arrow.triangle.2.circlepath"
        }
    }
}

private struct ImportOptionsCard<Content: View>: View {
    let title: String
    let subtitle: String
    let systemImage: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(MovesPalette.routeTracking)
                    .frame(width: 34, height: 34)
                    .background(MovesPalette.routeTracking.opacity(0.12), in: Circle())
            }

            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private struct RouteImportSourceNotice: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.orange)
                .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text("Keep your original files")
                    .font(.subheadline.weight(.semibold))

                Text("Moves transforms route data for your timeline and does not retain the original files. Your selected files are not modified; keep them separately if you may need their original structure or metadata.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.orange.opacity(0.25), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ImportOptionChoice: View {
    let title: String
    let description: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isSelected ? MovesPalette.routeTracking : .secondary)
                    .frame(width: 28, height: 28)
                    .background(
                        (isSelected ? MovesPalette.routeTracking : Color.secondary).opacity(0.12),
                        in: Circle()
                    )

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? MovesPalette.routeTracking : .secondary)
            }
            .padding(12)
            .background(
                isSelected ? MovesPalette.routeTracking.opacity(0.10) : Color.primary.opacity(0.045),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isSelected ? MovesPalette.routeTracking.opacity(0.45) : .clear, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
    }
}

enum RouteFileImportBackgroundTask {
    static let continuedTaskIdentifier = "\(RouteFileImportStore.taskIdentifier).continued"

    #if os(iOS)
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: RouteFileImportStore.taskIdentifier, using: nil) { task in
            handle(task)
        }
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: continuedTaskIdentifier, using: nil) { task in
                handle(task)
            }
        }
        #endif
    }

    static func schedule() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: RouteFileImportStore.taskIdentifier)
        guard RouteFileImportStore.state != nil else { return }
        let request = BGProcessingTaskRequest(identifier: RouteFileImportStore.taskIdentifier)
        // Route files are staged locally; waiting for network would make a resumable local
        // import less reliable. CloudKit synchronization remains independent of this task.
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Submits the iOS 26 continuous task for a long import explicitly started by the user.
    /// Returns false when the system cannot accept an immediate continuation, allowing the
    /// caller to keep the foreground execution path.
    #if !targetEnvironment(macCatalyst)
    @available(iOS 26.0, *)
    @discardableResult
    static func startUserInitiated() -> Bool {
        guard let state = RouteFileImportStore.state,
              state.state == .running,
              state.nextIndex < state.files.count else { return false }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: continuedTaskIdentifier)
        let request = BGContinuedProcessingTaskRequest(
            identifier: continuedTaskIdentifier,
            title: "Importing routes",
            subtitle: "Moves is importing your route files"
        )
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            return true
        } catch {
            return false
        }
    }
    #endif

    private static func handle(_ task: BGTask) {
        let work = Task.detached(priority: .utility) {
            do {
                let container = try await MainActor.run {
                    try MovesApp.makeModelContainer()
                }
                let execution = RouteFileImportExecution(modelContainer: container)
                task.expirationHandler = { Task { await execution.requestStop() } }
                let completed = await execution.run()
                task.setTaskCompleted(success: completed)
            } catch {
                task.setTaskCompleted(success: false)
            }
        }
        task.expirationHandler = { work.cancel() }
    }
    #else
    static func register() {}
    static func schedule() {}
    #endif
}

enum RouteWatchFolderBackgroundTask {
    static let taskIdentifier = "de.holgerkrupp.Moves.routeWatchFolder"

    #if os(iOS)
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            handle(task)
        }
    }

    static func schedule() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
        guard RouteWatchFolderStore.isConfigured else { return }
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
    }

    private static func handle(_ task: BGTask) {
        let work = Task { @MainActor in
            do {
                let container = try MovesApp.makeModelContainer()
                let coordinator = ImportCoordinator()
                let importer = RouteFileImporter(
                    modelContext: ModelContext(container),
                    importCoordinator: coordinator
                )
                coordinator.attach(routeFileImporter: importer)
                let watcher = RouteWatchFolderManager(importer: importer)
                await watcher.scan()
                task.setTaskCompleted(success: !Task.isCancelled)
            } catch {
                task.setTaskCompleted(success: false)
            }
        }
        task.expirationHandler = { work.cancel() }
    }
    #else
    static func register() {}
    static func schedule() {}
    static func cancel() {}
    #endif
}

/// Non-UI execution path used by BGProcessingTask and BGContinuedProcessingTask. The actor
/// boundary keeps parsing and SwiftData work off MainActor, while each completed file is saved
/// before the next one starts so termination is always resumable.
private actor RouteFileImportExecution {
    private let modelContainer: ModelContainer
    private var stopRequested = false

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
    }

    func requestStop() {
        stopRequested = true
    }

    func run() async -> Bool {
        guard var persisted = RouteFileImportStore.state,
              persisted.nextIndex < persisted.files.count else { return true }
        let worker = await makeRouteFileImportWorker(modelContainer: modelContainer)
        var dirtyAggregatePeriodKeys = Set<String>()
        do {
            persisted.state = .running
            RouteFileImportStore.state = persisted
            updateQueue(jobID: persisted.jobID) { job in
                job.state = .importing
                job.phase = .importing
                job.updatedAt = .now
            }
            while persisted.nextIndex < persisted.files.count {
                try Task.checkCancellation()
                guard !stopRequested else { throw ExecutionError.paused }
                let url = URL(fileURLWithPath: persisted.files[persisted.nextIndex])
                let parsedDTOs = try await Task.detached(priority: .utility) {
                    try Task.checkCancellation()
                    return try RouteTrackParserWorker.parse(url: url)
                }.value
                try Task.checkCancellation()
                guard !stopRequested else { throw ExecutionError.paused }
                if parsedDTOs.contains(where: { !$0.hasOriginalTimestamps }) {
                    persisted.failedFileCount = (persisted.failedFileCount ?? 0) + 1
                } else {
                    let result = try await worker.importTracks(
                        parsedDTOs,
                        configuration: persisted.configuration,
                        shouldPause: { [weak self] in
                            guard let self else { return true }
                            return await self.stopRequested
                        }
                    )
                    persisted.routeCount += result.routeCount
                    persisted.sampleCount += result.sampleCount
                    dirtyAggregatePeriodKeys.formUnion(result.dirtyAggregatePeriodKeys)
                }
                persisted.nextIndex += 1
                persisted.importedFileCount = persisted.nextIndex
                persisted.updatedAt = .now
                RouteFileImportStore.state = persisted
                updateQueue(jobID: persisted.jobID) { job in
                    job.state = .importing
                    job.phase = .importing
                    job.counters.completedItemCount = persisted.importedFileCount
                    job.counters.routeCount = persisted.routeCount
                    job.counters.sampleCount = persisted.sampleCount
                    job.counters.failedItemCount = persisted.failedFileCount ?? 0
                    job.updatedAt = .now
                }
            }
            persisted.state = .completed
            updateQueue(jobID: persisted.jobID) { job in
                job.state = .completed
                job.phase = nil
                job.counters.completedItemCount = job.counters.itemCount
                job.counters.routeCount = persisted.routeCount
                job.counters.sampleCount = persisted.sampleCount
                job.counters.failedItemCount = persisted.failedFileCount ?? 0
                job.updatedAt = .now
            }
            RouteFileImportStore.state = nil
            try? FileManager.default.removeItem(at: RouteFileImportStore.stagingDirectory)
            NotificationCenter.default.post(name: .movesLocationSamplesDidChange, object: nil)
            NotificationCenter.default.post(name: .movesImportedRouteDataDidChange, object: nil)
            if persisted.routeCount > 0 {
                #if os(iOS)
                ShareMapAggregateDirtyPeriods.mark(dirtyAggregatePeriodKeys)
                await ShareMapAggregateBuilder.refreshDirty(in: modelContainer)
                #endif
            }
            return true
        } catch ExecutionError.paused {
            persisted.state = .paused
            persisted.updatedAt = .now
            RouteFileImportStore.state = persisted
            updateQueue(jobID: persisted.jobID) { job in
                job.state = .paused
                job.updatedAt = .now
            }
            return false
        } catch is CancellationError {
            persisted.state = .paused
            persisted.updatedAt = .now
            RouteFileImportStore.state = persisted
            updateQueue(jobID: persisted.jobID) { job in
                job.state = .paused
                job.updatedAt = .now
            }
            return false
        } catch {
            persisted.state = .failed
            persisted.updatedAt = .now
            RouteFileImportStore.state = persisted
            updateQueue(jobID: persisted.jobID) { job in
                job.state = .failed
                job.lastError = ImportJobError(message: error.localizedDescription, isRecoverable: true, occurredAt: .now)
                job.updatedAt = .now
            }
            return false
        }
    }

    private func updateQueue(jobID: UUID?, _ update: (inout ImportJobRecord) -> Void) {
        guard let jobID else { return }
        try? ImportQueueStore().update(id: jobID, update)
    }

    private enum ExecutionError: Error {
        case paused
    }
}

struct RouteFileImportSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var importer: RouteFileImporter
    @State private var isShowingFileImporter = false
    @State private var importMessage = ""
    @State private var isShowingImportMessage = false
    @State private var importConfiguration = RouteFileImportConfiguration()
    @StateObject private var dataManager: ImportedRouteDataManager
    @State private var filterByDate = false
    @State private var filterStartDate = Calendar.current.date(byAdding: .month, value: -1, to: .now) ?? .now
    @State private var filterEndDate = Date.now
    @State private var selectedTransportMode = "all"
    @State private var isConfirmingRemoval = false
    @State private var removalMessage = ""
    @State private var isShowingRemovalMessage = false

    init(importer: RouteFileImporter, modelContext: ModelContext) {
        self.importer = importer
        _dataManager = StateObject(wrappedValue: ImportedRouteDataManager(modelContext: modelContext))
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                RouteImportCard(title: "Route Files") {
                    RouteImportActionRow(
                        title: importer.isImporting ? "Importing route files..." : "Import route files",
                        systemImage: "square.and.arrow.down",
                        isDisabled: importer.isImporting
                    ) {
                        isShowingFileImporter = true
                    }

                    if importer.state != .idle {
                        if let progress = importer.importProgress {
                            ProgressView(value: progress)
                                .tint(MovesPalette.routeTracking)
                        } else {
                            ProgressView()
                                .tint(MovesPalette.routeTracking)
                        }

                        if !importer.importProgressText.isEmpty {
                            Text(importer.importProgressText)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .foregroundStyle(.secondary)
                        }

                        HStack {
                            Button(importer.isImporting ? "Pause" : "Resume") {
                                importer.isImporting ? importer.pause() : importer.resume()
                            }
                            .disabled(importer.state == .completed)
                            Button("Restart") { importer.restart() }
                            Button("Stop Import", role: .destructive) { importer.cancel() }
                        }
                    }

                    Picker("Existing data", selection: $importConfiguration.existingDataPolicy) {
                        ForEach(RouteFileExistingDataPolicy.allCases) { policy in
                            Text(policy.title).tag(policy)
                        }
                    }

                    Text(existingDataDescription(for: importConfiguration.existingDataPolicy))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Picker("File preparation", selection: $importConfiguration.fileHandlingMode) {
                        ForEach(RouteFileImportFileHandlingMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    Text(importConfiguration.fileHandlingMode == .oneAtATime
                         ? "Uses only enough temporary space for the file currently being imported."
                         : "Copies the complete selection into temporary storage before importing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text("Supports individual files, folders, and ZIP archives. Duplicate points are merged automatically. Imports can continue in the background and resume after an interruption.")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)

                    NavigationLink {
                        FailedRouteImportsView(importer: importer)
                    } label: {
                        Label(
                            "Failed Imports & Reports",
                            systemImage: "calendar.badge.exclamationmark"
                        )
                    }
                    .buttonStyle(.bordered)

                    ImportedRouteDataManagementView(
                        manager: dataManager,
                        filterByDate: $filterByDate,
                        startDate: $filterStartDate,
                        endDate: $filterEndDate,
                        selectedTransportMode: $selectedTransportMode,
                        isConfirmingRemoval: $isConfirmingRemoval,
                        removalMessage: $removalMessage,
                        isShowingRemovalMessage: $isShowingRemovalMessage
                    )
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
        .navigationTitle("File Route Import")
        .platformInlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .fileImporter(
            isPresented: $isShowingFileImporter,
            allowedContentTypes: RouteFileImportContentTypes.allowed,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { @MainActor in
                    importer.start(urls: urls, configuration: importConfiguration)
                    await importer.resumeAndWait()
                    if let report = importer.lastReport {
                        importMessage = "Imported \(report.routeCount) route(s) from \(report.fileCount) file(s), covering \(report.sampleCount) GPS point(s)." + (report.failedFileCount > 0 ? " \(report.failedFileCount) file(s) need a target date in Failed Imports." : "")
                    } else {
                        importMessage = importer.lastErrorMessage ?? "No route data was imported."
                    }
                    isShowingImportMessage = true
                }
            case .failure(let error):
                importMessage = "File import failed: \(error.localizedDescription)"
                isShowingImportMessage = true
            }
        }
        .alert("File Route Import", isPresented: $isShowingImportMessage) {
        } message: {
            Text(importMessage)
        }
        .alert("Remove imported data?", isPresented: $isConfirmingRemoval) {
            Button("Remove", role: .destructive) {
                do {
                    try dataManager.remove(using: currentFilter)
                    removalMessage = "Removed the matching imported route data."
                } catch {
                    removalMessage = "Could not remove imported data: \(error.localizedDescription)"
                }
                isShowingRemovalMessage = true
            }
            Button(role: .cancel) {}
        } message: {
            Text("This removes imported GPS samples, route moves that contain no remaining samples, and their unused generated endpoint places. Empty imported days are removed too. Samples recorded on devices or from Health are kept.")
        }
        .alert("Imported Route Data", isPresented: $isShowingRemovalMessage) {
        } message: {
            Text(removalMessage)
        }
        .task {
            dataManager.refresh(using: currentFilter)
        }
        .onChange(of: filterByDate) { _, _ in refreshDataManagement() }
        .onChange(of: filterStartDate) { _, _ in refreshDataManagement() }
        .onChange(of: filterEndDate) { _, _ in refreshDataManagement() }
        .onChange(of: selectedTransportMode) { _, _ in refreshDataManagement() }
    }

    private var currentFilter: ImportedRouteDataFilter {
        ImportedRouteDataFilter(
            startDate: filterByDate ? Calendar.current.startOfDay(for: filterStartDate) : nil,
            endDate: filterByDate ? Calendar.current.date(bySettingHour: 23, minute: 59, second: 59, of: filterEndDate) : nil,
            transportMode: selectedTransportMode == "all" ? nil : TransportMode(rawValue: selectedTransportMode)
        )
    }

    private func refreshDataManagement() {
        dataManager.refresh(using: currentFilter)
    }

    private func existingDataDescription(for policy: RouteFileExistingDataPolicy) -> String {
        switch policy {
        case .keepExistingData:
            "Keeps phone and other existing samples, adds the detailed route, and prefers the imported geometry for display."
        case .skipDate:
            "If a date has timeline data, the route is skipped."
        case .expandAroundExisting:
            "Imports only the portions outside existing timeline data."
        case .overwriteExisting:
            "Removes overlapping timeline data before importing the route."
        }
    }
}

struct FailedRouteImportsView: View {
    @ObservedObject var importer: RouteFileImporter
    @State private var targetDates: [UUID: Date] = [:]
    @State private var message = ""
    @State private var isShowingMessage = false
    @State private var pendingDiscard: FailedRouteImport?
    @State private var locatingImport: FailedRouteImport?
    @State private var isExportingReport = false
    @State private var exportDocument: RouteFileFailureReportDocument?
    @State private var exportContentType: UTType = .plainText
    @State private var exportFilename = "moves-failed-files.txt"

    var body: some View {
        List {
            if importer.recoveryItemsForDisplay.isEmpty && importer.failureReports.isEmpty {
                ContentUnavailableView(
                    "No Import Recovery Items",
                    systemImage: "checkmark.circle",
                    description: Text("Files with duplicate content, ambiguous timestamps, or failures will appear here before they block the rest of an import.")
                )
            }

            RouteFileFailureReportsSection(
                reports: importer.failureReports,
                onExport: export
            )

            if !importer.recoveryItemsForDisplay.isEmpty {
                ForEach(importer.recoveryItemsForDisplay) { failedImport in
                    Section {
                        if failedImport.kind == .duplicate {
                            Button("Skip duplicate", systemImage: "forward.end") {
                                importer.skipDuplicate(failedImport.id)
                            }
                            Button {
                                importDuplicate(failedImport)
                            } label: {
                                if importer.resolvingFailedImportID == failedImport.id {
                                    HStack { ProgressView(); Text("Importing…") }
                                } else {
                                    Label("Import anyway", systemImage: "arrow.down.doc")
                                }
                            }
                            .disabled(importer.resolvingFailedImportID != nil)
                        } else if failedImport.kind == .needsInformation {
                            DatePicker(
                                "Target date",
                                selection: targetDateBinding(for: failedImport.id),
                                displayedComponents: .date
                            )

                            Button {
                                importFailed(failedImport)
                            } label: {
                                if importer.resolvingFailedImportID == failedImport.id {
                                    HStack {
                                        ProgressView()
                                        Text("Importing…")
                                    }
                                } else {
                                    Label("Import on selected date", systemImage: "calendar.badge.checkmark")
                                }
                            }
                            .disabled(importer.resolvingFailedImportID != nil)
                        }

                        if failedImport.kind == .needsInformation {
                            Button("Locate File", systemImage: "folder") {
                                locatingImport = failedImport
                            }
                            Button("Retry", systemImage: "arrow.clockwise") {
                                importer.retryFailedImport(failedImport.id)
                            }
                            .disabled(importer.isImporting)
                        }

                        Button(failedImport.kind == .duplicate ? "Discard candidate" : "Discard saved import", role: .destructive) {
                            pendingDiscard = failedImport
                        }
                        .disabled(importer.resolvingFailedImportID != nil)
                    } header: {
                        Text(failedImport.originalFileName)
                    } footer: {
                        Text(failedImport.reason)
                    }
                }
            }
        }
        .navigationTitle("Failed Imports")
        .platformInlineNavigationTitle()
        .alert("Failed Imports", isPresented: $isShowingMessage) {
        } message: {
            Text(message)
        }
        .confirmationDialog(
            "Discard this saved import?",
            isPresented: Binding(
                get: { pendingDiscard != nil },
                set: { if !$0 { pendingDiscard = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) {
                if let id = pendingDiscard?.id {
                    importer.discardFailedImport(id)
                }
                pendingDiscard = nil
            }
            Button(role: .cancel) { pendingDiscard = nil }
        } message: {
            Text("The saved candidate will be deleted. Existing timeline data is not changed.")
        }
        .fileImporter(
            isPresented: Binding(get: { locatingImport != nil }, set: { if !$0 { locatingImport = nil } }),
            allowedContentTypes: RouteFileImportContentTypes.allowed
        ) { result in
            if case .success(let url) = result, let item = locatingImport {
                importer.locateFailedImport(item.id, at: url)
            }
            locatingImport = nil
        }
        .fileExporter(
            isPresented: $isExportingReport,
            document: exportDocument,
            contentType: exportContentType,
            defaultFilename: exportFilename
        ) { result in
            if case .failure(let error) = result {
                message = error.localizedDescription
                isShowingMessage = true
            }
            exportDocument = nil
        }
    }

    private func targetDateBinding(for id: UUID) -> Binding<Date> {
        Binding(
            get: { targetDates[id] ?? .now },
            set: { targetDates[id] = $0 }
        )
    }

    private func importFailed(_ failedImport: FailedRouteImport) {
        let targetDate = targetDates[failedImport.id] ?? .now
        Task { @MainActor in
            do {
                try await importer.resolveFailedImport(failedImport.id, targetDate: targetDate)
                message = "Imported \(failedImport.originalFileName) on \(targetDate.formatted(date: .long, time: .omitted))."
            } catch {
                message = error.localizedDescription
            }
            isShowingMessage = true
        }
    }

    private func importDuplicate(_ duplicate: FailedRouteImport) {
        Task { @MainActor in
            do {
                try await importer.importDuplicate(duplicate.id)
                message = "Imported (duplicate.originalFileName) again by request."
            } catch {
                message = error.localizedDescription
            }
            isShowingMessage = true
        }
    }

    private func export(_ report: RouteFileFailureReport, as format: RouteFileFailureReportFormat) {
        exportDocument = RouteFileFailureReportDocument(data: report.exportData(format: format))
        exportContentType = format.contentType
        exportFilename = report.exportFilename(format: format)
        isExportingReport = true
    }
}

private struct RouteFileFailureReportRow: View {
    let report: RouteFileFailureReport
    let export: (RouteFileFailureReportFormat) -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(report.displayName)
                    .font(.body.weight(.medium))
                    .lineLimit(2)
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Menu("Export", systemImage: "square.and.arrow.up") {
                ForEach(RouteFileFailureReportFormat.allCases) { format in
                    Button(format.title) { export(format) }
                }
            }
        }
    }

    private var summary: String {
        let date = report.createdAt.formatted(date: .abbreviated, time: .shortened)
        return "\(report.entries.count) failed of \(report.attemptedFileCount) · \(date)"
    }
}

private struct RouteFileFailureReportsSection: View {
    let reports: [RouteFileFailureReport]
    let onExport: (RouteFileFailureReport, RouteFileFailureReportFormat) -> Void

    var body: some View {
        if !reports.isEmpty {
            Section {
                ForEach(reports) { report in
                    RouteFileFailureReportRow(report: report) { format in
                        onExport(report, format)
                    }
                }
            } header: {
                Text("Recent failed-file reports")
            } footer: {
                Text("Moves keeps the 10 most recent reports on this device.")
            }
        }
    }
}

struct ImportedRouteDataManagementView: View {
    @ObservedObject var manager: ImportedRouteDataManager
    @Binding var filterByDate: Bool
    @Binding var startDate: Date
    @Binding var endDate: Date
    @Binding var selectedTransportMode: String
    @Binding var isConfirmingRemoval: Bool
    @Binding var removalMessage: String
    @Binding var isShowingRemovalMessage: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("Manage Imported Data")
                .font(.headline)
            Toggle("Filter by date", isOn: $filterByDate)
            if filterByDate {
                DatePicker("From", selection: $startDate, displayedComponents: .date)
                DatePicker("To", selection: $endDate, displayedComponents: .date)
            }
            Picker("Transport", selection: $selectedTransportMode) {
                Text("All modes").tag("all")
                ForEach(TransportMode.allCases) { mode in
                    Text(mode.title).tag(mode.rawValue)
                }
            }
            Text("Matching imported samples: \(manager.report.sampleCount) · routes: \(manager.report.moveCount)")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
            Button("Remove matching imported data", role: .destructive) {
                isConfirmingRemoval = true
            }
            .disabled(manager.isRemoving || manager.report.sampleCount == 0)
        }
    }
}

private struct RouteImportCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)

            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface()
    }
}

private struct RouteImportActionRow: View {
    let title: String
    let systemImage: String
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(isDisabled ? .secondary : MovesPalette.routeTracking)

                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(isDisabled ? .secondary : .primary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }
}

enum RouteFileImportContentTypes {
    static let gpx = UTType(filenameExtension: "gpx")
        ?? UTType(importedAs: "de.holgerkrupp.moves.gpx", conformingTo: .xml)
    static let tcx = UTType(filenameExtension: "tcx")
        ?? UTType(importedAs: "de.holgerkrupp.moves.tcx", conformingTo: .xml)
    static let kml = UTType(filenameExtension: "kml")
        ?? UTType(importedAs: "de.holgerkrupp.moves.kml", conformingTo: .xml)
    static let geoJSON = UTType(filenameExtension: "geojson")
        ?? UTType(importedAs: "de.holgerkrupp.moves.geojson", conformingTo: .json)

    static let allowed: [UTType] = [
        .folder,
        UTType(filenameExtension: "zip") ?? .archive,
        .json,
        gpx,
        tcx,
        kml,
        geoJSON
    ]

}

struct RouteFileDropItem: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { receivedFile in
            guard let stagedURL = RouteFileImporter.copyDroppedItem(at: receivedFile.file) else {
                throw CocoaError(.fileReadUnknown)
            }
            return RouteFileDropItem(url: stagedURL)
        }
    }
}

#if false
struct ImportedRouteTrack {
    let locations: [CLLocation]
    let transportMode: TransportMode
    let hasOriginalTimestamps: Bool
    var startsAfterVisitGap: Bool = false
}

/// The parser boundary deliberately contains only value types.  In particular, CLLocation is
/// Foundation/UIKit state and must not cross the worker task boundary.
struct RouteTrackPointDTO: Sendable, Hashable {
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let timestamp: Date
}

struct RouteTrackDTO: Sendable {
    let points: [RouteTrackPointDTO]
    let transportMode: TransportMode
    let hasOriginalTimestamps: Bool
    var startsAfterVisitGap = false

    func makeImportedTrack() -> ImportedRouteTrack {
        ImportedRouteTrack(
            locations: points.compactMap { point in
                let coordinate = CLLocationCoordinate2D(
                    latitude: point.latitude,
                    longitude: point.longitude
                )
                guard CLLocationCoordinate2DIsValid(coordinate),
                      point.altitude.isFinite,
                      point.timestamp.timeIntervalSinceReferenceDate.isFinite else {
                    return nil
                }

                return CLLocation(
                    coordinate: coordinate,
                    altitude: point.altitude,
                    horizontalAccuracy: 5,
                    verticalAccuracy: point.altitude == 0 ? -1 : 5,
                    course: -1,
                    speed: -1,
                    timestamp: point.timestamp
                )
            },
            transportMode: transportMode,
            hasOriginalTimestamps: hasOriginalTimestamps,
            startsAfterVisitGap: startsAfterVisitGap
        )
    }
}

enum RouteTrackParserWorker {
    private static let pointChunkSize = 4_096

    static func parse(url: URL) throws -> [RouteTrackDTO] {
        let name = url.lastPathComponent
        let lowercasedName = name.lowercased()
        if lowercasedName.hasSuffix(".gpx") || lowercasedName.hasSuffix(".tcx") || lowercasedName.hasSuffix(".kml") {
            return try XMLRouteTrackParser.parse(url: url, fileName: name).flatMap {
                chunk(RouteTrackDTO(points: $0.locations.map {
                    RouteTrackPointDTO(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                                       altitude: $0.altitude, timestamp: $0.timestamp)
                }, transportMode: $0.transportMode, hasOriginalTimestamps: $0.hasOriginalTimestamps
                ))
            }
        }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        if lowercasedName.hasSuffix(".geojson") || lowercasedName.hasSuffix(".json") {
            return try GeoJSONRouteTrackParser.parse(data: data, fileName: name).flatMap { track in
                chunk(RouteTrackDTO(points: track.locations.map {
                    RouteTrackPointDTO(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                                       altitude: $0.altitude, timestamp: $0.timestamp)
                }, transportMode: track.transportMode, hasOriginalTimestamps: track.hasOriginalTimestamps,
                    startsAfterVisitGap: track.startsAfterVisitGap
                ))
            }
        }
        return []
    }

    private static func chunk(_ track: RouteTrackDTO) -> [RouteTrackDTO] {
        guard track.points.count > pointChunkSize else { return [track] }
        return stride(from: 0, to: track.points.count, by: pointChunkSize).compactMap { start in
            let end = min(start + pointChunkSize, track.points.count)
            guard end - start >= 2 else { return nil }
            return RouteTrackDTO(points: Array(track.points[start..<end]),
                                 transportMode: track.transportMode,
                                 hasOriginalTimestamps: track.hasOriginalTimestamps,
                                 startsAfterVisitGap: start == 0 && track.startsAfterVisitGap)
        }
    }
}

private enum ImportedRouteTrackSegmentation {
    static func split(_ tracks: [ImportedRouteTrack]) -> [ImportedRouteTrack] {
        var result: [ImportedRouteTrack] = []

        for track in tracks {
            let ordered = track.locations.sorted { $0.timestamp < $1.timestamp }
            guard ordered.count >= 2 else { continue }
            var current: [CLLocation] = [ordered[0]]

            for location in ordered.dropFirst() {
                if let previous = current.last, isVisitGap(from: previous, to: location) {
                    if current.count >= 2 {
                        result.append(ImportedRouteTrack(
                            locations: current,
                            transportMode: track.transportMode,
                            hasOriginalTimestamps: track.hasOriginalTimestamps,
                            startsAfterVisitGap: result.isEmpty ? track.startsAfterVisitGap : false
                        ))
                    }
                    current = [location]
                    continue
                }
                current.append(location)
            }

            if current.count >= 2 {
                result.append(ImportedRouteTrack(
                    locations: current,
                    transportMode: track.transportMode,
                    hasOriginalTimestamps: track.hasOriginalTimestamps
                ))
            }
        }

        result.sort {
            ($0.locations.first?.timestamp ?? .distantFuture) < ($1.locations.first?.timestamp ?? .distantFuture)
        }
        guard result.count > 1 else { return result }
        for index in result.indices.dropFirst() {
            guard let previous = result[index - 1].locations.last,
                  let next = result[index].locations.first else { continue }
            result[index].startsAfterVisitGap = isVisitGap(from: previous, to: next)
        }
        return result
    }

    static func isVisitGap(from previous: CLLocation, to next: CLLocation) -> Bool {
        let duration = next.timestamp.timeIntervalSince(previous.timestamp)
        guard duration >= 15 * 60 else { return false }
        let distance = previous.distance(from: next)
        return distance <= 5_000 && distance / duration <= 1
    }
}

private enum GeoJSONRouteTrackParser {
    static func parse(data: Data, fileName: String) throws -> [ImportedRouteTrack] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var tracks: [ImportedRouteTrack] = []
        let mode = inferTransportMode(from: fileName)

        if let type = object["type"] as? String, type == "FeatureCollection",
           let features = object["features"] as? [[String: Any]] {
            for feature in features {
                guard let geometry = feature["geometry"] as? [String: Any],
                      let geometryType = geometry["type"] as? String else { continue }
                tracks.append(contentsOf: parseGeometry(geometry, type: geometryType, transportMode: mode))
            }
            return tracks
        }

        if let type = object["type"] as? String {
            tracks.append(contentsOf: parseGeometry(object, type: type, transportMode: mode))
        }

        return ImportedRouteTrackSegmentation.split(tracks)
    }

    private static func parseGeometry(_ geometry: [String: Any], type: String, transportMode: TransportMode) -> [ImportedRouteTrack] {
        switch type {
        case "LineString":
            let locations = locationsFromCoordinates(geometry["coordinates"])
            return locations.count >= 2 ? [ImportedRouteTrack(
                locations: locations,
                transportMode: transportMode,
                hasOriginalTimestamps: false
            )] : []
        case "MultiLineString":
            guard let lines = geometry["coordinates"] as? [[[Double]]] else { return [] }
            return lines.compactMap { line in
                let locations = locationsFromLine(line)
                return locations.count >= 2 ? ImportedRouteTrack(
                    locations: locations,
                    transportMode: transportMode,
                    hasOriginalTimestamps: false
                ) : nil
            }
        default:
            return []
        }
    }

    private static func locationsFromCoordinates(_ coordinates: Any?) -> [CLLocation] {
        guard let line = coordinates as? [[Double]] else { return [] }
        return locationsFromLine(line)
    }

    private static func locationsFromLine(_ line: [[Double]]) -> [CLLocation] {
        let start = Date()
        return line.enumerated().compactMap { index, point in
            guard point.count >= 2 else { return nil }
            let timestamp = start.addingTimeInterval(TimeInterval(index))
            let altitude = point.count > 2 ? point[2] : 0
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: point[1], longitude: point[0]),
                altitude: altitude,
                horizontalAccuracy: 5,
                verticalAccuracy: altitude == 0 ? -1 : 5,
                course: -1,
                speed: -1,
                timestamp: timestamp
            )
        }
    }
}

final class XMLRouteTrackParser: NSObject, XMLParserDelegate {
    private struct ParsedTrack {
        var locations: [CLLocation]
        var hasOriginalTimestamps: Bool
    }

    private var tracks: [ParsedTrack] = []
    private var currentTrack: [CLLocation] = []
    private var currentTrackUsesFallbackTimestamp = false
    private var kmlPointTrack: [CLLocation] = []
    private var kmlPointTrackUsesFallbackTimestamp = false
    private var kmlLineTracks: [ParsedTrack] = []
    private var gxTrackTimes: [Date] = []
    private var gxTrackLocations: [CLLocation] = []
    private var gxTrackUsesFallbackTimestamp = false
    private var currentCoordinate: CLLocationCoordinate2D?
    private var currentAltitude: Double?
    private var currentTimestamp: Date?
    private var placemarkNameTimestamp: Date?
    private var pendingKMLPointCoordinate: CLLocationCoordinate2D?
    private var pendingKMLPointAltitude: Double?
    private var currentText = ""
    private var fallbackTimestamp = Date()
    private var transportMode: TransportMode
    private var isInsideKMLPoint = false
    private var isInsideKMLLineString = false
    private var isInsideGXTrack = false
    private var isInsideKMLPlacemark = false

    init(fileName: String) {
        self.transportMode = inferTransportMode(from: fileName)
    }

    static func parse(data: Data, fileName: String) throws -> [ImportedRouteTrack] {
        let parser = XMLParser(data: data)
        let delegate = XMLRouteTrackParser(fileName: fileName)
        parser.delegate = delegate
        guard parser.parse() else {
            if let error = parser.parserError {
                throw error
            }
            return []
        }

        delegate.finalizeCurrentTrack()
        delegate.finalizeKMLGeometry()
        let parsedTracks = delegate.tracks
            .filter { $0.locations.count >= 2 }
            .map { ImportedRouteTrack(
                locations: $0.locations,
                transportMode: delegate.transportMode,
                hasOriginalTimestamps: $0.hasOriginalTimestamps
            ) }
        return ImportedRouteTrackSegmentation.split(parsedTracks)
    }

    static func parse(url: URL, fileName: String) throws -> [ImportedRouteTrack] {
        guard let stream = InputStream(url: url) else { throw CocoaError(.fileReadUnknown) }
        let parser = XMLParser(stream: stream)
        let delegate = XMLRouteTrackParser(fileName: fileName)
        parser.delegate = delegate
        guard parser.parse() else { throw parser.parserError ?? CocoaError(.fileReadCorruptFile) }
        delegate.finalizeCurrentTrack()
        delegate.finalizeKMLGeometry()
        let parsedTracks = delegate.tracks
            .filter { $0.locations.count >= 2 }
            .map { ImportedRouteTrack(locations: $0.locations, transportMode: delegate.transportMode,
                                      hasOriginalTimestamps: $0.hasOriginalTimestamps) }
        return ImportedRouteTrackSegmentation.split(parsedTracks)
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
        let name = localName(elementName)

        if name == "trkseg" || (name == "Track" && !elementName.hasPrefix("gx:")) {
            finalizeCurrentTrack()
        }

        if name == "Placemark" {
            isInsideKMLPlacemark = true
            currentTimestamp = nil
            placemarkNameTimestamp = nil
            pendingKMLPointCoordinate = nil
            pendingKMLPointAltitude = nil
        }

        if name == "Point" {
            isInsideKMLPoint = true
        } else if name == "LineString" {
            isInsideKMLLineString = true
        } else if name == "Track", elementName.hasPrefix("gx:") {
            isInsideGXTrack = true
            gxTrackTimes.removeAll(keepingCapacity: true)
            gxTrackLocations.removeAll(keepingCapacity: true)
        }

        if name == "trkpt" {
            if let latString = attributeDict["lat"],
               let lonString = attributeDict["lon"],
               let latitude = Double(latString),
               let longitude = Double(lonString) {
                currentCoordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            }
            currentAltitude = nil
            currentTimestamp = nil
        }

        if name == "Trackpoint" || name == "Position" {
            currentCoordinate = nil
            currentAltitude = nil
            currentTimestamp = nil
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = localName(elementName)
        defer { currentText = "" }

        switch name {
        case "lat", "LatitudeDegrees":
            if let latitude = Double(text) {
                currentCoordinate = CLLocationCoordinate2D(latitude: latitude, longitude: currentCoordinate?.longitude ?? 0)
            }
        case "lon", "LongitudeDegrees":
            if let longitude = Double(text) {
                currentCoordinate = CLLocationCoordinate2D(latitude: currentCoordinate?.latitude ?? 0, longitude: longitude)
            }
        case "ele", "AltitudeMeters":
            currentAltitude = Double(text)
        case "time", "Time", "begin":
            currentTimestamp = parseDate(text)
        case "when":
            if let timestamp = parseDate(text) {
                if isInsideGXTrack {
                    gxTrackTimes.append(timestamp)
                } else {
                    currentTimestamp = timestamp
                }
            }
        case "trkpt", "Trackpoint":
            appendCurrentPointIfPossible()
        case "coordinates":
            appendKMLCoordinates(text)
        case "coord" where isInsideGXTrack:
            appendGXCoordinate(text)
        case "name", "desc", "description":
            if transportMode == .unknown {
                transportMode = inferTransportMode(from: text)
            }
            if name == "name", isInsideKMLPlacemark, placemarkNameTimestamp == nil {
                placemarkNameTimestamp = parseDate(text)
            }
        case "Point":
            isInsideKMLPoint = false
        case "LineString":
            isInsideKMLLineString = false
        case "Track" where elementName.hasPrefix("gx:"):
            finalizeGXTrack()
            isInsideGXTrack = false
        case "Placemark":
            finalizeKMLPlacemarkPoint()
            isInsideKMLPlacemark = false
        case "trkseg", "Track":
            finalizeCurrentTrack()
        default:
            break
        }
    }

    private func appendCurrentPointIfPossible() {
        guard let coordinate = currentCoordinate else { return }
        if currentTimestamp == nil {
            currentTrackUsesFallbackTimestamp = true
        }
        let timestamp = currentTimestamp ?? fallbackTimestamp
        fallbackTimestamp = timestamp.addingTimeInterval(1)
        let altitude = currentAltitude ?? 0
        let location = CLLocation(
            coordinate: coordinate,
            altitude: altitude,
            horizontalAccuracy: 5,
            verticalAccuracy: altitude == 0 ? -1 : 5,
            course: -1,
            speed: -1,
            timestamp: timestamp
        )
        currentTrack.append(location)
        currentCoordinate = nil
        currentAltitude = nil
        currentTimestamp = nil
    }

    private func appendKMLCoordinates(_ text: String) {
        let coordinateValues = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .compactMap { chunk -> (longitude: Double, latitude: Double, altitude: Double)? in
                let values = chunk.split(separator: ",").compactMap { Double($0) }
                guard values.count >= 2 else { return nil }
                return (values[0], values[1], values.count > 2 ? values[2] : 0)
            }

        if isInsideKMLPoint {
            if let values = coordinateValues.first {
                pendingKMLPointCoordinate = CLLocationCoordinate2D(
                    latitude: values.latitude,
                    longitude: values.longitude
                )
                pendingKMLPointAltitude = values.altitude
            }
        } else if isInsideKMLLineString, coordinateValues.count >= 2 {
            let locations = coordinateValues.map { values -> CLLocation in
                let timestamp = fallbackTimestamp
                fallbackTimestamp = timestamp.addingTimeInterval(1)
                return makeLocation(
                    longitude: values.longitude,
                    latitude: values.latitude,
                    altitude: values.altitude,
                    timestamp: timestamp
                )
            }
            // A LineString has geometry but no per-point time axis. Even a placemark-level
            // timestamp cannot safely place each coordinate on the personal timeline.
            kmlLineTracks.append(ParsedTrack(
                locations: locations,
                hasOriginalTimestamps: false
            ))
        }
    }

    private func finalizeKMLPlacemarkPoint() {
        guard let coordinate = pendingKMLPointCoordinate else { return }
        let originalTimestamp = currentTimestamp ?? placemarkNameTimestamp
        if originalTimestamp == nil {
            kmlPointTrackUsesFallbackTimestamp = true
        }
        let timestamp = originalTimestamp ?? fallbackTimestamp
        fallbackTimestamp = timestamp.addingTimeInterval(1)
        kmlPointTrack.append(makeLocation(
            longitude: coordinate.longitude,
            latitude: coordinate.latitude,
            altitude: pendingKMLPointAltitude ?? 0,
            timestamp: timestamp
        ))
        currentTimestamp = nil
        placemarkNameTimestamp = nil
        pendingKMLPointCoordinate = nil
        pendingKMLPointAltitude = nil
    }

    private func appendGXCoordinate(_ text: String) {
        let values = text.split(whereSeparator: { $0.isWhitespace }).compactMap { Double($0) }
        guard values.count >= 2 else { return }
        let index = gxTrackLocations.count
        let hasOriginalTimestamp = gxTrackTimes.indices.contains(index)
        if !hasOriginalTimestamp {
            gxTrackUsesFallbackTimestamp = true
        }
        let timestamp = hasOriginalTimestamp ? gxTrackTimes[index] : fallbackTimestamp
        fallbackTimestamp = timestamp.addingTimeInterval(1)
        gxTrackLocations.append(makeLocation(
            longitude: values[0],
            latitude: values[1],
            altitude: values.count > 2 ? values[2] : 0,
            timestamp: timestamp
        ))
    }

    private func finalizeGXTrack() {
        if gxTrackLocations.count >= 2 {
            tracks.append(ParsedTrack(
                locations: gxTrackLocations,
                hasOriginalTimestamps: !gxTrackUsesFallbackTimestamp
            ))
        }
        gxTrackTimes.removeAll(keepingCapacity: true)
        gxTrackLocations.removeAll(keepingCapacity: true)
        gxTrackUsesFallbackTimestamp = false
    }

    private func finalizeCurrentTrack() {
        guard currentTrack.count >= 2 else {
            currentTrack.removeAll(keepingCapacity: true)
            currentTrackUsesFallbackTimestamp = false
            return
        }

        tracks.append(ParsedTrack(
            locations: currentTrack.sorted(by: { $0.timestamp < $1.timestamp }),
            hasOriginalTimestamps: !currentTrackUsesFallbackTimestamp
        ))
        currentTrack.removeAll(keepingCapacity: true)
        currentTrackUsesFallbackTimestamp = false
    }

    private func finalizeKMLGeometry() {
        // Some flight exporters store the same route both as timestamped Point
        // placemarks and as many tiny LineStrings. Keep one detailed route.
        guard !tracks.contains(where: { $0.locations.count >= 2 }) else { return }
        let stitchedLines = stitchContiguous(kmlLineTracks)
        if kmlPointTrack.count >= (stitchedLines.map(\.locations.count).max() ?? 0),
           kmlPointTrack.count >= 2 {
            tracks.append(ParsedTrack(
                locations: kmlPointTrack.sorted(by: { $0.timestamp < $1.timestamp }),
                hasOriginalTimestamps: !kmlPointTrackUsesFallbackTimestamp
            ))
        } else {
            tracks.append(contentsOf: stitchedLines.filter { $0.locations.count >= 2 })
        }
    }

    private func stitchContiguous(_ lineTracks: [ParsedTrack]) -> [ParsedTrack] {
        var result: [ParsedTrack] = []
        for line in lineTracks where line.locations.count >= 2 {
            guard var current = result.popLast() else {
                result.append(line)
                continue
            }
            if let end = current.locations.last,
               let start = line.locations.first,
               end.distance(from: start) <= 100 {
                current.locations.append(contentsOf: line.locations.dropFirst())
                current.hasOriginalTimestamps = current.hasOriginalTimestamps && line.hasOriginalTimestamps
                result.append(current)
            } else {
                result.append(current)
                result.append(line)
            }
        }
        return result
    }

    private func makeLocation(
        longitude: Double,
        latitude: Double,
        altitude: Double,
        timestamp: Date
    ) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude,
            horizontalAccuracy: 5,
            verticalAccuracy: altitude == 0 ? -1 : 5,
            course: -1,
            speed: -1,
            timestamp: timestamp
        )
    }

    private func localName(_ elementName: String) -> String {
        elementName.split(separator: ":").last.map(String.init) ?? elementName
    }
}

#endif

struct ImportedRouteTrack {
    let locations: [CLLocation]
    let transportMode: TransportMode
    let hasOriginalTimestamps: Bool
    var startsAfterVisitGap: Bool = false
}

struct RouteTrackPointDTO: Sendable, Hashable {
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let timestamp: Date
}

struct RouteTrackDTO: Sendable {
    let points: [RouteTrackPointDTO]
    let transportMode: TransportMode
    let hasOriginalTimestamps: Bool
    var startsAfterVisitGap = false

    func makeImportedTrack() -> ImportedRouteTrack {
        ImportedRouteTrack(
            locations: points.compactMap { point in
                let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                guard CLLocationCoordinate2DIsValid(coordinate), point.altitude.isFinite,
                      point.timestamp.timeIntervalSinceReferenceDate.isFinite else { return nil }
                return CLLocation(coordinate: coordinate, altitude: point.altitude, horizontalAccuracy: 5,
                                  verticalAccuracy: point.altitude == 0 ? -1 : 5, course: -1, speed: -1,
                                  timestamp: point.timestamp)
            }, transportMode: transportMode, hasOriginalTimestamps: hasOriginalTimestamps,
            startsAfterVisitGap: startsAfterVisitGap
        )
    }
}

private enum RouteFileKitAdapter {
    static func importedTracks(data: Data, fileName: String) throws -> [ImportedRouteTrack] {
        try RouteFileParser.parse(data: data, fileName: fileName).map(importedTrack)
    }

    static func importedTracks(url: URL) throws -> [ImportedRouteTrack] {
        try RouteFileParser.parse(url: url).map(importedTrack)
    }

    static func importedTrack(_ track: RouteTrack) -> ImportedRouteTrack {
        ImportedRouteTrack(
            locations: track.points.map { point in
                CLLocation(coordinate: CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude),
                           altitude: point.altitude, horizontalAccuracy: 5,
                           verticalAccuracy: point.altitude == 0 ? -1 : 5, course: -1, speed: -1,
                           timestamp: point.timestamp)
            },
            transportMode: TransportMode(rawValue: track.transportMode.rawValue) ?? .unknown,
            hasOriginalTimestamps: track.hasOriginalTimestamps,
            startsAfterVisitGap: track.startsAfterVisitGap
        )
    }
}

/// Builds the full database archive, then lets the user choose where it goes.
struct TimelineDatabaseExportModifier: ViewModifier {
    @Environment(\.modelContext) private var modelContext
    @Binding var isRequested: Bool
    @State private var archive: URL?
    @State private var isSaving = false
    @State private var errorMessage: String?

    func body(content: Content) -> some View {
        content
            .task(id: isRequested) {
                guard isRequested else { return }
                defer { isRequested = false }
                do {
                    // Include anything still only in memory.
                    if modelContext.hasChanges { try modelContext.save() }
                    guard let store = modelContext.container.configurations
                        .first(where: { $0.name != "ShareMapCache" })?.url else {
                        throw TimelineDatabaseExporter.ExportError.storeNotFound
                    }
                    archive = try await TimelineDatabaseExporter.export(storeURL: store)
                    isSaving = true
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            .fileMover(isPresented: $isSaving, file: archive) { result in
                if case .failure(let error) = result { errorMessage = error.localizedDescription }
            }
            .alert("Database Export Failed", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
            } message: {
                Text(errorMessage ?? "")
            }
    }
}

enum XMLRouteTrackParser {
    static func parse(data: Data, fileName: String) throws -> [ImportedRouteTrack] {
        try RouteFileKitAdapter.importedTracks(data: data, fileName: fileName)
    }

    static func parse(url: URL, fileName: String) throws -> [ImportedRouteTrack] {
        try RouteFileKitAdapter.importedTracks(url: url)
    }
}

private enum GeoJSONRouteTrackParser {
    static func parse(data: Data, fileName: String) throws -> [ImportedRouteTrack] {
        try RouteFileKitAdapter.importedTracks(data: data, fileName: fileName)
    }
}

enum RouteTrackParserWorker {
    private static let pointChunkSize = 4_096

    static func parse(url: URL) throws -> [RouteTrackDTO] {
        var limits = RouteFileParseLimits()
        if let bytes = RouteImportSizeLimit.current.maximumFileBytes {
            limits.maximumFileBytes = bytes
            // About 100 bytes per point, so these only follow the byte limit.
            limits.maximumPointCount = max(limits.maximumPointCount, bytes / 64)
            limits.maximumTrackCount = max(limits.maximumTrackCount, bytes / 16_384)
        }
        return try RouteFileParser.parse(url: url, limits: limits).flatMap { track in
            let points = track.points.map { RouteTrackPointDTO(latitude: $0.latitude, longitude: $0.longitude,
                                                               altitude: $0.altitude, timestamp: $0.timestamp) }
            let mode = TransportMode(rawValue: track.transportMode.rawValue) ?? .unknown
            guard points.count > pointChunkSize else {
                return [RouteTrackDTO(points: points, transportMode: mode,
                                      hasOriginalTimestamps: track.hasOriginalTimestamps,
                                      startsAfterVisitGap: track.startsAfterVisitGap)]
            }
            return stride(from: 0, to: points.count, by: pointChunkSize).compactMap { start in
                let end = min(start + pointChunkSize, points.count)
                guard end - start >= 2 else { return nil }
                return RouteTrackDTO(points: Array(points[start..<end]), transportMode: mode,
                                     hasOriginalTimestamps: track.hasOriginalTimestamps,
                                     startsAfterVisitGap: start == 0 && track.startsAfterVisitGap)
            }
        }
    }
}

private enum ImportedRouteTrackSegmentation {
    static func split(_ tracks: [ImportedRouteTrack]) -> [ImportedRouteTrack] {
        var result: [ImportedRouteTrack] = []
        for track in tracks {
            let ordered = track.locations.sorted { $0.timestamp < $1.timestamp }
            guard ordered.count >= 2 else { continue }
            var current: [CLLocation] = [ordered[0]]
            for location in ordered.dropFirst() {
                guard let previous = current.last else { continue }
                let duration = location.timestamp.timeIntervalSince(previous.timestamp)
                let distance = previous.distance(from: location)
                if duration >= 15 * 60 && distance <= 5_000 && distance / duration <= 1 {
                    if current.count >= 2 {
                        result.append(ImportedRouteTrack(locations: current, transportMode: track.transportMode,
                                                         hasOriginalTimestamps: track.hasOriginalTimestamps,
                                                         startsAfterVisitGap: result.isEmpty && track.startsAfterVisitGap))
                    }
                    current = [location]
                } else { current.append(location) }
            }
            if current.count >= 2 {
                result.append(ImportedRouteTrack(locations: current, transportMode: track.transportMode,
                                                 hasOriginalTimestamps: track.hasOriginalTimestamps))
            }
        }
        result.sort { ($0.locations.first?.timestamp ?? .distantFuture) < ($1.locations.first?.timestamp ?? .distantFuture) }
        if result.count > 1 {
            for index in result.indices.dropFirst() {
                guard let previous = result[index - 1].locations.last, let next = result[index].locations.first else { continue }
                result[index].startsAfterVisitGap = next.timestamp.timeIntervalSince(previous.timestamp) >= 15 * 60
            }
        }
        return result
    }
}

private extension Array where Element == URL {
    var uniqueForImport: [URL] {
        var seen = Set<String>()
        var ordered: [URL] = []
        for url in self {
            let key = url.standardizedFileURL.path
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            ordered.append(url)
        }
        return ordered
    }
}

private extension Data {
    func uint16LE(at offset: Int) -> UInt16 {
        UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func uint32LE(at offset: Int) -> UInt32 {
        UInt32(uint16LE(at: offset)) | (UInt32(uint16LE(at: offset + 2)) << 16)
    }
}

private func parseDate(_ value: String) -> Date? {
    let candidate = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if let date = ISO8601DateFormatter.withFractional.date(from: candidate) {
        return date
    }
    if let date = ISO8601DateFormatter.withoutFractional.date(from: candidate) {
        return date
    }
    for formatter in RouteImportDateFormatters.all {
        if let date = formatter.date(from: candidate) { return date }
    }
    return nil
}

private enum RouteImportDateFormatters {
    static let all: [DateFormatter] = [
        "yyyy-MM-dd HH:mm:ss 'UTC'",
        "yyyy-MM-dd HH:mm 'UTC'",
        "yyyy-MM-dd HH:mm:ss ZZZZZ",
        "yyyy-MM-dd HH:mm:ss Z",
        "yyyy/MM/dd HH:mm:ss Z",
        "yyyy-MM-dd'T'HH:mm:ss.SSSSSSZZZZZ",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        formatter.isLenient = false
        return formatter
    }
}

private extension ISO8601DateFormatter {
    static let withFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let withoutFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}

func inferTransportMode(from fileName: String) -> TransportMode {
    let name = fileName.lowercased()
    if name.contains("run") || name.contains("jog") {
        return .running
    }
    if name.contains("ride") || name.contains("bike") || name.contains("cycle") {
        return .cycling
    }
    if name.contains("swim") || name.contains("pool") || name.contains("openwater") {
        return .swimming
    }
    if name.contains("walk") || name.contains("hike") {
        return .walking
    }
    if name.contains("train") {
        return .train
    }
    if name.contains("boat") || name.contains("ferry") {
        return .boat
    }
    if name.contains("flight") || name.contains("plane") || name.contains("aircraft")
        || name.contains("airport") || name.contains("flightradar") {
        return .plane
    }
    let flightDesignatorPattern = #"(?i)(^|[^A-Z0-9])[A-Z]{2,3}\s?\d{2,4}([^A-Z0-9]|$)"#
    if name.range(of: flightDesignatorPattern, options: .regularExpression) != nil {
        return .plane
    }
    if name.contains("drive") || name.contains("car") {
        return .automotive
    }
    return .unknown
}
