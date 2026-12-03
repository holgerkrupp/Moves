import Foundation
import SwiftData

/// Native store history guards a resumable source scan without writing derived
/// generation counters into synced history. No consumer deletes store history.
struct ExplorationSourceHistoryGuard: Codable, Sendable {
    var storeIdentifier: String?
    var validatedToken: DefaultHistoryToken?
    var validatedTransactionID: Int64?
    var targetToken: DefaultHistoryToken?
    var targetTransactionID: Int64?
    var transactionID: Int64?
    var changeIndex = 0
}

enum ExplorationSourceHistoryResult: Sendable {
    case valid
    case changed
    case pending
}

extension ExplorationPreparationSourceWorker {
    func beginSourceHistory(dayKey: String) throws -> ExplorationSourceHistoryGuard {
        let context = ModelContext(modelContainer)
        var day = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == dayKey })
        day.fetchLimit = 1
        var storeID = try context.fetch(day).first?.persistentModelID.storeIdentifier
        if storeID == nil {
            var anyDay = FetchDescriptor<DayTimeline>()
            anyDay.fetchLimit = 1
            storeID = try context.fetch(anyDay).first?.persistentModelID.storeIdentifier
        }
        let latest = try newestSourceTransaction(context: context, storeID: storeID)
        return ExplorationSourceHistoryGuard(storeIdentifier: storeID ?? latest?.storeIdentifier,
            validatedToken: latest?.token, validatedTransactionID: latest?.transactionIdentifier)
    }

    /// Process at most eight native transactions and a bounded total number of
    /// changes after checking the newest transaction and retained bookmark.
    /// DefaultStore exposes a transaction's changes as one array; the
    /// SDK controls that allocation, while this cursor bounds our processing.
    func advanceSourceHistory(
        _ state: inout ExplorationSourceHistoryGuard,
        dayKey: String,
        memberIDs: Set<PersistentIdentifier>,
        routeIDs: Set<UUID>,
        maximumChanges: Int = 256,
        deadline: ContinuousClock.Instant? = nil
    ) throws -> ExplorationSourceHistoryResult {
        try Task.checkCancellation()
        let context = ModelContext(modelContainer)
        var currentDay = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == dayKey })
        currentDay.fetchLimit = 1
        if let sourceStore = try context.fetch(currentDay).first?.persistentModelID.storeIdentifier {
            if let expected = state.storeIdentifier, expected != sourceStore { return .changed }
            state.storeIdentifier = sourceStore
        }
        let latest = try newestSourceTransaction(context: context, storeID: state.storeIdentifier)
        if let latest, let storeID = state.storeIdentifier, latest.storeIdentifier != storeID { return .changed }
        if let previous = state.validatedTransactionID {
            guard let latest, latest.transactionIdentifier >= previous else { return .changed }
            if latest.transactionIdentifier == previous {
                guard latest.token == state.validatedToken else { return .changed }
                state.targetToken = nil; state.targetTransactionID = nil
                state.transactionID = nil; state.changeIndex = 0
                return .valid
            }
            // Detect pruned/replaced history instead of trusting an old numeric
            // sequence position. A missing bookmark invalidates only this source.
            var bookmark = HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate {
                $0.transactionIdentifier == previous
            })
            bookmark.fetchLimit = 1
            guard let retained = try context.fetchHistory(bookmark).first(where: {
                state.storeIdentifier == nil || $0.storeIdentifier == state.storeIdentifier
            }),
                  retained.token == state.validatedToken else { return .changed }
        }
        guard let latest else { return .valid }
        if state.targetTransactionID == nil {
            state.targetTransactionID = latest.transactionIdentifier
            state.targetToken = latest.token
        }
        guard var target = state.targetTransactionID else { return .valid }
        var remaining = max(1, maximumChanges)
        let stopTime = ContinuousClock.now.advanced(by: .seconds(5))
        // Catch up faster than ordinary unrelated recording can append saves.
        // Both transaction and change limits remain fixed and resumable.
        for _ in 0..<8 {
            try Task.checkCancellation()
            if ContinuousClock.now >= stopTime { return .pending }
            if let deadline, ContinuousClock.now.advanced(by: .seconds(1)) >= deadline { return .pending }
            let lower = state.validatedTransactionID ?? -1
            var descriptor = HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate {
                $0.transactionIdentifier > lower && $0.transactionIdentifier <= target
            }, sortBy: [SortDescriptor(\.transactionIdentifier)])
            descriptor.fetchLimit = 1
            let transaction: DefaultHistoryTransaction
            do {
                guard let fetched = try context.fetchHistory(descriptor).first(where: {
                    state.storeIdentifier == nil || $0.storeIdentifier == state.storeIdentifier
                }) else { return .changed }
                transaction = fetched
            } catch SwiftDataError.historyTokenExpired { return .changed }
            if let pending = state.transactionID, pending != transaction.transactionIdentifier { return .changed }
            state.transactionID = transaction.transactionIdentifier
            guard state.changeIndex >= 0, state.changeIndex <= transaction.changes.count else { return .changed }
            let first = state.changeIndex
            let stop = min(transaction.changes.count, state.changeIndex + remaining)
            while state.changeIndex < stop {
                try Task.checkCancellation()
                if ContinuousClock.now >= stopTime { return .pending }
                if let deadline, ContinuousClock.now.advanced(by: .seconds(1)) >= deadline { return .pending }
                if try sourceChangeAffectsDay(transaction.changes[state.changeIndex], dayKey: dayKey,
                                             memberIDs: memberIDs, routeIDs: routeIDs, context: context) { return .changed }
                state.changeIndex += 1
            }
            remaining -= state.changeIndex - first
            guard state.changeIndex == transaction.changes.count else { return .pending }
            state.validatedToken = transaction.token
            state.validatedTransactionID = transaction.transactionIdentifier
            state.storeIdentifier = transaction.storeIdentifier
            state.transactionID = nil; state.changeIndex = 0
            if transaction.transactionIdentifier == target {
                state.targetToken = nil; state.targetTransactionID = nil
                if latest.transactionIdentifier == target { return .valid }
                target = latest.transactionIdentifier
                state.targetToken = latest.token; state.targetTransactionID = target
            }
            if remaining == 0 { return .pending }
        }
        return .pending
    }

    private func newestSourceTransaction(context: ModelContext, storeID: String?) throws -> DefaultHistoryTransaction? {
        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>(sortBy: [SortDescriptor(\.transactionIdentifier, order: .reverse)])
        descriptor.fetchLimit = 1
        // DefaultStore applies fetchLimit separately to each configured store.
        // storeIdentifier is exposed on transactions but is not a supported
        // predicate keypath, so select from the bounded per-store result here.
        return try context.fetchHistory(descriptor).first(where: { storeID == nil || $0.storeIdentifier == storeID })
    }

    private func sourceChangeAffectsDay(_ change: HistoryChange, dayKey: String,
                                       memberIDs: Set<PersistentIdentifier>, routeIDs: Set<UUID>,
                                       context: ModelContext) throws -> Bool {
        let id = change.changedPersistentIdentifier
        guard ["DayTimeline", "MoveSegment", "VisitPlace", "LocationSample"]
            .contains(String(id.entityName.split(separator: ".").last ?? "")) else { return false }
        if memberIDs.contains(id) { return true }
        // Deletions without retained routing values cannot safely be assigned
        // to another day. Rebuild the current source conservatively; unrelated
        // inserts and ordinary recording updates do not restart its scan.
        if case .delete = change { return true }
        switch String(id.entityName.split(separator: ".").last ?? "") {
        case "DayTimeline":
            var query = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.persistentModelID == id })
            query.fetchLimit = 1
            guard let day = try context.fetch(query).first else { return true }
            return day.dayKey == dayKey
        case "MoveSegment":
            if case .update(let update) = change,
               let moveUpdate = update as? DefaultHistoryUpdate<MoveSegment>,
               moveUpdate.updatedAttributes.contains(where: { $0 == \MoveSegment.dayTimeline }) { return true }
            var query = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.persistentModelID == id })
            query.fetchLimit = 1
            guard let move = try context.fetch(query).first else { return true }
            return routeIDs.contains(move.id) || move.dayTimeline?.dayKey == dayKey
        case "VisitPlace":
            if case .update(let update) = change,
               let visitUpdate = update as? DefaultHistoryUpdate<VisitPlace>,
               visitUpdate.updatedAttributes.contains(where: { $0 == \VisitPlace.dayTimeline }) { return true }
            var query = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.persistentModelID == id })
            query.fetchLimit = 1
            guard let place = try context.fetch(query).first else { return true }
            return place.dayTimeline?.dayKey == dayKey
        default:
            if case .update(let update) = change,
               let sampleUpdate = update as? DefaultHistoryUpdate<LocationSample>,
               sampleUpdate.updatedAttributes.contains(where: {
                   $0 == \LocationSample.moveSegment || $0 == \LocationSample.dayTimeline
               }) { return true }
            var query = FetchDescriptor<LocationSample>(predicate: #Predicate { $0.persistentModelID == id })
            query.fetchLimit = 1
            guard let sample = try context.fetch(query).first else { return true }
            return sample.dayTimeline?.dayKey == dayKey || sample.moveSegment.map { routeIDs.contains($0.id) } == true
        }
    }
}
