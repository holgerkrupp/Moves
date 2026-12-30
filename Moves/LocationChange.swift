import Foundation
import Combine
import CoreLocation
import CoreMotion
import MapKit
import SwiftData
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

@MainActor
protocol LocationCaptureService: AnyObject {
    func start() async
    func requestTrackingAuthorization()
    func enableTemporaryRouteTracking(duration: TemporaryRouteTrackingDuration)
    func updateTemporaryRouteTrackingAutoStopRules(
        stopsAtFiftyPercentBattery: Bool,
        stopsInLowPowerMode: Bool
    )
    func disableTemporaryRouteTracking()
    func stop()
    func refreshHistoricalBackfill() async
}

enum TemporaryRouteTrackingDuration: String, CaseIterable, Identifiable {
    case thirtyMinutes
    case oneHour
    case twoHours
    case fourHours
    case endOfDay

    var id: String { rawValue }

    var title: String {
        guard let timeInterval else { return String(localized: "Until end of day") }
        return DurationFormatter.wideText(for: timeInterval)
    }

    var availabilityText: String {
        guard timeInterval != nil else { return String(localized: "until the end of today") }
        return String(localized: "for \(title)")
    }

    var timeInterval: TimeInterval? {
        switch self {
        case .thirtyMinutes:
            return 30 * 60
        case .oneHour:
            return 60 * 60
        case .twoHours:
            return 2 * 60 * 60
        case .fourHours:
            return 4 * 60 * 60
        case .endOfDay:
            return nil
        }
    }

    func endDate(from startDate: Date, calendar: Calendar = .autoupdatingCurrent) -> Date {
        switch self {
        case .thirtyMinutes:
            return startDate.addingTimeInterval(30 * 60)
        case .oneHour:
            return startDate.addingTimeInterval(60 * 60)
        case .twoHours:
            return startDate.addingTimeInterval(2 * 60 * 60)
        case .fourHours:
            return startDate.addingTimeInterval(4 * 60 * 60)
        case .endOfDay:
            let startOfDay = calendar.startOfDay(for: startDate)
            return calendar.date(byAdding: .day, value: 1, to: startOfDay) ?? startOfDay.addingTimeInterval(24 * 60 * 60)
        }
    }
}

enum TemporaryRouteTrackingStopNotificationPermissionResult: Equatable {
    case enabled
    case needsSettings
}

protocol MotionClassifier {
    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode
    func stepCount(start: Date, end: Date) async -> Int?
    func pedometerStats(start: Date, end: Date) async -> (steps: Int?, distanceMeters: Double?)
    func activityIntervals(from start: Date, to end: Date) async -> [MotionActivityInterval]
}

extension MotionClassifier {
    func activityIntervals(from start: Date, to end: Date) async -> [MotionActivityInterval] { [] }

    func pedometerStats(start: Date, end: Date) async -> (steps: Int?, distanceMeters: Double?) {
        (await stepCount(start: start, end: end), nil)
    }
}

@MainActor
protocol TimelineAssembler {
    func ingestVisit(_ visit: CLVisit) async
    func ingestLocations(_ locations: [CLLocation], source: LocationSampleSource)
    func fillVisitGaps(onDayWithKey dayKey: String) async -> Int
    func reconstructDay(onDayWithKey dayKey: String, replacingExisting: Bool) async throws -> Int
    var reconstructionDiagnostics: String { get }
    var reconstructionHasProvisionalModes: Bool { get }
    func flushPendingChanges()
    func finishRouteTracking(from start: Date?, through end: Date) async
}

@MainActor
protocol InferredMoveRouteMatchingScheduler: AnyObject {
    func scheduleRouteMatching(for move: MoveSegment)
    func scheduleRouteMatching(for request: InferredMoveRouteMatchRequest)
    func schedulePendingRouteMatches(limit: Int)
}

extension InferredMoveRouteMatchingScheduler {
    func scheduleRouteMatching(for request: InferredMoveRouteMatchRequest) {}
}

enum VisitGapFillingSettings {
    static let isEnabledKey = "Moves.visitGapFilling.isEnabled"
    static let defaultIsEnabled = true

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        guard userDefaults.object(forKey: isEnabledKey) != nil else {
            return defaultIsEnabled
        }
        return userDefaults.bool(forKey: isEnabledKey)
    }
}

enum MotionRouteTrackingSettings {
    static let isEnabledKey = "Moves.motionRouteTracking.isEnabled"
    static let defaultIsEnabled = true

    static func isEnabled(userDefaults: UserDefaults = .standard) -> Bool {
        guard userDefaults.object(forKey: isEnabledKey) != nil else { return defaultIsEnabled }
        return userDefaults.bool(forKey: isEnabledKey)
    }

    static func canObserveMovement(
        backgroundListeningEnabled: Bool,
        authorizationStatus: CLAuthorizationStatus,
        userDefaults: UserDefaults
    ) -> Bool {
        backgroundListeningEnabled && isEnabled(userDefaults: userDefaults)
            && (authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse)
    }

    static func keepsPassiveUpdatesAvailable(
        backgroundListeningEnabled: Bool,
        authorizationStatus: CLAuthorizationStatus,
        userDefaults: UserDefaults
    ) -> Bool {
        authorizationStatus == .authorizedAlways
            && canObserveMovement(
                backgroundListeningEnabled: backgroundListeningEnabled,
                authorizationStatus: authorizationStatus,
                userDefaults: userDefaults
            )
    }
}

/// Decisions for Real Route Tracking that do not depend on Core Location state.
enum RouteTrackingFixRules {
    static let minimumDistance: CLLocationDistance = 10
    static let minimumWalkingDuration: TimeInterval = 30

    /// Faster than running, from a fresh and trustworthy GPS speed.
    static func indicatesDriving(_ location: CLLocation, now: Date = .now) -> Bool {
        location.speed >= 7
            && location.speedAccuracy >= 0 && location.speedAccuracy <= 5
            && location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= 100
            && abs(now.timeIntervalSince(location.timestamp)) <= 30
    }

    static func isWalkingCandidate(_ location: CLLocation, now: Date) -> Bool {
        (0...30).contains(now.timeIntervalSince(location.timestamp))
            && hasWalkingSpeed(location)
    }

    static func confirmsWalking(from first: CLLocation, to latest: CLLocation, now: Date) -> Bool {
        let elapsed = latest.timestamp.timeIntervalSince(first.timestamp)
        guard (minimumWalkingDuration...180).contains(elapsed), hasWalkingSpeed(first),
              isWalkingCandidate(latest, now: now) else { return false }
        let displacement = latest.distance(from: first)
        return displacement > first.horizontalAccuracy + latest.horizontalAccuracy
            && (0.35...3.0).contains(displacement / elapsed)
    }

    private static func hasWalkingSpeed(_ location: CLLocation) -> Bool {
        (0.6...2.5).contains(location.speed)
            && (0...min(1, location.speed)).contains(location.speedAccuracy)
            && (0...30).contains(location.horizontalAccuracy)
    }

    /// Core Location runs without a distance filter during a session, because iOS may suspend
    /// Moves otherwise. This keeps the saved route as compact as the filter did, plus one
    /// fix a minute while staying put, which shows that and when the stay happened.
    static func thinned(_ locations: [CLLocation], after last: CLLocation?) -> [CLLocation] {
        var last = last
        return locations.filter { location in
            if let previous = last, location.distance(from: previous) < minimumDistance,
               abs(location.timestamp.timeIntervalSince(previous.timestamp)) < 60 { return false }
            last = location
            return true
        }
    }
}

/// Watches live CoreMotion activity and calls `onSustainedMovement` once the
/// device has been walking, running, cycling or driving for `minimumDuration`. Updates are
/// only delivered while Moves is running, so this is best effort.
@MainActor
final class MotionMovementWatcher {
    private let activityManager = CMMotionActivityManager()
    private static let minimumDuration: TimeInterval = 30
    private let onSustainedMovement: @MainActor () -> Void
    private var confirmationTask: Task<Void, Never>?
    private var observationID: UUID?
    private var lastActivityStartDate: Date?

    init(onSustainedMovement: @escaping @MainActor () -> Void) {
        self.onSustainedMovement = onSustainedMovement
    }

    func start() {
        guard observationID == nil, CMMotionActivityManager.isActivityAvailable(),
              CMMotionActivityManager.authorizationStatus() != .denied,
              CMMotionActivityManager.authorizationStatus() != .restricted else { return }
        let observationID = UUID()
        self.observationID = observationID
        activityManager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let activity else { return }
            let isMoving = (activity.walking || activity.running || activity.cycling || activity.automotive)
                && !activity.stationary
                && activity.confidence != .low
            let startDate = activity.startDate
            Task { @MainActor in
                guard let self, self.observationID == observationID else { return }
                self.handle(isMoving: isMoving, startDate: startDate)
            }
        }
    }

    func stop() {
        guard observationID != nil else { return }
        activityManager.stopActivityUpdates()
        confirmationTask?.cancel()
        confirmationTask = nil
        observationID = nil
        lastActivityStartDate = nil
    }

    static func remainingConfirmationDelay(startDate: Date, now: Date) -> TimeInterval {
        max(0, minimumDuration - max(0, now.timeIntervalSince(startDate)))
    }

    private func handle(isMoving: Bool, startDate: Date) {
        if let lastActivityStartDate, startDate < lastActivityStartDate { return }
        lastActivityStartDate = startDate
        guard isMoving else {
            confirmationTask?.cancel()
            confirmationTask = nil
            return
        }
        guard confirmationTask == nil else { return }
        // The live API reports the current activity, including on resumption.
        let now = Date.now
        let delay = Self.remainingConfirmationDelay(startDate: startDate, now: now)
        guard delay > 0 else {
            onSustainedMovement()
            return
        }
        let confirmsAt = now.addingTimeInterval(delay)
        confirmationTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.confirmationTask = nil
            // An expired timer can wake before the current activity after suspension.
            guard Date.now.timeIntervalSince(confirmsAt) <= Self.minimumDuration else { return }
            self.onSustainedMovement()
        }
    }
}

final class CoreMotionTransportClassifier: MotionClassifier {
    private let activityManager = CMMotionActivityManager()
    private let pedometer = CMPedometer()

    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode {
        guard end > start else { return .unknown }
        return TransportEvidenceResolver.resolve(
            motion: await activityIntervals(from: start, to: end), locations: locations, start: start, end: end
        ).mode
    }

    func activityIntervals(from start: Date, to end: Date) async -> [MotionActivityInterval] {
        guard CMMotionActivityManager.isActivityAvailable(), end > start,
              let queried = await queryActivities(from: start, to: end) else { return [] }
        let activities = queried.sorted { $0.startDate < $1.startDate }
        return activities.indices.compactMap { index in
            let activity = activities[index]
            let intervalStart = max(start, activity.startDate)
            let intervalEnd = min(end, index + 1 < activities.count ? activities[index + 1].startDate : end)
            guard intervalEnd > intervalStart else { return nil }
            return MotionActivityInterval(startDate: intervalStart, endDate: intervalEnd,
                                          mode: Self.mode(for: activity), confidence: confidenceWeight(for: activity.confidence))
        }
    }

    func stepCount(start: Date, end: Date) async -> Int? {
        await pedometerStats(start: start, end: end).steps
    }

    func pedometerStats(start: Date, end: Date) async -> (steps: Int?, distanceMeters: Double?) {
        guard CMPedometer.isStepCountingAvailable(), end > start else {
            return (nil, nil)
        }

        return await withCheckedContinuation { continuation in
            pedometer.queryPedometerData(from: start, to: end) { data, error in
                guard error == nil, let data else {
                    continuation.resume(returning: (nil, nil))
                    return
                }
                let distance = (data.distance?.doubleValue).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                continuation.resume(returning: (data.numberOfSteps.intValue, distance))
            }
        }
    }

    private func queryActivities(from start: Date, to end: Date) async -> [CMMotionActivity]? {
        guard end > start else { return nil }

        return await withCheckedContinuation { continuation in
            activityManager.queryActivityStarting(from: start, to: end, to: .main) { activities, error in
                guard error == nil else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: activities)
            }
        }
    }

    private func confidenceWeight(for confidence: CMMotionActivityConfidence) -> Int {
        switch confidence {
        case .high: return 3
        case .medium: return 2
        case .low: return 1
        @unknown default: return 1
        }
    }

    private static func mode(for activity: CMMotionActivity) -> TransportMode {
        if activity.automotive { return .automotive }
        if activity.cycling { return .cycling }
        if activity.running { return .running }
        if activity.walking { return .walking }
        if activity.stationary { return .stationary }
        return .unknown
    }
}

@MainActor
final class DefaultTimelineAssembler: TimelineAssembler {
    private static let liveSampleSaveBatchSize = 128
    private static let liveSampleSaveDebounce: Duration = .seconds(2)
    private static let maximumRouteSaveDelay: Duration = .seconds(15)

    private let repository: TimelineRepository
    private let motionClassifier: MotionClassifier
    private let placeNameResolver: PlaceNameResolver
    private let automaticallyFillsVisitGaps: () -> Bool
    private let routeMatchingScheduler: InferredMoveRouteMatchingScheduler?
    private let sampleReconciliation: LocationSampleReconciliation
    private(set) var reconstructionDiagnostics = "Journey reconstruction v2: not run this session"
    private(set) var reconstructionHasProvisionalModes = false
    private var pendingLiveSampleCount = 0
    private var pendingLiveDayKeys = Set<String>()
    private var unsavedOrdinaryDayKeys = Set<String>()
    private var unsavedRouteDayKeys = Set<String>()
    private var pendingLiveSampleSaveTask: Task<Void, Never>?
    private var routeSaveDeadline: ContinuousClock.Instant?
    private let reconciliationClock = ContinuousClock()
    private let routeReconciliationInterval: Duration
    private var reconciliationTask: Task<Void, Never>?
    private var scheduledReconciliationAt: ContinuousClock.Instant?
    private var lastOrdinaryReconciliationAt: ContinuousClock.Instant?
    private var ordinaryReconciliationAt: ContinuousClock.Instant?
    private var routeReconciliationAt: ContinuousClock.Instant?
    private var ordinaryDayKeys = Set<String>()
    private var routeDayKeys = Set<String>()
    private var routeSessionDayKeys = Set<String>()
    private var finalRouteDayKeys = Set<String>()
    private var finalRouteWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReconstructing = false
    private var reconstructionWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastMotionArchiveAt: Date?
    private var didRemovePlaceholderNames = false
    private(set) var stayNamingTask: Task<Void, Never>?

    init(
        repository: TimelineRepository,
        motionClassifier: MotionClassifier,
        placeNameResolver: PlaceNameResolver,
        routeMatchingScheduler: InferredMoveRouteMatchingScheduler? = nil,
        routeReconciliationInterval: Duration = .seconds(120),
        automaticallyFillsVisitGaps: @escaping () -> Bool = {
            VisitGapFillingSettings.isEnabled()
        }
    ) {
        self.repository = repository
        self.motionClassifier = motionClassifier
        self.placeNameResolver = placeNameResolver
        self.routeMatchingScheduler = routeMatchingScheduler
        self.sampleReconciliation = LocationSampleReconciliation()
        self.automaticallyFillsVisitGaps = automaticallyFillsVisitGaps
        self.routeReconciliationInterval = routeReconciliationInterval
    }

    func ingestLocations(_ locations: [CLLocation], source: LocationSampleSource) {
        guard !locations.isEmpty else { return }

        do {
            let shouldPersistImmediately: Bool = {
                switch source {
                case .visit, .significantChange, .watchSignificantChange,
                     .launchBackfill, .authorizationGrant:
                    return true
                case .manualPreciseCapture, .routeTracking, .watchRouteTracking,
                     .timelineOpen, .fileRouteImport, .healthWorkoutRoute:
                    return false
                }
            }()
            let insertedSamples = try repository.appendSamples(
                from: locations,
                source: source,
                saveImmediately: shouldPersistImmediately
            )
            pendingLiveSampleCount += locations.count
            pendingLiveDayKeys.formUnion(
                locations.map { DayTimeline.makeDayKey(for: $0.timestamp) }
            )
            for sample in insertedSamples {
                let dayKey = sample.dayTimeline?.dayKey ?? DayTimeline.makeDayKey(for: sample.timestamp)
                switch sample.source {
                case .routeTracking where source == .routeTracking:
                    unsavedRouteDayKeys.insert(dayKey)
                case .routeTracking, .watchRouteTracking, .fileRouteImport, .healthWorkoutRoute, .manualPreciseCapture:
                    break
                default:
                    unsavedOrdinaryDayKeys.insert(dayKey)
                }
            }

            let now = reconciliationClock.now
            if !unsavedRouteDayKeys.isEmpty, routeSaveDeadline == nil {
                routeSaveDeadline = now.advanced(by: Self.maximumRouteSaveDelay)
            }
            if shouldPersistImmediately || pendingLiveSampleCount >= Self.liveSampleSaveBatchSize
                || routeSaveDeadline.map({ $0 <= now }) == true {
                try flushPendingLiveSamples()
            } else {
                schedulePendingLiveSampleSave()
            }
        } catch {
            print("Failed to persist location samples: \(error.localizedDescription)")
        }
    }

    func ingestVisit(_ visit: CLVisit) async {
        do {
            // Visits can be delivered immediately after a location callback. Commit the
            // pending sample batch first so relationship/fetch work sees a stable timeline.
            try flushPendingLiveSamples()
            let visitPlace = try repository.addOrUpdateVisit(from: visit)
            await fillAutomaticPlaceLabelIfNeeded(for: visitPlace)

            guard automaticallyFillsVisitGaps() else {
                try repository.saveIfNeeded()
                ExplorationIncrementalHooks.enqueueLiveDay(DayTimeline.makeDayKey(for: visit.arrivalDate))
                return
            }

            let dayKey = DayTimeline.makeDayKey(for: visitPlace.arrivalDate)
            // Keep the visit even if iOS suspends Moves during the replay.
            try repository.saveIfNeeded()
            if try await reconstructDay(onDayWithKey: dayKey, replacingExisting: false, minimumFixes: 2) != nil {
                // Zero changes also means idempotent or protected history;
                // never create a broad legacy gap over segmented evidence.
                return
            }
            let normalizedArrival = visitPlace.arrivalDate
            guard
                let previousPlace = try repository.latestPlace(
                    before: normalizedArrival,
                    excluding: visitPlace.id
                )
            else {
                try repository.saveIfNeeded()
                ExplorationIncrementalHooks.enqueueLiveDay(DayTimeline.makeDayKey(for: visit.arrivalDate))
                return
            }

            _ = try await fillGap(from: previousPlace, to: visitPlace)
            try repository.saveIfNeeded()
            ExplorationIncrementalHooks.enqueueLiveDay(DayTimeline.makeDayKey(for: visit.arrivalDate))
        } catch {
            print("Failed to build timeline segment: \(error.localizedDescription)")
        }
    }

    func fillVisitGaps(onDayWithKey dayKey: String) async -> Int {
        do {
            if let changed = try await reconstructDay(onDayWithKey: dayKey, replacingExisting: false, minimumFixes: 2) {
                return changed
            }
            let places = try repository.placesForGapFilling(onDayWithKey: dayKey)
            var filled = 0
            for (startPlace, endPlace) in zip(places, places.dropFirst()) {
                if try await fillGap(from: startPlace, to: endPlace) { filled += 1 }
            }
            try repository.saveIfNeeded()
            if filled > 0 { publishReconstructionChanges(dayKeys: [dayKey]) }
            return filled
        } catch {
            print("Failed to fill visit gaps: \(error.localizedDescription)")
            return 0
        }
    }

    func reconstructDay(onDayWithKey dayKey: String, replacingExisting: Bool) async throws -> Int {
        try await reconstructDay(onDayWithKey: dayKey, replacingExisting: replacingExisting, minimumFixes: 0) ?? 0
    }

    /// Returns `nil` when the day has fewer fixes than `minimumFixes`.
    private func reconstructDay(
        onDayWithKey dayKey: String, replacingExisting: Bool, minimumFixes: Int
    ) async throws -> Int? {
        // A capture or manual rebuild may arrive while Core Motion is suspended
        // in another replay. Take the next snapshot only after that replay saves.
        if isReconstructing {
            await withCheckedContinuation { reconstructionWaiters.append($0) }
        } else {
            isReconstructing = true
        }
        defer {
            if reconstructionWaiters.isEmpty {
                isReconstructing = false
            } else {
                reconstructionWaiters.removeFirst().resume()
            }
        }
        // Looking up names needs the network, so nothing waits for it.
        defer { nameInferredStays(onDayWithKey: dayKey) }
        do {
            return try await replayDay(dayKey, replacingExisting: replacingExisting, minimumFixes: minimumFixes)
        } catch JourneyReconstructionError.staleEvidence {
            // An edit or a visit was saved meanwhile. Start again from it.
            return try await replayDay(dayKey, replacingExisting: replacingExisting, minimumFixes: minimumFixes)
        }
    }

    /// Reads and writes the day in the background: a day can hold thousands of fixes.
    private func replayDay(_ dayKey: String, replacingExisting: Bool, minimumFixes: Int) async throws -> Int? {
        try Task.checkCancellation()
        try flushPendingLiveSamples()
        let (samples, visits) = try await repository.inBackground { repository in
            let evidence = try repository.journeyEvidence(onDayWithKey: dayKey)
            return (evidence.samples.map(TimelineSampleSnapshot.init), evidence.visits.map(TimelinePlaceSnapshot.init))
        }
        guard samples.count >= minimumFixes else { return nil }
        let windows = await sampleReconciliation.reconstruct(
            snapshots: samples, visits: visits, motionClassifier: motionClassifier,
            allowsMotorizedRetry: replacingExisting,
            motionArchive: { [repository] observed, start, end in
                try await repository.inBackground { try $0.motionEvidence(recording: observed, from: start, to: end) }
            }
        )
        try Task.checkCancellation()
        reconstructionHasProvisionalModes = windows.contains { $0.kind == .movement && $0.confidence == .weak }
        let sources = Dictionary(grouping: samples, by: \.sourceRawValue)
            .map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: ",")
        let coarse = samples.filter { $0.horizontalAccuracy > 250 }.count
        let unavailable = samples.filter { $0.horizontalAccuracy < 0 }.count
        let kinds = Dictionary(grouping: windows, by: { String(describing: $0.kind) })
            .map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: ",")
        let modes = Dictionary(grouping: windows, by: { $0.transportMode.rawValue })
            .map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: ",")
        let weak = windows.filter { $0.confidence == .weak }.count
        reconstructionDiagnostics = "Journey reconstruction v2: fixes=\(samples.count), sources=[\(sources)], coarse=\(coarse), unavailable=\(unavailable), windows=[\(kinds)], modes=[\(modes)], weak=\(weak)"
        let decisions = windows.compactMap(\.evidence)
        if !decisions.isEmpty {
            // Aggregates only: no coordinates or place names.
            let decisionSources = Dictionary(grouping: decisions, by: \.source.rawValue)
                .map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: ",")
            let coverage = decisions.reduce(0) { $0 + $1.motionCoverage } / Double(decisions.count)
            let excluded = decisions.reduce(0) { $0 + $1.excludedSpeedCount }
            reconstructionDiagnostics += ", evidence=[\(decisionSources)], motionCoverage=\(Int(coverage * 100))%, excludedSpeeds=\(excluded)"
        }
        let (changedCount, requests) = try await repository.inBackground { repository in
            let changed = try repository.reconcileJourney(
                windows: windows, onDayWithKey: dayKey, replacingExisting: replacingExisting
            )
            return (changed.count, changed.compactMap { InferredMoveRouteMatchRequest($0) })
        }
        guard changedCount > 0 else { return 0 }
        for request in requests { routeMatchingScheduler?.scheduleRouteMatching(for: request) }
        // The repository publishes one scoped invalidation after the atomic
        // save, including stationary-only refinements.
        #if DEBUG
        print("\(reconstructionDiagnostics), changed=\(changedCount)")
        #endif
        return changedCount
    }

    private func publishReconstructionChanges(dayKeys: Set<String>) {
        for dayKey in dayKeys { ExplorationIncrementalHooks.enqueueLiveDay(dayKey) }
        NotificationCenter.default.post(name: .movesMoveDataDidChange, object: nil,
                                        userInfo: ["dayKeys": dayKeys.sorted()])
    }

    func flushPendingChanges() {
        do {
            try flushPendingLiveSamples()
        } catch {
            print("Failed to flush pending location samples: \(error.localizedDescription)")
        }
    }

    private func fillGap(from previousPlace: VisitPlace, to visitPlace: VisitPlace) async throws -> Bool {
        let alreadyHasConnectingMove = previousPlace.outgoingMoves.contains {
            $0.endPlace?.id == visitPlace.id
        } || visitPlace.incomingMoves.contains {
            $0.startPlace?.id == previousPlace.id
        }
        guard !alreadyHasConnectingMove else { return false }

        let endDate = visitPlace.arrivalDate

        let knownDeparture = previousPlace.departureDate
        if knownDeparture == nil {
            // Left at the first fix away from the place; without one the time is unknown.
            let origin = CLLocation(latitude: previousPlace.latitude, longitude: previousPlace.longitude)
            let radius = max(previousPlace.horizontalAccuracy * 1.8, 80)
            let firstAway = try repository.samples(from: previousPlace.arrivalDate, to: endDate)
                .filter { (0...250).contains($0.horizontalAccuracy) && $0.asLocation.distance(from: origin) >= radius }
                .map(\.timestamp).min()
            previousPlace.departureDate = firstAway ?? previousPlace.arrivalDate
            previousPlace.departureIsInferred = true
        }

        let candidateStartDate = previousPlace.departureDate ?? previousPlace.arrivalDate
        let startDate = min(max(candidateStartDate, previousPlace.arrivalDate), endDate)

        guard endDate > startDate else { return false }

        let betweenSamples = try repository.samples(from: startDate, to: endDate)
        let movementLocations = movementLocations(
            startPlace: previousPlace,
            endPlace: visitPlace,
            startDate: startDate,
            endDate: endDate,
            samples: betweenSamples
        )

        let observedMotion = await motionClassifier.activityIntervals(from: startDate, to: endDate)
        let motion = try repository.motionEvidence(recording: observedMotion, from: startDate, to: endDate)
            .intervals(for: "")
        var transportMode = motion.isEmpty
            ? await motionClassifier.classifyTransport(start: startDate, end: endDate, locations: movementLocations)
            : TransportEvidenceResolver.resolve(
                motion: motion, locations: movementLocations, start: startDate, end: endDate
            ).mode
        // An estimated departure must not make the trip look faster than it was.
        if AutomaticPlaneResolver.isFlight(knownDeparture == nil ? Array(movementLocations.dropFirst()) : movementLocations) {
            transportMode = .plane
        }

        // Repository upsert remains the final reconciliation boundary. This
        // bounded preflight avoids repeating route matching and reporting a new
        // gap fill when a longer automatic move already contains this leg.
        if try repository.hasAutomaticMoveContaining(
            startPlace: previousPlace,
            endPlace: visitPlace,
            startDate: startDate,
            endDate: endDate,
            transportMode: transportMode,
            samples: betweenSamples
        ) {
            return false
        }

        let steps = await motionClassifier.stepCount(start: startDate, end: endDate)
        let totalDistance = Self.totalDistance(for: movementLocations)

        let move = try repository.upsertMove(
            startPlace: previousPlace,
            endPlace: visitPlace,
            startDate: startDate,
            endDate: endDate,
            transportMode: transportMode,
            distanceMeters: totalDistance,
            stepCount: steps,
            samples: betweenSamples
        )

        // Route matching is a lifecycle concern, not a presentation concern. The
        // scheduler snapshots the move synchronously and performs all network work
        // independently, so sparse location ingestion is never held up by MapKit.
        routeMatchingScheduler?.scheduleRouteMatching(for: move)

        return true
    }

    private func schedulePendingLiveSampleSave() {
        pendingLiveSampleSaveTask?.cancel()
        // A steady stream of route fixes must reach disk even if the normal
        // debounce never sees a quiet moment.
        let quietDeadline = reconciliationClock.now.advanced(by: Self.liveSampleSaveDebounce)
        let deadline = min(quietDeadline, routeSaveDeadline ?? quietDeadline)
        pendingLiveSampleSaveTask = Task { @MainActor [weak self, reconciliationClock] in
            do {
                try await reconciliationClock.sleep(until: deadline)
            } catch {
                return
            }

            guard let self, !Task.isCancelled else { return }
            do {
                try self.flushPendingLiveSamples()
            } catch {
                print("Failed to persist debounced location samples: \(error.localizedDescription)")
            }
        }
    }

    private func flushPendingLiveSamples() throws {
        pendingLiveSampleSaveTask?.cancel()
        pendingLiveSampleSaveTask = nil
        guard pendingLiveSampleCount > 0 else { return }

        try repository.saveIfNeeded()
        let changedDayKeys = pendingLiveDayKeys.sorted()
        let now = reconciliationClock.now
        if !unsavedOrdinaryDayKeys.isEmpty {
            ordinaryDayKeys.formUnion(unsavedOrdinaryDayKeys)
            ordinaryReconciliationAt = ordinaryReconciliationAt ?? max(
                now.advanced(by: .seconds(2)),
                lastOrdinaryReconciliationAt?.advanced(by: .seconds(30)) ?? now
            )
        }
        if !unsavedRouteDayKeys.isEmpty {
            routeSessionDayKeys.formUnion(unsavedRouteDayKeys)
            if automaticallyFillsVisitGaps() {
                routeDayKeys.formUnion(unsavedRouteDayKeys)
                routeReconciliationAt = routeReconciliationAt ?? now.advanced(by: routeReconciliationInterval)
            }
        }
        for dayKey in changedDayKeys {
            ExplorationIncrementalHooks.enqueueLiveDay(dayKey)
        }
        pendingLiveSampleCount = 0
        routeSaveDeadline = nil
        pendingLiveDayKeys.removeAll(keepingCapacity: true)
        unsavedOrdinaryDayKeys.removeAll(keepingCapacity: true)
        unsavedRouteDayKeys.removeAll(keepingCapacity: true)
        NotificationCenter.default.post(
            name: .movesLocationSamplesDidChange,
            object: nil,
            userInfo: ["dayKeys": changedDayKeys]
        )
        scheduleSampleReconciliation()
    }

    func finishRouteTracking(from start: Date?, through end: Date) async {
        flushPendingChanges()
        var dayKeys = routeSessionDayKeys
        routeSessionDayKeys.removeAll(keepingCapacity: true)
        guard automaticallyFillsVisitGaps() else { return }

        // Include days from a session restored after launch, as well as the
        // actual stored day keys (which can differ after a time-zone change).
        let calendar = Calendar.current
        var day = calendar.startOfDay(for: min(start ?? end, end))
        while day <= end {
            dayKeys.insert(DayTimeline.makeDayKey(for: day))
            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = nextDay
        }
        await withCheckedContinuation { continuation in
            finalRouteDayKeys.formUnion(dayKeys)
            finalRouteWaiters.append(continuation)
            scheduleSampleReconciliation()
        }
    }

    private func scheduleSampleReconciliation() {
        // A running replay owns its snapshot. Requests received while it
        // awaits motion data stay queued for a subsequent pass.
        if reconciliationTask != nil, scheduledReconciliationAt == nil { return }
        let deadline = finalRouteDayKeys.isEmpty
            ? [ordinaryReconciliationAt, routeReconciliationAt].compactMap { $0 }.min()
            : reconciliationClock.now
        guard let deadline else { return }
        if let scheduledReconciliationAt, scheduledReconciliationAt <= deadline { return }

        reconciliationTask?.cancel()
        scheduledReconciliationAt = deadline
        reconciliationTask = Task { @MainActor [weak self, reconciliationClock] in
            try? await reconciliationClock.sleep(until: deadline)
            guard let self, !Task.isCancelled else { return }
            self.scheduledReconciliationAt = nil
            await self.reconcilePendingDays()
            self.reconciliationTask = nil
            self.scheduleSampleReconciliation()
        }
    }

    private func reconcilePendingDays() async {
        let now = reconciliationClock.now
        let finalWaiters = finalRouteWaiters
        var days = finalRouteDayKeys
        finalRouteWaiters.removeAll(keepingCapacity: true)
        finalRouteDayKeys.removeAll(keepingCapacity: true)
        defer { for waiter in finalWaiters { waiter.resume() } }

        if let ordinaryReconciliationAt, ordinaryReconciliationAt <= now {
            days.formUnion(ordinaryDayKeys)
        }
        if let routeReconciliationAt, routeReconciliationAt <= now {
            days.formUnion(routeDayKeys)
        }
        let includesOrdinaryCapture = !ordinaryDayKeys.isDisjoint(with: days)
        ordinaryDayKeys.subtract(days)
        routeDayKeys.subtract(days)
        if includesOrdinaryCapture { lastOrdinaryReconciliationAt = now }
        if ordinaryDayKeys.isEmpty { ordinaryReconciliationAt = nil }
        if routeDayKeys.isEmpty { routeReconciliationAt = nil }

        if includesOrdinaryCapture { await archiveRecentMotion() }
        for dayKey in days.sorted() {
            guard automaticallyFillsVisitGaps() else { return }
            do { _ = try await reconstructDay(onDayWithKey: dayKey, replacingExisting: false) }
            catch { print("Recent journey reconstruction deferred: \(error.localizedDescription)") }
        }
    }

    /// Every few hours, on the back of an ordinary capture, keep whatever motion
    /// history iOS still has: it forgets after a week, and Moves can run for longer. No extra wakeups or location tracking.
    private func archiveRecentMotion() async {
        let end = Date.now
        if let lastMotionArchiveAt, end.timeIntervalSince(lastMotionArchiveAt) < 6 * 60 * 60 { return }
        lastMotionArchiveAt = end
        let start = end.addingTimeInterval(-7 * 24 * 60 * 60)
        let observed = await motionClassifier.activityIntervals(from: start, to: end)
        guard !observed.isEmpty else { return }
        do {
            _ = try await repository.inBackground { try $0.motionEvidence(recording: observed, from: start, to: end) }
            try await saveMotionOnlyWalks(from: observed, in: DateInterval(start: start, end: end))
        } catch {
            print("Motion evidence not kept: \(error.localizedDescription)")
        }
    }

    private func saveMotionOnlyWalks(from motion: [MotionActivityInterval], in interval: DateInterval) async throws {
        let settled = try await repository.inBackground { repository in
            MotionOnlyWalks.settled(
                MotionOnlyWalks.candidates(from: motion, excluding: try repository.moveIntervals(in: interval)),
                after: MotionOnlyWalks.savedThrough, now: interval.end
            )
        }
        var episodes: [MotionOnlyEpisode] = []
        for var episode in settled.episodes {
            if episode.mode == .walking || episode.mode == .running {
                let stats = await motionClassifier.pedometerStats(start: episode.start, end: episode.end)
                (episode.stepCount, episode.distanceMeters) = (stats.steps, stats.distanceMeters)
            }
            if MotionOnlyWalks.isWorthShowing(episode) { episodes.append(episode) }
        }
        let worthShowing = episodes
        try await repository.inBackground { try $0.updateMotionOnlyWalks(in: interval, adding: worthShowing) }
        MotionOnlyWalks.savedThrough = settled.through
    }

    private func movementLocations(
        startPlace: VisitPlace,
        endPlace: VisitPlace,
        startDate: Date,
        endDate: Date,
        samples: [LocationSample]
    ) -> [CLLocation] {
        let orderedSamples = samples
            .sorted(by: { $0.timestamp < $1.timestamp })
            .map(\.asLocation)

        let start = CLLocation(
            coordinate: startPlace.coordinate,
            altitude: 0,
            horizontalAccuracy: max(startPlace.horizontalAccuracy, 20),
            verticalAccuracy: -1,
            course: -1,
            speed: -1,
            timestamp: startDate
        )

        let end = CLLocation(
            coordinate: endPlace.coordinate,
            altitude: 0,
            horizontalAccuracy: max(endPlace.horizontalAccuracy, 20),
            verticalAccuracy: -1,
            course: -1,
            speed: -1,
            timestamp: endDate
        )

        return [start] + orderedSamples + [end]
    }

    private static func totalDistance(for locations: [CLLocation]) -> CLLocationDistance {
        guard locations.count > 1 else { return 0 }

        return zip(locations, locations.dropFirst()).reduce(0) { partialResult, pair in
            partialResult + pair.0.distance(from: pair.1)
        }
    }

    /// Gives inferred stays the address a visit reported by iOS gets. Without one they stay unnamed.
    private func nameInferredStays(onDayWithKey dayKey: String) {
        stayNamingTask = Task { [previous = stayNamingTask, repository, placeNameResolver] in
            await previous?.value
            do {
                if !didRemovePlaceholderNames {
                    try await repository.inBackground { try $0.removePlaceholderNames() }
                    didRemovePlaceholderNames = true
                }
                var names: [UUID: (name: String, query: StayPointOfInterestQuery)] = [:]
                for stay in try await repository.inBackground({ try $0.unnamedInferredStays(onDayWithKey: dayKey) }) {
                    if let name = await placeNameResolver.resolveName(for: stay.query.coordinate) {
                        names[stay.id] = (name, stay.query)
                    }
                }
                let found = names
                if !found.isEmpty { try await repository.inBackground { try $0.setAutomaticNames(found) } }
            } catch {
                print("Inferred stays not named: \(error.localizedDescription)")
            }
        }
    }

    private func fillAutomaticPlaceLabelIfNeeded(for place: VisitPlace) async {
        let hasUserLabel = !(place.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasAutoLabel = !(place.autoLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        guard !hasUserLabel, !hasAutoLabel, place.regularPlaceName?.isEmpty != false else { return }
        guard place.horizontalAccuracy <= 180 else { return }

        if let resolvedName = await placeNameResolver.resolveName(for: place.coordinate) {
            do {
                try repository.setAutomaticLabel(resolvedName, for: place.id)
                try repository.saveIfNeeded()
            } catch {
                print("Failed to persist automatic place label: \(error.localizedDescription)")
            }
        }
    }
}

@MainActor
final class MovesLocationCaptureManager: NSObject, ObservableObject, LocationCaptureService {
    @Published private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var isMonitoring = false
    @Published private(set) var isBackgroundLocationListeningEnabled = true
    @Published private(set) var lastCaptureAt: Date?
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var temporaryRouteTrackingDuration: TemporaryRouteTrackingDuration = .endOfDay
    @Published private(set) var temporaryRouteTrackingStartedAt: Date?
    @Published private(set) var temporaryRouteTrackingEndsAt: Date?
    @Published private(set) var temporaryRouteTrackingStopsAtFiftyPercentBattery = false
    @Published private(set) var temporaryRouteTrackingStopsInLowPowerMode = false
    @Published private(set) var temporaryRouteTrackingStopNotificationEnabled = false
    @Published private(set) var lastLocationHorizontalAccuracy: CLLocationAccuracy?
    @Published private(set) var lastLocationBatchSize = 0
    @Published private(set) var recentRouteTrackingLocationCount = 0
    @Published private(set) var lastRouteTrackingStopReason = "Not recorded"
    @Published private(set) var lastCoreLocationErrorCode: String?
    @Published private(set) var isRecordingPreciseLocationSample = false

    private let manager = CLLocationManager()
    /// Keeps requestLocation callbacks separate from passive significant-change
    /// callbacks. Core Location does not identify the reason for a callback, so
    /// sharing one manager can mislabel an unsolicited passive fix as a one-shot.
    private let oneShotManager = CLLocationManager()
    private let userDefaults: UserDefaults
    #if targetEnvironment(simulator)
    let isDemoMode = true
    #else
    let isDemoMode = false
    #endif
    private let assembler: TimelineAssembler
    private let routeMatchingScheduler: AutomaticInferredMoveRouteMatchingScheduler
    private let routeTrackingLiveActivity = RouteTrackingLiveActivityCoordinator()
    let liveRoutePresentation = LiveRouteTrackingPresentation()
    private var liveRouteRestoreTask: Task<Void, Never>?
    private var fixesDuringLiveRouteRestore: [LiveRouteTrackingFix] = []
    private var pendingOneShotLocationSource: LocationSampleSource?
    private var lastTimelineRefreshRequestAt: Date?
    private var timelineRefreshRequestedAt: Date?
    private var timelineRefreshTimeoutTask: Task<Void, Never>?
    private let modelContainer: ModelContainer
    #if os(iOS)
    private var lastCarAudioObservation: Date?
    #endif
    private var pendingPreciseCaptureAuthorization = false
    private var preciseCapturePreviousAccuracy: CLLocationAccuracy?
    private var pendingTemporaryRouteTrackingDuration: TemporaryRouteTrackingDuration?
    private lazy var movementWatcher = MotionMovementWatcher { [weak self] in
        self?.startRouteTrackingForSustainedMovement()
    }
    private var shouldChainToAlwaysAfterWhenInUse = false
    private var isHighAccuracyMonitoring = false
    private var temporaryRouteTrackingExpiryTask: Task<Void, Never>?
    private var temporaryRouteTrackingEnergyStateObserverTokens: [NSObjectProtocol] = []
    private var routeTrackingCallbackDates: [Date] = []
    private var locationCallbackCounts: [String: Int] = [:]
    private var didRequestWhenInUseAuthorization = false
    private var didRequestAlwaysAuthorization = false
    private var isSignificantChangeMonitoringActive = false
    private var isLowPowerLocationUpdating = false
    private var standardUpdatePauseCount = 0
    private var standardUpdatePauseRestartCount = 0
    private var lastUnexpectedPauseRestartAt: Date?
    private var walkingCandidate: CLLocation?
    /// Tells iOS to keep Moves running during Real Route Tracking.
    private var backgroundActivitySession: CLBackgroundActivitySession?
    private var lastRouteTrackingLocation: CLLocation?
    private var lastAuthorizationGrantStatus: CLAuthorizationStatus?

    private var batteryDiagnosticText: String {
        #if canImport(UIKit)
        let level = UIDevice.current.batteryLevel
        return level >= 0 ? "\(Int((level * 100).rounded()))%" : "unavailable"
        #else
        return "unavailable"
        #endif
    }

    private var batteryThresholdIsMet: Bool {
        #if canImport(UIKit)
        let level = UIDevice.current.batteryLevel
        return level >= 0 && level <= 0.5
        #else
        return false
        #endif
    }

    var trackingDiagnostics: String {
        let now = Date.now
        let intervals = zip(routeTrackingCallbackDates, routeTrackingCallbackDates.dropFirst())
            .map { $1.timeIntervalSince($0) }
            .sorted()
        let medianInterval = intervals.isEmpty ? nil : intervals[intervals.count / 2]
        let accuracyText: String
        switch manager.accuracyAuthorization {
        case .fullAccuracy: accuracyText = "Precise"
        case .reducedAccuracy: accuracyText = "Reduced"
        @unknown default: accuracyText = "Unknown"
        }
        let authorizationText: String
        switch authorizationStatus {
        case .authorizedAlways: authorizationText = "Always"
        case .authorizedWhenInUse: authorizationText = "When In Use"
        case .denied: authorizationText = "Denied"
        case .restricted: authorizationText = "Restricted"
        case .notDetermined: authorizationText = "Not determined"
        @unknown default: authorizationText = "Unknown"
        }
        let sourceCounts = LocationSampleSource.allCases
            .map { "\($0.rawValue): \(locationCallbackCounts[$0.rawValue, default: 0])" }
            .joined(separator: ", ")
        let configuration = isTemporaryRouteTrackingActive
            ? "Real Route Tracking: best-for-navigation, continuous updates, at least 10 m apart"
            : "Background Tracking: hundred-meter accuracy, \(Int(passiveDistanceFilter)) m distance filter"
        let standardUpdates = isHighAccuracyMonitoring ? "route" : isLowPowerLocationUpdating ? "passive" : "stopped"
        return [
            "Moves tracking diagnostics",
            assembler.reconstructionDiagnostics,
            "Authorization: \(authorizationText); accuracy: \(accuracyText)",
            "Background Tracking enabled: \(isBackgroundLocationListeningEnabled)",
            "Real Route Tracking active: \(isTemporaryRouteTrackingActive)",
            "Planned end: \(temporaryRouteTrackingEndsAt?.ISO8601Format() ?? "none")",
            "Configuration: \(configuration)",
            "Standard updates: \(standardUpdates); automatic pausing: \(manager.pausesLocationUpdatesAutomatically)",
            "Standard update pauses: \(standardUpdatePauseCount); restarts after pause: \(standardUpdatePauseRestartCount)",
            "Background location updates allowed: \(manager.allowsBackgroundLocationUpdates)",
            "Last callback age: \(lastCaptureAt.map { max(now.timeIntervalSince($0), 0).formatted(.number.precision(.fractionLength(0))) + " s" } ?? "none")",
            "Last callback batch size: \(lastLocationBatchSize)",
            "Last horizontal accuracy: \(lastLocationHorizontalAccuracy.map { "\(Int($0.rounded())) m" } ?? "none")",
            "Recent route-tracking locations: \(recentRouteTrackingLocationCount)",
            "Median route-tracking callback interval: \(medianInterval.map { "\(Int($0.rounded())) s" } ?? "not available")",
            "Callback counts by source: \(sourceCounts)",
            "Last automatic stop reason: \(lastRouteTrackingStopReason)",
            "Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled); battery: \(batteryDiagnosticText)",
            "Last Core Location error: \(lastCoreLocationErrorCode ?? "none")",
            "No coordinates, route geometry, place names or historical location data are included."
        ].joined(separator: "\n")
    }

    var isLocationTrackingAvailable: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        true
        #endif
    }

    var isPreciseLocationAuthorized: Bool {
        manager.accuracyAuthorization == .fullAccuracy
    }

    /// Kept internal so the integration test can guard the app's primary low-energy capture
    /// configuration without exposing the CLLocationManager itself.
    var isUsingLowEnergyLocationConfiguration: Bool {
        !isTemporaryRouteTrackingActive
            && manager.desiredAccuracy == Self.lowPowerDesiredAccuracy
            && manager.distanceFilter == passiveDistanceFilter
    }

    private enum TemporaryRouteTrackingStorageKey {
        static let duration = "Moves.temporaryRouteTracking.duration"
        static let startedAt = "Moves.temporaryRouteTracking.startedAt"
        static let endsAt = "Moves.temporaryRouteTracking.endsAt"
        static let stopAtFiftyPercentBattery = "Moves.temporaryRouteTracking.stopAtFiftyPercentBattery"
        static let stopInLowPowerMode = "Moves.temporaryRouteTracking.stopInLowPowerMode"
        static let stopNotificationEnabled = "Moves.temporaryRouteTracking.stopNotificationEnabled"
        static let startedAutomatically = "Moves.temporaryRouteTracking.startedAutomatically"
        static let automaticStartBlockedUntil = "Moves.temporaryRouteTracking.automaticStartBlockedUntil"
    }

    private enum AuthorizationStorageKey {
        static let alwaysPromptRequested = "Moves.location.alwaysPromptRequested"
    }

    enum BackgroundLocationListeningSettings {
        static let isEnabledKey = "Moves.backgroundLocationListening.isEnabled"
        static let roleWasChosenKey = "Moves.backgroundLocationListening.roleWasChosen"
    }

    private static let stopNotificationIdentifier = "Moves.temporaryRouteTracking.stoppedNotification"

    private static let lowPowerDesiredAccuracy = kCLLocationAccuracyHundredMeters
    private static let lowPowerDistanceFilter: CLLocationDistance = 150
    private static let departureMonitoringDistanceFilter: CLLocationDistance = 75
    private static let highAccuracyDesiredAccuracy = kCLLocationAccuracyBestForNavigation
    private static let highAccuracyDistanceFilter: CLLocationDistance = 10

    private var shouldSkipLiveTracking: Bool {
        !isLocationTrackingAvailable || isDemoMode || ProcessInfo.processInfo.isRunningUnitTests
    }

    private var shouldSkipAuthorizationRequest: Bool {
        !isLocationTrackingAvailable || ProcessInfo.processInfo.isRunningUnitTests
    }

    init(modelContainer: ModelContainer, userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.modelContainer = modelContainer
        let repository = SwiftDataTimelineRepository(modelContainer: modelContainer)
        let routeMatchingScheduler = AutomaticInferredMoveRouteMatchingScheduler(
            modelContainer: modelContainer
        )
        self.routeMatchingScheduler = routeMatchingScheduler
        self.assembler = DefaultTimelineAssembler(
            repository: repository,
            motionClassifier: CoreMotionTransportClassifier(),
            placeNameResolver: CLGeocoderPlaceNameResolver(),
            routeMatchingScheduler: routeMatchingScheduler,
            automaticallyFillsVisitGaps: {
                VisitGapFillingSettings.isEnabled(userDefaults: userDefaults)
            }
        )

        super.init()

        guard isLocationTrackingAvailable else {
            authorizationStatus = .restricted
            isBackgroundLocationListeningEnabled = false
            return
        }

        manager.delegate = self

        oneShotManager.delegate = self
        oneShotManager.activityType = .fitness
        oneShotManager.desiredAccuracy = Self.lowPowerDesiredAccuracy
        oneShotManager.distanceFilter = kCLDistanceFilterNone
        oneShotManager.pausesLocationUpdatesAutomatically = true
        oneShotManager.showsBackgroundLocationIndicator = false

        authorizationStatus = manager.authorizationStatus
        didRequestAlwaysAuthorization = userDefaults.bool(
            forKey: AuthorizationStorageKey.alwaysPromptRequested
        )
        if !shouldSkipLiveTracking {
            UIDevice.current.isBatteryMonitoringEnabled = true
            installTemporaryRouteTrackingEnergyObservers()
        }
        migrateExistingTrackingConsentIfNeeded()
        restoreBackgroundLocationListeningState()
        configurePassiveLocationUpdates()
        restoreTemporaryRouteTrackingState()
        updateBackgroundLocationAllowance()
    }

    @discardableResult
    func fillVisitGaps(onDayWithKey dayKey: String) async -> Int {
        await assembler.fillVisitGaps(onDayWithKey: dayKey)
    }

    var reconstructionHasProvisionalModes: Bool { assembler.reconstructionHasProvisionalModes }

    func reconstructDay(onDayWithKey dayKey: String, replacingExisting: Bool) async throws -> Int {
        try await assembler.reconstructDay(onDayWithKey: dayKey, replacingExisting: replacingExisting)
    }


    /// Retries only moves whose current route signature has no persisted result.
    /// The scheduler applies its own small batch limit and request limiter.
    func retryPendingRouteMatches(limit: Int = 4) {
        routeMatchingScheduler.schedulePendingRouteMatches(limit: limit)
    }

    /// Ensures routes visible on the selected timeline day are road-matched even when
    /// they fall outside the small lifecycle retry batch. The scheduler de-duplicates
    /// in-flight work, and its cache-signature check makes completed matches no-ops.
    func prepareRouteMatches(for moves: [MoveSegment]) {
        for move in moves {
            routeMatchingScheduler.scheduleRouteMatching(for: move)
        }
    }

    /// Accepts immutable requests prepared by the timeline worker so route geometry
    /// does not require moving SwiftData models to the main actor.
    func prepareRouteMatches(for requests: [InferredMoveRouteMatchRequest]) {
        for request in requests {
            routeMatchingScheduler.scheduleRouteMatching(for: request)
        }
    }

    var trackingStatusText: String {
        if isDemoMode {
            return "Simulator demo mode"
        }

        if isTemporaryRouteTrackingActive {
            switch authorizationStatus {
            case .authorizedAlways, .authorizedWhenInUse:
                return "Real route tracking on"
            case .notDetermined:
                return "Real route tracking waiting for permission"
            case .denied, .restricted:
                return "Real route tracking paused"
            @unknown default:
                return "Real route tracking on"
            }
        }

        switch authorizationStatus {
        case .authorizedAlways:
            if isMonitoring {
                return "Tracking in background"
            }
            return isBackgroundLocationListeningEnabled ? "Ready" : "Background listening off"
        case .authorizedWhenInUse:
            return isBackgroundLocationListeningEnabled
                ? "Tracking only while app is active"
                : "Background listening off"
        case .denied:
            return "Location access denied"
        case .restricted:
            return "Location access restricted"
        case .notDetermined:
            return "Waiting for location permission"
        @unknown default:
            return "Unknown location state"
        }
    }

    func start() async {
        guard !shouldSkipLiveTracking else { return }
        // The device role must be chosen before Moves can ask iOS for location
        // access. This keeps the system prompt behind the app's own consent.
        guard isTrackingRoleDecided else { return }
        guard isBackgroundLocationListeningEnabled else {
            stop()
            return
        }

        let status = manager.authorizationStatus
        handleAuthorization(status)
        scheduleTemporaryRouteTrackingStoppedNotificationIfNeeded()
        await routeTrackingLiveActivity.synchronize(
            startedAt: temporaryRouteTrackingStartedAt,
            endsAt: temporaryRouteTrackingEndsAt
        )

        if status == .notDetermined {
            requestTrackingAuthorization()
        }
    }

    func requestTrackingAuthorization() {
        // Simulator demo mode still needs to exercise the real permission
        // flow; only live sample capture is disabled there.
        guard !shouldSkipAuthorizationRequest else { return }
        guard isBackgroundLocationListeningEnabled else {
            stop()
            return
        }

        let status = manager.authorizationStatus
        authorizationStatus = status
        updateBackgroundLocationAllowance()

        switch status {
        case .notDetermined:
            guard !didRequestWhenInUseAuthorization else { return }
            didRequestWhenInUseAuthorization = true
            shouldChainToAlwaysAfterWhenInUse = true
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse:
            shouldChainToAlwaysAfterWhenInUse = false
            guard !shouldSkipLiveTracking else { return }
            requestAlwaysAuthorizationIfNeeded()
            applyTrackingConfiguration()
            requestOneShotLocation(source: .authorizationGrant)
        case .authorizedAlways:
            shouldChainToAlwaysAfterWhenInUse = false
            guard !shouldSkipLiveTracking else { return }
            applyTrackingConfiguration()
            requestOneShotLocation(source: .authorizationGrant)
        case .restricted, .denied:
            shouldChainToAlwaysAfterWhenInUse = false
            stop()
        @unknown default:
            shouldChainToAlwaysAfterWhenInUse = false
        }
    }

    func stop() {
        assembler.flushPendingChanges()
        guard !shouldSkipLiveTracking else { return }

        movementWatcher.stop()
        walkingCandidate = nil
        lastUnexpectedPauseRestartAt = nil
        manager.stopMonitoringVisits()
        manager.stopMonitoringSignificantLocationChanges()
        manager.stopUpdatingLocation()
        oneShotManager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        oneShotManager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        backgroundActivitySession?.invalidate()
        backgroundActivitySession = nil
        pendingOneShotLocationSource = nil
        isMonitoring = false
        isSignificantChangeMonitoringActive = false
        isLowPowerLocationUpdating = false
        isHighAccuracyMonitoring = false
    }

    /// Updates passive listening and the activity watcher after the movement setting changes.
    func updateMovementWatcher() {
        guard !shouldSkipLiveTracking else { return }
        applyTrackingConfiguration()
    }

    private var canObserveMovement: Bool {
        isTrackingRoleDecided && MotionRouteTrackingSettings.canObserveMovement(
            backgroundListeningEnabled: isBackgroundLocationListeningEnabled,
            authorizationStatus: authorizationStatus,
            userDefaults: userDefaults
        )
    }

    private func canStartAutomaticRouteTracking(now: Date) -> Bool {
        guard isMonitoring, canObserveMovement, !shouldExpireTemporaryRouteTrackingNow else { return false }
        // Turning a session off by hand must not start the next one moments later.
        let blockedUntil = userDefaults.object(
            forKey: TemporaryRouteTrackingStorageKey.automaticStartBlockedUntil
        ) as? Date
        return blockedUntil.map { $0 <= now } ?? true
    }

    private func startRouteTrackingForSustainedMovement() {
        guard canStartAutomaticRouteTracking(now: .now) else { return }

        if isTemporaryRouteTrackingActive {
            extendAutomaticRouteTrackingIfNeeded()
        } else {
            enableTemporaryRouteTracking(duration: .thirtyMinutes)
            userDefaults.set(true, forKey: TemporaryRouteTrackingStorageKey.startedAutomatically)
        }
    }

    private func evaluateMovement(in locations: [CLLocation], now: Date) {
        guard canStartAutomaticRouteTracking(now: now) else {
            walkingCandidate = nil
            return
        }
        if let latest = locations.last, RouteTrackingFixRules.indicatesDriving(latest, now: now) {
            walkingCandidate = nil
            startRouteTrackingForSustainedMovement()
            return
        }

        for location in locations where RouteTrackingFixRules.isWalkingCandidate(location, now: now) {
            if let previous = walkingCandidate {
                let elapsed = location.timestamp.timeIntervalSince(previous.timestamp)
                // Keep the earlier candidate long enough to confirm sustained movement
                // even when fixes are delivered more frequently during a route session.
                guard elapsed >= RouteTrackingFixRules.minimumWalkingDuration else { continue }
                if RouteTrackingFixRules.confirmsWalking(from: previous, to: location, now: now) {
                    walkingCandidate = nil
                    startRouteTrackingForSustainedMovement()
                    return
                }
            }
            walkingCandidate = location
        }
    }

    /// Keeps an automatic session going while the trip lasts longer than its 30 minutes.
    private func extendAutomaticRouteTrackingIfNeeded() {
        guard userDefaults.bool(forKey: TemporaryRouteTrackingStorageKey.startedAutomatically),
              let endsAt = temporaryRouteTrackingEndsAt, endsAt.timeIntervalSinceNow < 5 * 60 else { return }
        temporaryRouteTrackingEndsAt = TemporaryRouteTrackingDuration.thirtyMinutes.endDate(from: .now)
        persistTemporaryRouteTrackingState()
        scheduleTemporaryRouteTrackingExpiryTask()
        scheduleTemporaryRouteTrackingStoppedNotificationIfNeeded()
        Task {
            await routeTrackingLiveActivity.synchronize(
                startedAt: temporaryRouteTrackingStartedAt,
                endsAt: temporaryRouteTrackingEndsAt
            )
        }
    }

    func setBackgroundLocationListeningEnabled(_ isEnabled: Bool) {
        guard isLocationTrackingAvailable else {
            isBackgroundLocationListeningEnabled = false
            return
        }

        isBackgroundLocationListeningEnabled = isEnabled
        userDefaults.set(isEnabled, forKey: BackgroundLocationListeningSettings.isEnabledKey)
        userDefaults.set(true, forKey: BackgroundLocationListeningSettings.roleWasChosenKey)

        if isEnabled && !isAuthorizedForTracking {
            requestTrackingAuthorization()
            return
        }

        guard !shouldSkipLiveTracking else { return }

        applyTrackingConfiguration()
    }

    func refreshHistoricalBackfill() async {
        guard !shouldSkipLiveTracking else { return }
        guard isBackgroundLocationListeningEnabled else { return }

        guard isAuthorizedForTracking else { return }
        guard pendingOneShotLocationSource == nil else { return }
        if let lastTimelineRefreshRequestAt,
           Date.now.timeIntervalSince(lastTimelineRefreshRequestAt) < 45 { return }

        // iOS does not expose requestHistoricalLocations for third-party apps.
        // We ask for one current fix on launch/foreground to bridge short gaps.
        requestOneShotLocation(source: .launchBackfill)
    }

    /// Commits any debounced samples before iOS suspends the app. The background
    /// task is intentionally short-lived and only covers this synchronous flush.
    func prepareForBackgroundPersistence() {
        #if canImport(UIKit)
        let backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "Moves location capture persistence"
        )
        defer {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
            }
        }
        #endif

        assembler.flushPendingChanges()
    }

    /// Requests a current fix when the user opens today's Timeline. This is a
    /// foreground action that still respects the user's tracking role and consent.
    /// Do not prompt for permission as a side effect of opening the timeline.
    func requestLocationFixForTodayTimeline() {
        guard isLocationTrackingAvailable, !shouldSkipLiveTracking,
              isTrackingRoleDecided, isBackgroundLocationListeningEnabled,
              isAuthorizedForTracking, !isTemporaryRouteTrackingActive,
              pendingOneShotLocationSource == nil else { return }
        if let lastTimelineRefreshRequestAt,
           Date.now.timeIntervalSince(lastTimelineRefreshRequestAt) < 45 { return }
        lastTimelineRefreshRequestAt = .now
        timelineRefreshRequestedAt = .now
        requestOneShotLocation(source: .timelineOpen)
        timelineRefreshTimeoutTask?.cancel()
        timelineRefreshTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            if self?.pendingOneShotLocationSource == .timelineOpen {
                self?.pendingOneShotLocationSource = nil
                self?.timelineRefreshRequestedAt = nil
            }
        }
    }

    /// Records one user-requested fix using Core Location's best available accuracy.
    /// This request is independent of background tracking consent and only starts
    /// after the user taps the timeline action.
    func recordPreciseLocationSample() {
        guard isLocationTrackingAvailable else { return }
        guard !isRecordingPreciseLocationSample else { return }

        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            requestPreciseLocationSample()
        case .notDetermined:
            pendingPreciseCaptureAuthorization = true
            manager.requestWhenInUseAuthorization()
        case .restricted, .denied:
            lastErrorMessage = "Allow location access in Settings to record a location sample."
        @unknown default:
            lastErrorMessage = "Location access is unavailable."
        }
    }

    private func requestPreciseLocationSample() {
        guard isAuthorizedForTracking,
              !isRecordingPreciseLocationSample,
              pendingOneShotLocationSource == nil else { return }
        isRecordingPreciseLocationSample = true
        lastErrorMessage = nil
        if isTemporaryRouteTrackingActive {
            oneShotManager.desiredAccuracy = Self.highAccuracyDesiredAccuracy
            oneShotManager.distanceFilter = Self.highAccuracyDistanceFilter
        } else {
            preciseCapturePreviousAccuracy = oneShotManager.desiredAccuracy
            oneShotManager.desiredAccuracy = kCLLocationAccuracyBest
            oneShotManager.distanceFilter = kCLDistanceFilterNone
        }
        pendingOneShotLocationSource = .manualPreciseCapture
        oneShotManager.requestLocation()
    }

    private func finishPreciseLocationSampleRequest() {
        isRecordingPreciseLocationSample = false
        if let previousAccuracy = preciseCapturePreviousAccuracy {
            oneShotManager.desiredAccuracy = previousAccuracy
            preciseCapturePreviousAccuracy = nil
        }
    }

    func enableTemporaryRouteTracking(duration: TemporaryRouteTrackingDuration) {
        guard !shouldSkipLiveTracking else { return }
        guard isBackgroundLocationListeningEnabled else { return }
        guard isAuthorizedForTracking else {
            if authorizationStatus == .notDetermined {
                pendingTemporaryRouteTrackingDuration = duration
                requestTrackingAuthorization()
            }
            return
        }

        pendingTemporaryRouteTrackingDuration = nil

        userDefaults.set(false, forKey: TemporaryRouteTrackingStorageKey.startedAutomatically)
        userDefaults.removeObject(forKey: TemporaryRouteTrackingStorageKey.automaticStartBlockedUntil)
        lastRouteTrackingLocation = nil
        lastRouteTrackingStopReason = "Not recorded"
        recentRouteTrackingLocationCount = 0
        routeTrackingCallbackDates.removeAll(keepingCapacity: true)
        temporaryRouteTrackingDuration = duration
        temporaryRouteTrackingStartedAt = .now
        resetLiveRoutePresentation(startedAt: temporaryRouteTrackingStartedAt)
        temporaryRouteTrackingEndsAt = duration.endDate(from: .now)
        persistTemporaryRouteTrackingState()

        if shouldExpireTemporaryRouteTrackingNow {
            expireTemporaryRouteTracking(notifyImmediately: true)
            return
        }

        scheduleTemporaryRouteTrackingExpiryTask()
        scheduleTemporaryRouteTrackingStoppedNotificationIfNeeded()
        applyTrackingConfiguration()
        requestOneShotLocation(source: .routeTracking)
        Task {
            await routeTrackingLiveActivity.synchronize(
                startedAt: temporaryRouteTrackingStartedAt,
                endsAt: temporaryRouteTrackingEndsAt
            )
        }
    }

    func enableTemporaryRouteTrackingStopNotifications() async -> TemporaryRouteTrackingStopNotificationPermissionResult {
        guard !shouldSkipLiveTracking else { return .enabled }

        temporaryRouteTrackingStopNotificationEnabled = true
        persistTemporaryRouteTrackingState()

        let status = await notificationAuthorizationStatus()
        switch status {
        case .authorized, .provisional, .ephemeral:
            scheduleTemporaryRouteTrackingStoppedNotificationIfNeeded()
            return .enabled
        case .notDetermined:
            let granted = await requestNotificationAuthorization()
            if granted {
                scheduleTemporaryRouteTrackingStoppedNotificationIfNeeded()
                return .enabled
            }
            cancelTemporaryRouteTrackingStoppedNotification()
            return .needsSettings
        case .denied:
            cancelTemporaryRouteTrackingStoppedNotification()
            return .needsSettings
        @unknown default:
            cancelTemporaryRouteTrackingStoppedNotification()
            return .needsSettings
        }
    }

    func disableTemporaryRouteTrackingStopNotifications() {
        guard !shouldSkipLiveTracking else { return }

        temporaryRouteTrackingStopNotificationEnabled = false
        persistTemporaryRouteTrackingState()
        cancelTemporaryRouteTrackingStoppedNotification()
    }

    func updateTemporaryRouteTrackingAutoStopRules(
        stopsAtFiftyPercentBattery: Bool,
        stopsInLowPowerMode: Bool
    ) {
        guard !shouldSkipLiveTracking else { return }

        temporaryRouteTrackingStopsAtFiftyPercentBattery = stopsAtFiftyPercentBattery
        temporaryRouteTrackingStopsInLowPowerMode = stopsInLowPowerMode
        persistTemporaryRouteTrackingState()
        refreshTemporaryRouteTrackingStateIfNeeded()
    }

    func disableTemporaryRouteTracking() {
        guard !shouldSkipLiveTracking else { return }
        guard temporaryRouteTrackingEndsAt != nil else { return }

        let startedAt = temporaryRouteTrackingStartedAt
        let stoppedAt = Date.now
        lastRouteTrackingStopReason = "Stopped by user"
        userDefaults.set(
            stoppedAt.addingTimeInterval(30 * 60),
            forKey: TemporaryRouteTrackingStorageKey.automaticStartBlockedUntil
        )

        cancelTemporaryRouteTrackingExpiryTask()
        temporaryRouteTrackingStartedAt = nil
        temporaryRouteTrackingEndsAt = nil
        resetLiveRoutePresentation(startedAt: nil)
        persistTemporaryRouteTrackingState()
        notifyTemporaryRouteTrackingStoppedImmediatelyIfNeeded()
        applyTrackingConfiguration()
        buildTripsFromFinishedRouteTracking(from: startedAt, through: stoppedAt)
        Task {
            await routeTrackingLiveActivity.end()
        }
    }

    private func buildTripsFromFinishedRouteTracking(from start: Date?, through end: Date) {
        enqueueCapturePersistence(flushWhenFinished: true) { [weak self] in
            await self?.assembler.finishRouteTracking(from: start, through: end)
        }
    }

    func applyMultiDeviceLocationRole(_ role: MultiDeviceLocationRole) {
        switch role {
        case .tracking:
            setBackgroundLocationListeningEnabled(true)
            // setBackgroundLocationListeningEnabled starts the permission flow
            // when needed; this also resumes monitoring immediately for a
            // previously authorized device.
            Task { await start() }
        case .management:
            pendingTemporaryRouteTrackingDuration = nil
            cancelTemporaryRouteTrackingExpiryTask()
            temporaryRouteTrackingStartedAt = nil
            temporaryRouteTrackingEndsAt = nil
            resetLiveRoutePresentation(startedAt: nil)
            persistTemporaryRouteTrackingState()
            setBackgroundLocationListeningEnabled(false)
            stop()
            Task { await routeTrackingLiveActivity.end() }
        }
    }

    private var isAuthorizedForTracking: Bool {
        authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse
    }

    var isTrackingRoleDecided: Bool {
        userDefaults.bool(forKey: BackgroundLocationListeningSettings.roleWasChosenKey)
    }

    private func handleAuthorization(_ status: CLAuthorizationStatus) {
        authorizationStatus = status
        updateBackgroundLocationAllowance()
        refreshTemporaryRouteTrackingStateIfNeeded()

        if shouldSkipLiveTracking {
            if status == .authorizedWhenInUse && shouldChainToAlwaysAfterWhenInUse {
                requestAlwaysAuthorizationIfNeeded()
            } else if status != .notDetermined {
                shouldChainToAlwaysAfterWhenInUse = false
            }
            return
        }

        switch status {
        case .notDetermined:
            stop()
        case .authorizedAlways:
            shouldChainToAlwaysAfterWhenInUse = false
            applyTrackingConfiguration()
            if pendingPreciseCaptureAuthorization {
                pendingPreciseCaptureAuthorization = false
                requestPreciseLocationSample()
            } else if lastAuthorizationGrantStatus != status {
                requestOneShotLocation(source: .authorizationGrant)
                lastAuthorizationGrantStatus = status
            }
            startPendingTemporaryRouteTrackingIfNeeded()
        case .authorizedWhenInUse:
            if shouldChainToAlwaysAfterWhenInUse || !didRequestAlwaysAuthorization {
                requestAlwaysAuthorizationIfNeeded()
            }

            applyTrackingConfiguration()
            if pendingPreciseCaptureAuthorization {
                pendingPreciseCaptureAuthorization = false
                requestPreciseLocationSample()
            } else if lastAuthorizationGrantStatus != status {
                requestOneShotLocation(source: .authorizationGrant)
                lastAuthorizationGrantStatus = status
            }
            startPendingTemporaryRouteTrackingIfNeeded()
        case .restricted, .denied:
            shouldChainToAlwaysAfterWhenInUse = false
            lastAuthorizationGrantStatus = nil
            pendingTemporaryRouteTrackingDuration = nil
            if pendingPreciseCaptureAuthorization {
                pendingPreciseCaptureAuthorization = false
                lastErrorMessage = "Allow location access in Settings to record a location sample."
            }
            stop()
        @unknown default:
            shouldChainToAlwaysAfterWhenInUse = false
            lastAuthorizationGrantStatus = nil
            stop()
        }
    }

    private func startPendingTemporaryRouteTrackingIfNeeded() {
        guard let duration = pendingTemporaryRouteTrackingDuration else { return }
        pendingTemporaryRouteTrackingDuration = nil
        enableTemporaryRouteTracking(duration: duration)
    }

    private func startLowPowerMonitoringIfNeeded() {
        guard isBackgroundLocationListeningEnabled else {
            manager.stopMonitoringVisits()
            manager.stopMonitoringSignificantLocationChanges()
            isMonitoring = false
            isSignificantChangeMonitoringActive = false
            return
        }

        if !isMonitoring {
            manager.startMonitoringVisits()
            isMonitoring = true
        }
        if !isSignificantChangeMonitoringActive {
            manager.startMonitoringSignificantLocationChanges()
            isSignificantChangeMonitoringActive = true
        }
    }

    private var keepsPassiveUpdatesAvailable: Bool {
        isTrackingRoleDecided && MotionRouteTrackingSettings.keepsPassiveUpdatesAvailable(
            backgroundListeningEnabled: isBackgroundLocationListeningEnabled,
            authorizationStatus: authorizationStatus,
            userDefaults: userDefaults
        )
    }

    private var passiveDistanceFilter: CLLocationDistance {
        keepsPassiveUpdatesAvailable ? Self.departureMonitoringDistanceFilter : Self.lowPowerDistanceFilter
    }

    private func configurePassiveLocationUpdates() {
        manager.activityType = .fitness
        manager.desiredAccuracy = Self.lowPowerDesiredAccuracy
        manager.distanceFilter = passiveDistanceFilter
        manager.pausesLocationUpdatesAutomatically = !keepsPassiveUpdatesAvailable
        manager.showsBackgroundLocationIndicator = false
    }

    private func applyTrackingConfiguration() {
        guard isAuthorizedForTracking else {
            stop()
            return
        }

        startLowPowerMonitoringIfNeeded()
        updateBackgroundLocationAllowance()
        if canObserveMovement {
            movementWatcher.start()
        } else {
            movementWatcher.stop()
            walkingCandidate = nil
        }

        let shouldUseHighAccuracy = isTemporaryRouteTrackingActive
        let wasConfiguredForHighAccuracy = manager.desiredAccuracy == Self.highAccuracyDesiredAccuracy
        if wasConfiguredForHighAccuracy != shouldUseHighAccuracy {
            // Each tracking mode can recover independently from a system pause.
            lastUnexpectedPauseRestartAt = nil
            walkingCandidate = nil
        }
        if shouldUseHighAccuracy {
            // Significant changes stay on: they relaunch Moves if iOS ends it during a session.
            isLowPowerLocationUpdating = false
            if backgroundActivitySession == nil {
                backgroundActivitySession = CLBackgroundActivitySession()
            }
            manager.activityType = .otherNavigation
            manager.desiredAccuracy = Self.highAccuracyDesiredAccuracy
            manager.distanceFilter = kCLDistanceFilterNone
            manager.pausesLocationUpdatesAutomatically = false
            manager.showsBackgroundLocationIndicator = authorizationStatus == .authorizedAlways

            if !isHighAccuracyMonitoring {
                // Passive updates may be paused, and only a fresh start ends a pause.
                manager.stopUpdatingLocation()
                manager.startUpdatingLocation()
                isHighAccuracyMonitoring = true
            }
        } else {
            backgroundActivitySession?.invalidate()
            backgroundActivitySession = nil
            // Reconfigure before starting, and explicitly resume any listener
            // that iOS paused under the prior policy.
            let wasAllowedToPause = manager.pausesLocationUpdatesAutomatically
            configurePassiveLocationUpdates()
            if wasConfiguredForHighAccuracy || wasAllowedToPause != manager.pausesLocationUpdatesAutomatically {
                manager.stopUpdatingLocation()
                isLowPowerLocationUpdating = false
                lastUnexpectedPauseRestartAt = nil
                walkingCandidate = nil
            }
            if isBackgroundLocationListeningEnabled {
                if !isLowPowerLocationUpdating {
                    manager.startUpdatingLocation()
                    isLowPowerLocationUpdating = true
                }
            } else {
                manager.stopUpdatingLocation()
                isLowPowerLocationUpdating = false
            }
            isHighAccuracyMonitoring = false
            oneShotManager.desiredAccuracy = Self.lowPowerDesiredAccuracy
            oneShotManager.distanceFilter = kCLDistanceFilterNone
        }
    }

    private func requestOneShotLocation(source: LocationSampleSource) {
        guard isAuthorizedForTracking, pendingOneShotLocationSource == nil else { return }

        oneShotManager.desiredAccuracy = isTemporaryRouteTrackingActive
            ? Self.highAccuracyDesiredAccuracy
            : Self.lowPowerDesiredAccuracy
        oneShotManager.distanceFilter = isTemporaryRouteTrackingActive
            ? Self.highAccuracyDistanceFilter
            : kCLDistanceFilterNone
        pendingOneShotLocationSource = source
        oneShotManager.requestLocation()
    }

    private func requestAlwaysAuthorizationIfNeeded() {
        guard !didRequestAlwaysAuthorization else { return }
        didRequestAlwaysAuthorization = true
        userDefaults.set(true, forKey: AuthorizationStorageKey.alwaysPromptRequested)
        shouldChainToAlwaysAfterWhenInUse = false
        manager.requestAlwaysAuthorization()
    }

    private func updateBackgroundLocationAllowance() {
        guard !shouldSkipLiveTracking else {
            manager.allowsBackgroundLocationUpdates = false
            oneShotManager.allowsBackgroundLocationUpdates = false
            return
        }

        manager.allowsBackgroundLocationUpdates = authorizationStatus == .authorizedAlways
            && (isBackgroundLocationListeningEnabled || isTemporaryRouteTrackingActive)
        oneShotManager.allowsBackgroundLocationUpdates = manager.allowsBackgroundLocationUpdates
    }

    private var shouldFlushCapturePromptly: Bool {
        #if canImport(UIKit)
        return UIApplication.shared.applicationState != .active
        #else
        return false
        #endif
    }

    private func enqueueCapturePersistence(
        flushWhenFinished: Bool,
        operation: @escaping @MainActor () async -> Void
    ) {
        #if canImport(UIKit)
        let backgroundTask = flushWhenFinished
            ? UIApplication.shared.beginBackgroundTask(withName: "Moves location capture")
            : UIBackgroundTaskIdentifier.invalid
        #endif

        Task { @MainActor [weak self] in
            defer {
                #if canImport(UIKit)
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                }
                #endif
            }

            guard let self else { return }
            await operation()
            if flushWhenFinished {
                self.assembler.flushPendingChanges()
            }
        }
    }

    private func restoreBackgroundLocationListeningState() {
        if userDefaults.object(forKey: BackgroundLocationListeningSettings.isEnabledKey) == nil {
            // A fresh installation must first ask whether this device should
            // track. Do not let startup trigger the iOS location prompt.
            isBackgroundLocationListeningEnabled = false
        } else {
            isBackgroundLocationListeningEnabled = userDefaults.bool(
                forKey: BackgroundLocationListeningSettings.isEnabledKey
            )
        }
    }

    private func migrateExistingTrackingConsentIfNeeded() {
        guard userDefaults.object(
            forKey: BackgroundLocationListeningSettings.roleWasChosenKey
        ) == nil else { return }

        guard authorizationStatus == .authorizedAlways ||
                authorizationStatus == .authorizedWhenInUse else {
            return
        }

        // Existing installations may already have location permission but no
        // value for the newly introduced device-role preference. Preserve the
        // established behavior instead of showing onboarding again.
        userDefaults.set(true, forKey: BackgroundLocationListeningSettings.roleWasChosenKey)
        if userDefaults.object(forKey: BackgroundLocationListeningSettings.isEnabledKey) == nil {
            userDefaults.set(true, forKey: BackgroundLocationListeningSettings.isEnabledKey)
        }
    }

    var isTemporaryRouteTrackingActive: Bool {
        guard let endsAt = temporaryRouteTrackingEndsAt else { return false }
        return endsAt > .now
    }

    private func refreshTemporaryRouteTrackingStateIfNeeded() {
        guard let endsAt = temporaryRouteTrackingEndsAt else { return }

        if endsAt <= .now {
            expireTemporaryRouteTracking()
            return
        }

        if shouldExpireTemporaryRouteTrackingNow {
            expireTemporaryRouteTracking(notifyImmediately: true)
        }
    }

    private func restoreTemporaryRouteTrackingState() {
        if let durationRawValue = userDefaults.string(forKey: TemporaryRouteTrackingStorageKey.duration),
           let duration = TemporaryRouteTrackingDuration(rawValue: durationRawValue) {
            temporaryRouteTrackingDuration = duration
        }

        temporaryRouteTrackingStartedAt = userDefaults.object(
            forKey: TemporaryRouteTrackingStorageKey.startedAt
        ) as? Date

        temporaryRouteTrackingStopsAtFiftyPercentBattery = userDefaults.bool(
            forKey: TemporaryRouteTrackingStorageKey.stopAtFiftyPercentBattery
        )
        temporaryRouteTrackingStopsInLowPowerMode = userDefaults.bool(
            forKey: TemporaryRouteTrackingStorageKey.stopInLowPowerMode
        )
        temporaryRouteTrackingStopNotificationEnabled = userDefaults.bool(
            forKey: TemporaryRouteTrackingStorageKey.stopNotificationEnabled
        )

        guard let storedEndsAt = userDefaults.object(forKey: TemporaryRouteTrackingStorageKey.endsAt) as? Date else {
            return
        }

        if storedEndsAt > .now {
            temporaryRouteTrackingEndsAt = storedEndsAt
            if temporaryRouteTrackingStartedAt == nil,
               let interval = temporaryRouteTrackingDuration.timeInterval {
                temporaryRouteTrackingStartedAt = storedEndsAt.addingTimeInterval(-interval)
            }
            if shouldExpireTemporaryRouteTrackingNow {
                expireTemporaryRouteTracking(notifyImmediately: true)
                return
            }
            scheduleTemporaryRouteTrackingExpiryTask()
            scheduleTemporaryRouteTrackingStoppedNotificationIfNeeded()
            if let startedAt = temporaryRouteTrackingStartedAt, !shouldSkipLiveTracking {
                restoreLiveRoutePresentation(startedAt: startedAt)
            }
            return
        }

        let startedAt = temporaryRouteTrackingStartedAt
        temporaryRouteTrackingStartedAt = nil
        temporaryRouteTrackingEndsAt = nil
        persistTemporaryRouteTrackingState()
        if !shouldSkipLiveTracking {
            buildTripsFromFinishedRouteTracking(from: startedAt, through: storedEndsAt)
        }
    }

    private func resetLiveRoutePresentation(startedAt: Date?) {
        liveRouteRestoreTask?.cancel()
        liveRouteRestoreTask = nil
        fixesDuringLiveRouteRestore.removeAll()
        liveRoutePresentation.begin(at: startedAt)
    }

    private func restoreLiveRoutePresentation(startedAt: Date) {
        resetLiveRoutePresentation(startedAt: startedAt)
        let cutoff = Date.now
        liveRouteRestoreTask = Task { [weak self, modelContainer] in
            let saved = await LiveRouteTrackingPresentation.savedFixes(since: startedAt, before: cutoff, in: modelContainer)
            guard let self, !Task.isCancelled else { return }
            self.liveRouteRestoreTask = nil
            guard !saved.isEmpty else {
                self.fixesDuringLiveRouteRestore.removeAll()
                return
            }
            let fixes = self.fixesDuringLiveRouteRestore
            self.fixesDuringLiveRouteRestore.removeAll()
            self.liveRoutePresentation.begin(at: startedAt)
            self.liveRoutePresentation.record((saved + fixes).sorted { $0.date < $1.date })
        }
    }

    private func scheduleTemporaryRouteTrackingExpiryTask() {
        cancelTemporaryRouteTrackingExpiryTask()

        guard let endsAt = temporaryRouteTrackingEndsAt else { return }
        let secondsUntilExpiry = endsAt.timeIntervalSinceNow
        guard secondsUntilExpiry > 0 else {
            expireTemporaryRouteTracking()
            return
        }

        let nanoseconds = UInt64((secondsUntilExpiry * 1_000_000_000).rounded())
        temporaryRouteTrackingExpiryTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }

            await MainActor.run {
                self?.expireTemporaryRouteTrackingIfStillCurrent(expectedEndDate: endsAt)
            }
        }
    }

    private func cancelTemporaryRouteTrackingExpiryTask() {
        temporaryRouteTrackingExpiryTask?.cancel()
        temporaryRouteTrackingExpiryTask = nil
    }

    private func persistTemporaryRouteTrackingState() {
        userDefaults.set(temporaryRouteTrackingDuration.rawValue, forKey: TemporaryRouteTrackingStorageKey.duration)
        if let temporaryRouteTrackingStartedAt {
            userDefaults.set(temporaryRouteTrackingStartedAt, forKey: TemporaryRouteTrackingStorageKey.startedAt)
        } else {
            userDefaults.removeObject(forKey: TemporaryRouteTrackingStorageKey.startedAt)
        }
        userDefaults.set(
            temporaryRouteTrackingStopsAtFiftyPercentBattery,
            forKey: TemporaryRouteTrackingStorageKey.stopAtFiftyPercentBattery
        )
        userDefaults.set(
            temporaryRouteTrackingStopsInLowPowerMode,
            forKey: TemporaryRouteTrackingStorageKey.stopInLowPowerMode
        )
        userDefaults.set(
            temporaryRouteTrackingStopNotificationEnabled,
            forKey: TemporaryRouteTrackingStorageKey.stopNotificationEnabled
        )

        if let temporaryRouteTrackingEndsAt {
            userDefaults.set(temporaryRouteTrackingEndsAt, forKey: TemporaryRouteTrackingStorageKey.endsAt)
        } else {
            userDefaults.removeObject(forKey: TemporaryRouteTrackingStorageKey.endsAt)
        }
    }

    private func expireTemporaryRouteTracking() {
        expireTemporaryRouteTracking(notifyImmediately: false)
    }

    private func expireTemporaryRouteTracking(notifyImmediately: Bool) {
        let startedAt = temporaryRouteTrackingStartedAt
        let stoppedAt = min(temporaryRouteTrackingEndsAt ?? .now, .now)
        if ProcessInfo.processInfo.isLowPowerModeEnabled && temporaryRouteTrackingStopsInLowPowerMode {
            lastRouteTrackingStopReason = "Low Power Mode rule"
        } else if temporaryRouteTrackingStopsAtFiftyPercentBattery && batteryThresholdIsMet {
            lastRouteTrackingStopReason = "Battery threshold rule"
        } else {
            lastRouteTrackingStopReason = "Scheduled end time"
        }
        cancelTemporaryRouteTrackingExpiryTask()
        temporaryRouteTrackingStartedAt = nil
        temporaryRouteTrackingEndsAt = nil
        resetLiveRoutePresentation(startedAt: nil)
        persistTemporaryRouteTrackingState()
        if notifyImmediately {
            notifyTemporaryRouteTrackingStoppedImmediatelyIfNeeded()
        }
        applyTrackingConfiguration()
        buildTripsFromFinishedRouteTracking(from: startedAt, through: stoppedAt)
        Task {
            await routeTrackingLiveActivity.end()
        }
    }

    private func expireTemporaryRouteTrackingIfStillCurrent(expectedEndDate: Date) {
        guard temporaryRouteTrackingEndsAt == expectedEndDate else { return }
        guard expectedEndDate <= .now else { return }
        expireTemporaryRouteTracking()
    }

    private var shouldExpireTemporaryRouteTrackingNow: Bool {
        if temporaryRouteTrackingStopsInLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled {
            return true
        }

        if temporaryRouteTrackingStopsAtFiftyPercentBattery {
            let batteryLevel = UIDevice.current.batteryLevel
            if batteryLevel >= 0 && batteryLevel <= 0.5 {
                return true
            }
        }

        return false
    }

    private func installTemporaryRouteTrackingEnergyObservers() {
        let center = NotificationCenter.default

        temporaryRouteTrackingEnergyStateObserverTokens.append(
            center.addObserver(
                forName: UIDevice.batteryLevelDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshTemporaryRouteTrackingStateIfNeeded()
                }
            }
        )
        temporaryRouteTrackingEnergyStateObserverTokens.append(
            center.addObserver(
                forName: UIDevice.batteryStateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshTemporaryRouteTrackingStateIfNeeded()
                }
            }
        )
        temporaryRouteTrackingEnergyStateObserverTokens.append(
            center.addObserver(
                forName: Notification.Name.NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshTemporaryRouteTrackingStateIfNeeded()
                }
            }
        )
    }

    private func notificationAuthorizationStatus() async -> UNAuthorizationStatus {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus)
            }
        }
    }

    private func requestNotificationAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                continuation.resume(returning: granted)
            }
        }
    }

    private func scheduleTemporaryRouteTrackingStoppedNotificationIfNeeded() {
        guard temporaryRouteTrackingStopNotificationEnabled else { return }
        guard let endsAt = temporaryRouteTrackingEndsAt, endsAt > .now else { return }

        Task { @MainActor in
            guard temporaryRouteTrackingStopNotificationEnabled,
                  temporaryRouteTrackingEndsAt == endsAt else {
                return
            }

            let authorizationStatus = await notificationAuthorizationStatus()
            guard authorizationStatus == .authorized ||
                authorizationStatus == .provisional ||
                authorizationStatus == .ephemeral else {
                cancelTemporaryRouteTrackingStoppedNotification()
                return
            }

            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = "Real route tracking stopped"
            content.body = "Moves switched back to lower-power tracking."
            content.sound = .default

            let interval = max(endsAt.timeIntervalSinceNow, 1)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let request = UNNotificationRequest(
                identifier: Self.stopNotificationIdentifier,
                content: content,
                trigger: trigger
            )

            center.removePendingNotificationRequests(withIdentifiers: [Self.stopNotificationIdentifier])
            center.add(request) { _ in }
        }
    }

    private func cancelTemporaryRouteTrackingStoppedNotification() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [Self.stopNotificationIdentifier]
        )
    }

    private func notifyTemporaryRouteTrackingStoppedImmediatelyIfNeeded() {
        guard temporaryRouteTrackingStopNotificationEnabled else { return }

        Task { @MainActor in
            cancelTemporaryRouteTrackingStoppedNotification()

            guard temporaryRouteTrackingStopNotificationEnabled else { return }

            let authorizationStatus = await notificationAuthorizationStatus()
            guard authorizationStatus == .authorized ||
                authorizationStatus == .provisional ||
                authorizationStatus == .ephemeral else {
                return
            }

            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = "Real route tracking stopped"
            content.body = "Moves switched back to lower-power tracking."
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: Self.stopNotificationIdentifier,
                content: content,
                trigger: nil
            )

            center.removePendingNotificationRequests(withIdentifiers: [Self.stopNotificationIdentifier])
            center.add(request) { _ in }
        }
    }
}

extension MovesLocationCaptureManager: @preconcurrency CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager !== oneShotManager else { return }
        handleAuthorization(manager.authorizationStatus)
    }

    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard manager !== oneShotManager else { return }
        guard isBackgroundLocationListeningEnabled else { return }

        refreshTemporaryRouteTrackingStateIfNeeded()

        let visitTimestamp = visit.arrivalDate == .distantPast ? Date.now : visit.arrivalDate
        let visitLocation = CLLocation(
            coordinate: visit.coordinate,
            altitude: 0,
            horizontalAccuracy: max(visit.horizontalAccuracy, 20),
            verticalAccuracy: -1,
            course: -1,
            speed: -1,
            timestamp: visitTimestamp
        )

        lastCaptureAt = .now

        enqueueCapturePersistence(flushWhenFinished: shouldFlushCapturePromptly) { [weak self] in
            guard let self else { return }
            self.assembler.ingestLocations([visitLocation], source: .visit)
            await self.assembler.ingestVisit(visit)
        }
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        guard manager === self.manager, isLowPowerLocationUpdating || isHighAccuracyMonitoring else { return }
        standardUpdatePauseCount += 1
        manager.stopUpdatingLocation()
        isLowPowerLocationUpdating = false
        isHighAccuracyMonitoring = false
        walkingCandidate = nil

        // Deliberate pauses leave visits and significant changes running. If this
        // configuration should be continuous, try one restart without waiting for
        // a significant change, which a short walk might never produce.
        guard !manager.pausesLocationUpdatesAutomatically, lastUnexpectedPauseRestartAt == nil,
              isMonitoring, isTrackingRoleDecided, isBackgroundLocationListeningEnabled,
              isAuthorizedForTracking, manager.authorizationStatus == authorizationStatus else { return }
        lastUnexpectedPauseRestartAt = .now
        standardUpdatePauseRestartCount += 1
        refreshTemporaryRouteTrackingStateIfNeeded()
        applyTrackingConfiguration()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard !locations.isEmpty else { return }
        let isOneShotCallback = manager === oneShotManager
        let wasTrackingRoute = !isOneShotCallback
            && (isHighAccuracyMonitoring || isTemporaryRouteTrackingActive)

        refreshTemporaryRouteTrackingStateIfNeeded()

        var locations = locations
        if !isOneShotCallback {
            locations.sort { $0.timestamp < $1.timestamp }
            let now = Date.now
            if let restart = lastUnexpectedPauseRestartAt, let newest = locations.last,
               newest.timestamp.timeIntervalSince(restart) >= 60,
               (0...30).contains(now.timeIntervalSince(newest.timestamp)) {
                lastUnexpectedPauseRestartAt = nil
            }
            if isMonitoring, isBackgroundLocationListeningEnabled, isAuthorizedForTracking,
               !isLowPowerLocationUpdating, !isHighAccuracyMonitoring {
                applyTrackingConfiguration()
            }
            evaluateMovement(in: locations, now: now)
            if wasTrackingRoute {
                locations = RouteTrackingFixRules.thinned(locations, after: lastRouteTrackingLocation)
                guard let last = locations.last else { return }
                lastRouteTrackingLocation = last
            }
        }

        lastCaptureAt = .now
        #if os(iOS)
        recordCarAudioConnection(at: locations.last?.timestamp)
        #endif
        let source: LocationSampleSource
        if isOneShotCallback {
            // Only the dedicated requestLocation manager may consume this
            // source. A passive callback on the monitoring manager must remain
            // a significant-change/route callback even while a one-shot is in
            // flight.
            guard let pendingSource = pendingOneShotLocationSource else { return }
            source = pendingSource
            pendingOneShotLocationSource = nil
        } else {
            guard wasTrackingRoute || isBackgroundLocationListeningEnabled else { return }
            source = wasTrackingRoute ? .routeTracking : .significantChange
        }
        if source == .timelineOpen {
            timelineRefreshTimeoutTask?.cancel()
            timelineRefreshTimeoutTask = nil
        }
        let capturedLocations: [CLLocation]
        if source == .manualPreciseCapture {
            capturedLocations = locations
                .filter {
                    $0.horizontalAccuracy >= 0
                        && $0.timestamp <= .now
                        && Date.now.timeIntervalSince($0.timestamp) <= 30
                }
                .min { $0.horizontalAccuracy < $1.horizontalAccuracy }
                .map { [$0] } ?? []
            finishPreciseLocationSampleRequest()
            if capturedLocations.isEmpty {
                lastErrorMessage = "No usable location fix was returned. Try again in a moment."
            }
        } else if source == .timelineOpen {
            let requestedAt = timelineRefreshRequestedAt ?? .now
            timelineRefreshRequestedAt = nil
            capturedLocations = locations
                .filter {
                    $0.horizontalAccuracy >= 0
                        && $0.timestamp >= requestedAt.addingTimeInterval(-2)
                        && $0.timestamp <= .now
                        && Date.now.timeIntervalSince($0.timestamp) <= 60
                }
                .sorted { $0.timestamp < $1.timestamp }
        } else {
            capturedLocations = locations
        }
        guard !capturedLocations.isEmpty else { return }
        lastLocationBatchSize = capturedLocations.count
        lastLocationHorizontalAccuracy = capturedLocations.last?.horizontalAccuracy
        locationCallbackCounts[source.rawValue, default: 0] += capturedLocations.count
        if source == .routeTracking {
            recentRouteTrackingLocationCount += capturedLocations.count
            routeTrackingCallbackDates.append(.now)
            if routeTrackingCallbackDates.count > 64 {
                routeTrackingCallbackDates.removeFirst(routeTrackingCallbackDates.count - 64)
            }
        }

        if source == .routeTracking {
            // Queue the fixes before any Live Activity suspension or stop task.
            assembler.ingestLocations(capturedLocations, source: source)
            if shouldFlushCapturePromptly { assembler.flushPendingChanges() }
            let fixes = capturedLocations.map { LiveRouteTrackingFix(date: $0.timestamp, coordinate: $0.coordinate) }
            liveRoutePresentation.record(fixes)
            if liveRouteRestoreTask != nil {
                fixesDuringLiveRouteRestore = Array((fixesDuringLiveRouteRestore + fixes).suffix(600))
            }
            let endsAt = temporaryRouteTrackingEndsAt
            Task { await routeTrackingLiveActivity.record(capturedLocations, endsAt: endsAt) }
        } else {
            enqueueCapturePersistence(flushWhenFinished: shouldFlushCapturePromptly) { [weak self] in
                self?.assembler.ingestLocations(capturedLocations, source: source)
            }
        }
    }

    #if os(iOS)
    /// The route describes the present, so only a fresh fix may carry it.
    /// Kept at most once a minute during precise route tracking.
    private func recordCarAudioConnection(at date: Date?) {
        guard let date, abs(date.timeIntervalSinceNow) <= 60,
              lastCarAudioObservation.map({ date.timeIntervalSince($0) >= 60 }) ?? true,
              CarAudioEvidence.isConnected else { return }
        let context = ModelContext(modelContainer)
        do {
            try MotionEvidenceDay.record(
                [CarAudioEvidence.observation(at: date)],
                device: CarAudioEvidence.deviceKey(DeviceIdentityStore.currentIdentifier), context: context
            )
            try context.save()
            lastCarAudioObservation = date
        } catch {
            print("Car connection not kept: \(error.localizedDescription)")
        }
    }
    #endif

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let nsError = error as NSError

        if manager === oneShotManager, pendingOneShotLocationSource == .timelineOpen {
            pendingOneShotLocationSource = nil
            timelineRefreshRequestedAt = nil
            timelineRefreshTimeoutTask?.cancel()
            timelineRefreshTimeoutTask = nil
        }

        if nsError.domain == kCLErrorDomain,
           nsError.code == CLError.locationUnknown.rawValue {
            if manager === oneShotManager,
               pendingOneShotLocationSource == .manualPreciseCapture {
                pendingOneShotLocationSource = nil
                finishPreciseLocationSampleRequest()
                lastErrorMessage = "No usable location fix was returned. Try again in a moment."
            }
            return
        }

        lastCoreLocationErrorCode = "\(nsError.domain):\(nsError.code)"
        lastErrorMessage = MovesStoreRecovery.privacySafeMessage(error.localizedDescription)
        if manager === oneShotManager,
           pendingOneShotLocationSource == .manualPreciseCapture {
            pendingOneShotLocationSource = nil
            finishPreciseLocationSampleRequest()
        }
    }
}
