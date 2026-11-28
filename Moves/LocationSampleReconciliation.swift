import Foundation
import CoreLocation

/// Reconstructs a bounded movement excursion from persisted location samples.
///
/// This service deliberately does not manufacture a CLVisit or a precise place
/// departure. A sample-only out-and-back is represented by one automatic move
/// whose canonical endpoints are the known origin; the samples remain the
/// evidence for the route. A later visit can replace the provisional endpoint
/// through the normal repository upsert/deduplication path.
@MainActor
final class LocationSampleReconciliation {
    struct Configuration: Sendable, Equatable {
        var lookback: TimeInterval = 6 * 60 * 60
        var minimumExcursionDistance: CLLocationDistance = 1_000
        var minimumDuration: TimeInterval = 10 * 60
        var returnRadius: CLLocationDistance = 120
        var maximumSampleCount = 256

        init(
            lookback: TimeInterval = 6 * 60 * 60,
            minimumExcursionDistance: CLLocationDistance = 1_000,
            minimumDuration: TimeInterval = 10 * 60,
            returnRadius: CLLocationDistance = 120,
            maximumSampleCount: Int = 256
        ) {
            self.lookback = max(lookback, 0)
            self.minimumExcursionDistance = max(minimumExcursionDistance, 0)
            self.minimumDuration = max(minimumDuration, 0)
            self.returnRadius = max(returnRadius, 0)
            self.maximumSampleCount = max(maximumSampleCount, 1)
        }
    }

    enum TimingConfidence: String, Codable, CaseIterable, Sendable {
        /// The first sample away from the origin is an observation, not a
        /// departure timestamp. This is the only timing confidence this
        /// sample-only service may assign.
        case weak
    }

    enum SkipReason: String, Codable, CaseIterable, Sendable {
        case noTriggerSamples
        case noSamplesInBoundedWindow
        case insufficientOutAndBackEvidence
        case authoritativeData
    }

    enum Status: Equatable, Sendable {
        case created
        case updated
        case noChange(SkipReason)
    }

    struct Result: Equatable, Sendable {
        let status: Status
        let moveID: UUID?
        let transportMode: TransportMode?
        let timingConfidence: TimingConfidence?
        let sampleCount: Int

        static func noChange(_ reason: SkipReason, sampleCount: Int = 0) -> Self {
            Self(
                status: .noChange(reason),
                moveID: nil,
                transportMode: nil,
                timingConfidence: nil,
                sampleCount: sampleCount
            )
        }
    }

    private let configuration: Configuration

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Reconcile after `triggerSamples` have been persisted.
    ///
    /// The caller supplies the last known place before the excursion. The
    /// repository query is intentionally limited to `configuration.lookback`
    /// from the newest trigger sample and the materialized candidate set is
    /// capped before any inference or relationship mutation is attempted.
    func reconcile(
        afterPersisting triggerSamples: [LocationSample],
        from origin: VisitPlace,
        using repository: TimelineRepository
    ) throws -> Result {
        let validTriggers = triggerSamples.filter(Self.isUsableSample)
        guard let newestTrigger = validTriggers.max(by: { $0.timestamp < $1.timestamp }) else {
            return .noChange(.noTriggerSamples)
        }

        // A manual precise capture, imported route, or Health workout is
        // explicit user/source data. It may not be reinterpreted as a sample
        // reconstruction merely because it was persisted in this batch.
        guard validTriggers.contains(where: Self.isEligibleEvidenceSample) else {
            return .noChange(.authoritativeData)
        }

        let lowerBound = newestTrigger.timestamp.addingTimeInterval(-configuration.lookback)
        let persisted = try repository.samples(
            from: lowerBound,
            to: newestTrigger.timestamp
        )
        let boundedSamples = boundedUniqueSamples(persisted + validTriggers)
        guard !boundedSamples.isEmpty else {
            return .noChange(.noSamplesInBoundedWindow)
        }

        let originTime = max(
            origin.arrivalDate,
            origin.departureDate.map { $0 == .distantFuture } == true
                ? origin.arrivalDate
                : (origin.departureDate ?? origin.arrivalDate)
        )
        let candidates = boundedSamples
            .filter(Self.isEligibleEvidenceSample)
            .filter { $0.timestamp > originTime }
            .sorted { $0.timestamp < $1.timestamp }

        guard !candidates.isEmpty else {
            return .noChange(.noSamplesInBoundedWindow)
        }

        let originLocation = CLLocation(
            coordinate: origin.coordinate,
            altitude: 0,
            horizontalAccuracy: max(origin.horizontalAccuracy, 20),
            verticalAccuracy: -1,
            course: -1,
            speed: -1,
            timestamp: candidates[0].timestamp
        )
        let distances = candidates.map { originLocation.distance(from: $0.asLocation) }
        let effectiveReturnRadius = max(
            configuration.returnRadius,
            max(origin.horizontalAccuracy, 0) + (candidates.map(\.horizontalAccuracy).max() ?? 0)
        )
        let excursionThreshold = max(
            configuration.minimumExcursionDistance,
            effectiveReturnRadius * 3
        )

        guard let farthest = distances.enumerated().max(by: { $0.element < $1.element }),
              farthest.element >= excursionThreshold,
              farthest.offset + 1 < distances.count,
              let departureIndex = distances[..<farthest.offset].firstIndex(where: { $0 > effectiveReturnRadius }),
              let returnIndex = distances[(farthest.offset + 1)...].firstIndex(where: { $0 <= effectiveReturnRadius }),
              returnIndex > departureIndex else {
            return .noChange(.insufficientOutAndBackEvidence, sampleCount: candidates.count)
        }

        let excursionSamples = Array(candidates[departureIndex...returnIndex])
        guard let first = excursionSamples.first,
              let last = excursionSamples.last,
              last.timestamp > first.timestamp,
              last.timestamp.timeIntervalSince(first.timestamp) >= configuration.minimumDuration else {
            return .noChange(.insufficientOutAndBackEvidence, sampleCount: excursionSamples.count)
        }

        let locations = [
            originLocation,
        ] + excursionSamples.map(\.asLocation)
        let distance = Self.totalDistance(for: locations)
        let duration = last.timestamp.timeIntervalSince(first.timestamp)
        let transportMode = Self.inferTransportMode(
            from: locations,
            distanceMeters: distance,
            duration: duration
        )

        // Existing explicit metadata wins even when it is not attached to the
        // samples currently in the bounded window.
        let existingMoves = uniqueMoves(from: origin.outgoingMoves + origin.incomingMoves)
        guard !existingMoves.contains(where: {
            overlaps($0, startDate: first.timestamp, endDate: last.timestamp)
                && Self.isAuthoritative($0)
        }) else {
            return .noChange(.authoritativeData, sampleCount: excursionSamples.count)
        }

        let hadAutomaticMove = existingMoves.contains {
            overlaps($0, startDate: first.timestamp, endDate: last.timestamp)
                && !$0.transportModeProvenance.isAuthoritativeForReconciliation
        } || excursionSamples.contains {
            guard let move = $0.moveSegment else { return false }
            return !Self.isAuthoritative(move)
        }

        // `upsertMove` is the repository's canonical deduplication boundary.
        // Keeping both endpoints on the known origin makes this operation
        // idempotent and lets a later visit converge onto the same move by the
        // existing endpoint/time/distance matching rules.
        let move = try repository.upsertMove(
            startPlace: origin,
            endPlace: origin,
            startDate: first.timestamp,
            endDate: last.timestamp,
            transportMode: transportMode,
            distanceMeters: distance,
            stepCount: nil,
            samples: excursionSamples
        )

        return Result(
            status: hadAutomaticMove ? .updated : .created,
            moveID: move.id,
            transportMode: move.transportMode,
            timingConfidence: .weak,
            sampleCount: excursionSamples.count
        )
    }

    private func boundedUniqueSamples(_ samples: [LocationSample]) -> [LocationSample] {
        var seen = Set<String>()
        let ordered = samples
            .filter(Self.isUsableSample)
            .sorted { $0.timestamp < $1.timestamp }
            .filter { sample in
                let key = "\(sample.dedupeKey)|\(sample.timestamp.timeIntervalSinceReferenceDate)|\(sample.latitude)|\(sample.longitude)|\(sample.sourceRawValue)"
                return seen.insert(key).inserted
            }

        guard ordered.count > configuration.maximumSampleCount else { return ordered }
        return Array(ordered.suffix(max(configuration.maximumSampleCount, 1)))
    }

    private static func isUsableSample(_ sample: LocationSample) -> Bool {
        CLLocationCoordinate2DIsValid(sample.coordinate)
            && sample.timestamp.timeIntervalSinceReferenceDate.isFinite
            && sample.horizontalAccuracy >= 0
            && sample.horizontalAccuracy <= 250
    }

    private static func isEligibleEvidenceSample(_ sample: LocationSample) -> Bool {
        guard isUsableSample(sample) else { return false }
        switch sample.source {
        case .fileRouteImport, .healthWorkoutRoute, .manualPreciseCapture:
            return false
        default:
            break
        }

        if let move = sample.moveSegment, isAuthoritative(move) {
            return false
        }
        return true
    }

    private static func isAuthoritative(_ move: MoveSegment) -> Bool {
        move.transportModeProvenance.isAuthoritativeForReconciliation
            || move.manualRouteCoordinatesData != nil
            || move.importedRouteData != nil
            || move.usesHealthWorkoutRoute
            || move.usesImportedRoute
            || move.isExcludedFromConnectionStatistics
            || !(move.comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private func overlaps(_ move: MoveSegment, startDate: Date, endDate: Date) -> Bool {
        move.startDate <= endDate && move.endDate >= startDate
    }

    private func uniqueMoves(from moves: [MoveSegment]) -> [MoveSegment] {
        var seen = Set<UUID>()
        return moves.filter { seen.insert($0.id).inserted }
    }

    private static func inferTransportMode(
        from locations: [CLLocation],
        distanceMeters: CLLocationDistance,
        duration: TimeInterval
    ) -> TransportMode {
        // This is only a motion candidate. ImportedTransportModeInference is
        // intentionally not allowed to make a final plane decision here; the
        // sample-only interval has weak timing and no trustworthy terrestrial
        // route result. Automatic Plane classification remains owned by
        // AutomaticPlaneResolver in the visit-driven pipeline.
        switch ImportedTransportModeInference.infer(
            from: locations,
            distanceMeters: distanceMeters,
            duration: duration
        ) {
        case .some(.plane), .none:
            return .unknown
        case .some(let mode):
            return mode
        }
    }

    private static func totalDistance(for locations: [CLLocation]) -> CLLocationDistance {
        guard locations.count > 1 else { return 0 }
        return zip(locations, locations.dropFirst()).reduce(0) { total, pair in
            total + pair.0.distance(from: pair.1)
        }
    }
}

private extension TransportModeProvenance {
    var isAuthoritativeForReconciliation: Bool {
        switch self {
        case .manual, .imported, .healthWorkout:
            return true
        case .automatic:
            return false
        }
    }
}
