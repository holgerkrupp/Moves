import CoreLocation
import SwiftData
import XCTest
import os
@testable import Moves

final class RegularPlaceQueryWorkerTests: XCTestCase {
    @MainActor
    func testSpatialPagesApplyAccuracyFilterBeforeOffsetAndKeepNilDeparture() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let center = KnownLocation(name: "Home", latitude: 53.55, longitude: 9.99, radiusMeters: 150)
        context.insert(center)
        let dates = [Date(timeIntervalSince1970: 300), Date(timeIntervalSince1970: 200), Date(timeIntervalSince1970: 100)]
        let visits = [
            VisitPlace(arrivalDate: dates[0], departureDate: nil, latitude: 53.5501, longitude: 9.99, horizontalAccuracy: 5),
            VisitPlace(arrivalDate: dates[1], departureDate: dates[1].addingTimeInterval(50), latitude: 53.5502, longitude: 9.99, horizontalAccuracy: 5),
            VisitPlace(arrivalDate: dates[2], departureDate: nil, latitude: 53.5505, longitude: 9.99, horizontalAccuracy: 100),
        ]
        visits.forEach(context.insert)
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let first = try await worker.visits(nearLatitude: center.latitude, longitude: center.longitude,
                                            radiusMeters: center.radiusMeters, offset: 0, limit: 1)
        let second = try await worker.visits(nearLatitude: center.latitude, longitude: center.longitude,
                                             radiusMeters: center.radiusMeters, offset: first.nextOffset, limit: 1)

        XCTAssertEqual(first.visits.map(\.id), [visits[0].id])
        XCTAssertEqual(second.visits.map(\.id), [visits[1].id])
        XCTAssertNil(first.visits.first?.departureDate)
        XCTAssertFalse(second.hasMore)
    }

    @MainActor
    func testHistoryPageUnionsIdentityAndUnclassifiedSpatialMatchesOnce() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let location = KnownLocation(name: "Home", latitude: 53.55, longitude: 9.99, radiusMeters: 150)
        context.insert(location)
        let older = VisitPlace(arrivalDate: Date(timeIntervalSince1970: 100), departureDate: nil,
                               latitude: 53.5501, longitude: 9.99, horizontalAccuracy: 5)
        let newer = VisitPlace(arrivalDate: Date(timeIntervalSince1970: 200), departureDate: nil,
                               latitude: 54, longitude: 10, horizontalAccuracy: 5)
        newer.regularPlaceID = location.id
        newer.regularPlaceName = location.name
        let outside = VisitPlace(arrivalDate: Date(timeIntervalSince1970: 300), departureDate: nil,
                                 latitude: 53.552, longitude: 9.99, horizontalAccuracy: 20)
        context.insert(older)
        context.insert(newer)
        context.insert(outside)
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let page = try await worker.historyVisits(regularPlaceID: location.id,
                                                  definition: RegularPlaceDefinitionDTO(location), offset: 0, limit: 1)
        let next = try await worker.historyVisits(regularPlaceID: location.id,
                                                  definition: RegularPlaceDefinitionDTO(location), offset: page.nextOffset, limit: 1)

        XCTAssertEqual(page.visits.map(\.id), [newer.id])
        XCTAssertEqual(next.visits.map(\.id), [older.id])
        XCTAssertFalse(next.hasMore)
    }

    @MainActor
    func testHistoryPaginationCrossesWorkerBatchBoundaryWithoutGapsOrDuplicates() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let location = KnownLocation(name: "Dense history", latitude: 53.55, longitude: 9.99, radiusMeters: 300)
        context.insert(location)

        let visits: [VisitPlace] = (0..<450).map { index in
            let arrival = Date(timeIntervalSince1970: Double(index % 9))
            let visit = VisitPlace(arrivalDate: arrival, departureDate: nil,
                                   latitude: index.isMultiple(of: 4) ? 54 : 53.5501 + Double(index % 5) * 0.00001,
                                   longitude: index.isMultiple(of: 4) ? 10 : 9.99,
                                   horizontalAccuracy: 5)
            // Mix authoritative identity matches with unclassified spatial matches.
            // Some identity matches deliberately sit outside the area.
            if index.isMultiple(of: 4) || !index.isMultiple(of: 2) {
                visit.regularPlaceID = location.id
                visit.regularPlaceName = location.name
            }
            return visit
        }
        visits.forEach(context.insert)
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        var fetched: [RegularPlaceVisitDTO] = []
        var offset = 0
        var pageCount = 0
        repeat {
            let page = try await worker.historyVisits(regularPlaceID: location.id,
                                                      definition: RegularPlaceDefinitionDTO(location),
                                                      offset: offset, limit: 37)
            fetched.append(contentsOf: page.visits)
            XCTAssertEqual(page.nextOffset, offset + page.visits.count)
            offset = page.nextOffset
            pageCount += 1
            if !page.hasMore { break }
        } while pageCount < 20

        let expectedIDs = visits.sorted {
            if $0.arrivalDate != $1.arrivalDate { return $0.arrivalDate > $1.arrivalDate }
            return $0.id.uuidString < $1.id.uuidString
        }.map(\.id)
        let fetchedIDs = fetched.map(\.id)
        XCTAssertEqual(pageCount, 13)
        XCTAssertEqual(fetched.count, visits.count)
        XCTAssertEqual(Set(fetchedIDs).count, visits.count)
        XCTAssertEqual(fetchedIDs, expectedIDs)
    }

    @MainActor
    func testCancelledReconciliationDoesNotPersistPartialMutation() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let oldLocation = KnownLocation(name: "Old", latitude: 53.55, longitude: 9.99, radiusMeters: 300)
        let newLocation = KnownLocation(name: "New", latitude: 53.7, longitude: 9.99, radiusMeters: 300)
        let visit = VisitPlace(arrivalDate: Date(timeIntervalSince1970: 100), departureDate: nil,
                               latitude: 53.5501, longitude: 9.99, horizontalAccuracy: 5)
        visit.regularPlaceID = oldLocation.id
        visit.regularPlaceName = oldLocation.name
        context.insert(oldLocation)
        context.insert(newLocation)
        context.insert(visit)
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let oldDefinition = RegularPlaceDefinitionDTO(oldLocation)
        oldLocation.latitude = newLocation.latitude
        oldLocation.name = newLocation.name
        try context.save()
        let newDefinition = RegularPlaceDefinitionDTO(oldLocation)
        let task = Task<Int, Error> {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await worker.reconcile(location: newDefinition, replacedID: oldDefinition.id,
                                              previousDefinition: oldDefinition,
                                              definitions: [newDefinition, RegularPlaceDefinitionDTO(newLocation)])
        }
        do {
            _ = try await task.value
            XCTFail("Expected reconciliation cancellation")
        } catch is CancellationError {
        }

        let stored = try await worker.visits(regularPlaceID: oldDefinition.id, offset: 0, limit: 10).visits
        XCTAssertEqual(stored.map(\.id), [visit.id])
        XCTAssertEqual(stored.first?.regularPlaceName, oldDefinition.name)
    }

    @MainActor
    func testMidBatchCancellationRollsBackCurrentReconcileAndRemoveBatch() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let saved = KnownLocation(name: "Saved", latitude: 53.55, longitude: 9.99, radiusMeters: 200)
        let moved = KnownLocation(name: "Moved", latitude: 53.7, longitude: 9.99, radiusMeters: 200)
        let visits = (0..<3).map { index in
            VisitPlace(arrivalDate: Date(timeIntervalSince1970: 1_704_067_200 + Double(index) * 86_400), departureDate: nil,
                       latitude: 53.551, longitude: 9.99, horizontalAccuracy: 5)
        }
        for visit in visits {
            visit.regularPlaceID = saved.id
            visit.regularPlaceName = saved.name
            visit.regularPlaceAssignmentIsManual = false
            context.insert(visit)
        }
        context.insert(saved)
        context.insert(moved)
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let previous = RegularPlaceDefinitionDTO(saved)
        saved.latitude = moved.latitude
        try context.save()
        let changed = RegularPlaceDefinitionDTO(saved)
        let noRolledBackReconcileNotification = expectation(forNotification: .movesVisitedPlaceDidChange, object: nil)
        noRolledBackReconcileNotification.isInverted = true
        do {
            _ = try await worker.reconcile(location: changed, replacedID: saved.id, previousDefinition: previous,
                                           definitions: [changed], batchSize: 1, cancelAfterMutationsForTesting: 1)
            XCTFail("Expected mid-batch cancellation")
        } catch is CancellationError {
        }
        await fulfillment(of: [noRolledBackReconcileNotification], timeout: 0.05)
        let afterReconcile = try await worker.visits(regularPlaceID: saved.id, offset: 0, limit: 10)
        XCTAssertEqual(Set(afterReconcile.visits.map(\.id)), Set(visits.map(\.id)))

        let firstCommittedDayKey = DayTimeline.makeDayKey(for: visits[0].arrivalDate)
        let committedOnlyNotification = expectation(forNotification: .movesVisitedPlaceDidChange, object: nil) { notification in
            guard let keys = notification.userInfo?["dayKeys"] as? [String] else { return false }
            XCTAssertEqual(keys, [firstCommittedDayKey])
            return true
        }
        do {
            _ = try await worker.remove(locationID: saved.id, definitions: [], batchSize: 1,
                                        cancelAfterMutationsForTesting: 2)
            XCTFail("Expected mid-batch removal cancellation")
        } catch is CancellationError {
        }
        await fulfillment(of: [committedOnlyNotification], timeout: 1)
        let afterRemove = try await worker.visits(regularPlaceID: saved.id, offset: 0, limit: 10)
        XCTAssertEqual(Set(afterRemove.visits.map(\.id)), Set(visits.dropFirst().map(\.id)))
    }

    @MainActor
    func testCancellationBetweenCommittedBatchesPublishesSavedDayKeys() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let place = KnownLocation(name: "Saved", latitude: 53.55, longitude: 9.99, radiusMeters: 200)
        let visits = (0..<3).map { index in
            VisitPlace(arrivalDate: Date(timeIntervalSince1970: 1_704_067_200 + Double(index) * 86_400), departureDate: nil,
                       latitude: 53.551, longitude: 9.99, horizontalAccuracy: 5)
        }
        for visit in visits {
            visit.regularPlaceID = place.id
            visit.regularPlaceName = place.name
            context.insert(visit)
        }
        context.insert(place)
        try context.save()

        let expectedDayKey = DayTimeline.makeDayKey(for: visits[0].arrivalDate)
        let notification = expectation(forNotification: .movesVisitedPlaceDidChange, object: nil) { notification in
            notification.userInfo?["dayKeys"] as? [String] == [expectedDayKey]
        }
        let worker = RegularPlaceQueryWorker(modelContainer: container)
        do {
            _ = try await worker.remove(locationID: place.id, definitions: [], batchSize: 1,
                                        cancelAfterCommittedBatchesForTesting: 1)
            XCTFail("Expected cancellation after the first committed batch")
        } catch is CancellationError {
        }
        await fulfillment(of: [notification], timeout: 1)

        let remaining = try await worker.visits(regularPlaceID: place.id, offset: 0, limit: 10)
        XCTAssertEqual(Set(remaining.visits.map(\.id)), Set(visits.dropFirst().map(\.id)))
    }

    @MainActor
    func testSettingsSnapshotCachesHistoryAggregationUntilInvalidated() async throws {
        let container = try makeContainer()
        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let place = RegularPlaceDefinitionDTO(id: UUID(), name: "Home", latitude: 53.55, longitude: 9.99, radiusMeters: 150)
        _ = try await worker.settingsSnapshot(definitions: [place])
        _ = try await worker.settingsSnapshot(definitions: [place])
        let calculationsAfterCacheHit = await worker.settingsSnapshotCalculationCount
        XCTAssertEqual(calculationsAfterCacheHit, 1)

        await worker.invalidateSettingsSnapshot()
        _ = try await worker.settingsSnapshot(definitions: [place])
        let calculationsAfterInvalidation = await worker.settingsSnapshotCalculationCount
        XCTAssertEqual(calculationsAfterInvalidation, 2)
    }

    @MainActor
    func testCountsAndReconciliationPreserveManualLabelsAndCommentsAcrossOverlap() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let oldLocation = KnownLocation(name: "Home", latitude: 53.55, longitude: 9.99, radiusMeters: 200)
        let overlap = KnownLocation(name: "Nearby", latitude: 53.5501, longitude: 9.99, radiusMeters: 200)
        context.insert(oldLocation)
        context.insert(overlap)
        let automatic = VisitPlace(arrivalDate: Date(timeIntervalSince1970: 100), departureDate: nil,
                                   latitude: 53.551, longitude: 9.99, horizontalAccuracy: 5)
        automatic.regularPlaceID = oldLocation.id
        automatic.regularPlaceName = oldLocation.name
        automatic.regularPlaceAssignmentIsManual = false
        let manual = VisitPlace(arrivalDate: Date(timeIntervalSince1970: 200), departureDate: nil,
                                latitude: 53.5501, longitude: 9.99, horizontalAccuracy: 5,
                                userLabel: "Client", comment: "Keep this note")
        manual.regularPlaceID = oldLocation.id
        manual.regularPlaceName = oldLocation.name
        context.insert(automatic)
        context.insert(manual)
        try context.save()

        oldLocation.name = "Home renamed"
        oldLocation.radiusMeters = 50
        try context.save()
        let definitions = [RegularPlaceDefinitionDTO(oldLocation), RegularPlaceDefinitionDTO(overlap)]
        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let counts = try await worker.counts(for: definitions)
        let expectedDayKey = DayTimeline.makeDayKey(for: automatic.arrivalDate)
        let refreshNotification = expectation(forNotification: .movesVisitedPlaceDidChange, object: nil) { notification in
            guard let dayKeys = notification.userInfo?["dayKeys"] as? [String] else { return false }
            XCTAssertEqual(dayKeys, [expectedDayKey])
            return true
        }
        _ = try await worker.reconcile(location: definitions[0], replacedID: oldLocation.id,
                                       definitions: definitions, batchSize: 1)
        await fulfillment(of: [refreshNotification], timeout: 1)

        XCTAssertEqual(counts.first(where: { $0.regularPlaceID == oldLocation.id })?.count, 1)
        let reassigned = try await worker.visits(regularPlaceID: overlap.id).visits.first { $0.id == automatic.id }
        let preserved = try await worker.visits(regularPlaceID: oldLocation.id).visits.first { $0.id == manual.id }
        XCTAssertEqual(reassigned?.regularPlaceID, overlap.id)
        XCTAssertEqual(reassigned?.regularPlaceName, "Nearby")
        XCTAssertEqual(preserved?.userLabel, "Client")
        XCTAssertEqual(preserved?.comment, "Keep this note")
        XCTAssertEqual(preserved?.regularPlaceID, oldLocation.id)
    }

    @MainActor
    func testUnnamedSummaryAggregatesHistoryWithoutUsingCurrentTimeForOpenVisit() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let firstDate = Date(timeIntervalSince1970: 100)
        let first = VisitPlace(arrivalDate: firstDate, departureDate: nil, latitude: 53.5501,
                               longitude: 9.9901, horizontalAccuracy: 5)
        let second = VisitPlace(arrivalDate: firstDate.addingTimeInterval(1_000), departureDate: nil,
                                latitude: 53.5502, longitude: 9.9902, horizontalAccuracy: 5)
        context.insert(first)
        context.insert(second)
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let result = try await worker.frequentUnnamedSummaries()

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].visitCount, 2)
        XCTAssertEqual(result[0].totalDuration, 0)
        XCTAssertEqual(result[0].latestArrivalDate, second.arrivalDate)
    }

    @MainActor
    func testReconcileUsesBoundedKeysetPagesWhenOldAssignmentsLeaveTheCandidateSet() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let location = KnownLocation(name: "Home", latitude: 53.55, longitude: 9.99, radiusMeters: 300)
        context.insert(location)
        let base = Date(timeIntervalSince1970: 100)
        for index in 0..<610 {
            let visit = VisitPlace(arrivalDate: base.addingTimeInterval(Double(index % 3)), departureDate: nil,
                                   latitude: 53.551, longitude: 9.99, horizontalAccuracy: 5)
            visit.regularPlaceID = location.id
            visit.regularPlaceName = location.name
            visit.regularPlaceAssignmentIsManual = false
            context.insert(visit)
        }
        try context.save()
        let previous = RegularPlaceDefinitionDTO(location)
        location.latitude = 53.7
        location.radiusMeters = 50
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let definition = RegularPlaceDefinitionDTO(location)
        let changed = try await worker.reconcile(location: definition, replacedID: location.id,
                                                 previousDefinition: previous, definitions: [definition], batchSize: 37)
        let remaining = try await worker.visits(regularPlaceID: location.id, offset: 0, limit: 1)

        XCTAssertEqual(changed, 610)
        XCTAssertTrue(remaining.visits.isEmpty)
    }

    @MainActor
    func testDatelineSpatialQueryAndDeleteReconciliation() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let location = KnownLocation(name: "Dateline", latitude: 0, longitude: 179.9998, radiusMeters: 100)
        let acrossBoundary = VisitPlace(arrivalDate: Date(timeIntervalSince1970: 100), departureDate: nil,
                                        latitude: 0, longitude: -179.9998, horizontalAccuracy: 5)
        acrossBoundary.regularPlaceID = location.id
        acrossBoundary.regularPlaceName = location.name
        context.insert(location)
        context.insert(acrossBoundary)
        try context.save()

        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let regional = try await worker.visits(nearLatitude: location.latitude, longitude: location.longitude,
                                               radiusMeters: location.radiusMeters)
        XCTAssertEqual(regional.visits.map(\.id), [acrossBoundary.id])
        _ = try await worker.remove(locationID: location.id, definitions: [])
        let remaining = try await worker.visits(regularPlaceID: location.id)
        XCTAssertTrue(remaining.visits.isEmpty)
    }

    @MainActor
    func testInvalidSpatialInputsAreRejected() async throws {
        let container = try makeContainer()
        let worker = RegularPlaceQueryWorker(modelContainer: container)

        do {
            _ = try await worker.visits(nearLatitude: .nan, longitude: 0, radiusMeters: 10)
            XCTFail("Expected invalid coordinate to fail")
        } catch RegularPlaceQueryError.invalidCoordinateOrRadius {
        }
        do {
            _ = try await worker.visits(nearLatitude: 0, longitude: 0, radiusMeters: .infinity)
            XCTFail("Expected non-finite radius to fail")
        } catch RegularPlaceQueryError.invalidCoordinateOrRadius {
        }
    }

    @MainActor
    func testAutomaticRecognitionKeepsWeakIdentityButCorrectsDisjointEvidence() throws {
        let definition = RegularPlaceDefinitionDTO(id: UUID(), name: "Home", latitude: 52, longitude: 13, radiusMeters: 50)
        let visit = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 52, longitude: 13, horizontalAccuracy: 5)
        XCTAssertTrue(RegularPlaceMatcher.refreshAutomaticAssociation(of: visit, definitions: [definition]))
        XCTAssertEqual(visit.regularPlaceID, definition.id)
        XCTAssertEqual(visit.regularPlaceAssignmentIsManual, false)
        visit.horizontalAccuracy = 100
        XCTAssertFalse(RegularPlaceMatcher.refreshAutomaticAssociation(of: visit, definitions: [definition]))
        XCTAssertEqual(visit.regularPlaceID, definition.id, "A coarser observation cannot disprove Home")
        visit.latitude = 53
        visit.horizontalAccuracy = 5
        XCTAssertTrue(RegularPlaceMatcher.refreshAutomaticAssociation(of: visit, definitions: [definition]))
        XCTAssertNil(visit.regularPlaceID)
        XCTAssertNil(visit.regularPlaceName)
    }

    @MainActor
    func testAutomaticRecognitionRejectsAmbiguousAndCoarseObservationsWithoutChangingRadii() {
        let home = RegularPlaceDefinitionDTO(id: UUID(), name: "Home", latitude: 52, longitude: 13, radiusMeters: 50)
        let nearby = RegularPlaceDefinitionDTO(id: UUID(), name: "Nearby", latitude: 52, longitude: 13, radiusMeters: 50)
        XCTAssertNil(RegularPlaceMatcher.automaticMatch(coordinate: home.coordinate, accuracy: 5, among: [home, nearby]))
        XCTAssertNil(RegularPlaceMatcher.automaticMatch(coordinate: home.coordinate, accuracy: 60, among: [home]))
        XCTAssertNotNil(RegularPlaceMatcher.match(coordinate: home.coordinate, accuracy: 5, among: [home, nearby]),
                        "Explicit assignment retains its deterministic strict matching policy")
        XCTAssertEqual(home.radiusMeters, 50)
    }

    @MainActor
    func testAutomaticRecognitionProtectsManualLabelsAssignmentsAndImportedEndpoints() throws {
        let container = try makeContainer()
        let home = RegularPlaceDefinitionDTO(id: UUID(), name: "Home", latitude: 52, longitude: 13, radiusMeters: 50)
        let visit = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 52, longitude: 13, horizontalAccuracy: 5,
                               userLabel: "Custom")
        XCTAssertFalse(RegularPlaceMatcher.refreshAutomaticAssociation(of: visit, definitions: [home]))
        XCTAssertEqual(visit.userLabel, "Custom")
        visit.userLabel = nil
        visit.regularPlaceAssignmentIsManual = true
        visit.regularPlaceID = UUID()
        visit.regularPlaceName = "Assigned"
        XCTAssertFalse(RegularPlaceMatcher.refreshAutomaticAssociation(of: visit, definitions: [home]))
        XCTAssertEqual(visit.regularPlaceName, "Assigned")
        visit.regularPlaceAssignmentIsManual = nil
        visit.regularPlaceID = nil
        visit.regularPlaceName = nil
        let imported = MoveSegment(dedupeKey: "protected-import", startDate: .now, endDate: .now.addingTimeInterval(60),
                                   transportMode: .walking, distanceMeters: 100, stepCount: nil)
        container.mainContext.insert(visit)
        container.mainContext.insert(imported)
        imported.startPlace = visit
        imported.transportModeProvenanceRawValue = TransportModeProvenance.manual.rawValue
        XCTAssertFalse(RegularPlaceMatcher.refreshAutomaticAssociation(of: visit, definitions: [home]))
        XCTAssertNil(visit.regularPlaceID)
        imported.transportModeProvenanceRawValue = TransportModeProvenance.automatic.rawValue
        imported.importedRouteData = Data()
        XCTAssertFalse(RegularPlaceMatcher.refreshAutomaticAssociation(of: visit, definitions: [home]))
        XCTAssertNil(visit.regularPlaceID)
    }

    @MainActor
    func testDuplicateAssociationSurvivesCoarseCanonicalFixAndRejectsContradictoryLocation() {
        let home = RegularPlaceDefinitionDTO(id: UUID(), name: "Home renamed", latitude: 52, longitude: 13, radiusMeters: 50)
        let source = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 52, longitude: 13, horizontalAccuracy: 5)
        source.regularPlaceID = home.id
        source.regularPlaceName = "Home"
        source.regularPlaceAssignmentIsManual = false
        let canonical = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 52, longitude: 13, horizontalAccuracy: 100)
        XCTAssertTrue(RegularPlaceMatcher.mergeAssociation(from: source, into: canonical, definitions: [home]))
        XCTAssertEqual(canonical.regularPlaceID, home.id)
        XCTAssertEqual(canonical.regularPlaceName, home.name)
        let distant = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 53, longitude: 13, horizontalAccuracy: 5)
        XCTAssertFalse(RegularPlaceMatcher.mergeAssociation(from: source, into: distant, definitions: [home]))
        XCTAssertNil(distant.regularPlaceID)
    }

    @MainActor
    func testDuplicateMergeKeepsDeliberateAssignmentOverAutomaticCandidate() {
        let home = RegularPlaceDefinitionDTO(id: UUID(), name: "Home", latitude: 52, longitude: 13, radiusMeters: 100)
        let nearby = RegularPlaceDefinitionDTO(id: UUID(), name: "Nearby", latitude: 52.0005, longitude: 13, radiusMeters: 20)
        let source = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 52.0005, longitude: 13, horizontalAccuracy: 5)
        source.regularPlaceID = nearby.id
        source.regularPlaceName = nearby.name
        source.regularPlaceAssignmentIsManual = true
        let canonical = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 52, longitude: 13, horizontalAccuracy: 50)
        XCTAssertTrue(RegularPlaceMatcher.mergeAssociation(from: source, into: canonical, definitions: [home, nearby]))
        XCTAssertEqual(canonical.regularPlaceID, nearby.id)
        XCTAssertEqual(canonical.regularPlaceAssignmentIsManual, true)
    }

    @MainActor
    func testLegacyDeliberateIdentitySurvivesDisjointEvidenceAndDuplicateCanonicalization() {
        let home = RegularPlaceDefinitionDTO(id: UUID(), name: "Home renamed", latitude: 52, longitude: 13, radiusMeters: 50)
        let work = RegularPlaceDefinitionDTO(id: UUID(), name: "Work", latitude: 53, longitude: 13, radiusMeters: 50)
        let legacy = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 53, longitude: 13, horizontalAccuracy: 5)
        legacy.regularPlaceID = home.id
        legacy.regularPlaceName = "Home"
        XCTAssertNil(legacy.regularPlaceAssignmentIsManual, "Old releases did not record assignment authority")
        XCTAssertTrue(RegularPlaceMatcher.refreshAutomaticAssociation(of: legacy, definitions: [home, work]))
        XCTAssertEqual(legacy.regularPlaceID, home.id)
        XCTAssertEqual(legacy.regularPlaceName, home.name)
        XCTAssertNil(legacy.regularPlaceAssignmentIsManual)
        let canonical = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 53, longitude: 13, horizontalAccuracy: 5)
        XCTAssertTrue(RegularPlaceMatcher.mergeAssociation(from: legacy, into: canonical, definitions: [home, work]))
        XCTAssertEqual(canonical.regularPlaceID, home.id)
        XCTAssertNil(canonical.regularPlaceAssignmentIsManual)
        XCTAssertFalse(RegularPlaceMatcher.refreshAutomaticAssociation(of: canonical, definitions: [home, work]))
        XCTAssertEqual(canonical.regularPlaceID, home.id)
    }

    @MainActor
    func testExplicitSelectedVisitAssignmentPersistsItsAuthority() async throws {
        let container = try makeContainer()
        let location = KnownLocation(name: "Home", latitude: 52, longitude: 13, radiusMeters: 50)
        let visit = VisitPlace(arrivalDate: .now, departureDate: nil, latitude: 52, longitude: 13, horizontalAccuracy: 5)
        container.mainContext.insert(location)
        container.mainContext.insert(visit)
        try container.mainContext.save()
        let worker = RegularPlaceQueryWorker(modelContainer: container)
        let assigned = try await worker.assignSelectedVisit(visitID: visit.id, to: RegularPlaceDefinitionDTO(location))
        XCTAssertTrue(assigned)
        let fresh = ModelContext(container)
        let saved = try XCTUnwrap(fresh.fetch(FetchDescriptor<VisitPlace>()).first)
        XCTAssertEqual(saved.regularPlaceAssignmentIsManual, true)
        XCTAssertEqual(saved.regularPlaceID, location.id)
    }

    @MainActor
    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}

final class NearbyPointOfInterestTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func query(
        minutes: Double = 45,
        accuracy: Double = 20,
        userLabel: String? = nil,
        regularPlaces: [KnownLocation] = []
    ) -> StayPointOfInterestQuery? {
        let visit = VisitPlace(
            arrivalDate: now.addingTimeInterval(-minutes * 60), departureDate: now,
            latitude: 53.55, longitude: 9.99, horizontalAccuracy: accuracy
        )
        visit.userLabel = userLabel
        return StayPointOfInterestQuery(
            place: TimelinePlaceSnapshot(visit),
            regularPlaces: regularPlaces.map(RegularPlaceDefinitionDTO.init),
            now: now
        )
    }

    private func point(_ name: String, metersNorth: Double) -> NearbyPointOfInterest {
        NearbyPointOfInterest(name: name, categoryRawValue: nil,
                              latitude: 53.55 + metersNorth / 111_320, longitude: 9.99)
    }

    func testOnlyLongUnnamedStaysAwayFromRegularPlacesAreEligible() {
        XCTAssertNotNil(query())
        XCTAssertNil(query(minutes: 9))
        XCTAssertNil(query(accuracy: 500))
        XCTAssertNil(query(userLabel: "Office"))
        let home = KnownLocation(name: "Home", latitude: 53.5509, longitude: 9.99, radiusMeters: 120)
        XCTAssertNil(query(regularPlaces: [home]))
        let far = KnownLocation(name: "Far", latitude: 53.60, longitude: 9.99, radiusMeters: 120)
        XCTAssertNotNil(query(regularPlaces: [far]))
    }

    func testSuggestionSelection() throws {
        let query = try XCTUnwrap(query())
        XCTAssertNil(query.suggestion(from: []))
        XCTAssertNil(query.suggestion(from: [point("Far", metersNorth: 200)]))

        let clear = query.suggestion(from: [point("Cinema", metersNorth: 58), point("Trattoria", metersNorth: 10)])
        XCTAssertEqual(clear?.pointOfInterest.name, "Trattoria")
        XCTAssertEqual(clear?.isUnambiguous, true)

        let crowded = query.suggestion(from: [point("Bakery", metersNorth: 25), point("Trattoria", metersNorth: 10)])
        XCTAssertEqual(crowded?.pointOfInterest.name, "Trattoria")
        XCTAssertEqual(crowded?.isUnambiguous, false)
    }

    func testClosestListIsSortedDeduplicatedAndLimited() {
        let here = CLLocationCoordinate2D(latitude: 53.55, longitude: 9.99)
        let points = [point("Cinema", metersNorth: 90), point("Cafe", metersNorth: 60),
                      point("Bakery", metersNorth: 30), point("Cafe", metersNorth: 15)]
        XCTAssertEqual(NearbyPointOfInterest.closest(points, to: here).map(\.name), ["Cafe", "Bakery", "Cinema"])
        XCTAssertEqual(NearbyPointOfInterest.closest(points, to: here, limit: 2).map(\.name), ["Cafe", "Bakery"])
        let restaurant = NearbyPointOfInterest(name: "X", categoryRawValue: "MKPOICategoryFoodMarket",
                                               latitude: 0, longitude: 0)
        XCTAssertEqual(restaurant.categoryTitle, "Food Market")
    }

    func testResultsArePersistedAndEmptyResultsExpireSooner() async {
        let fileURL = URL.temporaryDirectory.appending(path: "poi-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let cafe = point("Cafe", metersNorth: 10)
        let here = CLLocationCoordinate2D(latitude: 53.55, longitude: 9.99)
        let empty = CLLocationCoordinate2D(latitude: 54, longitude: 9.99)
        let first = NearbyPointOfInterestLookup(fileURL: fileURL, requestInterval: 0, now: { [now] in now }) {
            $0.latitude < 53.9 ? [cafe] : []
        }
        _ = await first.pointsOfInterest(near: here)
        _ = await first.pointsOfInterest(near: empty)

        // A failing search only answers from what the first instance persisted.
        func offline(after interval: TimeInterval) -> NearbyPointOfInterestLookup {
            let date = now.addingTimeInterval(interval)
            return NearbyPointOfInterestLookup(fileURL: fileURL, requestInterval: 0, now: { date }) { _ in nil }
        }
        let soon = offline(after: 60)
        var points = await soon.pointsOfInterest(near: here)
        XCTAssertEqual(points, [cafe])
        points = await soon.pointsOfInterest(near: empty)
        XCTAssertEqual(points, [])

        let later = offline(after: NearbyPointOfInterestLookup.emptyResultLifetime + 1)
        points = await later.pointsOfInterest(near: here)
        XCTAssertEqual(points, [cafe])
        points = await later.pointsOfInterest(near: empty)
        XCTAssertNil(points)
    }

    func testFailuresAreNotCachedAndCacheIsBounded() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let lookup = NearbyPointOfInterestLookup(fileURL: nil, maximumAreas: 1, requestInterval: 0) { _ in
            calls.withLock { $0 += 1; return $0 == 1 ? nil : [] }
        }
        let first = CLLocationCoordinate2D(latitude: 50, longitude: 10)
        let second = CLLocationCoordinate2D(latitude: 51, longitude: 10)
        var points = await lookup.pointsOfInterest(near: first)
        XCTAssertNil(points)
        points = await lookup.pointsOfInterest(near: first)
        XCTAssertEqual(points, [])
        _ = await lookup.pointsOfInterest(near: first)
        XCTAssertEqual(calls.withLock { $0 }, 2)
        _ = await lookup.pointsOfInterest(near: second)
        _ = await lookup.pointsOfInterest(near: first)
        XCTAssertEqual(calls.withLock { $0 }, 4)
    }
}
