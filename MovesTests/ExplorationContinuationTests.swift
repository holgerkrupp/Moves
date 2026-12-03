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
            for _ in 0..<40 {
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
