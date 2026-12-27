import CoreLocation
import MapKit
@testable import Moves

/// The recording, trip and route rules in force on 14 September 2026, kept as a reference to
/// compare later changes with. Copied from commit 6d7b73cd; do not improve them here.
///
/// Only the surroundings differ: values replace the database, Core Motion and Apple Maps.
enum SeptemberReference {
    struct Visit {
        var arrival: Date
        var departure: Date?
        var coordinate: CLLocationCoordinate2D
        var accuracy: CLLocationAccuracy = 20
    }

    struct Trip {
        let start: Date
        let end: Date
        let mode: TransportMode
        let distance: CLLocationDistance
        let fixes: [CLLocation]
    }

    // MARK: Recording (SwiftDataTimelineRepository.appendSamples)

    /// A fix within five minutes and 120 m of a stored one was dropped. Expects fixes in order.
    static func recorded(_ fixes: [CLLocation]) -> [CLLocation] {
        fixes.reduce(into: []) { stored, fix in
            let isKnown = stored.reversed().prefix { fix.timestamp.timeIntervalSince($0.timestamp) <= 5 * 60 }
                .contains { $0.distance(from: fix) <= 120 }
            if !isKnown { stored.append(fix) }
        }
    }

    // MARK: Trips (DefaultTimelineAssembler.ingestVisit)

    /// One trip between two consecutive visits; nothing without a visit.
    static func trips(
        visits: [Visit], fixes: [CLLocation], motion: [MotionActivityInterval]
    ) -> [Trip] {
        let stored = recorded(fixes.sorted { $0.timestamp < $1.timestamp })
        let visits = visits.sorted { $0.arrival < $1.arrival }
        return zip(visits, visits.dropFirst()).compactMap { previous, visit in
            let end = visit.arrival
            let departure = previous.departure ?? inferredDeparture(from: previous, end: end, fixes: stored)
            let start = min(max(departure, previous.arrival), end)
            guard end.timeIntervalSince(start) > 60 else { return nil }
            let between = stored.filter { $0.timestamp >= start && $0.timestamp <= end }
            let locations = [endpoint(previous, at: start)] + between + [endpoint(visit, at: end)]
            return Trip(start: start, end: end, mode: mode(start: start, end: end, locations: locations, motion: motion),
                        distance: totalDistance(for: locations), fixes: between)
        }
    }

    private static func inferredDeparture(from visit: Visit, end: Date, fixes: [CLLocation]) -> Date {
        let place = CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)
        let radius = max(visit.accuracy * 1.8, 80)
        let away = fixes.first { $0.timestamp >= visit.arrival && $0.timestamp <= end && $0.distance(from: place) >= radius }
        return min(away?.timestamp ?? end, end)
    }

    private static func endpoint(_ visit: Visit, at date: Date) -> CLLocation {
        CLLocation(coordinate: visit.coordinate, altitude: 0, horizontalAccuracy: max(visit.accuracy, 20),
                   verticalAccuracy: -1, course: -1, speed: -1, timestamp: date)
    }

    // MARK: Transport mode (CoreMotionTransportClassifier)

    private static let minimumDistanceForNonStationaryOverride: CLLocationDistance = 450

    /// Counts motion updates by confidence, however long each of them lasted.
    static func mode(
        start: Date, end: Date, locations: [CLLocation], motion: [MotionActivityInterval]
    ) -> TransportMode {
        let fallback = inferFromSpeed(locations)
        var scores: [TransportMode: Int] = [:]
        for update in motion where update.endDate > start && update.startDate < end && update.mode != .unknown {
            scores[update.mode, default: 0] += update.confidence
        }
        // The original left ties to chance; a fixed order keeps the report stable.
        let best = scores.max { ($0.value, $1.key.rawValue) < ($1.value, $0.key.rawValue) }?.key ?? fallback
        let corrected = correctedModeIfNeeded(best, fallback: fallback, locations: locations)
        return refinedLongDistanceMode(for: corrected, fallback: fallback, locations: locations)
    }

    private static func inferFromSpeed(_ locations: [CLLocation]) -> TransportMode {
        let validSpeeds = locations.map(\.speed).filter { $0 >= 0 }

        let averageSpeed: CLLocationSpeed
        if validSpeeds.isEmpty {
            guard
                let first = locations.first,
                let last = locations.last,
                last.timestamp > first.timestamp
            else {
                return .unknown
            }

            let distance = first.distance(from: last)
            averageSpeed = distance / last.timestamp.timeIntervalSince(first.timestamp)
        } else {
            averageSpeed = validSpeeds.reduce(0, +) / Double(validSpeeds.count)
        }

        switch averageSpeed {
        case ..<0.7:
            return .stationary
        case ..<2.0:
            return .walking
        case ..<4.5:
            return .running
        case ..<9.0:
            return .cycling
        case ..<32:
            return .automotive
        case ..<75:
            return .train
        default:
            return .plane
        }
    }

    private static func correctedModeIfNeeded(
        _ candidate: TransportMode,
        fallback: TransportMode,
        locations: [CLLocation]
    ) -> TransportMode {
        guard candidate == .stationary else { return candidate }

        let traveledDistance = Self.totalDistance(for: locations)
        guard traveledDistance >= Self.minimumDistanceForNonStationaryOverride else {
            return candidate
        }

        if fallback != .stationary && fallback != .unknown {
            return fallback
        }

        let maxObservedSpeed = locations
            .map(\.speed)
            .filter { $0 >= 0 }
            .max() ?? -1

        switch maxObservedSpeed {
        case 9...:
            return .automotive
        case 4.5...:
            return .cycling
        case 2.0...:
            return .running
        case 0.8...:
            return .walking
        default:
            break
        }

        let directDistance = Self.straightLineDistance(for: locations)
        if directDistance >= 1_500 {
            return .automotive
        }
        if directDistance >= 500 {
            return .cycling
        }
        return .walking
    }

    private static func refinedLongDistanceMode(
        for candidate: TransportMode,
        fallback: TransportMode,
        locations: [CLLocation]
    ) -> TransportMode {
        switch candidate {
        case .walking, .running, .swimming, .cycling, .train, .plane, .boat:
            return candidate
        default:
            break
        }

        let directDistance = Self.straightLineDistance(for: locations)
        let averageSpeed = Self.averageSpeed(for: locations)
        let maxObservedSpeed = Self.maxObservedSpeed(for: locations)
        let baseline = candidate == .stationary ? fallback : candidate

        if maxObservedSpeed >= 80 ||
            averageSpeed >= 55 ||
            (directDistance >= 120_000 && averageSpeed >= 40) {
            return .plane
        }

        if averageSpeed >= 16 &&
            directDistance >= 18_000 &&
            baseline != .cycling &&
            baseline != .walking &&
            baseline != .running {
            return .train
        }

        return candidate
    }

    private static func totalDistance(for locations: [CLLocation]) -> CLLocationDistance {
        guard locations.count > 1 else { return 0 }
        return zip(locations, locations.dropFirst()).reduce(0) { partialResult, pair in
            partialResult + pair.0.distance(from: pair.1)
        }
    }

    private static func averageSpeed(for locations: [CLLocation]) -> CLLocationSpeed {
        let validSpeeds = locations.map(\.speed).filter { $0 >= 0 }
        if !validSpeeds.isEmpty {
            return validSpeeds.reduce(0, +) / Double(validSpeeds.count)
        }

        guard
            let first = locations.first,
            let last = locations.last,
            last.timestamp > first.timestamp
        else {
            return 0
        }

        return first.distance(from: last) / last.timestamp.timeIntervalSince(first.timestamp)
    }

    private static func maxObservedSpeed(for locations: [CLLocation]) -> CLLocationSpeed {
        locations
            .map(\.speed)
            .filter { $0 >= 0 }
            .max() ?? 0
    }

    private static func straightLineDistance(for locations: [CLLocation]) -> CLLocationDistance {
        guard let first = locations.first, let last = locations.last else { return 0 }
        return first.distance(from: last)
    }

    // MARK: Route (RoadRouteMatcher.resolveCoordinates)

    typealias Directions = (CLLocationCoordinate2D, CLLocationCoordinate2D) async -> [[CLLocationCoordinate2D]]?

    /// - Parameter directions: The ways the map knows, or `nil` when it refuses to answer now.
    static func route(
        through fallback: [CLLocationCoordinate2D], transportMode: TransportMode, directions: Directions
    ) async -> [CLLocationCoordinate2D] {
        let anchorIndices = Coordinates.sampleAnchorIndices(from: fallback, maximumCount: anchorLimit(for: transportMode))
        guard anchorIndices.count > 1 else { return fallback }
        var matchedCoordinates: [CLLocationCoordinate2D] = []
        var matchedSegmentCount = 0

        for (startIndex, endIndex) in zip(anchorIndices, anchorIndices.dropFirst()) {
            let start = fallback[startIndex]
            let end = fallback[endIndex]
            let recordedSegment = Array(fallback[startIndex...endIndex])
            guard Coordinates.distanceMeters(from: start, to: end) >= minimumMatchDistance(for: transportMode) else {
                Coordinates.append(recordedSegment, to: &matchedCoordinates)
                continue
            }
            // One refused request gave up the whole trip.
            guard let candidates = await directions(start, end) else { return fallback }
            let best = candidates.filter {
                Plausibility.isAcceptable($0, comparedTo: recordedSegment, transportMode: transportMode)
            }.min {
                Plausibility.selectionScore(for: $0, comparedTo: recordedSegment)
                    < Plausibility.selectionScore(for: $1, comparedTo: recordedSegment)
            }
            if best != nil { matchedSegmentCount += 1 }
            Coordinates.append(best ?? recordedSegment, to: &matchedCoordinates)
        }

        guard matchedSegmentCount > 0 else { return fallback }
        let resolved = Coordinates.dedupeSequentialCoordinates(matchedCoordinates, minimumDistanceMeters: 6)
        return Plausibility.isAcceptable(resolved, comparedTo: fallback, transportMode: transportMode) ? resolved : fallback
    }

    private static func minimumMatchDistance(for mode: TransportMode) -> CLLocationDistance {
        switch mode {
        case .walking, .running:
            return 25
        case .cycling:
            return 35
        case .swimming:
            return 45
        case .automotive:
            // Keep car routes snappable for short urban hops (e.g. nearby hotels/blocks).
            return 20
        case .train:
            return 90
        case .plane:
            return 120
        default:
            return 60
        }
    }

    private static func anchorLimit(for mode: TransportMode) -> Int {
        switch mode {
        case .walking, .running:
            return 6
        case .cycling:
            return 6
        case .swimming:
            return 4
        case .automotive:
            return 6
        case .train:
            return 5
        case .plane:
            return 2
        default:
            return 4
        }
    }

    static func length(of coordinates: [CLLocationCoordinate2D]) -> CLLocationDistance {
        zip(coordinates, coordinates.dropFirst()).reduce(0) { $0 + Coordinates.distanceMeters(from: $1.0, to: $1.1) }
    }

    enum Coordinates {
        static func dedupeSequentialCoordinates(
            _ coordinates: [CLLocationCoordinate2D],
            minimumDistanceMeters: CLLocationDistance
        ) -> [CLLocationCoordinate2D] {
            guard let first = coordinates.first else { return [] }

            var deduped: [CLLocationCoordinate2D] = [first]
            deduped.reserveCapacity(coordinates.count)

            for coordinate in coordinates.dropFirst() {
                if distanceMeters(from: deduped[deduped.count - 1], to: coordinate) < minimumDistanceMeters {
                    continue
                }
                deduped.append(coordinate)
            }

            if deduped.count == 1,
               let last = coordinates.last,
               distanceMeters(from: first, to: last) > 0 {
                deduped.append(last)
            }

            return deduped
        }

        static func sampleAnchorIndices(
            from coordinates: [CLLocationCoordinate2D],
            maximumCount: Int
        ) -> [Int] {
            guard !coordinates.isEmpty else { return [] }
            guard maximumCount > 1 else { return [coordinates.startIndex] }
            guard coordinates.count > maximumCount else {
                return Array(coordinates.indices)
            }

            let step = Double(coordinates.count - 1) / Double(maximumCount - 1)
            var sampledIndices: [Int] = []
            sampledIndices.reserveCapacity(maximumCount)

            for index in 0..<maximumCount {
                let rawIndex = Int((Double(index) * step).rounded(.toNearestOrAwayFromZero))
                sampledIndices.append(min(rawIndex, coordinates.count - 1))
            }

            var dedupedIndices: [Int] = []
            dedupedIndices.reserveCapacity(sampledIndices.count)

            for index in sampledIndices {
                guard dedupedIndices.last != index else { continue }

                let isEndpoint = index == coordinates.startIndex || index == coordinates.index(before: coordinates.endIndex)
                if !isEndpoint,
                   let previousIndex = dedupedIndices.last,
                   distanceMeters(from: coordinates[previousIndex], to: coordinates[index]) < 25 {
                    continue
                }

                dedupedIndices.append(index)
            }

            let lastIndex = coordinates.index(before: coordinates.endIndex)
            if dedupedIndices.last != lastIndex {
                dedupedIndices.append(lastIndex)
            }

            return dedupedIndices
        }

        static func append(_ coordinates: [CLLocationCoordinate2D], to route: inout [CLLocationCoordinate2D]) {
            guard !coordinates.isEmpty else { return }

            if route.isEmpty {
                route.append(contentsOf: coordinates)
                return
            }

            let first = coordinates[coordinates.startIndex]
            if let last = route.last, distanceMeters(from: last, to: first) < 4 {
                route.append(contentsOf: coordinates.dropFirst())
                return
            }

            route.append(contentsOf: coordinates)
        }

        static func distanceMeters(
            from lhs: CLLocationCoordinate2D,
            to rhs: CLLocationCoordinate2D
        ) -> CLLocationDistance {
            CLLocation(latitude: lhs.latitude, longitude: lhs.longitude)
                .distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
        }
    }

    enum Plausibility {
        static func isAcceptable(
            _ matched: [CLLocationCoordinate2D],
            comparedTo recorded: [CLLocationCoordinate2D],
            transportMode: TransportMode
        ) -> Bool {
            guard matched.count > 1 else { return false }
            guard recorded.count > 2 else { return true }

            let recordedDistance = SeptemberReference.length(of: recorded)
            guard recordedDistance >= 50 else { return true }

            let matchedDistance = SeptemberReference.length(of: matched)
            let maximumDistance = max(
                recordedDistance * maximumLengthRatio(for: transportMode),
                recordedDistance + absoluteLengthAllowance(for: transportMode)
            )
            guard matchedDistance <= maximumDistance else {
                return false
            }

            let maximumDeviation = maximumRecordedPointDeviation(
                recorded,
                from: matched
            )
            return maximumDeviation <= corridorAllowance(for: transportMode)
        }

        static func selectionScore(
            for matched: [CLLocationCoordinate2D],
            comparedTo recorded: [CLLocationCoordinate2D]
        ) -> CLLocationDistance {
            guard !recorded.isEmpty else {
                return SeptemberReference.length(of: matched)
            }

            let meanDeviation = recorded.reduce(0) { partialResult, coordinate in
                partialResult + minimumDistance(from: coordinate, to: matched)
            } / Double(recorded.count)
            let lengthDifference = abs(SeptemberReference.length(of: matched) - SeptemberReference.length(of: recorded))
            return meanDeviation + (lengthDifference * 0.05)
        }

        private static func maximumRecordedPointDeviation(
            _ recorded: [CLLocationCoordinate2D],
            from matched: [CLLocationCoordinate2D]
        ) -> CLLocationDistance {
            let intermediatePoints = recorded.dropFirst().dropLast()
            return intermediatePoints.reduce(0) { maximum, coordinate in
                max(maximum, minimumDistance(from: coordinate, to: matched))
            }
        }

        private static func minimumDistance(
            from coordinate: CLLocationCoordinate2D,
            to polyline: [CLLocationCoordinate2D]
        ) -> CLLocationDistance {
            guard let first = polyline.first else {
                return .greatestFiniteMagnitude
            }
            guard polyline.count > 1 else {
                return SeptemberReference.Coordinates.distanceMeters(from: coordinate, to: first)
            }

            let point = MKMapPoint(coordinate)
            var minimumDistance = CLLocationDistance.greatestFiniteMagnitude

            for pair in zip(polyline, polyline.dropFirst()) {
                let start = MKMapPoint(pair.0)
                let end = MKMapPoint(pair.1)
                let deltaX = end.x - start.x
                let deltaY = end.y - start.y
                let squaredLength = (deltaX * deltaX) + (deltaY * deltaY)

                let projection: MKMapPoint
                if squaredLength == 0 {
                    projection = start
                } else {
                    let rawFraction = (
                        ((point.x - start.x) * deltaX) +
                        ((point.y - start.y) * deltaY)
                    ) / squaredLength
                    let fraction = min(max(rawFraction, 0), 1)
                    projection = MKMapPoint(
                        x: start.x + (deltaX * fraction),
                        y: start.y + (deltaY * fraction)
                    )
                }

                minimumDistance = min(minimumDistance, point.distance(to: projection))
            }

            return minimumDistance
        }

        private static func maximumLengthRatio(for mode: TransportMode) -> Double {
            switch mode {
            case .walking, .running:
                return 1.45
            case .cycling:
                return 1.5
            case .automotive:
                return 1.5
            case .train:
                return 1.8
            default:
                return 2
            }
        }

        private static func absoluteLengthAllowance(for mode: TransportMode) -> CLLocationDistance {
            switch mode {
            case .walking, .running:
                return 500
            case .cycling:
                return 800
            case .automotive:
                return 1_500
            case .train:
                return 3_000
            default:
                return 1_500
            }
        }

        private static func corridorAllowance(for mode: TransportMode) -> CLLocationDistance {
            switch mode {
            case .walking, .running:
                return 350
            case .cycling:
                return 500
            case .automotive:
                return 1_000
            case .train:
                return 2_500
            default:
                return 1_000
            }
        }
    }
}
