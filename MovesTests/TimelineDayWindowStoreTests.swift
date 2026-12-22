import Foundation
import SwiftData
import XCTest
@testable import Moves

final class TimelineDayWindowStoreTests: XCTestCase {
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

        XCTAssertEqual(try SwiftDataTimelineRepository(modelContext: context).mergeDuplicateDayTimelines(), 1)
        await store.reloadAfterMerge(dayKey: recorded.dayKey)
        XCTAssertEqual(store.pagerDays.first?.places.count, 1)
        XCTAssertEqual(store.todayDay?.places.count, 1)
    }
}
