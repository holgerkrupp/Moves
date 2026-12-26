import CoreLocation
import XCTest
@testable import Moves

final class HistoryMapScalabilityTests: XCTestCase {
    func testHistoryRefreshPreservesUserFramingAndPeriodChangesMayFit() {
        XCTAssertFalse(HistoryMapCameraFraming.shouldFit(
            changesPeriod: false, positionedByUser: true, interactedDuringLoad: false
        ))
        XCTAssertTrue(HistoryMapCameraFraming.shouldFit(
            changesPeriod: true, positionedByUser: true, interactedDuringLoad: false
        ))
        XCTAssertFalse(HistoryMapCameraFraming.shouldFit(
            changesPeriod: true, positionedByUser: false, interactedDuringLoad: true
        ))
    }

    @MainActor
    func testLiveRouteOnlyAppearsOnIntersectingDaysAndKeepsStableIdentity() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: today))
        let unrelated = try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: today))
        let now = today.addingTimeInterval(120)
        let stop = now.addingTimeInterval(1_200)
        let presentation = LiveRouteTrackingPresentation()
        presentation.begin(at: today.addingTimeInterval(-60))
        func fix(_ offset: TimeInterval, longitude: Double) -> LiveRouteTrackingFix {
            LiveRouteTrackingFix(date: today.addingTimeInterval(offset),
                                 coordinate: CLLocationCoordinate2D(latitude: 52, longitude: longitude))
        }
        func shown(on day: Date) -> LiveRouteTrackingSnapshot? {
            presentation.snapshot(dayKey: DayTimeline.makeDayKey(for: day), dayStart: day, endsAt: stop, now: now)
        }
        presentation.record([fix(-55, longitude: 13), fix(5, longitude: 13.001)])
        XCTAssertNil(shown(on: unrelated))
        XCTAssertEqual(shown(on: yesterday)?.sampleCount, 1)
        let before = try XCTUnwrap(shown(on: today))
        presentation.record([fix(85, longitude: 13.002)])
        let after = try XCTUnwrap(shown(on: today))
        XCTAssertEqual(after.id, before.id)
        XCTAssertNotEqual(after.revision, before.revision)
        XCTAssertEqual(after.sampleCount, 2)
        XCTAssertGreaterThan(after.distanceMeters, 50)
        XCTAssertEqual(shown(on: yesterday)?.sampleCount, 1)
    }

    @MainActor
    func testLiveRouteSimplifiesDisplayWithoutDiscardingItsDistanceOrEndpoints() throws {
        let day = Calendar.current.startOfDay(for: .now)
        let presentation = LiveRouteTrackingPresentation()
        presentation.begin(at: day)
        let fixes = (0..<5_000).map {
            LiveRouteTrackingFix(date: day.addingTimeInterval(Double($0)),
                                 coordinate: CLLocationCoordinate2D(latitude: 52, longitude: 13 + Double($0) / 10_000))
        }
        presentation.record(fixes)
        let snapshot = try XCTUnwrap(presentation.snapshot(
            dayKey: DayTimeline.makeDayKey(for: day),
            dayStart: day,
            endsAt: day.addingTimeInterval(6_000),
            now: day.addingTimeInterval(5_500)
        ))
        XCTAssertEqual(snapshot.sampleCount, fixes.count)
        XCTAssertEqual(snapshot.coordinates.first?.longitude, fixes.first?.coordinate.longitude)
        XCTAssertEqual(snapshot.coordinates.last?.longitude, fixes.last?.coordinate.longitude)
        XCTAssertLessThanOrEqual(snapshot.coordinates.count, LiveRouteTrackingPresentation.maximumDisplayCoordinates)
        XCTAssertEqual(snapshot.distanceMeters, routeDistance(for: fixes.map(\.coordinate)), accuracy: 0.1)
    }

    func testBoundedTrackSamplingPreservesTemporalEndpointsAndLimit() {
        XCTAssertEqual(ShareMapAggregateStore.boundedSampleIndices(total: 0, limit: 10), [])
        XCTAssertEqual(ShareMapAggregateStore.boundedSampleIndices(total: 4, limit: 10), [0, 1, 2, 3])

        let indices = ShareMapAggregateStore.boundedSampleIndices(total: 12_000, limit: 1_200)
        XCTAssertEqual(indices.count, 1_200)
        XCTAssertEqual(indices.first, 0)
        XCTAssertEqual(indices.last, 11_999)
        XCTAssertEqual(indices, indices.sorted())
        XCTAssertEqual(Set(indices).count, indices.count)
    }

    func testAggregatePeriodIntervalsRespectCalendarBoundaries() throws {
        let calendar = Calendar.autoupdatingCurrent
        let january = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 1, day: 1)))
        let february = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 2, day: 1)))
        let nextYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 1, day: 1)))

        let januaryInterval = try XCTUnwrap(ShareMapAggregateStore.dateInterval(for: "month:2024-01"))
        let yearInterval = try XCTUnwrap(ShareMapAggregateStore.dateInterval(for: "year:2024"))
        XCTAssertEqual(januaryInterval.start, january)
        XCTAssertEqual(januaryInterval.end, february)
        XCTAssertEqual(yearInterval.start, january)
        XCTAssertEqual(yearInterval.end, nextYear)
    }

    func testTenThousandRouteSamplesStayBoundedAndKeepEndpoints() {
        let indices = ShareMapAggregateStore.boundedSampleIndices(total: 10_000, limit: 1_000)

        XCTAssertEqual(indices.count, 1_000)
        XCTAssertEqual(indices.first, 0)
        XCTAssertEqual(indices.last, 9_999)
        XCTAssertEqual(indices, indices.sorted())
        XCTAssertEqual(Set(indices).count, indices.count)
    }

    @MainActor
    func testDayInvalidationRejectsOnlyTheStaleDayRequest() {
        let selectedDay = "2024-01-01"
        let adjacentDay = "2024-01-02"
        let selectedToken = TimelinePresentationEpochLedger.token(for: selectedDay)
        let adjacentToken = TimelinePresentationEpochLedger.token(for: adjacentDay)

        TimelinePresentationCacheInvalidator.invalidate(dayKey: selectedDay)

        XCTAssertFalse(TimelinePresentationEpochLedger.isCurrent(selectedToken, for: selectedDay))
        XCTAssertTrue(TimelinePresentationEpochLedger.isCurrent(adjacentToken, for: adjacentDay))
    }

    @MainActor
    func testHistoryAggregateSourceSignatureTracksRouteRevision() {
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_700_000_000))
        let move = MoveSegment(
            dedupeKey: "synthetic-route-revision",
            startDate: day.dayStart.addingTimeInterval(60),
            endDate: day.dayStart.addingTimeInterval(600),
            transportMode: .walking,
            distanceMeters: 900,
            stepCount: nil
        )
        day.moves = [move]
        let originalSignature = ShareMapAggregateStore.sourceSignature(for: [day])

        move.routeCacheSignature = "route-revision-2"
        let updatedSignature = ShareMapAggregateStore.sourceSignature(for: [day])

        XCTAssertNotEqual(originalSignature, updatedSignature)
        XCTAssertEqual(updatedSignature, ShareMapAggregateStore.sourceSignature(for: [day]))
    }
}
