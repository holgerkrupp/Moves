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

    func testSeptemberMotorizedHeuristicsRemainAvailablePerLegOffline() async {
        let samples = MultimodalJourneyFixture.locations().enumerated().map {
            LocationSample(location: $0.element, source: .significantChange,
                           dedupeKey: "historic-\($0.offset)", deviceIdentifier: "journey-test")
        }
        let windows = await LocationSampleReconciliation().reconstruct(
            samples: samples, visits: [], motionClassifier: FixtureJourneyClassifier(), allowsRouteCorroboration: false
        )
        let motorized = windows.filter { $0.transportMode == .automotive || $0.transportMode == .train }
        XCTAssertEqual(motorized.map(\.transportMode), [.automotive, .train, .train, .automotive])
        XCTAssertTrue(motorized.allSatisfy { $0.confidence == .weak }, "Offline road/rail heuristics remain provisional")
        let trainLocations = MultimodalJourneyFixture.locations()[3...5].map {
            CLLocation(coordinate: $0.coordinate, altitude: $0.altitude, horizontalAccuracy: $0.horizontalAccuracy,
                       verticalAccuracy: $0.verticalAccuracy, course: -1, speed: 20, timestamp: $0.timestamp)
        }
        XCTAssertEqual(CoreMotionTransportClassifier.refinedLongDistanceCandidate(
            for: .automotive, fallback: .automotive, locations: trainLocations), .train)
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
