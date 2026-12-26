import Foundation
import SwiftData

/// The small, relationship-free portion of a day needed to navigate the timeline.
/// It is safe to return from the navigation model actor and does not fault in a day's
/// places, moves, or location samples.
struct TimelineDayNavigationMetadata: Sendable, Equatable, Identifiable {
    let dayKey: String
    let dayStart: Date

    var id: String { dayKey }
}

struct TimelineDayNavigationWindow: Sendable, Equatable {
    let days: [TimelineDayNavigationMetadata]
    let hasOlderDays: Bool
    let hasNewerDays: Bool
}

struct TimelineDayNavigationRecentResult: Sendable, Equatable {
    let window: TimelineDayNavigationWindow
    let recentDays: [TimelineDayNavigationMetadata]
}

struct TimelineDayNavigationSelection: Sendable {
    let selectedDayKey: String
    let window: TimelineDayNavigationWindow
}

/// Invalidates asynchronous date/ID lookup chains as soon as a newer selection starts.
@MainActor
final class TimelineDayNavigationRequestGate {
    struct Token: Equatable, Sendable {
        fileprivate let generation: UInt64
    }

    private var generation: UInt64 = 0

    @discardableResult
    func begin() -> Token {
        generation &+= 1
        return Token(generation: generation)
    }

    func isCurrent(_ token: Token) -> Bool { token.generation == generation }
}

/// SwiftData runs a model actor's queries on the thread that calls it, and a
/// worker created on the main thread returns to it. View code must therefore
/// create its workers with `makeBackgroundWorker` and call them through
/// `inBackground`, or the queries block the UI.
func inBackground<Value: Sendable>(
    priority: TaskPriority = .userInitiated,
    _ work: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let task = Task.detached(priority: priority, operation: work)
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}

func inBackground<Value: Sendable>(
    priority: TaskPriority = .userInitiated,
    _ work: @escaping @Sendable () async -> Value
) async -> Value {
    let task = Task.detached(priority: priority, operation: work)
    return await withTaskCancellationHandler {
        await task.value
    } onCancel: {
        task.cancel()
    }
}

/// Runs `work` off the main thread with its own copies of the days, for work that reads
/// whole days such as exports. Pass `nil` for every day.
func withBackgroundDays<Value: Sendable>(
    dayKeys: [String]?,
    in container: ModelContainer,
    _ work: @escaping @Sendable ([DayTimeline]) -> Value
) async throws -> Value {
    try await inBackground {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var descriptor = FetchDescriptor<DayTimeline>(sortBy: [SortDescriptor(\.dayStart)])
        if let dayKeys {
            descriptor.predicate = #Predicate { dayKeys.contains($0.dayKey) }
        }
        return work(try context.fetch(descriptor))
    }
}

/// Counted by the store, because loading a long history just to count it takes seconds.
struct TimelineRecordCounts: Sendable {
    let recordedDays: Int
    let moves: Int
    let samples: Int
    let importedMoves: Int
    let importedSamples: Int

    init(container: ModelContainer) throws {
        let context = ModelContext(container)
        let fileImport = LocationSampleSource.fileRouteImport.rawValue
        // The store cannot test a relationship with `isEmpty`, but it can look for any member.
        let withPlaces = #Predicate<DayTimeline> { $0.placesStorage?.contains { $0.latitude > -1000 } == true }
        let withMoves = #Predicate<DayTimeline> { $0.movesStorage?.contains { $0.distanceMeters > -1 } == true }
        let withSamples = #Predicate<DayTimeline> { $0.samplesStorage?.contains { $0.latitude > -1000 } == true }
        var days = Set<PersistentIdentifier>()
        for predicate in [withPlaces, withMoves, withSamples] {
            days.formUnion(try context.fetchIdentifiers(FetchDescriptor(predicate: predicate)))
        }
        recordedDays = days.count
        moves = try context.fetchCount(FetchDescriptor<MoveSegment>())
        samples = try context.fetchCount(FetchDescriptor<LocationSample>())
        importedMoves = try context.fetchCount(FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.importedRouteData != nil }))
        importedSamples = try context.fetchCount(FetchDescriptor<LocationSample>(predicate: #Predicate {
            $0.sourceRawValue == fileImport
        }))
    }
}

func makeBackgroundWorker<Worker: Sendable>(
    priority: TaskPriority = .userInitiated,
    _ make: @escaping @Sendable () -> Worker
) async -> Worker {
    await Task.detached(priority: priority) { make() }.value
}

/// Runs the bounded day-index queries away from the UI executor. Full day content is
/// loaded by TimelineDayPresentationWorker only after the selected page is presented.
@ModelActor
actor TimelineDayNavigationWorker {
    func newestDays(limit: Int) throws -> [TimelineDayNavigationMetadata] {
        var descriptor = FetchDescriptor<DayTimeline>(
            sortBy: [SortDescriptor(\.dayStart, order: .reverse)]
        )
        descriptor.fetchLimit = max(0, limit)
        return try modelContext.fetch(descriptor).map(TimelineDayNavigationMetadata.init)
    }

    func day(dayKey: String) throws -> TimelineDayNavigationMetadata? {
        var descriptor = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == dayKey })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first.map(TimelineDayNavigationMetadata.init)
    }

    func day(containingPlaceID placeID: UUID) throws -> TimelineDayNavigationMetadata? {
        var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == placeID })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first?.dayTimeline.map(TimelineDayNavigationMetadata.init)
    }

    func nearestDay(to date: Date) throws -> TimelineDayNavigationMetadata? {
        var before = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { $0.dayStart <= date },
            sortBy: [SortDescriptor(\.dayStart, order: .reverse)]
        )
        before.fetchLimit = 1
        var after = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { $0.dayStart > date },
            sortBy: [SortDescriptor(\.dayStart, order: .forward)]
        )
        after.fetchLimit = 1
        return try (modelContext.fetch(before) + modelContext.fetch(after))
            .min { abs($0.dayStart.timeIntervalSince(date)) < abs($1.dayStart.timeIntervalSince(date)) }
            .map(TimelineDayNavigationMetadata.init)
    }

    func window(around date: Date, limit: Int) throws -> TimelineDayNavigationWindow {
        var center = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayStart == date })
        center.fetchLimit = 1
        return try window(near: date, center: modelContext.fetch(center).first.map(TimelineDayNavigationMetadata.init), limit: limit)
    }

    func window(centeredOn center: TimelineDayNavigationMetadata, limit: Int) throws -> TimelineDayNavigationWindow {
        try window(near: center.dayStart, center: center, limit: limit)
    }

    private func window(near date: Date, center: TimelineDayNavigationMetadata?, limit: Int) throws -> TimelineDayNavigationWindow {
        // Either side may fill the whole window: a window that shrinks near the
        // newest or oldest day leaves the pager scrolled past its last page.
        // A fetch limit of 0 means unlimited, hence the lower bound.
        let neighborCount = max(1, limit - 1)
        var older = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { $0.dayStart < date },
            sortBy: [SortDescriptor(\.dayStart, order: .reverse)]
        )
        older.fetchLimit = neighborCount
        var newer = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { $0.dayStart > date },
            sortBy: [SortDescriptor(\.dayStart, order: .forward)]
        )
        newer.fetchLimit = neighborCount
        let allOlderRows = try modelContext.fetch(older)
        let allNewerRows = try modelContext.fetch(newer)
        let slots = max(0, limit - 1)
        let newerCount = min(allNewerRows.count, slots - min(allOlderRows.count, limit / 2))
        let olderRows = allOlderRows.prefix(slots - newerCount).reversed()
        let newerRows = allNewerRows.prefix(newerCount)
        let days = olderRows.map(TimelineDayNavigationMetadata.init)
            + (center.map { [$0] } ?? []) + newerRows.map(TimelineDayNavigationMetadata.init)
        let firstDate = days.first?.dayStart
        let lastDate = days.last?.dayStart
        return TimelineDayNavigationWindow(
            days: days,
            hasOlderDays: try firstDate.map(hasDay(olderThan:)) ?? false,
            hasNewerDays: try lastDate.map(hasDay(newerThan:)) ?? false
        )
    }

    func neighbor(of date: Date, older: Bool) throws -> TimelineDayNavigationMetadata? {
        let predicate: Predicate<DayTimeline> = older
            ? #Predicate { $0.dayStart < date }
            : #Predicate { $0.dayStart > date }
        var descriptor = FetchDescriptor(predicate: predicate, sortBy: [
            SortDescriptor(\DayTimeline.dayStart, order: older ? .reverse : .forward)
        ])
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first.map(TimelineDayNavigationMetadata.init)
    }

    func adjacentPage(to date: Date, older: Bool) throws -> (day: TimelineDayNavigationMetadata, hasMore: Bool)? {
        guard let day = try neighbor(of: date, older: older) else { return nil }
        let hasMore = try older ? hasDay(olderThan: day.dayStart) : hasDay(newerThan: day.dayStart)
        return (day, hasMore)
    }

    func selection(dayKey: String, knownDay: TimelineDayNavigationMetadata? = nil, limit: Int) throws -> TimelineDayNavigationSelection? {
        try selection(center: knownDay ?? day(dayKey: dayKey), limit: limit)
    }

    func selection(date: Date, limit: Int) throws -> TimelineDayNavigationSelection? {
        try selection(center: day(dayKey: DayTimeline.makeDayKey(for: date)) ?? nearestDay(to: date), limit: limit)
    }

    func selection(placeID: UUID, limit: Int) throws -> TimelineDayNavigationSelection? {
        try selection(center: day(containingPlaceID: placeID), limit: limit)
    }

    private func selection(center: TimelineDayNavigationMetadata?, limit: Int) throws -> TimelineDayNavigationSelection? {
        guard let center else { return nil }
        return try TimelineDayNavigationSelection(
            selectedDayKey: center.dayKey,
            window: window(centeredOn: center, limit: limit)
        )
    }

    func preservingWindow(dayKey: String?, limit: Int, sidebarLimit: Int) throws -> TimelineDayNavigationRecentResult {
        let recent = try recentWindowAndDays(limit: limit, sidebarLimit: sidebarLimit)
        if recent.window.days.contains(where: { $0.dayKey == dayKey }) { return recent }
        if let dayKey, let center = try day(dayKey: dayKey) {
            return try TimelineDayNavigationRecentResult(
                window: window(centeredOn: center, limit: limit),
                recentDays: recent.recentDays
            )
        }
        return recent
    }

    func recentWindow(limit: Int, sidebarLimit: Int) throws -> TimelineDayNavigationWindow {
        try recentWindowAndDays(limit: limit, sidebarLimit: sidebarLimit).window
    }

    func recentWindowAndDays(limit: Int, sidebarLimit: Int) throws -> TimelineDayNavigationRecentResult {
        let days = try newestDays(limit: sidebarLimit)
        let pager = Array(days.prefix(max(0, limit)).reversed())
        guard let first = pager.first, let last = pager.last else {
            return TimelineDayNavigationRecentResult(
                window: TimelineDayNavigationWindow(days: pager, hasOlderDays: false, hasNewerDays: false),
                recentDays: days
            )
        }
        return TimelineDayNavigationRecentResult(
            window: TimelineDayNavigationWindow(
                days: pager,
                hasOlderDays: try hasDay(olderThan: first.dayStart),
                hasNewerDays: try hasDay(newerThan: last.dayStart)
            ),
            recentDays: days
        )
    }

    private func hasDay(olderThan date: Date) throws -> Bool {
        var descriptor = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayStart < date })
        descriptor.fetchLimit = 1
        return try !modelContext.fetch(descriptor).isEmpty
    }

    private func hasDay(newerThan date: Date) throws -> Bool {
        var descriptor = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayStart > date })
        descriptor.fetchLimit = 1
        return try !modelContext.fetch(descriptor).isEmpty
    }
}

extension TimelineDayNavigationMetadata {
    init(_ day: DayTimeline) {
        dayKey = day.dayKey
        dayStart = day.dayStart
    }
}
