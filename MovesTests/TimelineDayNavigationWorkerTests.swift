import Foundation
import SwiftData
import XCTest
@testable import Moves

final class TimelineDayNavigationWorkerTests: XCTestCase {
    @MainActor
    func testInitialTimelineLoadIsSharedAndTodaySelectionDoesNotStartFallbackQuery() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let todayStart = Calendar.current.startOfDay(for: .now)
        context.insert(DayTimeline(dayStart: todayStart))
        try context.save()

        let store = TimelineDayWindowStore()
        await store.loadInitial(using: context)
        XCTAssertTrue(store.selectLoadedDay(dayKey: DayTimeline.makeDayKey(for: todayStart)))
        await store.loadInitial(using: context)

        XCTAssertEqual(store.launchQueryCounts.initialRecentWindowFetches, 1)
        XCTAssertEqual(store.launchQueryCounts.explicitWindowReloads, 0)
        XCTAssertEqual(store.launchQueryCounts.loadedTodaySelections, 1)
    }

    @MainActor
    func testLaterSelectionInvalidatesAnOlderSuspendedDayLookup() async throws {
        let gate = TimelineDayNavigationRequestGate()
        let olderLookup = gate.begin()
        let continuationReady = expectation(description: "older lookup suspended")
        var resumeLookup: CheckedContinuation<Bool, Never>?
        let suspendedLookup = Task { @MainActor in
            await withCheckedContinuation { continuation in
                resumeLookup = continuation
                continuationReady.fulfill()
            }
        }

        await fulfillment(of: [continuationReady])
        let newerSelection = gate.begin()
        resumeLookup?.resume(returning: gate.isCurrent(olderLookup))

        let olderResult = await suspendedLookup.value
        XCTAssertFalse(olderResult)
        XCTAssertTrue(gate.isCurrent(newerSelection))
    }

    func testNavigationMetadataIsBoundedAndRelationshipFreeForLargeHistory() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let calendar = Calendar(identifier: .gregorian)
        let anchor = calendar.startOfDay(for: .now)
        for offset in 0..<10_000 {
            context.insert(DayTimeline(dayStart: calendar.date(byAdding: .day, value: -offset, to: anchor)!))
        }
        try context.save()

        let worker = TimelineDayNavigationWorker(modelContainer: container)
        let window = try await worker.recentWindow(limit: 5, sidebarLimit: 60)

        XCTAssertEqual(window.days.count, 5)
        XCTAssertEqual(window.days.first?.dayStart, calendar.date(byAdding: .day, value: -4, to: anchor))
        XCTAssertEqual(window.days.last?.dayStart, anchor)
        XCTAssertTrue(window.hasOlderDays)
        XCTAssertFalse(window.hasNewerDays)
        XCTAssertTrue(window.days.allSatisfy { $0.dayKey == DayTimeline.makeDayKey(for: $0.dayStart) })
    }

    /// A shorter window after a reload crashed the pager, which still pointed at page 4.
    func testWindowStaysFullWhenCenteredOnTheNewestOrOldestDay() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let calendar = Calendar(identifier: .gregorian)
        let anchor = calendar.startOfDay(for: .now)
        let dates = (0...10).map { calendar.date(byAdding: .day, value: -$0, to: anchor)! }
        for date in dates {
            context.insert(DayTimeline(dayStart: date))
        }
        try context.save()

        let worker = TimelineDayNavigationWorker(modelContainer: container)
        for (center, expected) in [
            (0, [4, 3, 2, 1, 0]),
            (1, [4, 3, 2, 1, 0]),
            (5, [7, 6, 5, 4, 3]),
            (9, [10, 9, 8, 7, 6]),
            (10, [10, 9, 8, 7, 6])
        ] {
            let window = try await worker.window(around: dates[center], limit: 5)
            XCTAssertEqual(window.days.map(\.dayStart), expected.map { dates[$0] }, "centered on \(center)")
        }
    }

    func testDateJumpWindowChoosesNearestStoredDayAndIsBounded() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let calendar = Calendar(identifier: .gregorian)
        let anchor = calendar.startOfDay(for: .now)
        for offset in 0...10 {
            context.insert(DayTimeline(dayStart: calendar.date(byAdding: .day, value: -offset, to: anchor)!))
        }
        try context.save()

        let worker = TimelineDayNavigationWorker(modelContainer: container)
        let near = calendar.date(byAdding: .day, value: -5, to: anchor)!
        let maybeCenter = try await worker.nearestDay(to: near)
        let center = try XCTUnwrap(maybeCenter)
        let window = try await worker.window(around: center.dayStart, limit: 5)

        XCTAssertEqual(center.dayStart, calendar.date(byAdding: .day, value: -5, to: anchor))
        XCTAssertEqual(window.days.count, 5)
        XCTAssertTrue(window.hasOlderDays)
        XCTAssertTrue(window.hasNewerDays)
    }
}
