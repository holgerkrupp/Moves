import Foundation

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
}

struct TimelineWidgetRouteSegment: Codable, Hashable {
    let points: [TimelineWidgetRoutePoint]
    let shadow: [TimelineWidgetRoutePoint]
    let isPlane: Bool
    /// Missing in snapshots saved before the map used transport mode colors.
    let colorAssetName: String?
}

struct TimelineWidgetSnapshot: Codable, Hashable {
    let generatedAt: Date
    let dayKey: String
    let dayTitle: String
    let totalDistanceMeters: Double
    let visitedLocationCount: Int
    let moveCount: Int
    let transportMetrics: [TimelineWidgetTransportMetric]
    /// Missing in snapshots saved before the widget drew maps.
    let routeSegments: [TimelineWidgetRouteSegment]?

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
    private static let decoder = JSONDecoder()

    /// Snapshot for a period (`today`, `week`, `month`, `year`, `total`). Today's summary
    /// is only valid on the day it was made, so an older one shows as an empty day.
    static func load(period: String) -> TimelineWidgetSnapshot {
        guard let data = MovesWidgetSharedStore.userDefaults.data(
            forKey: MovesWidgetSharedStore.periodSnapshotsKey
        ),
              let all = try? decoder.decode([String: TimelineWidgetSnapshot].self, from: data),
              let snapshot = all[period] else {
            return period == "today" ? load() : emptySnapshot(title: period == "today" ? "Today" : "No data yet")
        }
        if period == "today", !Calendar.current.isDateInToday(snapshot.generatedAt) {
            return emptySnapshot(title: "Today")
        }
        return snapshot
    }

    private static func emptySnapshot(title: String) -> TimelineWidgetSnapshot {
        TimelineWidgetSnapshot(
            generatedAt: .now,
            dayKey: "empty",
            dayTitle: title,
            totalDistanceMeters: 0,
            visitedLocationCount: 0,
            moveCount: 0,
            transportMetrics: [],
            routeSegments: []
        )
    }

    static func load() -> TimelineWidgetSnapshot {
        guard let data = MovesWidgetSharedStore.userDefaults.data(
            forKey: MovesWidgetSharedStore.snapshotKey
        ),
              let snapshot = try? decoder.decode(TimelineWidgetSnapshot.self, from: data) else {
            return .placeholder
        }

        return snapshot
    }
}
