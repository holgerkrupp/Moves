import AppIntents
import SwiftUI
import WidgetKit
#if os(iOS)
import MapKit
import UIKit
#endif

enum MovesWidgetBackgroundStyle: String, AppEnum {
    case green
    case map
    case tintedMap

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Background"
    static let caseDisplayRepresentations: [MovesWidgetBackgroundStyle: DisplayRepresentation] = [
        .green: "Green",
        .map: "Map",
        .tintedMap: "Green-tinted map"
    ]
}

enum MovesWidgetPeriod: String, AppEnum {
    case today
    case week
    case month
    case year
    case total

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Period"
    static let caseDisplayRepresentations: [MovesWidgetPeriod: DisplayRepresentation] = [
        .today: "Today",
        .week: "This week",
        .month: "This month",
        .year: "This year",
        .total: "All time"
    ]
}

/// Background chosen for the current entry. `mapImageData` is a pre-rendered PNG of today's track.
struct MovesWidgetBackgroundSpec {
    var style: MovesWidgetBackgroundStyle = .green
    var mapImageData: Data?
}

extension EnvironmentValues {
    @Entry var movesBackground = MovesWidgetBackgroundSpec()
}

struct MovesWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: TimelineWidgetSnapshot
    let showsTransportBreakdown: Bool
    let background: MovesWidgetBackgroundSpec

    init(
        date: Date,
        snapshot: TimelineWidgetSnapshot,
        showsTransportBreakdown: Bool = true,
        background: MovesWidgetBackgroundSpec = MovesWidgetBackgroundSpec()
    ) {
        self.date = date
        self.snapshot = snapshot
        self.showsTransportBreakdown = showsTransportBreakdown
        self.background = background
    }
}

struct MovesWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MovesWidgetEntry {
        MovesWidgetEntry(date: .now, snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (MovesWidgetEntry) -> Void) {
        completion(MovesWidgetEntry(date: .now, snapshot: TimelineWidgetSnapshotStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<MovesWidgetEntry>) -> Void) {
        let entry = MovesWidgetEntry(date: .now, snapshot: TimelineWidgetSnapshotStore.load())
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 20, to: .now) ?? .now.addingTimeInterval(20 * 60)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

struct MovesWidgetRootView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MovesWidgetEntry

    var body: some View {
        content.environment(\.movesBackground, entry.background)
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .systemSmall:
            MovesSmallWidget(
                snapshot: entry.snapshot,
                showsTransportBreakdown: entry.showsTransportBreakdown
            )
        case .systemMedium:
            MovesMediumWidget(
                snapshot: entry.snapshot,
                showsTransportBreakdown: entry.showsTransportBreakdown
            )
        case .systemLarge, .systemExtraLarge:
            MovesLargeWidget(
                snapshot: entry.snapshot,
                showsTransportBreakdown: entry.showsTransportBreakdown
            )
        case .accessoryCircular:
            MovesCircularAccessory(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        case .accessoryRectangular:
            MovesRectangularAccessory(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        case .accessoryInline:
            MovesInlineAccessory(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        #if os(watchOS)
        case .accessoryCorner:
            MovesCornerAccessory(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        #endif
        @unknown default:
            MovesSmallWidget(snapshot: entry.snapshot)
        }
    }
}

struct MovesSmallWidget: View {
    let snapshot: TimelineWidgetSnapshot
    var showsTransportBreakdown = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image("M")
                    .foregroundStyle(.white)
                Spacer(minLength: 4)
                Text(snapshot.dayTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            Text(distanceText(snapshot.totalDistanceMeters))
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.5)

            Spacer(minLength: 0)

            if showsTransportBreakdown, !snapshot.transportMetrics.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(snapshot.transportMetrics.prefix(2)) { metric in
                        HStack(spacing: 6) {
                            Image(systemName: metric.symbolName)
                                .frame(width: 16)
                                .foregroundStyle(Color(metric.colorAssetName))
                            Text(distanceText(metric.distanceMeters))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
            }

            Label("\(snapshot.visitedLocationCount) places", systemImage: "mappin.and.ellipse")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .movesWidgetBackground()
    }
}

struct MovesMediumWidget: View {
    let snapshot: TimelineWidgetSnapshot
    var showsTransportBreakdown = true

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(snapshot.dayTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text(distanceText(snapshot.totalDistanceMeters))
                    .font(.system(size: 31, weight: .bold, design: .rounded))
                    .minimumScaleFactor(0.7)

                Text("\(snapshot.visitedLocationCount) places · \(snapshot.moveCount) moves")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if showsTransportBreakdown {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(snapshot.transportMetrics.prefix(3)) { metric in
                        HStack(spacing: 8) {
                            Image(systemName: metric.symbolName)
                                .frame(width: 18)
                                .foregroundStyle(Color(metric.colorAssetName))

                            Spacer(minLength: 4)
                            Text(distanceText(metric.distanceMeters))
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.weight(.semibold))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Label("\(snapshot.visitedLocationCount) places", systemImage: "mappin.and.ellipse")
                    Label("\(snapshot.moveCount) moves", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .movesWidgetBackground()
    }
}

struct MovesLargeWidget: View {
    let snapshot: TimelineWidgetSnapshot
    var showsTransportBreakdown = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            MovesWidgetHeader(snapshot: snapshot)

            HStack(alignment: .firstTextBaseline) {
                Text(distanceText(snapshot.totalDistanceMeters))
                    .font(.system(size: 38, weight: .bold, design: .rounded))
                Spacer()
                Label(String(snapshot.visitedLocationCount), systemImage: "mappin.and.ellipse")
                    .font(.headline)
            }

            if showsTransportBreakdown {
                VStack(spacing: 10) {
                    ForEach(snapshot.transportMetrics.prefix(6)) { metric in
                        MovesMetricBar(
                            metric: metric,
                            totalDistance: max(snapshot.totalDistanceMeters, 1)
                        )
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Label(
                        "\(snapshot.visitedLocationCount) visited places",
                        systemImage: "mappin.and.ellipse"
                    )
                    Label(
                        "\(snapshot.moveCount) recorded moves",
                        systemImage: "point.topleft.down.to.point.bottomright.curvepath"
                    )
                }
                .font(.title3.weight(.semibold))
            }

            Spacer(minLength: 0)
        }
        .movesWidgetBackground()
    }
}

struct MovesWidgetHeader: View {
    let snapshot: TimelineWidgetSnapshot

    var body: some View {
        HStack {
            Label("Moves", systemImage: "location.fill")
                .font(.headline.weight(.bold))
            Spacer()
            Text(snapshot.dayTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }
}

struct MovesMetricBar: View {
    let metric: TimelineWidgetTransportMetric
    let totalDistance: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(metric.title, systemImage: metric.symbolName)
                    .foregroundStyle(Color(metric.colorAssetName))
                Spacer()
                Text(distanceText(metric.distanceMeters))
                    .foregroundStyle(.secondary)
            }
            .font(.caption.weight(.semibold))

            GeometryReader { proxy in
                Capsule()
                    .fill(.white.opacity(0.25))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Color(metric.colorAssetName))
                            .frame(width: proxy.size.width * min(metric.distanceMeters / totalDistance, 1))
                    }
            }
            .frame(height: 5)
        }
    }
}

struct MovesCircularAccessory: View {
    let snapshot: TimelineWidgetSnapshot

    var body: some View {
        Gauge(value: snapshot.totalDistanceMeters, in: 0...max(snapshot.totalDistanceMeters, 10_000)) {
            Image(systemName: "figure.walk.motion")
        } currentValueLabel: {
            Text(distanceText(snapshot.totalDistanceMeters))
                .minimumScaleFactor(0.6)
        }
        .gaugeStyle(.accessoryCircular)
        .widgetURL(URL(string: "moves://today"))
    }
}

struct MovesRectangularAccessory: View {
    let snapshot: TimelineWidgetSnapshot

    var body: some View {
        VStack(alignment: .leading) {
            Text("Moves Today")
                .font(.caption.weight(.semibold))
            Text("\(distanceText(snapshot.totalDistanceMeters)) · \(snapshot.visitedLocationCount) places")
            if let metric = snapshot.primaryTransportMetric {
                Text(verbatim: "\(metric.title) \(distanceText(metric.distanceMeters))")
                    .foregroundStyle(.secondary)
            }
        }
        .widgetURL(URL(string: "moves://today"))
    }
}

struct MovesInlineAccessory: View {
    let snapshot: TimelineWidgetSnapshot

    var body: some View {
        Text("\(distanceText(snapshot.totalDistanceMeters)) moved · \(snapshot.visitedLocationCount) places")
            .widgetURL(URL(string: "moves://today"))
    }
}

#if os(watchOS)
struct MovesCornerAccessory: View {
    let snapshot: TimelineWidgetSnapshot

    var body: some View {
        Text(distanceText(snapshot.totalDistanceMeters))
            .widgetCurvesContent()
            .widgetURL(URL(string: "moves://today"))
    }
}
#endif

extension View {
    func movesWidgetBackground() -> some View {
        modifier(MovesWidgetBackgroundModifier())
    }
}

private struct MovesWidgetBackgroundModifier: ViewModifier {
    @Environment(\.movesBackground) private var background

    func body(content: Content) -> some View {
        content
            .padding()
            .foregroundStyle(.white)
            .containerBackground(for: .widget) {
                MovesWidgetBackgroundView(spec: background)
            }
    }
}

private struct MovesWidgetBackgroundView: View {
    let spec: MovesWidgetBackgroundSpec

    private let green = LinearGradient(
        colors: [
            Color(red: 0.16, green: 0.55, blue: 0.30),
            Color(red: 0.09, green: 0.40, blue: 0.22)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    var body: some View {
        #if os(iOS)
        if spec.style != .green,
           let data = spec.mapImageData,
           let image = UIImage(data: data) {
            ZStack {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                if spec.style == .tintedMap {
                    green.opacity(0.78)
                } else {
                    // Keeps the white text readable on top of a light map.
                    LinearGradient(
                        colors: [.black.opacity(0.55), .black.opacity(0.15), .black.opacity(0.45)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
        } else {
            green
        }
        #else
        green
        #endif
    }
}

#if os(iOS)
/// Renders today's track on a map image for the widget background.
enum MovesWidgetMapRenderer {
    static func pngData(
        segments: [TimelineWidgetRouteSegment],
        size: CGSize,
        whiteRoute: Bool
    ) async -> Data? {
        guard size.width > 0, size.height > 0 else { return nil }

        func coordinate(_ point: TimelineWidgetRoutePoint) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
        }

        let coordinates = segments.flatMap(\.points).map(coordinate)
        guard coordinates.count > 1 else { return nil }
        let latitudes = coordinates.map(\.latitude)
        let longitudes = coordinates.map(\.longitude)
        guard let minLat = latitudes.min(), let maxLat = latitudes.max(),
              let minLon = longitudes.min(), let maxLon = longitudes.max() else { return nil }

        let region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(
                latitude: (minLat + maxLat) / 2,
                longitude: (minLon + maxLon) / 2
            ),
            span: MKCoordinateSpan(
                latitudeDelta: min(max((maxLat - minLat) * 1.5, 0.01), 170),
                longitudeDelta: min(max((maxLon - minLon) * 1.5, 0.01), 350)
            )
        )

        let options = MKMapSnapshotter.Options()
        options.region = region
        options.size = size
        options.scale = 2
        options.traitCollection = UITraitCollection(userInterfaceStyle: whiteRoute ? .dark : .light)

        guard let snapshot = try? await MKMapSnapshotter(options: options).start() else { return nil }

        func routeColor(for segment: TimelineWidgetRouteSegment) -> UIColor {
            whiteRoute ? .white : UIColor(named: segment.colorAssetName ?? "MovesMove") ?? .systemBlue
        }

        let image = UIGraphicsImageRenderer(size: snapshot.image.size).image { _ in
            snapshot.image.draw(at: .zero)

            func stroke(_ points: [TimelineWidgetRoutePoint], width: CGFloat, color: UIColor) {
                guard points.count > 1 else { return }
                let path = UIBezierPath()
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                path.lineWidth = width
                var previous: CLLocationCoordinate2D?
                for point in points {
                    let coordinate = coordinate(point)
                    let position = snapshot.point(for: coordinate)
                    if let previous, abs(previous.longitude - coordinate.longitude) < 180 {
                        path.addLine(to: position)
                    } else {
                        path.move(to: position)
                    }
                    previous = coordinate
                }
                color.setStroke()
                path.stroke()
            }

            for segment in segments {
                let routeColor = routeColor(for: segment)
                // Flights known only by their ends: faint straight line under the arc.
                stroke(segment.shadow, width: 2.5, color: routeColor.withAlphaComponent(0.32))
                stroke(segment.points, width: segment.isPlane ? 6.5 : 6, color: UIColor.black.withAlphaComponent(0.35))
                stroke(segment.points, width: segment.isPlane ? 4.5 : 4, color: routeColor)
            }
        }
        return image.pngData()
    }
}
#endif

func distanceText(_ meters: Double) -> String {
    Measurement(value: max(meters, 0), unit: UnitLength.meters)
        .formatted(.measurement(width: .abbreviated, usage: .road))
}

#if DEBUG
#if !os(watchOS)
#Preview("Small Widget") {
    MovesSmallWidget(snapshot: .placeholder)
        .previewContext(WidgetPreviewContext(family: .systemSmall))
}

#Preview("Medium Widget") {
    MovesMediumWidget(snapshot: .placeholder)
        .previewContext(WidgetPreviewContext(family: .systemMedium))
}
#endif

#Preview("Circular Accessory") {
    MovesCircularAccessory(snapshot: .placeholder)
        .previewContext(WidgetPreviewContext(family: .accessoryCircular))
}

#Preview("Rectangular Accessory") {
    MovesRectangularAccessory(snapshot: .placeholder)
        .previewContext(WidgetPreviewContext(family: .accessoryRectangular))
}

#Preview("Inline Accessory") {
    MovesInlineAccessory(snapshot: .placeholder)
        .previewContext(WidgetPreviewContext(family: .accessoryInline))
}
#endif
