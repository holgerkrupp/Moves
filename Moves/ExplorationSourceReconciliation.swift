import Foundation
import SwiftData

/// A bounded safety net for changes that did not reach the immediate enqueue
/// hooks, including remote deletions and termination immediately after a save.
/// It runs only inside the existing preparation worker, never on a UI/save path.
enum ExplorationSourceReconciliation {
    static func reconcileSlice(
        worker: ExplorationPreparationSourceWorker,
        rootURL: URL,
        checkpoint: inout ExplorationPreparationCheckpoint,
        maximumDays: Int = 1,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> Bool {
        // Immediate hooks cover ordinary changes; this walks every day, so a
        // completed safety-net sweep is not repeated more than daily.
        if let completedAt = checkpoint.sourceReconciliationCompletedAt,
           Date.now.timeIntervalSince(completedAt) < 24 * 60 * 60 {
            return false
        }
        let workQueue = await ExplorationWorkQueue.forRoot(rootURL)
        let limit = max(1, maximumDays)
        let stopTime = ContinuousClock.now.advanced(by: .seconds(2))
        if !checkpoint.sourceReconciliationDeleting {
            let keys = try await worker.dayKeys(after: checkpoint.sourceReconciliationAfterDayKey, limit: limit)
            for key in keys {
                try check(deadline)
                let completed = try ExplorationPreparation.completedSourceRevision(dayKey: key, rootURL: rootURL)
                let history = try await ExplorationPreparation.reconcileCompletedSource(
                    dayKey: key, rootURL: rootURL, worker: worker, deadline: deadline
                )
                if case .pending = history { return true }
                // Unprepared future days already belong to the historical
                // cursor. Older inserted days and prepared revisions need repair.
                let alreadyTraversed = checkpoint.nextDayKey.map { key <= $0 } ?? false
                if case .changed = history, completed != nil || alreadyTraversed {
                    try await workQueue.enqueue(dayKeys: [key], lane: .synchronizedShard)
                }
                checkpoint.sourceReconciliationAfterDayKey = key
                if ContinuousClock.now >= stopTime { return true }
            }
            if keys.count == limit { return true }
            checkpoint.sourceReconciliationDeleting = true
        }

        let keys = try preparedDayKeys(rootURL: rootURL)
        // File inventory contains compact identifiers only, never shard bitmaps.
        let after = checkpoint.sourceReconciliationAfterDeletedDayKey
        let page = Array(keys.filter { key in after.map { key > $0 } ?? true }.prefix(limit))
        for key in page {
            try check(deadline)
            let exists = try await worker.containsDay(withKey: key)
            if !exists,
               try ExplorationPreparation.completedSourceRevision(dayKey: key, rootURL: rootURL) != "deleted" {
                try await workQueue.enqueue(dayKeys: [key], lane: .synchronizedShard)
            }
            checkpoint.sourceReconciliationAfterDeletedDayKey = key
            if ContinuousClock.now >= stopTime { return true }
        }
        if page.count == limit { return true }
        checkpoint.sourceReconciliationAfterDayKey = nil
        checkpoint.sourceReconciliationAfterDeletedDayKey = nil
        checkpoint.sourceReconciliationDeleting = false
        checkpoint.sourceReconciliationCompletedAt = .now
        return false
    }

    /// Only authoritative Timeline-day sources are rederived. Undated imported
    /// Fog evidence remains independent of SwiftData and is never removed here.
    static func preparedDayKeys(rootURL: URL) throws -> [String] {
        let directory = rootURL.appending(path: "v1/sources", directoryHint: .isDirectory)
        let files = FileManager.default.fileExists(atPath: directory.path)
            ? try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) : []
        let published: [String] = files
            .filter { $0.pathExtension == "exploration" }
            .compactMap { file in
                var name = file.deletingPathExtension().lastPathComponent.replacing("_", with: "/").replacing("-", with: "+")
                name += String(repeating: "=", count: (4 - name.utf8.count % 4) % 4)
                guard let data = Data(base64Encoded: name), let sourceID = String(data: data, encoding: .utf8),
                      sourceID.hasPrefix("day:") else { return nil }
                return String(sourceID.dropFirst(4))
            }
        // A remote deletion can arrive before a partial source has ever been
        // published. Include private cursor owners so their staged coordinates
        // and bitmaps are removed by the same queued tombstone path.
        let staging = rootURL.appending(path: "v1/preparation-days", directoryHint: .isDirectory)
        let staged = FileManager.default.fileExists(atPath: staging.path)
            ? try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
                .filter { FileManager.default.fileExists(atPath: $0.appending(path: "state.json").path) }
                .map(\.lastPathComponent) : []
        return Set(published + staged).sorted()
    }

    private static func check(_ deadline: ContinuousClock.Instant?) throws {
        try Task.checkCancellation()
        if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
    }
}

extension ExplorationPreparationSourceWorker {
    func containsDay(withKey key: String) throws -> Bool {
        try modelContext.fetchCount(FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == key })) > 0
    }
}
