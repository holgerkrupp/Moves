import Foundation
import CoreLocation
import SwiftData
import XCTest
@testable import Moves

@MainActor
final class ExplorationSourceReconciliationTests: XCTestCase {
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
