import CoreLocation
import Foundation
import SwiftData
import XCTest
@testable import Moves

final class TimelineDayWindowStoreTests: XCTestCase {
    @MainActor
    func testOverlappingRefreshesPreserveHistoricalSelection() async throws {
        let (store, gate, _, keys) = try await navigationFixture()
        let target = keys[12]
        let navigation = try XCTUnwrap(store.navigate(toDayKey: target))
        let loaded = await navigation.value
        XCTAssertEqual(loaded, .loaded)
        let paused = gate.pauseNext(.refresh)
        let stale = try XCTUnwrap(store.reloadPreserving(dayKey: target))
        await fulfillment(of: [paused], timeout: 2)
        let current = try XCTUnwrap(store.reloadPreserving(dayKey: target))
        let refreshed = await current.value
        XCTAssertEqual(refreshed, .loaded)
        gate.resume()
        let obsolete = await stale.value
        XCTAssertEqual(obsolete, .superseded)
        XCTAssertEqual(store.selectedDayKey, target)
        XCTAssertTrue(store.pagerDays.contains { $0.dayKey == target })
        XCTAssertFalse(store.pagerDays.contains { $0.dayKey == keys[0] })
    }

    @MainActor
    func testRapidDirectionChangeWinsOverAWaitingSelection() async throws {
        let (store, gate, _, keys) = try await navigationFixture()
        XCTAssertTrue(store.selectLoadedDay(dayKey: keys[4]))
        let paused = gate.pauseNext(.selection)
        let older = try XCTUnwrap(store.selectAdjacent(older: true))
        await fulfillment(of: [paused], timeout: 2)
        XCTAssertNil(store.selectAdjacent(older: false))
        XCTAssertEqual(store.selectedDayKey, keys[3])
        gate.resume()
        let obsolete = await older.value
        XCTAssertEqual(obsolete, .superseded)
        XCTAssertEqual(store.selectedDayKey, keys[3])
        XCTAssertEqual(store.pagerDays.count, TimelineDayWindowStore.pagerWindowSize)
    }

    @MainActor
    func testTodayCannotBeEvictedByPendingPrefetch() async throws {
        let (store, gate, _, keys) = try await navigationFixture()
        let paused = gate.pauseNext(.prefetch)
        XCTAssertTrue(store.selectLoadedDay(dayKey: keys[3]))
        let prefetch = try XCTUnwrap(store.prefetch(around: 1))
        await fulfillment(of: [paused], timeout: 2)
        XCTAssertTrue(store.selectLoadedDay(dayKey: keys[0]))
        gate.resume()
        let obsolete = await prefetch.value
        XCTAssertEqual(obsolete, .superseded)
        XCTAssertEqual(store.selectedDayKey, keys[0])
        XCTAssertTrue(store.pagerDays.contains { $0.dayKey == keys[0] })
    }

    @MainActor
    func testBackgroundRefreshDefersToAnExplicitDateJump() async throws {
        let (store, gate, _, keys) = try await navigationFixture()
        let paused = gate.pauseNext(.selection)
        let date = Calendar.current.date(byAdding: .day, value: -12, to: .now)!
        let jump = try XCTUnwrap(store.navigate(to: date))
        await fulfillment(of: [paused], timeout: 2)
        XCTAssertNil(store.reloadPreserving(dayKey: keys[0]))
        gate.resume()
        let finished = await jump.value
        XCTAssertEqual(finished, .loaded)
        XCTAssertEqual(store.selectedDayKey, keys[12])
        XCTAssertTrue(store.pagerDays.contains { $0.dayKey == keys[12] })
    }

    @MainActor
    func testReadFailureKeepsContentAndOnlyMissingDayAllowsFallback() async throws {
        let (store, gate, context, keys) = try await navigationFixture()
        let target = keys[12]
        let navigation = try XCTUnwrap(store.navigate(toDayKey: target))
        let loaded = await navigation.value
        XCTAssertEqual(loaded, .loaded)
        let visible = store.pagerDays.map(\.dayKey)
        gate.failNextRefresh = true
        let refresh = try XCTUnwrap(store.reloadPreserving(dayKey: target))
        let failed = await refresh.value
        XCTAssertEqual(failed, .readFailed)
        XCTAssertEqual(store.pagerDays.map(\.dayKey), visible)
        XCTAssertEqual(store.selectedDayKey, target)

        let unknown = try XCTUnwrap(store.navigate(toDayKey: "2099-01-01"))
        let missing = await unknown.value
        XCTAssertEqual(missing, .missing)
        XCTAssertEqual(store.selectedDayKey, target)

        let day = try XCTUnwrap(store.pagerDays.first { $0.dayKey == target })
        context.delete(day)
        try context.save()
        let deleting = try XCTUnwrap(store.reloadPreserving(dayKey: target))
        let recovered = await deleting.value
        XCTAssertEqual(recovered, .loaded)
        XCTAssertEqual(store.selectedDayKey, keys[0])
    }

    @MainActor
    func testPrefetchSlidesWindowWithoutMovingSelection() async throws {
        let (store, _, _, keys) = try await navigationFixture()
        XCTAssertTrue(store.selectLoadedDay(dayKey: keys[3]))
        let prefetch = try XCTUnwrap(store.prefetch(around: 1))
        let loaded = await prefetch.value
        XCTAssertEqual(loaded, .loaded)
        XCTAssertEqual(store.selectedDayKey, keys[3])
        XCTAssertEqual(store.pagerDays.map(\.dayKey), Array(keys[1...5].reversed()))
    }

    @MainActor
    func testTargetedDuplicateRepairLeavesOtherDaysAlone() async throws {
        let (_, _, context, keys) = try await navigationFixture()
        let days = try context.fetch(FetchDescriptor<DayTimeline>())
        let first = try XCTUnwrap(days.first { $0.dayKey == keys[1] })
        let second = try XCTUnwrap(days.first { $0.dayKey == keys[2] })
        let duplicate = DayTimeline(dayStart: first.dayStart)
        duplicate.dayKey = ""
        context.insert(duplicate)
        context.insert(DayTimeline(dayStart: second.dayStart))
        try context.save()

        let repository = SwiftDataTimelineRepository(modelContext: context)
        XCTAssertEqual(try repository.mergeDuplicateDayTimelines(onlyDayKeys: [keys[1]]), 1)
        let kept = try context.fetch(FetchDescriptor<DayTimeline>()).map(\.dayKey)
        XCTAssertEqual(kept.filter { $0 == keys[1] }.count, 1)
        XCTAssertEqual(kept.filter { $0 == keys[2] }.count, 2)
        XCTAssertFalse(kept.contains(""))
    }

    @MainActor
    private func navigationFixture() async throws -> (TimelineDayWindowStore, ReadGate, ModelContext, [String]) {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true, cloudKitDatabase: .none
        )
        let context = container.mainContext
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let dates = (0..<20).map { calendar.date(byAdding: .day, value: -$0, to: today)! }
        for date in dates { context.insert(DayTimeline(dayStart: date)) }
        try context.save()
        let gate = ReadGate()
        let store = TimelineDayWindowStore(beforeRead: gate.intercept)
        await store.loadInitial(using: context)
        return (store, gate, context, dates.map(DayTimeline.makeDayKey(for:)))
    }

    @MainActor
    private final class ReadGate {
        private struct ReadError: Error {}
        private var pause: (TimelineDayWindowStore.RequestKind, XCTestExpectation)?
        private var continuation: CheckedContinuation<Void, Never>?
        var failNextRefresh = false

        func pauseNext(_ kind: TimelineDayWindowStore.RequestKind) -> XCTestExpectation {
            let entered = XCTestExpectation(description: "Navigation read suspended")
            pause = (kind, entered)
            return entered
        }

        func intercept(_ kind: TimelineDayWindowStore.RequestKind) async throws {
            if kind == .refresh, failNextRefresh {
                failNextRefresh = false
                throw ReadError()
            }
            guard let (target, entered) = pause, kind == target else { return }
            pause = nil
            await withCheckedContinuation {
                continuation = $0
                entered.fulfill()
            }
        }

        func resume() {
            continuation?.resume()
            continuation = nil
        }
    }

    func testBackgroundDaysAndRecordCounts() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let start = Calendar.current.startOfDay(for: .now)
        let empty = DayTimeline(dayStart: start.addingTimeInterval(-3 * 86_400))
        let recorded = DayTimeline(dayStart: start)
        let move = MoveSegment(dedupeKey: "m", startDate: start, endDate: start.addingTimeInterval(60), transportMode: .walking, distanceMeters: 10, stepCount: nil)
        move.importedRouteData = Data([1])
        let sample = LocationSample(location: CLLocation(latitude: 1, longitude: 1), source: .fileRouteImport, dedupeKey: "s")
        [empty, recorded].forEach(context.insert)
        context.insert(move)
        context.insert(sample)
        move.dayTimeline = recorded
        sample.dayTimeline = recorded
        try context.save()

        let all = try await withBackgroundDays(dayKeys: nil, in: container) { $0.map(\.dayKey) }
        XCTAssertEqual(all, [empty.dayKey, recorded.dayKey])
        let one = try await withBackgroundDays(dayKeys: [recorded.dayKey], in: container) { $0.map(\.moves.count) }
        XCTAssertEqual(one, [1])

        let counts = try TimelineRecordCounts(container: container)
        XCTAssertEqual([counts.recordedDays, counts.moves, counts.samples, counts.importedMoves, counts.importedSamples], [1, 1, 1, 1, 1])
    }

    @MainActor
    func testAdjacentLoadsKeepAvailabilityFlagsAlignedWithSlidingPagerBounds() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let calendar = Calendar(identifier: .gregorian)
        let today = calendar.startOfDay(for: .now)
        for offset in 0..<10 {
            context.insert(DayTimeline(dayStart: calendar.date(byAdding: .day, value: -offset, to: today)!))
        }
        try context.save()

        let store = TimelineDayWindowStore()
        await store.loadInitial(using: context)

        XCTAssertTrue(store.hasOlderDays)
        XCTAssertFalse(store.hasNewerDays)

        for _ in 0..<5 {
            let edgeKey = try XCTUnwrap(store.pagerDays.first?.dayKey)
            let loaded = await store.loadAdjacentInBackground(older: true, preserving: edgeKey)
            XCTAssertNotNil(loaded)
            XCTAssertTrue(store.hasNewerDays, "Evicting the newest pager day must keep forward navigation available")
        }

        XCTAssertFalse(store.hasOlderDays)
        XCTAssertTrue(store.hasNewerDays)

        for _ in 0..<5 {
            let edgeKey = try XCTUnwrap(store.pagerDays.last?.dayKey)
            let loaded = await store.loadAdjacentInBackground(older: false, preserving: edgeKey)
            XCTAssertNotNil(loaded)
            XCTAssertTrue(store.hasOlderDays, "Evicting the oldest pager day must keep backward navigation available")
        }

        XCTAssertTrue(store.hasOlderDays)
        XCTAssertFalse(store.hasNewerDays)
        XCTAssertEqual(store.pagerDays.last?.dayStart, today)
    }

    @MainActor
    func testDuplicateDaysLoadOnceAndPreferTheCopyWithData() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let today = Calendar.current.startOfDay(for: .now)
        let recorded = DayTimeline(dayStart: today)
        context.insert(DayTimeline(dayStart: today))
        context.insert(recorded)
        let place = VisitPlace(arrivalDate: today, departureDate: nil, latitude: 1, longitude: 1,
                               horizontalAccuracy: 10, userLabel: nil)
        place.dayTimeline = recorded
        context.insert(place)
        try context.save()

        let store = TimelineDayWindowStore()
        await store.loadInitial(using: context)

        XCTAssertEqual(store.pagerDays.map(\.persistentModelID), [recorded.persistentModelID])
        XCTAssertEqual(store.recentDays.count, 1)
        XCTAssertEqual(store.todayDay?.persistentModelID, recorded.persistentModelID)

        let key = recorded.dayKey
        XCTAssertEqual(try SwiftDataTimelineRepository(modelContext: context).mergeDuplicateDayTimelines(), 1)
        store.refreshToday(force: true)
        let refresh = await store.reloadPreserving(dayKey: key, rehydrate: true)?.value
        XCTAssertEqual(refresh, .loaded)
        XCTAssertEqual(store.pagerDays.first?.places.count, 1)
        XCTAssertEqual(store.todayDay?.places.count, 1)
    }
}
