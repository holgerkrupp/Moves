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
        let windows = await service.reconstruct(samples: samples, visits: [fixture.origin], motionClassifier: SampleWalkingClassifier())
        let provisional = try fixture.repository.reconcileJourney(
            windows: windows, onDayWithKey: DayTimeline.makeDayKey(for: fixture.start), replacingExisting: false
        )
        XCTAssertEqual(provisional.count, 1)
        let moveID = try XCTUnwrap(provisional.first?.id)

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
        XCTAssertEqual(moves.first?.id, moveID)
        XCTAssertNotEqual(moves.first?.endPlace?.id, fixture.origin.id)
        XCTAssertEqual(moves.first?.samples.count, 3)
    }

    func testRecoversSampleOnlyDayWithoutVisitsAndIsIdempotent() throws {
        let fixture = try makeFixture()
        fixture.context.delete(fixture.origin)
        try fixture.context.save()
        let start = Calendar.current.startOfDay(for: fixture.start)
        let samples = try fixture.repository.appendSamples(from: [
            location(latitude: 53.48027, longitude: 9.68775, timestamp: start.addingTimeInterval(37 * 60)),
            location(latitude: 53.47657, longitude: 9.70001, timestamp: start.addingTimeInterval(9 * 3600)),
            location(latitude: 53.47827, longitude: 9.69303, timestamp: start.addingTimeInterval(10 * 3600)),
            location(latitude: 53.48031, longitude: 9.68776, timestamp: start.addingTimeInterval(14 * 3600)),
        ], source: .authorizationGrant)
        let key = DayTimeline.makeDayKey(for: start)
        XCTAssertEqual(try fixture.repository.recoverRouteFromLocationFixes(onDayWithKey: key), 1)
        XCTAssertEqual(try fixture.repository.recoverRouteFromLocationFixes(onDayWithKey: key), 0)
        let move = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<MoveSegment>()).first)
        XCTAssertEqual(move.samples.count, 4)
        XCTAssertEqual(MoveRouteGeometry.rawCoordinates(for: move).count, 4)
        XCTAssertEqual(move.transportMode, .unknown)
        XCTAssertNil(move.startPlace)
        XCTAssertNil(move.endPlace)
        XCTAssertGreaterThan(move.distanceMeters, 1_000)
        XCTAssertTrue(samples.allSatisfy { $0.moveSegment?.id == move.id })
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<VisitPlace>()), 0)
    }

    /// Flying west makes a date longer than the 24 hours after the midnight
    /// where it began. Those fixes must still be reconstructed.
    func testEvidenceCoversFixesOwnedByADayLongerThanTwentyFourHours() throws {
        let fixture = try makeFixture()
        let samples = try fixture.repository.appendSamples(from: [
            location(latitude: 48.35, longitude: 11.80, timestamp: fixture.start.addingTimeInterval(3600)),
            location(latitude: 32.73, longitude: -117.19, timestamp: fixture.start.addingTimeInterval(30 * 3600)),
        ], source: .significantChange)
        let day = try XCTUnwrap(fixture.origin.dayTimeline)
        samples.forEach { $0.dayTimeline = day }
        try fixture.context.save()

        let evidence = try fixture.repository.journeyEvidence(onDayWithKey: day.dayKey)

        XCTAssertEqual(evidence.samples.map(\.timestamp), samples.map(\.timestamp))
    }

    func testRecoveryGrowsWithNewFixesButPreservesManualEdits() throws {
        let fixture = try makeFixture()
        let start = Calendar.current.startOfDay(for: fixture.start)
        let key = DayTimeline.makeDayKey(for: start)
        _ = try fixture.repository.appendSamples(from: [
            location(latitude: 53.48, longitude: 9.68, timestamp: start.addingTimeInterval(3600)),
            location(latitude: 53.47, longitude: 9.70, timestamp: start.addingTimeInterval(7200)),
        ], source: .significantChange)
        XCTAssertEqual(try fixture.repository.recoverRouteFromLocationFixes(onDayWithKey: key), 1)
        let move = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<MoveSegment>()).first)
        _ = try fixture.repository.appendSamples(from: [
            location(latitude: 53.48, longitude: 9.68, timestamp: start.addingTimeInterval(10800)),
        ], source: .significantChange)
        XCTAssertEqual(try fixture.repository.recoverRouteFromLocationFixes(onDayWithKey: key), 1)
        XCTAssertEqual(move.samples.count, 3)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
        move.setTransportMode(.walking, provenance: .manual)
        try fixture.context.save()
        _ = try fixture.repository.appendSamples(from: [
            location(latitude: 53.46, longitude: 9.71, timestamp: start.addingTimeInterval(14400)),
        ], source: .significantChange)
        XCTAssertEqual(try fixture.repository.recoverRouteFromLocationFixes(onDayWithKey: key), 0)
        XCTAssertEqual(move.samples.count, 3)
        XCTAssertEqual(move.transportMode, .walking)
    }

    func testRecoveryNeverJoinsDifferentDevices() throws {
        let fixture = try makeFixture()
        let start = Calendar.current.startOfDay(for: fixture.start)
        let samples = try fixture.repository.appendSamples(from: [
            location(latitude: 53.48, longitude: 9.68, timestamp: start.addingTimeInterval(3600)),
            location(latitude: 53.47, longitude: 9.70, timestamp: start.addingTimeInterval(7200)),
        ], source: .significantChange)
        samples[0].deviceIdentifier = "phone-a"
        samples[1].deviceIdentifier = "phone-b"
        try fixture.context.save()
        XCTAssertEqual(try fixture.repository.recoverRouteFromLocationFixes(
            onDayWithKey: DayTimeline.makeDayKey(for: start)), 0)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
    }

    func testRecoveryRejectsStationaryFixes() throws {
        let fixture = try makeFixture()
        let start = Calendar.current.startOfDay(for: fixture.start)
        _ = try fixture.repository.appendSamples(from: [
            location(latitude: 53.48027, longitude: 9.68775, timestamp: start.addingTimeInterval(3600)),
            location(latitude: 53.48031, longitude: 9.68776, timestamp: start.addingTimeInterval(7200)),
        ], source: .significantChange)
        XCTAssertEqual(try fixture.repository.recoverRouteFromLocationFixes(
            onDayWithKey: DayTimeline.makeDayKey(for: start)), 0)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
    }

    func testRawFixExportIncludesUnassignedFixesAndExcludesGeometry() throws {
        let fixture = try makeFixture()
        let start = Calendar.current.startOfDay(for: fixture.start)
        let retained = try fixture.repository.appendSamples(from: [
            location(latitude: 53.480271234567, longitude: 9.687751234567,
                     timestamp: start.addingTimeInterval(3600.123456)),
        ], source: .authorizationGrant)
        let second = try fixture.repository.appendSamples(from: [
            location(latitude: 53.47657, longitude: 9.70001, timestamp: start.addingTimeInterval(7200)),
        ], source: .significantChange)
        _ = try fixture.repository.appendSamples(from: [
            location(latitude: 12.345, longitude: 67.89, timestamp: start.addingTimeInterval(10800)),
        ], source: .fileRouteImport)
        _ = try fixture.repository.appendSamples(from: [
            location(latitude: 23.456, longitude: 78.90, timestamp: start.addingTimeInterval(14400)),
        ], source: .healthWorkoutRoute)
        retained[0].deviceIdentifier = "phone,\"one\""
        retained[0].horizontalAccuracy = -1
        retained[0].speed = -1
        try fixture.context.save()
        let day = try XCTUnwrap(retained[0].dayTimeline)
        let csv = try XCTUnwrap(RawLocationFixExporter.csvData(days: [day]))
        let text = try XCTUnwrap(String(data: csv, encoding: .utf8))
        let lines = text.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(lines.count, 3, "Only the two retained OS fixes should be exported")
        XCTAssertTrue(lines[1].contains(String(retained[0].latitude)), "Do not round stored coordinates")
        XCTAssertTrue(lines[1].contains(String(retained[0].timestamp.timeIntervalSince1970)))
        XCTAssertTrue(lines[1].contains("\"phone,\"\"one\"\"\""), "Escape CSV metadata")
        XCTAssertTrue(lines[1].contains("\"-1.0\""), "Preserve unavailable measurements")
        XCTAssertTrue(lines[2].contains(String(second[0].latitude)))
        XCTAssertFalse(text.contains("fileRouteImport"))
        XCTAssertFalse(text.contains("healthWorkoutRoute"))
        XCTAssertNil(retained[0].moveSegment)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        XCTAssertEqual(RawLocationFixExporter.csvData(samples: retained + retained),
                       RawLocationFixExporter.csvData(samples: retained))
    }

    func testRawExportInterleavesMotionRecordsChronologically() throws {
        let csv = Data("header\r\n\"2026-01-01T10:00:00.000Z\",\"a\"\r\n\"2026-01-01T12:00:00.000Z\",\"b\"\r\n".utf8)
        let merged = RawLocationFixExporter.merging([
            .init(startDate: try Date("2026-01-01T11:00:00Z", strategy: .iso8601),
                  activities: ["stationary", "automotive"], confidence: "high")
        ], into: csv, deviceIdentifier: "phone")
        let lines = try XCTUnwrap(String(data: merged, encoding: .utf8)).components(separatedBy: "\r\n")
        XCTAssertEqual(lines.first, "header")
        XCTAssertTrue(lines[2].contains("\"motion\",\"stationary|automotive\",\"high\""))
        XCTAssertTrue(lines[3].contains("\"b\""))
        XCTAssertEqual(RawLocationFixExporter.merging([], into: csv, deviceIdentifier: "phone"), csv)
    }

    func testRawFixExportReturnsNoFileWhenThereAreNoOSFixes() throws {
        let fixture = try makeFixture()
        let imported = try fixture.repository.appendSamples(from: [
            location(latitude: 53.48, longitude: 9.68, timestamp: fixture.start),
        ], source: .fileRouteImport)
        XCTAssertNil(RawLocationFixExporter.csvData(samples: imported))
        XCTAssertNil(RawLocationFixExporter.csvData(samples: []))
    }

    func testMultimodalJourneySegmentsStaysAndEachTransportLeg() async {
        let samples = MultimodalJourneyFixture.locations().enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "multimodal-\($0.offset)", deviceIdentifier: "journey-test")
        }
        let windows = await LocationSampleReconciliation().reconstruct(
            samples: samples, visits: [], motionClassifier: FixtureJourneyClassifier(), allowsRouteCorroboration: false
        )
        let movements = windows.filter { $0.kind == .movement }
        XCTAssertEqual(movements.map(\.transportMode), [.automotive, .train, .walking, .walking, .train, .automotive])
        XCTAssertEqual(windows.filter { $0.kind == .stationary }.count, 4)
        XCTAssertTrue(movements.allSatisfy { $0.endDate > $0.startDate })
        XCTAssertFalse(movements.contains { $0.startDate == samples.first?.timestamp && $0.endDate == samples.last?.timestamp })
        let movingTime = movements.reduce(0) { $0 + $1.endDate.timeIntervalSince($1.startDate) }
        XCTAssertEqual(movingTime, 86 * 60, accuracy: 1)
        XCTAssertEqual(samples.count, MultimodalJourneyFixture.locations().count)
        XCTAssertTrue(samples.allSatisfy { $0.moveSegment == nil })
    }

    func testSpeedAloneNeverMakesALegATrain() async {
        let samples = MultimodalJourneyFixture.locations().enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "historic-\($0.offset)", deviceIdentifier: "journey-test")
        }
        let windows = await LocationSampleReconciliation().reconstruct(
            samples: samples, visits: [], motionClassifier: FixtureJourneyClassifier(), allowsRouteCorroboration: false
        )
        let motorized = windows.filter { $0.transportMode == .automotive || $0.transportMode == .train }
        XCTAssertEqual(motorized.map(\.transportMode), [.automotive, .train, .train, .automotive])
        XCTAssertTrue(motorized.allSatisfy { $0.confidence == .weak }, "Offline drives remain provisional")
        let trainLocations = MultimodalJourneyFixture.locations()[3...5].map {
            CLLocation(coordinate: $0.coordinate, altitude: $0.altitude, horizontalAccuracy: $0.horizontalAccuracy,
                       verticalAccuracy: $0.verticalAccuracy, course: -1, speed: 20, timestamp: $0.timestamp)
        }
        XCTAssertEqual(CoreMotionTransportClassifier.refinedLongDistanceCandidate(
            for: .automotive, fallback: .automotive, locations: trainLocations), .automotive)
        XCTAssertEqual(CoreMotionTransportClassifier.refinedLongDistanceCandidate(
            for: .automotive, fallback: .automotive, locations: Array(MultimodalJourneyFixture.locations()[0...2])), .automotive)
    }

    func testMultimodalSegmentationIsIndependentOfSixHourAndMidnightBoundaries() {
        let start = Calendar.current.startOfDay(for: MultimodalJourneyFixture.start).addingTimeInterval(23 * 3600)
        let locations = MultimodalJourneyFixture.locations(start: start)
        let samples = locations.enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "midnight-\($0.offset)", deviceIdentifier: "journey-test")
        }
        let windows = JourneyEvidenceSegmentation.windows(
            samples: samples.map(TimelineSampleSnapshot.init), motion: MultimodalJourneyFixture.motion(start: start)
        )
        XCTAssertEqual(windows.filter { $0.kind == .movement }.count, 6)
        XCTAssertNotEqual(DayTimeline.makeDayKey(for: locations[0].timestamp), DayTimeline.makeDayKey(for: locations.last!.timestamp))
        let late = LocationSample(location: location(latitude: 53.5, longitude: 9.8,
            timestamp: start.addingTimeInterval(9 * 3600)), source: .significantChange,
            dedupeKey: "late", deviceIdentifier: "journey-test")
        let extended = JourneyEvidenceSegmentation.windows(samples: (samples + [late]).map(TimelineSampleSnapshot.init))
        XCTAssertEqual(extended.first?.startDate, start)
        XCTAssertEqual(extended.last?.endDate, late.timestamp)
        XCTAssertEqual(extended.last?.kind, .unobserved, "Do not call an unobserved long span travel or a stay")
    }

    func testCoarseObservationsRemainWeakAndDoNotInventStaysOrModes() async {
        let start = MultimodalJourneyFixture.start
        let coarse = [
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 53.5, longitude: 9.8), altitude: 0,
                       horizontalAccuracy: 900, verticalAccuracy: -1, timestamp: start),
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 53.6, longitude: 10.0), altitude: 0,
                       horizontalAccuracy: 1_200, verticalAccuracy: -1, timestamp: start.addingTimeInterval(2 * 3600))
        ].enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "coarse-\($0.offset)", deviceIdentifier: "journey-test")
        }
        let windows = await LocationSampleReconciliation().reconstruct(samples: coarse, visits: [], motionClassifier: SampleWalkingClassifier())
        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows.first?.samples.count, 2)
        XCTAssertEqual(windows.first?.kind, .unobserved)
        XCTAssertEqual(windows.first?.transportMode, .unknown)
        XCTAssertEqual(windows.first?.confidence, .weak)
    }

    func testPriorInferredStayIsNotReusedAsItsOwnEvidence() async {
        let start = MultimodalJourneyFixture.start
        let samples = [
            location(latitude: 52.52, longitude: 13.405, timestamp: start),
            location(latitude: 52.54, longitude: 13.405, timestamp: start.addingTimeInterval(15 * 60)),
            location(latitude: 52.55, longitude: 13.405, timestamp: start.addingTimeInterval(35 * 60)),
        ].enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "refine-\($0.offset)", deviceIdentifier: "journey-test")
        }
        let inferred = VisitPlace(arrivalDate: start, departureDate: start.addingTimeInterval(35 * 60),
                                  latitude: 52.52, longitude: 13.405, horizontalAccuracy: 20)
        inferred.deviceIdentifier = "journey-test"
        inferred.provenance = .inferredLocationSamples
        let windows = await LocationSampleReconciliation().reconstruct(samples: samples, visits: [inferred], motionClassifier: SampleWalkingClassifier())
        XCTAssertEqual(windows.filter { $0.kind == .movement }.count, 1)
        XCTAssertFalse(windows.contains { $0.kind == .stationary })
        XCTAssertEqual(inferred.departureDate, start.addingTimeInterval(35 * 60))
    }

    func testOneWayAndPedestrianLoopDoNotRequireVisitAnchors() async {
        let start = MultimodalJourneyFixture.start
        let samples = [
            location(latitude: 52.52, longitude: 13.405, timestamp: start),
            location(latitude: 52.54, longitude: 13.405, timestamp: start.addingTimeInterval(15 * 60)),
            location(latitude: 52.55, longitude: 13.405, timestamp: start.addingTimeInterval(35 * 60)),
            location(latitude: 52.5205, longitude: 13.4052, timestamp: start.addingTimeInterval(70 * 60)),
        ].enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "pedestrian-\($0.offset)", deviceIdentifier: "journey-test")
        }
        let oneWay = await LocationSampleReconciliation().reconstruct(samples: Array(samples.prefix(2)), visits: [], motionClassifier: SampleWalkingClassifier())
        XCTAssertEqual(oneWay.count, 1)
        XCTAssertEqual(oneWay.first?.transportMode, .walking)
        let loop = await LocationSampleReconciliation().reconstruct(samples: samples, visits: [], motionClassifier: SampleWalkingClassifier())
        XCTAssertEqual(loop.filter { $0.kind == .movement }.count, 1)
        XCTAssertEqual(loop.first?.samples.count, 4)
        XCTAssertEqual(loop.first?.transportMode, .walking)
    }

    func testDenseDayBeyondFormerSampleLimitRetainsStopsAndAllOriginalEvidence() {
        let start = MultimodalJourneyFixture.start
        let journey = MultimodalJourneyFixture.locations(start: start.addingTimeInterval(5 * 60))
        let first = journey[0]
        let last = journey[journey.count - 1]
        let homeBefore = CLLocation(coordinate: first.coordinate, altitude: first.altitude,
                                    horizontalAccuracy: 20, verticalAccuracy: 5, timestamp: start)
        let homeAfter = CLLocation(coordinate: last.coordinate, altitude: last.altitude,
                                   horizontalAccuracy: 20, verticalAccuracy: 5,
                                   timestamp: last.timestamp.addingTimeInterval(10 * 60))
        let evidence = densifiedJourneySnapshots(anchors: [homeBefore] + journey + [homeAfter])
        let original = evidence
        var motion = MultimodalJourneyFixture.motion(start: start.addingTimeInterval(5 * 60))
        motion.insert(MotionActivityInterval(startDate: start, endDate: first.timestamp,
                                             mode: .stationary, confidence: 3), at: 0)
        motion.append(MotionActivityInterval(startDate: last.timestamp, endDate: homeAfter.timestamp,
                                             mode: .stationary, confidence: 3))

        XCTAssertGreaterThan(evidence.count, 5_000)
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence, motion: motion)
        XCTAssertFalse(windows.isEmpty, "A dense day must not be rejected or silently truncated")
        XCTAssertEqual(windows.first?.startDate, homeBefore.timestamp)
        XCTAssertEqual(windows.last?.endDate, homeAfter.timestamp)
        XCTAssertEqual(windows.first?.kind, .stationary)
        XCTAssertEqual(windows.last?.kind, .stationary)
        XCTAssertGreaterThanOrEqual(windows.filter { $0.kind == .stationary && $0.confidence == .supported }.count, 6)
        XCTAssertTrue(windows.contains { $0.kind == .movement && $0.transportMode == .train })
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)), Set(evidence.map(\.id)),
                       "Every original fix, including both day boundaries, must survive segmentation")
        XCTAssertEqual(evidence, original, "Segmentation must preserve timestamps, coordinates, source and device")
    }

    func testDenseOneWayBeyondFormerSampleLimitDoesNotRequireReturnHome() {
        let start = MultimodalJourneyFixture.start
        // Reuse the outbound car/station/rail/destination portion of the shared
        // fixture at a slower observation timeline; no return journey is added.
        let anchors = MultimodalJourneyFixture.locations().prefix(8).map { fix in
            CLLocation(coordinate: fix.coordinate, altitude: fix.altitude, horizontalAccuracy: 20,
                       verticalAccuracy: 5, course: -1, speed: -1,
                       timestamp: start.addingTimeInterval(fix.timestamp.timeIntervalSince(start) * 2))
        }
        let evidence = densifiedJourneySnapshots(anchors: Array(anchors))
        let original = evidence
        let motion = MultimodalJourneyFixture.motion().filter { $0.startDate < start.addingTimeInterval(57 * 60) }.map {
            MotionActivityInterval(startDate: start.addingTimeInterval($0.startDate.timeIntervalSince(start) * 2),
                                   endDate: start.addingTimeInterval($0.endDate.timeIntervalSince(start) * 2),
                                   mode: $0.mode, confidence: $0.confidence)
        }
        XCTAssertGreaterThan(evidence.count, 5_000)
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence, motion: motion)
        XCTAssertEqual(windows.first?.startDate, anchors.first?.timestamp)
        XCTAssertEqual(windows.last?.endDate, anchors.last?.timestamp)
        XCTAssertEqual(windows.last?.kind, .stationary)
        XCTAssertGreaterThanOrEqual(windows.filter { $0.kind == .movement }.count, 2)
        XCTAssertTrue(windows.contains { $0.kind == .movement && $0.transportMode == .train })
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)), Set(evidence.map(\.id)))
        XCTAssertEqual(evidence, original)
    }

    /// Synthetic test fixes at one-second intervals with sub-accuracy jitter.
    /// This never participates in
    /// production recording/export; it stresses day replay above the old cap.
    private func densifiedJourneySnapshots(anchors: [CLLocation]) -> [TimelineSampleSnapshot] {
        var result: [TimelineSampleSnapshot] = []
        func append(latitude: Double, longitude: Double, timestamp: Date) {
            result.append(TimelineSampleSnapshot(
                dedupeKey: "dense-\(result.count)", deviceIdentifier: "dense-journey-test", timestamp: timestamp,
                latitude: latitude + (result.count.isMultiple(of: 3) ? 0.000001 : 0),
                longitude: longitude, altitude: 10, horizontalAccuracy: 20, speed: -1,
                sourceRawValue: result.count.isMultiple(of: 2)
                    ? LocationSampleSource.significantChange.rawValue : LocationSampleSource.authorizationGrant.rawValue,
                moveID: nil
            ))
        }
        for (first, last) in zip(anchors, anchors.dropFirst()) {
            let duration = last.timestamp.timeIntervalSince(first.timestamp)
            guard duration > 0 else { continue }
            let steps = Int(ceil(duration))
            for offset in 0..<steps {
                let fraction = Double(offset) / Double(steps)
                append(latitude: first.coordinate.latitude + (last.coordinate.latitude - first.coordinate.latitude) * fraction,
                       longitude: first.coordinate.longitude + (last.coordinate.longitude - first.coordinate.longitude) * fraction,
                       timestamp: first.timestamp.addingTimeInterval(duration * fraction))
            }
        }
        if let last = anchors.last {
            append(latitude: last.coordinate.latitude, longitude: last.coordinate.longitude, timestamp: last.timestamp)
        }
        return result
    }

    func testDenseFixesDetectSustainedModeShiftWithoutAStop() {
        let start = MultimodalJourneyFixture.start
        let samples = (0..<600).map { index in
            LocationSample(location: location(latitude: 53.5 + Double(index) * 0.00002,
                longitude: 9.8, timestamp: start.addingTimeInterval(Double(index))),
                source: .significantChange, dedupeKey: "dense-shift-\(index)", deviceIdentifier: "dense-shift")
        }
        let motion = [
            MotionActivityInterval(startDate: start, endDate: start.addingTimeInterval(180), mode: .walking, confidence: 3),
            MotionActivityInterval(startDate: start.addingTimeInterval(180), endDate: start.addingTimeInterval(600), mode: .automotive, confidence: 3)
        ]
        let windows = JourneyEvidenceSegmentation.windows(samples: samples.map(TimelineSampleSnapshot.init), motion: motion)
        XCTAssertEqual(windows.filter { $0.kind == .movement }.map(\.transportMode), [.walking, .automotive])
        XCTAssertEqual(windows.first?.startDate, samples.first?.timestamp)
        XCTAssertEqual(windows.last?.endDate, samples.last?.timestamp)
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.dedupeKey)).count, 600)
    }

    func testUnknownMotionDoesNotOverrideGPSFallbackOrExtendKnownActivity() {
        let start = MultimodalJourneyFixture.start
        let end = start.addingTimeInterval(3600)
        let scores = CoreMotionTransportClassifier.durationWeightedActivityScores([
            (start: start, confidence: 3, mode: .walking),
            (start: start.addingTimeInterval(60), confidence: 3, mode: .unknown)
        ], from: start, to: end)
        XCTAssertNil(scores[.unknown], "Unclassified Core Motion callbacks are missing evidence, not a transport vote")
        XCTAssertEqual(scores[.walking], 180)
        let unknownOnly = CoreMotionTransportClassifier.durationWeightedActivityScores([
            (start: start, confidence: 3, mode: .unknown)
        ], from: start, to: end)
        XCTAssertTrue(unknownOnly.isEmpty, "The classifier must fall back when motion history contains only unknown flags")
        let history = [
            MotionActivityInterval(startDate: start, endDate: start.addingTimeInterval(60), mode: .walking, confidence: 3),
            MotionActivityInterval(startDate: start.addingTimeInterval(60), endDate: end, mode: .unknown, confidence: 3)
        ]
        XCTAssertNil(JourneyEvidenceSegmentation.dominantActivity(from: start, to: end, motion: history))
    }

    func testSparseQualityAlternationKeepsJourneyBranchesAndApproximateStay() throws {
        let evidence = SanitizedSparseJourneyFixture.snapshots()
        let original = evidence
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence)
        let movement = windows.filter { $0.kind == .movement }
        func indices(_ window: ReconstructedJourneyWindow) -> [Int] {
            window.samples.compactMap { Int($0.dedupeKey.replacingOccurrences(of: "sparse-", with: "")) }
        }
        let boundaries = movement.map { [indices($0).first!, indices($0).last!] }
        XCTAssertEqual(boundaries, [[7, 10], [11, 23], [24, 37], [37, 40]],
                       "Waits and coarse-fix alternation must not become cycling averages or tiny Unknown moves")
        XCTAssertFalse(windows.contains { $0.kind == .unknown })
        let longGap = try XCTUnwrap(windows.first { indices($0).first == 23 && indices($0).last == 24 })
        XCTAssertEqual(longGap.kind, .stationary)
        XCTAssertEqual(longGap.confidence, .weak)
        XCTAssertGreaterThan(longGap.endDate.timeIntervalSince(longGap.startDate), 3 * 60 * 60)
        XCTAssertFalse(movement.contains {
            $0.startDate < evidence[24].timestamp && $0.endDate > evidence[23].timestamp
        }, "The unsupported long gap is not continuously observed travel or an exact stay")
        let transfer = windows.first { indices($0).first == 10 && indices($0).last == 11 }
        XCTAssertEqual(transfer?.kind, .stationary)
        XCTAssertEqual(transfer?.confidence, .weak, "A nearby slow-arrival/fast-departure pair brackets a possible transfer")
        XCTAssertEqual(movement.first?.startDate, evidence[7].timestamp,
                       "Do not include preceding quiet time in the first leg's speed or duration")
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)), Set(evidence.map(\.id)))
        XCTAssertEqual(evidence, original)
    }

    func testSparseCoarseConstraintsRemainInEvidenceButNotPreciseRoutes() throws {
        let evidence = SanitizedSparseJourneyFixture.snapshots()
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence)
        let outbound = try XCTUnwrap(windows.first { $0.kind == .movement && $0.startDate == evidence[11].timestamp })
        let returning = try XCTUnwrap(windows.first { $0.kind == .movement && $0.startDate == evidence[24].timestamp })
        XCTAssertEqual(outbound.samples.count, 13)
        XCTAssertEqual(outbound.routeSamples.count, 6)
        XCTAssertEqual(returning.samples.count, 14)
        XCTAssertEqual(returning.routeSamples.count, 9)
        XCTAssertTrue(outbound.routeSamples.allSatisfy { $0.horizontalAccuracy <= 250 })
        XCTAssertTrue(returning.routeSamples.allSatisfy { $0.horizontalAccuracy <= 250 })
        XCTAssertTrue(outbound.samples.contains { $0.horizontalAccuracy > 1_000 })
        XCTAssertTrue(returning.samples.contains { $0.horizontalAccuracy > 1_000 })
    }

    func testSparseSlowArrivalAndFastDepartureBracketOneApproximateDestinationStay() throws {
        let evidence = SanitizedSparseJourneyFixture.snapshots()
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence)
        let stay = try XCTUnwrap(windows.first {
            $0.startDate == evidence[23].timestamp && $0.endDate == evidence[24].timestamp
        })
        XCTAssertEqual(stay.kind, .stationary)
        XCTAssertEqual(stay.confidence, .weak, "Only an approximate area/time bracket is supported")
        XCTAssertEqual(stay.samples.map(\.id), Array(evidence[23...24]).map(\.id))
        let destinationStays = windows.filter {
            $0.kind == .stationary && $0.endDate.timeIntervalSince($0.startDate) > 45 * 60
        }
        XCTAssertEqual(destinationStays.count, 1, "Do not invent separate venue or meal timestamps")
        XCTAssertTrue(windows.contains {
            $0.kind == .movement && $0.startDate == evidence[11].timestamp && $0.endDate == evidence[23].timestamp
        })
        XCTAssertTrue(windows.contains {
            $0.kind == .movement && $0.startDate == evidence[24].timestamp && $0.endDate == evidence[37].timestamp
        })
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)), Set(evidence.map(\.id)))
    }

    /// Issue #206: an overnight stay followed by an early-afternoon errand.
    func testRestingOvernightGapIsNotPartOfTheNextTrip() {
        let evening = MultimodalJourneyFixture.start
        func at(_ hours: Double) -> Date { evening.addingTimeInterval(hours * 3600) }
        let samples = [
            location(latitude: 53.500, longitude: 9.80, timestamp: evening),
            location(latitude: 53.510, longitude: 9.80, timestamp: at(13.1)),
            location(latitude: 53.500, longitude: 9.80, timestamp: at(13.4)),
            location(latitude: 53.500, longitude: 9.80, timestamp: at(15.85)),
        ].enumerated().map {
            TimelineSampleSnapshot(LocationSample(location: $0.element, source: .significantChange,
                dedupeKey: "overnight-\($0.offset)", deviceIdentifier: "journey-test"))
        }
        let motion = [
            MotionActivityInterval(startDate: evening, endDate: at(13), mode: .stationary, confidence: 3),
            MotionActivityInterval(startDate: at(13), endDate: at(13.4), mode: .automotive, confidence: 3),
            MotionActivityInterval(startDate: at(13.4), endDate: at(15.85), mode: .stationary, confidence: 3),
        ]
        let windows = JourneyEvidenceSegmentation.windows(samples: samples, motion: motion)
        XCTAssertEqual(windows.map(\.kind), [.stationary, .movement, .stationary])
        XCTAssertEqual(windows.map(\.startDate), [evening, at(13), at(13.4)])
        XCTAssertEqual(windows.map(\.endDate), [at(13), at(13.4), at(15.85)])
    }

    func testLongGapWithoutObservedDepartureCueRemainsUnobserved() throws {
        let original = SanitizedSparseJourneyFixture.snapshots()
        let evidence = original.enumerated().map { index, sample in
            guard index == 24 else { return sample }
            return TimelineSampleSnapshot(dedupeKey: sample.dedupeKey, deviceIdentifier: sample.deviceIdentifier,
                timestamp: sample.timestamp, latitude: sample.latitude, longitude: sample.longitude,
                altitude: sample.altitude, horizontalAccuracy: sample.horizontalAccuracy,
                speed: 0, sourceRawValue: sample.sourceRawValue, moveID: sample.moveID)
        }
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence)
        let gap = try XCTUnwrap(windows.first {
            $0.startDate == evidence[23].timestamp && $0.endDate == evidence[24].timestamp
        })
        XCTAssertEqual(gap.kind, .unobserved,
                       "Nearby endpoints alone cannot establish continuous travel or a destination stay")
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)), Set(evidence.map(\.id)))
        let arrival = original[23]
        let departure = original[24]
        let identicalDeparture = TimelineSampleSnapshot(
            dedupeKey: departure.dedupeKey, deviceIdentifier: departure.deviceIdentifier,
            timestamp: departure.timestamp, latitude: arrival.latitude, longitude: arrival.longitude,
            altitude: departure.altitude, horizontalAccuracy: departure.horizontalAccuracy,
            speed: departure.speed, sourceRawValue: departure.sourceRawValue, moveID: nil
        )
        let onlyTwoEndpoints = JourneyEvidenceSegmentation.windows(samples: [arrival, identicalDeparture])
        XCTAssertEqual(onlyTwoEndpoints.first?.kind, .unobserved,
                       "Even equal endpoints and a fast departure need independent incoming evidence")
    }

    // MARK: - Transport evidence (#208)

    func testResolverKeepsSparseHighConfidenceCyclingAndExcludesBoundaryAnchors() {
        let start = OutAndBackFixture.start.addingTimeInterval(OutAndBackFixture.departure)
        let fixes = OutAndBackFixture.locations().filter { $0.timestamp >= start }
        // The origin anchor keeps its original capture time before this leg.
        let anchor = evidenceFix(meters: 1_309, speed: 0.30, at: start.addingTimeInterval(-600))
        let decision = TransportEvidenceResolver.resolve(
            motion: OutAndBackFixture.returnMotion(),
            locations: [anchor] + fixes.dropFirst(),
            start: start, end: start.addingTimeInterval(605)
        )

        XCTAssertEqual(decision.mode, .cycling)
        XCTAssertEqual(decision.source, .motion)
        XCTAssertEqual(decision.motionCoverage, 353.0 / 605.0, accuracy: 0.02)
        XCTAssertGreaterThanOrEqual(decision.excludedSpeedCount, 2, "Stale anchor and invalid arrival speed")
    }

    func testResolverKeepsActualWalkingRunningAndSlowCycling() {
        for (mode, speed) in [(TransportMode.walking, 1.3), (.running, 3.0), (.cycling, 1.4)] {
            let decision = resolveEvidence([(mode, 0, 600)], speed: speed, duration: 600)
            XCTAssertEqual(decision.mode, mode)
            XCTAssertEqual(decision.source, .motion)
        }
    }

    func testResolverCorrectsStaleAutomotiveForWellObservedSustainedWalking() {
        let decision = resolveEvidence([(.automotive, 0, 720)], speed: 1.4, duration: 720)

        XCTAssertEqual(decision.mode, .walking)
        XCTAssertEqual(decision.source, .sustainedWalkingCorrection)
    }

    func testResolverDoesNotInventAModeWithoutAnyEvidence() {
        let start = OutAndBackFixture.start
        let decision = TransportEvidenceResolver.resolve(
            motion: [], locations: [], start: start, end: start.addingTimeInterval(600)
        )

        XCTAssertEqual(decision.mode, .unknown)
        XCTAssertEqual(decision.source, .insufficient)
        XCTAssertEqual(decision.motionCoverage, 0)
    }

    func testResolverDoesNotClaimMotionEvidenceWhenHistoryIsAbsentOrExpired() {
        let absent = resolveEvidence([], speed: 1.3, duration: 600)
        let expired = resolveEvidence([(.cycling, -7_200, -6_600)], speed: 1.3, duration: 600)

        for decision in [absent, expired] {
            XCTAssertNotEqual(decision.source, .motion)
            XCTAssertNotEqual(decision.mode, .cycling)
            XCTAssertEqual(decision.motionCoverage, 0)
        }
    }

    func testResolverDoesNotForceAWinnerBeyondConflictingEvidence() {
        let decision = resolveEvidence([(.cycling, 0, 300), (.walking, 300, 600)], speed: 1.5, duration: 600)

        XCTAssertTrue([.cycling, .walking, .unknown].contains(decision.mode))
        XCTAssertNotEqual(decision.source, .sustainedWalkingCorrection)
    }

    func testResolverIsNotFlippedByAnOutlierFix() {
        let start = OutAndBackFixture.start
        for mode in [TransportMode.walking, .cycling] {
            let speed = mode == .walking ? 1.3 : 4.0
            var fixes = (0...10).map {
                evidenceFix(meters: Double($0) * 60 * speed, speed: speed, at: start.addingTimeInterval(Double($0) * 60))
            }
            fixes[5] = evidenceFix(meters: 20_000, speed: 80, at: start.addingTimeInterval(300))
            let decision = TransportEvidenceResolver.resolve(
                motion: [MotionActivityInterval(startDate: start, endDate: start.addingTimeInterval(600),
                                                mode: mode, confidence: 3)],
                locations: fixes, start: start, end: start.addingTimeInterval(600)
            )

            XCTAssertEqual(decision.mode, mode)
        }
    }

    func testReconstructedReturnLegStaysCyclingDespiteWalkingLikeSpeedsAndSteps() async {
        let samples = OutAndBackFixture.locations().enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "out-and-back-\($0.offset)", deviceIdentifier: "fixture-phone")
        }
        let windows = await LocationSampleReconciliation().reconstruct(
            samples: samples, visits: [], motionClassifier: OutAndBackClassifier(), allowsRouteCorroboration: false
        )
        let movements = windows.filter { $0.kind == .movement }

        XCTAssertEqual(movements.map(\.transportMode), [.cycling, .cycling])
        XCTAssertEqual(movements.last?.stepCount, 375)
    }

    func testMotionOnlyWalkKeepsPedometerDistanceThroughMissingHistoryAndPresentation() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let device = DeviceIdentityStore.currentIdentifier
        let dayStart = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_057_000))
        let start = dayStart.addingTimeInterval(12 * 60 * 60)
        let dayKey = DayTimeline.makeDayKey(for: start)
        let end = start.addingTimeInterval(7_200)
        let walkStart = start.addingTimeInterval(1_200)
        let walkEnd = walkStart.addingTimeInterval(300)
        let samples = try repository.appendSamples(from: [
            OutAndBackFixture.location(meters: 0, speed: 0, at: start),
            OutAndBackFixture.location(meters: 8, speed: 0, at: end)
        ], source: .significantChange)
        let service = LocationSampleReconciliation()
        let motion = [
            MotionActivityInterval(startDate: start, endDate: walkStart, mode: .stationary, confidence: 3),
            MotionActivityInterval(startDate: walkStart, endDate: walkEnd, mode: .walking, confidence: 3),
            MotionActivityInterval(startDate: walkEnd, endDate: end, mode: .stationary, confidence: 3)
        ]
        func windows(motion: [MotionActivityInterval], distance: Double?, localDevice: String = DeviceIdentityStore.currentIdentifier) async
            -> [ReconstructedJourneyWindow] {
            await service.reconstruct(
                samples: samples, visits: [], motionClassifier: MotionOnlyRoundTripClassifier(motion: motion, distance: distance),
                allowsRouteCorroboration: false,
                motionArchive: { history, _, _ in
                    MotionEvidence(byDevice: [device: history], localDeviceIdentifier: localDevice)
                }
            )
        }
        let unavailable = await windows(motion: motion, distance: nil)
        let initial = try repository.reconcileJourney(windows: unavailable, onDayWithKey: dayKey, replacingExisting: false)
        let move = try XCTUnwrap(initial.first)
        XCTAssertTrue(move.isMotionOnlyRoundTrip)
        XCTAssertEqual(move.startDate, walkStart)
        XCTAssertEqual(move.endDate, walkEnd)
        XCTAssertEqual(move.stepCount, 500)
        XCTAssertEqual(move.distanceMeters, 0)

        let worker = TimelineDayPresentationWorker(modelContainer: container)
        let withoutDistance = try await worker.snapshot(dayStart: dayStart, dayKey: dayKey)
        let noDistanceEntry = TimelineEntry.move(try XCTUnwrap(withoutDistance.moves.first))
        XCTAssertTrue(noDistanceEntry.isDeletable)
        XCTAssertEqual(noDistanceEntry.tertiaryText,
                       "500 steps   \(String(localized: "From motion data, no GPS route"))")
        XCTAssertFalse(noDistanceEntry.subtitleText.contains(MovesMeasurementFormatter.distance(meters: 0)))

        let remote = await windows(motion: motion, distance: 350, localDevice: "different-device")
        XCTAssertNil(remote.first(where: \.isMotionOnlyRoundTrip)?.pedometerDistanceMeters)
        let measured = await windows(motion: motion, distance: 350)
        let updated = try repository.reconcileJourney(windows: measured, onDayWithKey: dayKey, replacingExisting: false)
        XCTAssertEqual(updated.map(\.id), [move.id], "A distance-only change must be saved")
        XCTAssertEqual(move.distanceMeters, 350)

        let noNewDistance = try repository.reconcileJourney(windows: unavailable, onDayWithKey: dayKey, replacingExisting: false)
        XCTAssertTrue(noNewDistance.isEmpty)
        let expired = await windows(motion: [], distance: nil)
        _ = try repository.reconcileJourney(windows: expired, onDayWithKey: dayKey, replacingExisting: true)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MoveSegment>()).map(\.id), [move.id])
        XCTAssertEqual(move.distanceMeters, 350)
        XCTAssertEqual(move.stepCount, 500)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocationSample>()), 2)
        XCTAssertEqual(samples.map { $0.dayTimeline?.dayKey }, [dayKey, dayKey])
        XCTAssertFalse(move.allowsRouteMatching)
        let route = await RoadRouteMatcher.matchedCoordinates(for: move)
        XCTAssertTrue(route.isEmpty)
        XCTAssertEqual(move.distanceMeters, 350, "Opening the move must not recalculate its distance from GPS")
        XCTAssertNil(TimelineExporter.makePayload(move: move, format: .gpx, fileStem: "motion-only"))
        XCTAssertNil(TimelineExporter.makePayload(move: move, format: .geoJSON, fileStem: "motion-only"))
        XCTAssertNotNil(TimelineExporter.makePayload(move: move, format: .rawFixesCSV, fileStem: "motion-only"))

        // Both resting fixes are at the same spot, so the map marks only the closer one.
        let nearby = NearbyKnownLocations(around: move)
        XCTAssertEqual(nearby.coordinates.count, 1)
        let known = try XCTUnwrap(nearby.before ?? nearby.after)
        XCTAssertTrue(samples.contains { $0.timestamp == known.date && $0.latitude == known.coordinate.latitude })
        // A fix elsewhere is marked too; other devices and imprecise fixes are ignored.
        let later = try repository.appendSamples(from: [
            OutAndBackFixture.location(meters: 400, speed: 0, at: walkEnd.addingTimeInterval(1))
        ], source: .significantChange)
        XCTAssertEqual(NearbyKnownLocations(around: move).after?.date, later.first?.timestamp)
        XCTAssertEqual(NearbyKnownLocations(around: move).coordinates.count, 2)
        later.first?.horizontalAccuracy = 3_000
        XCTAssertEqual(NearbyKnownLocations(around: move).coordinates.count, 1)
        later.first?.horizontalAccuracy = 10
        later.first?.deviceIdentifier = "different-device"
        XCTAssertEqual(NearbyKnownLocations(around: move).coordinates.count, 1)
        later.forEach(context.delete)
        try context.save()

        let presented = try await worker.snapshot(dayStart: dayStart, dayKey: dayKey)
        let stored = try XCTUnwrap(presented.moves.first)
        XCTAssertEqual(presented.moves.count, 1)
        XCTAssertEqual(stored.distanceMeters, 350)
        XCTAssertTrue(stored.isMotionOnly)
        XCTAssertNotEqual(stored.isMotionOnlyEpisode, true)
        XCTAssertTrue(stored.displayedRouteCoordinates.isEmpty)
        XCTAssertTrue(MotionOnlyWalks.candidates(
            from: motion, excluding: [DateInterval(start: stored.startDate, end: stored.endDate)]
        ).isEmpty)
        let prepared = try await TimelineRouteGeometryPreparer.prepare(presented.routeGeometryInputs)
        XCTAssertEqual(prepared.first?.rawCoordinates, [])
    }

    func testRecordedRoundTripKeepsIntermediateGPSCoordinatesAndDistance() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_057_000))
            .addingTimeInterval(12 * 60 * 60)
        let dayKey = DayTimeline.makeDayKey(for: start)
        let samples = try repository.appendSamples(from: [0.0, 75, 150, 75, 0].enumerated().map {
            OutAndBackFixture.location(meters: $0.element, speed: 1.3,
                                       at: start.addingTimeInterval(Double($0.offset) * 60))
        }, source: .routeTracking)
        let motion = [MotionActivityInterval(startDate: start, endDate: start.addingTimeInterval(240),
                                            mode: .walking, confidence: 3)]
        let windows = await LocationSampleReconciliation().reconstruct(
            samples: samples, visits: [], motionClassifier: MotionOnlyRoundTripClassifier(motion: motion, distance: 0),
            allowsRouteCorroboration: false
        )
        let moves = try repository.reconcileJourney(windows: windows, onDayWithKey: dayKey, replacingExisting: false)
        let move = try XCTUnwrap(moves.first)
        XCTAssertEqual(moves.count, 1)
        XCTAssertFalse(move.isMotionOnlyRoundTrip)
        XCTAssertEqual(move.distanceMeters, 300, accuracy: 5)
        XCTAssertEqual(MoveRouteGeometry.rawCoordinates(for: move).count, 5)
        XCTAssertNotNil(TimelineExporter.makePayload(move: move, format: .gpx, fileStem: "recorded-loop"))
    }

    private func resolveEvidence(
        _ intervals: [(TransportMode, TimeInterval, TimeInterval)], speed: Double, duration: TimeInterval
    ) -> TransportEvidenceResolver.Decision {
        let start = OutAndBackFixture.start
        let fixes = stride(from: 0, through: duration, by: 60).map {
            evidenceFix(meters: $0 * speed, speed: speed, at: start.addingTimeInterval($0))
        }
        let motion = intervals.map {
            MotionActivityInterval(startDate: start.addingTimeInterval($0.1), endDate: start.addingTimeInterval($0.2),
                                   mode: $0.0, confidence: 3)
        }
        return TransportEvidenceResolver.resolve(
            motion: motion, locations: fixes, start: start, end: start.addingTimeInterval(duration)
        )
    }

    private func evidenceFix(meters: Double, speed: Double, at timestamp: Date) -> CLLocation {
        OutAndBackFixture.location(meters: meters, speed: speed, at: timestamp)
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

private struct MotionOnlyRoundTripClassifier: MotionClassifier {
    let motion: [MotionActivityInterval]
    let distance: Double?

    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode { .walking }
    func activityIntervals(from start: Date, to end: Date) async -> [MotionActivityInterval] { motion }
    func stepCount(start: Date, end: Date) async -> Int? { 500 }

    func pedometerStats(start: Date, end: Date) async -> (steps: Int?, distanceMeters: Double?) {
        guard motion.contains(where: { $0.mode == .walking && $0.startDate == start && $0.endDate == end })
        else { return (nil, nil) }
        return (500, distance)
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

/// Synthetic bicycle out-and-back with an intermediate dwell. Offsets are
/// relative seconds and metres north of an arbitrary origin; no real data.
enum OutAndBackFixture {
    static let start = Date(timeIntervalSince1970: 1_790_000_000)
    static let arrival: TimeInterval = 600
    static let departure: TimeInterval = 3_180
    static let returnArrival: TimeInterval = 3_785

    static func location(meters: Double, speed: Double, at timestamp: Date) -> CLLocation {
        CLLocation(coordinate: coordinate(meters: meters), altitude: 0, horizontalAccuracy: 10,
                   verticalAccuracy: 5, course: -1, speed: speed, timestamp: timestamp)
    }

    static func coordinate(meters: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 52 + meters / 111_320, longitude: 13)
    }

    static func locations(start: Date = OutAndBackFixture.start) -> [CLLocation] {
        let fixes: [(TimeInterval, Double, Double)] = [
            (0, 0, 0.3), (200, 420, 3.8), (400, 880, 4.1), (arrival, 1_300, -1),
            (departure, 1_309, 0.30), (3_400, 930, 1.71), (3_600, 230, 3.78), (returnArrival, 0, -1)
        ]
        return fixes.map { location(meters: $0.1, speed: $0.2, at: start.addingTimeInterval($0.0)) }
    }

    /// Five high-confidence cycling intervals totalling 353 s; the rest of the
    /// return leg is unclassified, with no walking at all.
    static func returnMotion(start: Date = OutAndBackFixture.start) -> [MotionActivityInterval] {
        let cycling: [(TimeInterval, TimeInterval)] = [(10, 90), (120, 190), (230, 300), (340, 410), (450, 513)]
        var result: [(TimeInterval, TimeInterval, TransportMode)] = []
        var cursor: TimeInterval = 0
        for (lower, upper) in cycling {
            result.append((cursor, lower, .unknown))
            result.append((lower, upper, .cycling))
            cursor = upper
        }
        result.append((cursor, returnArrival - departure, .unknown))
        return result.map {
            MotionActivityInterval(startDate: start.addingTimeInterval(departure + $0.0),
                                   endDate: start.addingTimeInterval(departure + $0.1), mode: $0.2, confidence: 3)
        }
    }

    static func motion(start: Date = OutAndBackFixture.start) -> [MotionActivityInterval] {
        [
            MotionActivityInterval(startDate: start, endDate: start.addingTimeInterval(arrival),
                                   mode: .cycling, confidence: 3),
            MotionActivityInterval(startDate: start.addingTimeInterval(arrival),
                                   endDate: start.addingTimeInterval(departure), mode: .stationary, confidence: 3)
        ] + returnMotion(start: start)
    }
}

/// `classifyTransport` deliberately answers like the sparse-speed heuristic, so
/// only the shared evidence resolver can produce the expected cycling result.
struct OutAndBackClassifier: MotionClassifier {
    var start = OutAndBackFixture.start
    func activityIntervals(from first: Date, to last: Date) async -> [MotionActivityInterval] {
        OutAndBackFixture.motion(start: start).filter { $0.endDate > first && $0.startDate < last }
    }
    func classifyTransport(start first: Date, end last: Date, locations: [CLLocation]) async -> TransportMode {
        .walking
    }
    func stepCount(start first: Date, end last: Date) async -> Int? {
        first >= start.addingTimeInterval(OutAndBackFixture.departure) ? 375 : nil
    }
}

/// One sanitized journey reused by segmentation and repository refinement tests.
enum MultimodalJourneyFixture {
    static let start = Date(timeIntervalSince1970: 1_790_000_000)

    static func locations(start: Date = MultimodalJourneyFixture.start) -> [CLLocation] {
        let fixes: [(Double, Double, Double, Double)] = [
            (0, 53.50, 9.80, 8), (4, 53.505, 9.81, 8), (8, 53.51, 9.82, 0),
            (13, 53.51, 9.82, 20), (25, 53.57, 9.95, 20), (37, 53.63, 10.08, 0),
            (47, 53.63, 10.08, 0), (57, 53.63, 10.08, 1.2),
            (67, 53.635, 10.08, 0), (77, 53.635, 10.08, 1.2), (87, 53.63, 10.08, 20),
            (100, 53.57, 9.95, 20), (113, 53.51, 9.82, 0), (119, 53.51, 9.82, 8),
            (123, 53.505, 9.81, 8), (127, 53.50, 9.80, 0)
        ]
        return fixes.map { minute, latitude, longitude, speed in
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                       altitude: 10, horizontalAccuracy: 20, verticalAccuracy: 5, course: -1,
                       speed: speed, timestamp: start.addingTimeInterval(minute * 60))
        }
    }

    static func motion(start: Date = MultimodalJourneyFixture.start) -> [MotionActivityInterval] {
        let intervals: [(Double, Double, TransportMode)] = [
            (0, 8, .automotive), (8, 13, .stationary), (13, 37, .train), (37, 57, .stationary),
            (57, 67, .walking), (67, 77, .stationary), (77, 87, .walking),
            (87, 113, .train), (113, 119, .stationary), (119, 127, .automotive)
        ]
        return intervals.map { first, last, mode in
            MotionActivityInterval(startDate: start.addingTimeInterval(first * 60),
                                   endDate: start.addingTimeInterval(last * 60), mode: mode, confidence: 3)
        }
    }

    static func windows(samples: [LocationSample]) -> [ReconstructedJourneyWindow] {
        let start = samples.map(\.timestamp).min() ?? Self.start
        return JourneyEvidenceSegmentation.windows(samples: samples.map(TimelineSampleSnapshot.init), motion: motion(start: start))
    }
}

/// Simulates independent, known mode evidence for the synthetic journey. Real
/// Core Motion automotive activity alone does not establish either road or rail.
struct FixtureJourneyClassifier: MotionClassifier {
    var start = MultimodalJourneyFixture.start
    func activityIntervals(from first: Date, to last: Date) async -> [MotionActivityInterval] {
        MultimodalJourneyFixture.motion(start: start)
    }
    func classifyTransport(start first: Date, end last: Date, locations: [CLLocation]) async -> TransportMode {
        JourneyEvidenceSegmentation.dominantActivity(from: first, to: last,
            motion: MultimodalJourneyFixture.motion(start: start))?.mode ?? .unknown
    }
    func stepCount(start: Date, end: Date) async -> Int? { nil }
}

/// Time-relative, transformed synthetic geometry preserving sparse observation
/// quality and velocity structure. Contains no actual locations, absolute
/// observation times, original device identifiers, or venue identities.
enum SanitizedSparseJourneyFixture {
    static let start = Date(timeIntervalSince1970: 1_700_000_000)
    static func snapshots() -> [TimelineSampleSnapshot] {
        let records: [(Double, Double, Double, Double, Double)] = [
            (0, 0, 0, 8, 0.0),
            (6963, 0, 0, 15, 0.0),
            (22609, 1, 2, 18, 0.47),
            (23762, 21, 3, 23, 0.94),
            (29237, 2, 1, 24, 0.08),
            (29626, 27, 36, 19, 0.0),
            (31409, 3, -2, 10, 0.0),
            (32450, -52, -69, 3, 4.72),
            (32478, -142, -196, 2, 6.53),
            (32550, -168, 164, 2, 15.67),
            (32750, 918, -367, 2, 0.52),
            (33708, 1152, -218, 15, 17.03),
            (34068, 4355, 5960, 1257, -1.0),
            (34070, 4429, 6193, 1266, -1.0),
            (34079, 4491, 6390, 1364, -1.0),
            (34368, 5155, 9435, 20, 8.47),
            (34699, 5383, 9903, 18, 14.16),
            (34706, 5473, 10041, 66, 17.55),
            (35135, 9902, 16481, 1310, -1.0),
            (35442, 8867, 18996, 1414, -1.0),
            (35447, 8894, 19288, 1414, -1.0),
            (35742, 4887, 21536, 78, -1.0),
            (36139, 2411, 23367, 1436, -1.0),
            (36439, 1473, 22661, 14, 0.55),
            (49711, 1973, 22687, 29, 16.28),
            (49721, 2085, 22814, 18, 13.84),
            (49732, 2119, 22975, 5, 15.65),
            (50020, 3961, 22772, 1000, -1.0),
            (50321, 7100, 20025, 13, 2.8),
            (50773, 10096, 17910, 1414, -1.0),
            (51179, 8442, 15548, 1414, -1.0),
            (51188, 8002, 15832, 1414, -1.0),
            (51479, 5842, 10650, 26, 18.22),
            (51487, 5735, 10528, 54, 15.65),
            (51779, 5221, 9637, 13, 3.62),
            (52079, 4230, 7706, 10, 0.0),
            (52381, 3154, 4788, 1000, -1.0),
            (52694, 1043, -393, 18, -1.0),
            (53087, 577, -210, 3, 5.08),
            (53114, 444, -130, 5, 3.62),
            (53388, 2, 12, 14, 0.79),
            (58474, -10, 3, 17, 0.0),
            (67189, 4, -1, 14, 0.0),
            (67513, 2, -1, 16, 0.0),
            (71397, 5, 5, 13, 0.0),
            (72912, 14, 12, 12, 0.0),
            (73566, 19, 16, 18, 0.0),
        ]
        return records.enumerated().map { index, record in
            let (seconds, east, north, accuracy, speed) = record
            return TimelineSampleSnapshot(
                dedupeKey: "sparse-\(index)", deviceIdentifier: "synthetic-sparse-day",
                timestamp: start.addingTimeInterval(seconds),
                latitude: 35 + north / 111_320,
                longitude: -100 + east / (111_320 * cos(35 * .pi / 180)),
                altitude: 10, horizontalAccuracy: accuracy, speed: speed,
                sourceRawValue: index.isMultiple(of: 2)
                    ? LocationSampleSource.significantChange.rawValue : LocationSampleSource.authorizationGrant.rawValue,
                moveID: nil
            )
        }
    }
    static func locations() -> [CLLocation] { snapshots().map(JourneyEvidenceSegmentation.location) }
}


final class TransportSpeedPlausibilityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Accurate fixes every 30 s along a meridian, moving at `speed` m/s.
    private func track(speed: Double, count: Int = 21) -> [CLLocation] {
        (0..<count).map { index in
            fix(seconds: Double(index) * 30, meters: Double(index) * 30 * speed, speed: speed)
        }
    }

    private func fix(seconds: Double, meters: Double, speed: Double, accuracy: Double = 15) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: 50 + meters / 111_320, longitude: 10),
                   altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: -1, course: -1,
                   speed: speed, timestamp: start.addingTimeInterval(seconds))
    }

    private func resolve(_ locations: [CLLocation], motion: [(TransportMode, Double, Double)]) -> TransportEvidenceResolver.Decision {
        TransportEvidenceResolver.resolve(
            motion: motion.map {
                MotionActivityInterval(startDate: start.addingTimeInterval($0.1), endDate: start.addingTimeInterval($0.2),
                                       mode: $0.0, confidence: 3)
            },
            locations: locations, start: start, end: start.addingTimeInterval(600))
    }

    func testWalkingLabelAtDrivingSpeedFallsBackToSupportedAutomotive() {
        let decision = resolve(track(speed: 14), motion: [(.walking, 0, 450), (.automotive, 450, 600)])
        XCTAssertEqual(decision.mode, .automotive)
        XCTAssertEqual(decision.source, .speedPlausibility)
    }

    func testRunningLabelWithoutVehicleMotionUsesGPS() {
        let decision = resolve(track(speed: 20), motion: [(.running, 0, 600)])
        XCTAssertEqual(decision.mode, .automotive)
        XCTAssertTrue(decision.exceedsHumanSpeed)
    }

    func testFastWalkingLabelFallsBackToSupportedCycling() {
        let decision = resolve(track(speed: 9), motion: [(.walking, 0, 450), (.cycling, 450, 600)])
        XCTAssertEqual(decision.mode, .cycling)
    }

    func testRealWalkAndRunKeepTheirLabels() {
        XCTAssertEqual(resolve(track(speed: 1.4), motion: [(.walking, 0, 600)]).mode, .walking)
        XCTAssertEqual(resolve(track(speed: 4.5), motion: [(.running, 0, 600)]).mode, .running)
    }

    func testSingleOutlierFixDoesNotOverrideWalking() {
        var locations = track(speed: 1.4)
        locations[10] = fix(seconds: 300, meters: 6_000, speed: 60)
        XCTAssertEqual(resolve(locations, motion: [(.walking, 0, 600)]).mode, .walking)
    }

    func testCoarseFixesAndShortSprintsDoNotOverrideWalking() {
        let coarse = track(speed: 14).map {
            CLLocation(coordinate: $0.coordinate, altitude: 0, horizontalAccuracy: 180,
                       verticalAccuracy: -1, course: -1, speed: -1, timestamp: $0.timestamp)
        }
        XCTAssertFalse(resolve(coarse, motion: [(.walking, 0, 600)]).exceedsHumanSpeed)
        XCTAssertNil(TransportEvidenceResolver.sustainedSpeedBeyondHumanRange(
            track(speed: 9, count: 4), start: start, end: start.addingTimeInterval(600)))
    }

    func testSupportedCyclingIsUntouched() {
        XCTAssertEqual(resolve(track(speed: 9), motion: [(.cycling, 0, 600)]).mode, .cycling)
    }
}

/// A six minute walk to the car followed by a ten minute drive, in one window.
enum AccessWalkFixture {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    static func snapshots(omitting omitted: ClosedRange<Double>? = nil) -> [TimelineSampleSnapshot] {
        let times = stride(from: 0.0, through: 960, by: 60).filter { omitted?.contains($0) != true }
        return times.map { seconds in
            let meters = seconds <= 360 ? seconds * 1.3 : 468 + (seconds - 360) * 14
            return TimelineSampleSnapshot(
                dedupeKey: "access-\(Int(seconds))", deviceIdentifier: "phone",
                timestamp: start.addingTimeInterval(seconds), latitude: 50 + meters / 111_320, longitude: 10,
                altitude: 0, horizontalAccuracy: 15, speed: seconds <= 360 ? 1.3 : 14,
                sourceRawValue: LocationSampleSource.significantChange.rawValue, moveID: nil
            )
        }
    }

    static func motion(_ intervals: [(Double, Double, TransportMode)] = [(0, 360, .walking), (360, 960, .automotive)]) -> [MotionActivityInterval] {
        intervals.map {
            MotionActivityInterval(startDate: start.addingTimeInterval($0.0), endDate: start.addingTimeInterval($0.1),
                                   mode: $0.2, confidence: 3)
        }
    }

    static func window(_ samples: [TimelineSampleSnapshot] = snapshots()) -> ReconstructedJourneyWindow {
        ReconstructedJourneyWindow(kind: .movement, samples: samples, startDate: start,
                                   endDate: start.addingTimeInterval(960), transportMode: .unknown, confidence: .weak)
    }
}

final class AccessEgressSplitTests: XCTestCase {
    private func split(_ window: ReconstructedJourneyWindow,
                       _ motion: [(Double, Double, TransportMode)]) -> [ReconstructedJourneyWindow] {
        JourneyEvidenceSegmentation.splitAtSustainedModeChanges(window, motion: AccessWalkFixture.motion(motion))
    }

    private func split(_ motion: [(Double, Double, TransportMode)]) -> [ReconstructedJourneyWindow] {
        split(AccessWalkFixture.window(), motion)
    }

    func testSustainedWalkBeforeDriveSplitsAtAnObservedFix() {
        let windows = split([(0, 345, .walking), (345, 375, .stationary), (375, 960, .automotive)])
        XCTAssertEqual(windows.map(\.transportMode), [.walking, .automotive])
        let boundary = AccessWalkFixture.start.addingTimeInterval(360)
        XCTAssertEqual(windows.map(\.endDate), [boundary, AccessWalkFixture.window().endDate])
        XCTAssertEqual(windows.last?.startDate, boundary)
        XCTAssertEqual(windows.first?.samples.last?.id, windows.last?.samples.first?.id)
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)), Set(AccessWalkFixture.snapshots().map(\.id)))
    }

    func testPiecesAreStableWhenSplitAgain() {
        let motion: [(Double, Double, TransportMode)] = [(0, 360, .walking), (360, 960, .automotive)]
        for piece in split(motion) {
            XCTAssertEqual(split(piece, motion).count, 1)
        }
    }

    func testNoFixNearTheTransitionKeepsOneWindow() {
        let samples = AccessWalkFixture.snapshots(omitting: 250...500)
        XCTAssertEqual(split(AccessWalkFixture.window(samples), [(0, 360, .walking), (360, 960, .automotive)]).count, 1)
    }

    func testShortWalkDoesNotSplit() {
        XCTAssertEqual(split([(0, 120, .walking), (120, 960, .automotive)]).count, 1)
    }

    func testTrafficLightAndMotionFlickerDoNotSplit() {
        XCTAssertEqual(split([(0, 400, .automotive), (400, 490, .stationary), (490, 535, .walking), (535, 960, .automotive)]).count, 1)
        XCTAssertEqual(split([(0, 960, .automotive)]).count, 1)
    }

    func testWalkingLabelOverFastMovementDoesNotSplit() {
        XCTAssertEqual(split([(0, 660, .walking), (660, 960, .automotive)]).count, 1)
    }
}

@MainActor
final class RailEvidenceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let track = [[CLLocationCoordinate2D(latitude: 49.9, longitude: 8),
                          CLLocationCoordinate2D(latitude: 52.1, longitude: 8)]]

    private func trace(longitude: Double, step: Double = 0.01) -> [CLLocation] {
        (0...20).map { index in
            CLLocation(coordinate: .init(latitude: 50 + Double(index) * step, longitude: longitude),
                       altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1, course: -1,
                       speed: 20, timestamp: start.addingTimeInterval(Double(index) * 60))
        }
    }

    func testOnlyFixesOnTheTracksAreATrain() {
        let network = RailwayTrackEvidence.Network(railway: track)
        XCTAssertTrue(RailwayTrackEvidence.supportsTrain(observed: trace(longitude: 8.0003), network: network))
        XCTAssertFalse(RailwayTrackEvidence.supportsTrain(observed: trace(longitude: 8.01), network: network))
    }

    func testLongTripsAskForSmallAreas() {
        XCTAssertEqual(RailwayTrackEvidence.searchAreas(for: trace(longitude: 8)).count, 1)
        let long = RailwayTrackEvidence.searchAreas(for: trace(longitude: 8, step: 0.1))
        XCTAssertEqual(long.count, 21)
        XCTAssertTrue(long.allSatisfy { $0.north - $0.south < 0.04 })
    }

    func testATraceFollowingTheDrivingRouteIsRoadTravel() async {
        let subject = RoadTraceEvidence(roadRoute: { from, to in [from, to] })
        let onRoad = trace(longitude: 8)
        let follows = await subject.followsRoad(onRoad)
        XCTAssertTrue(follows)
        // Same ends, but the middle runs hundreds of metres beside the road.
        let offRoad = [onRoad[0]] + trace(longitude: 8.01).dropFirst().dropLast() + [onRoad[20]]
        let followsBeside = await subject.followsRoad(offRoad)
        XCTAssertFalse(followsBeside)
    }
}

final class SparseSignificantChangeDayTests: XCTestCase {
    private static let fixes: [(TimeInterval, Double, Double, Double, Double)] = [
        (1796943954.0002658, 53.4802800623804, 9.687731703225355, 23.235891455489888, 0.0),
        (1796978707.0001698, 53.480298266229795, 9.68771415005015, 15.367973322815997, 0.0),
        (1796981044.0004508, 53.48029872348889, 9.687708734027119, 10.540476433547758, 0.0),
        (1796982034.0832791, 53.48093633934703, 9.69533913183796, 3.858516139536642, 11.92838723600667),
        (1796982047.999836, 53.48041781666217, 9.697517211643952, 10.36095160396197, 12.155393475241713),
        (1796982063.9994638, 53.47938667179035, 9.69900582527257, 4.256001786707505, 10.435710331663481),
        (1796982335.081804, 53.47110500928022, 9.715650394147115, 3.515615059586651, 4.610757207833639),
        (1796984707.895675, 53.475359913473824, 9.71204742420664, 39.79140479288833, -1.0),
        (1796984719.47593, 53.47636525336686, 9.710424221875778, 45.73123127518446, -1.0),
        (1796984739.352532, 53.47749845889596, 9.70672151344641, 45.587578169901, -1.0),
        (1796985008.085682, 53.480474038132215, 9.68565363123553, 7.926220280790477, 3.7033484434265005),
        (1796989413.9985876, 53.48030381599927, 9.687710130052128, 13.90889287555648, 0.020640714271288146),
    ]

    static func snapshots() -> [TimelineSampleSnapshot] {
        fixes.enumerated().map { index, fix in
            TimelineSampleSnapshot(
                dedupeKey: "fix-\(index)", deviceIdentifier: "phone",
                timestamp: Date(timeIntervalSince1970: fix.0), latitude: fix.1, longitude: fix.2,
                altitude: 4, horizontalAccuracy: fix.3, speed: fix.4,
                sourceRawValue: LocationSampleSource.significantChange.rawValue, moveID: nil
            )
        }
    }

    private func describe(_ windows: [ReconstructedJourneyWindow]) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = TimeZone(identifier: "Europe/Berlin")
        return windows.map { "\($0.kind) \(formatter.string(from: $0.startDate))-\(formatter.string(from: $0.endDate)) \($0.transportMode.rawValue) \($0.confidence)" }
            .joined(separator: "\n")
    }

    private static let motion: [(TimeInterval, TransportMode)] = [
        (1796940000.0, .stationary),
        (1796945258.1, .unknown),
        (1796945301.9, .stationary),
        (1796960916.6, .unknown),
        (1796960924.3, .stationary),
        (1796961098.2, .unknown),
        (1796961108.4, .stationary),
        (1796961212.0, .unknown),
        (1796961230.6, .stationary),
        (1796961234.7, .unknown),
        (1796961287.8, .stationary),
        (1796961611.7, .unknown),
        (1796961685.9, .stationary),
        (1796961692.9, .unknown),
        (1796961702.8, .stationary),
        (1796961708.6, .unknown),
        (1796961742.1, .stationary),
        (1796961742.8, .unknown),
        (1796961752.4, .stationary),
        (1796961761.3, .unknown),
        (1796961771.9, .stationary),
        (1796961789.8, .unknown),
        (1796961828.5, .stationary),
        (1796961830.7, .unknown),
        (1796961858.5, .stationary),
        (1796961932.7, .unknown),
        (1796961947.8, .stationary),
        (1796961962.8, .unknown),
        (1796961982.3, .stationary),
        (1796962000.8, .unknown),
        (1796962018.4, .stationary),
        (1796962025.5, .unknown),
        (1796962029.0, .stationary),
        (1796962055.8, .unknown),
        (1796962062.5, .stationary),
        (1796962070.5, .unknown),
        (1796962076.0, .stationary),
        (1796962118.8, .unknown),
        (1796962162.3, .stationary),
        (1796962165.5, .unknown),
        (1796962277.8, .stationary),
        (1796962282.9, .unknown),
        (1796962301.1, .stationary),
        (1796962301.7, .unknown),
        (1796962324.1, .stationary),
        (1796962331.5, .unknown),
        (1796962337.9, .stationary),
        (1796962357.7, .unknown),
        (1796962362.5, .stationary),
        (1796962364.4, .unknown),
        (1796962367.9, .stationary),
        (1796962375.9, .unknown),
        (1796962394.8, .stationary),
        (1796962398.6, .unknown),
        (1796962409.2, .stationary),
        (1796962415.6, .unknown),
        (1796962421.0, .stationary),
        (1796962424.9, .unknown),
        (1796962465.5, .stationary),
        (1796962469.3, .unknown),
        (1796962478.3, .stationary),
        (1796962486.6, .unknown),
        (1796962491.4, .stationary),
        (1796962506.1, .unknown),
        (1796962518.2, .stationary),
        (1796962519.2, .unknown),
        (1796962535.2, .stationary),
        (1796962536.1, .unknown),
        (1796962543.2, .stationary),
        (1796962544.1, .unknown),
        (1796962590.2, .stationary),
        (1796962684.5, .unknown),
        (1796962716.2, .stationary),
        (1796962717.1, .unknown),
        (1796962728.6, .stationary),
        (1796962732.2, .unknown),
        (1796962751.0, .stationary),
        (1796962762.9, .unknown),
        (1796962771.2, .stationary),
        (1796962787.2, .unknown),
        (1796962799.3, .stationary),
        (1796962800.6, .unknown),
        (1796962804.1, .stationary),
        (1796962818.5, .unknown),
        (1796962828.4, .stationary),
        (1796962852.1, .unknown),
        (1796962860.4, .stationary),
        (1796962869.3, .unknown),
        (1796962878.9, .stationary),
        (1796963304.2, .unknown),
        (1796963337.7, .stationary),
        (1796963340.0, .unknown),
        (1796963403.3, .stationary),
        (1796963646.0, .unknown),
        (1796963779.7, .stationary),
        (1796963906.6, .unknown),
        (1796963932.2, .stationary),
        (1796964059.1, .unknown),
        (1796964134.2, .stationary),
        (1796964138.4, .unknown),
        (1796964144.2, .stationary),
        (1796964158.5, .unknown),
        (1796964162.7, .stationary),
        (1796964171.7, .unknown),
        (1796964175.8, .stationary),
        (1796964176.1, .unknown),
        (1796964500.4, .stationary),
        (1796964503.6, .unknown),
        (1796964510.3, .stationary),
        (1796964513.9, .unknown),
        (1796964526.0, .stationary),
        (1796964527.9, .unknown),
        (1796964538.5, .stationary),
        (1796964545.8, .unknown),
        (1796964566.6, .stationary),
        (1796964571.8, .unknown),
        (1796964586.1, .stationary),
        (1796964586.5, .unknown),
        (1796964619.4, .stationary),
        (1796964621.6, .unknown),
        (1796964645.0, .stationary),
        (1796964651.4, .unknown),
        (1796964654.9, .stationary),
        (1796964663.2, .unknown),
        (1796964676.6, .stationary),
        (1796964681.1, .unknown),
        (1796964684.6, .stationary),
        (1796964695.8, .unknown),
        (1796964744.4, .stationary),
        (1796964746.4, .unknown),
        (1796964801.7, .stationary),
        (1796964807.8, .unknown),
        (1796964892.8, .stationary),
        (1796964893.5, .unknown),
        (1796964897.6, .stationary),
        (1796964898.3, .unknown),
        (1796965033.5, .stationary),
        (1796965035.5, .unknown),
        (1796965124.1, .stationary),
        (1796965127.9, .unknown),
        (1796965267.3, .stationary),
        (1796965279.5, .unknown),
        (1796965301.6, .stationary),
        (1796965333.5, .unknown),
        (1796965406.8, .stationary),
        (1796965426.3, .unknown),
        (1796965434.0, .stationary),
        (1796965435.6, .unknown),
        (1796965471.7, .stationary),
        (1796965523.8, .unknown),
        (1796965541.7, .stationary),
        (1796965571.8, .unknown),
        (1796965585.6, .stationary),
        (1796965609.2, .unknown),
        (1796965686.3, .stationary),
        (1796965760.8, .unknown),
        (1796965843.9, .stationary),
        (1796965868.5, .unknown),
        (1796965872.7, .stationary),
        (1796966050.1, .unknown),
        (1796966059.7, .stationary),
        (1796966115.1, .unknown),
        (1796966124.6, .stationary),
        (1796966247.4, .unknown),
        (1796966287.7, .stationary),
        (1796966367.3, .unknown),
        (1796966377.2, .stationary),
        (1796966598.1, .unknown),
        (1796966744.9, .stationary),
        (1796966760.5, .unknown),
        (1796967026.3, .stationary),
        (1796967029.5, .unknown),
        (1796967075.8, .stationary),
        (1796967077.1, .unknown),
        (1796967085.7, .stationary),
        (1796967086.7, .unknown),
        (1796967150.7, .stationary),
        (1796967157.4, .unknown),
        (1796967166.7, .stationary),
        (1796967167.0, .unknown),
        (1796967182.3, .stationary),
        (1796967240.2, .unknown),
        (1796967270.3, .stationary),
        (1796967472.6, .unknown),
        (1796967541.4, .stationary),
        (1796967565.1, .unknown),
        (1796967591.9, .stationary),
        (1796967646.0, .unknown),
        (1796967658.1, .stationary),
        (1796967677.3, .unknown),
        (1796967781.5, .cycling),
        (1796967807.1, .unknown),
        (1796967845.5, .stationary),
        (1796967846.8, .unknown),
        (1796967865.0, .stationary),
        (1796967868.5, .unknown),
        (1796967908.8, .stationary),
        (1796967910.1, .unknown),
        (1796967914.2, .stationary),
        (1796967916.8, .unknown),
        (1796967937.6, .cycling),
        (1796967940.1, .unknown),
        (1796968016.9, .stationary),
        (1796968020.1, .unknown),
        (1796968119.8, .stationary),
        (1796968143.2, .unknown),
        (1796968151.2, .stationary),
        (1796968161.4, .unknown),
        (1796968220.2, .stationary),
        (1796968225.7, .unknown),
        (1796968237.8, .stationary),
        (1796968240.1, .unknown),
        (1796968246.1, .stationary),
        (1796968253.5, .unknown),
        (1796968258.0, .stationary),
        (1796968277.5, .unknown),
        (1796968294.7, .stationary),
        (1796968304.6, .unknown),
        (1796968352.3, .stationary),
        (1796968359.3, .unknown),
        (1796968390.0, .stationary),
        (1796968397.1, .unknown),
        (1796968406.7, .stationary),
        (1796968407.0, .unknown),
        (1796968428.7, .stationary),
        (1796968430.3, .unknown),
        (1796968476.7, .stationary),
        (1796968488.5, .unknown),
        (1796968686.5, .stationary),
        (1796968687.8, .unknown),
        (1796968771.9, .stationary),
        (1796968810.6, .unknown),
        (1796968841.0, .stationary),
        (1796968847.7, .unknown),
        (1796968853.4, .stationary),
        (1796968866.6, .unknown),
        (1796968871.7, .stationary),
        (1796968872.9, .unknown),
        (1796968880.9, .stationary),
        (1796968890.2, .unknown),
        (1796968973.0, .stationary),
        (1796968975.9, .unknown),
        (1796968983.3, .stationary),
        (1796969030.3, .unknown),
        (1796969054.9, .stationary),
        (1796969056.2, .unknown),
        (1796969063.5, .stationary),
        (1796969096.5, .unknown),
        (1796969119.2, .stationary),
        (1796969133.6, .unknown),
        (1796969137.1, .stationary),
        (1796969248.3, .unknown),
        (1796969251.9, .stationary),
        (1796969267.9, .unknown),
        (1796969297.0, .stationary),
        (1796969300.5, .unknown),
        (1796969308.1, .stationary),
        (1796969368.6, .unknown),
        (1796969375.3, .stationary),
        (1796969457.5, .unknown),
        (1796969462.9, .stationary),
        (1796969630.8, .unknown),
        (1796969635.2, .stationary),
        (1796970008.0, .unknown),
        (1796970017.6, .stationary),
        (1796970304.3, .unknown),
        (1796970456.2, .stationary),
        (1796970468.0, .unknown),
        (1796970482.4, .stationary),
        (1796970506.0, .unknown),
        (1796970521.7, .stationary),
        (1796970532.6, .unknown),
        (1796970537.4, .stationary),
        (1796971146.0, .unknown),
        (1796971149.9, .stationary),
        (1796971151.5, .unknown),
        (1796971251.9, .stationary),
        (1796971252.8, .unknown),
        (1796971333.7, .stationary),
        (1796971340.4, .unknown),
        (1796971345.2, .stationary),
        (1796971347.8, .unknown),
        (1796971352.9, .stationary),
        (1796971484.0, .unknown),
        (1796971676.1, .stationary),
        (1796971678.4, .unknown),
        (1796971794.7, .cycling),
        (1796971825.4, .unknown),
        (1796971894.5, .cycling),
        (1796971915.0, .unknown),
        (1796971971.2, .walking),
        (1796972027.5, .unknown),
        (1796972144.2, .stationary),
        (1796972149.3, .unknown),
        (1796972172.6, .stationary),
        (1796972173.9, .unknown),
        (1796972237.2, .stationary),
        (1796972241.4, .unknown),
        (1796972260.9, .stationary),
        (1796972266.9, .unknown),
        (1796972276.9, .stationary),
        (1796972279.4, .unknown),
        (1796972288.0, .stationary),
        (1796972306.9, .unknown),
        (1796972312.0, .stationary),
        (1796972312.3, .unknown),
        (1796972315.9, .stationary),
        (1796972326.1, .unknown),
        (1796972340.2, .stationary),
        (1796972343.4, .unknown),
        (1796972347.5, .stationary),
        (1796972350.7, .unknown),
        (1796972354.2, .stationary),
        (1796972365.4, .unknown),
        (1796972373.4, .stationary),
        (1796972389.1, .unknown),
        (1796972396.7, .stationary),
        (1796972408.6, .unknown),
        (1796972464.9, .walking),
        (1796972518.6, .unknown),
        (1796972531.4, .cycling),
        (1796972533.9, .unknown),
        (1796972544.1, .cycling),
        (1796972603.0, .unknown),
        (1796972620.9, .cycling),
        (1796972649.0, .unknown),
        (1796972669.5, .cycling),
        (1796972679.7, .unknown),
        (1796972747.8, .stationary),
        (1796972775.9, .unknown),
        (1796972780.1, .stationary),
        (1796972804.1, .unknown),
        (1796972808.2, .stationary),
        (1796972971.9, .unknown),
        (1796972985.0, .stationary),
        (1796973014.4, .unknown),
        (1796973018.6, .stationary),
        (1796973418.5, .unknown),
        (1796973484.0, .stationary),
        (1796973523.7, .unknown),
        (1796973548.3, .stationary),
        (1796973552.4, .unknown),
        (1796973606.5, .stationary),
        (1796973904.1, .unknown),
        (1796973908.6, .stationary),
        (1796973928.7, .unknown),
        (1796974002.9, .stationary),
        (1796974026.2, .unknown),
        (1796974072.9, .stationary),
        (1796974074.8, .unknown),
        (1796974100.4, .stationary),
        (1796974109.7, .unknown),
        (1796974119.9, .stationary),
        (1796974157.6, .unknown),
        (1796974161.2, .stationary),
        (1796974164.4, .unknown),
        (1796974187.7, .stationary),
        (1796974190.3, .unknown),
        (1796974207.2, .stationary),
        (1796974208.5, .unknown),
        (1796974214.9, .stationary),
        (1796974216.8, .unknown),
        (1796974273.1, .stationary),
        (1796974276.9, .unknown),
        (1796974289.0, .stationary),
        (1796974293.5, .unknown),
        (1796974297.0, .stationary),
        (1796974300.6, .unknown),
        (1796974361.9, .stationary),
        (1796974375.4, .unknown),
        (1796974386.2, .stationary),
        (1796974391.0, .unknown),
        (1796974402.2, .stationary),
        (1796974410.9, .unknown),
        (1796974424.9, .stationary),
        (1796974426.5, .unknown),
        (1796974438.0, .stationary),
        (1796974466.5, .unknown),
        (1796974471.6, .stationary),
        (1796974473.9, .unknown),
        (1796974482.2, .stationary),
        (1796974483.4, .unknown),
        (1796974487.0, .stationary),
        (1796974492.7, .unknown),
        (1796974508.1, .stationary),
        (1796974514.1, .unknown),
        (1796974518.3, .stationary),
        (1796974520.5, .unknown),
        (1796974576.2, .stationary),
        (1796974577.8, .unknown),
        (1796974594.4, .stationary),
        (1796974598.9, .unknown),
        (1796974612.0, .stationary),
        (1796974616.1, .unknown),
        (1796974628.9, .stationary),
        (1796974634.4, .unknown),
        (1796974665.1, .stationary),
        (1796974706.0, .unknown),
        (1796974710.1, .stationary),
        (1796974729.0, .unknown),
        (1796974733.8, .stationary),
        (1796974843.8, .unknown),
        (1796974856.0, .stationary),
        (1796974868.7, .unknown),
        (1796974877.4, .stationary),
        (1796974895.3, .unknown),
        (1796974903.3, .stationary),
        (1796975035.3, .unknown),
        (1796975047.5, .stationary),
        (1796975051.0, .unknown),
        (1796975138.9, .stationary),
        (1796975143.1, .unknown),
        (1796975146.9, .stationary),
        (1796975147.2, .unknown),
        (1796975151.1, .stationary),
        (1796975162.9, .unknown),
        (1796975168.7, .stationary),
        (1796975177.9, .unknown),
        (1796975200.0, .stationary),
        (1796975218.9, .unknown),
        (1796975229.8, .stationary),
        (1796975315.8, .unknown),
        (1796975339.4, .stationary),
        (1796975361.5, .unknown),
        (1796975441.5, .stationary),
        (1796975447.5, .unknown),
        (1796975473.8, .stationary),
        (1796975475.1, .unknown),
        (1796975498.1, .stationary),
        (1796975501.9, .unknown),
        (1796975505.4, .stationary),
        (1796975507.3, .unknown),
        (1796975518.2, .stationary),
        (1796975526.9, .unknown),
        (1796975536.8, .stationary),
        (1796975548.0, .unknown),
        (1796975552.8, .stationary),
        (1796975580.6, .unknown),
        (1796975596.6, .stationary),
        (1796975605.2, .unknown),
        (1796975611.0, .stationary),
        (1796975712.3, .unknown),
        (1796975785.6, .stationary),
        (1796975787.5, .unknown),
        (1796975837.4, .stationary),
        (1796975856.9, .unknown),
        (1796975869.3, .stationary),
        (1796975871.3, .unknown),
        (1796975874.8, .stationary),
        (1796975877.0, .unknown),
        (1796975924.7, .stationary),
        (1796975928.2, .unknown),
        (1796975951.2, .stationary),
        (1796975953.4, .unknown),
        (1796975965.9, .stationary),
        (1796975976.5, .unknown),
        (1796975980.6, .stationary),
        (1796976028.6, .unknown),
        (1796976034.0, .stationary),
        (1796976041.7, .unknown),
        (1796976222.3, .stationary),
        (1796976226.2, .unknown),
        (1796976236.4, .stationary),
        (1796976249.5, .unknown),
        (1796976257.2, .stationary),
        (1796976259.8, .unknown),
        (1796976270.6, .stationary),
        (1796976271.6, .unknown),
        (1796976329.1, .stationary),
        (1796976330.7, .unknown),
        (1796976381.3, .stationary),
        (1796976395.0, .unknown),
        (1796976418.7, .stationary),
        (1796976419.3, .unknown),
        (1796976444.6, .stationary),
        (1796976453.5, .unknown),
        (1796976459.0, .stationary),
        (1796976460.2, .unknown),
        (1796976488.1, .stationary),
        (1796976489.7, .unknown),
        (1796976495.4, .stationary),
        (1796976497.7, .unknown),
        (1796976540.5, .stationary),
        (1796976542.8, .unknown),
        (1796976556.8, .stationary),
        (1796976558.4, .unknown),
        (1796976575.0, .stationary),
        (1796976576.3, .unknown),
        (1796976580.8, .stationary),
        (1796976590.4, .unknown),
        (1796976594.6, .stationary),
        (1796976607.7, .unknown),
        (1796976612.5, .stationary),
        (1796976614.1, .unknown),
        (1796976618.2, .stationary),
        (1796976654.3, .unknown),
        (1796976709.3, .stationary),
        (1796976711.3, .unknown),
        (1796976878.2, .stationary),
        (1796976879.2, .unknown),
        (1796976892.6, .stationary),
        (1796976933.5, .unknown),
        (1796976939.3, .stationary),
        (1796976983.1, .unknown),
        (1796976990.8, .stationary),
        (1796977033.9, .unknown),
        (1796977037.5, .stationary),
        (1796977073.3, .unknown),
        (1796977094.4, .stationary),
        (1796977099.5, .unknown),
        (1796977124.8, .stationary),
        (1796977129.9, .unknown),
        (1796977147.5, .stationary),
        (1796977185.2, .unknown),
        (1796977332.0, .stationary),
        (1796977338.4, .unknown),
        (1796977356.3, .stationary),
        (1796977434.4, .unknown),
        (1796977455.5, .cycling),
        (1796977466.7, .unknown),
        (1796977468.3, .cycling),
        (1796977473.4, .unknown),
        (1796977480.8, .stationary),
        (1796977481.1, .unknown),
        (1796977495.2, .stationary),
        (1796977539.9, .unknown),
        (1796977721.9, .stationary),
        (1796978321.2, .unknown),
        (1796978362.8, .stationary),
        (1796978363.8, .unknown),
        (1796978403.1, .stationary),
        (1796978651.6, .unknown),
        (1796978684.9, .stationary),
        (1796978694.2, .unknown),
        (1796978698.0, .stationary),
        (1796978714.3, .unknown),
        (1796978743.1, .stationary),
        (1796978746.0, .unknown),
        (1796978781.8, .stationary),
        (1796979875.3, .unknown),
        (1796979882.3, .stationary),
        (1796980160.0, .unknown),
        (1796980171.8, .stationary),
        (1796980373.3, .unknown),
        (1796980377.8, .stationary),
        (1796980498.0, .unknown),
        (1796980501.9, .stationary),
        (1796980710.1, .unknown),
        (1796980718.1, .stationary),
        (1796981026.1, .unknown),
        (1796981029.9, .stationary),
        (1796981090.7, .unknown),
        (1796981188.3, .stationary),
        (1796981190.5, .unknown),
        (1796981203.6, .stationary),
        (1796981225.7, .unknown),
        (1796981244.2, .stationary),
        (1796981256.7, .unknown),
        (1796981260.2, .stationary),
        (1796981271.4, .unknown),
        (1796981277.2, .stationary),
        (1796981344.0, .unknown),
        (1796981350.7, .stationary),
        (1796981392.0, .unknown),
        (1796981399.6, .stationary),
        (1796981443.5, .unknown),
        (1796981774.4, .stationary),
        (1796981777.3, .unknown),
        (1796981884.4, .automotive),
        (1796982380.6, .unknown),
        (1796982444.5, .walking),
        (1796982500.8, .unknown),
        (1796982516.1, .cycling),
        (1796982524.1, .unknown),
        (1796982578.5, .stationary),
        (1796982579.8, .unknown),
        (1796982584.9, .stationary),
        (1796982586.2, .unknown),
        (1796983644.4, .stationary),
        (1796983647.6, .unknown),
        (1796984360.2, .walking),
        (1796984498.4, .unknown),
        (1796984554.6, .automotive),
        (1796985079.0, .unknown),
        (1796985410.9, .stationary),
        (1796985427.5, .unknown),
        (1796985431.7, .stationary),
        (1796985447.3, .unknown),
        (1796985467.5, .stationary),
        (1796985491.8, .unknown),
        (1796985511.3, .stationary),
        (1796985564.7, .unknown),
        (1796985617.1, .stationary),
        (1796985619.7, .unknown),
        (1796985638.6, .stationary),
        (1796985641.8, .unknown),
        (1796985662.9, .stationary),
        (1796985665.8, .unknown),
        (1796985692.0, .stationary),
        (1796985693.6, .unknown),
        (1796985720.1, .stationary),
        (1796985723.0, .unknown),
        (1796985732.0, .stationary),
        (1796985733.9, .unknown),
        (1796985764.6, .stationary),
        (1796985768.4, .unknown),
        (1796985785.4, .stationary),
        (1796985787.9, .unknown),
        (1796985806.8, .stationary),
        (1796985815.7, .unknown),
        (1796985843.9, .stationary),
        (1796985846.8, .unknown),
        (1796985855.7, .stationary),
        (1796985857.3, .unknown),
        (1796985880.0, .stationary),
        (1796985880.7, .unknown),
        (1796985895.7, .stationary),
        (1796985896.3, .unknown),
        (1796985915.8, .stationary),
        (1796985923.8, .unknown),
        (1796985941.1, .stationary),
        (1796985942.1, .unknown),
        (1796985953.9, .stationary),
        (1796985956.8, .unknown),
        (1796985961.9, .stationary),
        (1796985965.7, .unknown),
        (1796985972.8, .stationary),
        (1796985977.2, .unknown),
        (1796986005.7, .stationary),
        (1796986006.7, .unknown),
        (1796986012.7, .stationary),
        (1796986014.3, .unknown),
        (1796986049.2, .stationary),
        (1796986053.7, .unknown),
        (1796986061.7, .stationary),
        (1796986064.5, .unknown),
        (1796986088.5, .stationary),
        (1796986093.9, .unknown),
        (1796986101.6, .stationary),
        (1796986130.7, .unknown),
        (1796986139.0, .stationary),
        (1796986162.7, .unknown),
        (1796986166.9, .stationary),
        (1796986368.9, .unknown),
        (1796986408.6, .stationary),
        (1796986409.9, .unknown),
        (1796986419.4, .stationary),
        (1796986485.9, .unknown),
        (1796986490.7, .stationary),
        (1796986589.8, .unknown),
        (1796987048.0, .stationary),
        (1796987052.8, .unknown),
        (1796987124.1, .stationary),
        (1796987125.1, .unknown),
        (1796987171.8, .stationary),
        (1796987180.1, .unknown),
        (1796987405.9, .stationary),
        (1796987412.3, .unknown),
        (1796987417.4, .stationary),
        (1796987532.2, .unknown),
        (1796987620.8, .stationary),
        (1796987640.3, .unknown),
        (1796987643.8, .stationary),
        (1796987652.8, .unknown),
        (1796987657.6, .stationary),
        (1796987660.8, .unknown),
        (1796987680.0, .stationary),
        (1796987738.2, .unknown),
        (1796987746.5, .stationary),
        (1796987750.3, .unknown),
        (1796987755.4, .stationary),
        (1796987765.3, .unknown),
        (1796987769.5, .stationary),
        (1796987777.5, .unknown),
        (1796987784.5, .stationary),
        (1796987909.6, .unknown),
        (1796987917.2, .stationary),
        (1796987973.5, .unknown),
        (1796987978.3, .stationary),
        (1796988233.8, .unknown),
        (1796988242.1, .stationary),
        (1796988521.8, .unknown),
        (1796988535.3, .stationary),
        (1796988556.4, .unknown),
        (1796988560.9, .stationary),
        (1796988984.1, .unknown),
        (1796989000.8, .stationary),
        (1796989001.7, .unknown),
        (1796989007.8, .stationary),
        (1796989013.2, .unknown),
        (1796989086.1, .stationary),
        (1796989147.5, .unknown),
        (1796989151.7, .stationary),
        (1796989235.4, .unknown),
        (1796989247.6, .stationary),
        (1796989247.9, .unknown),
        (1796989251.8, .stationary),
        (1796989270.9, .unknown),
        (1796989279.9, .stationary),
        (1796989281.8, .unknown),
        (1796989286.6, .stationary),
        (1796989392.5, .unknown),
        (1796989401.1, .stationary),
        (1796989408.5, .unknown),
        (1796989424.1, .stationary),
        (1796989426.1, .unknown),
        (1796989503.1, .stationary),
        (1796989578.0, .unknown),
        (1796989582.2, .stationary),
        (1796989616.4, .unknown),
        (1796989620.6, .stationary)
    ]

    /// CMMotionActivity transitions as the app turns them into intervals.
    static func motionIntervals() -> [MotionActivityInterval] {
        motion.indices.map { index in
            MotionActivityInterval(
                startDate: Date(timeIntervalSince1970: motion[index].0),
                endDate: Date(timeIntervalSince1970: index + 1 < motion.count ? motion[index + 1].0 : fixes[fixes.count - 1].0),
                mode: motion[index].1, confidence: 3
            )
        }
    }

    private func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        formatter.timeZone = TimeZone(identifier: "Europe/Berlin")
        return formatter.string(from: date)
    }

    func testSparseDayShowsHomeSchoolRunSupermarketAndReturn() {
        let windows = JourneyEvidenceSegmentation.windows(samples: Self.snapshots(), motion: Self.motionIntervals())
        let plan = windows.map { "\($0.kind) \(clock($0.startDate))-\(clock($0.endDate))" }
        XCTAssertEqual(plan, [
            "stationary 00:05-07:49",   // home overnight
            "movement 07:49-08:04",     // kindergarten run, seen only by Core Motion
            "stationary 08:04-10:38",   // home again
            "movement 10:38-10:45",     // drive to the supermarket
            "stationary 10:45-11:22",   // shopping
            "movement 11:22-11:30",     // drive home
            "stationary 11:30-12:43",   // home
        ], describe(windows))
        XCTAssertEqual(windows[1].transportMode, .cycling)
        XCTAssertTrue(windows[1].isMotionOnlyRoundTrip)
        XCTAssertFalse(windows[3].isMotionOnlyRoundTrip)
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)), Set(Self.snapshots().map(\.id)))
    }

    func testSparseDayWithoutMotionStillSeparatesTheSupermarketStop() {
        let windows = JourneyEvidenceSegmentation.windows(samples: Self.snapshots())
        // Without motion an unchanged position hours apart is not proof of a stay.
        XCTAssertEqual(windows.first?.kind, .unobserved)
        XCTAssertTrue(windows.contains { $0.kind == .stationary && clock($0.startDate) == "10:45" && clock($0.endDate) == "11:25" },
                      describe(windows))
        XCTAssertFalse(windows.contains { $0.kind == .movement && $0.startDate < Date(timeIntervalSince1970: Self.fixes[6].0) && $0.endDate > Date(timeIntervalSince1970: Self.fixes[7].0) })
    }

}

@MainActor
final class MotionEvidenceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_057_000)

    private func interval(_ from: TimeInterval, _ to: TimeInterval, _ mode: TransportMode = .cycling,
                          confidence: Int = 3) -> MotionActivityInterval {
        MotionActivityInterval(startDate: start.addingTimeInterval(from), endDate: start.addingTimeInterval(to),
                               mode: mode, confidence: confidence)
    }

    private func repository(_ context: ModelContext, device: String = "phone") -> SwiftDataTimelineRepository {
        SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: device)
    }

    private func makeContext() throws -> ModelContext {
        ModelContext(try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true))
    }

    private func keep(_ observed: [MotionActivityInterval], in context: ModelContext,
                      device: String = "phone", from: TimeInterval = -86_400, to: TimeInterval = 172_800) throws -> MotionEvidence {
        try repository(context, device: device).motionEvidence(
            recording: observed, from: start.addingTimeInterval(from), to: start.addingTimeInterval(to))
    }

    func testOverlappingOutOfOrderQueriesMergeIdempotently() throws {
        let context = try makeContext()
        _ = try keep([interval(300, 600)], in: context)
        _ = try keep([interval(0, 400)], in: context)
        let merged = try keep([interval(0, 400)], in: context).intervals(for: "phone")
        XCTAssertEqual(merged, [interval(0, 600)])
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MotionEvidenceDay>()), 1)
    }

    func testExpiredOrDeniedQueryKeepsStoredEvidenceAfterRelaunch() throws {
        let url = URL.temporaryDirectory.appending(path: "\\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        let original = [interval(0, 353), interval(353, 605, .unknown, confidence: 1)]
        do {
            let container = try MovesTimelineStore.makeContainer(cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none, storeURL: url)
            _ = try keep(original, in: ModelContext(container))
        }
        let container = try MovesTimelineStore.makeContainer(cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none, storeURL: url)
        XCTAssertEqual(try keep([], in: ModelContext(container)).intervals(for: "phone"), original)
    }

    func testAnotherDeviceReplaysSyncedEvidenceButNeverItsOwn() throws {
        let context = try makeContext()
        _ = try keep([interval(0, 600)], in: context)
        let onTablet = try keep([interval(0, 600, .automotive)], in: context, device: "tablet")
        XCTAssertEqual(onTablet.intervals(for: "phone"), [interval(0, 600)])
        XCTAssertEqual(onTablet.intervals(for: "tablet"), [interval(0, 600, .automotive)])
        XCTAssertEqual(onTablet.intervals(for: "watch"), [])
    }

    func testEvidenceSpanningUTCMidnightIsSplitAndRestored() throws {
        let context = try makeContext()
        let midnight = MotionEvidenceCodec.dayStart(containing: start.addingTimeInterval(86_400))
        let offset = midnight.timeIntervalSince(start)
        let evidence = try keep([interval(offset - 60, offset + 60)], in: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MotionEvidenceDay>()), 2)
        XCTAssertEqual(evidence.intervals(for: "phone"), [interval(offset - 60, offset + 60)])
    }

    func testDeletingADayRemovesItsEvidenceAndUndoRestoresIt() throws {
        let context = try makeContext()
        let day = DayTimeline(dayStart: Calendar.current.startOfDay(for: start))
        context.insert(day)
        try context.save()
        _ = try keep([interval(0, 600)], in: context)
        let undo = UndoManager()
        try TimelineDeletion.delete(day: day, in: context, undoManager: undo)
        XCTAssertEqual(try keep([], in: context).intervals(for: "phone"), [])
        undo.undo()
        XCTAssertEqual(try keep([], in: context).intervals(for: "phone"), [interval(0, 600)])
    }

    func testStoreCreatedWithoutMotionEvidenceOpensUnchanged() throws {
        let url = URL.temporaryDirectory.appending(path: "\\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let schema = Schema(MovesTimelineStore.authoritativeModelTypes.filter { $0 != MotionEvidenceDay.self })
            let container = try ModelContainer(
                for: schema, configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)])
            let context = ModelContext(container)
            context.insert(DayTimeline(dayStart: start))
            try context.save()
        }
        let container = try MovesTimelineStore.makeContainer(cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none, storeURL: url)
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DayTimeline>()), 1)
        XCTAssertEqual(try keep([], in: context).intervals(for: "phone"), [])
    }

    func testBusyDayStaysSmall() {
        let dayStart = MotionEvidenceCodec.dayStart(containing: start)
        let busy = (0..<500).map { index in
            interval(Double(index * 60), Double(index * 60 + 60), index.isMultiple(of: 2) ? .walking : .stationary)
        }
        XCTAssertLessThan(MotionEvidenceCodec.encode(busy, dayStart: dayStart).count, 20_000)
    }

    func testStoredEvidenceAppearsInExportForExpiredHistoryOnly() throws {
        let csv = Data("header\\r\\n".utf8)
        let stored = ["phone": [interval(0, 60), interval(600, 660)]]
        let text = try XCTUnwrap(String(data: RawLocationFixExporter.mergingStored(
            stored, before: start.addingTimeInterval(300), localDevice: "phone", into: csv), encoding: .utf8))
        XCTAssertEqual(text.components(separatedBy: "coreMotion").count - 1, 1)
    }

    /// Replays the sparse bicycle return after Core Motion history has expired.
    func testReconstructionAfterExpiryReproducesTheCyclingDecision() async throws {
        let context = try makeContext()
        let repository = repository(context)
        let departed = OutAndBackFixture.start.addingTimeInterval(OutAndBackFixture.departure)
        let samples = OutAndBackFixture.locations().filter { $0.timestamp >= departed }.map {
            LocationSample(location: $0, source: .significantChange, dedupeKey: "\\($0.timestamp)",
                           deviceIdentifier: "phone")
        }
        let archive: MotionEvidenceArchive = { try repository.motionEvidence(recording: $0, from: $1, to: $2) }
        let live = await LocationSampleReconciliation().reconstruct(
            samples: samples, visits: [], motionClassifier: OutAndBackClassifier(),
            allowsRouteCorroboration: false, motionArchive: archive)
        let replayed = await LocationSampleReconciliation().reconstruct(
            samples: samples, visits: [], motionClassifier: SampleWalkingClassifier(),
            allowsRouteCorroboration: false, motionArchive: archive)
        XCTAssertTrue(live.contains { $0.transportMode == .cycling })
        XCTAssertEqual(replayed.map(\.transportMode), live.map(\.transportMode))
        XCTAssertEqual(replayed.map(\.startDate), live.map(\.startDate))
    }

    func testCarConnectionTurnsAStoredLegIntoADrive() async throws {
        let context = try makeContext()
        let repository = repository(context)
        let departed = OutAndBackFixture.start.addingTimeInterval(OutAndBackFixture.departure)
        let samples = OutAndBackFixture.locations().filter { $0.timestamp >= departed }.map {
            LocationSample(location: $0, source: .significantChange, dedupeKey: "\($0.timestamp)",
                           deviceIdentifier: "phone")
        }
        let archive: MotionEvidenceArchive = { try repository.motionEvidence(recording: $0, from: $1, to: $2) }
        func reconstruct() async -> [ReconstructedJourneyWindow] {
            await LocationSampleReconciliation().reconstruct(
                samples: samples, visits: [], motionClassifier: OutAndBackClassifier(),
                allowsRouteCorroboration: false, motionArchive: archive)
        }
        let before = await reconstruct()
        let leg = try XCTUnwrap(before.first { $0.transportMode == .cycling })
        let middle = leg.startDate.addingTimeInterval(leg.endDate.timeIntervalSince(leg.startDate) / 2)
        try MotionEvidenceDay.record(
            [CarAudioEvidence.observation(at: middle)],
            device: CarAudioEvidence.deviceKey("phone"), context: context)
        try context.save()

        let after = await reconstruct()

        let drive = try XCTUnwrap(after.first { $0.startDate == leg.startDate })
        XCTAssertEqual(drive.transportMode, .automotive)
        XCTAssertFalse(drive.isRailUnchecked)
        XCTAssertNil(drive.evidence)
    }

    func testCarConnectionNeverReplacesFlightsSlowWalksOrBoundaryReadings() {
        let end = start.addingTimeInterval(600)
        func drives(_ offsets: [TimeInterval], _ mode: TransportMode, _ distance: CLLocationDistance = 5_000) -> Bool {
            CarAudioEvidence.indicatesDriving(
                offsets.map { CarAudioEvidence.observation(at: start.addingTimeInterval($0)) },
                from: start, to: end, mode: mode, distance: distance)
        }
        XCTAssertTrue(drives([300], .train))
        XCTAssertTrue(drives([0, 600], .unknown))
        XCTAssertFalse(drives([0], .train))
        XCTAssertFalse(drives([-300, 900], .train))
        XCTAssertFalse(drives([300], .plane))
        XCTAssertFalse(drives([300], .walking, 500))
    }
}
