import CoreLocation
import SwiftData
import XCTest
@testable import Moves

@MainActor
final class TimelineDayPresentationStagingTests: XCTestCase {
    func testFirstPaintSnapshotDefersRouteGeometryAndExactCounts() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let dayStart = Date(timeIntervalSince1970: 1_790_000_000)
        let move = MoveSegment(
            dedupeKey: "staged-imported-route",
            startDate: dayStart.addingTimeInterval(60),
            endDate: dayStart.addingTimeInterval(600),
            transportMode: .train,
            distanceMeters: 12_000,
            stepCount: nil
        )
        let imported = [
            CLLocation(latitude: 52.5200, longitude: 13.4050),
            CLLocation(latitude: 52.5300, longitude: 13.4150),
            CLLocation(latitude: 52.5400, longitude: 13.4250)
        ]
        move.importedRouteData = ImportedRoutePayloadCodec.encode(imported)
        container.mainContext.insert(move)
        try container.mainContext.save()

        let snapshot = try await TimelineDayPresentationWorker(modelContainer: container).snapshot(
            dayStart: dayStart,
            includeExactCounts: false,
            includeRouteGeometry: false
        )
        let moveSnapshot = try XCTUnwrap(snapshot.moves.first)

        XCTAssertFalse(snapshot.countsAreExact)
        XCTAssertEqual(moveSnapshot.rawRouteCoordinates, [])
        XCTAssertTrue(snapshot.routeGeometryInputs.isEmpty)

        let fullSnapshot = try await TimelineDayPresentationWorker(modelContainer: container).snapshot(
            dayStart: dayStart,
            includeExactCounts: false,
            includeRouteGeometry: true
        )
        XCTAssertNotNil(fullSnapshot.routeGeometryInputs.first?.importedRouteData)
        XCTAssertEqual(fullSnapshot.routeGeometryInputs.first?.moveID, move.id)
    }

    func testRowsAndGeometryShareOneFetchedRevisionUntilInvalidated() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000))
        let dayKey = DayTimeline.makeDayKey(for: start)
        let move = MoveSegment(dedupeKey: "shared-staged-route", startDate: start.addingTimeInterval(60),
                               endDate: start.addingTimeInterval(600), transportMode: .train,
                               distanceMeters: 1_800, stepCount: nil)
        move.importedRouteData = ImportedRoutePayloadCodec.encode([
            CLLocation(latitude: 52.5200, longitude: 13.4050),
            CLLocation(latitude: 52.5300, longitude: 13.4150)
        ])
        container.mainContext.insert(move)
        try container.mainContext.save()

        func snapshot(geometry: Bool, generation: Int) async throws -> TimelineDaySnapshot {
            try await DayPresentationValueSourceCache.snapshot(
                modelContainer: container, dayStart: start, dayKey: dayKey, generation: generation,
                includeExactCounts: false, includeRouteGeometry: geometry
            )
        }

        let first = try await snapshot(geometry: false, generation: 0)
        XCTAssertEqual(first.moves.map(\.id), [move.id])
        XCTAssertTrue(first.moves[0].rawRouteCoordinates.isEmpty)
        XCTAssertEqual(first.routeGeometryInputs.first?.moveID, move.id)

        let later = MoveSegment(dedupeKey: "next-revision", startDate: start.addingTimeInterval(900),
                                endDate: start.addingTimeInterval(1_200), transportMode: .walking,
                                distanceMeters: 500, stepCount: nil)
        container.mainContext.insert(later)
        try container.mainContext.save()
        let map = try await snapshot(geometry: true, generation: 1)
        XCTAssertEqual(map.moves.map(\.id), [move.id])
        XCTAssertEqual(map.moves.first?.rawRouteCoordinates.count, 2)

        DayPresentationValueSourceCache.remove(dayKey: dayKey)
        let refreshed = try await snapshot(geometry: false, generation: 2)
        XCTAssertEqual(Set(refreshed.moves.map(\.id)), [move.id, later.id])
    }

    func testMixedPresentationChangesPreserveAllDayAndVisitIDs() throws {
        let visit = UUID()
        let additionalVisit = UUID()
        let scoped = [
            Notification(name: .movesVisitedPlaceDidChange, object: visit, userInfo: [
                "dayKeys": ["2026-12-22", "2026-12-23"], "objectIDs": [additionalVisit.uuidString]
            ]),
            Notification(name: .movesLocationSamplesDidChange, userInfo: ["dayKeys": ["2026-12-24"]])
        ]
        let merged = try XCTUnwrap(TimelineNotificationCoalescer.presentationChange(from: scoped))
        XCTAssertEqual(merged.affectedDayKeys, ["2026-12-22", "2026-12-23", "2026-12-24"])
        XCTAssertEqual(merged.placeIDs, [visit, additionalVisit])

        let unscoped = scoped + [Notification(name: .movesCloudKitImportObserved)]
        XCTAssertNil(TimelineNotificationCoalescer.presentationChange(from: unscoped)?.affectedDayKeys)
    }

    func testRawRowIdentityIncludesDevice() {
        func fix(device: String) -> TimelineSampleSnapshot {
            TimelineSampleSnapshot(dedupeKey: "same-fix", deviceIdentifier: device, timestamp: .distantPast,
                                   latitude: 52.51, longitude: 13.4, altitude: 0, horizontalAccuracy: 7,
                                   speed: 0, sourceRawValue: LocationSampleSource.significantChange.rawValue,
                                   moveID: nil)
        }
        XCTAssertNotEqual(TimelineEntry.rawFix(fix(device: "phone")).id,
                          TimelineEntry.rawFix(fix(device: "other-phone")).id)
    }

    func testDeferredImportedGeometryPreparationPreservesRecordedCoordinates() async throws {
        let imported = [
            CLLocation(latitude: 52.5200, longitude: 13.4050),
            CLLocation(latitude: 52.5300, longitude: 13.4150),
            CLLocation(latitude: 52.5400, longitude: 13.4250)
        ]
        let moveID = UUID()
        let input = TimelineMoveRouteGeometryInput(
            moveID: moveID,
            importedRouteData: ImportedRoutePayloadCodec.encode(imported),
            startPlace: nil,
            endPlace: nil,
            samples: [],
            usesHealthWorkoutRoute: false
        )

        let preparedRoutes = try TimelineRouteGeometryPreparer.prepare([input])
        let prepared = try XCTUnwrap(preparedRoutes.first)

        XCTAssertEqual(prepared.moveID, moveID)
        XCTAssertEqual(prepared.rawCoordinates.map(\.latitude), imported.map { $0.coordinate.latitude })
        XCTAssertEqual(prepared.rawCoordinates.map(\.longitude), imported.map { $0.coordinate.longitude })
    }

    func testDeferredRawFixPreparationUsesOnlyRecordedSamplesAndKeepsEndpoints() async throws {
        let start = TimelinePlaceSnapshot(VisitPlace(
            arrivalDate: .distantPast, departureDate: nil, latitude: 52.5,
            longitude: 13.4, horizontalAccuracy: 5
        ))
        let end = TimelinePlaceSnapshot(VisitPlace(
            arrivalDate: .distantFuture, departureDate: nil, latitude: 52.52,
            longitude: 13.42, horizontalAccuracy: 5
        ))
        let samples = [
            TimelineSampleSnapshot(
                dedupeKey: "fix", deviceIdentifier: "device", timestamp: Date(),
                latitude: 52.51, longitude: 13.41, altitude: 0, horizontalAccuracy: 5,
                speed: 1, sourceRawValue: LocationSampleSource.significantChange.rawValue,
                moveID: nil
            )
        ]
        let input = TimelineMoveRouteGeometryInput(
            moveID: UUID(), importedRouteData: nil, startPlace: start, endPlace: end,
            samples: samples, usesHealthWorkoutRoute: false
        )

        let preparedRoutes = try TimelineRouteGeometryPreparer.prepare([input])
        let prepared = try XCTUnwrap(preparedRoutes.first)

        XCTAssertEqual(prepared.rawCoordinates.count, 3)
        XCTAssertEqual(prepared.rawCoordinates.first?.latitude, start.latitude)
        XCTAssertEqual(prepared.rawCoordinates.last?.longitude, end.longitude)
    }

    func testFirstDaySnapshotCreatesStreetMatchRequestAndCachedMatchIsNotRescheduled() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let dayStart = Date(timeIntervalSince1970: 1_790_000_000)
        let move = MoveSegment(
            dedupeKey: "first-paint-road-match",
            startDate: dayStart.addingTimeInterval(60),
            endDate: dayStart.addingTimeInterval(600),
            transportMode: .automotive,
            distanceMeters: 1_500,
            stepCount: nil
        )
        let samples = [
            LocationSample(
                location: CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
                    altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                    course: -1, speed: 4, timestamp: dayStart.addingTimeInterval(120)
                ),
                source: .significantChange,
                dedupeKey: "match-a"
            ),
            LocationSample(
                location: CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: 52.5300, longitude: 13.4150),
                    altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1,
                    course: -1, speed: 4, timestamp: dayStart.addingTimeInterval(540)
                ),
                source: .significantChange,
                dedupeKey: "match-b"
            )
        ]
        move.samples = samples
        for sample in samples {
            sample.moveSegment = move
            container.mainContext.insert(sample)
        }
        container.mainContext.insert(move)
        try container.mainContext.save()

        let worker = TimelineDayPresentationWorker(modelContainer: container)
        let firstSnapshot = try await worker.snapshot(dayStart: dayStart, includeRouteGeometry: true)
        let firstRequest = try XCTUnwrap(TimelineRouteMatchRequestBuilder.requests(from: firstSnapshot.moves).first)
        XCTAssertEqual(firstRequest.moveID, move.id)
        XCTAssertEqual(firstRequest.fallback.count, 2)

        move.storeSyncedRouteCoordinates(
            [
                CLLocationCoordinate2D(latitude: 52.5201, longitude: 13.4051),
                CLLocationCoordinate2D(latitude: 52.5301, longitude: 13.4151)
            ],
            signature: firstRequest.cacheSignature
        )
        try container.mainContext.save()

        let matchedSnapshot = try await worker.snapshot(dayStart: dayStart, includeRouteGeometry: true)
        XCTAssertTrue(TimelineRouteMatchRequestBuilder.requests(from: matchedSnapshot.moves).isEmpty)
    }
}
