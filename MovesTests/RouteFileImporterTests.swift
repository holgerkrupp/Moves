import CoreLocation
import SwiftData
import XCTest
@testable import Moves

/// Runs the whole importer against generated files. iOS only: the importer keeps its state in
/// fixed locations, which on a Mac would be the developer's own import queue.
@MainActor
final class RouteFileImporterTests: XCTestCase {
    private var directory: URL!
    private let stateKey = "Moves.routeFileImport.state"

    override func setUp() async throws {
        resetImportState()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        resetImportState()
        try? FileManager.default.removeItem(at: directory)
    }

    func testStoppingAnImportEndsItAndForgetsTheJob() async throws {
        let container = try makeContainer()
        let importer = makeImporter(container)
        importer.start(urls: try makeFiles(40), configuration: .init())
        try await wait { try self.moveCount(container) >= 3 }

        importer.cancel()
        let atCancel = try moveCount(container)
        try await Task.sleep(for: .seconds(3))

        XCTAssertLessThanOrEqual(try moveCount(container), atCancel + 1)
        XCTAssertEqual(importer.state, .idle)
        XCTAssertFalse(hasStoredState)
        XCTAssertNil(importer.lastErrorMessage)

        // A new import must not be disturbed by the one that was stopped.
        importer.start(urls: try makeFiles(2, year: 2017), configuration: .init())
        await importer.resumeAndWait()
        XCTAssertEqual(importer.state, .completed)
        XCTAssertEqual(importer.lastReport?.fileCount, 2)
    }

    func testSkipExistingDatesKeepsEveryNewTripButSkipsOlderDays() async throws {
        let container = try makeContainer()
        let importer = makeImporter(container)
        let day = date(2016)
        importer.start(urls: [try write(track(day, latitude: 40), to: "old.gpx")], configuration: .init())
        await importer.resumeAndWait()

        let newDay = day.addingTimeInterval(3 * 86_400)
        let urls = [
            try write(track(newDay, latitude: 41) + track(newDay.addingTimeInterval(3 * 3_600), latitude: 42), to: "a.gpx"),
            try write(track(newDay.addingTimeInterval(6 * 3_600), latitude: 43), to: "b.gpx"),
            try write(track(day.addingTimeInterval(3 * 3_600), latitude: 44), to: "c.gpx")
        ]
        importer.start(urls: urls, configuration: .init(existingDataPolicy: .skipDate))
        await importer.resumeAndWait()

        // One old trip, three new trips on the new day, and nothing added to the old day.
        XCTAssertEqual(try moveCount(container), 4)
    }

    func testResumeReportsAMissingSourceAndCanBeRetried() async throws {
        let container = try makeContainer()
        let importer = makeImporter(container)
        let files = try makeFiles(12)
        importer.start(urls: [directory], configuration: .init())
        try await wait { try self.moveCount(container) >= 2 }
        importer.pause()
        try await wait { importer.state == .paused }

        // Deleted rather than moved: a bookmark would still find a moved folder.
        let backup = directory.appendingPathExtension("backup")
        try FileManager.default.copyItem(at: directory, to: backup)
        try FileManager.default.removeItem(at: directory)
        importer.resume()
        try await wait(seconds: 10) { !importer.isImporting }
        XCTAssertEqual(importer.state, .failed)
        XCTAssertNotNil(importer.lastErrorMessage)
        XCTAssertEqual(importer.importCoordinator.jobs.first?.state, .failed)

        try FileManager.default.moveItem(at: backup, to: directory)
        await importer.resumeAndWait()
        XCTAssertEqual(importer.state, .completed)
        XCTAssertEqual(try moveCount(container), files.count)
    }

    func testPausedImportWithStagedCopiesResumes() async throws {
        let container = try makeContainer()
        let importer = makeImporter(container)
        let files = try makeFiles(12)
        importer.start(urls: files, configuration: .init(fileHandlingMode: .stageAll))
        try await wait { try self.moveCount(container) >= 2 }
        importer.pause()
        try await wait { importer.state == .paused }

        await importer.resumeAndWait()
        XCTAssertEqual(importer.state, .completed)
        XCTAssertEqual(try moveCount(container), files.count)
        XCTAssertTrue(importer.importCoordinator.recoveryItems.isEmpty)
    }

    func testRestartDoesNotFlagItsOwnFilesAsDuplicates() async throws {
        for handling in [RouteFileImportFileHandlingMode.oneAtATime, .stageAll] {
            resetImportState()
            let container = try makeContainer()
            let importer = makeImporter(container)
            let files = try makeFiles(10)
            importer.start(urls: files, configuration: .init(fileHandlingMode: handling))
            try await wait { try self.moveCount(container) >= 3 }

            importer.restart()
            XCTAssertEqual(importer.state, .paused)
            await importer.resumeAndWait()

            XCTAssertEqual(importer.state, .completed)
            XCTAssertEqual(importer.lastReport?.fileCount, files.count)
            XCTAssertEqual(try moveCount(container), files.count)
            XCTAssertTrue(importer.importCoordinator.recoveryItems.isEmpty)
        }
    }

    func testInterruptedImportContinuesWithFilesThatWereNotDiscoveredYet() async throws {
        let container = try makeContainer()
        let files = try makeFiles(8)
        let first = makeImporter(container)
        first.start(urls: files, configuration: .init())
        try await wait { try self.moveCount(container) >= 2 }
        first.suspend()
        try await wait { first.state == .paused }
        XCTAssertTrue(ShareMapAggregateDirtyPeriods.contains("year:2015"))
        XCTAssertLessThan(try moveCount(container), files.count)

        // A later background launch has only the stored state.
        let second = makeImporter(container)
        second.restorePersistedStateIfNeeded()
        second.resumeInterruptedImport()
        await second.waitUntilIdle()
        XCTAssertEqual(second.state, .completed)
        XCTAssertEqual(try moveCount(container), files.count)
        XCTAssertFalse(hasStoredState)
    }

    func testImportPausedByTheUserStaysPaused() async throws {
        let container = try makeContainer()
        let first = makeImporter(container)
        first.start(urls: try makeFiles(8), configuration: .init())
        try await wait { try self.moveCount(container) >= 2 }
        first.pause()
        try await wait { first.state == .paused }

        let second = makeImporter(container)
        second.restorePersistedStateIfNeeded()
        second.resumeInterruptedImport()
        XCTAssertEqual(second.state, .paused)
        XCTAssertTrue(second.canResume)
    }

    func testFilesFinishedJustBeforeAnInterruptionAreNotDuplicates() async throws {
        let container = try makeContainer()
        let files = try makeFiles(8)
        let first = makeImporter(container)
        first.start(urls: files, configuration: .init())
        try await wait { try self.moveCount(container) >= 1 }
        // The checkpoint of a crashed import may be older than its fingerprints.
        let olderCheckpoint = try XCTUnwrap(UserDefaults.standard.data(forKey: stateKey))
        try await wait { try self.moveCount(container) >= 4 }
        first.suspend()
        try await wait { first.state == .paused }
        UserDefaults.standard.set(olderCheckpoint, forKey: stateKey)

        let second = makeImporter(container)
        second.restorePersistedStateIfNeeded()
        second.resumeInterruptedImport()
        await second.waitUntilIdle()
        XCTAssertEqual(second.state, .completed)
        XCTAssertEqual(try moveCount(container), files.count)
        XCTAssertTrue(second.importCoordinator.recoveryItems.isEmpty)
    }

    /// Compare the printed time before and after changes to the import path.
    func testImportThroughput() async throws {
        let container = try makeContainer()
        let importer = makeImporter(container)
        let files = try makeFiles(200)
        let start = ContinuousClock.now
        importer.start(urls: files, configuration: .init())
        await importer.waitUntilIdle()
        print("Imported 200 files in \(start.duration(to: .now))")
        XCTAssertEqual(try moveCount(container), files.count)
    }

    // MARK: - Helpers

    private var hasStoredState: Bool { UserDefaults.standard.data(forKey: stateKey) != nil }

    private func resetImportState() {
        for key in [stateKey, "Moves.routeFileImport.failedImports"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Moves")
        for name in ["ImportQueue.json", "ImportRecovery.json", "ImportFingerprints.json", "RouteImport"] {
            try? FileManager.default.removeItem(at: base.appendingPathComponent(name))
        }
    }

    private func makeContainer() throws -> ModelContainer {
        try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
    }

    private func makeImporter(_ container: ModelContainer) -> RouteFileImporter {
        RouteFileImporter(modelContext: ModelContext(container))
    }

    private func moveCount(_ container: ModelContainer) throws -> Int {
        try ModelContext(container).fetchCount(FetchDescriptor<MoveSegment>())
    }

    private func wait(
        seconds: Double = 30, _ condition: @MainActor () throws -> Bool,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out", file: file, line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func date(_ year: Int) -> Date {
        ISO8601DateFormatter().date(from: "\(year)-01-01T10:00:00Z")!
    }

    /// One file per day, each with a single route.
    private func makeFiles(_ count: Int, year: Int = 2015) throws -> [URL] {
        try (0..<count).map { index in
            let start = date(year).addingTimeInterval(Double(index) * 86_400)
            return try write(track(start, latitude: 40 + Double(index % 50) * 0.1),
                             to: String(format: "%d-%05d.gpx", year, index))
        }
    }

    private func write(_ tracks: String, to name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("<?xml version=\"1.0\"?><gpx version=\"1.1\" creator=\"t\">\(tracks)</gpx>".utf8).write(to: url)
        return url
    }

    private func track(_ start: Date, latitude: Double) -> String {
        let formatter = ISO8601DateFormatter()
        let points = (0..<20).map { index in
            "<trkpt lat=\"\(latitude + Double(index) * 0.001)\" lon=\"8.0\"><time>"
                + formatter.string(from: start.addingTimeInterval(Double(index) * 30)) + "</time></trkpt>"
        }
        return "<trk><trkseg>\(points.joined())</trkseg></trk>"
    }
}
