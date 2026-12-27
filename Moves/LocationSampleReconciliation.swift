import Foundation
import CoreLocation
import MapKit
import SwiftData
#if os(iOS)
import AVFAudio
import CoreMotion
#endif

enum JourneyWindowKind: Sendable, Equatable { case movement, stationary, unknown, unobserved }
enum JourneyWindowConfidence: Sendable, Equatable { case weak, supported }

/// Immutable source evidence. Adjacent windows can share an observed boundary
/// coordinate, while persistence assigns the original sample row only once.
struct ReconstructedJourneyWindow: Sendable {
    let kind: JourneyWindowKind
    var samples: [TimelineSampleSnapshot]
    let startDate: Date
    let endDate: Date
    let transportMode: TransportMode
    let confidence: JourneyWindowConfidence
    var stepCount: Int? = nil
    /// Travel that only Core Motion saw: both bracketing fixes are at the same
    /// place, so the window has no recorded geometry of its own.
    var isMotionOnlyRoundTrip = false
    var pedometerDistanceMeters: Double? = nil
    /// How the mode was chosen. Diagnostics only; never persisted.
    var evidence: TransportEvidenceResolver.Decision? = nil
    /// The railway tracks were not compared with this leg, so an existing train
    /// label must not be replaced by a drive.
    var isRailUnchecked = false

    /// Inaccurate OS observations remain part of the evidence and persistence
    /// transaction, but must not become precise route or speed anchors.
    var routeSamples: [TimelineSampleSnapshot] {
        let reliable = samples.filter { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 250 }
        return reliable.count >= 2 ? reliable : samples
    }
}

struct MotionActivityInterval: Sendable, Equatable, Codable {
    let startDate: Date
    let endDate: Date
    let mode: TransportMode
    let confidence: Int
}

/// Motion evidence available for one reconstruction, separated by installation
/// so one phone's history never classifies another phone's travel.
struct MotionEvidence: Sendable {
    var byDevice: [String: [MotionActivityInterval]]
    var localDeviceIdentifier: String

    /// Legacy records without an installation belong to this device.
    func isLocal(_ device: String) -> Bool { device.isEmpty || device == localDeviceIdentifier }
    func intervals(for device: String) -> [MotionActivityInterval] {
        byDevice[device.isEmpty ? localDeviceIdentifier : device] ?? []
    }
}

/// Records what Core Motion just reported and returns everything known.
typealias MotionEvidenceArchive = @MainActor ([MotionActivityInterval], _ start: Date, _ end: Date) throws -> MotionEvidence

/// A CarPlay / car audio connection noticed during a location fix. It is kept in
/// the motion evidence archive under its own key, so Core Motion queries cannot
/// overwrite it and segmentation never mistakes it for an activity.
enum CarAudioEvidence {
    static func deviceKey(_ device: String) -> String { device + "#carAudio" }

    static func observation(at date: Date) -> MotionActivityInterval {
        MotionActivityInterval(startDate: date, endDate: date.addingTimeInterval(1), mode: .automotive, confidence: 3)
    }

    /// Whether the leg was a drive. A single observation at either end may
    /// belong to the neighbouring leg. A slow walk or run stays one, and
    /// flights and other modes are never replaced.
    static func indicatesDriving(
        _ observations: [MotionActivityInterval], from start: Date, to end: Date,
        mode: TransportMode, distance: CLLocationDistance
    ) -> Bool {
        switch mode {
        case .unknown, .stationary, .automotive, .train, .cycling: break
        case .walking, .running:
            guard distance >= 3 * end.timeIntervalSince(start) else { return false }
        default: return false
        }
        let inLeg = observations.filter { $0.startDate >= start && $0.startDate <= end }
        return inLeg.count >= 2 || inLeg.contains {
            $0.startDate.timeIntervalSince(start) >= 30 && end.timeIntervalSince($0.startDate) >= 30
        }
    }

    #if os(iOS)
    /// Only reads the current route; the audio session is neither configured nor
    /// activated. Bluetooth headsets and speakers use other port types.
    static var isConnected: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .carAudio }
    }
    #endif
}

/// Compact, versioned storage form of observed motion intervals, bucketed by
/// UTC day so that travelling across time zones cannot move evidence.
enum MotionEvidenceCodec {
    static let schemaVersion = 1
    /// Far above any real day; bounds a single synced record to about 100 KB.
    static let maximumIntervalsPerDay = 4_000
    static let dayLength: TimeInterval = 24 * 60 * 60

    static func dayStart(containing date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 / dayLength).rounded(.down) * dayLength)
    }

    private struct Entry: Codable {
        let offset: Int, duration: Int, mode: String, confidence: Int
        init(offset: Int, duration: Int, mode: String, confidence: Int) {
            (self.offset, self.duration, self.mode, self.confidence) = (offset, duration, mode, confidence)
        }
        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            offset = try values.decode(Int.self)
            duration = try values.decode(Int.self)
            mode = try values.decode(String.self)
            confidence = try values.decode(Int.self)
        }
        func encode(to encoder: Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(offset)
            try values.encode(duration)
            try values.encode(mode)
            try values.encode(confidence)
        }
    }

    static func encode(_ intervals: [MotionActivityInterval], dayStart: Date) -> Data {
        let entries = intervals.prefix(maximumIntervalsPerDay).map {
            Entry(offset: Int(($0.startDate.timeIntervalSince(dayStart) * 1_000).rounded()),
                  duration: Int(($0.endDate.timeIntervalSince($0.startDate) * 1_000).rounded()),
                  mode: $0.mode.rawValue, confidence: $0.confidence)
        }
        return (try? JSONEncoder().encode(entries)) ?? Data()
    }

    static func decode(_ data: Data, dayStart: Date) -> [MotionActivityInterval] {
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.map {
            let start = dayStart.addingTimeInterval(Double($0.offset) / 1_000)
            return MotionActivityInterval(startDate: start, endDate: start.addingTimeInterval(Double($0.duration) / 1_000),
                                          mode: TransportMode(rawValue: $0.mode) ?? .unknown, confidence: $0.confidence)
        }
    }

    /// `observed` wins wherever it covers time; stored evidence outside it stays.
    /// Repeating the same query changes nothing, and an expired (empty) query
    /// can never erase what was already kept.
    static func merge(_ stored: [MotionActivityInterval], with observed: [MotionActivityInterval]) -> [MotionActivityInterval] {
        func milliseconds(_ date: Date) -> Date {
            Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000).rounded() / 1_000)
        }
        func piece(_ interval: MotionActivityInterval, _ start: Date, _ end: Date) -> MotionActivityInterval {
            MotionActivityInterval(startDate: start, endDate: end, mode: interval.mode, confidence: interval.confidence)
        }
        func normalized(_ intervals: [MotionActivityInterval]) -> [MotionActivityInterval] {
            intervals.map { piece($0, milliseconds($0.startDate), milliseconds($0.endDate)) }
                .filter { $0.endDate.timeIntervalSince($0.startDate) >= 0.5 }
                .sorted { $0.startDate < $1.startDate }
        }
        let new = normalized(observed)
        var combined = new
        for old in normalized(stored) {
            var cursor = old.startDate
            for interval in new where interval.endDate > cursor && interval.startDate < old.endDate {
                if interval.startDate > cursor { combined.append(piece(old, cursor, interval.startDate)) }
                cursor = max(cursor, interval.endDate)
            }
            if cursor < old.endDate { combined.append(piece(old, cursor, old.endDate)) }
        }
        var result: [MotionActivityInterval] = []
        for interval in normalized(combined) {
            if let last = result.last, last.mode == interval.mode, last.confidence == interval.confidence,
               interval.startDate.timeIntervalSince(last.endDate) < 0.5 {
                result[result.count - 1] = piece(last, last.startDate, max(last.endDate, interval.endDate))
            } else {
                result.append(interval)
            }
        }
        return result
    }
}

/// Combines Core Motion history and GPS fixes into one transport candidate. It
/// is deterministic from its inputs and shared by live, gap-fill and historical
/// classification. A `.plane` result is only a candidate:
/// `AutomaticPlaneResolver` remains the sole plane decision-maker.
enum TransportEvidenceResolver {
    struct Decision: Sendable, Equatable {
        enum Source: String, Sendable { case motion, gps, sustainedWalkingCorrection, speedPlausibility, insufficient }
        let mode: TransportMode
        let source: Source
        let motionCoverage: Double   // fraction of the leg with a positive (non-unknown) motion label
        let excludedSpeedCount: Int  // speeds not treated as movement samples
        /// Motion called the leg walking or running, but the fixes rule that out.
        var exceedsHumanSpeed = false
    }

    private static let minimumDistanceForNonStationaryOverride: CLLocationDistance = 450
    private static let minimumWalkingEvidenceDuration: TimeInterval = 8 * 60
    private static let minimumSupportedActivityDuration: TimeInterval = 2 * 60

    static func resolve(motion: [MotionActivityInterval], locations: [CLLocation], start: Date, end: Date) -> Decision {
        let duration = end.timeIntervalSince(start)
        guard duration > 0 else {
            return Decision(mode: .unknown, source: .insufficient, motionCoverage: 0, excludedSpeedCount: locations.count)
        }
        let movement = movementLocations(locations, start: start, end: end)
        let speeds = movement.map(\.speed).filter { $0 >= 0 }

        var scores: [TransportMode: TimeInterval] = [:]
        var reliable: [TransportMode: TimeInterval] = [:]
        var covered: TimeInterval = 0
        var coveredUntil = start
        for interval in motion.sorted(by: { $0.startDate < $1.startDate }) where interval.mode != .unknown {
            let lower = max(start, interval.startDate)
            let upper = min(end, interval.endDate)
            let overlap = upper.timeIntervalSince(lower)
            guard overlap > 0 else { continue }
            scores[interval.mode, default: 0] += overlap * Double(max(interval.confidence, 1))
            if interval.confidence >= 2 { reliable[interval.mode, default: 0] += overlap }
            covered += max(0, upper.timeIntervalSince(max(lower, coveredUntil)))
            coveredUntil = max(coveredUntil, upper)
        }
        func isSupported(_ mode: TransportMode) -> Bool {
            let time = reliable[mode, default: 0]
            return time >= minimumSupportedActivityDuration && time >= duration * 0.25
        }
        // Ties must not depend on dictionary ordering.
        let ranked = scores.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key.rawValue < $1.key.rawValue }
            .map(\.key)

        let gps = gpsCandidate(locations: movement)
        let distance = totalDistance(movement)
        var mode = ranked.first ?? gps
        var source: Decision.Source = ranked.isEmpty ? .gps : .motion
        // Stops inside a leg must not outvote well-supported travel.
        if mode == .stationary, distance >= minimumDistanceForNonStationaryOverride,
           let travel = ranked.first(where: { $0 != .stationary && isSupported($0) }) {
            mode = travel
        }

        // Core Motion can report the drive which preceded a walk. A sustained,
        // well-observed walking-speed trace outweighs that stale label, but not
        // supported cycling or running: sparse bike fixes look like walking.
        let mayBeWalking = mode == .automotive
            || ((mode == .running || mode == .cycling) && !isSupported(mode))
            || (mode == .stationary && gps == .automotive)
            || (mode == .unknown && ranked.isEmpty)
        if mayBeWalking, isSustainedWalking(movement) {
            mode = .walking
            source = .sustainedWalkingCorrection
        } else if mode == .stationary, distance >= minimumDistanceForNonStationaryOverride {
            source = .gps
            if gps != .stationary && gps != .unknown {
                mode = gps
            } else {
                switch speeds.max() ?? -1 {
                case 9...: mode = .automotive
                case 4.5...: mode = .cycling
                case 2.0...: mode = .running
                case 0.8...: mode = .walking
                default:
                    let direct = straightLineDistance(movement)
                    mode = direct >= 1_500 ? .automotive : (direct >= 500 ? .cycling : .walking)
                }
            }
        } else if ranked.isEmpty, mode == .running, speeds.count < 3 {
            // Two sparse readings cannot tell running from walking or cycling.
            mode = .unknown
        }

        var exceedsHumanSpeed = false
        if source == .motion, mode == .walking || mode == .running,
           let speed = sustainedSpeedBeyondHumanRange(locations, start: start, end: end) {
            // Core Motion can keep reporting steps or a walk aboard a vehicle.
            exceedsHumanSpeed = true
            source = .speedPlausibility
            mode = ranked.first {
                ($0 == .automotive || ($0 == .cycling && speed <= 14)) && reliable[$0, default: 0] >= 60
            } ?? ([.cycling, .automotive, .train, .plane].contains(gps) ? gps : .unknown)
        }

        let refined = refinedLongDistanceCandidate(for: mode, fallback: gps, locations: movement)
        if refined != mode {
            mode = refined
            source = .gps
        }
        return Decision(mode: mode, source: mode == .unknown ? .insufficient : source,
                        motionCoverage: min(covered / duration, 1),
                        excludedSpeedCount: locations.count - speeds.count,
                        exceedsHumanSpeed: exceedsHumanSpeed)
    }

    /// Net speed of the fastest stretch of consecutive accurate fixes that is
    /// beyond walking or running: at least 7 m/s (25 km/h) after subtracting
    /// position uncertainty, for 90 s and 1 km, over two or more hops. Boundary
    /// fixes are ignored because their leg times may be inferred, and a single
    /// stray fix cannot qualify because it has no net displacement.
    static func sustainedSpeedBeyondHumanRange(_ locations: [CLLocation], start: Date, end: Date) -> Double? {
        let minimumSpeed = 7.0
        func separation(_ a: CLLocation, _ b: CLLocation) -> CLLocationDistance {
            max(0, a.distance(from: b) - a.horizontalAccuracy - b.horizontalAccuracy)
        }
        var fixes: [CLLocation] = []
        for fix in locations.sorted(by: { $0.timestamp < $1.timestamp })
        where fix.horizontalAccuracy >= 0 && fix.horizontalAccuracy <= 100
            && fix.timestamp > start.addingTimeInterval(1) && fix.timestamp < end.addingTimeInterval(-1) {
            // Very short hops are dominated by jitter.
            if let previous = fixes.last, fix.timestamp.timeIntervalSince(previous.timestamp) < 15 { continue }
            fixes.append(fix)
        }
        var best: Double?
        var runStart = 0
        for index in fixes.indices.dropFirst() {
            let previous = fixes[index - 1], fix = fixes[index]
            let hop = separation(previous, fix) / fix.timestamp.timeIntervalSince(previous.timestamp)
            guard hop >= minimumSpeed, hop <= 400 else { runStart = index; continue }
            let elapsed = fix.timestamp.timeIntervalSince(fixes[runStart].timestamp)
            let net = separation(fixes[runStart], fix)
            guard index - runStart >= 2, elapsed >= 90, net >= 1_000, net / elapsed >= minimumSpeed else { continue }
            best = max(best ?? 0, net / elapsed)
        }
        return best
    }

    /// Every fix stays as geometry, timed inside the leg. Only speeds captured
    /// during the leg, other than a resting boundary anchor, describe movement;
    /// the rest are marked unavailable (-1).
    static func movementLocations(_ locations: [CLLocation], start: Date, end: Date) -> [CLLocation] {
        locations.sorted { $0.timestamp < $1.timestamp }.map { fix in
            let captured = fix.timestamp
            let isQuietAnchor = fix.speed < 0.7
                && (captured.timeIntervalSince(start) < 1 || end.timeIntervalSince(captured) < 1)
            let isMovement = captured >= start && captured <= end && !isQuietAnchor
                && fix.speed.isFinite && fix.speed >= 0 && fix.speed <= 400
                && fix.horizontalAccuracy >= 0 && fix.horizontalAccuracy <= 250
            return CLLocation(coordinate: fix.coordinate, altitude: fix.altitude,
                              horizontalAccuracy: fix.horizontalAccuracy, verticalAccuracy: fix.verticalAccuracy,
                              course: -1, speed: isMovement ? fix.speed : -1,
                              timestamp: min(max(captured, start), end))
        }
    }

    /// GPS-only candidate, not authoritative transport metadata. Accuracy and
    /// coordinate-derived motion corroborate a fast reading; stopped samples
    /// must not dilute a clearly motorized leg into the cycling bucket.
    static func gpsCandidate(locations: [CLLocation]) -> TransportMode {
        let ordered = locations.filter {
            CLLocationCoordinate2DIsValid($0.coordinate)
                && $0.timestamp.timeIntervalSinceReferenceDate.isFinite
                && $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 250
        }.sorted { $0.timestamp < $1.timestamp }
        guard let first = ordered.first, let last = ordered.last else { return .unknown }
        let duration = last.timestamp.timeIntervalSince(first.timestamp)
        var derived: [Double] = []
        var distance = 0.0
        for (previous, next) in zip(ordered, ordered.dropFirst()) {
            let elapsed = next.timestamp.timeIntervalSince(previous.timestamp)
            guard elapsed >= 5 else { continue }
            let separation = previous.distance(from: next)
            let lowerBound = max(0, separation - previous.horizontalAccuracy - next.horizontalAccuracy)
            let speed = lowerBound / elapsed
            guard speed.isFinite, speed <= 400 else { continue }
            derived.append(speed)
            distance += separation
        }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return 0 }
            let middle = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
        }
        var speeds = ordered.map(\.speed).filter { $0.isFinite && $0 >= 0 && $0 <= 400 }
        // A solitary implausibly high sensor value does not establish flight.
        // Real sustained flight still reaches the existing plane resolver.
        if speeds.filter({ $0 >= 75 }).count == 1, median(derived) < 55 {
            speeds.removeAll { $0 >= 75 }
        }
        let average = speeds.isEmpty
            ? (duration > 0 ? distance / duration : 0)
            : speeds.reduce(0, +) / Double(speeds.count)
        let accurateFastReadings = ordered.filter {
            $0.horizontalAccuracy <= 100 && $0.speed >= 12 && $0.speed < 75
        }.count
        if duration >= 60, distance >= 400, accurateFastReadings > 0,
           median(derived) >= 4, average < 9 {
            return .automotive
        }
        // Sparse stop-to-stop observations cannot distinguish slow road travel
        // from running/cycling when instantaneous speeds disagree substantially
        // with the movement covered by the coordinates.
        if (2..<9).contains(average), duration >= 60, speeds.count >= 3 {
            let coveredAverage = distance / duration
            if coveredAverage < average * 0.6 || coveredAverage > average * 2.5 { return .unknown }
        }
        switch average {
        case ..<0.7: return .stationary
        case ..<2.0: return .walking
        case ..<4.5: return .running
        case ..<9.0: return .cycling
        // Speed cannot tell a car from a train; only the tracks can.
        case ..<75: return .automotive
        default: return .plane
        }
    }

    private static func isSustainedWalking(_ locations: [CLLocation]) -> Bool {
        guard let first = locations.first, let last = locations.last else { return false }
        let duration = last.timestamp.timeIntervalSince(first.timestamp)
        let distance = totalDistance(locations)
        let speeds = locations.map(\.speed).filter { $0 >= 0 }.sorted()
        guard duration >= minimumWalkingEvidenceDuration,
              distance >= minimumDistanceForNonStationaryOverride,
              (0.5...2.5).contains(distance / duration),
              speeds.count >= 3 else { return false }
        let middle = speeds.count / 2
        let median = speeds.count.isMultiple(of: 2) ? (speeds[middle - 1] + speeds[middle]) / 2 : speeds[middle]
        return (0.7...2.2).contains(median)
    }

    /// September 2026's working live heuristic, now applied independently to
    /// segmented legs. Motorized results are candidates rather than proof of a
    /// particular network; optional route evidence may corroborate them later.
    static func refinedLongDistanceCandidate(
        for candidate: TransportMode,
        fallback: TransportMode,
        locations: [CLLocation]
    ) -> TransportMode {
        switch candidate {
        case .walking, .running, .swimming, .cycling, .train, .plane, .boat:
            return candidate
        case .stationary, .automotive, .motorcycle, .unknown:
            break
        }
        let directDistance = straightLineDistance(locations)
        let averageSpeed = Self.averageSpeed(for: locations)
        let maxObservedSpeed = Self.maxObservedSpeed(for: locations)
        let baseline = candidate == .stationary ? fallback : candidate
        if maxObservedSpeed >= 80 || averageSpeed >= 55 ||
            (directDistance >= 120_000 && averageSpeed >= 40) {
            return .plane // candidate only; AutomaticPlaneResolver decides
        }
        return candidate
    }

    private static func totalDistance(_ locations: [CLLocation]) -> CLLocationDistance {
        zip(locations, locations.dropFirst()).reduce(0) { $0 + $1.0.distance(from: $1.1) }
    }

    private static func averageSpeed(for locations: [CLLocation]) -> CLLocationSpeed {
        let validSpeeds = locations.map(\.speed).filter { $0 >= 0 }
        if !validSpeeds.isEmpty {
            return validSpeeds.reduce(0, +) / Double(validSpeeds.count)
        }
        guard let first = locations.first, let last = locations.last,
              last.timestamp > first.timestamp else { return 0 }
        return first.distance(from: last) / last.timestamp.timeIntervalSince(first.timestamp)
    }

    private static func maxObservedSpeed(for locations: [CLLocation]) -> CLLocationSpeed {
        locations.map(\.speed).filter { $0 >= 0 }.max() ?? 0
    }

    static func straightLineDistance(_ locations: [CLLocation]) -> CLLocationDistance {
        guard let first = locations.first, let last = locations.last else { return 0 }
        return first.distance(from: last)
    }
}

/// Trains often run beside roads. A trace that follows the driving route is a
/// drive even when tracks lie along it.
@MainActor
final class RoadTraceEvidence {
    /// The driving route between two points, or `nil` when it could not be made.
    typealias RoadRoute = @MainActor (CLLocationCoordinate2D, CLLocationCoordinate2D) async -> [CLLocationCoordinate2D]?

    static let shared = RoadTraceEvidence()

    private static let maximumRequestsPerWindow = 8
    private static let requestWindow: TimeInterval = 10 * 60

    private let roadRoute: RoadRoute
    private let now: () -> Date
    private var recentRequests: [Date] = []

    init(roadRoute: @escaping RoadRoute = RoadTraceEvidence.mapKitRoadRoute,
         now: @escaping () -> Date = { .now }) {
        self.roadRoute = roadRoute
        self.now = now
    }

    /// Needs enough accurate fixes between the endpoints; most must lie within
    /// 60 m of the route. Parallel rail lines rarely stay that close for long.
    func followsRoad(_ trace: [CLLocation]) async -> Bool {
        let accurate = trace
            .filter { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 50 }
            .sorted { $0.timestamp < $1.timestamp }
        guard accurate.count >= 8, let first = accurate.first, let last = accurate.last,
              first.distance(from: last) >= 5_000, reserveRequest(),
              let route = await roadRoute(first.coordinate, last.coordinate),
              route.count >= 2, !Task.isCancelled else { return false }
        // The ends are on the route by construction and prove nothing.
        let margin = 500.0
        let interior = accurate.filter { $0.distance(from: first) > margin && $0.distance(from: last) > margin }
        guard interior.count >= 6 else { return false }
        let onRoad = interior.filter {
            RouteMatchPlausibility.accuracyAdjustedDeviation([$0], from: route) <= 60
        }.count
        return Double(onRoad) / Double(interior.count) >= 0.8
    }

    private func reserveRequest() -> Bool {
        let date = now()
        recentRequests.removeAll { date.timeIntervalSince($0) >= Self.requestWindow }
        guard !Task.isCancelled, recentRequests.count < Self.maximumRequestsPerWindow else { return false }
        recentRequests.append(date)
        return true
    }

    static func mapKitRoadRoute(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) async -> [CLLocationCoordinate2D]? {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: start))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: end))
        request.transportType = .automobile
        guard let polyline = try? await MKDirections(request: request).calculate().routes.first?.polyline else { return nil }
        var coordinates = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount)
        polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: polyline.pointCount))
        return coordinates
    }
}

/// Bounded, device-separated movement/stay segmentation, independent of routing.
/// A pair of equal endpoints hours apart does not prove continuous stationarity.
enum JourneyEvidenceSegmentation {
    static let maximumUnobservedInterval: TimeInterval = 45 * 60
    static let minimumStayDuration: TimeInterval = 5 * 60
    static let maximumStaySampleGap: TimeInterval = 20 * 60

    /// Every stored fix ends up in a window, but stays and trips are told apart on spaced
    /// fixes: from one second to the next, even a car hardly seems to move.
    static func windows(
        samples: [TimelineSampleSnapshot],
        visits: [TimelinePlaceSnapshot] = [],
        motion: [MotionActivityInterval] = [],
        evidence: MotionEvidence? = nil
    ) -> [ReconstructedJourneyWindow] {
        var spaced: [TimelineSampleSnapshot] = []
        var between: [String: [TimelineSampleSnapshot]] = [:]
        for (device, deviceSamples) in Dictionary(grouping: samples, by: \.deviceIdentifier) {
            let split = spacedFixes(deviceSamples)
            spaced += split.spaced
            between[device] = split.between
        }
        var result = windows(spacedSamples: spaced, visits: visits, motion: motion, evidence: evidence)
        for (device, fixes) in between where !fixes.isEmpty {
            let indices = result.indices.filter { result[$0].samples.first?.deviceIdentifier == device }
            guard let final = indices.last else { continue }
            var added: [Int: [TimelineSampleSnapshot]] = [:]
            var position = 0
            for fix in fixes {
                while position < indices.count - 1, result[indices[position]].endDate < fix.timestamp { position += 1 }
                let index = position < indices.count ? indices[position] : final
                added[index, default: []].append(fix)
            }
            for (index, fixes) in added {
                result[index].samples = (result[index].samples + fixes).sorted { $0.timestamp < $1.timestamp }
                let window = result[index]
                // A spaced-out observation can still show a real excursion.
                if window.isMotionOnlyRoundTrip, let origin = window.routeSamples.first,
                   fixes.contains(where: {
                       $0.timestamp >= window.startDate && $0.timestamp <= window.endDate
                           && $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 100
                           && location(origin).distance(from: location($0))
                               > max(25, origin.horizontalAccuracy + $0.horizontalAccuracy)
                   }) {
                    result[index].isMotionOnlyRoundTrip = false
                }
            }
        }
        return result
    }

    private static let evidenceSpacing: CLLocationDistance = 120
    private static let evidenceInterval: TimeInterval = 5 * 60

    private static func spacedFixes(
        _ samples: [TimelineSampleSnapshot]
    ) -> (spaced: [TimelineSampleSnapshot], between: [TimelineSampleSnapshot]) {
        var spaced: [TimelineSampleSnapshot] = [], between: [TimelineSampleSnapshot] = []
        let ordered = samples.sorted { $0.timestamp < $1.timestamp }
        // The first and last fix of an observed stop mark exactly when it began and ended.
        let stops = stayIntervals(points: ordered.filter {
            $0.source.isOSLocationFix && $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 250
        }, visits: [])
        let arrivals = Set(stops.map(\.start)), departures = Set(stops.map(\.end))
        for sample in ordered {
            let isAccurate = sample.horizontalAccuracy >= 0 && sample.horizontalAccuracy <= 250
            let here = location(sample)
            if isAccurate, arrivals.contains(sample.timestamp) || departures.contains(sample.timestamp) {
                // The approach just before the stop would look like a hop of its own.
                if spaced.count > 1, let approach = spaced.last, arrivals.contains(sample.timestamp),
                   !departures.contains(approach.timestamp),
                   sample.timestamp.timeIntervalSince(approach.timestamp) < evidenceInterval,
                   location(approach).distance(from: here) <= evidenceSpacing {
                    spaced.removeLast()
                    between.append(approach)
                }
                spaced.append(sample)
                continue
            }
            let isRepeated = sample.source.isOSLocationFix && !sample.source.preservesRouteResolution
                && spaced.reversed()
                    .prefix { sample.timestamp.timeIntervalSince($0.timestamp) < evidenceInterval }
                    .contains {
                        (!isAccurate || ($0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 250))
                            && location($0).distance(from: here) <= evidenceSpacing
                    }
            if isRepeated { between.append(sample) } else { spaced.append(sample) }
        }
        // A trip ends at its last fix, not up to 120 m before it.
        if spaced.count > 1, let last = between.max(by: { $0.timestamp < $1.timestamp }), let kept = spaced.last, last.timestamp > kept.timestamp,
           last.timestamp.timeIntervalSince(kept.timestamp) <= 60,
           last.horizontalAccuracy >= 0, last.horizontalAccuracy <= max(kept.horizontalAccuracy, 50) {
            spaced[spaced.count - 1] = last
            between.removeAll { $0.id == last.id }
            between.append(kept)
        }
        return (spaced, between.sorted { $0.timestamp < $1.timestamp })
    }

    private static func windows(
        spacedSamples samples: [TimelineSampleSnapshot],
        visits: [TimelinePlaceSnapshot],
        motion: [MotionActivityInterval],
        evidence: MotionEvidence?
    ) -> [ReconstructedJourneyWindow] {
        var result: [ReconstructedJourneyWindow] = []
        for (device, deviceSamples) in Dictionary(grouping: samples, by: \.deviceIdentifier) {
            let points = deviceSamples.filter {
                CLLocationCoordinate2DIsValid($0.coordinate)
                    && $0.timestamp.timeIntervalSinceReferenceDate.isFinite
                    && $0.horizontalAccuracy >= 0 && $0.source.isOSLocationFix
            }.sorted { $0.timestamp < $1.timestamp }
            guard points.count >= 2 else { continue }
            let motion = evidence?.intervals(for: device) ?? motion
            let anchorIndices = points.indices.filter { points[$0].horizontalAccuracy <= 250 }
            guard anchorIndices.count >= 2 else {
                let kind: JourneyWindowKind = points[points.count - 1].timestamp.timeIntervalSince(points[0].timestamp) > maximumUnobservedInterval
                    ? .unobserved : .unknown
                result.append(ReconstructedJourneyWindow(kind: kind, samples: points,
                    startDate: points[0].timestamp, endDate: points[points.count - 1].timestamp,
                    transportMode: .unknown, confidence: .weak))
                continue
            }
            let anchors = anchorIndices.map { points[$0] }
            let stays = stayIntervals(points: anchors, visits: visits.filter { $0.deviceIdentifier == device })
            var deviceWindows: [ReconstructedJourneyWindow] = []
            var runStart = 0
            var runKind: JourneyWindowKind?
            var runMode: TransportMode = .unknown
            var pendingMode: TransportMode?
            var pendingStart: Int?
            // Set when travel starts later than the run's first observation.
            var runStartDate: Date?
            func appendStay(_ sample: TimelineSampleSnapshot, from start: Date, to end: Date) {
                deviceWindows.append(ReconstructedJourneyWindow(
                    kind: .stationary, samples: [sample], startDate: start, endDate: end,
                    transportMode: .stationary, confidence: .supported
                ))
            }
            func appendRun(through end: Int, endDate: Date? = nil, isMotionOnlyRoundTrip: Bool = false) {
                guard let kind = runKind, end > runStart else { return }
                let rawStart = anchorIndices[runStart]
                let rawEnd = anchorIndices[end]
                let run = Array(points[rawStart...rawEnd])
                let anchorRun = Array(anchors[runStart...end])
                let compactStay = anchorRun.allSatisfy {
                    location(anchorRun[0]).distance(from: location($0)) <= 180
                }
                deviceWindows.append(ReconstructedJourneyWindow(
                    kind: kind, samples: run,
                    startDate: runStartDate ?? anchorRun[0].timestamp,
                    endDate: endDate ?? anchorRun[anchorRun.count - 1].timestamp,
                    transportMode: kind == .stationary ? .stationary : runMode,
                    confidence: kind == .stationary && compactStay
                        && anchorRun[anchorRun.count - 1].timestamp.timeIntervalSince(anchorRun[0].timestamp) <= maximumUnobservedInterval
                        ? .supported : .weak,
                    isMotionOnlyRoundTrip: isMotionOnlyRoundTrip
                ))
            }
            for index in 0..<(anchors.count - 1) {
                let first = anchors[index]
                let last = anchors[index + 1]
                let duration = last.timestamp.timeIntervalSince(first.timestamp)
                guard duration > 0 else { continue }
                let isStay = stays.contains { $0.start <= first.timestamp && $0.end >= last.timestamp }
                let activity = dominantActivity(from: first.timestamp, to: last.timestamp, motion: motion)
                let distance = location(first).distance(from: location(last))
                let displacement = max(0, distance - first.horizontalAccuracy - last.horizontalAccuracy)
                let firstQuiet = first.speed >= 0 && first.speed <= 1.5
                let lastMoving = last.speed >= 4
                let nearby = distance <= max(350, min(600, first.horizontalAccuracy + last.horizontalAccuracy + 300))
                let incomingMovement: Bool
                if index > 0 {
                    let previous = anchors[index - 1]
                    let incomingDuration = first.timestamp.timeIntervalSince(previous.timestamp)
                    let incomingDisplacement = max(0, location(previous).distance(from: location(first))
                                                   - previous.horizontalAccuracy - first.horizontalAccuracy)
                    incomingMovement = incomingDuration > 0 && incomingDuration <= 15 * 60
                        && (previous.speed >= 4 || incomingDisplacement / incomingDuration >= 4)
                } else { incomingMovement = false }
                // A slow arrival followed by a nearby fast departure supports a
                // transfer pause, not travel spread over the whole wait. Its
                // boundaries remain observed brackets, not exact departures.
                let transferPause = incomingMovement && firstQuiet && lastMoving && nearby
                    && duration >= minimumStayDuration && duration <= 30 * 60
                // A long gap with independently supported arrival and departure
                // can bracket one possible destination area. It does not prove
                // uninterrupted occupancy or identify individual activities.
                let possibleDestinationStay = incomingMovement && firstQuiet && lastMoving
                    && duration > maximumUnobservedInterval && distance <= 750
                let quietBeforeDeparture = firstQuiet && lastMoving && nearby
                    && duration >= minimumStayDuration && !incomingMovement
                // A long gap which the user mostly spent at rest is a stay, not
                // part of the following trip. Only the active part is travel.
                if !isStay, duration >= 2 * minimumStayDuration,
                   let travel = restingGap(from: first, to: last, activity: activity, motion: motion,
                                           visits: visits.filter { $0.deviceIdentifier == device }) {
                    if travel.isLongHop {
                        // A leg of its own: what follows the arrival is a new trip.
                        appendRun(through: index)
                        if travel.start > first.timestamp { appendStay(first, from: first.timestamp, to: travel.start) }
                        runStart = index; runKind = .movement; runStartDate = travel.start
                        runMode = travel.mode
                    } else if travel.start > first.timestamp {
                        appendRun(through: index)
                        appendStay(first, from: first.timestamp, to: travel.start)
                        runStart = index; runKind = .movement; runStartDate = travel.start
                        runMode = travel.mode
                    } else if runKind != .movement {
                        appendRun(through: index)
                        runStart = index; runKind = .movement; runStartDate = nil
                        runMode = travel.mode
                    }
                    pendingMode = nil; pendingStart = nil
                    if travel.end < last.timestamp {
                        appendRun(through: index + 1, endDate: travel.end, isMotionOnlyRoundTrip: travel.isRoundTrip)
                        appendStay(last, from: travel.end, to: last.timestamp)
                        runStart = index + 1; runKind = nil; runStartDate = nil
                    } else if travel.isLongHop {
                        appendRun(through: index + 1)
                        runStart = index + 1; runKind = nil; runStartDate = nil
                    }
                    continue
                }
                let kind: JourneyWindowKind
                let mode: TransportMode
                let restingTravel = travelSpan(from: first.timestamp, to: last.timestamp,
                                               distance: displacement, motion: motion)?.mode
                let restedInPlace = duration > maximumStaySampleGap && activity?.mode == .stationary
                    && displacement < 50 && restingTravel != .automotive && restingTravel != .cycling
                // Sparse fixes bracket a dwell between drives: little net movement,
                // no sustained travel motion, and no departure at the far end yet.
                let lingered = duration >= 2 * minimumStayDuration && distance <= 750
                    && displacement / duration < 0.5 && !lastMoving
                    && activeTime(of: [.automotive, .cycling], from: first.timestamp, to: last.timestamp, motion: motion) < duration * 0.25
                    && activeTime(of: [.walking, .running], from: first.timestamp, to: last.timestamp, motion: motion) < duration * 0.5
                    && (duration <= maximumUnobservedInterval
                        || observedTime(from: first.timestamp, to: last.timestamp, motion: motion) >= duration * 0.5)
                // Resting through a gap cannot explain a slow change of position.
                let unexplainedRelocation = duration > maximumStaySampleGap && activity?.mode == .stationary
                    && displacement / duration < 5
                if isStay || transferPause || possibleDestinationStay || restedInPlace || lingered {
                    kind = .stationary; mode = .stationary
                } else if unexplainedRelocation || (duration > maximumUnobservedInterval && activity == nil) {
                    kind = .unobserved; mode = .unknown
                } else if quietBeforeDeparture || (displacement < 50 && activity == nil) {
                    kind = .unobserved; mode = .unknown
                } else {
                    kind = .movement
                    mode = activity?.mode == .stationary ? .unknown : (activity?.mode ?? .unknown)
                }
                if let current = runKind, current != kind {
                    appendRun(through: index)
                    runStartDate = nil
                    runStart = index; runKind = kind; runMode = mode
                    pendingMode = nil; pendingStart = nil
                } else if runKind == nil {
                    runKind = kind; runMode = mode
                } else if mode != runMode && mode != .unknown && runMode != .unknown {
                    if pendingMode != mode { pendingMode = mode; pendingStart = index }
                    if let boundary = pendingStart,
                       last.timestamp.timeIntervalSince(anchors[boundary].timestamp) >= 120 {
                        appendRun(through: boundary)
                        runStartDate = nil
                        runStart = boundary; runMode = mode
                        pendingMode = nil; pendingStart = nil
                    }
                } else {
                    pendingMode = nil; pendingStart = nil
                    if runMode == .unknown && mode != .unknown { runMode = mode }
                }
            }
            appendRun(through: anchors.count - 1)
            // Keep coarse leading/trailing observations for atomic evidence
            // coverage without pretending their geometry or duration is travel.
            if let first = anchorIndices.first, first > 0 {
                let raw = Array(points[0...first])
                deviceWindows.insert(ReconstructedJourneyWindow(kind: .unobserved, samples: raw,
                    startDate: raw[0].timestamp, endDate: raw[raw.count - 1].timestamp,
                    transportMode: .unknown, confidence: .weak), at: 0)
            }
            if let last = anchorIndices.last, last < points.count - 1 {
                let raw = Array(points[last...])
                deviceWindows.append(ReconstructedJourneyWindow(kind: .unobserved, samples: raw,
                    startDate: raw[0].timestamp, endDate: raw[raw.count - 1].timestamp,
                    transportMode: .unknown, confidence: .weak))
            }
            for window in joiningContiguousStays(deviceWindows) {
                for piece in splitObservedSpeedRegime(window) {
                    result.append(contentsOf: splitAtSustainedModeChanges(piece, motion: motion))
                }
            }
        }
        return result.sorted {
            if $0.startDate != $1.startDate { return $0.startDate < $1.startDate }
            return ($0.samples.first?.deviceIdentifier ?? "") < ($1.samples.first?.deviceIdentifier ?? "")
        }
    }

    /// Splitting a resting gap can leave two halves of one stay next to each
    /// other. Persist them as one, so neither overwrites the other's boundary.
    private static func joiningContiguousStays(_ windows: [ReconstructedJourneyWindow]) -> [ReconstructedJourneyWindow] {
        var result: [ReconstructedJourneyWindow] = []
        for window in windows {
            guard window.kind == .stationary, let previous = result.last, previous.kind == .stationary,
                  previous.endDate == window.startDate,
                  let first = previous.routeSamples.first, let next = window.routeSamples.first,
                  location(first).distance(from: location(next)) <= 180 else { result.append(window); continue }
            let known = Set(previous.samples.map(\.id))
            result[result.count - 1] = ReconstructedJourneyWindow(
                kind: .stationary, samples: previous.samples + window.samples.filter { !known.contains($0.id) },
                startDate: previous.startDate, endDate: window.endDate, transportMode: .stationary,
                confidence: previous.confidence == .supported || window.confidence == .supported ? .supported : .weak
            )
        }
        return result
    }

    /// A sustained slow final leg after well-observed motorized travel can be
    /// separated even when Core Motion history has expired. One braking fix is
    /// insufficient; require several slow observations across meaningful time.
    private static func splitObservedSpeedRegime(_ window: ReconstructedJourneyWindow) -> [ReconstructedJourneyWindow] {
        let anchors = window.routeSamples
        guard window.kind == .movement, window.transportMode == .unknown, anchors.count >= 5 else { return [window] }
        var firstSlow = anchors.count
        for index in anchors.indices.reversed() {
            let speed = anchors[index].speed
            guard speed >= 0 && speed <= 7 else { break }
            firstSlow = index
        }
        guard firstSlow > 0, anchors.count - firstSlow >= 2,
              let last = anchors.last,
              last.timestamp.timeIntervalSince(anchors[firstSlow].timestamp) >= 2 * 60,
              anchors[..<firstSlow].filter({ $0.speed >= 9 }).count >= 2 else { return [window] }
        let boundary = anchors[firstSlow - 1]
        guard boundary.timestamp.timeIntervalSince(window.startDate) >= 10 * 60,
              last.timestamp.timeIntervalSince(boundary.timestamp) >= 3 * 60,
              let rawBoundary = window.samples.firstIndex(where: { $0.id == boundary.id }),
              rawBoundary > 0, rawBoundary < window.samples.count - 1 else { return [window] }
        return [
            ReconstructedJourneyWindow(kind: .movement, samples: Array(window.samples[...rawBoundary]),
                startDate: window.startDate, endDate: boundary.timestamp, transportMode: .unknown, confidence: .weak),
            ReconstructedJourneyWindow(kind: .movement, samples: Array(window.samples[rawBoundary...]),
                startDate: boundary.timestamp, endDate: window.endDate, transportMode: .unknown, confidence: .weak)
        ]
    }

    /// Separates a sustained access or egress walk from the ride or drive it
    /// adjoins. A boundary is only ever an observed fix close to the Core Motion
    /// transition; without one, or if either side would not stand as a leg of
    /// its own, the window stays whole.
    static func splitAtSustainedModeChanges(
        _ window: ReconstructedJourneyWindow, motion: [MotionActivityInterval]
    ) -> [ReconstructedJourneyWindow] {
        guard window.kind == .movement, !window.isMotionOnlyRoundTrip else { return [window] }
        struct Phase {
            var isFoot: Bool
            var start: Date, end: Date
            var active: [TransportMode: TimeInterval]
            var total: TimeInterval { active.values.reduce(0, +) }
            mutating func absorb(_ other: Phase) {
                end = max(end, other.end)
                active.merge(other.active, uniquingKeysWith: +)
            }
        }
        func merged(_ phases: [Phase], maximumGap: TimeInterval) -> [Phase] {
            phases.reduce(into: []) { result, phase in
                if let last = result.last, last.isFoot == phase.isFoot,
                   phase.start.timeIntervalSince(last.end) < maximumGap {
                    result[result.count - 1].absorb(phase)
                } else {
                    result.append(phase)
                }
            }
        }
        let observed = motion.sorted { $0.startDate < $1.startDate }.compactMap { interval -> Phase? in
            let isFoot: Bool
            switch interval.mode {
            case .walking, .running: isFoot = true
            case .automotive, .cycling: isFoot = false
            default: return nil
            }
            let lower = max(window.startDate, interval.startDate), upper = min(window.endDate, interval.endDate)
            guard interval.confidence >= 2, upper > lower else { return nil }
            return Phase(isFoot: isFoot, start: lower, end: upper, active: [interval.mode: upper.timeIntervalSince(lower)])
        }
        // Drop flicker first, so it cannot interrupt the phase around it. Traffic
        // lights and other short stops are gaps within one vehicle phase.
        let runs = merged(merged(observed, maximumGap: 3 * 60).filter { $0.total >= 60 }, maximumGap: 5 * 60)
        let phases = runs.filter {
            $0.total >= ($0.isFoot ? 3 * 60 : 4 * 60) && $0.total >= $0.end.timeIntervalSince($0.start) * 0.5
        }
        guard phases.count >= 2 else { return [window] }

        let anchors = window.routeSamples.filter { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 100 }
        var boundaries: [TimelineSampleSnapshot] = []
        var modes = [phases[0]]
        for (previous, next) in zip(phases, phases.dropFirst()) where previous.isFoot != next.isFoot {
            guard next.start.timeIntervalSince(previous.end) <= 5 * 60 else { return [window] }
            // The fix nearest to where the vehicle starts or stops.
            let reference = previous.isFoot ? next.start : previous.end
            guard let anchor = anchors.filter({
                $0.timestamp >= previous.end.addingTimeInterval(-60) && $0.timestamp <= next.start.addingTimeInterval(60)
            }).min(by: {
                abs($0.timestamp.timeIntervalSince(reference)) < abs($1.timestamp.timeIntervalSince(reference))
            }) else { return [window] }
            boundaries.append(anchor)
            modes.append(next)
        }
        guard !boundaries.isEmpty else { return [window] }

        var pieces: [ReconstructedJourneyWindow] = []
        var lowerIndex = 0
        var startDate = window.startDate
        for index in 0...boundaries.count {
            let upperIndex: Int, endDate: Date
            if index < boundaries.count {
                guard let found = window.samples.firstIndex(where: { $0.id == boundaries[index].id }) else { return [window] }
                (upperIndex, endDate) = (found, boundaries[index].timestamp)
            } else {
                (upperIndex, endDate) = (window.samples.count - 1, window.endDate)
            }
            guard upperIndex > lowerIndex else { return [window] }
            let phase = modes[index]
            let piece = ReconstructedJourneyWindow(
                kind: .movement, samples: Array(window.samples[lowerIndex...upperIndex]),
                startDate: startDate, endDate: endDate,
                transportMode: phase.active.max {
                    $0.value != $1.value ? $0.value < $1.value : $0.key.rawValue < $1.key.rawValue
                }?.key ?? .unknown,
                confidence: .weak
            )
            let route = piece.routeSamples.map(location)
            let duration = endDate.timeIntervalSince(startDate)
            guard duration >= 3 * 60, let first = route.first, let last = route.last,
                  route.contains(where: { first.distance(from: $0) >= 150 }),
                  !phase.isFoot || first.distance(from: last) / duration <= 3.5 else { return [window] }
            pieces.append(piece)
            (lowerIndex, startDate) = (upperIndex, endDate)
        }
        return pieces
    }

    private static func stayIntervals(points: [TimelineSampleSnapshot], visits: [TimelinePlaceSnapshot]) -> [DateInterval] {
        var intervals = visits.compactMap { visit -> DateInterval? in
            guard let departure = visit.departureDate, departure != .distantFuture,
                  departure > visit.arrivalDate else { return nil }
            return DateInterval(start: visit.arrivalDate, end: departure)
        }
        var start = 0
        while start + 1 < points.count {
            guard points[start].horizontalAccuracy <= 250 else { start += 1; continue }
            var end = start
            while end + 1 < points.count {
                let next = points[end + 1]
                let gap = next.timestamp.timeIntervalSince(points[end].timestamp)
                let radius = max(60, min(180, points[start].horizontalAccuracy + next.horizontalAccuracy))
                guard next.horizontalAccuracy <= 250, gap > 0, gap <= maximumStaySampleGap,
                      location(points[start]).distance(from: location(next)) <= radius else { break }
                end += 1
            }
            if end > start, points[end].timestamp.timeIntervalSince(points[start].timestamp) >= minimumStayDuration {
                intervals.append(DateInterval(start: points[start].timestamp, end: points[end].timestamp))
                start = end + 1
            } else { start += 1 }
        }
        return intervals
    }

    /// Locates the travel inside a sparse gap that was otherwise spent at rest.
    /// A real visit departure wins over motion history. Returns nil when the
    /// gap does not demonstrably contain both a rest and a change of position.
    private static func restingGap(
        from first: TimelineSampleSnapshot, to last: TimelineSampleSnapshot,
        activity: MotionActivityInterval?, motion: [MotionActivityInterval], visits: [TimelinePlaceSnapshot]
    ) -> (start: Date, end: Date, mode: TransportMode, isRoundTrip: Bool, isLongHop: Bool)? {
        let displacement = max(0, location(first).distance(from: location(last))
                               - first.horizontalAccuracy - last.horizontalAccuracy)
        guard displacement >= 50 else {
            // Back where it started: sustained travel motion inside an otherwise
            // resting gap is an out-and-back trip that no fix observed.
            guard activity?.mode == .stationary,
                  let span = travelSpan(from: first.timestamp, to: last.timestamp, distance: 0, motion: motion),
                  span.start.timeIntervalSince(first.timestamp) >= minimumStayDuration,
                  last.timestamp.timeIntervalSince(span.end) >= minimumStayDuration else { return nil }
            let running = span.mode == .walking
                && activeTime(of: [.running], from: span.start, to: span.end, motion: motion)
                    > activeTime(of: [.walking], from: span.start, to: span.end, motion: motion)
            return (span.start, span.end, running ? .running : span.mode, true, false)
        }
        let departure = visits.compactMap { visit -> Date? in
            guard let departure = visit.departureDate,
                  departure > first.timestamp, departure < last.timestamp,
                  CLLocation(latitude: visit.latitude, longitude: visit.longitude).distance(from: location(first))
                    <= max(100, visit.horizontalAccuracy + first.horizontalAccuracy) else { return nil }
            return departure
        }.max()
        // Unclassified motion still locates a drive; only clear travel elsewhere
        // in the gap means the user was not resting.
        let resting = activity == nil || activity?.mode == .stationary
        let span = resting || departure != nil
            ? travelSpan(from: first.timestamp, to: last.timestamp, distance: displacement, motion: motion)
            : nil
        guard departure != nil || (resting && span != nil) else { return nil }
        var start = departure ?? span?.start ?? first.timestamp
        var end = last.timestamp
        if let span, resting, span.end > start { end = span.end }
        // Short margins belong to the trip rather than becoming tiny stays.
        if start.timeIntervalSince(first.timestamp) < minimumStayDuration { start = first.timestamp }
        if last.timestamp.timeIntervalSince(end) < minimumStayDuration { end = last.timestamp }
        // Motion often sees only a flight's takeoff. A burst too short to cover
        // the distance is not the whole trip: it lasted until the next fix.
        let distance = location(first).distance(from: location(last))
        func isImpossiblyFast() -> Bool {
            distance >= 150_000
                && distance / max(end.timeIntervalSince(start), 1) > 300
        }
        let isLongHop = isImpossiblyFast()
        if isLongHop { end = last.timestamp }
        if isImpossiblyFast() { start = first.timestamp }
        guard isLongHop || start > first.timestamp || end < last.timestamp else { return nil }
        return (start, end, span?.mode ?? .unknown, false, isLongHop)
    }

    /// The longest burst of vehicle activity in the interval, or else the latest
    /// walk long enough to cover the distance. Brief indoor steps and isolated
    /// misdetections far from the trip do not count.
    private static func travelSpan(
        from start: Date, to end: Date, distance: CLLocationDistance, motion: [MotionActivityInterval]
    ) -> (start: Date, end: Date, mode: TransportMode)? {
        let moving = motion.filter {
            $0.confidence >= 2 && $0.mode != .unknown && $0.mode != .stationary
                && min(end, $0.endDate) > max(start, $0.startDate)
        }.sorted { $0.startDate < $1.startDate }
        var bursts: [(start: Date, end: Date, automotive: TimeInterval, cycling: TimeInterval)] = []
        for interval in moving where interval.mode == .automotive || interval.mode == .cycling {
            let lower = max(start, interval.startDate), upper = min(end, interval.endDate)
            let active = upper.timeIntervalSince(lower)
            let automotive = interval.mode == .automotive ? active : 0
            if let last = bursts.last, lower.timeIntervalSince(last.end) < 15 * 60 {
                bursts[bursts.count - 1] = (last.start, max(last.end, upper),
                                            last.automotive + automotive, last.cycling + active - automotive)
            } else {
                bursts.append((lower, upper, automotive, active - automotive))
            }
        }
        if let burst = bursts.max(by: { $0.automotive + $0.cycling < $1.automotive + $1.cycling }),
           burst.automotive + burst.cycling >= 2 * 60 {
            return (burst.start, burst.end, burst.cycling > burst.automotive ? .cycling : .automotive)
        }
        var walks: [(start: Date, end: Date, active: TimeInterval)] = []
        for interval in moving {
            let lower = max(start, interval.startDate), upper = min(end, interval.endDate)
            if let last = walks.last, lower.timeIntervalSince(last.end) < minimumStayDuration {
                walks[walks.count - 1] = (last.start, max(last.end, upper), last.active + upper.timeIntervalSince(lower))
            } else {
                walks.append((lower, upper, upper.timeIntervalSince(lower)))
            }
        }
        return walks.last { $0.active >= max(2 * 60, distance / 2.5) }
            .map { ($0.start, $0.end, .walking) }
    }

    private static func activeTime(
        of modes: Set<TransportMode>, from start: Date, to end: Date, motion: [MotionActivityInterval]
    ) -> TimeInterval {
        motion.filter { $0.confidence >= 2 && modes.contains($0.mode) }.reduce(0) {
            $0 + max(0, min(end, $1.endDate).timeIntervalSince(max(start, $1.startDate)))
        }
    }

    /// Time for which Core Motion has any record, classified or not.
    private static func observedTime(from start: Date, to end: Date, motion: [MotionActivityInterval]) -> TimeInterval {
        motion.reduce(0) { $0 + max(0, min(end, $1.endDate).timeIntervalSince(max(start, $1.startDate))) }
    }

    static func dominantActivity(from start: Date, to end: Date, motion: [MotionActivityInterval]) -> MotionActivityInterval? {
        let duration = end.timeIntervalSince(start)
        guard duration > 0 else { return nil }
        var scores: [TransportMode: Double] = [:]
        var covered: [TransportMode: TimeInterval] = [:]
        for interval in motion where interval.confidence >= 2 && interval.mode != .unknown {
            let overlap = max(0, min(end, interval.endDate).timeIntervalSince(max(start, interval.startDate)))
            scores[interval.mode, default: 0] += overlap * Double(interval.confidence)
            covered[interval.mode, default: 0] += overlap
        }
        guard let best = scores.max(by: { $0.value < $1.value })?.key,
              covered[best, default: 0] >= duration * 0.6 else { return nil }
        return MotionActivityInterval(startDate: start, endDate: end, mode: best, confidence: 2)
    }

    static func location(_ sample: TimelineSampleSnapshot) -> CLLocation {
        CLLocation(coordinate: sample.coordinate, altitude: sample.altitude,
                   horizontalAccuracy: sample.horizontalAccuracy, verticalAccuracy: -1,
                   course: -1, speed: sample.speed, timestamp: sample.timestamp)
    }
}

/// Shared evidence segmentation and per-leg inference. It never manufactures
/// recorded GPS points or writes an inferred departure to a real CLVisit.
/// The synchronous excursion adapter below remains only for legacy regression
/// compatibility; all production reconstruction uses `reconstruct`.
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
    /// Legs compared with the tracks, counted by their start so that a trip
    /// which is still growing does not use up the day's allowance.
    private var motorizedLegsByDay: [String: Set<String>] = [:]
    private var supportedModeByWindow: [String: TransportMode] = [:]
    private var roadFollowingWindows: Set<String> = []
    private let roadEvidence: RoadTraceEvidence

    init(configuration: Configuration = Configuration(), roadEvidence: RoadTraceEvidence? = nil) {
        self.configuration = configuration
        self.roadEvidence = roadEvidence ?? .shared
    }

    #if os(iOS)
    /// Segment before classification. Each leg gets its own motion and step
    /// evidence, and supported stationary time is excluded from travel duration.
    func reconstruct(
        samples: [LocationSample], visits: [VisitPlace], motionClassifier: MotionClassifier,
        allowsMotorizedRetry: Bool = false,
        allowsRouteCorroboration: Bool = true,
        motionArchive: MotionEvidenceArchive? = nil
    ) async -> [ReconstructedJourneyWindow] {
        let snapshots = samples.map(TimelineSampleSnapshot.init)
        guard let first = snapshots.min(by: { $0.timestamp < $1.timestamp }),
              let last = snapshots.max(by: { $0.timestamp < $1.timestamp }) else { return [] }
        let history = await motionClassifier.activityIntervals(from: first.timestamp, to: last.timestamp)
        var archived: MotionEvidence?
        do {
            archived = try motionArchive?(history, first.timestamp, last.timestamp)
        } catch {
            print("Motion evidence unavailable: \(error.localizedDescription)")
        }
        let evidenceByDevice = archived
        let visitSnapshots = visits.filter { $0.provenance == .moves }.map(TimelinePlaceSnapshot.init)
        let windows = await Task.detached(priority: .utility) {
            JourneyEvidenceSegmentation.windows(samples: snapshots, visits: visitSnapshots, motion: history,
                                                evidence: evidenceByDevice)
        }.value
        var result: [ReconstructedJourneyWindow] = []
        var motorizedProbes = 0
        if allowsMotorizedRetry {
            for day in Set(windows.map { DayTimeline.makeDayKey(for: $0.startDate) }) { motorizedLegsByDay[day] = [] }
        }
        for window in windows {
            guard !Task.isCancelled else { return [] }
            guard window.kind == .movement else { result.append(window); continue }
            let device = window.samples.first?.deviceIdentifier ?? ""
            // The pedometer and live motion history only describe this device.
            let isLocal = archived?.isLocal(device) ?? true
            let motion = archived?.intervals(for: device) ?? history
            if window.isMotionOnlyRoundTrip {
                // The bracketing fixes are both at the origin; classifying them
                // would only measure the stay. Core Motion already named the mode.
                var roundTrip = window
                let isLocalRoundTrip = archived?.isLocal(device)
                    ?? (device.isEmpty || device == DeviceIdentityStore.currentIdentifier)
                if isLocalRoundTrip, window.transportMode == .walking || window.transportMode == .running {
                    let stats = await motionClassifier.pedometerStats(start: window.startDate, end: window.endDate)
                    roundTrip.stepCount = stats.steps
                    roundTrip.pedometerDistanceMeters = stats.distanceMeters
                }
                result.append(roundTrip)
                continue
            }
            // Keep capture times: a boundary fix observed during the adjoining
            // stay is geometry, not a movement speed. `locations` times it at
            // the leg boundary so the stay does not dilute derived speed.
            let captured = window.routeSamples.map(JourneyEvidenceSegmentation.location)
            let locations = TransportEvidenceResolver.movementLocations(
                captured, start: window.startDate, end: window.endDate
            )
            var decision: TransportEvidenceResolver.Decision?
            let evidence: MotionClassificationEvidence?
            if motion.isEmpty && isLocal {
                evidence = await motionClassifier.classifyEvidence(
                    start: window.startDate, end: window.endDate, locations: captured, timingConfidence: .low
                )
            } else {
                // Reuse the segmentation query instead of asking Core Motion again.
                let resolved = TransportEvidenceResolver.resolve(
                    motion: motion, locations: captured, start: window.startDate, end: window.endDate
                )
                decision = resolved
                evidence = MotionClassificationEvidence(
                    motionCandidate: resolved.mode, observedSpeeds: locations.map(\.speed),
                    directDistance: TransportEvidenceResolver.straightLineDistance(locations),
                    elapsedTime: window.endDate.timeIntervalSince(window.startDate), timingConfidence: .low,
                    observedHopSpeed: AutomaticPlaneResolver.observedHopSpeed(in: captured)
                )
            }
            var mode: TransportMode
            if let evidence {
                mode = AutomaticPlaneResolver.resolve(FlightInferenceEvidence(motion: evidence))
            } else {
                let candidate = await motionClassifier.classifyTransport(
                    start: window.startDate, end: window.endDate, locations: captured
                )
                let direct = TransportEvidenceResolver.straightLineDistance(locations)
                mode = AutomaticPlaneResolver.resolve(FlightInferenceEvidence(motion: MotionClassificationEvidence(
                    motionCandidate: candidate, observedSpeeds: locations.map(\.speed), directDistance: direct,
                    elapsedTime: window.endDate.timeIntervalSince(window.startDate), timingConfidence: .low
                )))
            }
            // A motorized leg is a train only when its fixes lie on railway
            // tracks; otherwise it stays a provisional drive.
            let interval = window.endDate.timeIntervalSince(window.startDate)
            let observedDistance = zip(locations, locations.dropFirst()).reduce(0.0) { $0 + $1.0.distance(from: $1.1) }
            let deviceID = device.isEmpty ? archived?.localDeviceIdentifier ?? "" : device
            let isInCar = CarAudioEvidence.indicatesDriving(
                archived?.byDevice[CarAudioEvidence.deviceKey(deviceID)] ?? [],
                from: window.startDate, to: window.endDate, mode: mode, distance: observedDistance
            )
            // A leg driven by car needs no track lookup.
            let motorized = !isInCar && (mode == .unknown || mode == .automotive || mode == .train)
                && (window.transportMode == .automotive || window.transportMode == .train
                    || mode == .automotive || mode == .train
                    || (interval > 0 && observedDistance / interval >= 5))
            let matchingDay = DayTimeline.makeDayKey(for: window.startDate)
            let matchingKey = "\(window.samples.first?.deviceIdentifier ?? "")|\(window.samples.first?.dedupeKey ?? "")|\(window.samples.last?.dedupeKey ?? "")|\(window.samples.count)"
            var motorizedCorroborated = false
            if motorized, let cached = supportedModeByWindow[matchingKey] {
                mode = cached
                motorizedCorroborated = true
            }
            var followsTracks: Bool?
            let legKey = "\(device)|\(window.startDate.timeIntervalSince1970)"
            let checkedLegs = motorizedLegsByDay[matchingDay, default: []]
            if allowsRouteCorroboration, motorized, !motorizedCorroborated, motorizedProbes < 4,
               checkedLegs.contains(legKey) || checkedLegs.count < 4, locations.count >= 3,
               locations.filter({ $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 100 }).count >= 3 {
                motorizedProbes += 1
                motorizedLegsByDay[matchingDay, default: []].insert(legKey)
                followsTracks = await RailwayTrackEvidenceStore.shared.followsTracks(
                    locations, allowsNetwork: allowsMotorizedRetry || RailwayTrackSettings.isEnabled()
                )
                // A road match is remembered: replays must not turn the drive
                // into a train once the route request limit is reached.
                if followsTracks == true {
                    if roadFollowingWindows.contains(matchingKey) {
                        followsTracks = false
                    } else if await roadEvidence.followsRoad(captured) {
                        followsTracks = false
                        if roadFollowingWindows.count >= 128 { roadFollowingWindows.removeAll() }
                        roadFollowingWindows.insert(matchingKey)
                    }
                }
                if followsTracks == true {
                    mode = .train
                    motorizedCorroborated = true
                    if supportedModeByWindow.count >= 128 { supportedModeByWindow.removeAll() }
                    supportedModeByWindow[matchingKey] = .train
                }
            }
            let steps = isLocal ? await motionClassifier.stepCount(start: window.startDate, end: window.endDate) : nil
            let duration = window.endDate.timeIntervalSince(window.startDate)
            let distance = zip(locations, locations.dropFirst()).reduce(0.0) { $0 + $1.0.distance(from: $1.1) }
            let resolved: TransportMode
            if isInCar {
                resolved = .automotive
            } else if mode == .unknown, let steps, steps >= 50, duration > 0, decision?.exceedsHumanSpeed != true,
               distance / duration < 2.8, distance / duration > 0.3 {
                resolved = .walking
            } else { resolved = mode == .stationary ? .unknown : mode }
            result.append(ReconstructedJourneyWindow(
                kind: window.kind, samples: window.samples, startDate: window.startDate, endDate: window.endDate,
                transportMode: resolved,
                confidence: resolved == .unknown || window.routeSamples.contains(where: { $0.horizontalAccuracy > 250 })
                    || ((resolved == .automotive || resolved == .train) && !motorizedCorroborated && !isInCar)
                    ? .weak : .supported,
                // Neither an older label nor an unchecked train may replace a
                // drive that the car connection established.
                stepCount: steps, evidence: isInCar ? nil : decision,
                isRailUnchecked: !isInCar && followsTracks != false
            ))
        }
        return result
    }
    #endif

    /// Reconcile after `triggerSamples` have been persisted.
    ///
    /// The caller supplies the last known place before the excursion. The
    /// repository query is intentionally limited to `configuration.lookback`
    /// from the newest trigger sample and the materialized candidate set is
    /// capped before any inference or relationship mutation is attempted.
    @available(*, deprecated, message: "Use reconstruct(samples:visits:motionClassifier:) for per-leg inference")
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

/// A stretch of walking, running or cycling that the phone's motion data
/// recorded but that no location fix explains.
struct MotionOnlyEpisode: Sendable, Equatable {
    let start: Date
    let end: Date
    let mode: TransportMode
    var distanceMeters: Double?
    var stepCount: Int?
}

enum MotionOnlyWalks {
    /// Pauses at a crossing do not end a walk.
    static let maximumGap: TimeInterval = 5 * 60
    static let minimumDistance: CLLocationDistance = 200
    static let minimumDurationWithoutDistance: TimeInterval = 5 * 60

    /// Candidate episodes from motion intervals, leaving out time that a
    /// recorded move already explains.
    static func candidates(
        from intervals: [MotionActivityInterval], excluding covered: [DateInterval]
    ) -> [MotionOnlyEpisode] {
        let moving: Set<TransportMode> = [.walking, .running, .cycling]
        let relevant = intervals
            .filter { moving.contains($0.mode) && $0.confidence >= 2 && $0.endDate > $0.startDate }
            .sorted { $0.startDate < $1.startDate }
        var groups: [[MotionActivityInterval]] = []
        for interval in relevant {
            if let last = groups.last?.last, interval.startDate.timeIntervalSince(last.endDate) <= maximumGap {
                groups[groups.count - 1].append(interval)
            } else {
                groups.append([interval])
            }
        }
        return groups.compactMap { group in
            guard let first = group.first, let end = group.map(\.endDate).max() else { return nil }
            let episode = DateInterval(start: first.startDate, end: end)
            guard !covered.contains(where: { $0.intersects(episode) }) else { return nil }
            var seconds: [TransportMode: TimeInterval] = [:]
            for interval in group { seconds[interval.mode, default: 0] += interval.endDate.timeIntervalSince(interval.startDate) }
            guard let mode = seconds.max(by: { $0.value < $1.value })?.key else { return nil }
            return MotionOnlyEpisode(start: first.startDate, end: end, mode: mode)
        }
    }

    /// Short shuffles around a building are not worth a row.
    static func isWorthShowing(_ episode: MotionOnlyEpisode) -> Bool {
        if let distance = episode.distanceMeters { return distance >= minimumDistance }
        return episode.end.timeIntervalSince(episode.start) >= minimumDurationWithoutDistance
    }

    /// Time that recorded moves account for, with some slack around each one.
    private static func explainedTime(of moves: [TimelineMoveSnapshot]) -> [DateInterval] {
        moves.map {
            DateInterval(start: $0.startDate.addingTimeInterval(-120),
                         end: max($0.endDate, $0.startDate).addingTimeInterval(120))
        }
    }

    /// Walks from an earlier load that no recorded move has replaced since.
    static func stillUnexplained(
        _ walks: [TimelineMoveSnapshot], by recorded: [TimelineMoveSnapshot]
    ) -> [TimelineMoveSnapshot] {
        let covered = explainedTime(of: recorded)
        return walks.filter { walk in
            let episode = DateInterval(start: walk.startDate, end: max(walk.endDate, walk.startDate))
            return !covered.contains { $0.intersects(episode) }
        }
    }

    /// Deterministic, so a row keeps its identity from one load to the next.
    static func identifier(for start: Date) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: Int64(start.timeIntervalSince1970).bigEndian) { raw in
            for index in 0..<8 { bytes[index] = raw[index] }
        }
        for (index, byte) in "motionwk".utf8.enumerated() { bytes[8 + index] = byte }
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    /// Motion-only moves for a day, from the motion history iOS still keeps
    /// (about seven days). Nothing is stored.
    @MainActor
    static func moves(for snapshot: TimelineDaySnapshot, dayKey: String) async -> [TimelineMoveSnapshot] {
        #if os(iOS)
        guard CMMotionActivityManager.isActivityAvailable(),
              CMMotionActivityManager.authorizationStatus() == .authorized,
              let window = snapshot.window else { return [] }
        let end = min(window.end, .now)
        guard end > window.start else { return [] }
        let classifier = CoreMotionTransportClassifier()
        let intervals = await classifier.activityIntervals(from: window.start, to: end)
        guard !Task.isCancelled else { return [] }
        let covered = explainedTime(of: snapshot.moves)
        var result: [TimelineMoveSnapshot] = []
        for var episode in candidates(from: intervals, excluding: covered) {
            guard !Task.isCancelled else { return [] }
            if episode.mode == .walking || episode.mode == .running {
                let stats = await classifier.pedometerStats(start: episode.start, end: episode.end)
                episode.distanceMeters = stats.distanceMeters
                episode.stepCount = stats.steps
            }
            guard isWorthShowing(episode) else { continue }
            result.append(TimelineMoveSnapshot(
                motionOnly: episode, deviceIdentifier: DeviceIdentityStore.currentIdentifier, dayKey: dayKey
            ))
        }
        return result
        #else
        return []
        #endif
    }
}

/// Optional removal of old raw evidence. Places, trips and the points that give a recorded
/// route its shape stay; loose fixes, dense track points and motion history go.
enum RawDataRetention {
    static let isEnabledKey = "Moves.rawDataRetention.isEnabled"
    static let days = 30
    private static let deletedThroughKey = "Moves.rawDataRetention.deletedThroughDay"

    /// Rebuilding such a day from what is left could replace good trips with worse ones. The
    /// deletion syncs, so other devices learn through iCloud which days it reached.
    static func isDeleted(dayKey: String, defaults: UserDefaults = .standard) -> Bool {
        let shared = defaults === UserDefaults.standard
            ? NSUbiquitousKeyValueStore.default.string(forKey: deletedThroughKey) : nil
        return dayKey <= max(defaults.string(forKey: deletedThroughKey) ?? "", shared ?? "")
    }

    /// Goes through the days that became old enough, one saved day at a time, so it can stop at
    /// any point. `uploadedThrough` keeps days a location service has not received completely.
    static func deleteOldRawData(
        in container: ModelContainer, uploadedThrough: Date?, now: Date = .now, defaults: UserDefaults = .standard
    ) async throws {
        guard defaults.bool(forKey: isEnabledKey),
              let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: Calendar.current.startOfDay(for: now))
        else { return }
        let lastKey = DayTimeline.makeDayKey(for: cutoff)
        let worker = await makeBackgroundWorker(priority: .utility) { RawDataRetentionWorker(modelContainer: container) }
        defer {
            if defaults === UserDefaults.standard, let reached = defaults.string(forKey: deletedThroughKey),
               reached > NSUbiquitousKeyValueStore.default.string(forKey: deletedThroughKey) ?? "" {
                NSUbiquitousKeyValueStore.default.set(reached, forKey: deletedThroughKey)
            }
        }
        while !Task.isCancelled, defaults.bool(forKey: isEnabledKey) {
            let previous = defaults.string(forKey: deletedThroughKey) ?? ""
            guard let dayKey = try await inBackground(priority: .utility, {
                try await worker.deleteRawData(afterDay: previous, beforeDay: lastKey, uploadedThrough: uploadedThrough)
            }) else { break }
            defaults.set(dayKey, forKey: deletedThroughKey)
            #if os(iOS)
            await MainActor.run { TimelinePresentationCacheInvalidator.removePersisted(dayKey: dayKey) }
            #endif
        }
        guard !Task.isCancelled, defaults.bool(forKey: isEnabledKey) else { return }
        try await inBackground(priority: .utility) { try await worker.deleteMotion(before: cutoff) }
    }

    /// The track points to keep: the line stays within five meters, and no new gap is wide or
    /// long enough to look like a part that was not tracked.
    static func shapePoints(of track: [LocationSample]) -> [LocationSample] {
        let ordered = track.sorted { $0.timestamp < $1.timestamp }
        guard ordered.count > 2 else { return ordered }
        var kept = [ordered[0]]
        var start = 0
        for index in 2..<ordered.count {
            let from = ordered[start], to = ordered[index]
            let meters = 111_195.0, scale = cos(from.latitude * .pi / 180)
            func offset(_ sample: LocationSample) -> (x: Double, y: Double) {
                let longitude = (sample.longitude - from.longitude).remainder(dividingBy: 360)
                return (longitude * scale * meters, (sample.latitude - from.latitude) * meters)
            }
            let end = offset(to), squared = end.x * end.x + end.y * end.y
            let isStraight = squared <= 250 * 250 && to.timestamp.timeIntervalSince(from.timestamp) <= 4 * 60
                && ordered[(start + 1)..<index].allSatisfy {
                    let point = offset($0)
                    let along = squared > 0 ? min(max((point.x * end.x + point.y * end.y) / squared, 0), 1) : 0
                    return hypot(point.x - along * end.x, point.y - along * end.y) <= 5
                }
            if !isStraight {
                start = index - 1
                kept.append(ordered[start])
            }
        }
        kept.append(ordered[ordered.count - 1])
        return kept
    }
}

@ModelActor
actor RawDataRetentionWorker {
    /// Handles the next day and returns its key, or `nil` when there is none to handle now.
    func deleteRawData(afterDay previous: String, beforeDay end: String, uploadedThrough: Date?) throws -> String? {
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        var next = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { $0.dayKey > previous && $0.dayKey < end }, sortBy: [SortDescriptor(\.dayKey)]
        )
        next.fetchLimit = 1
        guard let dayKey = try context.fetch(next).first?.dayKey else { return nil }
        // Without a place or trip, the fixes are all that is known about the day.
        let hasTimeline = try context.fetchCount(FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.dayTimeline?.dayKey == dayKey })) > 0
            || context.fetchCount(FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.dayTimeline?.dayKey == dayKey })) > 0
        guard hasTimeline else { return dayKey }

        // Imported and Health routes are not raw data, and a precise capture was made by hand.
        let fixes = try context.fetch(FetchDescriptor<LocationSample>(predicate: #Predicate { $0.dayTimeline?.dayKey == dayKey }))
            .filter { $0.source.isOSLocationFix && $0.source != .manualPreciseCapture }
        if let uploadedThrough, fixes.contains(where: { $0.createdAt > uploadedThrough }) { return nil }

        var removed = fixes.filter { $0.moveSegment == nil && !$0.source.isRouteTrack }
        var partlyTracked: [MoveSegment] = []
        let tracks = Dictionary(grouping: fixes.filter { $0.source.isRouteTrack }) {
            "\($0.deviceIdentifier)|\($0.moveSegment?.id.uuidString ?? "")"
        }
        for track in tracks.values {
            let kept = Set(RawDataRetention.shapePoints(of: track).map(\.persistentModelID))
            removed += track.filter { !kept.contains($0.persistentModelID) }
            if let move = track.first?.moveSegment, move.trackGapDistance != nil { partlyTracked.append(move) }
        }
        guard !removed.isEmpty else { return dayKey }
        // Matched roads are found again by the points of the trip, which change here.
        let matched = partlyTracked.compactMap { move -> (move: MoveSegment, route: [CLLocationCoordinate2D])? in
            let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: MoveRouteGeometry.rawCoordinates(for: move))
            return move.cachedRouteCoordinates(for: signature).map { (move, $0) }
        }
        for sample in removed { context.delete(sample) }
        try context.save()
        for (move, route) in matched {
            let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: MoveRouteGeometry.rawCoordinates(for: move))
            move.storeCachedRouteCoordinates(route, signature: signature)
        }
        return dayKey
    }

    func deleteMotion(before cutoff: Date) throws {
        let context = ModelContext(modelContainer)
        let end = cutoff.addingTimeInterval(-MotionEvidenceCodec.dayLength)
        for row in try context.fetch(FetchDescriptor<MotionEvidenceDay>(predicate: #Predicate { $0.dayStart <= end })) {
            context.delete(row)
        }
        if context.hasChanges { try context.save() }
    }
}
