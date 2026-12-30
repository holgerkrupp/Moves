import BackgroundTasks
import CoreLocation
import CryptoKit
import Foundation
import OSLog
import SwiftData
#if canImport(UIKit)
import UIKit
#endif

enum ExplorationReadiness: String, Codable, Sendable {
    case notStarted
    case preparing
    case partiallyReady
    case ready
    case needsRebuild
}

enum ExplorationPreparationStage: String, Codable, Sendable {
    case idle
    case sourceFetch
    case routeInput
    case raster
    case mergedCache
    case countryDayIndex
    case checkpointCommit
}

enum ExplorationPreparationDeferralReason: String, Codable, Sendable {
    case backgroundRefreshUnavailable
    case protectedDataUnavailable
    case fileProtectionMigrationIncomplete
    case lowPowerMode
    case thermalState
    case importActive
}

struct ExplorationPreparationDeferralError: Error, LocalizedError, Equatable, Sendable {
    let reason: ExplorationPreparationDeferralReason

    var errorDescription: String? {
        switch reason {
        case .backgroundRefreshUnavailable:
            "Background preparation is unavailable on this device."
        case .protectedDataUnavailable:
            "Preparation is deferred until protected data is available."
        case .fileProtectionMigrationIncomplete:
            "Preparation is deferred until Exploration file protection migration completes."
        case .lowPowerMode:
            "Preparation is deferred while Low Power Mode is enabled."
        case .thermalState:
            "Preparation is deferred while the device is thermally constrained."
        case .importActive:
            "Preparation is deferred while route import is active."
        }
    }
}

struct ExplorationPreparationCheckpoint: Codable, Equatable, Sendable {
    var readiness: ExplorationReadiness = .notStarted
    var nextDayKey: String?
    var processedThroughDayKey: String?
    var preparedShardCount = 0
    /// Wall-clock time at which the first preparation slice began.
    var startedAt: Date?
    /// Snapshot of the number of DayTimeline work units when preparation began.
    var totalDayCount: Int?
    var processedDayCount = 0
    var processedHistoricalDayKeys: Set<String> = []
    /// Cumulative time spent doing preparation work, excluding time waiting for
    /// iOS to grant another execution window.
    var successfulRuntime: TimeInterval = 0
    var isProcessing = false
    /// Lease used to recover a checkpoint left in the processing state after
    /// termination or a background-task expiration.
    var processingLeaseUntil: Date?
    /// The last durable stage boundary. A non-idle stage means the current
    /// day may have resumable derived work even when `isProcessing` is false.
    var activeStage: ExplorationPreparationStage = .idle
    var activeDayKey: String?
    var activeLane: ExplorationWorkLane?
    /// Stage progress is deliberately coarse: only completed durable stage
    /// units are reported. In-progress cache cursors remain owned by the
    /// cache's pending-work record rather than being guessed here.
    var completedStageUnits = 0
    var totalStageUnits: Int?
    var pendingDerivedWork = false
    var activeSourceRevision: UInt64?
    var lastDeferralReason: ExplorationPreparationDeferralReason?
    var sourceReconciliationAfterDayKey: String?
    var sourceReconciliationAfterDeletedDayKey: String?
    var sourceReconciliationDeleting = false
    var sourceReconciliationCompletedAt: Date?
    var sourceMovesTotal = 0
    var sourceMovesProcessed = 0
    var sampledCoordinateCount = 0
    var rasterBlocksTouched = 0
    var continuationIndex = 0
    var lastYieldReason: String?
    var updatedAt = Date.distantPast

    private enum CodingKeys: String, CodingKey {
        case readiness
        case nextDayKey
        case processedThroughDayKey
        case preparedShardCount
        case startedAt
        case totalDayCount
        case processedDayCount
        case processedHistoricalDayKeys
        case successfulRuntime
        case isProcessing
        case processingLeaseUntil
        case activeStage
        case activeDayKey
        case activeLane
        case completedStageUnits
        case totalStageUnits
        case pendingDerivedWork
        case activeSourceRevision
        case lastDeferralReason
        case sourceReconciliationAfterDayKey, sourceReconciliationAfterDeletedDayKey
        case sourceReconciliationDeleting, sourceReconciliationCompletedAt
        case sourceMovesTotal, sourceMovesProcessed, sampledCoordinateCount, rasterBlocksTouched, continuationIndex, lastYieldReason
        case updatedAt
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        readiness = try container.decodeIfPresent(ExplorationReadiness.self, forKey: .readiness) ?? .notStarted
        nextDayKey = try container.decodeIfPresent(String.self, forKey: .nextDayKey)
        processedThroughDayKey = try container.decodeIfPresent(String.self, forKey: .processedThroughDayKey)
        preparedShardCount = try container.decodeIfPresent(Int.self, forKey: .preparedShardCount) ?? 0
        startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
        totalDayCount = try container.decodeIfPresent(Int.self, forKey: .totalDayCount)
        processedDayCount = try container.decodeIfPresent(Int.self, forKey: .processedDayCount) ?? preparedShardCount
        processedHistoricalDayKeys = try container.decodeIfPresent(Set<String>.self, forKey: .processedHistoricalDayKeys) ?? []
        successfulRuntime = try container.decodeIfPresent(TimeInterval.self, forKey: .successfulRuntime) ?? 0
        isProcessing = try container.decodeIfPresent(Bool.self, forKey: .isProcessing) ?? false
        processingLeaseUntil = try container.decodeIfPresent(Date.self, forKey: .processingLeaseUntil)
        activeStage = try container.decodeIfPresent(ExplorationPreparationStage.self, forKey: .activeStage) ?? .idle
        activeDayKey = try container.decodeIfPresent(String.self, forKey: .activeDayKey)
        activeLane = try container.decodeIfPresent(ExplorationWorkLane.self, forKey: .activeLane)
        completedStageUnits = try container.decodeIfPresent(Int.self, forKey: .completedStageUnits) ?? 0
        totalStageUnits = try container.decodeIfPresent(Int.self, forKey: .totalStageUnits)
        pendingDerivedWork = try container.decodeIfPresent(Bool.self, forKey: .pendingDerivedWork) ?? false
        activeSourceRevision = try container.decodeIfPresent(UInt64.self, forKey: .activeSourceRevision)
        lastDeferralReason = try container.decodeIfPresent(ExplorationPreparationDeferralReason.self, forKey: .lastDeferralReason)
        sourceReconciliationAfterDayKey = try container.decodeIfPresent(String.self, forKey: .sourceReconciliationAfterDayKey)
        sourceReconciliationAfterDeletedDayKey = try container.decodeIfPresent(String.self, forKey: .sourceReconciliationAfterDeletedDayKey)
        sourceReconciliationDeleting = try container.decodeIfPresent(Bool.self, forKey: .sourceReconciliationDeleting) ?? false
        sourceReconciliationCompletedAt = try container.decodeIfPresent(Date.self, forKey: .sourceReconciliationCompletedAt)
        sourceMovesTotal = try container.decodeIfPresent(Int.self, forKey: .sourceMovesTotal) ?? 0
        sourceMovesProcessed = try container.decodeIfPresent(Int.self, forKey: .sourceMovesProcessed) ?? 0
        sampledCoordinateCount = try container.decodeIfPresent(Int.self, forKey: .sampledCoordinateCount) ?? 0
        rasterBlocksTouched = try container.decodeIfPresent(Int.self, forKey: .rasterBlocksTouched) ?? 0
        continuationIndex = try container.decodeIfPresent(Int.self, forKey: .continuationIndex) ?? 0
        lastYieldReason = try container.decodeIfPresent(String.self, forKey: .lastYieldReason)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
    }
}

struct ExplorationPreparationStatistics: Sendable, Equatable {
    let checkpoint: ExplorationPreparationCheckpoint
    let now: Date

    var processedDayCount: Int {
        max(0, checkpoint.processedDayCount)
    }

    var remainingDayCount: Int? {
        guard let totalDayCount = checkpoint.totalDayCount else { return nil }
        return max(0, totalDayCount - processedDayCount)
    }

    var progressFraction: Double? {
        guard let totalDayCount = checkpoint.totalDayCount, totalDayCount > 0 else { return nil }
        return min(max(Double(processedDayCount) / Double(totalDayCount), 0), 1)
    }

    var elapsed: TimeInterval? {
        guard let startedAt = checkpoint.startedAt else { return nil }
        return max(0, now.timeIntervalSince(startedAt))
    }

    var averageDaysPerHour: Double? {
        guard checkpoint.successfulRuntime > 0, processedDayCount > 0 else { return nil }
        return Double(processedDayCount) / (checkpoint.successfulRuntime / 3_600)
    }

    var estimatedCompletionDate: Date? {
        guard let remainingDayCount,
              remainingDayCount > 0,
              checkpoint.successfulRuntime > 1,
              processedDayCount > 0 else {
            return nil
        }
        let secondsPerDay = checkpoint.successfulRuntime / Double(processedDayCount)
        return now.addingTimeInterval(secondsPerDay * Double(remainingDayCount))
    }

    var activeStageProgressFraction: Double? {
        guard let total = checkpoint.totalStageUnits, total > 0 else { return nil }
        return min(max(Double(checkpoint.completedStageUnits) / Double(total), 0), 1)
    }

    init(checkpoint: ExplorationPreparationCheckpoint, now: Date = .now) {
        self.checkpoint = checkpoint
        self.now = now
    }
}

struct ExplorationPreparationBudget: Sendable {
    var maximumDays: Int
    var deadline: ContinuousClock.Instant?
    /// Time reserved for unwinding and durable checkpoint publication.
    var deadlineSafetyInterval: TimeInterval
    var maximumCells = 65_536
    var maximumCoordinates = 2_048
    var maximumRoutes = 64
    var maximumAssemblyBlocks = 128
    var maximumSourceRecords = 64
    /// Set by background windows, which draw the zoom levels for many days at once.
    var defersRendering = false
    /// Prepares just this queued day and leaves the backlog alone.
    var onlyDayKey: String?
    /// Optional observation seam for deterministic source-publication races.
    var afterSourcePublication: (@Sendable () async throws -> Void)?

    init(
        maximumDays: Int = 1,
        deadline: ContinuousClock.Instant? = nil,
        deadlineSafetyInterval: TimeInterval = 2,
        maximumCells: Int = 65_536,
        maximumCoordinates: Int = 2_048,
        maximumRoutes: Int = 64,
        maximumAssemblyBlocks: Int = 128,
        maximumSourceRecords: Int = 64,
        afterSourcePublication: (@Sendable () async throws -> Void)? = nil
    ) {
        self.maximumDays = maximumDays
        self.deadline = deadline
        self.deadlineSafetyInterval = max(0, deadlineSafetyInterval)
        self.maximumCells = max(1, maximumCells)
        self.maximumCoordinates = max(1, maximumCoordinates)
        self.maximumRoutes = max(1, maximumRoutes)
        self.maximumAssemblyBlocks = max(1, maximumAssemblyBlocks)
        self.maximumSourceRecords = max(1, maximumSourceRecords)
        self.afterSourcePublication = afterSourcePublication
    }

    func check(minimumRemaining: TimeInterval = 0) throws {
        try Task.checkCancellation()
        if let deadline,
           ContinuousClock.now.advanced(by: .seconds(deadlineSafetyInterval + max(0, minimumRemaining))) >= deadline {
            throw CancellationError()
        }
    }
}

struct ExplorationPreparationResult: Sendable {
    let daysProcessed: Int
    let routesProcessed: Int
    let blocksWritten: Int
    let checkpoint: ExplorationPreparationCheckpoint
}

struct ExplorationCoordinate: Codable, Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    init(latitude: Double, longitude: Double) { self.latitude = latitude; self.longitude = longitude }
    init(_ coordinate: CLLocationCoordinate2D) { self.init(latitude: coordinate.latitude, longitude: coordinate.longitude) }
    var clCoordinate: CLLocationCoordinate2D { .init(latitude: latitude, longitude: longitude) }
}

private struct ExplorationRouteInput: Sendable {
    let id: UUID
    let layer: ExplorationLayer
    let start: Date
    let end: Date
    let distance: Double
    let provenance: ExplorationTravelProvenance
    let minimumDistance: Double
    let coordinates: [ExplorationCoordinate]
    let nextOffset: Int
    let complete: Bool
}

private struct ExplorationVisitInput: Sendable {
    let coordinate: ExplorationCoordinate
    let arrival: Date
    let departure: Date?
    let provenance: ExplorationTravelProvenance
}

private struct ExplorationDayInput: Sendable {
    let dayKey: String
    let dayStart: Date
    let identity: String
    let dayID: PersistentIdentifier?
    let history: ExplorationSourceHistoryGuard
    let routeCount: Int
    var sourceRevision: String
    var routes: [UUID] = []
    var visits: [UUID] = []
}

/// Compact source membership is paged before route work. Native store history,
/// rather than another raw-history traversal, guards this manifest and its
/// streamed geometry through a stable per-job source generation.
private struct ExplorationSourceManifest: Codable, Sendable {
    enum Phase: String, Codable { case routes, visits, complete }
    var phase: Phase = .routes
    var routes: [UUID] = []
    var visits: [UUID] = []
    var memberIDs: Set<PersistentIdentifier> = []
    var units = 0
}

enum ExplorationPreparationExecutionContext: Sendable, Equatable {
    /// The map is on screen and waits for a few recent days. That small, visible
    /// amount of work is also done in Low Power Mode.
    case visibleMap
    /// Fills in history in small steps beside whatever Moves does, including an import.
    case whileActive
    case foreground
    case background
}

enum ExplorationStorageLocations {
    static var rootURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport.appendingPathComponent("Moves/Exploration", isDirectory: true)
    }
}

actor ExplorationPreparationCheckpointStore {
    private let url: URL

    init(rootURL: URL = ExplorationStorageLocations.rootURL) {
        self.url = rootURL.appendingPathComponent("v1/preparation.json")
    }

    func load() throws -> ExplorationPreparationCheckpoint {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ExplorationPreparationCheckpoint()
        }
        return try JSONDecoder().decode(ExplorationPreparationCheckpoint.self, from: ExplorationFileStorage.readData(from: url))
    }

    func save(_ checkpoint: ExplorationPreparationCheckpoint) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(checkpoint)
        try ExplorationFileStorage.writeAtomically(data, to: url)
    }

    /// Deletes all Phase A source shards, merged blocks, and the preparation
    /// checkpoint. Authoritative SwiftData/CloudKit history is not touched.
    func removeAllPreparationData() throws {
        let root = url.deletingLastPathComponent().deletingLastPathComponent()
        let paths = [
            root.appendingPathComponent("v1/sources", isDirectory: true),
            root.appendingPathComponent("v1/source-index.json"),
            root.appendingPathComponent("v1/source-index.pending"),
            root.appendingPathComponent("v1/blocks", isDirectory: true),
            root.appendingPathComponent("v1/derived", isDirectory: true),
            root.appendingPathComponent("v1/preparation-days", isDirectory: true),
            root.appendingPathComponent("v1/render", isDirectory: true),
            root.appendingPathComponent("v1/work-queue.json"),
            url
        ]
        for path in paths where FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }
}

/// Where rasterizing gets a day's geometry: streamed from the store, or already in memory.
private protocol ExplorationDaySource: Sendable {
    func route(id: UUID, offset: Int, limit: Int) async throws -> ExplorationRouteInput?
    func visit(id: UUID) async throws -> ExplorationVisitInput?
}

/// One day read in a single pass over its relationships, which unlike a search by
/// identifier does not get slower with the length of the history.
private struct ExplorationLoadedDay: ExplorationDaySource {
    var input: ExplorationDayInput
    var manifest = ExplorationSourceManifest()
    var routes: [UUID: ExplorationRouteInput] = [:]
    var visits: [UUID: ExplorationVisitInput] = [:]

    func route(id: UUID, offset: Int, limit: Int) -> ExplorationRouteInput? { routes[id] }
    func visit(id: UUID) -> ExplorationVisitInput? { visits[id] }
}

extension ExplorationPreparationSourceWorker: ExplorationDaySource {}

@ModelActor
actor ExplorationPreparationSourceWorker {
    func dayCount() throws -> Int { try modelContext.fetchCount(FetchDescriptor<DayTimeline>()) }

    func dayKeys(after dayKey: String?, limit: Int) throws -> [String] {
        var descriptor = FetchDescriptor<DayTimeline>(sortBy: [SortDescriptor(\DayTimeline.dayKey)])
        descriptor.fetchLimit = max(1, limit)
        if let dayKey { descriptor.predicate = #Predicate { $0.dayKey > dayKey } }
        return try modelContext.fetch(descriptor).map(\.dayKey)
    }

    func recentDayKeys(limit: Int) throws -> [String] {
        var descriptor = FetchDescriptor<DayTimeline>(sortBy: [SortDescriptor(\DayTimeline.dayKey, order: .reverse)])
        descriptor.fetchLimit = max(1, limit)
        descriptor.propertiesToFetch = [\.dayKey]
        return try modelContext.fetch(descriptor).map(\.dayKey)
    }

    fileprivate func nextDay(after dayKey: String?) throws -> ExplorationDayInput? {
        guard let key = try dayKeys(after: dayKey, limit: 1).first else { return nil }
        return try day(with: key)
    }

    fileprivate func day(with dayKey: String) throws -> ExplorationDayInput? {
        // The native baseline precedes the fresh snapshot. Registered models in
        // this actor's older context must never hide another context's save.
        let history = try beginSourceHistory(dayKey: dayKey)
        let context = ModelContext(modelContainer)
        guard let day = try dayTimeline(dayKey, in: context) else { return nil }
        let routes = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.dayTimeline?.dayKey == dayKey })
        return try input(for: day, history: history, routeCount: try context.fetchCount(routes))
    }

    private func dayTimeline(_ dayKey: String, in context: ModelContext) throws -> DayTimeline? {
        var descriptor = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == dayKey })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private func input(for day: DayTimeline, history: ExplorationSourceHistoryGuard, routeCount: Int) throws -> ExplorationDayInput {
        let dayKey = day.dayKey
        let version = (try? ExplorationCountryResolver.bundled().datasetVersion) ?? -1
        let identity = "preparation-v5-native-manifest|\(version)|\(dayKey)|\(day.dayStart.timeIntervalSince1970)"
        var generation = SHA256()
        generation.update(data: Data(identity.utf8))
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        generation.update(data: try encoder.encode(history.validatedToken))
        let revision = generation.finalize().map { String(format: "%02x", $0) }.joined()
        return ExplorationDayInput(dayKey: dayKey, dayStart: day.dayStart, identity: identity,
            dayID: day.persistentModelID, history: history, routeCount: routeCount, sourceRevision: revision)
    }

    /// Reads a whole day at once. `history` was captured before, so a change that arrives
    /// meanwhile is still found later by the hooks or the daily reconciliation.
    fileprivate func wholeDay(_ dayKey: String, history: ExplorationSourceHistoryGuard) throws -> ExplorationLoadedDay? {
        let context = ModelContext(modelContainer)
        guard let day = try dayTimeline(dayKey, in: context) else { return nil }
        let moves = day.moves.sorted { ($0.startDate, $0.id.uuidString) < ($1.startDate, $1.id.uuidString) }
        let places = day.places.sorted { ($0.arrivalDate, $0.id.uuidString) < ($1.arrivalDate, $1.id.uuidString) }
        var loaded = ExplorationLoadedDay(input: try input(for: day, history: history, routeCount: moves.count))
        loaded.manifest.memberIDs.insert(day.persistentModelID)
        for move in moves {
            try Task.checkCancellation()
            loaded.manifest.memberIDs.insert(move.persistentModelID)
            for place in [move.startPlace, move.endPlace].compactMap({ $0 }) { loaded.manifest.memberIDs.insert(place.persistentModelID) }
            let samples = move.samples.sorted {
                ($0.timestamp, $0.dedupeKey, $0.deviceIdentifier) < ($1.timestamp, $1.dedupeKey, $1.deviceIdentifier)
            }
            let tracks = samples.filter(\.source.isRouteTrack)
            loaded.routes[move.id] = try route(of: move, offset: 0, limit: Self.wholeRoute, track: tracks.first,
                                               isHealthRoute: samples.contains { $0.source == .healthWorkoutRoute }) { _, _ in
                tracks.isEmpty ? samples : tracks
            }
        }
        for place in places {
            loaded.manifest.memberIDs.insert(place.persistentModelID)
            loaded.visits[place.id] = visitInput(place)
        }
        loaded.manifest.routes = moves.map(\.id)
        loaded.manifest.visits = places.map(\.id)
        loaded.manifest.units = moves.count + places.count
        loaded.manifest.phase = .complete
        loaded.input.routes = loaded.manifest.routes
        loaded.input.visits = loaded.manifest.visits
        return loaded
    }

    /// More points than any route has, and still safe to add to.
    private static let wholeRoute = Int(Int32.max)

    /// Native generation diagnostic; content-addressing is unnecessary for
    /// these device-local, replaceable source contributions.
    func sourceRevision(dayKey: String) throws -> String? { try day(with: dayKey)?.sourceRevision }

    fileprivate func advanceManifest(_ state: inout ExplorationSourceManifest, dayKey: String,
                                      budget: ExplorationPreparationBudget) throws -> Bool {
        let began = ContinuousClock.now, initialUnits = state.units
        while state.phase != .complete,
              state.units - initialUnits < budget.maximumSourceRecords,
              ContinuousClock.now < began.advanced(by: .seconds(5)) {
            try budget.check()
            let limit = min(64, budget.maximumSourceRecords - (state.units - initialUnits))
            let context = ModelContext(modelContainer)
            switch state.phase {
            case .routes:
                var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.dayTimeline?.dayKey == dayKey },
                    sortBy: [SortDescriptor(\MoveSegment.startDate), SortDescriptor(\MoveSegment.id)])
                descriptor.fetchOffset = state.routes.count; descriptor.fetchLimit = limit
                descriptor.propertiesToFetch = [\.id, \.startDate, \.startPlace, \.endPlace]
                let batch = try context.fetch(descriptor)
                for move in batch {
                    state.routes.append(move.id); state.memberIDs.insert(move.persistentModelID)
                    // Track foreign-day endpoint visits before any of their
                    // coordinates can be read by the streamed route adapter.
                    for place in [move.startPlace, move.endPlace].compactMap({ $0 }) { state.memberIDs.insert(place.persistentModelID) }
                    state.units += 1
                }
                if batch.count < limit { state.phase = .visits }
            case .visits:
                var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.dayTimeline?.dayKey == dayKey },
                    sortBy: [SortDescriptor(\VisitPlace.arrivalDate), SortDescriptor(\VisitPlace.id)])
                descriptor.fetchOffset = state.visits.count; descriptor.fetchLimit = limit
                descriptor.propertiesToFetch = [\.id, \.arrivalDate]
                let batch = try context.fetch(descriptor)
                for place in batch {
                    state.visits.append(place.id); state.memberIDs.insert(place.persistentModelID); state.units += 1
                }
                if batch.count < limit { state.phase = .complete }
            case .complete: break
            }
        }
        return state.phase == .complete
    }

    private func samples(moveID: UUID, offset: Int, limit: Int, onlyTracks: Bool, context: ModelContext? = nil) throws -> [LocationSample] {
        var descriptor = FetchDescriptor<LocationSample>(
            predicate: #Predicate { $0.moveSegment?.id == moveID },
            sortBy: [SortDescriptor(\LocationSample.timestamp), SortDescriptor(\LocationSample.dedupeKey), SortDescriptor(\LocationSample.deviceIdentifier)]
        )
        if onlyTracks {
            descriptor.predicate = #Predicate { $0.moveSegment?.id == moveID &&
                ($0.sourceRawValue == "routeTracking" || $0.sourceRawValue == "watchRouteTracking" ||
                 $0.sourceRawValue == "healthWorkoutRoute" || $0.sourceRawValue == "fileRouteImport") }
        }
        descriptor.fetchOffset = offset; descriptor.fetchLimit = max(1, limit)
        return try (context ?? modelContext).fetch(descriptor)
    }

    fileprivate func route(id: UUID, offset: Int, limit: Int) throws -> ExplorationRouteInput? {
        let context = ModelContext(modelContainer)
        var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == id }); descriptor.fetchLimit = 1
        guard let move = try context.fetch(descriptor).first else { return nil }
        let track = try samples(moveID: id, offset: 0, limit: 1, onlyTracks: true, context: context).first
        var healthDescriptor = FetchDescriptor<LocationSample>(predicate: #Predicate { $0.moveSegment?.id == id && $0.sourceRawValue == "healthWorkoutRoute" })
        healthDescriptor.fetchLimit = 1
        let health = try context.fetch(healthDescriptor).first != nil
        return try route(of: move, offset: offset, limit: limit, track: track, isHealthRoute: health) { sampleOffset, limit in
            try self.samples(moveID: id, offset: sampleOffset, limit: limit, onlyTracks: track != nil, context: context)
        }
    }

    private func route(of move: MoveSegment, offset: Int, limit: Int, track: LocationSample?, isHealthRoute health: Bool,
                       samples: (_ offset: Int, _ limit: Int) throws -> [LocationSample]) throws -> ExplorationRouteInput {
        let provenance: ExplorationTravelProvenance = move.importedRouteData != nil || track?.source == .fileRouteImport ? .imported : .recorded
        let points: [ExplorationCoordinate], next: Int, complete: Bool
        let importedReader = try move.importedRouteData.map(ExplorationCompactRouteReader.init(data:))
        if let route = displayedRoute(of: move, hasTrack: track != nil) {
            let end = min(route.count, offset + limit)
            points = route[min(offset, end)..<end].map(ExplorationCoordinate.init)
            next = end; complete = end == route.count
        } else if move.isMotionOnlyRoundTrip {
            points = []; next = 0; complete = true
        } else if let reader = importedReader, reader.count > 1 {
            let end = min(reader.count, offset + limit)
            points = try (offset..<end).map { try reader.coordinate(at: $0) }
            next = end; complete = end == reader.count
        } else if track == nil, let data = move.reconstructionAnchorsData {
            let chunk = try ExplorationJSONRouteReader.chunk(data: data, offset: offset, maximum: limit)
            points = chunk.points; next = chunk.next; complete = chunk.complete
        } else {
            // Prefix/suffix endpoint observations mirror MoveRouteGeometry. Health
            // route geometry uses only its recorded track, with no inferred join.
            let prefix = health ? nil : move.startPlace.map { ExplorationCoordinate($0.coordinate) }
            let suffix = health ? nil : move.endPlace.map { ExplorationCoordinate($0.coordinate) }
            let sampleOffset = max(0, offset - (prefix == nil ? 0 : 1))
            let fetched = try samples(sampleOffset, limit)
            var values: [ExplorationCoordinate] = []
            if offset == 0, let prefix { values.append(prefix) }
            values.append(contentsOf: fetched.map { ExplorationCoordinate($0.coordinate) })
            if fetched.count < limit, let suffix { values.append(suffix) }
            points = values; next = offset + values.count; complete = fetched.count < limit
        }
        return ExplorationRouteInput(id: move.id, layer: move.transportMode == .plane ? .flight : .ground,
            start: move.startDate, end: move.endDate, distance: move.distanceMeters, provenance: provenance,
            minimumDistance: health ? 0 : 6, coordinates: points, nextOffset: next, complete: complete)
    }

    /// The route the timeline shows when that differs from the recorded fixes:
    /// an edited route, or a street or rail match.
    private func displayedRoute(of move: MoveSegment, hasTrack: Bool) -> [CLLocationCoordinate2D]? {
        if let edited = move.manualRouteCoordinates { return edited }
        guard !hasTrack, move.importedRouteData == nil,
              RoadRouteMatchingPolicy.shouldMatch(move.transportMode) else { return nil }
        let fallback = MoveRouteGeometry.rawCoordinates(for: move)
        guard fallback.count > 1,
              let matched = move.cachedRouteCoordinates(
                for: MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)
              ),
              matched.count > 1 else { return nil }
        return matched
    }

    fileprivate func visit(id: UUID) throws -> ExplorationVisitInput? {
        var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == id }); descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first.map(visitInput)
    }

    private func visitInput(_ place: VisitPlace) -> ExplorationVisitInput {
        ExplorationVisitInput(coordinate: .init(place.coordinate), arrival: place.arrivalDate, departure: place.departureDate,
                                     provenance: place.provenance == .applePhotos ? .imported : .recorded)
    }
}

/// Random-access reader for the existing binary-plist imported-route envelope.
/// Only coordinate dictionaries requested by this slice are decoded; the payload
/// never becomes a second, whole-route array of points or CLLocation objects.
struct ExplorationCompactRouteReader {
    let data: Data
    private(set) var count: Int
    private let referenceWidth: Int
    private let offsetWidth: Int
    private let tableOffset: Int
    private let objectCount: Int
    private var pointsOffset: Int

    init(data: Data) throws {
        guard data.count >= 40, data.prefix(8) == Data("bplist00".utf8) else { throw ExplorationPreparationInputError.invalidGeometry }
        let trailer = data.count - 32
        let offsetWidth = Int(data[trailer + 6]), referenceWidth = Int(data[trailer + 7])
        guard (1...8).contains(offsetWidth), (1...8).contains(referenceWidth) else { throw ExplorationPreparationInputError.invalidGeometry }
        let objectCount = try Self.integer(data, at: trailer + 8, width: 8)
        let top = try Self.integer(data, at: trailer + 16, width: 8)
        let table = try Self.integer(data, at: trailer + 24, width: 8)
        guard objectCount > 0, top < objectCount, table >= 8,
              objectCount <= (trailer - table) / offsetWidth else { throw ExplorationPreparationInputError.invalidGeometry }
        self.data = data; self.offsetWidth = offsetWidth; self.referenceWidth = referenceWidth
        self.tableOffset = table; self.objectCount = objectCount
        // Initialize the stored fields before helpers inspect the object table.
        self.pointsOffset = 0; self.count = 0
        let root = try objectOffset(top)
        guard let pointsID = try dictionaryValue(root, key: "points"),
              let versionID = try dictionaryValue(root, key: "version"),
              try numeric(try objectOffset(versionID)) == 1 else { throw ExplorationPreparationInputError.invalidGeometry }
        let array = try objectOffset(pointsID)
        guard data[array] >> 4 == 0xA else { throw ExplorationPreparationInputError.invalidGeometry }
        let info = try length(at: array)
        guard info.count <= (table - info.offset) / referenceWidth else { throw ExplorationPreparationInputError.invalidGeometry }
        self.pointsOffset = info.offset
        self.count = info.count
    }

    private init(data: Data, count: Int, referenceWidth: Int, offsetWidth: Int, tableOffset: Int, objectCount: Int, pointsOffset: Int) {
        self.data = data; self.count = count; self.referenceWidth = referenceWidth; self.offsetWidth = offsetWidth
        self.tableOffset = tableOffset; self.objectCount = objectCount; self.pointsOffset = pointsOffset
    }

    func coordinate(at index: Int) throws -> ExplorationCoordinate {
        guard (0..<count).contains(index) else { throw ExplorationPreparationInputError.invalidGeometry }
        let id = try Self.integer(data, at: pointsOffset + index * referenceWidth, width: referenceWidth)
        let object = try objectOffset(id)
        guard let latID = try dictionaryValue(object, key: "latitude"),
              let lonID = try dictionaryValue(object, key: "longitude") else { throw ExplorationPreparationInputError.invalidGeometry }
        return ExplorationCoordinate(latitude: try numeric(try objectOffset(latID)), longitude: try numeric(try objectOffset(lonID)))
    }

    private func objectOffset(_ id: Int) throws -> Int {
        guard (0..<objectCount).contains(id) else { throw ExplorationPreparationInputError.invalidGeometry }
        let offset = try Self.integer(data, at: tableOffset + id * offsetWidth, width: offsetWidth)
        guard offset >= 8, offset < tableOffset else { throw ExplorationPreparationInputError.invalidGeometry }
        return offset
    }

    private func length(at offset: Int) throws -> (count: Int, offset: Int) {
        let short = Int(data[offset] & 15)
        if short < 15 { return (short, offset + 1) }
        guard offset + 1 < tableOffset, data[offset + 1] >> 4 == 1,
              data[offset + 1] & 15 <= 3 else { throw ExplorationPreparationInputError.invalidGeometry }
        let width = 1 << Int(data[offset + 1] & 15)
        return (try Self.integer(data, at: offset + 2, width: width), offset + 2 + width)
    }

    private func dictionaryValue(_ offset: Int, key: String) throws -> Int? {
        guard data[offset] >> 4 == 0xD else { throw ExplorationPreparationInputError.invalidGeometry }
        let info = try length(at: offset)
        guard info.count <= (tableOffset - info.offset) / (2 * referenceWidth) else { throw ExplorationPreparationInputError.invalidGeometry }
        for index in 0..<info.count {
            let keyID = try Self.integer(data, at: info.offset + index * referenceWidth, width: referenceWidth)
            if try string(try objectOffset(keyID)) == key {
                return try Self.integer(data, at: info.offset + (index + info.count) * referenceWidth, width: referenceWidth)
            }
        }
        return nil
    }

    private func string(_ offset: Int) throws -> String {
        let marker = data[offset] >> 4
        guard marker == 5 || marker == 6 else { throw ExplorationPreparationInputError.invalidGeometry }
        let info = try length(at: offset), width = marker == 5 ? 1 : 2
        guard info.count <= (tableOffset - info.offset) / width,
              let result = String(data: Data(data[info.offset..<info.offset + info.count * width]), encoding: marker == 5 ? .ascii : .utf16BigEndian) else {
            throw ExplorationPreparationInputError.invalidGeometry
        }
        return result
    }

    private func numeric(_ offset: Int) throws -> Double {
        let marker = data[offset] >> 4, exponent = Int(data[offset] & 15)
        guard exponent <= 3 else { throw ExplorationPreparationInputError.invalidGeometry }
        let width = 1 << exponent
        let bits = try Self.unsigned(data, at: offset + 1, width: width)
        if marker == 1 { return Double(Int64(bitPattern: bits)) }
        if marker == 2, width == 8 { return Double(bitPattern: bits) }
        if marker == 2, width == 4 { return Double(Float(bitPattern: UInt32(bits))) }
        throw ExplorationPreparationInputError.invalidGeometry
    }

    private static func unsigned(_ data: Data, at offset: Int, width: Int) throws -> UInt64 {
        guard offset >= 0, (1...8).contains(width), offset <= data.count - width else { throw ExplorationPreparationInputError.invalidGeometry }
        var result: UInt64 = 0
        for index in offset..<offset + width { result = result << 8 | UInt64(data[index]) }
        return result
    }
    private static func integer(_ data: Data, at offset: Int, width: Int) throws -> Int {
        let value = try unsigned(data, at: offset, width: width)
        guard value <= Int.max else { throw ExplorationPreparationInputError.invalidGeometry }
        return Int(value)
    }
}

private enum ExplorationJSONRouteReader {
    static func chunk(data: Data, offset: Int, maximum: Int) throws -> (points: [ExplorationCoordinate], next: Int, complete: Bool) {
        var index = max(0, offset), points: [ExplorationCoordinate] = []
        while index < data.count, points.count < maximum {
            let byte = data[index]
            if byte == 93 { return (points, index + 1, true) }
            if byte == 91 || byte == 44 || byte == 32 || byte == 10 || byte == 13 || byte == 9 { index += 1; continue }
            guard byte == 123 else { throw ExplorationPreparationInputError.invalidGeometry }
            let start = index
            while index < data.count, data[index] != 125 { index += 1 }
            guard index < data.count else { throw ExplorationPreparationInputError.invalidGeometry }
            index += 1
            points.append(try JSONDecoder().decode(ExplorationCoordinate.self, from: Data(data[start..<index])))
        }
        return (points, index, index == data.count)
    }
}

enum ExplorationPreparationInputError: LocalizedError {
    case invalidGeometry, sourceChanged
    var errorDescription: String? {
        switch self {
        case .invalidGeometry: "Recorded route geometry is invalid. The source history has been preserved; repair or reimport the affected route."
        case .sourceChanged: "Source evidence changed during preparation. This day will restart from its current saved evidence."
        }
    }
}

private struct ExplorationRasterStagingState: Codable {
    let sourceIdentity: String
    let jobIdentity: String?
    var history: ExplorationSourceHistoryGuard
    var manifest = ExplorationSourceManifest()
    var cursor: ExplorationRouteDayCursor
    var shardRevision: UInt64
    var facts = ExplorationCountrySourceFacts()
    var coordinateOffset = 0
    var coordinates: [ExplorationCoordinate] = []
    var coordinateIndex = 0
    var nextOffset = 0
    var chunkComplete = false
    var routeStarted = false
    var previous: ExplorationCoordinate?
    var coordinateCount = 0
    var continuationIndex = 0
    var publicationComplete = false
    var visitRow = 0
    var visitColumn = 0
    var assemblyBlockIndex = 0
    var assemblyByteOffset: UInt64 = 0
    var assemblyChecksum = ExplorationShardChecksum()

    init(input: ExplorationDayInput, revision: UInt64, jobIdentity: String?) {
        sourceIdentity = input.identity; self.jobIdentity = jobIdentity; history = input.history
        cursor = .init(dayKey: input.dayKey, sourceRevision: input.sourceRevision)
        shardRevision = revision
        if let dayID = input.dayID { manifest.memberIDs.insert(dayID) }
        if input.sourceRevision == "deleted" { manifest.phase = .complete }
    }

    mutating func finishRoute() {
        cursor.finishRoute(); coordinateOffset = 0; coordinates = []; coordinateIndex = 0
        nextOffset = 0; chunkComplete = false; routeStarted = false; previous = nil
    }
}

/// Private per-day output owned by the existing preparation cursor. Block writes
/// precede cursor writes: interruption can replay an OR operation, never skip it.
private final class ExplorationRasterStaging {
    let rootURL: URL
    let directory: URL
    private var buffers: [FogBlockID: [ExplorationLayer: FogBitmapBlock]] = [:]
    private let inMemory: Bool
    private static let emptyBitmap = try! FogBitmapBlock()
    /// `inMemory` keeps the day out of the staging files. It cannot resume, so
    /// it is only for days that finish in one go.
    init(rootURL: URL, dayKey: String, inMemory: Bool = false) {
        self.rootURL = rootURL
        self.inMemory = inMemory
        directory = rootURL.appendingPathComponent("v1/preparation-days/\(dayKey)", isDirectory: true)
    }
    var stateURL: URL { directory.appendingPathComponent("state.json") }
    var finalURL: URL { directory.appendingPathComponent("complete.exploration") }
    private var assemblyURL: URL { directory.appendingPathComponent("assembly.partial") }
    func load(input: ExplorationDayInput, revision: UInt64, jobIdentity: String?) throws -> ExplorationRasterStagingState {
        if FileManager.default.fileExists(atPath: stateURL.path) {
            let data = try ExplorationFileStorage.readData(from: stateURL)
            let previous = try? JSONDecoder().decode(ExplorationRasterStagingState.self, from: data)
            if let previous, previous.sourceIdentity == input.identity, previous.jobIdentity == jobIdentity { return previous }
            // Legacy/changed recipe or a new dirty generation starts only this
            // private source again; its old published shard stays authoritative.
            try FileManager.default.removeItem(at: directory)
            return ExplorationRasterStagingState(input: input, revision: revision, jobIdentity: jobIdentity)
        }
        return ExplorationRasterStagingState(input: input, revision: revision, jobIdentity: jobIdentity)
    }
    func reset(input: ExplorationDayInput, revision: UInt64, jobIdentity: String?) throws -> ExplorationRasterStagingState {
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        return ExplorationRasterStagingState(input: input, revision: revision, jobIdentity: jobIdentity)
    }
    func save(_ state: ExplorationRasterStagingState) throws {
        guard !inMemory else { return }
        try flush()
        try writeState(state)
    }
    func writeState(_ state: ExplorationRasterStagingState) throws {
        try ExplorationFileStorage.writeAtomically(try JSONEncoder().encode(state), to: stateURL)
    }
    func set(_ cell: FogCell, layer: ExplorationLayer) throws {
        let address = try FogRasterV1.address(for: cell)
        if !inMemory, buffers[address.block] == nil {
            if buffers.count >= 64 { try flush() }
            let url = blockURL(address.block)
            if FileManager.default.fileExists(atPath: url.path), let block = try ExplorationShardCodec.read(from: url).blocks.first {
                buffers[address.block] = Dictionary(uniqueKeysWithValues: block.layers.map { ($0.layer, $0.bitmap) })
            } else { buffers[address.block] = [:] }
        }
        buffers[address.block, default: [:]][layer, default: Self.emptyBitmap]
            .set(x: Int(address.localCellX), y: Int(address.localCellY))
    }
    var bufferedBlocks: [ExplorationShardBlock] {
        buffers.map { id, layers in ExplorationShardBlock(id: id, layers: layers.map { .init(layer: $0.key, bitmap: $0.value) }) }
    }
    func flush() throws {
        for (id, layers) in buffers {
            let block = ExplorationShardBlock(id: id, layers: layers.map { .init(layer: $0.key, bitmap: $0.value) })
            try ExplorationShardCodec.write(.init(sourceID: "private-staging", revision: 0, blocks: [block]), to: blockURL(id))
        }
        buffers.removeAll(keepingCapacity: true)
    }
    func blockIDs() throws -> [FogBlockID] {
        let path = directory.appendingPathComponent("blocks", isDirectory: true)
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: path, includingPropertiesForKeys: nil).compactMap { file in
            let parts = file.lastPathComponent.split(separator: "-")
            guard parts.count == 2, let x = UInt32(parts[0]), let y = UInt32(parts[1]) else { return nil }
            return FogBlockID(x: x, y: y)
        }.sorted()
    }
    /// The final canonical file is assembled through the same day cursor. Bytes
    /// written after its committed offset are discarded on resume, making a
    /// crash between file synchronization and cursor replacement replayable.
    func shard(input: ExplorationDayInput, state: inout ExplorationRasterStagingState,
               budget: ExplorationPreparationBudget) throws -> ExplorationShard? {
        if FileManager.default.fileExists(atPath: finalURL.path) { return try ExplorationShardCodec.read(from: finalURL) }
        let ids = try blockIDs()
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        if !manager.fileExists(atPath: assemblyURL.path) {
            manager.createFile(atPath: assemblyURL.path, contents: nil)
            try ExplorationFileStorage.applyProtection(to: assemblyURL)
            state.assemblyBlockIndex = 0; state.assemblyByteOffset = 0; state.assemblyChecksum = .init()
        }
        let handle = try FileHandle(forUpdating: assemblyURL)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        if size < state.assemblyByteOffset || state.assemblyBlockIndex > ids.count {
            // Corrupt/truncated disposable assembly does not discard the already
            // completed raster; rebuild only the final file from private blocks.
            state.assemblyBlockIndex = 0; state.assemblyByteOffset = 0; state.assemblyChecksum = .init()
        }
        try handle.truncate(atOffset: state.assemblyByteOffset)
        try handle.seek(toOffset: state.assemblyByteOffset)
        func append(_ bytes: Data, state: inout ExplorationRasterStagingState) throws {
            try handle.write(contentsOf: bytes)
            state.assemblyChecksum.update(bytes)
            state.assemblyByteOffset += UInt64(bytes.count)
        }
        do {
            if state.assemblyByteOffset == 0 {
                try append(ExplorationShardCodec.header(sourceID: "day:\(input.dayKey)", revision: state.shardRevision,
                    logicalStart: input.dayStart, logicalEnd: Calendar.current.date(byAdding: .day, value: 1, to: input.dayStart),
                    blockCount: ids.count), state: &state)
            }
            let stopIndex = min(ids.count, state.assemblyBlockIndex + budget.maximumAssemblyBlocks)
            let stopTime = ContinuousClock.now.advanced(by: .seconds(5))
            while state.assemblyBlockIndex < stopIndex, ContinuousClock.now < stopTime {
                try budget.check()
                guard let block = try ExplorationShardCodec.read(from: blockURL(ids[state.assemblyBlockIndex])).blocks.first else {
                    throw ExplorationShardError.truncated
                }
                try append(ExplorationShardCodec.blockBytes(block), state: &state)
                state.assemblyBlockIndex += 1
            }
            try handle.synchronize()
            try save(state)
            guard state.assemblyBlockIndex == ids.count else { return nil }
            try budget.check()
            try handle.write(contentsOf: ExplorationShardCodec.checksumTrailer(state.assemblyChecksum))
            try handle.synchronize(); try handle.close()
            try manager.moveItem(at: assemblyURL, to: finalURL)
            try ExplorationFileStorage.applyProtection(to: finalURL)
            return try ExplorationShardCodec.read(from: finalURL)
        } catch {
            // Committed offsets include only complete records. A short failed
            // write is truncated when this exact cursor is opened again.
            try? handle.synchronize()
            try save(state)
            throw error
        }
    }
    func removeOutput() throws {
        for path in [directory.appendingPathComponent("blocks", isDirectory: true), finalURL, assemblyURL]
            where FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
        buffers.removeAll()
    }
    private func blockURL(_ id: FogBlockID) -> URL { directory.appendingPathComponent("blocks/\(id.x)-\(id.y)") }
}

enum ExplorationPreparation {
    static let log = Logger(subsystem: "de.holgerkrupp.Moves", category: "ExplorationPreparation")
    static let isEnabledKey = "Moves.exploration.phaseA.enabled"

    private static let coordinator = ExplorationPreparationSingleFlight()
    private static let diagnostics = ExplorationPreparationDiagnostics()

    /// Migration shares the same single-writer gate as shard preparation so
    /// atomic replacements cannot race a worker reading or replacing a file.
    static func runProtectionMigrationBatch() async throws -> Bool {
        try await coordinator.acquire()
        do {
            let complete = try ExplorationFileProtectionMigration.run()
            await coordinator.release()
            return complete
        } catch {
            await coordinator.release()
            throw error
        }
    }

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
#if DEBUG
        userDefaults.bool(forKey: isEnabledKey)
#else
        // Phase A is intentionally silent in release builds. The preparation
        // worker is bounded and disposable, so production devices can slowly
        // build the data needed by the later user-facing Exploration rollout.
        true
#endif
    }

    /// Runs at most one bounded historical source unit by default. Nothing calls
    /// this from SwiftUI or launch in Phase A; a later rollout can enable it after
    /// the performance gate has been measured.
    static func runSlice(
        in modelContainer: ModelContainer,
        rootURL: URL = ExplorationStorageLocations.rootURL,
        budget: ExplorationPreparationBudget = ExplorationPreparationBudget(),
        executionContext: ExplorationPreparationExecutionContext = .foreground
    ) async throws -> ExplorationPreparationResult {
        try await coordinator.acquire()
        UserDefaults.standard.set(UUID().uuidString, forKey: "Moves.exploration.bg.activeSliceID")
        await diagnostics.start(stage: "slice-start")
        do {
            let result = try await runSliceExclusively(
                in: modelContainer,
                rootURL: rootURL,
                budget: budget,
                executionContext: executionContext
            )
            let lane = await diagnostics.failureContext().lane
            ExplorationPreparationBackgroundTask.recordCompletedSlice(days: result.daysProcessed, lane: lane)
            await coordinator.release()
            return result
        } catch {
            let errorQueue = await ExplorationWorkQueue.forRoot(rootURL)
            let failureContext = await diagnostics.failureContext()
            await diagnostics.fail(error.localizedDescription)
            if let itemID = failureContext.itemID {
                if let deferral = error as? ExplorationPreparationDeferralError {
                    try? await errorQueue.deferForResource(
                        itemID,
                        reason: deferral.reason.rawValue
                    )
                } else if error is CancellationError {
                    try? await errorQueue.deferAfterCancellation(itemID)
                } else if error is ProtectedDataUnavailableError {
                    try? await errorQueue.deferForProtectedData(itemID, error: "Protected Exploration file unavailable")
                } else {
                    try? await errorQueue.retry(itemID, error: error.localizedDescription)
                }
            }
            if let deferral = error as? ExplorationPreparationDeferralError {
                var checkpoint = (try? await ExplorationPreparationCheckpointStore(rootURL: rootURL).load())
                    ?? ExplorationPreparationCheckpoint()
                checkpoint.readiness = checkpoint.processedDayCount > 0 ? .partiallyReady : .notStarted
                checkpoint.lastDeferralReason = deferral.reason
                checkpoint.isProcessing = false
                checkpoint.processingLeaseUntil = nil
                checkpoint.updatedAt = .now
                try? await ExplorationPreparationCheckpointStore(rootURL: rootURL).save(checkpoint)
            } else if failureContext.itemID == nil,
               let dayKey = failureContext.dayKey,
               failureContext.lane == ExplorationWorkLane.historical.title {
                try? await errorQueue.enqueue(dayKeys: [dayKey], lane: .historical)
                var checkpoint = (try? await ExplorationPreparationCheckpointStore(rootURL: rootURL).load())
                    ?? ExplorationPreparationCheckpoint()
                checkpoint.readiness = .partiallyReady
                checkpoint.lastDeferralReason = nil
                checkpoint.isProcessing = false
                checkpoint.processingLeaseUntil = nil
                // The queue now owns this day's retry and backoff. Move the
                // cursor past a broken day so it cannot stop all later history.
                if !(error is CancellationError), !(error is ProtectedDataUnavailableError) {
                    checkpoint.nextDayKey = dayKey
                }
                checkpoint.updatedAt = .now
                try? await ExplorationPreparationCheckpointStore(rootURL: rootURL).save(checkpoint)
            } else {
                var checkpoint = (try? await ExplorationPreparationCheckpointStore(rootURL: rootURL).load())
                checkpoint?.isProcessing = false
                checkpoint?.processingLeaseUntil = nil
                checkpoint?.lastDeferralReason = nil
                checkpoint?.updatedAt = .now
                if let checkpoint {
                    try? await ExplorationPreparationCheckpointStore(rootURL: rootURL).save(checkpoint)
                }
            }
            await coordinator.release()
            throw error
        }
    }

    private static func runSliceExclusively(
        in modelContainer: ModelContainer,
        rootURL: URL,
        budget: ExplorationPreparationBudget,
        executionContext: ExplorationPreparationExecutionContext
    ) async throws -> ExplorationPreparationResult {
        let startedWorkAt = Date.now
        guard budget.maximumDays > 0 else {
            throw PreparationError.budgetExceeded
        }
        try budget.check(minimumRemaining: 1)
        try ExplorationPreparationResourceGate.check(context: executionContext)
        let checkpointStore = ExplorationPreparationCheckpointStore(rootURL: rootURL)
        var checkpoint = try await checkpointStore.load()
        let sourceWorker = ExplorationPreparationSourceWorker(modelContainer: modelContainer)

        let now = Date.now
        if checkpoint.startedAt == nil {
            checkpoint.startedAt = now
        }
        let checkpointLeaseExpired = checkpoint.processingLeaseUntil.map { $0 <= now }
            ?? (checkpoint.updatedAt.addingTimeInterval(15 * 60) <= now)
        if checkpoint.isProcessing, checkpointLeaseExpired {
            // Checkpoints written by older builds have no lease field. An old
            // processing marker is therefore treated as abandoned as well.
            checkpoint.isProcessing = false
            checkpoint.processingLeaseUntil = nil
        }
        checkpoint.lastDeferralReason = nil
        checkpoint.activeStage = .sourceFetch
        checkpoint.completedStageUnits = 0
        checkpoint.totalStageUnits = 1
        checkpoint.updatedAt = now
        try await checkpointStore.save(checkpoint)
        // Count the bounded DayTimeline work units, not LocationSample rows. This is
        // persisted for the debug projection and is never performed by SwiftUI.
        await diagnostics.start(stage: "source-fetch")
        try budget.check(minimumRemaining: 1)
        let currentDayCount = try await sourceWorker.dayCount()
        try budget.check(minimumRemaining: 1)
        await diagnostics.finish(stage: "source-fetch")
        checkpoint.completedStageUnits = 1
        checkpoint.updatedAt = .now
        checkpoint.totalDayCount = currentDayCount
        checkpoint.processedDayCount = max(checkpoint.processedDayCount, checkpoint.preparedShardCount)
        UserDefaults.standard.set(
            max(0, currentDayCount - checkpoint.processedDayCount),
            forKey: "Moves.exploration.historicalBacklog"
        )
        checkpoint.readiness = .preparing
        checkpoint.isProcessing = true
        checkpoint.processingLeaseUntil = Date.now.addingTimeInterval(15 * 60)
        checkpoint.activeStage = .routeInput
        checkpoint.completedStageUnits = 0
        checkpoint.totalStageUnits = 1
        checkpoint.updatedAt = now
        try await checkpointStore.save(checkpoint)

        let workQueue = await ExplorationWorkQueue.forRoot(rootURL)
        let queuedSnapshot = try await workQueue.snapshot()
        let reconciliationPending: Bool
        if budget.onlyDayKey != nil || queuedSnapshot.queuedCount + queuedSnapshot.processingCount > 0 {
            // Old completed receipts may need several metadata-history pages.
            // They must not delay a ready live/import/edit work item.
            reconciliationPending = true
        } else {
            reconciliationPending = try await ExplorationSourceReconciliation.reconcileSlice(
                worker: sourceWorker, rootURL: rootURL, checkpoint: &checkpoint,
                maximumDays: budget.defersRendering ? 64 : 1, deadline: budget.deadline
            )
        }
        try await checkpointStore.save(checkpoint)
        await diagnostics.start(stage: "route-input")
        try budget.check(minimumRemaining: 1)
        let backlogTurn = try await workQueue.shouldAdvanceHistoricalCursor()
        let shouldAdvanceHistorical = budget.onlyDayKey == nil && backlogTurn
        let claimedWork = shouldAdvanceHistorical ? [] : try await workQueue.claim(maximum: 1, onlyDayKey: budget.onlyDayKey)
        var claimedWorkID = claimedWork.first?.id
        if let claimed = claimedWork.first {
            await diagnostics.setWork(itemID: claimed.id, dayKey: claimed.dayKey, lane: claimed.lane.title)
        }

        var input: ExplorationDayInput
        let isQueuedWork = !claimedWork.isEmpty
        if let queued = claimedWork.first {
            if let value = try await sourceWorker.day(with: queued.dayKey) {
                input = value
            } else {
                // A deleted final day is still a replaceable contribution. Publish
                // its empty tombstone so stale explored cells and country facts go.
                let old = try await ExplorationShardFileStore(rootURL: rootURL).read(sourceID: "day:\(queued.dayKey)")
                input = ExplorationDayInput(dayKey: queued.dayKey, dayStart: old?.logicalStart ?? .distantPast,
                    identity: "deleted-v4", dayID: nil, history: try await sourceWorker.beginSourceHistory(dayKey: queued.dayKey),
                    routeCount: 0, sourceRevision: "deleted")
            }
        } else if budget.onlyDayKey == nil, let value = try await sourceWorker.nextDay(after: checkpoint.nextDayKey) {
            input = value
        } else {
            let outstanding = try await workQueue.snapshot()
            if budget.onlyDayKey == nil { try await workQueue.recordHistoricalCursorProgress() }
            let hasOutstanding = outstanding.queuedCount + outstanding.delayedCount + outstanding.processingCount > 0
            checkpoint.readiness = hasOutstanding || reconciliationPending ? .partiallyReady :
                (checkpoint.processedDayCount == 0 ? .notStarted : .ready)
            checkpoint.isProcessing = false; checkpoint.processingLeaseUntil = nil
            checkpoint.activeStage = .idle; checkpoint.activeDayKey = nil; checkpoint.activeLane = nil
            checkpoint.pendingDerivedWork = reconciliationPending
            checkpoint.updatedAt = .now
            try await checkpointStore.save(checkpoint)
            return ExplorationPreparationResult(daysProcessed: 0, routesProcessed: 0, blocksWritten: 0, checkpoint: checkpoint)
        }

        try budget.check(minimumRemaining: 1)
        checkpoint.activeDayKey = input.dayKey
        checkpoint.activeLane = isQueuedWork ? claimedWork.first?.lane : .historical
        checkpoint.completedStageUnits = 1
        checkpoint.processingLeaseUntil = Date.now.addingTimeInterval(15 * 60)
        checkpoint.updatedAt = .now
        try await checkpointStore.save(checkpoint)

        await diagnostics.finish(
            stage: "route-input",
            dayKey: input.dayKey,
            routeCount: input.routeCount,
            lane: isQueuedWork ? claimedWork.first?.lane.title : ExplorationWorkLane.historical.title
        )

        try budget.check(minimumRemaining: 1)
        try ExplorationPreparationResourceGate.check(context: executionContext)
        let sources = ExplorationShardFileStore(rootURL: rootURL)
        let sourceID = "day:\(input.dayKey)"
        let cache = ExplorationMergedCache(rootURL: rootURL, shardStore: sources)
        try budget.check(minimumRemaining: 1)
        let pendingShard = try await cache.pendingPreparationShard(sourceID: sourceID)
        let publishedShard = try await sources.read(sourceID: sourceID)
        let previousRevision = publishedShard?.revision ?? 0
        let staging = ExplorationRasterStaging(rootURL: rootURL, dayKey: input.dayKey)
        let jobIdentity = claimedWork.first.flatMap { item -> String? in
            // Historical retry leases continue the same private work after
            // expiration; explicit live/import/edit generations start fresh.
            guard item.lane != .historical else { return nil }
            return "\(item.enqueuedAt.timeIntervalSince1970)|\(item.generation ?? 0)"
        }
        let nextRevision = max(previousRevision, pendingShard?.revision ?? 0) + 1
        var state = try staging.load(input: input, revision: nextRevision, jobIdentity: jobIdentity)
        if state.publicationComplete, publishedShard?.revision != state.shardRevision {
            state = try staging.reset(input: input, revision: nextRevision, jobIdentity: jobIdentity)
        }
        var historyResult = try await sourceWorker.advanceSourceHistory(&state.history, dayKey: input.dayKey,
            memberIDs: state.manifest.memberIDs, routeIDs: Set(state.manifest.routes), deadline: budget.deadline)
        if budget.onlyDayKey != nil, case .pending = historyResult {
            // Drawing one recent day again is quicker than replaying everything
            // that was saved since an earlier window started it.
            historyResult = .changed
        }
        if case .changed = historyResult {
            // This descriptor's baseline was captured before its fresh source
            // metadata. A second change during the restart is caught at accept.
            if let fresh = try await sourceWorker.day(with: input.dayKey) { input = fresh }
            else {
                input = ExplorationDayInput(dayKey: input.dayKey, dayStart: input.dayStart,
                    identity: "deleted-v4", dayID: nil, history: try await sourceWorker.beginSourceHistory(dayKey: input.dayKey),
                    routeCount: 0, sourceRevision: "deleted")
            }
            state = try staging.reset(input: input, revision: nextRevision, jobIdentity: jobIdentity)
            historyResult = .valid
        }
        checkpoint.pendingDerivedWork = true
        checkpoint.sourceMovesTotal = input.routeCount
        if case .pending = historyResult {
            return try await yieldSource(reason: "source history", state: state, staging: staging,
                checkpoint: &checkpoint, checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
        }
        do {
            let manifestComplete = try await sourceWorker.advanceManifest(&state.manifest, dayKey: input.dayKey, budget: budget)
            state.continuationIndex += 1
            try staging.save(state)
            if !manifestComplete {
                return try await yieldSource(reason: "source manifest", state: state, staging: staging,
                    checkpoint: &checkpoint, checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
            }
        } catch { try staging.save(state); throw error }
        // A per-job generation stays stable while the native guard advances
        // across unrelated store saves. It is intentionally not a content hash.
        input.sourceRevision = state.cursor.sourceRevision
        input.routes = state.manifest.routes; input.visits = state.manifest.visits
        historyResult = try await sourceWorker.advanceSourceHistory(&state.history, dayKey: input.dayKey,
            memberIDs: state.manifest.memberIDs, routeIDs: Set(input.routes), deadline: budget.deadline)
        switch historyResult {
        case .changed:
            return try await restartChangedSource(from: input, worker: sourceWorker, staging: staging,
                revision: nextRevision, jobIdentity: jobIdentity, checkpoint: &checkpoint,
                checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
        case .pending:
            return try await yieldSource(reason: "source history", state: state, staging: staging,
                checkpoint: &checkpoint, checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
        case .valid: break
        }
        checkpoint.activeStage = .raster
        checkpoint.pendingDerivedWork = true
        checkpoint.sourceMovesTotal = input.routes.count
        checkpoint.sourceMovesProcessed = state.cursor.routeIndex
        checkpoint.updatedAt = .now
        try await checkpointStore.save(checkpoint)
        await diagnostics.start(stage: "raster", dayKey: input.dayKey, routeCount: input.routes.count)
        let complete = try await prepareRaster(input: input, worker: sourceWorker, staging: staging, state: &state, budget: budget)
        checkpoint.sourceMovesProcessed = state.cursor.routeIndex
        checkpoint.sampledCoordinateCount = state.coordinateCount
        checkpoint.rasterBlocksTouched = state.publicationComplete ? (publishedShard?.blocks.count ?? 0) : try staging.blockIDs().count
        checkpoint.continuationIndex = state.continuationIndex
        if !complete {
            checkpoint.lastYieldReason = "slice budget"
            checkpoint.readiness = .partiallyReady
            checkpoint.isProcessing = false; checkpoint.processingLeaseUntil = nil
            checkpoint.updatedAt = .now
            if let claimedWorkID { try await workQueue.continueLater(claimedWorkID) }
            try await checkpointStore.save(checkpoint)
            return ExplorationPreparationResult(daysProcessed: 0, routesProcessed: 0, blocksWritten: 0, checkpoint: checkpoint)
        }
        let shard: ExplorationShard
        if state.publicationComplete, let publishedShard { shard = publishedShard }
        else if let assembled = try staging.shard(input: input, state: &state, budget: budget) { shard = assembled }
        else {
            checkpoint.lastYieldReason = "shard assembly"
            checkpoint.readiness = .partiallyReady
            checkpoint.isProcessing = false; checkpoint.processingLeaseUntil = nil
            checkpoint.continuationIndex = state.continuationIndex
            checkpoint.updatedAt = .now
            if let claimedWorkID { try await workQueue.continueLater(claimedWorkID) }
            try await checkpointStore.save(checkpoint)
            return ExplorationPreparationResult(daysProcessed: 0, routesProcessed: 0, blocksWritten: 0, checkpoint: checkpoint)
        }
        // Never combine staged geometry from one source revision with a newer
        // authoritative save. Use a fresh context after final assembly too.
        historyResult = try await sourceWorker.advanceSourceHistory(&state.history, dayKey: input.dayKey,
            memberIDs: state.manifest.memberIDs, routeIDs: Set(input.routes), deadline: budget.deadline)
        switch historyResult {
        case .changed:
            return try await restartChangedSource(from: input, worker: sourceWorker, staging: staging,
                revision: nextRevision, jobIdentity: jobIdentity, checkpoint: &checkpoint,
                checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
        case .pending:
            return try await yieldSource(reason: "source history", state: state, staging: staging,
                checkpoint: &checkpoint, checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
        case .valid: break
        }
        await diagnostics.finish(stage: "raster", dayKey: input.dayKey, routeCount: input.routes.count)
        checkpoint.activeSourceRevision = shard.revision
        checkpoint.activeStage = .mergedCache
        checkpoint.completedStageUnits = 0
        checkpoint.totalStageUnits = nil
        checkpoint.processingLeaseUntil = Date.now.addingTimeInterval(15 * 60)
        checkpoint.updatedAt = .now
        try await checkpointStore.save(checkpoint)
        await diagnostics.start(stage: "merged-cache", dayKey: input.dayKey, routeCount: input.routes.count)
        // Always use the cache's durable publication journal, including foreground slices.
        let publicationDeadline = budget.deadline ?? ContinuousClock.now.advanced(by: .seconds(30))
        try await cache.replaceShard(shard, updateCountryPresence: false, deadline: publicationDeadline,
                                     defersRendering: budget.defersRendering)
        try await budget.afterSourcePublication?()
        try budget.check(minimumRemaining: 1)
        await diagnostics.finish(stage: "merged-cache", dayKey: input.dayKey, routeCount: input.routes.count)
        checkpoint.completedStageUnits = 1
        checkpoint.totalStageUnits = 1
        checkpoint.activeStage = .countryDayIndex
        checkpoint.processingLeaseUntil = Date.now.addingTimeInterval(15 * 60)
        checkpoint.updatedAt = .now
        try await checkpointStore.save(checkpoint)
        // Keep the compact country-day index moving with the same bounded
        // source unit. This is deliberately one-shard work and does not scan
        // the rest of the history from the preparation slice.
        await diagnostics.start(stage: "country-day-index", dayKey: input.dayKey, routeCount: input.routes.count)
        try await ExplorationCountryPresenceIndexStore(rootURL: rootURL).update(with: shard, sourceFacts: state.facts, deadline: budget.deadline)
        try budget.check(minimumRemaining: 1)
        try await cache.markCountryPresenceComplete(sourceID: sourceID, revision: shard.revision)
        try await cache.finalizePreparationMerge(sourceID: sourceID, revision: shard.revision)
        // A source save during cache/geography work must remain unfinished and
        // retryable rather than being accepted as the current complete day.
        historyResult = try await sourceWorker.advanceSourceHistory(&state.history, dayKey: input.dayKey,
            memberIDs: state.manifest.memberIDs, routeIDs: Set(input.routes), deadline: budget.deadline)
        switch historyResult {
        case .changed:
            return try await restartChangedSource(from: input, worker: sourceWorker, staging: staging,
                revision: nextRevision, jobIdentity: jobIdentity, checkpoint: &checkpoint,
                checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
        case .pending:
            return try await yieldSource(reason: "source history", state: state, staging: staging,
                checkpoint: &checkpoint, checkpointStore: checkpointStore, queue: workQueue, claimedWorkID: claimedWorkID)
        case .valid: break
        }
        state.publicationComplete = true
        try staging.save(state)
        // The small completion receipt survives; duplicate raster output does not.
        try staging.removeOutput()
        checkpoint.pendingDerivedWork = false
        checkpoint.completedStageUnits = 1
        checkpoint.totalStageUnits = 1
        checkpoint.updatedAt = .now
        await diagnostics.finish(stage: "country-day-index", dayKey: input.dayKey, routeCount: input.routes.count)
        checkpoint.activeStage = .checkpointCommit
        checkpoint.completedStageUnits = 0
        checkpoint.totalStageUnits = 1
        checkpoint.processingLeaseUntil = Date.now.addingTimeInterval(15 * 60)
        checkpoint.updatedAt = .now
        try await checkpointStore.save(checkpoint)
        var advancedHistoricalCursor = false
        if input.sourceRevision == "deleted" {
            if checkpoint.processedHistoricalDayKeys.remove(input.dayKey) != nil {
                checkpoint.processedDayCount = max(0, checkpoint.processedDayCount - 1)
                checkpoint.preparedShardCount = max(0, checkpoint.preparedShardCount - 1)
            }
        } else if !isQueuedWork {
            checkpoint.nextDayKey = input.dayKey
            checkpoint.processedThroughDayKey = input.dayKey
            if checkpoint.processedHistoricalDayKeys.insert(input.dayKey).inserted {
                checkpoint.preparedShardCount += 1
                checkpoint.processedDayCount += 1
                advancedHistoricalCursor = true
                UserDefaults.standard.set(Date.now, forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceAt")
                UserDefaults.standard.set(input.dayKey, forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceDay")
            }
        } else if claimedWork.first?.lane == .historical || (checkpoint.nextDayKey.map { input.dayKey <= $0 } ?? false) {
            if checkpoint.processedHistoricalDayKeys.insert(input.dayKey).inserted {
                checkpoint.preparedShardCount += 1
                checkpoint.processedDayCount += 1
                advancedHistoricalCursor = true
                UserDefaults.standard.set(Date.now, forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceAt")
                UserDefaults.standard.set(input.dayKey, forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceDay")
            }
            checkpoint.processedThroughDayKey = max(checkpoint.processedThroughDayKey ?? input.dayKey, input.dayKey)
        }
        checkpoint.readiness = .partiallyReady
        checkpoint.isProcessing = false
        checkpoint.processingLeaseUntil = nil
        checkpoint.activeStage = .checkpointCommit
        checkpoint.completedStageUnits = 1
        checkpoint.totalStageUnits = 1
        checkpoint.updatedAt = .now
        if advancedHistoricalCursor {
            checkpoint.successfulRuntime += max(0, Date.now.timeIntervalSince(startedWorkAt))
        }
        await diagnostics.start(stage: "checkpoint-commit", dayKey: input.dayKey, routeCount: input.routes.count)
        try await checkpointStore.save(checkpoint)
        await diagnostics.finish(stage: "checkpoint-commit", dayKey: input.dayKey, routeCount: input.routes.count)
        if let claimedWorkID {
            try await workQueue.complete(claimedWorkID, generation: claimedWork.first?.generation ?? 0)
        } else if !isQueuedWork {
            try await workQueue.recordHistoricalCursorProgress()
        }
        checkpoint.activeStage = .idle
        checkpoint.activeDayKey = nil
        checkpoint.activeLane = nil
        checkpoint.completedStageUnits = 0
        checkpoint.totalStageUnits = nil
        checkpoint.activeSourceRevision = nil
        checkpoint.lastDeferralReason = nil
        checkpoint.updatedAt = .now
        try await checkpointStore.save(checkpoint)
        return ExplorationPreparationResult(
            daysProcessed: 1,
            routesProcessed: input.routes.count,
            blocksWritten: shard.blocks.count,
            checkpoint: checkpoint
        )
    }

    /// Prepares many days that are new or only gained cells in one go: read and drawn in
    /// memory, then published together. Returns nil when at most days for the careful,
    /// resumable `runSlice` are left: edits that remove cells, broken or very large days.
    /// Those are queued and added to `skipping`. Interrupting a batch loses nothing but
    /// its few seconds of work.
    static func runBatch(
        in modelContainer: ModelContainer,
        rootURL: URL = ExplorationStorageLocations.rootURL,
        maximumDays: Int = 64,
        deadline: ContinuousClock.Instant? = nil,
        executionContext: ExplorationPreparationExecutionContext = .background,
        skipping: inout Set<String>
    ) async throws -> ExplorationPreparationResult? {
        try await coordinator.acquire()
        do {
            await diagnostics.start(stage: "batch")
            let result = try await runBatchExclusively(in: modelContainer, rootURL: rootURL, maximumDays: maximumDays,
                deadline: deadline, executionContext: executionContext, skipping: &skipping)
            await diagnostics.finish(stage: "batch", routeCount: result?.routesProcessed)
            if let result {
                ExplorationPreparationBackgroundTask.recordCompletedSlice(days: result.daysProcessed,
                                                                          lane: ExplorationWorkLane.historical.title)
            }
            await coordinator.release()
            return result
        } catch {
            await diagnostics.fail(error.localizedDescription)
            await coordinator.release()
            throw error
        }
    }

    private static func runBatchExclusively(
        in modelContainer: ModelContainer, rootURL: URL, maximumDays: Int, deadline: ContinuousClock.Instant?,
        executionContext: ExplorationPreparationExecutionContext, skipping: inout Set<String>
    ) async throws -> ExplorationPreparationResult? {
        try ExplorationPreparationResourceGate.check(context: executionContext)
        let startedAt = Date.now
        let budget = ExplorationPreparationBudget(deadline: deadline, maximumCells: .max, maximumCoordinates: .max,
            maximumRoutes: .max, maximumAssemblyBlocks: .max, maximumSourceRecords: .max)
        let checkpointStore = ExplorationPreparationCheckpointStore(rootURL: rootURL)
        var checkpoint = try await checkpointStore.load()
        let queue = await ExplorationWorkQueue.forRoot(rootURL)
        let worker = ExplorationPreparationSourceWorker(modelContainer: modelContainer)
        let sources = ExplorationShardFileStore(rootURL: rootURL)
        let cache = ExplorationMergedCache(rootURL: rootURL, shardStore: sources)

        // New and imported days first, but always some history as well.
        let skipped = skipping
        let queued = try await queue.ready(limit: maximumDays * 3 / 4) { !skipped.contains($0) }
        let queuedKeys = Set(queued.map(\.dayKey))
        let history = try await worker.dayKeys(after: checkpoint.nextDayKey, limit: maximumDays - queued.count)

        var days: [(state: ExplorationRasterStagingState, shard: ExplorationShard)] = []
        var finished = Set<String>()
        var unsuitable = [String]()
        var reached = checkpoint.nextDayKey
        var routes = 0, blocks = 0
        let work = queued.map(\.dayKey) + history.filter { !queuedKeys.contains($0) }
        if let first = work.first {
            // Captured before any day is read, see `wholeDay`.
            let guardedHistory = try await worker.beginSourceHistory(dayKey: first)
            let started = ContinuousClock.now
            for key in work {
                guard blocks < 8_192, ContinuousClock.now < started.advanced(by: .seconds(2)) else { break }
                let isQueued = queuedKeys.contains(key)
                if !isQueued {
                    let isWaiting = try await queue.contains(dayKey: key)
                    if try isWaiting || completedSourceRevision(dayKey: key, rootURL: rootURL) != nil {
                        // An import already filled it in, or the queue takes care of it.
                        if !isWaiting { finished.insert(key) }
                        reached = key
                        continue
                    }
                }
                do {
                    try budget.check(minimumRemaining: 1)
                    if let day = try await wholeDay(key, history: guardedHistory, worker: worker, sources: sources,
                                                    cache: cache, rootURL: rootURL, budget: budget) {
                        days.append(day)
                        finished.insert(key)
                        routes += day.state.manifest.routes.count
                        blocks += day.shard.blocks.count
                    } else { unsuitable.append(key) }
                } catch is CancellationError where !Task.isCancelled {
                    break // Out of time: publish what is ready.
                } catch let error where !(error is CancellationError || error is ProtectedDataUnavailableError) {
                    unsuitable.append(key) // `runSlice` reports the problem and backs off.
                }
                if !isQueued { reached = key }
            }
        }
        skipping.formUnion(unsuitable)
        let unsuitableHistory = unsuitable.filter { !queuedKeys.contains($0) }
        if !unsuitableHistory.isEmpty { try await queue.enqueue(dayKeys: unsuitableHistory, lane: .historical) }

        if !days.isEmpty {
            try await cache.publishAdditions(days.map(\.shard))
            try await ExplorationCountryPresenceIndexStore(rootURL: rootURL)
                .update(withDays: days.map { (shard: $0.shard, facts: $0.state.facts) })
            for day in days {
                // The same receipt a finished slice leaves, for later reconciliation.
                let staging = ExplorationRasterStaging(rootURL: rootURL, dayKey: day.state.cursor.dayKey)
                try staging.removeOutput()
                try staging.writeState(day.state)
            }
        }
        // Days that were only set aside still count as progress: others may wait behind them.
        guard reached != checkpoint.nextDayKey || !days.isEmpty || !unsuitable.isEmpty else { return nil }

        checkpoint.startedAt = checkpoint.startedAt ?? startedAt
        checkpoint.totalDayCount = try await worker.dayCount()
        let newlyProcessed = finished.subtracting(checkpoint.processedHistoricalDayKeys)
        checkpoint.processedHistoricalDayKeys.formUnion(newlyProcessed)
        checkpoint.preparedShardCount += newlyProcessed.count
        checkpoint.processedDayCount = max(checkpoint.processedDayCount + newlyProcessed.count, checkpoint.preparedShardCount)
        if let reached, reached != checkpoint.nextDayKey {
            checkpoint.nextDayKey = reached
            checkpoint.processedThroughDayKey = max(checkpoint.processedThroughDayKey ?? reached, reached)
            UserDefaults.standard.set(Date.now, forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceAt")
            UserDefaults.standard.set(reached, forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceDay")
        }
        UserDefaults.standard.set(max(0, (checkpoint.totalDayCount ?? 0) - checkpoint.processedDayCount),
                                  forKey: "Moves.exploration.historicalBacklog")
        checkpoint.successfulRuntime += Date.now.timeIntervalSince(startedAt)
        checkpoint.readiness = .partiallyReady
        checkpoint.lastDeferralReason = nil
        checkpoint.updatedAt = .now
        try await checkpointStore.save(checkpoint)
        try await queue.complete(queued.filter { finished.contains($0.dayKey) })
        return ExplorationPreparationResult(daysProcessed: finished.count, routesProcessed: routes,
                                            blocksWritten: blocks, checkpoint: checkpoint)
    }

    /// Draws one day in memory, or returns nil if it needs `runSlice`.
    private static func wholeDay(
        _ dayKey: String, history: ExplorationSourceHistoryGuard, worker: ExplorationPreparationSourceWorker,
        sources: ExplorationShardFileStore, cache: ExplorationMergedCache, rootURL: URL, budget: ExplorationPreparationBudget
    ) async throws -> (state: ExplorationRasterStagingState, shard: ExplorationShard)? {
        guard let day = try await worker.wholeDay(dayKey, history: history) else { return nil }
        let sourceID = "day:\(dayKey)"
        let old = try await sources.read(sourceID: sourceID)
        var state = ExplorationRasterStagingState(input: day.input, revision: (old?.revision ?? 0) + 1, jobIdentity: nil)
        state.manifest = day.manifest
        let staging = ExplorationRasterStaging(rootURL: rootURL, dayKey: dayKey, inMemory: true)
        guard try await prepareRaster(input: day.input, worker: day, staging: staging, state: &state, budget: budget) else { return nil }
        let shard = ExplorationShard(sourceID: sourceID, revision: state.shardRevision, logicalStart: day.input.dayStart,
            logicalEnd: Calendar.current.date(byAdding: .day, value: 1, to: day.input.dayStart), blocks: staging.bufferedBlocks)
        guard try await cache.onlyAdds(shard, to: old) else { return nil }
        state.publicationComplete = true
        return (state, shard)
    }

    /// Runs independently checkpointed slices for as long as one window of
    /// execution lasts. Each iteration remains bounded and cancellable; the
    /// window ends at its deadline, a resource signal, or an empty backlog.
    static func runBackgroundWindow(
        in modelContainer: ModelContainer,
        rootURL: URL = ExplorationStorageLocations.rootURL,
        sliceBudget: ExplorationPreparationBudget = ExplorationPreparationBudget(),
        maximumSlices: Int = 10_000,
        maximumDuration: TimeInterval = 240
    ) async throws -> [ExplorationPreparationResult] {
        guard maximumSlices > 0, maximumDuration > 0 else { return [] }
        let clock = ContinuousClock()
        let requestedDeadline = clock.now.advanced(by: .seconds(maximumDuration))
        let deadline: ContinuousClock.Instant
        if let existingDeadline = sliceBudget.deadline, existingDeadline < requestedDeadline {
            deadline = existingDeadline
        } else {
            deadline = requestedDeadline
        }
        var results: [ExplorationPreparationResult] = []
        var consecutiveFailures = 0

#if DEBUG
        // Older trips get street and rail routes only where Exploration was
        // switched on: matching sends their course to Apple and OpenStreetMap.
        if isEnabled(), !ProcessInfo.processInfo.isRunningUnitTests {
            let matchingDeadline = clock.now.advanced(by: .seconds(maximumDuration / 4))
            let matcher = await Task.detached(priority: .utility) {
                InferredMoveRouteMatchingWorker(modelContainer: modelContainer)
            }.value
            await matcher.matchOlderTrips(limit: 8, until: matchingDeadline)
        }
#endif

        let cache = ExplorationMergedCache(rootURL: rootURL, shardStore: ExplorationShardFileStore(rootURL: rootURL))
        // Keep part of the window for drawing what was prepared in it.
        let renderReserve = min(30, maximumDuration / 5)
        let preparationDeadline = deadline.advanced(by: .seconds(-renderReserve))
        var unrenderedDays = 0
        var skipping = Set<String>()

        while results.count < maximumSlices,
              clock.now.advanced(by: .seconds(sliceBudget.deadlineSafetyInterval + 1)) < preparationDeadline {
            try Task.checkCancellation()
            try ExplorationPreparationResourceGate.check(context: .background)

            var boundedBudget = ExplorationPreparationBudget(
                maximumDays: 1,
                deadline: deadline,
                deadlineSafetyInterval: sliceBudget.deadlineSafetyInterval,
                maximumCells: sliceBudget.maximumCells,
                maximumCoordinates: sliceBudget.maximumCoordinates,
                maximumRoutes: sliceBudget.maximumRoutes,
                maximumAssemblyBlocks: sliceBudget.maximumAssemblyBlocks,
                maximumSourceRecords: sliceBudget.maximumSourceRecords,
                afterSourcePublication: sliceBudget.afterSourcePublication
            )
            boundedBudget.defersRendering = true
            let result: ExplorationPreparationResult
            do {
                let skippedBefore = skipping.count
                if let batch = try await runBatch(in: modelContainer, rootURL: rootURL, deadline: preparationDeadline,
                                                  executionContext: .background, skipping: &skipping) {
                    consecutiveFailures = 0
                    results.append(batch)
                    unrenderedDays += batch.daysProcessed
                    if unrenderedDays >= 512 {
                        do { try await cache.renderDirtyTiles(deadline: deadline) }
                        catch is CancellationError where !Task.isCancelled { break }
                        unrenderedDays = 0
                    }
                    // A day that needs a careful slice must not wait for all of history.
                    if skipping.count == skippedBefore { continue }
                }
                result = try await runSlice(
                    in: modelContainer,
                    rootURL: rootURL,
                    budget: boundedBudget,
                    executionContext: .background
                )
            } catch is CancellationError where !Task.isCancelled {
                break // The window's own deadline; the slice resumes later.
            } catch let error where !(error is CancellationError || error is ExplorationPreparationDeferralError
                                      || error is ProtectedDataUnavailableError) {
                // The failing day is queued with backoff; keep preparing others.
                consecutiveFailures += 1
                if consecutiveFailures >= 3 { throw error }
                continue
            }
            consecutiveFailures = 0
            results.append(result)
            unrenderedDays += result.daysProcessed
            if unrenderedDays >= 32 {
                do { try await cache.renderDirtyTiles(deadline: deadline) }
                catch is CancellationError where !Task.isCancelled { break }
                unrenderedDays = 0
            }

            // A zero-day result means there is no next DayTimeline work unit.
            if result.daysProcessed == 0 && !result.checkpoint.pendingDerivedWork { break }
            await Task.yield()
        }

        do { try await cache.renderDirtyTiles(deadline: deadline) }
        catch is CancellationError where !Task.isCancelled {
            // The dirty list keeps the rest for the next window.
        }
        return results
    }

    /// Works through waiting imports and history while Moves is in use. It rests as long as
    /// it works, and leaves days that need `runSlice` to the background windows.
    static func fillHistory(in modelContainer: ModelContainer,
                            rootURL: URL = ExplorationStorageLocations.rootURL) async throws {
        let cache = ExplorationMergedCache(rootURL: rootURL, shardStore: ExplorationShardFileStore(rootURL: rootURL))
        var skipping = Set<String>()
        var undrawnDays = 0
        while true {
            let started = ContinuousClock.now
            let batch = try await runBatch(in: modelContainer, rootURL: rootURL,
                                           executionContext: .whileActive, skipping: &skipping)
            undrawnDays += batch?.daysProcessed ?? 0
            if undrawnDays >= 256 || (batch == nil && undrawnDays > 0) {
                try await cache.renderDirtyTiles()
                undrawnDays = 0
            }
            guard batch != nil else { return }
            try await Task.sleep(for: started.duration(to: .now))
        }
    }

    /// Queues recent days that have never been drawn, for example because their
    /// queue entry was lost. Changed days are queued by the recording itself.
    /// Returns the recent day keys, newest first.
    static func queueMissingRecentDays(in modelContainer: ModelContainer,
                                       rootURL: URL = ExplorationStorageLocations.rootURL,
                                       limit: Int = 14) async throws -> [String] {
        let dayKeys = try await ExplorationPreparationSourceWorker(modelContainer: modelContainer).recentDayKeys(limit: limit)
        let queue = await ExplorationWorkQueue.forRoot(rootURL)
        for dayKey in dayKeys {
            guard try await !queue.contains(dayKey: dayKey),
                  try completedSourceRevision(dayKey: dayKey, rootURL: rootURL) == nil else { continue }
            try await queue.enqueue(dayKeys: [dayKey], lane: .live)
        }
        return dayKeys
    }

    /// Draws the queued days among `dayKeys` in the given order, each one
    /// completely and including its zoom levels, before the older backlog.
    @discardableResult
    static func prepareQueuedDays(_ dayKeys: [String], in modelContainer: ModelContainer,
                                  rootURL: URL = ExplorationStorageLocations.rootURL,
                                  executionContext: ExplorationPreparationExecutionContext = .foreground) async throws -> Int {
        let queue = await ExplorationWorkQueue.forRoot(rootURL)
        var prepared = 0
        for dayKey in dayKeys {
            var failures = 0
            // A day that is still recording can restart; the limit keeps it from
            // holding up the days before it.
            for _ in 0..<20 {
                guard try await queue.contains(dayKey: dayKey) else { break }
                var budget = ExplorationPreparationBudget(maximumCells: 1_048_576, maximumCoordinates: 20_000,
                    maximumRoutes: 1_000, maximumAssemblyBlocks: 4_096, maximumSourceRecords: 2_048)
                budget.onlyDayKey = dayKey
                do {
                    let result = try await runSlice(in: modelContainer, rootURL: rootURL, budget: budget,
                                                    executionContext: executionContext)
                    if result.daysProcessed > 0 { prepared += 1; break }
                } catch let error where !(error is CancellationError || error is ExplorationPreparationDeferralError
                                          || error is ProtectedDataUnavailableError) {
                    // The queue keeps the day; go on with the others.
                    failures += 1
                    if failures >= 2 { break }
                }
            }
        }
        return prepared
    }

    /// Draws zoom levels that an interrupted window left behind, so the map
    /// never shows fog over days that are already prepared.
    static func renderMissingTiles(rootURL: URL = ExplorationStorageLocations.rootURL) async throws {
        try await coordinator.acquire()
        do {
            try await ExplorationMergedCache(rootURL: rootURL, shardStore: ExplorationShardFileStore(rootURL: rootURL))
                .renderMissingTiles()
            await coordinator.release()
        } catch {
            await coordinator.release()
            throw error
        }
    }

    static func completedSourceRevision(dayKey: String, rootURL: URL) throws -> String? {
        let staging = ExplorationRasterStaging(rootURL: rootURL, dayKey: dayKey)
        guard FileManager.default.fileExists(atPath: staging.stateURL.path) else { return nil }
        let data = try ExplorationFileStorage.readData(from: staging.stateURL)
        guard let state = try? JSONDecoder().decode(ExplorationRasterStagingState.self, from: data) else { return nil }
        return state.publicationComplete ? state.cursor.sourceRevision : nil
    }

    static func reconcileCompletedSource(dayKey: String, rootURL: URL, worker: ExplorationPreparationSourceWorker,
                                         deadline: ContinuousClock.Instant? = nil) async throws -> ExplorationSourceHistoryResult {
        let staging = ExplorationRasterStaging(rootURL: rootURL, dayKey: dayKey)
        guard FileManager.default.fileExists(atPath: staging.stateURL.path) else { return .changed }
        let data = try ExplorationFileStorage.readData(from: staging.stateURL)
        guard var state = try? JSONDecoder().decode(ExplorationRasterStagingState.self, from: data),
              state.publicationComplete else { return .changed }
        if let input = try await worker.day(with: dayKey) {
            guard input.identity == state.sourceIdentity else { return .changed }
        } else { return state.cursor.sourceRevision == "deleted" ? .valid : .changed }
        let result = try await worker.advanceSourceHistory(&state.history, dayKey: dayKey,
            memberIDs: state.manifest.memberIDs, routeIDs: Set(state.manifest.routes), deadline: deadline)
        switch result {
        case .valid, .pending: try staging.save(state)
        case .changed: break
        }
        return result
    }

    private static func restartChangedSource(from input: ExplorationDayInput,
                                             worker: ExplorationPreparationSourceWorker,
                                             staging: ExplorationRasterStaging, revision: UInt64, jobIdentity: String?,
                                             checkpoint: inout ExplorationPreparationCheckpoint,
                                             checkpointStore: ExplorationPreparationCheckpointStore,
                                             queue: ExplorationWorkQueue, claimedWorkID: String?) async throws -> ExplorationPreparationResult {
        let fresh: ExplorationDayInput
        if let descriptor = try await worker.day(with: input.dayKey) { fresh = descriptor }
        else {
            fresh = ExplorationDayInput(dayKey: input.dayKey, dayStart: input.dayStart, identity: "deleted-v4",
                dayID: nil, history: try await worker.beginSourceHistory(dayKey: input.dayKey), routeCount: 0, sourceRevision: "deleted")
        }
        // This same slice may already have published its planned revision.
        // Fresh evidence must supersede both authoritative and pending output;
        // reusing an equal revision could lose the codec's content tie-break.
        let sourceID = "day:\(input.dayKey)"
        let sources = ExplorationShardFileStore(rootURL: staging.rootURL)
        let published = try await sources.read(sourceID: sourceID)?.revision ?? 0
        let cache = ExplorationMergedCache(rootURL: staging.rootURL, shardStore: sources)
        let pending = try await cache.pendingPreparationShard(sourceID: sourceID)?.revision ?? 0
        let restartRevision = max(revision, max(published, pending) + 1)
        let state = try staging.reset(input: fresh, revision: restartRevision, jobIdentity: jobIdentity)
        return try await yieldSource(reason: "source changed", state: state, staging: staging, checkpoint: &checkpoint,
            checkpointStore: checkpointStore, queue: queue, claimedWorkID: claimedWorkID)
    }

    private static func yieldSource(reason: String, state: ExplorationRasterStagingState,
                                     staging: ExplorationRasterStaging,
                                     checkpoint: inout ExplorationPreparationCheckpoint,
                                     checkpointStore: ExplorationPreparationCheckpointStore,
                                     queue: ExplorationWorkQueue, claimedWorkID: String?) async throws -> ExplorationPreparationResult {
        try staging.save(state)
        checkpoint.lastYieldReason = reason; checkpoint.activeStage = .sourceFetch
        checkpoint.pendingDerivedWork = true; checkpoint.readiness = .partiallyReady
        checkpoint.isProcessing = false; checkpoint.processingLeaseUntil = nil
        checkpoint.continuationIndex = state.continuationIndex; checkpoint.updatedAt = .now
        if let claimedWorkID { try await queue.continueLater(claimedWorkID) }
        try await checkpointStore.save(checkpoint)
        return ExplorationPreparationResult(daysProcessed: 0, routesProcessed: 0, blocksWritten: 0, checkpoint: checkpoint)
    }

    private static func prepareRaster(input: ExplorationDayInput, worker: some ExplorationDaySource,
                                      staging: ExplorationRasterStaging, state: inout ExplorationRasterStagingState,
                                      budget: ExplorationPreparationBudget) async throws -> Bool {
        let resolver = try? ExplorationCountryResolver.bundled()
        if let resolver { state.facts.datasetVersion = resolver.datasetVersion }
        let firstRoute = state.cursor.routeIndex
        let firstCoordinates = state.coordinateCount
        let started = ContinuousClock.now
        var cells = 0
        func shouldYield(_ value: ExplorationRasterStagingState) -> Bool {
            cells >= budget.maximumCells || value.coordinateCount - firstCoordinates >= budget.maximumCoordinates ||
            value.cursor.routeIndex - firstRoute >= budget.maximumRoutes ||
            ContinuousClock.now >= started.advanced(by: .seconds(20))
        }
        do {
            while state.cursor.stage == .routes {
                try budget.check()
                if shouldYield(state) { break }
                guard state.cursor.routeIndex < input.routes.count else { state.cursor.beginVisits(); break }
                guard let route = try await worker.route(id: input.routes[state.cursor.routeIndex], offset: state.coordinateOffset, limit: 256) else {
                    throw ExplorationPreparationInputError.sourceChanged
                }
                if !state.routeStarted {
                    state.facts.beginMove(id: route.id, start: route.start, end: route.end, distance: route.distance,
                                          provenance: route.provenance, isFlight: route.layer == .flight)
                    state.routeStarted = true
                }
                if state.coordinates.isEmpty {
                    state.coordinates = route.coordinates; state.coordinateIndex = 0
                    state.nextOffset = route.nextOffset; state.chunkComplete = route.complete
                }
                while state.coordinateIndex < state.coordinates.count {
                    try budget.check()
                    if shouldYield(state) { break }
                    let coordinate = state.coordinates[state.coordinateIndex]
                    guard let address = try? FogRasterV1.address(for: coordinate.clCoordinate) else {
                        state.coordinateIndex += 1; state.coordinateCount += 1; continue
                    }
                    if let previous = state.previous, state.cursor.lineCursor == nil {
                        let distance = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                            .distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
                        if distance < route.minimumDistance {
                            state.coordinateIndex += 1; state.coordinateCount += 1; continue
                        }
                    }
                    if state.cursor.lineCursor == nil {
                        let previous = state.previous ?? coordinate
                        guard let from = try? FogRasterV1.address(for: previous.clCoordinate) else { throw ExplorationPreparationInputError.invalidGeometry }
                        state.cursor.beginSegment(routeIndex: state.cursor.routeIndex, segmentIndex: state.cursor.segmentIndex,
                                                  from: from.cell, to: address.cell)
                        if let resolver { state.facts.addSegment(from: previous.clCoordinate, to: coordinate.clCoordinate, resolver: resolver) }
                    }
                    var line = state.cursor.lineCursor!
                    do {
                        let batch = try line.advance(maximumElements: min(4_096, budget.maximumCells - cells)) { cell in
                            if cells.isMultiple(of: 512) { try budget.check() }
                            try staging.set(cell, layer: route.layer); cells += 1
                        }
                        state.cursor.lineCursor = line
                        if batch.isComplete {
                            state.cursor.finishSegment(); state.previous = coordinate
                            state.coordinateIndex += 1; state.coordinateCount += 1
                        }
                    } catch { state.cursor.lineCursor = line; throw error }
                    if cells.isMultiple(of: 4_096) { try staging.save(state) }
                }
                if state.coordinateIndex == state.coordinates.count {
                    state.coordinates = []; state.coordinateOffset = state.nextOffset
                    if state.chunkComplete { state.facts.finishMove(); state.finishRoute() }
                }
            }
            while state.cursor.stage == .visits, !shouldYield(state) {
                try budget.check()
                guard state.cursor.visitIndex < input.visits.count else { state.cursor.finish(); break }
                guard let visit = try await worker.visit(id: input.visits[state.cursor.visitIndex]) else { throw ExplorationPreparationInputError.sourceChanged }
                guard let address = try? FogRasterV1.address(for: visit.coordinate.clCoordinate) else { state.cursor.finishVisit(); continue }
                let latitudeScale = max(cos(visit.coordinate.latitude * .pi / 180), 0.05)
                let radius = max(1, Int(ceil(50 / (9.5546 * latitudeScale))))
                let width = radius * 2 + 1
                // Store row/column progress too: even visits near the projection's
                // latitude limit can yield without restarting their entire disk.
                while state.visitRow < width, !shouldYield(state) {
                    try budget.check()
                    let y = state.visitRow - radius
                    while state.visitColumn < width, !shouldYield(state) {
                        let x = state.visitColumn - radius
                        if Double(x * x + y * y).squareRoot() * 9.5546 * latitudeScale <= 50 {
                            let world = Int(FogRasterV1.globalCellDimension)
                            let globalX = ((Int(address.cell.coordinate.x) + x) % world + world) % world
                            let globalY = Int(address.cell.coordinate.y) + y
                            if (0..<world).contains(globalY) {
                                try staging.set(.init(coordinate: .init(x: UInt32(globalX), y: UInt32(globalY))), layer: .visits)
                                cells += 1
                            }
                        }
                        state.visitColumn += 1
                    }
                    if state.visitColumn == width { state.visitRow += 1; state.visitColumn = 0 }
                }
                if state.visitRow == width {
                    if let resolver { state.facts.addVisit(coordinate: visit.coordinate.clCoordinate, arrival: visit.arrival,
                                                           departure: visit.departure, provenance: visit.provenance, resolver: resolver) }
                    state.cursor.finishVisit(); state.visitRow = 0; state.visitColumn = 0
                }
            }
            state.continuationIndex += 1
            try staging.save(state)
            return state.cursor.isComplete
        } catch {
            // File output may be ahead of the persisted cursor, which is safe:
            // replay is an idempotent OR and facts commit with the same cursor.
            try staging.save(state)
            throw error
        }
    }

    private enum PreparationError: Error {
        case budgetExceeded
    }
}

actor ExplorationPreparationDiagnostics {
    private struct Event: Codable {
        var stage: String
        var runID: String?
        var sliceID: String?
        var sequence: Int
        var context: String
        var dayKey: String?
        var routeCount: Int?
        var lane: String?
        var itemID: String?
        var startedAt: Date
        var endedAt: Date?
        var durationMilliseconds: Double?
        var error: String?
    }

    private var current: Event?
    private var sequence = 0
    private let key: String

    init(key: String = "Moves.exploration.preparation.lastStage") {
        self.key = key
    }

    func start(stage: String, dayKey: String? = nil, routeCount: Int? = nil, lane: String? = nil) {
        sequence += 1
        let previous = stage == "slice-start" ? nil : current
        current = Event(
            stage: stage,
            runID: UserDefaults.standard.string(forKey: "Moves.exploration.bg.activeRunID"),
            sliceID: UserDefaults.standard.string(forKey: "Moves.exploration.bg.activeSliceID"),
            sequence: sequence,
            context: UserDefaults.standard.string(forKey: "Moves.exploration.bg.activeContext") ?? "foreground",
            dayKey: dayKey ?? previous?.dayKey,
            routeCount: routeCount ?? previous?.routeCount,
            lane: lane ?? previous?.lane,
            itemID: previous?.itemID,
            startedAt: .now,
            endedAt: nil,
            durationMilliseconds: nil,
            error: nil
        )
        persist()
    }

    func finish(stage: String, dayKey: String? = nil, routeCount: Int? = nil, lane: String? = nil) {
        if current?.stage != stage {
            start(stage: stage, dayKey: dayKey, routeCount: routeCount, lane: lane)
        }
        guard var event = current else { return }
        event.dayKey = dayKey ?? event.dayKey
        event.routeCount = routeCount ?? event.routeCount
        event.lane = lane ?? event.lane
        event.endedAt = .now
        let duration = max(0, event.endedAt!.timeIntervalSince(event.startedAt) * 1_000)
        event.durationMilliseconds = duration
        current = event
        let durationKey = "Moves.exploration.preparation.stageDurations.\(stage)"
        var durations = UserDefaults.standard.array(forKey: durationKey) as? [Double] ?? []
        durations.append(duration)
        if durations.count > 128 { durations.removeFirst(durations.count - 128) }
        UserDefaults.standard.set(durations, forKey: durationKey)
        persist()
    }

    func fail(_ message: String) {
        guard var event = current else { return }
        event.error = message
        event.endedAt = .now
        current = event
        persist()
    }

    func setWork(itemID: String, dayKey: String, lane: String) {
        guard var event = current else { return }
        event.itemID = itemID
        event.dayKey = dayKey
        event.lane = lane
        current = event
        persist()
    }

    func clearWork() {
        guard var event = current else { return }
        event.itemID = nil
        event.lane = nil
        current = event
        persist()
    }

    func failureContext() -> (dayKey: String?, lane: String?, itemID: String?) {
        (current?.dayKey, current?.lane, current?.itemID)
    }

    private func persist() {
        guard let current, let data = try? JSONEncoder().encode(current) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

struct ExplorationBGRunDiagnostic: Codable, Equatable, Sendable, Identifiable {
    enum Outcome: String, Codable, Sendable { case running, completed, failed, expired, cancelled, deferred, interrupted }
    let id: String
    let startedAt: Date
    var endedAt: Date?
    var outcome: Outcome
    var lastError: String?
    var completedHistoricalDays = 0
    var completedLiveItems = 0
    var runtime: TimeInterval { max(0, (endedAt ?? .now).timeIntervalSince(startedAt)) }
}

enum ExplorationBGRunOutcomePolicy {
    static func canTransition(from current: ExplorationBGRunDiagnostic.Outcome, to proposed: ExplorationBGRunDiagnostic.Outcome) -> Bool {
        current == .running && proposed != .running
    }
}

enum ExplorationDiagnosticReport {
    static func make(defaults: UserDefaults = .standard, checkpoint: ExplorationPreparationCheckpoint?, queue: ExplorationWorkQueueSnapshot?, migration: ExplorationFileProtectionMigration.Status) -> String {
        let runs = (try? JSONDecoder().decode([ExplorationBGRunDiagnostic].self, from: defaults.data(forKey: "Moves.exploration.bg.runs") ?? Data())) ?? []
        let latest = runs.suffix(10).map { "\($0.id.prefix(8)) \($0.startedAt.formatted(date: .numeric, time: .shortened)) \($0.outcome.rawValue) runtime=\(Int($0.runtime))s historical=\($0.completedHistoricalDays) live=\($0.completedLiveItems)" }.joined(separator: "\n")
        let failure = defaults.dictionary(forKey: "Moves.exploration.protectedReadFailure")
        let protectionFailure = failure.map { values in
            "Protected-file event: \(values["timestamp"] as? Date ?? .distantPast), \(values["domain"] as? String ?? "unknown") \(values["code"] as? Int ?? 0), protection \(values["protectionClass"] as? String ?? "unknown"), resolved \(values["resolved"] as? Bool ?? false)"
        } ?? "Protected-file event: none"
        let stageLine: String
        if let data = defaults.data(forKey: "Moves.exploration.preparation.lastStage"),
           let stage = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let name = stage["stage"] as? String ?? "unknown"
            let timestamp = (stage["startedAt"] as? TimeInterval).map(Date.init(timeIntervalSinceReferenceDate:)) ?? .distantPast
            let state = stage["endedAt"] == nil ? "unfinished" : "finished"
            stageLine = "Last stage: \(name), \(state), started \(timestamp.formatted(date: .numeric, time: .shortened))"
        } else {
            stageLine = "Last stage: none"
        }
        let recentQueueFailures = queue?.recentFailures.map { "\($0.lane.title) attempt \($0.attempts), retry \($0.nextEligibleAt?.formatted(date: .numeric, time: .shortened) ?? "ready")" }.joined(separator: "; ") ?? "none"
        return [
            "Exploration preparation diagnostics",
            "Historical: \(checkpoint?.processedDayCount ?? 0)/\(checkpoint?.totalDayCount ?? 0), through \(checkpoint?.processedThroughDayKey ?? "unknown")",
            "Last successful historical advance: \(defaults.string(forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceDay") ?? "none") at \((defaults.object(forKey: "Moves.exploration.lastSuccessfulHistoricalAdvanceAt") as? Date)?.formatted(date: .numeric, time: .shortened) ?? "unknown")",
            "Queue: \(queue?.queuedCount ?? 0) queued, \(queue?.delayedCount ?? 0) delayed, \(queue?.processingCount ?? 0) processing",
            "Queue failures/backoff: \(recentQueueFailures)",
            "Last preparation deferral: \(checkpoint?.lastDeferralReason?.rawValue ?? "none")",
            stageLine,
            "Migration v\(migration.version): \(migration.migratedFiles) files changed of \(migration.candidateEntries) entries, \(migration.remainingEntries.map(String.init) ?? "unknown") entries remaining, complete \(migration.isComplete)",
            protectionFailure,
            "Recent BG runs:\n\(latest.isEmpty ? "none" : latest)"
        ].joined(separator: "\n")
    }
}

enum ExplorationSchedulingPolicy {
    /// A missing earliest date means the request is already eligible. Keep it;
    /// only replace a dated request when newly urgent work is earlier.
    static func shouldReplace(
        existingEarliest: Date?,
        existingRequiresExternalPower: Bool = false,
        desiredEarliest: Date,
        desiredRequiresExternalPower: Bool = false
    ) -> Bool {
        if let existingEarliest, existingEarliest < desiredEarliest { return false }
        if existingRequiresExternalPower && !desiredRequiresExternalPower { return true }
        if !existingRequiresExternalPower && desiredRequiresExternalPower { return false }
        guard let existingEarliest else { return false }
        return desiredEarliest < existingEarliest
    }
}

enum ExplorationPreparationResourceGate {
    /// No import runs yet at launch. A flag left by a terminated import would
    /// otherwise stop preparation until some later import finishes.
    static func clearInterruptedImport(userDefaults: UserDefaults = .standard) {
        userDefaults.set(false, forKey: "Moves.routeImport.isActive")
    }

    static func check(
        context: ExplorationPreparationExecutionContext = .foreground,
        userDefaults: UserDefaults = .standard
    ) throws {
        try Task.checkCancellation()
        if let reason = deferralReason(context: context, userDefaults: userDefaults) {
            throw ExplorationPreparationDeferralError(reason: reason)
        }
    }

    static func deferralReason(
        context: ExplorationPreparationExecutionContext = .foreground,
        userDefaults: UserDefaults = .standard
    ) -> ExplorationPreparationDeferralReason? {
        #if canImport(UIKit)
        if context == .background {
            switch UIApplication.shared.backgroundRefreshStatus {
            case .denied, .restricted:
                return .backgroundRefreshUnavailable
            case .available:
                break
            @unknown default:
                return .backgroundRefreshUnavailable
            }
        }
        guard UIApplication.shared.isProtectedDataAvailable else {
            return .protectedDataUnavailable
        }
        #endif
        if context != .visibleMap, ProcessInfo.processInfo.isLowPowerModeEnabled {
            return .lowPowerMode
        }
        switch ProcessInfo.processInfo.thermalState {
        case .serious, .critical:
            return .thermalState
        default:
            break
        }

        // Import is authoritative and explicitly wins over derived work. The
        // importer can set this process-wide flag around a long foreground
        // import without coupling the two actors or starting another query.
        if context != .whileActive, userDefaults.bool(forKey: "Moves.routeImport.isActive") {
            return .importActive
        }

        #if os(iOS) || os(tvOS) || os(watchOS)
        if !ExplorationFileProtectionMigration.status().isComplete {
            return .fileProtectionMigrationIncomplete
        }
        #endif

        return nil
    }
}

private actor ExplorationPreparationSingleFlight {
    private var isOccupied = false

    func acquire() async throws {
        // Polling is intentionally sparse and cancellation-aware. A checked
        // continuation would need a second actor protocol to remove a waiter
        // safely when its task is cancelled.
        while isOccupied {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        isOccupied = true
    }

    func release() {
        isOccupied = false
    }
}

#if !os(macOS)
enum ExplorationPreparationBackgroundTask {
    static let taskIdentifier = "de.holgerkrupp.Moves.explorationPreparation"
    private static let defaults = UserDefaults.standard
    private static let pendingKey = "Moves.exploration.bg.pendingDate"
    private static let scheduleDecisionKey = "Moves.exploration.bg.lastScheduleDecision"
    private static let submitErrorKey = "Moves.exploration.bg.lastSubmitError"

    static func register() {
        ExplorationPreparationResourceGate.clearInterruptedImport()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else {
                defaults.set("Unexpected background task type", forKey: scheduleDecisionKey)
                task.setTaskCompleted(success: false)
                return
            }
            handle(task)
        }
    }

    static func schedule(now: Date = .now, urgent: Bool = false) {
        guard ExplorationPreparation.isEnabled() else { return }
        if let reason = ExplorationPreparationResourceGate.deferralReason(context: .background) {
            defaults.set("Deferred: \(reason.rawValue)", forKey: scheduleDecisionKey)
            defaults.set(now, forKey: "Moves.exploration.bg.lastScheduleAt")
            return
        }
        guard ExplorationFileProtectionMigration.status().isComplete else {
            defaults.set("Deferred: file-protection migration incomplete", forKey: scheduleDecisionKey)
            defaults.set(now, forKey: "Moves.exploration.bg.lastScheduleAt")
            return
        }
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = backlogIsSubstantial && !urgent
        request.earliestBeginDate = urgent || backlogIsSubstantial ? now : nextRunDate(now: now)
        BGTaskScheduler.shared.getPendingTaskRequests { pending in
            let existing = pending.first { $0.identifier == taskIdentifier }
            let existingProcessingRequest = existing as? BGProcessingTaskRequest
            if let existing,
               !ExplorationSchedulingPolicy.shouldReplace(
                   existingEarliest: existing.earliestBeginDate,
                   existingRequiresExternalPower: existingProcessingRequest?.requiresExternalPower ?? false,
                   desiredEarliest: request.earliestBeginDate!,
                   desiredRequiresExternalPower: request.requiresExternalPower
               ) {
                defaults.set(existing.earliestBeginDate, forKey: pendingKey)
                defaults.set("Existing request retained", forKey: scheduleDecisionKey)
                return
            }
            if existing != nil {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
            }
            do {
                try BGTaskScheduler.shared.submit(request)
                defaults.set(request.earliestBeginDate, forKey: pendingKey)
                defaults.set("Submitted", forKey: scheduleDecisionKey)
                defaults.removeObject(forKey: submitErrorKey)
                defaults.set(now, forKey: "Moves.exploration.bg.lastScheduleAt")
            } catch {
                defaults.set("Submission failed", forKey: scheduleDecisionKey)
                defaults.set(error.localizedDescription, forKey: submitErrorKey)
                defaults.set(now, forKey: "Moves.exploration.bg.lastScheduleAt")
            }
        }
    }

    @MainActor private static var backgroundingRun: Task<Void, Never>?
    @MainActor private static var backgroundingRunStartedAt: Date?

    /// BGProcessing grants are rare. Also use a few of the seconds iOS allows
    /// after Moves leaves the screen, where nobody is waiting on the CPU.
    @MainActor
    static func runAfterBackgrounding(in container: ModelContainer, now: Date = .now) {
        guard ExplorationPreparation.isEnabled(), backgroundingRun == nil,
              backgroundingRunStartedAt.map({ now.timeIntervalSince($0) >= 10 * 60 }) ?? true,
              ExplorationPreparationResourceGate.deferralReason(context: .background) == nil else { return }
        var assertion = UIBackgroundTaskIdentifier.invalid
        func endAssertion() {
            guard assertion != .invalid else { return }
            UIApplication.shared.endBackgroundTask(assertion)
            assertion = .invalid
        }
        assertion = UIApplication.shared.beginBackgroundTask(withName: "ExplorationPreparation") {
            MainActor.assumeIsolated {
                backgroundingRun?.cancel()
                endAssertion()
            }
        }
        guard assertion != .invalid else { return }
        backgroundingRunStartedAt = now
        backgroundingRun = Task(priority: .utility) { @MainActor in
            // Cancellation and failures are recorded by the slice and retried.
            _ = try? await ExplorationPreparation.runBackgroundWindow(in: container, maximumDuration: 20)
            backgroundingRun = nil
            endAssertion()
        }
    }

    /// Returning to the app takes priority over derived map work.
    @MainActor
    static func cancelAfterBackgroundingRun() {
        backgroundingRun?.cancel()
    }

#if DEBUG
    @MainActor private static var activeRun: Task<Void, Never>?
    @MainActor private static var activeFill: Task<Void, Never>?
    @MainActor private static var fillsAgain = false

    /// Brings the last days up to date when Moves opens, then goes on with older ones.
    /// Only debug builds show the map, so release builds leave this to their background
    /// windows.
    @MainActor
    static func updateRecentDaysWhileActive(in container: ModelContainer) {
        guard ExplorationPreparation.isEnabled(), activeRun == nil else { return }
        activeRun = Task.detached(priority: .utility) {
            // Failures stay queued for the map or the next window.
            if let days = try? await ExplorationPreparation.queueMissingRecentDays(in: container) {
                _ = try? await ExplorationPreparation.prepareQueuedDays(days, in: container)
            }
            await MainActor.run {
                activeRun = nil
                fillHistoryWhileActive(in: container)
            }
        }
    }

    /// Fills in imported and older days while Moves is open. `.background` would be
    /// throttled to a fraction of the speed; the pauses keep this one out of the way.
    @MainActor
    static func fillHistoryWhileActive(in container: ModelContainer) {
        guard ExplorationPreparation.isEnabled(), UIApplication.shared.applicationState == .active,
              !ProcessInfo.processInfo.isRunningUnitTests else { return }
        guard activeFill == nil else { fillsAgain = true; return }
        fillsAgain = false
        activeFill = Task.detached(priority: .utility) {
            try? await ExplorationPreparation.fillHistory(in: container)
            await MainActor.run {
                activeFill = nil
                // More days were imported just as this run was ending.
                if fillsAgain { fillHistoryWhileActive(in: container) }
            }
        }
    }

    @MainActor
    static func cancelActiveRun() {
        activeRun?.cancel()
        activeFill?.cancel()
    }
#endif

    static func reconcileInterruptedRun(now: Date = .now) {
        guard defaults.bool(forKey: "Moves.exploration.bg.isProcessing"),
              let startedAt = defaults.object(forKey: "Moves.exploration.bg.lastStart") as? Date,
              startedAt.addingTimeInterval(15 * 60) <= now,
              let runID = defaults.string(forKey: "Moves.exploration.bg.activeRunID") else { return }
        updateRun(id: runID, outcome: .interrupted, error: nil)
        defaults.set(false, forKey: "Moves.exploration.bg.isProcessing")
        defaults.removeObject(forKey: "Moves.exploration.bg.activeRunID")
        defaults.removeObject(forKey: "Moves.exploration.bg.activeSliceID")
        defaults.removeObject(forKey: "Moves.exploration.bg.activeContext")
    }

    static func recordCompletedSlice(days: Int, lane: String?) {
        guard let runID = defaults.string(forKey: "Moves.exploration.bg.activeRunID") else { return }
        var runs = (try? JSONDecoder().decode([ExplorationBGRunDiagnostic].self, from: defaults.data(forKey: "Moves.exploration.bg.runs") ?? Data())) ?? []
        guard let index = runs.firstIndex(where: { $0.id == runID && $0.outcome == .running }) else { return }
        if lane == ExplorationWorkLane.live.title { runs[index].completedLiveItems += max(0, days) }
        if lane == ExplorationWorkLane.historical.title { runs[index].completedHistoricalDays += max(0, days) }
        if let data = try? JSONEncoder().encode(runs) { defaults.set(data, forKey: "Moves.exploration.bg.runs") }
    }

    private static var backlogIsSubstantial: Bool {
        defaults.integer(forKey: "Moves.exploration.historicalBacklog") > 30
    }

    static func nextRunDate(
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        if let tonight = calendar.date(bySettingHour: 3, minute: 0, second: 0, of: startOfToday), tonight > now {
            return tonight
        }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now
        return calendar.date(bySettingHour: 3, minute: 0, second: 0, of: tomorrow) ?? tomorrow
    }

    private static func handle(_ task: BGProcessingTask) {
        reconcileInterruptedRun()
        let runID = UUID().uuidString
        defaults.set(runID, forKey: "Moves.exploration.bg.activeRunID")
        defaults.set("background", forKey: "Moves.exploration.bg.activeContext")
        defaults.set(Date.now, forKey: "Moves.exploration.bg.lastStart")
        defaults.set(true, forKey: "Moves.exploration.bg.isProcessing")
        defaults.removeObject(forKey: pendingKey)
        recordRun(ExplorationBGRunDiagnostic(id: runID, startedAt: .now, endedAt: nil, outcome: .running))
        var didComplete = false
        let completionLock = NSLock()
        func finish(_ success: Bool, result: String) {
            completionLock.lock()
            guard !didComplete else { completionLock.unlock(); return }
            didComplete = true
            completionLock.unlock()
            defaults.set(false, forKey: "Moves.exploration.bg.isProcessing")
            let outcome: ExplorationBGRunDiagnostic.Outcome = result == "Completed"
                ? .completed
                : (result == "Expired"
                    ? .expired
                    : (result == "Cancelled"
                        ? .cancelled
                        : (result.hasPrefix("Deferred") ? .deferred : .failed)))
            updateRun(id: runID, outcome: outcome, error: outcome == .failed ? result : nil)
            defaults.removeObject(forKey: "Moves.exploration.bg.activeRunID")
            defaults.removeObject(forKey: "Moves.exploration.bg.activeSliceID")
            defaults.removeObject(forKey: "Moves.exploration.bg.activeContext")
            task.setTaskCompleted(success: success)
            schedule()
        }
        let work = Task {
            do {
                let container = try await MainActor.run { try MovesApp.makeModelContainer() }
                _ = try await ExplorationPreparation.runBackgroundWindow(in: container)
                finish(!Task.isCancelled, result: Task.isCancelled ? "Cancelled" : "Completed")
            } catch {
                if let deferral = error as? ExplorationPreparationDeferralError {
                    finish(false, result: "Deferred: \(deferral.reason.rawValue)")
                } else {
                    finish(false, result: Task.isCancelled ? "Cancelled" : "Failed: \(error.localizedDescription)")
                }
            }
        }
        task.expirationHandler = {
            defaults.set(Date.now, forKey: "Moves.exploration.bg.lastExpiration")
            work.cancel()
            finish(false, result: "Expired")
        }
    }

    private static func recordRun(_ run: ExplorationBGRunDiagnostic) {
        var runs = (try? JSONDecoder().decode([ExplorationBGRunDiagnostic].self, from: defaults.data(forKey: "Moves.exploration.bg.runs") ?? Data())) ?? []
        runs.append(run)
        if runs.count > 10 { runs.removeFirst(runs.count - 10) }
        if let data = try? JSONEncoder().encode(runs) { defaults.set(data, forKey: "Moves.exploration.bg.runs") }
    }

    private static func updateRun(id: String, outcome: ExplorationBGRunDiagnostic.Outcome, error: String?) {
        var runs = (try? JSONDecoder().decode([ExplorationBGRunDiagnostic].self, from: defaults.data(forKey: "Moves.exploration.bg.runs") ?? Data())) ?? []
        guard let index = runs.firstIndex(where: { $0.id == id }),
              ExplorationBGRunOutcomePolicy.canTransition(from: runs[index].outcome, to: outcome) else { return }
        runs[index].outcome = outcome
        runs[index].endedAt = .now
        runs[index].lastError = error
        if let data = try? JSONEncoder().encode(runs) { defaults.set(data, forKey: "Moves.exploration.bg.runs") }
    }
}
#else
enum ExplorationPreparationBackgroundTask {
    @MainActor private static var activity: NSBackgroundActivityScheduler?

    /// macOS has no BGTaskScheduler; the system picks quiet moments instead.
    @MainActor
    static func startMacActivity(in container: ModelContainer) {
        guard activity == nil else { return }
        ExplorationPreparationResourceGate.clearInterruptedImport()
        let scheduler = NSBackgroundActivityScheduler(identifier: "de.holgerkrupp.Moves.explorationPreparation")
        scheduler.repeats = true
        scheduler.interval = 15 * 60
        scheduler.tolerance = 5 * 60
        scheduler.qualityOfService = .background
        scheduler.schedule { completion in
            Task(priority: .background) {
                if ExplorationPreparation.isEnabled() {
                    _ = try? await ExplorationPreparation.runBackgroundWindow(in: container, maximumDuration: 60)
                }
                completion(.finished)
            }
        }
        activity = scheduler
    }

    static func register() {}
    static func schedule() {}
    static func reconcileInterruptedRun(now: Date = .now) {}
    static func recordCompletedSlice(days: Int, lane: String?) {}
}
#endif
