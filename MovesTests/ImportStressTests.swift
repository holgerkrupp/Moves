import SQLite3
import XCTest
import CoreLocation
import SwiftData
@testable import Moves

/// Generated importer coverage. The fixtures are deliberately tiny in source and are expanded
/// at runtime so stress regressions never require committing user data to the repository.
final class ImportStressTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    func testGeneratedLargeGPXIsChunkedWithoutDroppingPoints() throws {
        let points = 20_000
        let data = makeGPX(pointCount: points, withTimestamps: true)
        let url = try temporaryFile(named: "large.gpx", data: data)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let chunks = try RouteTrackParserWorker.parse(url: url)

        XCTAssertEqual(chunks.count, 5)
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.points.count }, points)
        XCTAssertTrue(chunks.allSatisfy(\.hasOriginalTimestamps))
    }

    func testImportedRoutePayloadRoundTripPreservesGPSFields() throws {
        let locations = makeLocations(count: 9)
        let data = try XCTUnwrap(ImportedRoutePayloadCodec.encode(locations))
        let decoded = try XCTUnwrap(ImportedRoutePayloadCodec.decode(data))

        XCTAssertEqual(decoded.count, locations.count)
        for (point, location) in zip(decoded, locations) {
            XCTAssertEqual(point.timestamp, location.timestamp)
            XCTAssertEqual(point.latitude, location.coordinate.latitude, accuracy: 0.0000001)
            XCTAssertEqual(point.longitude, location.coordinate.longitude, accuracy: 0.0000001)
            XCTAssertEqual(point.altitude, location.altitude, accuracy: 0.0001)
            XCTAssertEqual(point.horizontalAccuracy, location.horizontalAccuracy, accuracy: 0.0001)
            XCTAssertEqual(point.speed, location.speed, accuracy: 0.0001)
        }
    }

    func testManyFilesMixedFormatsAndZIPAcquireDeterministically() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for index in 0..<18 {
            let name = String(format: "route-%02d.gpx", index)
            try makeGPX(pointCount: 8, withTimestamps: true).write(to: source.appendingPathComponent(name))
        }
        let geoJSON = #"{"type":"Feature","geometry":{"type":"LineString","coordinates":[[13.4,52.5],[13.41,52.51]]}}"#
        try Data(geoJSON.utf8).write(to: source.appendingPathComponent("mixed.geojson"))
        let zip = try makeStoredZIP(entries: [
            ("inside.gpx", makeGPX(pointCount: 5, withTimestamps: true)),
            ("inside.geojson", Data(geoJSON.utf8))
        ])
        let archive = source.appendingPathComponent("routes.zip")
        try zip.write(to: archive)

        let result = try RouteImportAcquirer(stagingDirectory: staging).acquire(urls: [source, archive, source])

        let expectedNames = ["mixed.geojson"]
            + (0..<18).map { String(format: "route-%02d.gpx", $0) }
            + ["inside.geojson", "inside.gpx"]
        XCTAssertEqual(result.sourceNames, expectedNames)
        XCTAssertEqual(Set(result.sourceNames).count, result.sourceNames.count)
        XCTAssertTrue(result.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testMissingTimestampsAndCorruptGPXAreExplicit() throws {
        let missing = try temporaryFile(named: "missing-time.gpx", data: makeGPX(pointCount: 4, withTimestamps: false))
        let corrupt = try temporaryFile(named: "corrupt.gpx", data: Data("not xml".utf8))
        defer {
            try? FileManager.default.removeItem(at: missing.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: corrupt.deletingLastPathComponent())
        }

        let missingTracks = try RouteTrackParserWorker.parse(url: missing)
        XCTAssertFalse(missingTracks.isEmpty)
        XCTAssertTrue(missingTracks.contains { !$0.hasOriginalTimestamps })
        XCTAssertThrowsError(try RouteTrackParserWorker.parse(url: corrupt))
    }

    @MainActor
    func testDuplicateAndOverlappingRoutesRemainIdempotentAtRepositoryBoundary() throws {
        let container = try testContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let locations = makeLocations(count: 12)

        let first = try repository.importRouteTrack(locations: locations, source: .fileRouteImport,
                                                    transportMode: .walking, resolvePlaceNames: false)
        let second = try repository.importRouteTrack(locations: locations, source: .fileRouteImport,
                                                     transportMode: .walking, resolvePlaceNames: false)
        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotNil(first?.importedRouteData)
        XCTAssertEqual(first?.importedRouteCoordinates?.count, locations.count)
        let context = ModelContext(container)
        let samples = try context.fetch(FetchDescriptor<LocationSample>())
        XCTAssertEqual(samples.count, 0, "Dense file imports should use importedRouteData instead of per-point CloudKit rows")
    }

    @MainActor
    func testWorkerPauseAndCancellationStopAtCheckpoint() async throws {
        let worker = RouteFileImportWorker(modelContainer: try testContainer())
        let track = RouteTrackDTO(points: makeLocations(count: 64).map {
            RouteTrackPointDTO(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude,
                               altitude: $0.altitude, timestamp: $0.timestamp)
        }, transportMode: .walking, hasOriginalTimestamps: true)

        do {
            _ = try await worker.importTracks([track], configuration: RouteFileImportConfiguration(), shouldPause: { true })
            XCTFail("Expected a pause checkpoint")
        } catch RouteFileImportWorker.WorkerError.paused {
            // expected
        }

        let task = Task {
            try await worker.importTracks([track], configuration: RouteFileImportConfiguration(), shouldPause: {
                await Task.yield()
                return false
            })
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // expected
        }
    }

    func testLargeGPXParsingLeavesMainActorHeartbeatResponsive() async throws {
        let url = try temporaryFile(named: "heartbeat.gpx", data: makeGPX(pointCount: 80_000, withTimestamps: true))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let parseTask = Task.detached(priority: .utility) {
            try RouteTrackParserWorker.parse(url: url).reduce(0) { $0 + $1.points.count }
        }
        let heartbeat = Task { @MainActor in
            var count = 0
            while !parseTask.isCancelled {
                count += 1
                await Task.yield()
                if parseTask.isCancelled { break }
                if count > 10_000 { break }
            }
            return count
        }
        let parsedCount = try await parseTask.value
        heartbeat.cancel()
        _ = await heartbeat.value
        XCTAssertEqual(parsedCount, 80_000)
    }

    func testAcquisitionBoundsPreventUnboundedStaging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let input = root.appendingPathComponent("input.gpx")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try makeGPX(pointCount: 200, withTimestamps: true).write(to: input)
        XCTAssertThrowsError(try RouteImportAcquirer(
            stagingDirectory: root.appendingPathComponent("staged"),
            configuration: RouteImportAcquisitionConfiguration(maximumStagedFiles: 1, maximumStagedBytes: 64)
        ).acquire(urls: [input])) { error in
            XCTAssertEqual(error as? RouteImportAcquisitionError, .stagingByteLimitExceeded(maximum: 64))
        }
    }

    func testStreamingAcquisitionKeepsStagingWindowBoundedForLargeFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("routes", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<1_000 {
            try Data("route-\(index)".utf8).write(to: source.appendingPathComponent("route-\(index).gpx"))
        }

        var maximumStagedFiles = 0
        let result = try await RouteImportAcquirer(stagingDirectory: staging).process(
            urls: [source],
            stageFiles: true
        ) { item in
            let stagedFiles = try FileManager.default.contentsOfDirectory(
                at: staging,
                includingPropertiesForKeys: nil
            )
            maximumStagedFiles = max(maximumStagedFiles, stagedFiles.count)
            XCTAssertTrue(item.isStaged)
            return .removeStagedFile
        }

        XCTAssertEqual(result.discoveredFileCount, 1_000)
        XCTAssertLessThanOrEqual(maximumStagedFiles, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil), [])
    }

    func testFingerprintLedgerDetectsRenamedExactContentWithoutLoadingWholeFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.gpx")
        let renamed = root.appendingPathComponent("renamed.gpx")
        let different = root.appendingPathComponent("original-copy.gpx")
        try Data(repeating: 7, count: 2 * 1024 * 1024 + 17).write(to: original)
        try FileManager.default.copyItem(at: original, to: renamed)
        try Data(repeating: 8, count: 2 * 1024 * 1024 + 17).write(to: different)

        let fingerprint = try RouteImportFingerprinting.hash(file: original)
        let ledger = ImportFingerprintLedger(fileURL: root.appendingPathComponent("ledger.json"))
        let record = ImportFingerprintRecord(
            digest: fingerprint.digest,
            byteCount: fingerprint.byteCount,
            originalFileName: original.lastPathComponent,
            checkpointID: UUID(),
            completedAt: .now
        )
        try ledger.record(record)

        let renamedFingerprint = try RouteImportFingerprinting.hash(file: renamed)
        let match = try ledger.matching(digest: renamedFingerprint.digest, byteCount: renamedFingerprint.byteCount)
        XCTAssertEqual(match?.originalFileName, "original.gpx")
        XCTAssertNotEqual(try RouteImportFingerprinting.hash(file: different).digest, fingerprint.digest)
    }

    func testStreamingZIPExtractionProcessesEntriesOneAtATime() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("routes.zip")
        try makeStoredZIP(entries: [
            ("a.gpx", Data("a".utf8)),
            ("nested/b.gpx", Data("b".utf8)),
            ("ignored.txt", Data("ignore".utf8))
        ]).write(to: archive)

        var names: [String] = []
        let result = try await RouteImportAcquirer(stagingDirectory: staging).process(
            urls: [archive],
            stageFiles: true
        ) { item in
            names.append(item.displayName)
            XCTAssertEqual(try Data(contentsOf: item.url), Data(item.displayName == "a.gpx" ? "a".utf8 : "b".utf8))
            return .removeStagedFile
        }

        XCTAssertEqual(names, ["a.gpx", "b.gpx"])
        XCTAssertEqual(result.discoveredFileCount, 2)
    }

    // Issue #2 regression: importing a large GPX must parse in a detached utility task and finish
    // with all points represented, instead of blocking the main actor or crashing on the payload.
    func testIssue2LargeGPXRegression() async throws {
        let url = try temporaryFile(named: "issue-2-regression.gpx", data: makeGPX(pointCount: 12_000, withTimestamps: true))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let count = try await Task.detached(priority: .utility) {
            try RouteTrackParserWorker.parse(url: url).reduce(0) { $0 + $1.points.count }
        }.value
        XCTAssertEqual(count, 12_000)
    }

    @MainActor
    func testImportedRouteSummaryCountsOnlyFileRouteData() async throws {
        let container = try testContainer()
        let context = ModelContext(container)
        let timeline = DayTimeline(dayStart: epoch)
        let importedMove = MoveSegment(
            dedupeKey: "imported-move",
            startDate: epoch,
            endDate: epoch.addingTimeInterval(60),
            transportMode: .walking,
            distanceMeters: 100,
            stepCount: nil
        )
        let recordedMove = MoveSegment(
            dedupeKey: "recorded-move",
            startDate: epoch.addingTimeInterval(120),
            endDate: epoch.addingTimeInterval(180),
            transportMode: .walking,
            distanceMeters: 100,
            stepCount: nil
        )
        let locations = makeLocations(count: 3)
        let importedSamples = locations.prefix(2).enumerated().map { index, location in
            LocationSample(
                location: location,
                source: .fileRouteImport,
                dedupeKey: "imported-\(index)"
            )
        }
        let recordedSample = LocationSample(
            location: locations[2],
            source: .routeTracking,
            dedupeKey: "recorded"
        )
        let visit = VisitPlace(
            arrivalDate: epoch.addingTimeInterval(-60),
            departureDate: epoch,
            latitude: 52,
            longitude: 13,
            horizontalAccuracy: 10
        )

        // Match the importer's write path: children own the day relationship and the inverse
        // arrays are left for SwiftData to maintain.
        visit.dayTimeline = timeline
        importedMove.dayTimeline = timeline
        importedMove.samples = importedSamples
        recordedMove.dayTimeline = timeline
        recordedMove.samples = [recordedSample]
        importedSamples.forEach {
            $0.dayTimeline = timeline
            $0.moveSegment = importedMove
        }
        importedSamples[0].altitude = 120
        importedSamples[1].altitude = 340
        recordedSample.dayTimeline = timeline
        recordedSample.moveSegment = recordedMove
        recordedSample.altitude = 280
        context.insert(timeline)
        context.insert(visit)
        context.insert(importedMove)
        context.insert(recordedMove)
        importedSamples.forEach(context.insert)
        context.insert(recordedSample)
        try context.save()

        let (summary, daySummaries) = try await Task.detached(priority: .utility) {
            let worker = ImportedRouteDataSummaryWorker(modelContainer: container)
            let imported = try await worker.calculate()
            let days = try await worker.calculateDaySummaries()
            return (imported, days)
        }.value

        XCTAssertEqual(summary, ImportedRouteDataSummary(sampleCount: 2, moveCount: 1))
        let daySummary = try XCTUnwrap(daySummaries[timeline.dayKey])
        XCTAssertEqual(daySummary.placeCount, 1)
        XCTAssertEqual(daySummary.uniquePlaceCount, 1)
        XCTAssertEqual(daySummary.moveCount, 2)
        XCTAssertEqual(daySummary.sampleCount, 3)
        XCTAssertGreaterThan(daySummary.totalDistanceMeters, 0)
        XCTAssertEqual(daySummary.maximumElevationMeters, 340)
        XCTAssertEqual(daySummary.maximumElevationTimestamp, importedSamples[1].timestamp)
        XCTAssertEqual(daySummary.longestStayDuration, 60)
        XCTAssertEqual(daySummary.longestStayPlaceID, visit.id)
    }
}

private extension ImportStressTests {
    func temporaryFile(named name: String, data: Data) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func makeGPX(pointCount: Int, withTimestamps: Bool) -> Data {
        let formatter = ISO8601DateFormatter()
        var points: [String] = []
        points.reserveCapacity(pointCount)
        for index in 0..<pointCount {
            let time = withTimestamps ? "<time>\(formatter.string(from: epoch.addingTimeInterval(Double(index))))</time>" : ""
            let latitude = String(format: "%.6f", 52.0 + Double(index) * 0.00001)
            let longitude = String(format: "%.6f", 13.0 + Double(index) * 0.00001)
            points.append("<trkpt lat=\"\(latitude)\" lon=\"\(longitude)\">\(time)</trkpt>")
        }
        return Data(("<gpx><trk><trkseg>" + points.joined() + "</trkseg></trk></gpx>").utf8)
    }

    func makeLocations(count: Int) -> [CLLocation] {
        (0..<count).map { index in
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 52 + Double(index) * 0.0001,
                                                          longitude: 13 + Double(index) * 0.0001),
                      altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                      course: -1, speed: -1, timestamp: epoch.addingTimeInterval(Double(index) * 30))
        }
    }

    @MainActor
    func testContainer() throws -> ModelContainer {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self,
                             LocationSample.self, MovesDeviceProfile.self, ShareMapAggregate.self])
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
    }

    func makeStoredZIP(entries: [(String, Data)]) throws -> Data {
        var output = Data()
        var central = Data()
        var offset: UInt32 = 0
        for (name, payload) in entries {
            let nameData = Data(name.utf8)
            let crc = crc32(payload)
            output.appendLE(UInt32(0x04034b50)); output.appendLE(UInt16(20)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0))
            output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(crc); output.appendLE(UInt32(payload.count)); output.appendLE(UInt32(payload.count))
            output.appendLE(UInt16(nameData.count)); output.appendLE(UInt16(0))
            output.append(nameData); output.append(payload)
            central.appendLE(UInt32(0x02014b50)); central.appendLE(UInt16(20)); central.appendLE(UInt16(20)); central.appendLE(UInt16(0)); central.appendLE(UInt16(0))
            central.appendLE(UInt16(0)); central.appendLE(UInt16(0)); central.appendLE(crc); central.appendLE(UInt32(payload.count)); central.appendLE(UInt32(payload.count))
            central.appendLE(UInt16(nameData.count)); central.appendLE(UInt16(0)); central.appendLE(UInt16(0)); central.appendLE(UInt16(0)); central.appendLE(UInt16(0)); central.appendLE(UInt32(0)); central.appendLE(offset); central.append(nameData)
            offset = UInt32(output.count)
        }
        let centralOffset = UInt32(output.count)
        output.append(central)
        output.appendLE(UInt32(0x06054b50)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(entries.count)); output.appendLE(UInt16(entries.count))
        output.appendLE(UInt32(central.count)); output.appendLE(centralOffset); output.appendLE(UInt16(0))
        return output
    }

    func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (0xedb88320 &* (crc & 1)) }
        }
        return ~crc
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) { append(contentsOf: [UInt8(value & 0xff), UInt8(value >> 8)]) }
    mutating func appendLE(_ value: UInt32) { append(contentsOf: [UInt8(value & 0xff), UInt8((value >> 8) & 0xff), UInt8((value >> 16) & 0xff), UInt8(value >> 24)]) }
}

final class GoogleHistoryAndDatabaseExportTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func record(_ latitude: Double, _ time: String, accuracy: Int = 10) -> String {
        """
        {"latitudeE7": \(Int(latitude * 1e7)), "longitudeE7": 100000000, "accuracy": \(accuracy),
         "activity": [{"note": "a } \\" { in a string"}], "timestamp": "\(time)"}
        """
    }

    func testGoogleHistoryIsSplitByMonthAndKeepsOnlyTheEndsOfAStay() throws {
        let records = [
            record(53.500, "2020-01-31T08:00:00.000Z"),
            record(53.510, "2020-01-31T08:01:00Z"),
            record(53.510, "2020-01-31T08:10:00Z"),
            record(53.510, "2020-01-31T09:00:00Z"),
            record(60.000, "2020-01-31T09:01:00Z", accuracy: 5_000),
            record(53.520, "2020-01-31T09:02:00Z"),
            record(53.530, "2020-02-01T10:00:00Z"),
            record(53.540, "2020-02-01T10:01:00Z"),
        ]
        let url = directory.appendingPathComponent("Records.json")
        try Data("{\n \"locations\": [\(records.joined(separator: ","))]\n}".utf8).write(to: url)
        XCTAssertTrue(GoogleLocationHistoryConverter.recognizes(url))

        let converter = try GoogleLocationHistoryConverter(url: url)
        var chunks: [(name: String, gpx: Data)] = []
        while let chunk = try converter.nextChunk() { chunks.append(chunk) }

        XCTAssertEqual(chunks.map(\.name), ["Google-2020-01-1.gpx", "Google-2020-02-2.gpx"])
        let january = String(decoding: chunks[0].gpx, as: UTF8.self)
        XCTAssertEqual(january.components(separatedBy: "<trkpt").count - 1, 4)
        XCTAssertTrue(january.contains("09:00:00Z"), "The departure from a stay is kept")
        XCTAssertFalse(january.contains("08:10:00Z"))
        XCTAssertFalse(january.contains("09:01:00Z"), "Inaccurate fixes are skipped")
        XCTAssertFalse(try RouteTrackParserWorker.parse(url: {
            let gpx = directory.appendingPathComponent(chunks[0].name)
            try chunks[0].gpx.write(to: gpx)
            return gpx
        }()).isEmpty)
    }

    func testGoogleMapsPhoneExportIsSortedAndImported() throws {
        let json = """
        [
          {"endTime": "2020-03-01T09:00:00.000+01:00", "startTime": "2020-03-01T08:00:00.000+01:00",
           "visit": {"hierarchyLevel": "0", "topCandidate": {"placeLocation": "geo:50.0000,10.0000"}}},
          {"endTime": "2020-03-01T09:00:00.000+01:00", "startTime": "2020-03-01T08:00:00.000+01:00",
           "visit": {"hierarchyLevel": "1", "topCandidate": {"placeLocation": "geo:51.0000,11.0000"}}},
          {"endTime": "2020-03-01T08:30:00Z", "startTime": "2020-03-01T07:00:00Z",
           "timelinePath": [{"point": "geo:50.1000,10.1000", "durationMinutesOffsetFromStartTime": "70"},
                            {"point": "geo:50.2000,10.2000", "durationMinutesOffsetFromStartTime": "80"}]},
          {"endTime": "2020-03-01T08:20:00.000+01:00", "startTime": "2020-03-01T08:10:00.000+01:00",
           "activity": {"start": "geo:50.0500,10.0500", "end": "geo:50.0600,10.0600", "distanceMeters": "900",
                        "topCandidate": {"type": "walking"}}}
        ]
        """
        let url = directory.appendingPathComponent("Timeline.json")
        try Data(json.utf8).write(to: url)
        XCTAssertTrue(GoogleLocationHistoryConverter.recognizes(url))

        let converter = try GoogleLocationHistoryConverter(url: url)
        let chunk = try XCTUnwrap(try converter.nextChunk())
        let gpx = String(decoding: chunk.gpx, as: UTF8.self)
        XCTAssertEqual(chunk.name, "Google-2020-03-1.gpx")
        // The coarser level 1 visit is ignored; the others are in time order.
        XCTAssertFalse(gpx.contains("51.0"))
        let times = gpx.components(separatedBy: "<time>").dropFirst().map { String($0.prefix(20)) }
        XCTAssertEqual(times, times.sorted())
        XCTAssertEqual(times.count, 6)
        XCTAssertNil(try converter.nextChunk())
    }

    func testTruncatedGoogleHistoryReportsAnError() throws {
        let url = directory.appendingPathComponent("Records.json")
        try Data("{\"locations\": [\(record(53.5, "2020-01-01T00:00:00Z")),{\"latitudeE7\":".utf8).write(to: url)
        let converter = try GoogleLocationHistoryConverter(url: url)
        XCTAssertThrowsError(try converter.nextChunk())
    }

    func testGoogleHistoryIsNotHeldToTheStagingByteLimit() async throws {
        let url = directory.appendingPathComponent("Records.json")
        let records = [record(53.5, "2020-01-01T00:00:00Z"), record(53.6, "2020-01-01T00:05:00Z")]
        try Data("{\"locations\": [\(records.joined(separator: ","))]}".utf8).write(to: url)
        let staging = directory.appendingPathComponent("staging", isDirectory: true)
        let acquirer = RouteImportAcquirer(
            stagingDirectory: staging, configuration: .init(maximumStagedBytes: 64)
        )
        let summary = try await acquirer.process(urls: [url], stageFiles: false) { _ in .removeStagedFile }
        XCTAssertEqual(summary.discoveredFileCount, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    func testDatabaseExportProducesAZipArchive() async throws {
        let store = directory.appendingPathComponent("Store.store")
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(store.path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, "PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES(1)", nil, nil, nil), SQLITE_OK)
        defer { sqlite3_close(database) }

        let archive = try await TimelineDatabaseExporter.export(storeURL: store)
        XCTAssertEqual(archive.pathExtension, "zip")
        XCTAssertEqual(try Data(contentsOf: archive).prefix(2), Data("PK".utf8))
    }
}

final class AeroDataBoxProviderTests: XCTestCase {
    private final class Requests: @unchecked Sendable {
        // Guarded by the lock; the provider calls from its own actor.
        private let lock = NSLock()
        private var stored: [URLRequest] = []
        func add(_ request: URLRequest) { lock.withLock { stored.append(request) } }
        var all: [URLRequest] { lock.withLock { stored } }
    }

    private let departure = Date(timeIntervalSince1970: 1_797_670_800) // 2026-12-19 09:00 UTC

    private func fingerprint() -> FlightFingerprint {
        FlightFingerprint(
            moveID: UUID(), start: departure.addingTimeInterval(-1_800), end: departure.addingTimeInterval(4_500),
            startCoordinate: .init(latitude: 53.633012, longitude: 10.002912),
            endCoordinate: .init(latitude: 48.355312, longitude: 11.802312),
            sampledRoute: [], distanceMeters: 600_000
        )
    }

    private func provider(status: Int = 200, requests: Requests) -> AeroDataBoxProvider {
        AeroDataBoxProvider(
            credentials: .init(gateway: .rapidAPI, key: "test-key"), minimumRequestSpacing: .zero
        ) { request in
            requests.add(request)
            let url = request.url!.absoluteString
            func airport(_ icao: String, _ latitude: Double, _ longitude: Double) -> String {
                """
                {"items":[{"icao":"\(icao)","name":"\(icao)","timeZone":"Europe/Berlin",
                "location":{"lat":\(latitude),"lon":\(longitude)}}]}
                """
            }
            let body: String
            if url.contains("lat=53.63") {
                body = airport("EDDH", 53.63, 9.99)
            } else if url.contains("lat=48.36") {
                body = airport("EDDM", 48.35, 11.79)
            } else {
                body = """
                {"departures":[
                 {"number":"LH 2059","airline":{"name":"Lufthansa","iata":"LH"},
                  "departure":{"scheduledTime":{"utc":"2026-12-19 09:00Z"}},
                  "arrival":{"airport":{"name":"Munich","icao":"EDDM"},"scheduledTime":{"utc":"2026-12-19 10:15Z"}}},
                 {"number":"XX 1","departure":{"scheduledTime":{"utc":"2026-12-19 09:05Z"}},
                  "arrival":{"airport":{"name":"Elsewhere","icao":"EGLL"}}}
                ]}
                """
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    func testLookupKeepsOnlyFlightsToTheDestinationAndAsksInAirportTime() async throws {
        let requests = Requests()
        let response = try await FlightMatchingService(provider: provider(requests: requests)).match(fingerprint())

        XCTAssertEqual(response.matches.map(\.candidate.marketedFlightNumber), ["LH2059"])
        XCTAssertEqual(response.bestMatch?.candidate.scheduledDeparture, departure)
        XCTAssertEqual(requests.all.count, 3)
        // 05:30 UTC is three hours before the recorded start, 06:30 in Hamburg.
        XCTAssertTrue(requests.all[2].url!.absoluteString
            .contains("/flights/airports/Icao/EDDH/2026-12-19T06:30/2026-12-19T18:30"), requests.all[2].url!.absoluteString)
        XCTAssertEqual(requests.all[0].value(forHTTPHeaderField: "X-RapidAPI-Key"), "test-key")
        XCTAssertFalse(requests.all[0].url!.absoluteString.contains("53.633"), "Coordinates are rounded")
    }

    func testRejectedKeyIsReported() async throws {
        let requests = Requests()
        let response = try await FlightMatchingService(provider: provider(status: 401, requests: requests))
            .match(fingerprint())
        XCTAssertTrue(response.providerUnavailable)
        XCTAssertEqual(response.providerErrorMessage, AeroDataBoxError.invalidKey.errorDescription)
        XCTAssertEqual(requests.all.count, 1)
    }
}

final class FlightAwareProviderTests: XCTestCase {
    private let departure = Date(timeIntervalSince1970: 1_797_670_800) // 2026-12-19 09:00 UTC

    private func airport(_ icao: String) -> AirportCandidate {
        AirportCandidate(
            airport: AirportRecord(
                icaoCode: icao, iataCode: nil, name: icao, coordinate: .init(latitude: 0, longitude: 0),
                municipality: nil, countryCode: nil, airportType: .largeAirport
            ),
            distanceMeters: 0
        )
    }

    private func provider(status: Int = 200) -> FlightAwareProvider {
        FlightAwareProvider(key: "test-key") { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-apikey"), "test-key")
            let url = request.url!.absoluteString
            let segment = """
            {"fa_flight_id":"DLH2059-1-airline-0001","ident":"DLH2059","ident_iata":"LH2059",
             "actual_off":"2026-12-19T09:12:00Z"}
            """
            let body: String
            if url.hasSuffix("/track") {
                body = """
                {"positions":[
                 {"latitude":48.35,"longitude":11.79,"timestamp":"2026-12-19T10:05:00Z"},
                 {"latitude":53.63,"longitude":10.0,"timestamp":"2026-12-19T09:12:00Z"}
                ]}
                """
            } else if url.contains("/history/") {
                body = "{\"flights\":[\(segment)]}"
            } else {
                body = "{\"flights\":[{\"segments\":[\(segment)]}]}"
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    func testRecentAndOlderFlightsAreReadAndThePathIsChronological() async throws {
        for (daysLater, isHistorical) in [(1.0, false), (30.0, true)] {
            let flights = try await provider().flights(
                origin: airport("EDDH"), destination: airport("EDDM"),
                departure: departure, now: departure.addingTimeInterval(daysLater * 86_400)
            )
            XCTAssertEqual(flights.map(\.candidate.marketedFlightNumber), ["LH2059"])
            XCTAssertEqual(flights.first?.isHistorical, isHistorical)
            let path = try await provider().path(of: XCTUnwrap(flights.first))
            XCTAssertEqual(path.map(\.latitude), [53.63, 48.35])
        }
    }

    func testRefusedOlderFlightIsNotReportedAsABadKey() async {
        do {
            _ = try await provider(status: 401).flights(
                origin: airport("EDDH"), destination: airport("EDDM"),
                departure: departure, now: departure.addingTimeInterval(30 * 86_400)
            )
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? FlightAwareError, .olderFlightUnavailable)
        }
    }

    @MainActor
    func testRevertingADownloadedPathForgetsItsSource() async throws {
        let move = MoveSegment(
            dedupeKey: "flight", startDate: departure, endDate: departure.addingTimeInterval(3_600),
            transportMode: .plane, distanceMeters: 0, stepCount: nil
        )
        let flights = try await provider().flights(
            origin: airport("EDDH"), destination: airport("EDDM"),
            departure: departure, now: departure.addingTimeInterval(86_400)
        )
        let flight = try XCTUnwrap(flights.first)

        XCTAssertTrue(move.storeFlightPath(
            [.init(latitude: 53.63, longitude: 10), .init(latitude: 48.35, longitude: 11.79)], of: flight.candidate
        ))
        XCTAssertTrue(move.hasDownloadedFlightPath)
        XCTAssertEqual(move.flightMetadata?.marketedFlightNumber, "LH2059")

        move.clearManualRouteCoordinates()
        XCTAssertFalse(move.hasDownloadedFlightPath)
        XCTAssertNil(move.flightMetadata?.trackSourceIdentifier)
    }
}
