import Foundation
import WidgetKit
#if canImport(CoreLocation)
import CoreLocation
#endif
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

enum MovesWidgetSharedStore {
    static let appGroupIdentifier = "group.de.holgerkrupp.Moves"
    static let snapshotKey = "Moves.widgetSnapshot.v1"
    static let periodSnapshotsKey = "Moves.widgetPeriodSnapshots.v1"

    static var userDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupIdentifier) ?? .standard
    }
}

struct TimelineWidgetTransportMetric: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let symbolName: String
    let colorAssetName: String
    let distanceMeters: Double
}

struct TimelineWidgetRoutePoint: Codable, Hashable {
    let latitude: Double
    let longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

#if canImport(CoreLocation)
    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }
#endif
}

/// One move's track for the widget map. Flights known only by their ends hold the
/// arc in `points` and the straight line under it in `shadow`, as in the app's map.
struct TimelineWidgetRouteSegment: Codable, Hashable {
    let points: [TimelineWidgetRoutePoint]
    let shadow: [TimelineWidgetRoutePoint]
    let isPlane: Bool
    let colorAssetName: String
}

struct TimelineWidgetSnapshot: Codable, Hashable {
    let generatedAt: Date
    let dayKey: String
    let dayTitle: String
    let totalDistanceMeters: Double
    let visitedLocationCount: Int
    let moveCount: Int
    let transportMetrics: [TimelineWidgetTransportMetric]
    let routeSegments: [TimelineWidgetRouteSegment]

    static let placeholder = TimelineWidgetSnapshot(
        generatedAt: .now,
        dayKey: "today",
        dayTitle: "Today",
        totalDistanceMeters: 5_240,
        visitedLocationCount: 4,
        moveCount: 6,
        transportMetrics: [
            TimelineWidgetTransportMetric(
                id: "walking",
                title: "On Foot",
                symbolName: "figure.walk",
                colorAssetName: "MovesTransportWalking",
                distanceMeters: 1_120
            ),
            TimelineWidgetTransportMetric(
                id: "cycling",
                title: "Cycling",
                symbolName: "figure.outdoor.cycle",
                colorAssetName: "MovesTransportCycling",
                distanceMeters: 4_120
            )
        ],
        routeSegments: []
    )

    var primaryTransportMetric: TimelineWidgetTransportMetric? {
        transportMetrics.max { $0.distanceMeters < $1.distanceMeters }
    }
}

enum TimelineWidgetSnapshotStore {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static func load() -> TimelineWidgetSnapshot {
        guard let data = MovesWidgetSharedStore.userDefaults.data(
            forKey: MovesWidgetSharedStore.snapshotKey
        ),
              let snapshot = try? decoder.decode(TimelineWidgetSnapshot.self, from: data) else {
            return .placeholder
        }

        return snapshot
    }

    /// Snapshots for every period, keyed by `TimelineWidgetPeriod.rawValue`.
    static func loadPeriods() -> [String: TimelineWidgetSnapshot] {
        guard let data = MovesWidgetSharedStore.userDefaults.data(
            forKey: MovesWidgetSharedStore.periodSnapshotsKey
        ) else { return [:] }
        return (try? decoder.decode([String: TimelineWidgetSnapshot].self, from: data)) ?? [:]
    }

    /// Replaces the given periods, keeps the others, and sends today's summary to the Watch.
    static func savePeriods(_ snapshots: [TimelineWidgetPeriod: TimelineWidgetSnapshot]) {
        var stored = loadPeriods()
        for (period, snapshot) in snapshots {
            stored[period.rawValue] = snapshot
        }
        if let data = try? encoder.encode(stored) {
            MovesWidgetSharedStore.userDefaults.set(data, forKey: MovesWidgetSharedStore.periodSnapshotsKey)
        }
        if let today = snapshots[.today] {
            save(today)
        } else {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    static func save(_ snapshot: TimelineWidgetSnapshot) {
        guard let data = try? encoder.encode(snapshot) else { return }
        MovesWidgetSharedStore.userDefaults.set(data, forKey: MovesWidgetSharedStore.snapshotKey)
        WidgetCenter.shared.reloadAllTimelines()

        #if os(iOS)
        TimelineWidgetSnapshotPhoneRelay.sendToWatch(data)
        #endif
    }
}

#if os(iOS)
enum TimelineWidgetSnapshotPhoneRelay {
    static func sendToWatch(_ data: Data) {
        guard WCSession.isSupported() else { return }

        let session = WCSession.default
        guard session.activationState == .activated else { return }

        try? session.updateApplicationContext([
            MovesWidgetSharedStore.snapshotKey: data
        ])
    }
}
#endif

enum TimelineWidgetPeriod: String, CaseIterable, Sendable {
    case today, week, month, year, total
}

extension TimelineWidgetSnapshot {
    static func make(from dayTimeline: DayTimeline) -> TimelineWidgetSnapshot {
        make(
            from: [dayTimeline],
            dayKey: dayTimeline.dayKey,
            title: dayTimeline.displayDate.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        )
    }

    /// Summarises one or more days. Only the most recent moves get a map track so the
    /// stored snapshot stays small for long periods.
    static func make(
        from days: [DayTimeline],
        dayKey: String,
        title: String
    ) -> TimelineWidgetSnapshot {
        let moves = days.flatMap(\.moves)
        var distanceByMode: [TransportMode: Double] = [:]

        for move in moves {
            let aggregatedMode = aggregatedDisplayMode(for: move.transportMode)
            distanceByMode[aggregatedMode, default: 0] += max(move.distanceMeters, 0)
        }

        let metrics = distanceByMode
            .map { mode, distance in
                TimelineWidgetTransportMetric(
                    id: mode.rawValue,
                    title: mode.title,
                    symbolName: mode.symbolName,
                    colorAssetName: MovesPalette.transportColorAssetName(for: mode),
                    distanceMeters: distance
                )
            }
            .sorted {
                if $0.distanceMeters != $1.distanceMeters {
                    return $0.distanceMeters > $1.distanceMeters
                }
                return $0.title < $1.title
            }

        let totalDistance = metrics.reduce(0) { $0 + $1.distanceMeters }
        let locationCount = days.reduce(into: Set<String>()) { $0.formUnion($1.uniqueLocationKeys) }.count

        return TimelineWidgetSnapshot(
            generatedAt: .now,
            dayKey: dayKey,
            dayTitle: title,
            totalDistanceMeters: totalDistance,
            visitedLocationCount: locationCount,
            moveCount: moves.count,
            transportMetrics: metrics,
            routeSegments: compressedRouteSegments(for: moves, limit: 320)
        )
    }

    private static func aggregatedDisplayMode(for mode: TransportMode) -> TransportMode {
        switch mode {
        case .walking, .running:
            return .walking
        default:
            return mode
        }
    }

    private static func compressedRouteSegments(
        for allMoves: [MoveSegment],
        limit: Int
    ) -> [TimelineWidgetRouteSegment] {
        // Long periods keep only the latest moves to bound the stored size.
        let moves = allMoves.sorted { $0.startDate < $1.startDate }.suffix(150)
        let tracks: [(mode: TransportMode, coordinates: [CLLocationCoordinate2D])] = moves.map { move in
            let fallback = MoveRouteGeometry.rawCoordinates(for: move)
            let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: fallback)
            let coordinates = move.manualRouteCoordinates ?? move.cachedRouteCoordinates(for: signature) ?? fallback
            return (move.transportMode, coordinates)
        }

        let total = tracks.reduce(0) { $0 + $1.coordinates.count }
        let stride = max(total / max(limit, 1), 1)

        return tracks.compactMap { mode, coordinates in
            guard coordinates.count > 1 else { return nil }

            if mode == .plane,
               PlaneRouteGeometry.lacksRecordedTrack(coordinates),
               let start = coordinates.first,
               let end = coordinates.last {
                let crosses = RouteCoordinateOps.crossesAntimeridian(from: start, to: end)
                return TimelineWidgetRouteSegment(
                    points: PlaneRouteGeometry.arcCoordinates(from: coordinates)
                        .map(TimelineWidgetRoutePoint.init),
                    shadow: crosses ? [] : [start, end].map(TimelineWidgetRoutePoint.init),
                    isPlane: true,
                    colorAssetName: MovesPalette.transportColorAssetName(for: mode)
                )
            }

            var sampled = coordinates.enumerated().compactMap { index, coordinate in
                index.isMultiple(of: stride) ? coordinate : nil
            }
            if let last = coordinates.last,
               let sampledLast = sampled.last,
               sampledLast.latitude != last.latitude || sampledLast.longitude != last.longitude {
                sampled.append(last)
            }
            return TimelineWidgetRouteSegment(
                points: sampled.map(TimelineWidgetRoutePoint.init),
                shadow: [],
                isPlane: mode == .plane,
                colorAssetName: MovesPalette.transportColorAssetName(for: mode)
            )
        }
    }
}
