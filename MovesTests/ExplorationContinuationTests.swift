import CoreLocation
import Foundation
import SwiftData
import XCTest
@testable import Moves

final class ExplorationContinuationTests: XCTestCase {
    private var savedMigrationState: Any?
    private let migrationKey = "Moves.exploration.protectionMigration.v2.state"

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedMigrationState = UserDefaults.standard.object(forKey: migrationKey)
        // These isolated temporary roots contain only freshly protected files;
        // preserve/restore the app's global migration gate around each fixture.
        struct FixtureMigration: Encodable {
            let inventory: [String] = []
            let cursor = 0
            var status: ExplorationFileProtectionMigration.Status
        }
        var status = ExplorationFileProtectionMigration.Status()
        status.isComplete = true
        UserDefaults.standard.set(try JSONEncoder().encode(FixtureMigration(status: status)), forKey: migrationKey)
    }

    override func tearDownWithError() throws {
        if let savedMigrationState { UserDefaults.standard.set(savedMigrationState, forKey: migrationKey) }
        else { UserDefaults.standard.removeObject(forKey: migrationKey) }
        try super.tearDownWithError()
    }

    func testCompactImportedReaderUsesRandomAccessWithoutExpandingPoints() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let locations = (0..<10_000).map { index in
            CLLocation(coordinate: .init(latitude: -40 + Double(index) / 1_000,
                                         longitude: 179 - Double(index) / 10_000),
                       altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                       timestamp: start.addingTimeInterval(Double(index)))
        }
        let data = try XCTUnwrap(ImportedRoutePayloadCodec.encode(locations))
        let reader = try ExplorationCompactRouteReader(data: data)
        XCTAssertEqual(reader.count, locations.count)
        for index in stride(from: 0, to: locations.count, by: 97) {
            let point = try reader.coordinate(at: index)
            XCTAssertEqual(point.latitude, locations[index].coordinate.latitude)
            XCTAssertEqual(point.longitude, locations[index].coordinate.longitude)
        }
        XCTAssertThrowsError(try ExplorationCompactRouteReader(data: Data("broken".utf8)))
    }

    func testStreamingShardWriterRetainsCanonicalBytesAndLazyRoundtrip() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocks = try (0..<200).map { index in
            var bitmap = try Moves.FogBitmapBlock()
            bitmap.set(x: index % 64, y: (index * 3) % 64)
            return ExplorationShardBlock(id: .init(x: UInt32(index), y: 1), layers: [
                .init(layer: index.isMultiple(of: 2) ? .ground : .flight, bitmap: bitmap)
            ])
        }
        let shard = ExplorationShard(sourceID: "test:stream", revision: 42, blocks: blocks)
        let url = root.appending(path: "stream.exploration")
        try ExplorationShardCodec.write(shard, to: url)
        XCTAssertEqual(try Data(contentsOf: url), try ExplorationShardCodec.encode(shard))
        let snapshot = try ExplorationShardCodec.read(from: url)
        XCTAssertEqual(snapshot, shard)
        let linked = root.appending(path: "linked.exploration")
        try ExplorationShardCodec.write(snapshot, to: linked)
        XCTAssertEqual(try ExplorationFileIdentity.read(from: linked), try ExplorationFileIdentity.read(from: url))
        // Replacing the pathname must not let a retained older mapped value
        // publish the replacement's inode or geometry under its old revision.
        try ExplorationShardCodec.write(ExplorationShard(sourceID: shard.sourceID, revision: 43, blocks: []), to: url)
        let retained = root.appending(path: "retained.exploration")
        try ExplorationShardCodec.write(snapshot, to: retained)
        XCTAssertEqual(try ExplorationShardCodec.read(from: retained), shard)
    }

    @MainActor
    func testOne64_65And200RoutesCompleteAcrossDurableSlices() async throws {
        for count in [1, 64, 65, 200] {
            let fixture = try makeFixture(routeCount: count)
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            var results: [ExplorationPreparationResult] = []
            for _ in 0..<120 {
                let result = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root,
                    budget: .init(maximumCells: 2_048, maximumCoordinates: 128, maximumRoutes: 8))
                results.append(result)
                if result.daysProcessed == 1 { break }
                let shard = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
                XCTAssertNil(shard, "A partial day must never be published")
                XCTAssertEqual(result.checkpoint.processedDayCount, 0)
            }
            XCTAssertEqual(results.last?.daysProcessed, 1, "All \(count) routes must eventually complete")
            XCTAssertEqual(results.last?.routesProcessed, count)
            XCTAssertEqual(results.last?.checkpoint.processedDayCount, 1)
            let prepared = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
            let shard = try XCTUnwrap(prepared)
            var expected = Set<FogCell>()
            for index in 0..<count {
                let offset = Double(index) * 0.0001
                let from = try FogRasterV1.address(for: .init(latitude: 48.1374 + offset, longitude: 11.5755)).cell
                let to = try FogRasterV1.address(for: .init(latitude: 48.1376 + offset, longitude: 11.5757)).cell
                FogRasterV1.forEachCellAlongLine(from: from, to: to) { expected.insert($0) }
            }
            XCTAssertEqual(cells(in: shard, layer: .ground), expected, "Every route contributes coverage")
            let receipt = try ExplorationPreparation.completedSourceRevision(dayKey: fixture.day.dayKey, rootURL: fixture.root)
            XCTAssertNotNil(receipt)
            if count > 8 { XCTAssertGreaterThan(results.count, 1) }
        }
    }

    @MainActor
    func testAntimeridianLineResumesAfterWorkerRecreationWithoutLostCells() async throws {
        let fixture = try makeFixture(routeCount: 1, from: .init(latitude: 0, longitude: 179.999),
                                     to: .init(latitude: 0, longitude: -179.999))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root,
                                                             budget: .init(maximumCells: 2))
        XCTAssertEqual(first.daysProcessed, 0)
        XCTAssertTrue(first.checkpoint.pendingDerivedWork)
        XCTAssertNil(try ExplorationPreparation.completedSourceRevision(dayKey: fixture.day.dayKey, rootURL: fixture.root))
        for _ in 0..<50 {
            let result = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root,
                                                                  budget: .init(maximumCells: 2))
            if result.daysProcessed == 1 { break }
        }
        let prepared = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
        let shard = try XCTUnwrap(prepared)
        let actual = cells(in: shard, layer: .ground)
        let from = try FogRasterV1.address(for: .init(latitude: 0, longitude: 179.999)).cell
        let to = try FogRasterV1.address(for: .init(latitude: 0, longitude: -179.999)).cell
        var expected = Set<FogCell>()
        try FogRasterV1.forEachCellAlongLine(from: from, to: to) { expected.insert($0) }
        XCTAssertEqual(actual, expected)
        XCTAssertLessThan(actual.count, 100)
    }

    @MainActor
    func testProductionCompactRouteCrossesCoordinateChunksAndSurvivesCancellation() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let locations = (0..<1_025).map { index in
            CLLocation(latitude: 48.1374 + Double(index) * 0.0001, longitude: 11.5755)
        }
        let move = try XCTUnwrap(fixture.day.moves.first)
        move.importedRouteData = ImportedRoutePayloadCodec.encode(locations)
        try fixture.container.mainContext.save()
        let partial = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root,
                                                               budget: .init(maximumCoordinates: 100, maximumAssemblyBlocks: 2))
        XCTAssertEqual(partial.daysProcessed, 0)
        let task = Task {
            try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root)
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled preparation must stop") }
        catch is CancellationError { }
        var finished = false
        var assemblyYields = 0
        var replayedUncommittedBytes = false
        for _ in 0..<50 {
            let result = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root,
                                                                  budget: .init(maximumCoordinates: 100, maximumAssemblyBlocks: 2))
            if result.daysProcessed == 1 { finished = true; break }
            let unpublished = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
            XCTAssertNil(unpublished, "Partial assembly must stay private")
            if result.checkpoint.lastYieldReason == "shard assembly" {
                assemblyYields += 1
                if !replayedUncommittedBytes {
                    // Simulate process death after appending bytes but before
                    // checkpoint replacement. The next slice must truncate them.
                    let partialFile = fixture.root.appending(path: "v1/preparation-days/\(fixture.day.dayKey)/assembly.partial")
                    let handle = try FileHandle(forWritingTo: partialFile)
                    try handle.seekToEnd(); try handle.write(contentsOf: Data("uncommitted-record".utf8)); try handle.close()
                    replayedUncommittedBytes = true
                }
            }
        }
        XCTAssertTrue(finished)
        XCTAssertGreaterThan(assemblyYields, 0)
        XCTAssertTrue(replayedUncommittedBytes)
        let prepared = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
        let shard = try XCTUnwrap(prepared)
        var expected = Set<FogCell>()
        for (from, to) in zip(locations, locations.dropFirst()) {
            FogRasterV1.forEachCellAlongLine(from: try FogRasterV1.address(for: from.coordinate).cell,
                                            to: try FogRasterV1.address(for: to.coordinate).cell) { expected.insert($0) }
        }
        XCTAssertEqual(cells(in: shard, layer: .ground), expected)
    }

    @MainActor
    func testSourceEditDiscardsOnlyItsPrivateStagingAndChangesLayer() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root,
                                                             budget: .init(maximumCells: 1))
        XCTAssertEqual(first.daysProcessed, 0)
        let move = try XCTUnwrap(fixture.day.moves.first)
        move.transportMode = .plane
        move.importedRouteData = ImportedRoutePayloadCodec.encode([
            CLLocation(latitude: 48.14, longitude: 11.58), CLLocation(latitude: 48.1402, longitude: 11.5802)
        ])
        try fixture.container.mainContext.save()
        let completed = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root)
        XCTAssertEqual(completed.daysProcessed, 1)
        let prepared = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
        let shard = try XCTUnwrap(prepared)
        XCTAssertTrue(cells(in: shard, layer: .ground).isEmpty)
        XCTAssertFalse(cells(in: shard, layer: .flight).isEmpty)
    }

    @MainActor
    func testDeletingPreparedDayPublishesEmptyReplacement() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root)
        let key = fixture.day.dayKey
        fixture.container.mainContext.delete(fixture.day)
        try fixture.container.mainContext.save()
        try await ExplorationWorkQueue.forRoot(fixture.root).enqueue(dayKeys: [key], lane: .live)
        _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root)
        let tombstone = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(key)")
        XCTAssertEqual(tombstone?.blocks.count, 0)
        XCTAssertEqual(try ExplorationPreparation.completedSourceRevision(dayKey: key, rootURL: fixture.root), "deleted")
    }

    @MainActor
    func testDenseHealthPreparationResumesAcrossExpiryAndUnrelatedRecording() async throws {
        let fixture = try makeHealthFixture(pointCount: 1_025)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let tiny = ExplorationPreparationBudget(maximumCoordinates: 100, maximumSourceRecords: 1)
        let first = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root, budget: tiny)
        XCTAssertEqual(first.daysProcessed, 0)
        XCTAssertEqual(first.checkpoint.lastYieldReason, "source manifest")
        let stateURL = fixture.root.appending(path: "v1/preparation-days/\(fixture.day.dayKey)/state.json")
        let beforeExpiry = try Data(contentsOf: stateURL)
        do {
            _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root,
                budget: .init(deadline: ContinuousClock.now.advanced(by: .seconds(-1)), maximumSourceRecords: 1))
            XCTFail("Expired source scan must stop")
        } catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: stateURL), beforeExpiry)
        let otherDay = DayTimeline(dayStart: fixture.day.dayStart.addingTimeInterval(86_400))
        fixture.container.mainContext.insert(otherDay)
        try fixture.container.mainContext.save()
        var priorCoordinates = try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey)
        let initialGeneration = try stateSourceGeneration(root: fixture.root, dayKey: fixture.day.dayKey)
        var finished = false
        for index in 0..<40 {
            // Native history must ignore ordinary recording outside this source.
            let sample = LocationSample(location: CLLocation(latitude: 40 + Double(index) * 0.0001, longitude: 8),
                                        source: .significantChange, dedupeKey: "other-recording-\(index)")
            fixture.container.mainContext.insert(sample); sample.dayTimeline = otherDay
            try fixture.container.mainContext.save()
            let result = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root, budget: tiny)
            let coordinates = try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey)
            XCTAssertGreaterThanOrEqual(coordinates, priorCoordinates, "Unrelated saves must not restart this source")
            priorCoordinates = coordinates
            XCTAssertEqual(try stateSourceGeneration(root: fixture.root, dayKey: fixture.day.dayKey), initialGeneration,
                           "Native validation advances independently of the stable work generation")
            if result.daysProcessed == 1 { finished = true; break }
            let unpublished = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
            XCTAssertNil(unpublished)
            XCTAssertEqual(result.checkpoint.processedDayCount, 0)
        }
        XCTAssertTrue(finished)
        let secondRoot = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: secondRoot) }
        let generous = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: secondRoot,
            budget: .init(maximumSourceRecords: 1_000))
        XCTAssertEqual(generous.daysProcessed, 1)
        let small = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
        let large = try await ExplorationShardFileStore(rootURL: secondRoot).read(sourceID: "day:\(fixture.day.dayKey)")
        XCTAssertEqual(small, large)
    }

    @MainActor
    func testPreparationRejectsInteriorEditAndSampleReassignmentAway() async throws {
        let fixture = try makeHealthFixture(pointCount: 1_025)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let tiny = ExplorationPreparationBudget(maximumCoordinates: 100, maximumSourceRecords: 1)
        for _ in 0..<12 {
            _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root, budget: tiny)
            if try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey) >= 256 { break }
        }
        let beforeEdit = try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey)
        fixture.samples[10].latitude += 0.0005
        try fixture.container.mainContext.save()
        _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root, budget: tiny)
        XCTAssertLessThan(try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey), beforeEdit)
        for _ in 0..<12 {
            _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root, budget: tiny)
            if try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey) >= 256 { break }
        }
        let beforeMove = try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey)
        let otherDay = DayTimeline(dayStart: fixture.day.dayStart.addingTimeInterval(86_400))
        let otherMove = MoveSegment(dedupeKey: "reassigned-away", startDate: otherDay.dayStart,
            endDate: otherDay.dayStart.addingTimeInterval(600), transportMode: .walking, distanceMeters: 100, stepCount: nil)
        fixture.container.mainContext.insert(otherDay); fixture.container.mainContext.insert(otherMove)
        otherMove.dayTimeline = otherDay
        fixture.samples[20].moveSegment = otherMove
        fixture.samples[20].dayTimeline = otherDay
        try fixture.container.mainContext.save()
        _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root, budget: tiny)
        XCTAssertLessThan(try stateInteger("coordinateCount", root: fixture.root, dayKey: fixture.day.dayKey), beforeMove)
        var completed = false
        for _ in 0..<40 {
            let result = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root, budget: tiny)
            if result.daysProcessed == 1 { completed = true; break }
        }
        XCTAssertTrue(completed)
        let freshRoot = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: freshRoot) }
        _ = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: freshRoot,
            budget: .init(maximumSourceRecords: 1_000))
        let resumed = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
        let fresh = try await ExplorationShardFileStore(rootURL: freshRoot).read(sourceID: "day:\(fixture.day.dayKey)")
        XCTAssertEqual(resumed, fresh)
    }

    @MainActor
    func testSourceChangeAfterPublicationRestartsWithNewerRevision() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let container = fixture.container
        let moveID = try XCTUnwrap(fixture.day.moves.first?.id)
        let budget = ExplorationPreparationBudget(afterSourcePublication: { @MainActor in
            let context = ModelContext(container)
            var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == moveID })
            descriptor.fetchLimit = 1
            guard let move = try context.fetch(descriptor).first, move.transportMode != .plane else { return }
            // Deliberately change authoritative evidence AFTER the old source
            // revision reached cache publication, before completion is accepted.
            move.setTransportMode(.plane, provenance: .manual)
            try context.save()
        })
        let first = try await ExplorationPreparation.runSlice(in: container, rootURL: fixture.root, budget: budget)
        XCTAssertEqual(first.daysProcessed, 0)
        XCTAssertEqual(first.checkpoint.lastYieldReason, "source changed")
        XCTAssertEqual(first.checkpoint.processedDayCount, 0)
        let sourceID = "day:\(fixture.day.dayKey)"
        let publishedBeforeRestart = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: sourceID)
        XCTAssertEqual(publishedBeforeRestart?.revision, 1)
        let finished = try await ExplorationPreparation.runSlice(in: container, rootURL: fixture.root, budget: budget)
        XCTAssertEqual(finished.daysProcessed, 1)
        XCTAssertEqual(finished.checkpoint.processedDayCount, 1)
        let corrected = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: sourceID)
        let shard = try XCTUnwrap(corrected)
        XCTAssertEqual(shard.revision, 2, "Current evidence must supersede the source already published by the preceding attempt")
        XCTAssertTrue(cells(in: shard, layer: .ground).isEmpty)
        XCTAssertFalse(cells(in: shard, layer: .flight).isEmpty)
    }

    @MainActor
    func testBrokenHistoricalDayDoesNotBlockLaterDays() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try XCTUnwrap(fixture.day.moves.first).importedRouteData = Data("broken".utf8)
        let later = DayTimeline(dayStart: fixture.day.dayStart.addingTimeInterval(86_400))
        fixture.container.mainContext.insert(later)
        let move = MoveSegment(dedupeKey: "later", startDate: later.dayStart, endDate: later.dayStart.addingTimeInterval(60),
                               transportMode: .walking, distanceMeters: 100, stepCount: nil)
        move.importedRouteData = ImportedRoutePayloadCodec.encode([
            CLLocation(latitude: 48.2, longitude: 11.6), CLLocation(latitude: 48.201, longitude: 11.601)
        ])
        fixture.container.mainContext.insert(move); move.dayTimeline = later
        try fixture.container.mainContext.save()

        _ = try await ExplorationPreparation.runBackgroundWindow(in: fixture.container, rootURL: fixture.root)

        let shard = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(later.dayKey)")
        XCTAssertFalse(try XCTUnwrap(shard).blocks.isEmpty)
    }

    @MainActor
    func testRecentDayIsRevealedBeforeTheBacklogAndAgainAfterNewRecording() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let context = fixture.container.mainContext
        let today = DayTimeline(dayStart: fixture.day.dayStart.addingTimeInterval(40 * 86_400))
        context.insert(today)
        func record(_ key: String, latitude: Double) throws {
            let move = MoveSegment(dedupeKey: key, startDate: today.dayStart, endDate: today.dayStart.addingTimeInterval(60),
                                   transportMode: .walking, distanceMeters: 100, stepCount: nil)
            move.importedRouteData = ImportedRoutePayloadCodec.encode([
                CLLocation(latitude: latitude, longitude: -117.16), CLLocation(latitude: latitude, longitude: -117.17)
            ])
            context.insert(move); move.dayTimeline = today
            try context.save()
        }
        func isRevealed(latitude: Double) throws -> Bool {
            let block = try FogRasterV1.address(for: .init(latitude: latitude, longitude: -117.165)).block
            return ExplorationFogTileSource(rootURL: fixture.root).image(x: Int(block.x), y: Int(block.y), z: 16) != nil
        }
        // An older edited day and a history turn are both waiting.
        let queue = await ExplorationWorkQueue.forRoot(fixture.root)
        try await queue.enqueue(dayKeys: [fixture.day.dayKey], lane: .live)
        try record("first", latitude: 32.72)

        let days = try await ExplorationPreparation.queueMissingRecentDays(in: fixture.container, rootURL: fixture.root, limit: 1)
        XCTAssertEqual(days, [today.dayKey])
        var prepared = try await ExplorationPreparation.prepareQueuedDays(days, in: fixture.container, rootURL: fixture.root)
        XCTAssertEqual(prepared, 1)
        XCTAssertTrue(try isRevealed(latitude: 32.72))
        XCTAssertFalse(try isRevealed(latitude: 32.80))
        let olderStillQueued = try await queue.contains(dayKey: fixture.day.dayKey)
        XCTAssertTrue(olderStillQueued)

        // Nothing changed, so opening the app again does no work.
        _ = try await ExplorationPreparation.queueMissingRecentDays(in: fixture.container, rootURL: fixture.root, limit: 1)
        prepared = try await ExplorationPreparation.prepareQueuedDays(days, in: fixture.container, rootURL: fixture.root)
        XCTAssertEqual(prepared, 0)

        try record("second", latitude: 32.80)
        try await queue.enqueue(dayKeys: [today.dayKey], lane: .live)
        prepared = try await ExplorationPreparation.prepareQueuedDays(days, in: fixture.container, rootURL: fixture.root)
        XCTAssertEqual(prepared, 1)
        XCTAssertTrue(try isRevealed(latitude: 32.72))
        XCTAssertTrue(try isRevealed(latitude: 32.80))
    }

    @MainActor
    func testPreparedMapFollowsMatchedThenEditedRoute() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let move = try XCTUnwrap(fixture.day.moves.first)
        move.importedRouteData = nil
        for (index, longitude) in [11.57, 11.59].enumerated() {
            let location = CLLocation(coordinate: .init(latitude: 48.1374, longitude: longitude), altitude: 0,
                horizontalAccuracy: 20, verticalAccuracy: -1,
                timestamp: fixture.day.dayStart.addingTimeInterval(Double(index) * 60))
            let sample = LocationSample(location: location, source: .significantChange, dedupeKey: "sparse-\(index)")
            fixture.container.mainContext.insert(sample); sample.moveSegment = move; sample.dayTimeline = fixture.day
        }
        try fixture.container.mainContext.save()
        let straight = CLLocationCoordinate2D(latitude: 48.1374, longitude: 11.58)
        let street = CLLocationCoordinate2D(latitude: 48.1404, longitude: 11.58)
        let edited = CLLocationCoordinate2D(latitude: 48.1344, longitude: 11.58)

        func explored() async throws -> (straight: Bool, street: Bool, edited: Bool) {
            _ = try await ExplorationPreparation.runBackgroundWindow(in: fixture.container, rootURL: fixture.root)
            let shard = try await ExplorationShardFileStore(rootURL: fixture.root)
                .read(sourceID: "day:\(fixture.day.dayKey)")
            let ground = cells(in: try XCTUnwrap(shard), layer: .ground)
            func contains(_ coordinate: CLLocationCoordinate2D) throws -> Bool {
                ground.contains(try FogRasterV1.address(for: coordinate).cell)
            }
            return (try contains(straight), try contains(street), try contains(edited))
        }

        let raw = MoveRouteGeometry.rawCoordinates(for: move)
        move.storeSyncedRouteCoordinates(
            [raw[0], .init(latitude: 48.1404, longitude: 11.57), .init(latitude: 48.1404, longitude: 11.59), raw[raw.count - 1]],
            signature: MoveRouteGeometry.cacheSignature(for: move, fallback: raw))
        try fixture.container.mainContext.save()
        var result = try await explored()
        XCTAssertTrue(result.street)
        XCTAssertFalse(result.straight, "A matched route replaces the straight line")

        move.storeManualRouteCoordinates(
            [raw[0], .init(latitude: 48.1344, longitude: 11.57), .init(latitude: 48.1344, longitude: 11.59), raw[raw.count - 1]])
        try fixture.container.mainContext.save()
        try await ExplorationWorkQueue.forRoot(fixture.root)
            .enqueue(dayKeys: [fixture.day.dayKey], lane: .live)
        result = try await explored()
        XCTAssertTrue(result.edited, "A hand-edited route wins over the match")
        XCTAssertFalse(result.street)
    }

    @MainActor
    func testBackgroundWindowDrawsTheZoomLevelsItDeferred() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await ExplorationPreparation.runBackgroundWindow(in: fixture.container, rootURL: fixture.root,
                                                                 maximumDuration: 60)
        let hierarchy = ExplorationRenderHierarchy(rootURL: fixture.root)
        let dirty = try await hierarchy.dirtyBlocks()
        XCTAssertEqual(dirty, [])
        let cache = ExplorationMergedCache(rootURL: fixture.root, shardStore: ExplorationShardFileStore(rootURL: fixture.root))
        let shard = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
        let block = try XCTUnwrap(shard?.blocks.first?.id)
        let merged = try await cache.renderBlocks([block])
        XCTAssertNotNil(merged[block])
        let world = try await hierarchy.read(.init(level: 16, x: 0, y: 0))
        XCTAssertNotNil(world)
    }

    /// The fast path must draw the same map as the careful, resumable one.
    @MainActor
    func testBatchDrawsTheSameMapAsSingleSlices() async throws {
        let fixture = try makeFixture(routeCount: 3)
        let batchRoot = temporaryRoot()
        defer { for root in [fixture.root, batchRoot] { try? FileManager.default.removeItem(at: root) } }
        let context = fixture.container.mainContext
        for (index, source) in [LocationSampleSource.significantChange, .routeTracking, .healthWorkoutRoute].enumerated() {
            let day = DayTimeline(dayStart: fixture.day.dayStart.addingTimeInterval(Double(index + 1) * 86_400))
            context.insert(day)
            let visit = VisitPlace(arrivalDate: day.dayStart, departureDate: day.dayStart.addingTimeInterval(3_600),
                                   latitude: 48.14, longitude: 11.56, horizontalAccuracy: 20)
            context.insert(visit); visit.dayTimeline = day
            let move = MoveSegment(dedupeKey: "sampled-\(index)", startDate: day.dayStart.addingTimeInterval(3_600),
                                   endDate: day.dayStart.addingTimeInterval(7_200), transportMode: .cycling, distanceMeters: 3_000, stepCount: nil)
            context.insert(move); move.dayTimeline = day; move.startPlace = visit
            for point in 0..<300 {
                let sample = LocationSample(location: CLLocation(
                    coordinate: .init(latitude: 48.141 + sin(Double(point) / 40) * 0.004, longitude: 11.56 + Double(point) * 0.0001),
                    altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                    timestamp: move.startDate.addingTimeInterval(Double(point) * 10)), source: source, dedupeKey: "s-\(index)-\(point)")
                context.insert(sample); sample.moveSegment = move; sample.dayTimeline = day
            }
        }
        try context.save()

        for _ in 0..<60 {
            let result = try await ExplorationPreparation.runSlice(in: fixture.container, rootURL: fixture.root)
            if result.checkpoint.processedDayCount == 4 { break }
        }
        var skipping = Set<String>()
        let batch = try await ExplorationPreparation.runBatch(in: fixture.container, rootURL: batchRoot, skipping: &skipping)
        XCTAssertEqual(batch?.daysProcessed, 4)
        XCTAssertEqual(batch?.checkpoint.processedDayCount, 4)
        XCTAssertEqual(skipping, [])
        let done = try await ExplorationPreparation.runBatch(in: fixture.container, rootURL: batchRoot, skipping: &skipping)
        XCTAssertNil(done)

        let expected = ExplorationShardFileStore(rootURL: fixture.root), actual = ExplorationShardFileStore(rootURL: batchRoot)
        for day in try context.fetch(FetchDescriptor<DayTimeline>()) {
            let slice = try await expected.read(sourceID: "day:\(day.dayKey)"), drawn = try await actual.read(sourceID: "day:\(day.dayKey)")
            XCTAssertFalse(try XCTUnwrap(slice).blocks.isEmpty)
            XCTAssertEqual(slice, drawn, day.dayKey)
        }
        let expectedCache = ExplorationMergedCache(rootURL: fixture.root, shardStore: expected)
        let actualCache = ExplorationMergedCache(rootURL: batchRoot, shardStore: actual)
        let ids = try await expectedCache.blockIDs(), actualIDs = try await actualCache.blockIDs()
        XCTAssertEqual(ids, actualIDs)
        for id in ids {
            let lhs = try await expectedCache.readBlock(id), rhs = try await actualCache.readBlock(id)
            XCTAssertEqual(lhs, rhs)
        }
        let countries = try await ExplorationCountryPresenceIndexStore(rootURL: fixture.root).countrySummaries()
        let batchCountries = try await ExplorationCountryPresenceIndexStore(rootURL: batchRoot).countrySummaries()
        XCTAssertFalse(countries.isEmpty)
        XCTAssertEqual(countries, batchCountries)
    }

    /// Queued days that were deleted meanwhile must not hide the days waiting behind them.
    @MainActor
    func testDeletedQueuedDaysDoNotBlockFillingInHistory() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let queue = await ExplorationWorkQueue.forRoot(fixture.root)
        try await queue.enqueue(dayKeys: (0..<150).map { "deleted-\($0)" }, lane: .live)
        try await queue.enqueue(dayKeys: [fixture.day.dayKey], lane: .importedHistory)

        try await ExplorationPreparation.fillHistory(in: fixture.container, rootURL: fixture.root)

        let isWaiting = try await queue.contains(dayKey: fixture.day.dayKey)
        XCTAssertFalse(isWaiting)
        let shard = try await ExplorationShardFileStore(rootURL: fixture.root).read(sourceID: "day:\(fixture.day.dayKey)")
        let block = try XCTUnwrap(shard?.blocks.first?.id)
        let tile = try await ExplorationRenderHierarchy(rootURL: fixture.root).read(.init(level: 0, x: block.x, y: block.y))
        XCTAssertNotNil(tile, "The zoom levels are drawn as well")
    }

    /// Imported days are filled in once, ahead of older history. Later additions stay on
    /// the fast path, and a removed route still disappears from the map.
    @MainActor
    func testImportedDayIsFilledInOnceAndFollowsLaterEdits() async throws {
        let fixture = try makeFixture(routeCount: 1)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let context = fixture.container.mainContext
        let imported = DayTimeline(dayStart: fixture.day.dayStart.addingTimeInterval(30 * 86_400))
        context.insert(imported)
        func addRoute(latitude: Double) throws -> MoveSegment {
            let move = MoveSegment(dedupeKey: "import-\(latitude)", startDate: imported.dayStart, endDate: imported.dayStart.addingTimeInterval(60),
                                   transportMode: .walking, distanceMeters: 100, stepCount: nil)
            move.importedRouteData = ImportedRoutePayloadCodec.encode([
                CLLocation(latitude: latitude, longitude: 11.60), CLLocation(latitude: latitude, longitude: 11.61)
            ])
            context.insert(move); move.dayTimeline = imported
            try context.save()
            return move
        }
        let store = ExplorationShardFileStore(rootURL: fixture.root)
        let cache = ExplorationMergedCache(rootURL: fixture.root, shardStore: store)
        func isExplored(latitude: Double) async throws -> Bool {
            let address = try FogRasterV1.address(for: .init(latitude: latitude, longitude: 11.605))
            return try await cache.readBlock(address.block)?.bitmap(for: .ground)?
                .isSet(x: Int(address.localCellX), y: Int(address.localCellY)) == true
        }
        let queue = await ExplorationWorkQueue.forRoot(fixture.root)
        var skipping = Set<String>()

        let first = try addRoute(latitude: 48.20)
        try await queue.enqueue(dayKeys: [imported.dayKey], lane: .importedHistory)
        let batch = try await ExplorationPreparation.runBatch(in: fixture.container, rootURL: fixture.root, skipping: &skipping)
        XCTAssertEqual(batch?.daysProcessed, 2)
        var explored = try await isExplored(latitude: 48.20)
        XCTAssertTrue(explored)
        var waiting = try await queue.contains(dayKey: imported.dayKey)
        XCTAssertFalse(waiting)
        // The history cursor passes the imported day without drawing it again.
        _ = try await ExplorationPreparation.runBatch(in: fixture.container, rootURL: fixture.root, skipping: &skipping)
        var revision = try await store.read(sourceID: "day:\(imported.dayKey)")?.revision
        XCTAssertEqual(revision, 1)

        _ = try addRoute(latitude: 48.21)
        try await queue.enqueue(dayKeys: [imported.dayKey], lane: .importedHistory)
        _ = try await ExplorationPreparation.runBatch(in: fixture.container, rootURL: fixture.root, skipping: &skipping)
        revision = try await store.read(sourceID: "day:\(imported.dayKey)")?.revision
        XCTAssertEqual(revision, 2)
        XCTAssertEqual(skipping, [])
        explored = try await isExplored(latitude: 48.21)
        XCTAssertTrue(explored)

        context.delete(first)
        try context.save()
        try await queue.enqueue(dayKeys: [imported.dayKey], lane: .live)
        _ = try await ExplorationPreparation.runBackgroundWindow(in: fixture.container, rootURL: fixture.root, maximumDuration: 60)
        explored = try await isExplored(latitude: 48.20)
        XCTAssertFalse(explored)
        explored = try await isExplored(latitude: 48.21)
        XCTAssertTrue(explored)
        waiting = try await queue.contains(dayKey: imported.dayKey)
        XCTAssertFalse(waiting)
        let checkpoint = try await ExplorationPreparationCheckpointStore(rootURL: fixture.root).load()
        XCTAssertEqual(checkpoint.processedDayCount, 2)
    }

    func testDayRevisionsKeepOtherSourcesWhenAddingAndRemovingCells() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExplorationShardFileStore(rootURL: root)
        let cache = ExplorationMergedCache(rootURL: root, shardStore: store)
        let blockID = FogBlockID(x: 100, y: 200)
        func publish(_ day: String, _ revision: UInt64, cells: [Int]) async throws {
            var bitmap = try Moves.FogBitmapBlock()
            for x in cells { bitmap.set(x: x, y: 0) }
            try await cache.replaceShard(ExplorationShard(sourceID: "day:\(day)", revision: revision, blocks: [
                .init(id: blockID, layers: [.init(layer: .ground, bitmap: bitmap)])
            ]), updateCountryPresence: false)
        }
        func explored() async throws -> [Int] {
            let block = try await cache.readBlock(blockID)
            return (0..<64).filter { block?.bitmap(for: .ground)?.isSet(x: $0, y: 0) == true }
        }

        try await publish("a", 1, cells: [1])
        try await publish("b", 1, cells: [2])
        var cells = try await explored()
        XCTAssertEqual(cells, [1, 2])
        try await publish("b", 2, cells: [2, 3])
        cells = try await explored()
        XCTAssertEqual(cells, [1, 2, 3], "A growing day is added to the other days' coverage")
        try await publish("b", 3, cells: [3])
        cells = try await explored()
        XCTAssertEqual(cells, [1, 3], "Removed cells disappear and other days survive")
        try await publish("b", 2, cells: [2, 9])
        cells = try await explored()
        XCTAssertEqual(cells, [1, 3], "A stale revision must not be merged")
    }

    private func stateInteger(_ name: String, root: URL, dayKey: String) throws -> Int {
        let data = try Data(contentsOf: root.appending(path: "v1/preparation-days/\(dayKey)/state.json"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(object[name] as? Int)
    }

    private func stateSourceGeneration(root: URL, dayKey: String) throws -> String {
        let data = try Data(contentsOf: root.appending(path: "v1/preparation-days/\(dayKey)/state.json"))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cursor = try XCTUnwrap(object["cursor"] as? [String: Any])
        return try XCTUnwrap(cursor["sourceRevision"] as? String)
    }

    @MainActor
    private func makeHealthFixture(pointCount: Int) throws
        -> (container: ModelContainer, day: DayTimeline, root: URL, samples: [LocationSample]) {
        let fixture = try makeFixture(routeCount: 1)
        let move = try XCTUnwrap(fixture.day.moves.first)
        move.importedRouteData = nil
        var samples: [LocationSample] = []
        for index in 0..<pointCount {
            let location = CLLocation(coordinate: .init(latitude: 48.1374 + Double(index) * 0.000001, longitude: 11.5755),
                altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                timestamp: fixture.day.dayStart.addingTimeInterval(Double(index)))
            let sample = LocationSample(location: location, source: .healthWorkoutRoute, dedupeKey: "guarded-health-\(index)")
            fixture.container.mainContext.insert(sample); sample.moveSegment = move; sample.dayTimeline = fixture.day
            samples.append(sample)
        }
        try fixture.container.mainContext.save()
        return (fixture.container, fixture.day, fixture.root, samples)
    }

    private func cells(in shard: ExplorationShard, layer: ExplorationLayer) -> Set<FogCell> {
        var result = Set<FogCell>()
        for block in shard.blocks {
            guard let bitmap = block.bitmap(for: layer) else { continue }
            for y in 0..<64 { for x in 0..<64 where bitmap.isSet(x: x, y: y) {
                result.insert(.init(coordinate: .init(x: block.id.x * 64 + UInt32(x), y: block.id.y * 64 + UInt32(y))))
            } }
        }
        return result
    }

    private func temporaryRoot() -> URL { FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory) }

    @MainActor
    private func makeFixture(routeCount: Int,
                             from: CLLocationCoordinate2D = .init(latitude: 48.1374, longitude: 11.5755),
                             to: CLLocationCoordinate2D = .init(latitude: 48.1376, longitude: 11.5757)) throws
        -> (container: ModelContainer, day: DayTimeline, root: URL) {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000))
        container.mainContext.insert(day)
        for index in 0..<routeCount {
            let move = MoveSegment(dedupeKey: "continuation-\(index)", startDate: day.dayStart.addingTimeInterval(Double(index)),
                endDate: day.dayStart.addingTimeInterval(Double(index + 1)), transportMode: .walking,
                distanceMeters: 100, stepCount: nil)
            move.importedRouteData = ImportedRoutePayloadCodec.encode([
                CLLocation(latitude: from.latitude + Double(index) * 0.0001, longitude: from.longitude),
                CLLocation(latitude: to.latitude + Double(index) * 0.0001, longitude: to.longitude)
            ])
            container.mainContext.insert(move); move.dayTimeline = day
        }
        try container.mainContext.save()
        return (container, day, temporaryRoot())
    }
}
