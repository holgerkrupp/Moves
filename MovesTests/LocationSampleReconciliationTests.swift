import XCTest
import CoreLocation
import SwiftData
@testable import Moves

@MainActor
final class LocationSampleReconciliationTests: XCTestCase {
    func testReconstructsPersistedOutAndBackWithoutAnIntermediateVisit() throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let origin = VisitPlace(
            arrivalDate: start,
            departureDate: nil,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        let day = DayTimeline(dayStart: start)
        origin.dayTimeline = day
        context.insert(day)
        context.insert(origin)
        try context.save()

        let persisted = try repository.appendSamples(from: [
            location(latitude: 52.5400, longitude: 13.4050, timestamp: start.addingTimeInterval(15 * 60)),
            location(latitude: 52.5500, longitude: 13.4050, timestamp: start.addingTimeInterval(35 * 60)),
            location(latitude: 52.5205, longitude: 13.4052, timestamp: start.addingTimeInterval(70 * 60)),
        ], source: .significantChange)

        let result = try LocationSampleReconciliation().reconcile(
            afterPersisting: persisted,
            from: origin,
            using: repository
        )

        guard case .created = result.status else {
            return XCTFail("Expected the sparse excursion to create one automatic move, got \(result.status)")
        }
        XCTAssertEqual(result.timingConfidence, .weak)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 1)

        let move = try XCTUnwrap(context.fetch(FetchDescriptor<MoveSegment>()).first)
        XCTAssertEqual(move.startPlace?.id, origin.id)
        XCTAssertEqual(move.endPlace?.id, origin.id)
        XCTAssertEqual(move.samples.count, 3)
        XCTAssertGreaterThan(move.distanceMeters, 5_000)
        XCTAssertNotEqual(move.transportMode, .plane)
        XCTAssertNil(origin.departureDate, "A sparse sample must not become an authoritative departure")
    }

    func testRepeatedReconciliationIsIdempotentAndUsesTheSameMove() throws {
        let fixture = try makeFixture()
        let first = try fixture.repository.appendSamples(from: [
            location(latitude: 52.5400, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(15 * 60)),
            location(latitude: 52.5500, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(35 * 60)),
            location(latitude: 52.5205, longitude: 13.4052, timestamp: fixture.start.addingTimeInterval(70 * 60)),
        ], source: .significantChange)
        let service = LocationSampleReconciliation()

        let firstResult = try service.reconcile(
            afterPersisting: first,
            from: fixture.origin,
            using: fixture.repository
        )
        let firstID = try XCTUnwrap(firstResult.moveID)
        let secondResult = try service.reconcile(
            afterPersisting: first,
            from: fixture.origin,
            using: fixture.repository
        )

        XCTAssertEqual(secondResult.status, .updated)
        XCTAssertEqual(secondResult.moveID, firstID)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
        XCTAssertEqual(try fixture.context.fetch(FetchDescriptor<MoveSegment>()).first?.samples.count, 3)
    }

    func testAuthoritativeHealthSamplesAreNotReinterpreted() throws {
        let fixture = try makeFixture()
        let samples = try fixture.repository.appendSamples(from: [
            location(latitude: 52.5400, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(15 * 60)),
            location(latitude: 52.5500, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(35 * 60)),
            location(latitude: 52.5205, longitude: 13.4052, timestamp: fixture.start.addingTimeInterval(70 * 60)),
        ], source: .healthWorkoutRoute)

        let result = try LocationSampleReconciliation().reconcile(
            afterPersisting: samples,
            from: fixture.origin,
            using: fixture.repository
        )

        XCTAssertEqual(result.status, .noChange(.authoritativeData))
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
    }

    func testOneWaySparseSamplesDoNotCreateAnExcursion() throws {
        let fixture = try makeFixture()
        let samples = try fixture.repository.appendSamples(from: [
            location(latitude: 52.5400, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(15 * 60)),
            location(latitude: 52.5500, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(35 * 60)),
        ], source: .significantChange)

        let result = try LocationSampleReconciliation().reconcile(
            afterPersisting: samples,
            from: fixture.origin,
            using: fixture.repository
        )

        XCTAssertEqual(result.status, .noChange(.insufficientOutAndBackEvidence))
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
    }

    func testLaterVisitConvergesOntoTheReconstructedMove() async throws {
        let fixture = try makeFixture()
        let samples = try fixture.repository.appendSamples(from: [
            location(latitude: 52.5400, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(15 * 60)),
            location(latitude: 52.5500, longitude: 13.4050, timestamp: fixture.start.addingTimeInterval(35 * 60)),
            location(latitude: 52.5205, longitude: 13.4052, timestamp: fixture.start.addingTimeInterval(70 * 60)),
        ], source: .significantChange)
        let service = LocationSampleReconciliation()
        let provisional = try service.reconcile(
            afterPersisting: samples,
            from: fixture.origin,
            using: fixture.repository
        )
        XCTAssertEqual(provisional.status, .created)

        let assembler = DefaultTimelineAssembler(
            repository: fixture.repository,
            motionClassifier: SampleWalkingClassifier(),
            placeNameResolver: SamplePlaceNameResolver(),
            automaticallyFillsVisitGaps: { true }
        )
        await assembler.ingestVisit(ReconciliationVisit(
            coordinate: fixture.origin.coordinate,
            horizontalAccuracy: 20,
            arrivalDate: fixture.start.addingTimeInterval(70 * 60),
            departureDate: .distantFuture
        ))

        let moves = try fixture.context.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(moves.count, 1)
        XCTAssertNotEqual(moves.first?.endPlace?.id, fixture.origin.id)
        XCTAssertEqual(moves.first?.samples.count, 3)
    }

    private struct Fixture {
        let context: ModelContext
        let repository: SwiftDataTimelineRepository
        let origin: VisitPlace
        let start: Date
    }

    private func makeFixture() throws -> Fixture {
        let container = try makeContainer()
        let context = ModelContext(container)
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let day = DayTimeline(dayStart: start)
        let origin = VisitPlace(
            arrivalDate: start,
            departureDate: nil,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        origin.dayTimeline = day
        context.insert(day)
        context.insert(origin)
        try context.save()
        return Fixture(context: context, repository: repository, origin: origin, start: start)
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    private func location(
        latitude: CLLocationDegrees,
        longitude: CLLocationDegrees,
        timestamp: Date
    ) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: 0,
            horizontalAccuracy: 20,
            verticalAccuracy: 20,
            course: 0,
            speed: 1.5,
            timestamp: timestamp
        )
    }
}

private struct SampleWalkingClassifier: MotionClassifier {
    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode {
        .walking
    }

    func stepCount(start: Date, end: Date) async -> Int? {
        nil
    }
}

private struct SamplePlaceNameResolver: PlaceNameResolver {
    func resolveName(for coordinate: CLLocationCoordinate2D) async -> String? {
        nil
    }
}

private final class ReconciliationVisit: CLVisit {
    private let mockedCoordinate: CLLocationCoordinate2D
    private let mockedHorizontalAccuracy: CLLocationAccuracy
    private let mockedArrivalDate: Date
    private let mockedDepartureDate: Date

    init(
        coordinate: CLLocationCoordinate2D,
        horizontalAccuracy: CLLocationAccuracy,
        arrivalDate: Date,
        departureDate: Date
    ) {
        mockedCoordinate = coordinate
        mockedHorizontalAccuracy = horizontalAccuracy
        mockedArrivalDate = arrivalDate
        mockedDepartureDate = departureDate
        super.init()
    }

    override var coordinate: CLLocationCoordinate2D { mockedCoordinate }
    override var horizontalAccuracy: CLLocationAccuracy { mockedHorizontalAccuracy }
    override var arrivalDate: Date { mockedArrivalDate }
    override var departureDate: Date { mockedDepartureDate }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
