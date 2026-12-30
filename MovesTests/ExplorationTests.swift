import CoreLocation
import ImageIO
import Foundation
import XCTest
import FogOfWorldKit
@testable import Moves

// Both Moves and FogOfWorldKit intentionally expose a bitmap type. Keep the
// test helpers on Moves' canonical bitmap unless a package type is explicit.
typealias FogBitmapBlock = Moves.FogBitmapBlock

final class ExplorationTests: XCTestCase {
    func testCountrySourceFactsRetainCrossingsAndDistinguishTransitFromStay() throws {
        let resolver = try crossingResolver()
        let start = Date(timeIntervalSince1970: 1_000)
        var facts = ExplorationCountrySourceFacts()
        facts.beginMove(id: UUID(), start: start, end: start.addingTimeInterval(800),
                        distance: 8_000, provenance: .recorded, isFlight: false)
        facts.addSegment(from: .init(latitude: 0, longitude: -4),
                         to: .init(latitude: 0, longitude: 4), resolver: resolver)
        // The serialized cursor includes the in-flight country accumulator.
        facts = try JSONDecoder().decode(ExplorationCountrySourceFacts.self, from: JSONEncoder().encode(facts))
        facts.finishMove()
        XCTAssertEqual(facts.moveCounts, ["AA": 1, "BB": 1])
        XCTAssertEqual(facts.distanceMeters["AA", default: 0], 6_000, accuracy: 0.01)
        XCTAssertEqual(facts.distanceMeters["BB", default: 0], 2_000, accuracy: 0.01)
        XCTAssertEqual(facts.moveDurations["BB", default: 0], 200, accuracy: 0.01)
        XCTAssertEqual(facts.statuses["AA"], .transit)
        facts.addVisit(coordinate: .init(latitude: 0, longitude: 0), arrival: start,
                       departure: start.addingTimeInterval(600), provenance: .recorded, resolver: resolver)
        XCTAssertEqual(facts.statuses["BB"], .visited)
        XCTAssertEqual(facts.visitCounts["BB"], 1)
    }

    func testCountrySourceFactsExcludeFlightCrossingsAndUncertainShortStops() throws {
        let resolver = try crossingResolver()
        let start = Date(timeIntervalSince1970: 1_000)
        var facts = ExplorationCountrySourceFacts()
        facts.beginMove(id: UUID(), start: start, end: start.addingTimeInterval(800),
                        distance: 8_000, provenance: .imported, isFlight: true)
        facts.addSegment(from: .init(latitude: 0, longitude: -4),
                         to: .init(latitude: 0, longitude: 4), resolver: resolver)
        facts.finishMove()
        XCTAssertTrue(facts.moveCounts.isEmpty)
        XCTAssertTrue(facts.statuses.isEmpty)
        facts.addVisit(coordinate: .init(latitude: 0, longitude: 0), arrival: start,
                       departure: start.addingTimeInterval(60), provenance: .imported, resolver: resolver)
        XCTAssertEqual(facts.statuses["BB"], .transit)
        XCTAssertEqual(facts.provenance["BB"], [.imported])
    }

    func testCountryCrossingChecksDoNotMissAnEnclaveOrInventParallelCrossing() throws {
        let resolver = try crossingResolver()
        let crossing = resolver.countryFractions(from: .init(latitude: 0, longitude: -4),
                                                 to: .init(latitude: 0, longitude: 4))
        XCTAssertEqual(crossing["AA", default: 0], 0.75, accuracy: 0.00001)
        XCTAssertEqual(crossing["BB", default: 0], 0.25, accuracy: 0.00001)
        let parallel = resolver.countryFractions(from: .init(latitude: 2, longitude: -4),
                                                 to: .init(latitude: 2, longitude: 4))
        XCTAssertEqual(parallel, ["AA": 1])
        XCTAssertNil(resolver.interiorCountry(in: FogCellGeographicBounds(west: -4, south: -4, east: 4, north: 4)))
    }

    func testCountryFactsIndexUsesReverseLookupAndReplacesDeletedDay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resolver = try ExplorationCountryResolver.bundled()
        let date = Date(timeIntervalSince1970: 1_000)
        var facts = ExplorationCountrySourceFacts()
        facts.beginMove(id: UUID(), start: date, end: date.addingTimeInterval(600),
                        distance: 100, provenance: .recorded, isFlight: false)
        facts.addSegment(from: .init(latitude: 48.1374, longitude: 11.5755),
                         to: .init(latitude: 48.1384, longitude: 11.5755), resolver: resolver)
        facts.finishMove()
        let store = ExplorationCountryPresenceIndexStore(rootURL: root)
        let shard = ExplorationShard(sourceID: "day:1970-01-01", revision: 1, logicalStart: date, blocks: [])
        try await store.update(with: shard, sourceFacts: facts)
        // A malformed unrelated day proves indexed queries don't scan all days.
        try ExplorationFileStorage.writeAtomically(Data("bad".utf8),
            to: root.appendingPathComponent("v1/derived/country-presence-days/1999-01-01.json"))
        let keys = try await store.dayKeys(for: "DE")
        XCTAssertEqual(keys, ["1970-01-01"])
        let summaries = try await store.countrySummaries()
        XCTAssertEqual(summaries.first?.moveCount, 1)
        XCTAssertEqual(summaries.first?.hasCompleteSourceFacts, true)
        XCTAssertEqual(summaries.first?.statuses, [.transit])
        try await store.update(with: ExplorationShard(sourceID: shard.sourceID, revision: 2, logicalStart: date, blocks: []),
                               sourceFacts: ExplorationCountrySourceFacts())
        let removed = try await store.dayKeys(for: "DE")
        XCTAssertTrue(removed.isEmpty)
    }

    func testCountryIndexReplaysInterruptedReverseIndexPublication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        let entry = ExplorationCountryPresenceEntry(dayKey: "1970-01-01", date: date,
            countryCellCounts: [:], countryMoveCounts: ["DE": 2], countryStatuses: ["DE": .transit], hasSourceFacts: true)
        let jsonEntry = try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry))
        let pending: [String: Any] = ["entry": jsonEntry, "countryIDs": ["DE"]]
        try ExplorationFileStorage.writeAtomically(try JSONSerialization.data(withJSONObject: pending),
            to: root.appendingPathComponent("v1/derived/country-presence-pending.json"))
        let store = ExplorationCountryPresenceIndexStore(rootURL: root)
        let keys = try await store.dayKeys(for: "DE")
        XCTAssertEqual(keys, [entry.dayKey])
        let restarted = ExplorationCountryPresenceIndexStore(rootURL: root)
        let summaries = try await restarted.countrySummaries()
        XCTAssertEqual(summaries.first?.moveCount, 2, "Replay must replace, not double count")
    }

    func testEnqueueDuringProcessingSurvivesOlderLeaseCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = await ExplorationWorkQueue.forRoot(root)
        try await queue.enqueue(dayKeys: ["2026-12-03"], lane: .live)
        let claimed = try await queue.claim()
        let old = try XCTUnwrap(claimed.first)
        try await queue.enqueue(dayKeys: [old.dayKey], lane: .live)
        try await queue.complete(old.id, generation: old.generation ?? 0)
        let retry = try await queue.claim()
        XCTAssertEqual(retry.first?.dayKey, old.dayKey)
        XCTAssertNotEqual(retry.first?.generation, old.generation)
    }

    func testQueueRecoversDeadProcessBeforeLeaseExpires() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = Date.now
        var item = ExplorationWorkItem(dayKey: "2026-12-03", lane: .live, now: now)
        item.state = .processing
        item.leaseUntil = now.addingTimeInterval(900)
        item.ownerSession = UUID()
        try ExplorationFileStorage.writeAtomically(try JSONEncoder().encode([item.id: item]),
                                                   to: root.appendingPathComponent("v1/work-queue.json"))
        let queue = ExplorationWorkQueue(rootURL: root)
        let claimed = try await queue.claim(now: now)
        XCTAssertEqual(claimed.first?.dayKey, item.dayKey)
    }

    func testDatedManualCountryEvidenceNeedsNoRecordedGeometry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let date = Date(timeIntervalSince1970: 1_000)
        try await ExplorationTravelEvidenceStore(rootURL: root).upsert(
            ExplorationManualTravelEvidence(countryID: "DE", countryName: "Germany", status: .lived, date: date))
        let store = ExplorationCountryPresenceIndexStore(rootURL: root)
        let days = try await store.dayKeys(for: "DE")
        XCTAssertEqual(days, ["1970-01-01"])
        let summaries = try await store.countrySummaries()
        XCTAssertEqual(summaries.first?.statuses, [.lived])
        XCTAssertEqual(summaries.first?.moveCount, 0)
        XCTAssertEqual(summaries.first?.matchingDayCount, 1)
        let presence = try await store.presence(for: "DE", dayKey: "1970-01-01")
        XCTAssertEqual(presence?.countryProvenance["DE"], [.manual])
    }

    private func crossingResolver() throws -> ExplorationCountryResolver {
        let outer = [[-5.0, -5.0], [5, -5], [5, 5], [-5, 5], [-5, -5]]
        let inner = [[-1.0, -1.0], [1, -1], [1, 1], [-1, 1], [-1, -1]]
        let dataset: [String: Any] = ["version": 1, "source": "synthetic-enclave", "countries": [
            ["id": "AA", "name": "A", "polygons": [[outer, inner]]],
            ["id": "BB", "name": "B", "polygons": [[inner]]]
        ]]
        return try ExplorationCountryResolver(data: JSONSerialization.data(withJSONObject: dataset))
    }

    func testFogReferenceVectors() throws {
        let equator = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 0, longitude: 0))
        XCTAssertEqual(equator.cell.coordinate, FogRasterCoordinate(x: 2_097_152, y: 2_097_152))
        XCTAssertEqual(equator.baseTile, FogBaseTileID(x: 256, y: 256))
        XCTAssertEqual(equator.block, FogBlockID(x: 32_768, y: 32_768))
        XCTAssertEqual(equator.localCellX, 0)
        XCTAssertEqual(equator.localCellY, 0)

        let munich = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 48.1374, longitude: 11.5755))
        XCTAssertEqual(munich.cell.coordinate, FogRasterCoordinate(x: 2_232_016, y: 1_455_604))
        XCTAssertEqual(munich.baseTile, FogBaseTileID(x: 272, y: 177))
        XCTAssertEqual(munich.block, FogBlockID(x: 34_875, y: 22_743))
        XCTAssertEqual(munich.localCellX, 16)
        XCTAssertEqual(munich.localCellY, 52)

        let southern = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: -33.8688, longitude: 151.2093))
        XCTAssertEqual(southern.baseTile, FogBaseTileID(x: 471, y: 307))
        XCTAssertEqual(southern.block, FogBlockID(x: 60_294, y: 39_327))

        XCTAssertEqual(
            try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 0, longitude: -180)).cell,
            try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 0, longitude: 180)).cell
        )
        XCTAssertEqual(try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 90, longitude: 0)).cell.coordinate.y, 0)
        XCTAssertEqual(try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: -90, longitude: 0)).cell.coordinate.y, FogRasterV1.globalCellDimension - 1)
    }

    func testPresentationProjectionDoesNotChangeCanonicalCellIdentity() throws {
        let coordinate = ExplorationGeographicCoordinate(latitude: 48.1374, longitude: 11.5755)
        let projection = ExplorationWebMercatorProjection()
        let projected = projection.project(coordinate)
        let roundTrip = projection.unproject(projected)
        XCTAssertEqual(roundTrip.latitude, coordinate.latitude, accuracy: 0.0000001)
        XCTAssertEqual(roundTrip.longitude, coordinate.longitude, accuracy: 0.0000001)

        let canonical = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
        let shiftedPresentation = projection.project(ExplorationGeographicCoordinate(latitude: coordinate.latitude, longitude: coordinate.longitude + 360))
        XCTAssertEqual(shiftedPresentation.x, projected.x, accuracy: 0.000000000001)
        XCTAssertEqual(shiftedPresentation.y, projected.y, accuracy: 0.000000000001)
        let canonicalAgain = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude + 360))
        XCTAssertEqual(canonical.cell, canonicalAgain.cell)
    }

    func testGeopoliticalGroupingKeepsUnknownIDsOutOfUNCount() {
        XCTAssertTrue(ExplorationGeopoliticalPolicy.isUNMember(countryID: "DE"))
        XCTAssertTrue(ExplorationGeopoliticalPolicy.isBroaderEntity(countryID: "GU"))
        XCTAssertFalse(ExplorationGeopoliticalPolicy.isUNMember(countryID: "ZZ"))
        XCTAssertEqual(ExplorationGeopoliticalPolicy.continent(for: "ZZ"), .other)
    }

    func testFlightTicketEndpointPrefersCityAndAirportOverCoordinates() {
        let database = StaticAirportDatabase(records: [
            AirportRecord(
                icaoCode: "EDDM", iataCode: "MUC", name: "Munich Airport",
                coordinate: FlightCoordinate(latitude: 48.3538, longitude: 11.7861),
                municipality: "Munich", countryCode: "DE", airportType: .largeAirport
            )
        ])
        let airport = database.flightEndpoint(
            near: CLLocationCoordinate2D(latitude: 48.35311, longitude: 11.79899)
        )
        XCTAssertEqual(database.flightEndpoint(iataCode: "MUC", near: nil), airport)
        let endpoint = ExplorationFlightEndpoint(
            airportName: airport?.name, airportCode: airport?.iataCode,
            cityName: ExplorationFlightEndpoint.cityName(from: airport?.municipality),
            countryID: nil, countryName: "Germany"
        )

        XCTAssertEqual(endpoint.title, "Munich")
        XCTAssertEqual(endpoint.airportLine, "Munich Airport · MUC")
        XCTAssertEqual(UnnamedStayTitle.text(autoLabel: "Possible stay", latitude: 48.35408,
                                             longitude: 11.79845, database: database), "Munich Airport")
        XCTAssertEqual(UnnamedStayTitle.text(autoLabel: "Terminal 2 Cafe", latitude: 48.35408,
                                             longitude: 11.79845, database: database), "Terminal 2 Cafe")
        XCTAssertEqual(UnnamedStayTitle.text(autoLabel: "Inferred stop", latitude: 48.4,
                                             longitude: 11.8, database: database), "48.40000, 11.80000")
        XCTAssertEqual(UnnamedStayTitle.text(autoLabel: nil, latitude: 48.4,
                                             longitude: 11.8, database: database), "48.40000, 11.80000")
        XCTAssertEqual(ExplorationFlightEndpoint.cityName(from: "Paris (Roissy-en-France)"), "Paris")
    }

    func testFlightTicketRecipesAreDeterministicAndDoNotInventMetadata() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let facts = ExplorationFlightFacts(
            moveID: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
            departureDate: date,
            arrivalDate: date.addingTimeInterval(7_200),
            origin: ExplorationFlightEndpoint(placeName: "Hamburg", countryID: "DE", countryName: "Germany"),
            destination: ExplorationFlightEndpoint(placeName: "Seoul", countryID: "KR", countryName: "South Korea"),
            distanceMeters: 8_000_000
        )
        let first = ExplorationFlightTicketGenerator.make(from: facts)
        let second = ExplorationFlightTicketGenerator.make(from: facts)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.facts.origin.placeName, "Hamburg")
        XCTAssertEqual(first.facts.destination.placeName, "Seoul")
        XCTAssertFalse(first.recipe.decorativeSerial.isEmpty)

        let otherFacts = ExplorationFlightFacts(
            moveID: UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!,
            departureDate: date,
            arrivalDate: date.addingTimeInterval(7_200),
            origin: facts.origin,
            destination: facts.destination,
            distanceMeters: facts.distanceMeters
        )
        XCTAssertNotEqual(first.recipe, ExplorationFlightTicketGenerator.make(from: otherFacts).recipe)
    }

    func testBitmapBitOrderingAndLineTraversal() throws {
        var bitmap = try FogBitmapBlock()
        bitmap.set(x: 0, y: 0)
        bitmap.set(x: 7, y: 0)
        bitmap.set(x: 63, y: 63)
        XCTAssertEqual(bitmap.data().first, 0b10000001)
        XCTAssertEqual(bitmap.data().last, 0b00000001)
        XCTAssertTrue(bitmap.isSet(x: 0, y: 0))
        XCTAssertTrue(bitmap.isSet(x: 63, y: 63))
        XCTAssertFalse(bitmap.isSet(x: 1, y: 0))

        let line = FogRasterV1.cellsAlongLine(
            from: FogCell(coordinate: FogRasterCoordinate(x: 10, y: 10)),
            to: FogCell(coordinate: FogRasterCoordinate(x: 13, y: 12))
        )
        XCTAssertEqual(line.map { $0.coordinate }, [
            FogRasterCoordinate(x: 10, y: 10),
            FogRasterCoordinate(x: 11, y: 11),
            FogRasterCoordinate(x: 12, y: 11),
            FogRasterCoordinate(x: 13, y: 12)
        ])

        let boundaryX = UInt32(8_192)
        let boundaryLongitude = Double(boundaryX) / Double(FogRasterV1.globalCellDimension) * 360 - 180
        let boundary = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 0, longitude: boundaryLongitude))
        XCTAssertEqual(boundary.cell.coordinate.x, boundaryX)
        XCTAssertEqual(boundary.baseTile.x, 1)
        XCTAssertEqual(boundary.block.x, 128)
        XCTAssertEqual(boundary.localCellX, 0)

        let blockBoundaryX = UInt32(32_768)
        let blockBoundaryLongitude = Double(blockBoundaryX) / Double(FogRasterV1.globalCellDimension) * 360 - 180
        let blockBoundary = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 0, longitude: blockBoundaryLongitude))
        XCTAssertEqual(blockBoundary.block.x, 512)
        XCTAssertEqual(blockBoundary.localCellX, 0)
    }

    func testCellBoundsAndLatitudeAwareArea() throws {
        let equator = FogCell(coordinate: FogRasterCoordinate(x: 2_097_152, y: 2_097_152))
        let north = FogCell(coordinate: FogRasterCoordinate(x: 2_097_152, y: 1_000_000))
        let bounds = try FogRasterV1.geographicBounds(for: equator)
        XCTAssertLessThan(bounds.south, bounds.north)
        XCTAssertEqual(bounds.east - bounds.west, 360 / Double(FogRasterV1.globalCellDimension), accuracy: 1e-12)
        XCTAssertGreaterThan(try FogRasterV1.areaSquareMeters(for: equator), try FogRasterV1.areaSquareMeters(for: north))
    }

    func testLineRasterizationIncludesCrossedBlockBoundary() {
        let start = FogCell(coordinate: FogRasterCoordinate(x: 63, y: 63))
        let end = FogCell(coordinate: FogRasterCoordinate(x: 65, y: 65))
        let cells = FogRasterV1.cellsAlongLine(from: start, to: end)
        XCTAssertEqual(cells.first, start)
        XCTAssertEqual(cells.last, end)
        XCTAssertTrue(cells.contains(FogCell(coordinate: FogRasterCoordinate(x: 64, y: 64))))
    }

    func testRasterCursorResumesAtExactCellAfterBoundedBatch() throws {
        let start = FogCell(coordinate: FogRasterCoordinate(x: 10, y: 10))
        let end = FogCell(coordinate: FogRasterCoordinate(x: 21, y: 16))
        let expected = FogRasterV1.cellsAlongLine(from: start, to: end)
        var cursor = FogRasterV1.lineCursor(from: start, to: end)
        var actual: [FogCell] = []

        let firstBatch = try cursor.advance(maximumElements: 3) { actual.append($0) }
        XCTAssertEqual(firstBatch.consumed, 3)
        XCTAssertFalse(firstBatch.isComplete)

        let checkpoint = try JSONEncoder().encode(cursor)
        let restored = try JSONDecoder().decode(FogRasterLineCursor.self, from: checkpoint)
        XCTAssertEqual(restored, cursor)
        cursor = restored

        while !cursor.isComplete {
            _ = try cursor.advance(maximumElements: 2) { actual.append($0) }
        }
        XCTAssertEqual(actual, expected)
        XCTAssertTrue(cursor.isComplete)
        XCTAssertNil(cursor.next())
    }

    func testRasterCursorLeavesCurrentCellWhenConsumerThrows() throws {
        struct TestError: Error {}

        let start = FogCell(coordinate: FogRasterCoordinate(x: 20, y: 20))
        let end = FogCell(coordinate: FogRasterCoordinate(x: 24, y: 20))
        var cursor = FogRasterV1.lineCursor(from: start, to: end)
        XCTAssertThrowsError(try cursor.advance(maximumElements: 10) { _ in
            throw TestError()
        })

        var retried: [FogCell] = []
        _ = try cursor.advance(maximumElements: 10) { retried.append($0) }
        XCTAssertEqual(retried, FogRasterV1.cellsAlongLine(from: start, to: end))
    }

    func testShardRoundTripDeterminismAndCorruption() throws {
        var bitmap = try FogBitmapBlock()
        bitmap.set(x: 0, y: 0)
        bitmap.set(x: 63, y: 63)
        let shard = ExplorationShard(
            sourceID: "day-2026-09-27",
            revision: 4,
            logicalStart: Date(timeIntervalSince1970: 1_000),
            logicalEnd: Date(timeIntervalSince1970: 2_000),
            blocks: [ExplorationShardBlock(id: FogBlockID(x: 10, y: 11), layers: [
                ExplorationLayerBitmap(layer: .visits, bitmap: bitmap),
                ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)
            ])]
        )
        let first = try ExplorationShardCodec.encode(shard)
        let second = try ExplorationShardCodec.encode(shard)
        XCTAssertEqual(first, second)
        XCTAssertEqual(try ExplorationShardCodec.decode(first), shard)

        var truncated = first
        truncated.removeLast()
        XCTAssertThrowsError(try ExplorationShardCodec.decode(truncated))
        var corrupt = first
        corrupt[corrupt.startIndex + 3] ^= 0xff
        XCTAssertThrowsError(try ExplorationShardCodec.decode(corrupt)) { error in
            XCTAssertEqual(error as? ExplorationShardError, .invalidChecksum)
        }
    }

    func testPreparationStatisticsProjection() {
        var checkpoint = ExplorationPreparationCheckpoint()
        checkpoint.startedAt = Date(timeIntervalSince1970: 0)
        checkpoint.totalDayCount = 100
        checkpoint.processedDayCount = 25
        checkpoint.successfulRuntime = 3_600
        checkpoint.readiness = .partiallyReady

        let now = Date(timeIntervalSince1970: 3_600)
        let statistics = ExplorationPreparationStatistics(checkpoint: checkpoint, now: now)

        XCTAssertEqual(statistics.remainingDayCount, 75)
        XCTAssertEqual(statistics.progressFraction, 0.25)
        XCTAssertEqual(statistics.averageDaysPerHour, 25)
        XCTAssertEqual(statistics.estimatedCompletionDate, Date(timeIntervalSince1970: 14_400))
    }

    func testPreparationCheckpointPersistsResumableStageWithoutInventingCursorProgress() throws {
        var checkpoint = ExplorationPreparationCheckpoint()
        checkpoint.readiness = .preparing
        checkpoint.activeStage = .mergedCache
        checkpoint.activeDayKey = "2026-10-17"
        checkpoint.activeLane = .live
        checkpoint.completedStageUnits = 0
        checkpoint.pendingDerivedWork = true
        checkpoint.activeSourceRevision = 7

        let data = try JSONEncoder().encode(checkpoint)
        let decoded = try JSONDecoder().decode(ExplorationPreparationCheckpoint.self, from: data)
        XCTAssertEqual(decoded, checkpoint)
        XCTAssertNil(ExplorationPreparationStatistics(checkpoint: decoded).activeStageProgressFraction)
        XCTAssertTrue(decoded.pendingDerivedWork)
    }

    func testPreparationBudgetHonorsSafetyMarginAndCancellation() throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        let budget = ExplorationPreparationBudget(
            deadline: deadline,
            deadlineSafetyInterval: 2
        )
        XCTAssertThrowsError(try budget.check()) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testPreparationResourceGateReportsImportDeferral() throws {
        let suite = "ExplorationTests-ResourceGate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "Moves.routeImport.isActive")

        XCTAssertEqual(
            ExplorationPreparationResourceGate.deferralReason(userDefaults: defaults),
            .importActive
        )
        XCTAssertThrowsError(try ExplorationPreparationResourceGate.check(userDefaults: defaults)) { error in
            XCTAssertEqual(
                (error as? ExplorationPreparationDeferralError)?.reason,
                .importActive
            )
        }
    }

    func testAntimeridianRasterizationUsesShortWrappedPath() throws {
        let west = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 10, longitude: 179.8)).cell
        let east = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 10, longitude: -179.8)).cell
        let cells = FogRasterV1.cellsAlongLine(from: west, to: east)

        XCTAssertLessThan(cells.count, 10_000)
        XCTAssertEqual(cells.first, west)
        XCTAssertEqual(cells.last, east)
        XCTAssertTrue(cells.contains { $0.coordinate.x > FogRasterV1.globalCellDimension - 10_000 })
        XCTAssertTrue(cells.contains { $0.coordinate.x < 10_000 })
    }

    func testReverseAntimeridianRasterizationAlsoUsesShortWrappedPath() throws {
        let east = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 10, longitude: -179.8)).cell
        let west = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 10, longitude: 179.8)).cell
        let cells = FogRasterV1.cellsAlongLine(from: east, to: west)

        XCTAssertLessThan(cells.count, 10_000)
        XCTAssertEqual(cells.first, east)
        XCTAssertEqual(cells.last, west)
        XCTAssertTrue(cells.contains { $0.coordinate.x < 10_000 })
        XCTAssertTrue(cells.contains { $0.coordinate.x > FogRasterV1.globalCellDimension - 10_000 })
    }

    func testExactAntimeridianCoordinatesShareCanonicalTraversalEndpoint() throws {
        let positive = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 0, longitude: 180)).cell
        let negative = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 0, longitude: -180)).cell

        XCTAssertEqual(positive, negative)
        XCTAssertEqual(FogRasterV1.cellsAlongLine(from: positive, to: negative), [positive])
    }

    func testRouteDayCursorCarriesSourceIdentityAndResumablePosition() throws {
        let start = FogCell(coordinate: FogRasterCoordinate(x: 10, y: 10))
        let end = FogCell(coordinate: FogRasterCoordinate(x: 12, y: 10))
        var cursor = ExplorationRouteDayCursor(dayKey: "2026-10-13", sourceRevision: "move-revision-7")
        cursor.beginSegment(routeIndex: 64, segmentIndex: 3, from: start, to: end)

        var line = try XCTUnwrap(cursor.lineCursor)
        _ = try line.advance(maximumElements: 1) { _ in }
        cursor.lineCursor = line

        let restored = try JSONDecoder().decode(
            ExplorationRouteDayCursor.self,
            from: JSONEncoder().encode(cursor)
        )
        XCTAssertEqual(restored, cursor)
        XCTAssertEqual(restored.dayKey, "2026-10-13")
        XCTAssertEqual(restored.sourceRevision, "move-revision-7")
        XCTAssertEqual(restored.routeIndex, 64)
        XCTAssertEqual(restored.segmentIndex, 3)
        XCTAssertFalse(restored.isComplete)

        cursor.finishSegment()
        cursor.finishRoute()
        cursor.beginVisits()
        cursor.finishVisit()
        cursor.finish()
        XCTAssertTrue(cursor.isComplete)
    }

    func testSchedulingPolicyKeepsPendingOpportunityUnlessWorkIsEarlier() {
        let now = Date(timeIntervalSince1970: 100)
        XCTAssertFalse(ExplorationSchedulingPolicy.shouldReplace(existingEarliest: nil, desiredEarliest: now))
        XCTAssertFalse(ExplorationSchedulingPolicy.shouldReplace(existingEarliest: now, desiredEarliest: now))
        XCTAssertFalse(ExplorationSchedulingPolicy.shouldReplace(existingEarliest: now, desiredEarliest: now.addingTimeInterval(10)))
        XCTAssertTrue(ExplorationSchedulingPolicy.shouldReplace(existingEarliest: now.addingTimeInterval(10), desiredEarliest: now))
        XCTAssertTrue(ExplorationSchedulingPolicy.shouldReplace(
            existingEarliest: now,
            existingRequiresExternalPower: true,
            desiredEarliest: now,
            desiredRequiresExternalPower: false
        ))
    }

    func testProtectionMigrationInventoryPrioritizesLegacySourcesBeforeLargeCaches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocks = root.appendingPathComponent("v1/blocks", isDirectory: true)
        let sources = root.appendingPathComponent("v1/sources", isDirectory: true)
        try FileManager.default.createDirectory(at: blocks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        for index in 0..<10_050 {
            let url = blocks.appendingPathComponent(String(format: "%05d.block", index))
            try Data([UInt8(index & 0xff)]).write(to: url)
        }
        let legacySource = sources.appendingPathComponent("legacy.exploration")
        try Data([1]).write(to: legacySource)

        let inventory = try ExplorationFileProtectionMigration.prioritizedInventory(root: root)
        XCTAssertEqual(inventory.first, "v1/sources/legacy.exploration")
        XCTAssertEqual(inventory.filter { $0.hasPrefix("v1/blocks/") }.count, 10_050)

        // A durable cursor can resume after an interrupted batch without
        // revisiting or skipping any inventory entry.
        let firstBatch = Array(inventory.prefix(96))
        let resumedBatch = Array(inventory.dropFirst(96).prefix(96))
        XCTAssertEqual(firstBatch.first, "v1/sources/legacy.exploration")
        XCTAssertTrue(Set(firstBatch).isDisjoint(with: Set(resumedBatch)))
        XCTAssertEqual(firstBatch.count + resumedBatch.count, 192)
    }

#if os(iOS)
    func testProtectionMigrationBatchUpgradesLegacyFilesAndPreservesNewProtection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ["v1/sources/legacy.exploration", "v1/blocks/old.block", "v1/render/new.json"]
        for path in paths {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        for path in paths.prefix(2) {
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: root.appendingPathComponent(path).path)
        }
        try ExplorationFileStorage.applyProtection(to: root.appendingPathComponent(paths[2]))

        let first = try ExplorationFileProtectionMigration.migrateBatch(inventory: paths, cursor: 0, root: root, limit: 2)
        XCTAssertEqual(first.cursor, 2)
#if !targetEnvironment(simulator)
        XCTAssertEqual(first.changedPaths, Array(paths.prefix(2)))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(paths[0]).path)[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
#endif

        let resumed = try ExplorationFileProtectionMigration.migrateBatch(inventory: paths, cursor: first.cursor, root: root, limit: 2)
        XCTAssertEqual(resumed.cursor, paths.count)
#if !targetEnvironment(simulator)
        XCTAssertTrue(resumed.changedPaths.isEmpty)
        XCTAssertEqual(resumed.effectiveProtectionClass, String(describing: FileProtectionType.completeUntilFirstUserAuthentication))
#endif
        // The simulator cannot verify protection classes, but migration must
        // still resume at its cursor and leave every source payload intact.
        for path in paths { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), Data([1])) }

        // A derived file deleted since the inventory must not block the rest.
        let withDeleted = ["v1/render/deleted.json"] + paths
        let skipped = try ExplorationFileProtectionMigration.migrateBatch(inventory: withDeleted, cursor: 0, root: root)
        XCTAssertEqual(skipped.cursor, withDeleted.count)
    }
#endif

    func testWorkQueuePrioritizesImportsAndRecoversExpiredLease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = ExplorationWorkQueue(rootURL: root)
        let now = Date(timeIntervalSince1970: 10_000)
        try await queue.enqueue(dayKeys: ["2020-01-01"], lane: .historical)
        try await queue.enqueue(dayKeys: ["2026-09-27"], lane: .importedHistory)

        let first = try await queue.claim(maximum: 1, leaseDuration: 1, now: now)
        XCTAssertEqual(first.first?.dayKey, "2026-09-27")
        let recovered = try await queue.recoverExpired(now: now.addingTimeInterval(2))
        XCTAssertEqual(recovered, 1)
        let retry = try await queue.claim(maximum: 1, now: now.addingTimeInterval(2))
        XCTAssertEqual(retry.first?.dayKey, "2026-09-27")
        try await queue.complete(retry[0].id)
        let historical = try await queue.claim(maximum: 1, now: now.addingTimeInterval(3))
        XCTAssertEqual(historical.first?.dayKey, "2020-01-01")
    }

    func testWorkQueueSnapshotReclaimsExpiredLease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = ExplorationWorkQueue(rootURL: root)
        let now = Date(timeIntervalSince1970: 20_000)

        try await queue.enqueue(dayKeys: ["2026-09-28"], lane: .historical)
        _ = try await queue.claim(maximum: 1, leaseDuration: 1, now: now)

        let snapshot = try await queue.snapshot(now: now.addingTimeInterval(2))
        XCTAssertEqual(snapshot.queuedCount, 1)
        XCTAssertEqual(snapshot.processingCount, 0)
        XCTAssertEqual(snapshot.staleProcessingCount, 0)
    }

    func testWorkQueueRetryUsesBackoffWithoutBlockingOtherItems() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = ExplorationWorkQueue(rootURL: root)
        let now = Date(timeIntervalSince1970: 30_000)
        try await queue.enqueue(dayKeys: ["2022-08-14", "2022-08-15"], lane: .historical)
        let claimed = try await queue.claim(maximum: 1, now: now)
        let first = try XCTUnwrap(claimed.first)
        try await queue.retry(first.id, error: "transient", now: now)

        let snapshot = try await queue.snapshot(now: now.addingTimeInterval(1))
        XCTAssertEqual(snapshot.queuedCount, 1)
        XCTAssertEqual(snapshot.delayedCount, 1)
        let next = try await queue.claim(maximum: 1, now: now.addingTimeInterval(1))
        XCTAssertEqual(next.first?.dayKey, "2022-08-15")
    }

    func testRepeatedEnqueuePreservesRecoverableRetryBackoff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = ExplorationWorkQueue(rootURL: root)
        let now = Date(timeIntervalSince1970: 35_000)
        try await queue.enqueue(dayKeys: ["2026-10-17"], lane: .live)
        let claimedItems = try await queue.claim(maximum: 1, now: now)
        let claimed = try XCTUnwrap(claimedItems.first)
        try await queue.retry(claimed.id, error: "transient", now: now)

        try await queue.enqueue(dayKeys: ["2026-10-17"], lane: .live)
        let snapshot = try await queue.snapshot(now: now.addingTimeInterval(1))
        XCTAssertEqual(snapshot.queuedCount, 0)
        XCTAssertEqual(snapshot.delayedCount, 1)
        XCTAssertEqual(snapshot.recentFailures.first?.attempts, 1)
    }

    func testNewestLiveDayComesFirstAndProgressDoesNotGrowItsBackoff() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = ExplorationWorkQueue(rootURL: root)
        let now = Date(timeIntervalSince1970: 38_000)
        try await queue.enqueue(dayKeys: ["2026-12-22"], lane: .live)
        try await queue.enqueue(dayKeys: ["2026-12-29"], lane: .live)
        for _ in 0..<12 {
            let claimed = try await queue.claim(maximum: 1, now: now)
            XCTAssertEqual(claimed.first?.dayKey, "2026-12-29")
            try await queue.continueLater("day:2026-12-29")
        }
        _ = try await queue.claim(maximum: 1, now: now)
        try await queue.retry("day:2026-12-29", error: "transient", now: now)
        let other = try await queue.claim(maximum: 1, now: now.addingTimeInterval(1))
        XCTAssertEqual(other.first?.dayKey, "2026-12-22")
        let requested = try await queue.claim(maximum: 1, onlyDayKey: "2026-12-29", now: now.addingTimeInterval(1))
        XCTAssertEqual(requested.first?.dayKey, "2026-12-29", "the open map does not wait for the backoff")
        try await queue.retry("day:2026-12-29", error: "transient", now: now)
        let later = try await queue.claim(maximum: 1, now: now.addingTimeInterval(61))
        XCTAssertEqual(later.first?.dayKey, "2026-12-29", "twelve partial slices are not twelve failures")
    }

    func testRepeatedLiveWorkCannotStarveHistoricalCursor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = ExplorationWorkQueue(rootURL: root)
        let now = Date(timeIntervalSince1970: 40_000)
        try await queue.enqueue(dayKeys: (0..<8).map { "2026-10-\(String(format: "%02d", $0 + 1))" }, lane: .live)
        try await queue.enqueue(dayKeys: (0..<4_752).map { "history-\($0)" }, lane: .historical)

        for _ in 0..<4 {
            let claimed = try await queue.claim(maximum: 1, now: now)
            let work = try XCTUnwrap(claimed.first)
            XCTAssertEqual(work.lane, .live)
            try await queue.complete(work.id)
        }
        let restartedQueue = ExplorationWorkQueue(rootURL: root)
        let fairClaim = try await restartedQueue.claim(maximum: 1, now: now)
        let fairTurn = try XCTUnwrap(fairClaim.first)
        XCTAssertEqual(fairTurn.lane, .historical)
        let shouldAdvanceCursor = try await restartedQueue.shouldAdvanceHistoricalCursor()
        XCTAssertTrue(shouldAdvanceCursor)
    }

    func testDiagnosticReportOmitsSensitivePathAndScheduleDoesNotOwnRunOutcome() throws {
        let suite = "ExplorationTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("Existing request retained", forKey: "Moves.exploration.bg.lastScheduleDecision")
        defaults.set(["pathComponent": "day:Munich-home.exploration", "domain": "NSCocoaErrorDomain", "code": 257, "protectionClass": "NSFileProtectionComplete", "timestamp": Date(timeIntervalSince1970: 1), "resolved": false], forKey: "Moves.exploration.protectedReadFailure")
        let report = ExplorationDiagnosticReport.make(defaults: defaults, checkpoint: nil, queue: nil, migration: .init())
        XCTAssertTrue(report.contains("NSCocoaErrorDomain 257"))
        XCTAssertFalse(report.contains("Munich-home"))
        XCTAssertFalse(report.contains("Existing request retained"))
        XCTAssertTrue(ExplorationBGRunOutcomePolicy.canTransition(from: .running, to: .expired))
        XCTAssertFalse(ExplorationBGRunOutcomePolicy.canTransition(from: .expired, to: .completed))
    }

    func testDerivedStatisticsAreLatitudeAwareAndRebuildable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var bitmap = try FogBitmapBlock()
        bitmap.set(x: 0, y: 0)
        let shard = ExplorationShard(
            sourceID: "stats",
            revision: 1,
            logicalStart: Date(timeIntervalSince1970: 1),
            logicalEnd: Date(timeIntervalSince1970: 2),
            blocks: [ExplorationShardBlock(id: FogBlockID(x: 34_875, y: 22_743), layers: [
                ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)
            ])]
        )
        try await ExplorationShardFileStore(rootURL: root).write(shard)
        let incrementalPresenceStore = ExplorationCountryPresenceIndexStore(rootURL: root)
        try await incrementalPresenceStore.update(with: shard)
        let incrementalDayKeys = try await incrementalPresenceStore.dayKeys(for: "DE")
        XCTAssertEqual(incrementalDayKeys, ["1970-01-01"])
        let snapshot = try await ExplorationStatisticsBuilder.rebuild(rootURL: root)
        XCTAssertEqual(snapshot.standardCellCount, 1)
        XCTAssertEqual(snapshot.sourceShardCount, 1)
        XCTAssertGreaterThan(snapshot.standardAreaSquareMeters, 0)
        XCTAssertEqual(snapshot.countryFirstEvidenceDates["DE"], Date(timeIntervalSince1970: 1))
        XCTAssertEqual(snapshot.countryLastEvidenceDates["DE"], Date(timeIntervalSince1970: 2))
        XCTAssertEqual(snapshot.regionCountryIDs.values.first, "DE")
        let stored = try await ExplorationStatisticsStore(rootURL: root).load()
        XCTAssertEqual(stored, snapshot)
        let presence = try await ExplorationCountryPresenceIndexStore(rootURL: root).load()
        XCTAssertEqual(presence?.entries.count, 1)
        XCTAssertEqual(presence?.entries.first?.countryCellCounts["DE"], 1)

        let presenceStore = ExplorationCountryPresenceIndexStore(rootURL: root)
        let summaries = try await presenceStore.countrySummaries()
        XCTAssertEqual(summaries.map(\.countryID), ["DE"])
        XCTAssertEqual(summaries.first?.matchingDayCount, 1)
        let dayKeys = try await presenceStore.dayKeys(for: "DE")
        XCTAssertEqual(dayKeys, ["1970-01-01"])
        let dayPresence = try await presenceStore.presence(for: "DE", dayKey: "1970-01-01")
        XCTAssertEqual(dayPresence?.countryCellCounts["DE"], 1)
    }

    func testRenderHierarchyKeepsFlightSeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var ground = try FogBitmapBlock(); ground.set(x: 0, y: 0)
        var visit = try FogBitmapBlock(); visit.set(x: 0, y: 0)
        var flight = try FogBitmapBlock(); flight.set(x: 1, y: 0)
        let shard = ExplorationShard(sourceID: "render", revision: 1, blocks: [
            ExplorationShardBlock(id: FogBlockID(x: 3, y: 4), layers: [
                ExplorationLayerBitmap(layer: .ground, bitmap: ground),
                ExplorationLayerBitmap(layer: .visits, bitmap: visit),
                ExplorationLayerBitmap(layer: .flight, bitmap: flight)
            ])
        ])
        try await ExplorationShardFileStore(rootURL: root).write(shard)
        let hierarchy = ExplorationRenderHierarchy(rootURL: root)
        try await hierarchy.rebuildAll()
        let tile = try await hierarchy.read(ExplorationRenderTileID(level: 0, x: 3, y: 4))
        XCTAssertEqual(tile?.standardCellCount, 1)
        XCTAssertEqual(tile?.flightCellCount, 1)
    }

    func testIncrementalRenderHierarchyMatchesFullRebuildAcrossNeighborEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceStore = ExplorationShardFileStore(rootURL: root)
        let cache = ExplorationMergedCache(rootURL: root, shardStore: sourceStore)
        let hierarchy = ExplorationRenderHierarchy(rootURL: root)
        let aID = FogBlockID(x: 256, y: 512)
        let bID = FogBlockID(x: 257, y: 512)
        var a = try FogBitmapBlock(); a.set(x: 1, y: 1); a.set(x: 63, y: 63)
        var b = try FogBitmapBlock(); b.set(x: 2, y: 2); b.set(x: 3, y: 3)
        var flight = try FogBitmapBlock(); flight.set(x: 10, y: 10)
        try await cache.replaceShard(ExplorationShard(sourceID: "a", revision: 1, blocks: [
            ExplorationShardBlock(id: aID, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: a)])
        ]), updateCountryPresence: false)
        try await cache.replaceShard(ExplorationShard(sourceID: "b", revision: 1, blocks: [
            ExplorationShardBlock(id: bID, layers: [
                ExplorationLayerBitmap(layer: .visits, bitmap: b),
                ExplorationLayerBitmap(layer: .flight, bitmap: flight)
            ])
        ]), updateCountryPresence: false)

        let ancestorID = ExplorationRenderTileID(level: 1, x: 128, y: 256)
        let beforeReplaceValue = try await hierarchy.read(ancestorID)
        let beforeReplace = try XCTUnwrap(beforeReplaceValue)
        XCTAssertEqual(beforeReplace.standardCellCount, 4)
        XCTAssertEqual(beforeReplace.flightCellCount, 1)
        XCTAssertEqual(beforeReplace.standardMask.count, 4096)
        XCTAssertGreaterThan(beforeReplace.standardMask.reduce(0) { $0 + $1.nonzeroBitCount }, 0)

        var replacement = try FogBitmapBlock(); replacement.set(x: 2, y: 2)
        try await cache.replaceShard(ExplorationShard(sourceID: "b", revision: 2, blocks: [
            ExplorationShardBlock(id: bID, layers: [ExplorationLayerBitmap(layer: .visits, bitmap: replacement)])
        ]), updateCountryPresence: false)
        let replacedValue = try await hierarchy.read(ancestorID)
        let replaced = try XCTUnwrap(replacedValue)
        XCTAssertEqual(replaced.standardCellCount, 3)
        XCTAssertEqual(replaced.flightCellCount, 0)

        try await cache.removeShard(sourceID: "b")
        let removedValue = try await hierarchy.read(ancestorID)
        let removed = try XCTUnwrap(removedValue)
        XCTAssertEqual(removed.standardCellCount, 2)
        XCTAssertTrue(removed.flightMask.allSatisfy { $0 == 0 })

        var incrementalTiles = [ExplorationRenderTileID: ExplorationRenderTile]()
        for level in 0...10 {
            for id in try await hierarchy.tileIDs(level: UInt8(level)) {
                if let tile = try await hierarchy.read(id) { incrementalTiles[id] = tile }
            }
        }
        try await hierarchy.rebuildAll()
        for (id, expected) in incrementalTiles {
            let actual = try await hierarchy.read(id)
            XCTAssertEqual(actual, expected, "incremental tile diverged at \(id)")
        }
    }

    func testFogMapTileKeepsSingleCanonicalCellSpatiallySmall() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let blockID = FogBlockID(x: 1_000, y: 2_000)
        var bitmap = try FogBitmapBlock()
        bitmap.set(x: 10, y: 12)
        try await ExplorationShardFileStore(rootURL: root).write(ExplorationShard(sourceID: "fixture", revision: 1, blocks: [
            ExplorationShardBlock(id: blockID, layers: [ExplorationLayerBitmap(layer: .importedFog, bitmap: bitmap)])
        ]))
        try await ExplorationRenderHierarchy(rootURL: root).rebuildAll()

        let source = ExplorationFogTileSource(
            rootURL: root,
            style: ExplorationFogPresentationStyle(fogOpacity: 120, edgeTransition: 0.2)
        )
        let image = try XCTUnwrap(source.image(x: Int(blockID.x), y: Int(blockID.y), z: 16))
        XCTAssertNil(source.image(x: Int(blockID.x) + 1, y: Int(blockID.y), z: 16), "unexplored tiles are plain fog")
        let worldTile = try await ExplorationRenderHierarchy(rootURL: root).read(ExplorationRenderTileID(level: 16, x: 0, y: 0))
        let worldMaskPixels = try XCTUnwrap(worldTile).standardMask.filter { $0 > 0 }.count
        XCTAssertGreaterThan(worldMaskPixels, 0)
        XCTAssertLessThan(worldMaskPixels, 4)
        let pixels = try XCTUnwrap(image.dataProvider?.data as Data?)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[y * image.bytesPerRow + x * 4 + 3] }

        // One 10m cell occupies its own 4x4 source-pixel footprint in the
        // 256px z16 tile. It must not reveal the full 256px square.
        XCTAssertLessThan(alpha(42, 50), 8)
        XCTAssertEqual(alpha(160, 160), 120, "presentation style controls unexplored fog opacity")
        let transparentPixels = (0..<256).reduce(0) { total, y in
            total + (0..<256).filter { alpha($0, y) < 8 }.count
        }
        XCTAssertGreaterThan(transparentPixels, 0)
        XCTAssertLessThan(transparentPixels, 64)
    }

    func testFogMapKeepsSingleRouteVisibleWhenZoomedOut() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let blockID = FogBlockID(x: 1_024, y: 2_048)
        var bitmap = try FogBitmapBlock()
        for x in 0..<64 { bitmap.set(x: x, y: 20) }
        try await ExplorationShardFileStore(rootURL: root).write(ExplorationShard(sourceID: "route", revision: 1, blocks: [
            ExplorationShardBlock(id: blockID, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)])
        ]))
        try await ExplorationRenderHierarchy(rootURL: root).rebuildAll()
        let source = ExplorationFogTileSource(rootURL: root)

        for zoom in [14, 10, 6] {
            let shift = 16 - zoom
            let image = try XCTUnwrap(source.image(x: Int(blockID.x) >> shift, y: Int(blockID.y) >> shift, z: zoom))
            let pixels = try XCTUnwrap(image.dataProvider?.data as Data?)
            let revealed = stride(from: 3, to: pixels.count, by: 4).filter { pixels[$0] < 8 }.count
            XCTAssertGreaterThan(revealed, 0, "route disappeared at zoom \(zoom)")
            XCTAssertLessThan(revealed, 1_200, "route revealed far more than a line at zoom \(zoom)")
        }
    }

    func testFogMapBackfillsMissingRenderHierarchyFromExistingMergedBlock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let hometown = try FogRasterV1.address(for: CLLocationCoordinate2D(latitude: 53.47, longitude: 9.70))
        let blockID = hometown.block
        var bitmap = try FogBitmapBlock()
        bitmap.set(x: Int(hometown.localCellX), y: Int(hometown.localCellY))
        let shardStore = ExplorationShardFileStore(rootURL: root)
        try await shardStore.write(ExplorationShard(sourceID: "existing-coverage", revision: 1, blocks: [
            ExplorationShardBlock(id: blockID, layers: [ExplorationLayerBitmap(layer: .importedFog, bitmap: bitmap)])
        ]))

        // Simulate an installation that already has merged canonical data but
        // predates versioned render tiles. Opening the map should draw them
        // instead of showing permanent full fog.
        let mergedCache = ExplorationMergedCache(rootURL: root, shardStore: shardStore)
        try await mergedCache.rebuildBlocks([blockID])
        let hierarchy = ExplorationRenderHierarchy(rootURL: root)
        let missingTile = try await hierarchy.read(ExplorationRenderTileID(level: 0, x: blockID.x, y: blockID.y))
        XCTAssertNil(missingTile)

        try await ExplorationPreparation.renderMissingTiles(rootURL: root)
        let image = try XCTUnwrap(ExplorationFogTileSource(rootURL: root).image(x: Int(blockID.x), y: Int(blockID.y), z: 16))
        let generatedValue = try await hierarchy.read(ExplorationRenderTileID(level: 0, x: blockID.x, y: blockID.y))
        let tile = try XCTUnwrap(generatedValue)
        XCTAssertEqual(tile.standardCellCount, 1)

        let pixels = try XCTUnwrap(image.dataProvider?.data as Data?)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[y * image.bytesPerRow + x * 4 + 3] }
        let hometownPixelX = Int(hometown.localCellX) * 4 + 2
        let hometownPixelY = Int(hometown.localCellY) * 4 + 2
        XCTAssertLessThan(alpha(hometownPixelX, hometownPixelY), 8, "existing hometown coverage should be visible on first tile request")
        XCTAssertGreaterThan(alpha((hometownPixelX + 80) % 256, (hometownPixelY + 80) % 256), 100,
                             "uncovered nearby streets remain under fog")
    }

    func testInterruptedRenderUpdateRemainsDirtyAndRetriesFromCanonicalSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ExplorationShardFileStore(rootURL: root)
        let cache = ExplorationMergedCache(rootURL: root, shardStore: store)
        let hierarchy = ExplorationRenderHierarchy(rootURL: root)
        let blockID = FogBlockID(x: 81, y: 91)
        var bitmap = try FogBitmapBlock(); bitmap.set(x: 9, y: 11)
        try await cache.replaceShard(ExplorationShard(sourceID: "durable", revision: 1, blocks: [
            ExplorationShardBlock(id: blockID, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)])
        ]), updateCountryPresence: false)

        try await hierarchy.markDirty([blockID])
        let interrupted = try await hierarchy.dirtyBlocks()
        XCTAssertEqual(interrupted, [blockID])
        try await cache.retryDirtyRenderTiles()
        let retried = try await hierarchy.dirtyBlocks()
        XCTAssertTrue(retried.isEmpty)
        let tile = try await hierarchy.read(ExplorationRenderTileID(level: 0, x: blockID.x, y: blockID.y))
        XCTAssertEqual(tile?.standardCellCount, 1)
    }

    func testFogTileLongitudeWrapKeepsAntimeridianTileStable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let blockID = FogBlockID(x: 65_535, y: 20_000)
        var bitmap = try FogBitmapBlock(); bitmap.set(x: 63, y: 31)
        try await ExplorationShardFileStore(rootURL: root).write(ExplorationShard(sourceID: "dateline", revision: 1, blocks: [
            ExplorationShardBlock(id: blockID, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)])
        ]))
        try await ExplorationRenderHierarchy(rootURL: root).rebuildAll()
        let source = ExplorationFogTileSource(rootURL: root)
        let wrapped = try XCTUnwrap(source.image(x: -1, y: Int(blockID.y), z: 16))
        let canonical = try XCTUnwrap(source.image(x: 65_535, y: Int(blockID.y), z: 16))
        XCTAssertEqual(wrapped.dataProvider?.data as Data?, canonical.dataProvider?.data as Data?)
    }

    func testFogTilesAreBoundedAndForgetOnlyChangedBlocks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let shards = ExplorationShardFileStore(rootURL: root)
        let cache = ExplorationMergedCache(rootURL: root, shardStore: shards)
        let source = ExplorationFogTileSource(rootURL: root, capacity: 8)
        for x in 0..<40 { XCTAssertNil(source.image(x: x, y: 1, z: 16)) }
        XCTAssertLessThanOrEqual(source.cachedTileCount, 8)

        // Fog seen before a day is prepared must not outlive its update, at any
        // zoom, including those that enlarge a single block.
        let blockID = FogBlockID(x: 100, y: 100)
        XCTAssertNil(source.image(x: 100, y: 100, z: 16))
        XCTAssertNil(source.image(x: 200, y: 200, z: 17))
        XCTAssertNil(source.image(x: 25, y: 25, z: 14))
        XCTAssertNil(source.image(x: 5_000, y: 5_000, z: 16))
        var bitmap = try FogBitmapBlock(); bitmap.set(x: 0, y: 0)
        try await cache.replaceShard(ExplorationShard(sourceID: "day:2026-12-29", revision: 1, blocks: [
            ExplorationShardBlock(id: blockID, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)])
        ]))
        let before = source.cachedTileCount
        source.invalidate([blockID])
        XCTAssertEqual(source.cachedTileCount, before - 3)
        XCTAssertNotNil(source.image(x: 100, y: 100, z: 16))
        XCTAssertNotNil(source.image(x: 200, y: 200, z: 17))
        XCTAssertNotNil(source.image(x: 25, y: 25, z: 14))
    }

    func testSourceShardStorageBenchmarkForLargeCellCounts() throws {
        func encodedSize(for cellCount: Int) throws -> Int {
            let cellsPerBlock = FogBitmapBlock.width * FogBitmapBlock.width
            let blockCount = Int(ceil(Double(cellCount) / Double(cellsPerBlock)))
            var blocks: [ExplorationShardBlock] = []
            blocks.reserveCapacity(blockCount)
            var remaining = cellCount
            for index in 0..<blockCount {
                var bitmap = try FogBitmapBlock()
                for bit in 0..<min(cellsPerBlock, remaining) {
                    bitmap.set(x: bit % FogBitmapBlock.width, y: bit / FogBitmapBlock.width)
                }
                blocks.append(ExplorationShardBlock(
                    id: FogBlockID(x: UInt32(index % 128), y: UInt32(index / 128)),
                    layers: [ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)]
                ))
                remaining -= min(cellsPerBlock, remaining)
            }
            return try ExplorationShardCodec.encode(ExplorationShard(sourceID: "benchmark-\(cellCount)", revision: 1, blocks: blocks)).count
        }

        let size100k = try encodedSize(for: 100_000)
        let size1m = try encodedSize(for: 1_000_000)
        let size10m = try encodedSize(for: 10_000_000)
        print("Exploration shard storage: 100k=\(size100k) bytes, 1m=\(size1m) bytes, 10m=\(size10m) bytes")
        XCTAssertLessThan(size100k, size1m)
        XCTAssertLessThan(size1m, size10m)
        XCTAssertLessThan(size10m, 2_000_000)
    }

    func testOfflineCountryResolverUsesVendoredBoundaries() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: repositoryRoot.appendingPathComponent("Moves/ExplorationCountryBoundaries.json"))
        let resolver = try ExplorationCountryResolver(data: data)
        XCTAssertEqual(resolver.country(at: CLLocationCoordinate2D(latitude: 48.1374, longitude: 11.5755))?.id, "DE")
        XCTAssertEqual(resolver.country(at: CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522))?.id, "FR")
        XCTAssertNil(resolver.country(at: CLLocationCoordinate2D(latitude: 0, longitude: 0)))
    }

    func testCountryCellAttributionUsesCanonicalPolygonAreaAndDeterministicTieBreak() throws {
        let cell = FogCell(coordinate: FogRasterCoordinate(x: 2_097_152, y: 2_097_152))
        let bounds = try FogRasterV1.geographicBounds(for: cell)
        let midpoint = (bounds.west + bounds.east) / 2
        func polygon(west: Double, east: Double) -> [[[[Double]]]] {
            [[[
                [west, -1], [east, -1], [east, 1], [west, 1], [west, -1]
            ]]]
        }
        let object: [String: Any] = [
            "version": 1,
            "source": "synthetic-border",
            "countries": [
                ["id": "AA", "name": "A", "polygons": polygon(west: -1, east: midpoint)],
                ["id": "BB", "name": "B", "polygons": polygon(west: midpoint, east: 1)]
            ]
        ]
        let resolver = try ExplorationCountryResolver(data: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(try resolver.country(for: cell, sampleGrid: 1)?.id, "AA")
    }

    func testOfflineAdministrativeResolverUsesVendoredBoundaries() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: repositoryRoot.appendingPathComponent("Moves/ExplorationAdministrativeBoundaries.json"))
        let resolver = try ExplorationAdministrativeRegionResolver(data: data)
        XCTAssertEqual(resolver.region(at: CLLocationCoordinate2D(latitude: 48.1374, longitude: 11.5755))?.id, "DE-BY")
        XCTAssertEqual(resolver.region(at: CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522))?.countryID, "FR")
        XCTAssertFalse(resolver.availableRegions.isEmpty)
    }

    func testManualTravelEvidenceFlowsIntoPassportAndStatistics() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let record = ExplorationManualTravelEvidence(
            countryID: "DE",
            countryName: "Germany",
            status: .lived,
            date: Date(timeIntervalSince1970: 123),
            note: "Home"
        )
        try await ExplorationTravelEvidenceStore(rootURL: root).upsert(record)
        let snapshot = try await ExplorationStatisticsBuilder.rebuild(rootURL: root)

        XCTAssertEqual(snapshot.countryTravelStatuses["DE"], .lived)
        XCTAssertEqual(snapshot.countryProvenance["DE"], [.manual])
        XCTAssertEqual(snapshot.manualTravelEvidenceCount, 1)
        let stamp = try XCTUnwrap(ExplorationPassportBuilder.stamps(snapshot).first)
        XCTAssertEqual(stamp.countryID, "DE")
        XCTAssertTrue(stamp.isManualOnly)
        XCTAssertEqual(stamp.status, .lived)
        XCTAssertEqual(stamp.provenance, [.manual])
    }

    func testPassportRecipesAreDeterministicAndVaryByCountry() throws {
        let first = ExplorationPassportBuilder.stamps(
            countryCellCounts: ["DE": 1, "FR": 1],
            countryNames: ["DE": "Germany", "FR": "France"],
            countryAreaSquareMeters: [:],
            firstEvidenceDate: nil,
            lastEvidenceDate: nil
        )
        let second = ExplorationPassportBuilder.stamps(
            countryCellCounts: ["DE": 1, "FR": 1],
            countryNames: ["DE": "Germany", "FR": "France"],
            countryAreaSquareMeters: [:],
            firstEvidenceDate: nil,
            lastEvidenceDate: nil
        )
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first[0].recipe, first[1].recipe)
    }

    func testAchievementStatePreservesUnlockDate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstDate = Date(timeIntervalSince1970: 456)
        let first = ExplorationDerivedStatistics(
            schemaVersion: 1, rasterVersion: .fogRasterV1, generatedAt: firstDate,
            includeFlight: false, sourceShardCount: 1, canonicalBlockCount: 1,
            baseTileCount: 1, layerCellCounts: [.ground: 1], standardCellCount: 1,
            standardAreaSquareMeters: 1, flightAreaSquareMeters: 0, datedSourceCount: 1,
            firstEvidenceDate: firstDate, lastEvidenceDate: firstDate
        )
        let store = ExplorationAchievementStore(rootURL: root)
        let initial = try await store.refresh(from: first)
        XCTAssertEqual(initial.achievements.first(where: { $0.id == .firstEvidence })?.unlockedAt, firstDate)

        let later = ExplorationDerivedStatistics(
            schemaVersion: 1, rasterVersion: .fogRasterV1, generatedAt: Date(timeIntervalSince1970: 789),
            includeFlight: false, sourceShardCount: 2, canonicalBlockCount: 2,
            baseTileCount: 2, layerCellCounts: [.ground: 2], standardCellCount: 2,
            standardAreaSquareMeters: 2, flightAreaSquareMeters: 0, datedSourceCount: 2,
            firstEvidenceDate: Date(timeIntervalSince1970: 1), lastEvidenceDate: Date(timeIntervalSince1970: 789)
        )
        let refreshed = try await store.refresh(from: later)
        XCTAssertEqual(refreshed.achievements.first(where: { $0.id == .firstEvidence })?.unlockedAt, firstDate)
    }

    func testPreparationResetDeletesDerivedDataButNotOutsideHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ExplorationShardFileStore(rootURL: root)
        let checkpointStore = ExplorationPreparationCheckpointStore(rootURL: root)
        var checkpoint = ExplorationPreparationCheckpoint()
        checkpoint.processedDayCount = 3
        try await checkpointStore.save(checkpoint)

        try await ExplorationTravelEvidenceStore(rootURL: root).upsert(
            ExplorationManualTravelEvidence(countryID: "DE", countryName: "Germany", status: .visited)
        )

        var bitmap = try FogBitmapBlock()
        bitmap.set(x: 1, y: 1)
        try await store.write(
            ExplorationShard(
                sourceID: "day:2026-09-27",
                revision: 1,
                blocks: [
                    ExplorationShardBlock(
                        id: FogBlockID(x: 1, y: 2),
                        layers: [ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)]
                    )
                ]
            )
        )
        let blockDirectory = root.appendingPathComponent("v1/blocks", isDirectory: true)
        try FileManager.default.createDirectory(at: blockDirectory, withIntermediateDirectories: true)
        try Data("derived".utf8).write(to: blockDirectory.appendingPathComponent("1-2.block"))

        try await checkpointStore.removeAllPreparationData()

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("v1/sources").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: blockDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("v1/preparation.json").path))
        let remainingShards = try await store.allShards()
        XCTAssertTrue(remainingShards.isEmpty)
        let remainingTravelEvidence = try await ExplorationTravelEvidenceStore(rootURL: root).load()
        XCTAssertEqual(remainingTravelEvidence.count, 1)
    }

    func testPreparationDiagnosticsFinishAndContextUpdatesAreExclusiveSafe() async throws {
        let key = "Moves.tests.exploration.preparation.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let diagnostics = ExplorationPreparationDiagnostics(key: key)

        await diagnostics.start(stage: "route-input")
        await diagnostics.setWork(itemID: "route-1", dayKey: "2026-10-13", lane: "routes")
        await diagnostics.finish(stage: "route-input", routeCount: 7)

        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: key))
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(record["endedAt"])
        XCTAssertEqual(record["dayKey"] as? String, "2026-10-13")
        XCTAssertEqual(record["routeCount"] as? Int, 7)
        XCTAssertEqual(record["lane"] as? String, "routes")

        await diagnostics.fail("retryable failure")
        await diagnostics.clearWork()
        let context = await diagnostics.failureContext()
        XCTAssertEqual(context.dayKey, "2026-10-13")
        XCTAssertNil(context.lane)
        XCTAssertNil(context.itemID)
    }

#if DEBUG
    func testFogNativeBitmapTileDecodesCanonicalBlock() throws {
        let headerSize = 128 * 128 * 2
        let blockSize = FogBitmapBlock.byteCount + 3
        var inflated = Data(repeating: 0, count: headerSize + blockSize)
        inflated[0] = 1
        inflated[headerSize] = 0x80
        inflated[headerSize + FogBitmapBlock.byteCount + 2] = 3

        let decoded = try FogArchiveReader.decodeInflatedTile(
            filename: "81dclhwjxd",
            data: inflated
        )

        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].tileID, 1_234)
        XCTAssertEqual(decoded[0].localX, 0)
        XCTAssertEqual(decoded[0].localY, 0)
        XCTAssertEqual(decoded[0].bitmap.bytes.reduce(0) { $0 + $1.nonzeroBitCount }, 1)
        XCTAssertTrue(decoded[0].bitmap.contains(x: 0, y: 0))
    }

    func testFogSyncExportAndImportRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = ExplorationShardFileStore(rootURL: root)
        var bitmap = try FogBitmapBlock()
        bitmap.set(x: 0, y: 0)
        try await store.write(
            ExplorationShard(
                sourceID: "roundtrip",
                revision: 1,
                blocks: [
                    ExplorationShardBlock(
                        id: FogBlockID(x: 210 * 128, y: 2 * 128),
                        layers: [ExplorationLayerBitmap(layer: .ground, bitmap: bitmap)]
                    )
                ]
            )
        )

        let exported = try await FogOfWorldDebugImporter.exportSyncArchive(rootURL: root)
        let archiveURL = root.appendingPathComponent("roundtrip.zip")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try exported.data.write(to: archiveURL)

        let importedRoot = root.appendingPathComponent("imported")
        let imported = try await FogOfWorldDebugImporter.importArchive(
            at: archiveURL,
            rootURL: importedRoot
        )
        XCTAssertEqual(imported.archiveKind, "Fog sync archive")
        XCTAssertEqual(imported.tileCount, 1)
        XCTAssertEqual(imported.blockCount, 1)
        XCTAssertEqual(imported.revealedCellCount, 1)

        let checkpointDirectory = importedRoot.appendingPathComponent("v1/imports", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointDirectory.path))
        let repeated = try await FogOfWorldDebugImporter.importArchive(
            at: archiveURL,
            rootURL: importedRoot
        )
        XCTAssertEqual(repeated.tileCount, 0)
        XCTAssertEqual(repeated.blockCount, 0)

        let fwss = try await FogOfWorldDebugImporter.exportFWSSArchive(rootURL: root)
        let fwssURL = root.appendingPathComponent("roundtrip.fwss")
        try fwss.data.write(to: fwssURL)
        let importedFWSS = try await FogOfWorldDebugImporter.importArchive(
            at: fwssURL,
            rootURL: root.appendingPathComponent("imported-fwss")
        )
        XCTAssertEqual(importedFWSS.archiveKind, "Fog FWSS archive")
        XCTAssertEqual(importedFWSS.tileCount, 1)
        XCTAssertEqual(importedFWSS.blockCount, 1)
    }
#endif

    func testSourceReplacementPreservesOverlappingContributionAndAtomicity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = ExplorationShardFileStore(rootURL: root.appendingPathComponent("sources"))
        let cache = ExplorationMergedCache(rootURL: root.appendingPathComponent("cache"), shardStore: sources)
        let id = FogBlockID(x: 1, y: 2)

        var a = try FogBitmapBlock(); a.set(x: 1, y: 1); a.set(x: 3, y: 3)
        var b = try FogBitmapBlock(); b.set(x: 3, y: 3); b.set(x: 5, y: 5)
        try await cache.mergeShard(ExplorationShard(sourceID: "a", revision: 1, blocks: [ExplorationShardBlock(id: id, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: a)])]))
        try await cache.mergeShard(ExplorationShard(sourceID: "b", revision: 1, blocks: [ExplorationShardBlock(id: id, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: b)])]))
        let renderHierarchy = ExplorationRenderHierarchy(rootURL: root.appendingPathComponent("cache"))
        let renderTileID = ExplorationRenderTileID(level: 0, x: id.x, y: id.y)
        let renderTileAfterOverlap = try await renderHierarchy.read(renderTileID)
        XCTAssertEqual(renderTileAfterOverlap?.standardCellCount, 3)
        let firstMerged = try await cache.readBlock(id)
        var merged = try XCTUnwrap(firstMerged)
        XCTAssertTrue(merged.bitmap(for: .ground)!.isSet(x: 1, y: 1))
        XCTAssertTrue(merged.bitmap(for: .ground)!.isSet(x: 5, y: 5))

        var a2 = try FogBitmapBlock(); a2.set(x: 1, y: 1)
        try await cache.replaceShard(ExplorationShard(sourceID: "a", revision: 2, blocks: [ExplorationShardBlock(id: id, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: a2)])]))
        let renderTileAfterReplace = try await renderHierarchy.read(renderTileID)
        XCTAssertEqual(renderTileAfterReplace?.standardCellCount, 3)
        let secondMerged = try await cache.readBlock(id)
        merged = try XCTUnwrap(secondMerged)
        XCTAssertTrue(merged.bitmap(for: .ground)!.isSet(x: 1, y: 1))
        XCTAssertTrue(merged.bitmap(for: .ground)!.isSet(x: 3, y: 3))
        XCTAssertTrue(merged.bitmap(for: .ground)!.isSet(x: 5, y: 5))

        try await cache.removeShard(sourceID: "b")
        let renderTileAfterRemove = try await renderHierarchy.read(renderTileID)
        XCTAssertEqual(renderTileAfterRemove?.standardCellCount, 1)
        let thirdMerged = try await cache.readBlock(id)
        merged = try XCTUnwrap(thirdMerged)
        XCTAssertTrue(merged.bitmap(for: .ground)!.isSet(x: 1, y: 1))
        XCTAssertFalse(merged.bitmap(for: .ground)!.isSet(x: 3, y: 3))

        let oldValue = try await sources.read(sourceID: "a")
        let old = try XCTUnwrap(oldValue)
        do {
            try await sources.write(old, failBeforeReplacement: true)
            XCTFail("expected the injected pre-replacement failure")
        } catch {
            // The old shard must remain the valid file after a failed replacement.
        }
        let restored = try await sources.read(sourceID: "a")
        XCTAssertEqual(restored, old)
    }

    func testRemoteRevisionOrderingAndTombstoneCannotResurrectCoverage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sources = ExplorationShardFileStore(rootURL: root.appendingPathComponent("sources"))
        let cache = ExplorationMergedCache(rootURL: root.appendingPathComponent("cache"), shardStore: sources)
        let id = FogBlockID(x: 7, y: 8)

        var current = try FogBitmapBlock()
        current.set(x: 2, y: 2)
        let revision2 = ExplorationShard(sourceID: "remote", revision: 2, blocks: [
            ExplorationShardBlock(id: id, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: current)])
        ])
        try await cache.mergeShard(revision2)

        var stale = try FogBitmapBlock()
        stale.set(x: 9, y: 9)
        let revision1 = ExplorationShard(sourceID: "remote", revision: 1, blocks: [
            ExplorationShardBlock(id: id, layers: [ExplorationLayerBitmap(layer: .ground, bitmap: stale)])
        ])
        try await cache.mergeShard(revision1)
        let afterStaleValue = try await cache.readBlock(id)
        let afterStale = try XCTUnwrap(afterStaleValue)
        XCTAssertTrue(afterStale.bitmap(for: .ground)!.isSet(x: 2, y: 2))
        XCTAssertFalse(afterStale.bitmap(for: .ground)!.isSet(x: 9, y: 9))

        // An empty replacement is the transport-safe tombstone. A later
        // delivery of the old revision must not bring its cells back.
        try await cache.mergeShard(ExplorationShard(sourceID: "remote", revision: 3, blocks: []))
        let afterTombstone = try await cache.readBlock(id)
        XCTAssertNil(afterTombstone)
        try await cache.mergeShard(revision2)
        let afterResurrectionAttempt = try await cache.readBlock(id)
        XCTAssertNil(afterResurrectionAttempt)
    }

    func testFlightFingerprintBoundsRouteAndResolvesMultipleNearbyAirports() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let fingerprint = FlightFingerprint(
            moveID: UUID(),
            start: start,
            end: start.addingTimeInterval(7_200),
            startCoordinate: FlightCoordinate(latitude: 53.63, longitude: 9.99),
            endCoordinate: FlightCoordinate(latitude: 48.35, longitude: 11.79),
            sampledRoute: (0..<200).map { FlightCoordinate(latitude: 53.63 - Double($0) * 0.026, longitude: 9.99 + Double($0) * 0.009) },
            distanceMeters: 760_000
        )

        XCTAssertEqual(fingerprint.sampledRoute.count, 24)
        let resolution = FlightAirportResolver.resolve(
            fingerprint: fingerprint,
            database: BundledAirportDatabase.make()
        )
        XCTAssertEqual(resolution.originCandidates.first?.iataCode, "HAM")
        XCTAssertEqual(resolution.destinationCandidates.first?.iataCode, "MUC")
    }

    func testFlightMatchingRanksDelayedActualTimeAndCachesResponse() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(7_200)
        let fingerprint = FlightFingerprint(
            moveID: UUID(),
            start: start,
            end: end,
            startCoordinate: FlightCoordinate(latitude: 53.6304, longitude: 9.9882),
            endCoordinate: FlightCoordinate(latitude: 48.3538, longitude: 11.7861),
            sampledRoute: [
                FlightCoordinate(latitude: 53.6304, longitude: 9.9882),
                FlightCoordinate(latitude: 50.5, longitude: 10.8),
                FlightCoordinate(latitude: 48.3538, longitude: 11.7861),
            ],
            distanceMeters: 760_000
        )
        let database = BundledAirportDatabase.make()
        let resolution = FlightAirportResolver.resolve(fingerprint: fingerprint, database: database)
        let origin = try XCTUnwrap(resolution.originCandidates.first)
        let destination = try XCTUnwrap(resolution.destinationCandidates.first)

        func candidate(id: String, scheduledDeparture: Date, actualDeparture: Date, actualArrival: Date) -> HistoricalFlightCandidate {
            HistoricalFlightCandidate(
                id: id,
                airlineName: "Example Air",
                airlineIATA: "EX",
                airlineICAO: "EXA",
                marketedFlightNumber: id,
                callsign: "EXA\(id.dropFirst())",
                origin: origin,
                destination: destination,
                scheduledDeparture: scheduledDeparture,
                actualDeparture: actualDeparture,
                scheduledArrival: scheduledDeparture.addingTimeInterval(7_200),
                actualArrival: actualArrival,
                aircraftRegistration: nil,
                aircraftType: "A320",
                historicalTrack: fingerprint.sampledRoute,
                routeDistanceMeters: 760_000,
                sourceIdentifier: "fixture"
            )
        }

        let delayed = candidate(
            id: "EX2055",
            scheduledDeparture: start.addingTimeInterval(-3_600),
            actualDeparture: start,
            actualArrival: end
        )
        let scheduledOnly = candidate(
            id: "EX2056",
            scheduledDeparture: start,
            actualDeparture: start.addingTimeInterval(3_600),
            actualArrival: end.addingTimeInterval(3_600)
        )
        let service = FlightMatchingService(
            database: database,
            provider: InMemoryHistoricalFlightProvider(candidates: [delayed, scheduledOnly])
        )

        let first = try await service.match(fingerprint)
        let second = try await service.match(fingerprint)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.bestMatch?.candidate.id, "EX2055")
        XCTAssertTrue(first.bestMatch?.evidence.contains(where: { $0.signal == .trajectory }) == true)
    }

    func testProviderSuggestionCanBeConfirmedButNeverOverwritesUserMetadata() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let origin = AirportRecord(icaoCode: "EDDH", iataCode: "HAM", name: "Hamburg", coordinate: FlightCoordinate(latitude: 53.63, longitude: 9.99), municipality: "Hamburg", countryCode: "DE", airportType: .largeAirport)
        let destination = AirportRecord(icaoCode: "EDDM", iataCode: "MUC", name: "Munich", coordinate: FlightCoordinate(latitude: 48.35, longitude: 11.79), municipality: "Munich", countryCode: "DE", airportType: .largeAirport)
        let candidate = HistoricalFlightCandidate(
            id: "fixture-2055",
            airlineName: "Example Air",
            airlineIATA: "EX",
            airlineICAO: "EXA",
            marketedFlightNumber: "2055",
            callsign: "EXA2055",
            origin: AirportCandidate(airport: origin, distanceMeters: 100),
            destination: AirportCandidate(airport: destination, distanceMeters: 100),
            scheduledDeparture: start,
            actualDeparture: start,
            scheduledArrival: start.addingTimeInterval(7_200),
            actualArrival: start.addingTimeInterval(7_200),
            aircraftRegistration: nil,
            aircraftType: "A320",
            historicalTrack: [],
            routeDistanceMeters: 760_000,
            sourceIdentifier: "fixture"
        )
        let fingerprint = FlightFingerprint(moveID: UUID(), start: start, end: start.addingTimeInterval(7_200), startCoordinate: origin.coordinate, endCoordinate: destination.coordinate, sampledRoute: [], distanceMeters: 760_000)
        let match = FlightMatchRanker.rank(fingerprint: fingerprint, candidate: candidate)
        let move = MoveSegment(dedupeKey: "flight", startDate: start, endDate: start.addingTimeInterval(7_200), transportMode: .plane, distanceMeters: 760_000, stepCount: nil)

        XCTAssertTrue(move.storeProviderSuggestion(match))
        XCTAssertEqual(move.flightMetadata?.provenance, .providerSuggested)
        XCTAssertTrue(move.confirmFlightMatch(match))
        XCTAssertEqual(move.flightMetadata?.provenance, .userConfirmed)

        let manual = FlightMetadata(airlineName: "Manual Air", marketedFlightNumber: "MAN1", originIATA: "HAM", destinationIATA: "MUC", provenance: .userEntered)
        XCTAssertTrue(move.setUserEnteredFlightMetadata(manual))
        XCTAssertFalse(move.storeProviderSuggestion(match))
        XCTAssertFalse(move.confirmFlightMatch(match))
        XCTAssertEqual(move.flightMetadata?.airlineName, "Manual Air")

        move.markFlightMatchStale()
        XCTAssertFalse(move.flightMetadata?.isStale ?? true)
    }
}
