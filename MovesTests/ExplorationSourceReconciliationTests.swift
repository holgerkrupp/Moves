import Foundation
import CoreLocation
import SwiftData
import XCTest
@testable import Moves

@MainActor
final class ExplorationSourceReconciliationTests: XCTestCase {
    func testNativeHistoryGuardResumesUnrelatedTransactionWithoutRestartingSource() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000))
        let other = DayTimeline(dayStart: day.dayStart.addingTimeInterval(86_400))
        context.insert(day); context.insert(other)
        try context.save()
        let worker = ExplorationPreparationSourceWorker(modelContainer: container)
        var guardState = try await worker.beginSourceHistory(dayKey: day.dayKey)
        for index in 0..<8 {
            let sample = LocationSample(location: CLLocation(latitude: 48, longitude: 11), source: .significantChange,
                                        dedupeKey: "history-unrelated-\(index)", deviceIdentifier: "history")
            context.insert(sample); sample.dayTimeline = other
        }
        try context.save()
        var pending = 0
        var valid = false
        for _ in 0..<32 {
            let result = try await worker.advanceSourceHistory(&guardState, dayKey: day.dayKey,
                memberIDs: [day.persistentModelID], routeIDs: [], maximumChanges: 1)
            if case .valid = result { valid = true; break }
            guard case .pending = result else { return XCTFail("Unrelated recording must not restart this day's scan") }
            pending += 1
            guardState = try JSONDecoder().decode(ExplorationSourceHistoryGuard.self, from: JSONEncoder().encode(guardState))
        }
        XCTAssertTrue(valid)
        XCTAssertGreaterThan(pending, 0)
    }

    func testNativeHistoryGuardDetectsInteriorEditAndSampleReassignment() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000))
        let other = DayTimeline(dayStart: day.dayStart.addingTimeInterval(86_400))
        context.insert(day); context.insert(other)
        let sample = LocationSample(location: CLLocation(latitude: 48, longitude: 11), source: .significantChange,
                                    dedupeKey: "history-interior", deviceIdentifier: "history")
        context.insert(sample); sample.dayTimeline = day
        try context.save()
        let worker = ExplorationPreparationSourceWorker(modelContainer: container)
        var guardState = try await worker.beginSourceHistory(dayKey: day.dayKey)
        sample.latitude += 0.001
        try context.save()
        let edit = try await worker.advanceSourceHistory(&guardState, dayKey: day.dayKey,
            memberIDs: [day.persistentModelID], routeIDs: [])
        guard case .changed = edit else { return XCTFail("An interior coordinate edit must invalidate the fingerprint") }
        guardState = try await worker.beginSourceHistory(dayKey: day.dayKey)
        sample.dayTimeline = other
        try context.save()
        let reassignment = try await worker.advanceSourceHistory(&guardState, dayKey: day.dayKey,
            memberIDs: [day.persistentModelID], routeIDs: [])
        guard case .changed = reassignment else { return XCTFail("Moving evidence away must invalidate its former day") }
    }

    func testPrunedNativeHistoryRestartsSourceWithoutDeletingAuthoritativeRecords() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000))
        context.insert(day); try context.save()
        let worker = ExplorationPreparationSourceWorker(modelContainer: container)
        var guardState = try await worker.beginSourceHistory(dayKey: day.dayKey)
        let bookmark = try XCTUnwrap(guardState.validatedTransactionID)
        // This isolated test simulates another consumer pruning old history.
        // Production Exploration never deletes native store transactions.
        let descriptor = HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate { $0.transactionIdentifier <= bookmark })
        try context.deleteHistory(descriptor)
        context.insert(DayTimeline(dayStart: day.dayStart.addingTimeInterval(86_400)))
        try context.save()
        let result = try await worker.advanceSourceHistory(&guardState, dayKey: day.dayKey,
            memberIDs: [day.persistentModelID], routeIDs: [])
        guard case .changed = result else { return XCTFail("A pruned bookmark cannot certify an old source snapshot") }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DayTimeline>()), 2)
    }

    func testHistoryGuardSelectsAuthoritativeStoreDespiteNewerLocalCacheTransactions() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000))
        context.insert(day); try context.save()
        for index in 0..<4 {
            context.insert(ShareMapAggregate(periodKey: "cache-\(index)", period: .day, periodStart: day.dayStart,
                                            sourceSignature: "cache", tracksData: Data()))
            try context.save()
        }
        let worker = ExplorationPreparationSourceWorker(modelContainer: container)
        var guardState = try await worker.beginSourceHistory(dayKey: day.dayKey)
        XCTAssertEqual(guardState.storeIdentifier, day.persistentModelID.storeIdentifier)
        context.insert(ShareMapAggregate(periodKey: "cache-later", period: .day, periodStart: day.dayStart,
                                        sourceSignature: "later", tracksData: Data()))
        try context.save()
        let result = try await worker.advanceSourceHistory(&guardState, dayKey: day.dayKey,
            memberIDs: [day.persistentModelID], routeIDs: [])
        guard case .valid = result else { return XCTFail("Disposable cache writes must not invalidate authoritative source work") }
    }

    func testOlderInsertedDayIsDurablyQueuedWithoutMutationHook() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000))
        let key = day.dayKey
        context.insert(day)
        try context.save()
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var checkpoint = ExplorationPreparationCheckpoint()
        checkpoint.nextDayKey = "9999-12-31"
        let pending = try await ExplorationSourceReconciliation.reconcileSlice(
            worker: ExplorationPreparationSourceWorker(modelContainer: container), rootURL: root,
            checkpoint: &checkpoint, maximumDays: 1
        )
        XCTAssertTrue(pending)
        // A newly constructed actor reads the persisted queue after termination.
        let recovered = try await ExplorationWorkQueue(rootURL: root).claim(maximum: 1)
        XCTAssertEqual(recovered.map(\.dayKey), [key])
    }

    func testDeletedDayIsQueuedWhileImportedFogIsPreserved() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExplorationShardFileStore(rootURL: root)
        try await store.write(ExplorationShard(sourceID: "day:2020-01-02", revision: 1, blocks: []))
        try await store.write(ExplorationShard(sourceID: "imported-fog:user-evidence", revision: 1, blocks: []))
        var checkpoint = ExplorationPreparationCheckpoint()
        _ = try await ExplorationSourceReconciliation.reconcileSlice(
            worker: ExplorationPreparationSourceWorker(modelContainer: container), rootURL: root,
            checkpoint: &checkpoint, maximumDays: 2
        )
        let recovered = try await ExplorationWorkQueue(rootURL: root).claim(maximum: 10)
        XCTAssertEqual(recovered.map(\.dayKey), ["2020-01-02"])
        XCTAssertEqual(try ExplorationSourceReconciliation.preparedDayKeys(rootURL: root), ["2020-01-02"])
        let imported = try await store.read(sourceID: "imported-fog:user-evidence")
        XCTAssertNotNil(imported)
    }

    func testInterruptedSweepPersistsCursorAndDoesNotAdvanceHistoricalProgress() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        for offset in 0..<3 {
            context.insert(DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000 + Double(offset) * 86_400)))
        }
        try context.save()
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var checkpoint = ExplorationPreparationCheckpoint()
        checkpoint.nextDayKey = "9999-12-31"
        let worker = ExplorationPreparationSourceWorker(modelContainer: container)
        _ = try await ExplorationSourceReconciliation.reconcileSlice(
            worker: worker, rootURL: root, checkpoint: &checkpoint, maximumDays: 1
        )
        let first = checkpoint.sourceReconciliationAfterDayKey
        checkpoint = try JSONDecoder().decode(ExplorationPreparationCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        _ = try await ExplorationSourceReconciliation.reconcileSlice(
            worker: worker, rootURL: root, checkpoint: &checkpoint, maximumDays: 1
        )
        XCTAssertGreaterThan(try XCTUnwrap(checkpoint.sourceReconciliationAfterDayKey), try XCTUnwrap(first))
        XCTAssertEqual(checkpoint.processedDayCount, 0)
        XCTAssertEqual(checkpoint.nextDayKey, "9999-12-31")
    }

    func testSavedTransportChangeIsDetectedWithoutEnqueueNotification() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let day = DayTimeline(dayStart: start)
        context.insert(day)
        let move = MoveSegment(dedupeKey: "remote-mode-change", startDate: start,
                               endDate: start.addingTimeInterval(600), transportMode: .automotive,
                               distanceMeters: 1_000, stepCount: nil)
        context.insert(move)
        move.dayTimeline = day
        try context.save()
        let key = day.dayKey
        let original = try await ExplorationPreparationSourceWorker(modelContainer: container).sourceRevision(dayKey: key)
        move.setTransportMode(.plane, provenance: .manual)
        try context.save()
        // A later slice uses a fresh context, as it does after a CloudKit import.
        let updated = try await ExplorationPreparationSourceWorker(modelContainer: container).sourceRevision(dayKey: key)
        XCTAssertNotNil(original)
        XCTAssertNotEqual(original, updated)
    }

    func testRemoteStyleEditAndDeletionConvergeWithoutMutationHooks() async throws {
        let migrationKey = "Moves.exploration.protectionMigration.v2.state"
        let savedMigration = UserDefaults.standard.object(forKey: migrationKey)
        defer { UserDefaults.standard.set(savedMigration, forKey: migrationKey) }
        struct MigrationFixture: Encodable {
            let inventory: [String] = []
            let cursor = 0
            var status: ExplorationFileProtectionMigration.Status
        }
        var status = ExplorationFileProtectionMigration.Status()
        status.isComplete = true
        UserDefaults.standard.set(try JSONEncoder().encode(MigrationFixture(status: status)), forKey: migrationKey)

        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let day = DayTimeline(dayStart: start)
        let key = day.dayKey
        context.insert(day)
        let move = MoveSegment(dedupeKey: "remote-convergence", startDate: start,
                               endDate: start.addingTimeInterval(600), transportMode: .automotive,
                               distanceMeters: 100, stepCount: nil)
        context.insert(move)
        move.dayTimeline = day
        move.importedRouteData = ImportedRoutePayloadCodec.encode([
            CLLocation(latitude: 48.1374, longitude: 11.5755),
            CLLocation(latitude: 48.1376, longitude: 11.5757)
        ])
        try context.save()
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = try await ExplorationPreparation.runSlice(in: container, rootURL: root)
        XCTAssertEqual(initial.daysProcessed, 1)

        // A separate context models an authoritative save arriving through sync.
        // Neither the edit nor the delete invokes the immediate enqueue hook.
        let remote = ModelContext(container)
        let id = move.id
        let changed = try XCTUnwrap(remote.fetch(FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == id })).first)
        changed.setTransportMode(.plane, provenance: .manual)
        try remote.save()
        try await makeSweepDue(root: root)
        let sources = ExplorationShardFileStore(rootURL: root)
        for _ in 0..<6 { _ = try await ExplorationPreparation.runSlice(in: container, rootURL: root) }
        let revisedValue = try await sources.read(sourceID: "day:\(key)")
        let revised = try XCTUnwrap(revisedValue)
        XCTAssertTrue(revised.blocks.allSatisfy { $0.bitmap(for: .ground) == nil })
        XCTAssertTrue(revised.blocks.contains { $0.bitmap(for: .flight) != nil })

        let deletedDay = try XCTUnwrap(remote.fetch(FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == key })).first)
        remote.delete(deletedDay)
        try remote.save()
        try await makeSweepDue(root: root)
        for _ in 0..<6 { _ = try await ExplorationPreparation.runSlice(in: container, rootURL: root) }
        let tombstoneValue = try await sources.read(sourceID: "day:\(key)")
        let tombstone = try XCTUnwrap(tombstoneValue)
        XCTAssertTrue(tombstone.blocks.isEmpty)
        let checkpoint = try await ExplorationPreparationCheckpointStore(rootURL: root).load()
        XCTAssertEqual(checkpoint.processedDayCount, 0)

        // A deleted partial day has no authoritative source file to inventory.
        // Its private cursor must still be found and cleaned after remote save.
        let partialDay = DayTimeline(dayStart: start.addingTimeInterval(86_400))
        remote.insert(partialDay)
        let partialMove = MoveSegment(dedupeKey: "remote-partial", startDate: partialDay.dayStart,
            endDate: partialDay.dayStart.addingTimeInterval(600), transportMode: .walking,
            distanceMeters: 100, stepCount: nil)
        remote.insert(partialMove); partialMove.dayTimeline = partialDay
        partialMove.importedRouteData = ImportedRoutePayloadCodec.encode([
            CLLocation(latitude: 48.14, longitude: 11.58), CLLocation(latitude: 48.15, longitude: 11.59)
        ])
        try remote.save()
        let partialKey = partialDay.dayKey
        let partial = try await ExplorationPreparation.runSlice(in: container, rootURL: root, budget: .init(maximumCells: 1))
        XCTAssertEqual(partial.daysProcessed, 0)
        remote.delete(partialDay); try remote.save()
        try await makeSweepDue(root: root)
        for _ in 0..<8 { _ = try await ExplorationPreparation.runSlice(in: container, rootURL: root) }
        XCTAssertEqual(try ExplorationPreparation.completedSourceRevision(dayKey: partialKey, rootURL: root), "deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "v1/preparation-days/\(partialKey)/blocks").path))
    }

    private func makeSweepDue(root: URL) async throws {
        let store = ExplorationPreparationCheckpointStore(rootURL: root)
        var checkpoint = try await store.load()
        checkpoint.sourceReconciliationCompletedAt = nil
        checkpoint.sourceReconciliationAfterDayKey = nil
        checkpoint.sourceReconciliationAfterDeletedDayKey = nil
        checkpoint.sourceReconciliationDeleting = false
        try await store.save(checkpoint)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "moves-source-reconciliation-\(UUID().uuidString)")
    }
}
