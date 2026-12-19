import MapKit
import SwiftUI
import UIKit

// MARK: - Map framing

/// The part of the world shown by an exported map and its size in pixels.
///
/// The rectangle is expressed in map points and may extend past the right edge of
/// `MKMapRect.world`, so that it can cross the antimeridian.
struct ShareMapFrame: Sendable {
    let rect: MKMapRect
    let size: CGSize

    private static var world: MKMapSize { MKMapSize.world }
    /// Keeps room below the frame for the attribution strip that tiles crop away.
    private static let maximumHeightFraction = 0.93
    private static let maximumBottomFraction = 0.96

    var pointsPerMapPoint: Double { size.width / rect.width }

    /// Frames all paths completely. The returned image can be narrower or flatter
    /// than `maximumSize` when the content is too large to fill it, for example
    /// when the routes span the whole world.
    static func fitting(
        paths: [[CLLocationCoordinate2D]],
        maximumSize: CGSize,
        paddingFraction: Double = 0.1
    ) -> ShareMapFrame? {
        let width = world.width
        var intervals: [(start: Double, end: Double)] = []
        var minY = Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude
        var latitude = 0.0

        for path in paths {
            var previousX: Double?
            for coordinate in path where CLLocationCoordinate2DIsValid(coordinate) {
                let point = MKMapPoint(coordinate)
                minY = min(minY, point.y)
                maxY = max(maxY, point.y)
                latitude = coordinate.latitude

                // Cover the whole connecting line, not only its endpoints, the
                // short way around the globe.
                let delta = previousX.map { shortestDelta(point.x - $0) } ?? 0
                let lower = normalized(min(point.x, point.x - delta))
                let upper = lower + abs(delta)
                if upper > width {
                    intervals.append((lower, width))
                    intervals.append((0, upper - width))
                } else {
                    intervals.append((lower, upper))
                }
                previousX = point.x
            }
        }
        guard !intervals.isEmpty else { return nil }

        // The content occupies everything except the largest empty stretch of longitude.
        intervals.sort { $0.start < $1.start }
        var coveredEnd = intervals[0].end
        var gapStart = 0.0
        var gapLength = 0.0
        for interval in intervals.dropFirst() {
            if interval.start - coveredEnd > gapLength {
                gapStart = coveredEnd
                gapLength = interval.start - coveredEnd
            }
            coveredEnd = max(coveredEnd, interval.end)
        }
        let wrappingGap = intervals[0].start + width - coveredEnd
        if wrappingGap > gapLength {
            gapStart = coveredEnd
            gapLength = wrappingGap
        }

        let minimumSpan = MKMapPointsPerMeterAtLatitude(latitude) * 800
        let scale = 1 + paddingFraction * 2
        return frame(
            centerX: gapStart + gapLength + (width - gapLength) / 2,
            centerY: (minY + maxY) / 2,
            width: max((width - gapLength) * scale, minimumSpan),
            height: max((maxY - minY) * scale, minimumSpan),
            maximumSize: maximumSize
        )
    }

    /// Frames an on-screen map region without cutting any of it off.
    static func framing(_ region: MKCoordinateRegion, maximumSize: CGSize) -> ShareMapFrame {
        let north = min(region.center.latitude + region.span.latitudeDelta / 2, 85)
        let south = max(region.center.latitude - region.span.latitudeDelta / 2, -85)
        let top = MKMapPoint(CLLocationCoordinate2D(latitude: north, longitude: 0)).y
        let bottom = MKMapPoint(CLLocationCoordinate2D(latitude: south, longitude: 0)).y
        return frame(
            centerX: MKMapPoint(region.center).x,
            centerY: (top + bottom) / 2,
            width: world.width * min(max(region.span.longitudeDelta, 0.001), 360) / 360,
            height: max(bottom - top, 1),
            maximumSize: maximumSize
        )
    }

    private static func frame(
        centerX: Double,
        centerY: Double,
        width: Double,
        height: Double,
        maximumSize: CGSize
    ) -> ShareMapFrame {
        let targetRatio = maximumSize.width / maximumSize.height
        var width = width
        var height = height
        if width / height < targetRatio {
            width = height * targetRatio
        } else {
            height = width / targetRatio
        }
        width = min(width, world.width)
        height = min(height, world.height * maximumHeightFraction)

        let ratio = width / height
        let size = ratio > targetRatio
            ? CGSize(width: maximumSize.width, height: (maximumSize.width / ratio).rounded())
            : CGSize(width: (maximumSize.height * ratio).rounded(), height: maximumSize.height)
        let y = min(max(centerY - height / 2, 0), world.height * maximumBottomFraction - height)
        return ShareMapFrame(
            rect: MKMapRect(x: normalized(centerX - width / 2), y: y, width: width, height: height),
            size: size
        )
    }

    private static func normalized(_ x: Double) -> Double {
        let remainder = x.truncatingRemainder(dividingBy: world.width)
        return remainder < 0 ? remainder + world.width : remainder
    }

    private static func shortestDelta(_ delta: Double) -> Double {
        if delta > world.width / 2 { return delta - world.width }
        if delta < -world.width / 2 { return delta + world.width }
        return delta
    }

    // MARK: Projection

    /// The pixel position of a coordinate, using the copy of the world closest to the frame.
    func point(for coordinate: CLLocationCoordinate2D) -> CGPoint {
        let mapPoint = MKMapPoint(coordinate)
        let dx = Self.shortestDelta(Self.normalized(mapPoint.x - rect.midX))
        return CGPoint(
            x: (dx + rect.width / 2) * pointsPerMapPoint,
            y: (mapPoint.y - rect.minY) * pointsPerMapPoint
        )
    }

    /// A line through the coordinates. It continues across the antimeridian and is
    /// repeated one world to each side, so both edges of a world map show it.
    func path(for coordinates: [CLLocationCoordinate2D]) -> CGPath {
        let path = CGMutablePath()
        guard let first = coordinates.first else { return path }
        var current = point(for: first)
        var previousX = MKMapPoint(first).x
        path.move(to: current)
        for coordinate in coordinates.dropFirst() {
            let mapPoint = MKMapPoint(coordinate)
            current.x += Self.shortestDelta(mapPoint.x - previousX) * pointsPerMapPoint
            current.y = (mapPoint.y - rect.minY) * pointsPerMapPoint
            path.addLine(to: current)
            previousX = mapPoint.x
        }

        let repeated = CGMutablePath()
        let worldWidth = Self.world.width * pointsPerMapPoint
        let visible = CGRect(origin: .zero, size: size).insetBy(dx: -40, dy: -40)
        let bounds = path.boundingBoxOfPath.insetBy(dx: -1, dy: -1)
        for offset in [-worldWidth, 0, worldWidth] where bounds.offsetBy(dx: offset, dy: 0).intersects(visible) {
            repeated.addPath(path, transform: CGAffineTransform(translationX: offset, y: 0))
        }
        return repeated
    }

    // MARK: Tiles

    /// `MKMapSnapshotter` never shows more than half the world, so larger frames
    /// are assembled from several snapshots. Returned in pixel coordinates.
    var tiles: [CGRect] {
        let columns = max(Int((rect.width / (Self.world.width * 0.34)).rounded(.up)), 1)
        let rows = max(Int((rect.height / (Self.world.height * 0.34)).rounded(.up)), 1)
        return (0..<rows).flatMap { row in
            (0..<columns).map { column in
                let minX = (size.width * Double(column) / Double(columns)).rounded()
                let maxX = (size.width * Double(column + 1) / Double(columns)).rounded()
                let minY = (size.height * Double(row) / Double(rows)).rounded()
                let maxY = (size.height * Double(row + 1) / Double(rows)).rounded()
                return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
        }
    }

    /// How many pixels the world continues above and below a tile.
    func spaceAbove(_ tile: CGRect) -> CGFloat {
        max(rect.minY * pointsPerMapPoint + tile.minY, 0).rounded(.down)
    }

    func spaceBelow(_ tile: CGRect) -> CGFloat {
        max((Self.world.height - rect.minY) * pointsPerMapPoint - tile.maxY, 0).rounded(.down)
    }

    func mapRect(for tile: CGRect) -> MKMapRect {
        MKMapRect(
            x: Self.normalized(rect.minX + tile.minX / pointsPerMapPoint),
            y: rect.minY + tile.minY / pointsPerMapPoint,
            width: tile.width / pointsPerMapPoint,
            height: tile.height / pointsPerMapPoint
        )
    }
}

enum ShareMapSnapshotter {
    /// Renders the base map of a frame, one pixel per point of `frame.size`.
    static func image(
        frame: ShareMapFrame,
        mapType: MKMapType,
        interfaceStyle: UIUserInterfaceStyle,
        showsBuildings: Bool
    ) async throws -> UIImage {
        let tiles = frame.tiles
        var images: [(UIImage, CGRect, CGPoint)] = []

        for tile in tiles {
            try Task.checkCancellation()
            // Render beyond the tile and crop, so labels near a seam are drawn the
            // same way by both neighbours. Every snapshot also carries the Maps
            // attribution at its bottom edge: keep only the bottom left one.
            let margin: CGFloat = tiles.count == 1 ? 0 : 60
            let keepsAttribution = tile.minX == 0 && tile.maxY >= frame.size.height
            let top = min(margin, frame.spaceAbove(tile))
            let bottom = keepsAttribution ? 0 : min(margin, frame.spaceBelow(tile))
            let left = keepsAttribution ? 0 : margin
            let extended = CGRect(
                x: tile.minX - left,
                y: tile.minY - top,
                width: tile.width + left + margin,
                height: tile.height + top + bottom
            )

            let options = MKMapSnapshotter.Options()
            options.mapRect = frame.mapRect(for: extended)
            options.size = extended.size
            options.traitCollection = UITraitCollection { traits in
                traits.userInterfaceStyle = interfaceStyle
                traits.displayScale = 2
            }
            options.preferredConfiguration = configuration(for: mapType)
            options.showsBuildings = showsBuildings
            let snapshot = try await MKMapSnapshotter(options: options).start()
            images.append((snapshot.image, tile, extended.origin))
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: frame.size, format: format).image { context in
            for (image, tile, origin) in images {
                context.cgContext.saveGState()
                context.cgContext.clip(to: tile)
                image.draw(in: CGRect(origin: origin, size: image.size))
                context.cgContext.restoreGState()
            }
        }
    }

    private static func configuration(for mapType: MKMapType) -> MKMapConfiguration {
        switch mapType {
        case .satellite, .satelliteFlyover:
            return MKImageryMapConfiguration(elevationStyle: .flat)
        case .hybrid, .hybridFlyover:
            let configuration = MKHybridMapConfiguration(elevationStyle: .flat)
            configuration.pointOfInterestFilter = .excludingAll
            return configuration
        default:
            let configuration = MKStandardMapConfiguration(
                elevationStyle: .flat,
                emphasisStyle: mapType == .mutedStandard ? .muted : .default
            )
            configuration.pointOfInterestFilter = .excludingAll
            return configuration
        }
    }
}

// MARK: - Busiest areas

/// The places around which most visits happened, for maps that are too large to
/// show any of them in detail.
enum ShareMapAreas {
    static let radius: CLLocationDistance = 40_000
    /// Below this extent a single map still shows its places well enough.
    private static let minimumExtent: CLLocationDistance = 300_000

    /// Groups weighted coordinates, the heaviest first. Returns the indices of each
    /// group, busiest group first, or nothing when one map is sufficient.
    static func busiest(
        _ points: [(coordinate: CLLocationCoordinate2D, weight: Int)],
        limit: Int
    ) -> [[Int]] {
        var groups: [(center: CLLocation, weight: Int, indices: [Int])] = []
        for index in points.indices.sorted(by: {
            (points[$0].weight, $1) > (points[$1].weight, $0)
        }) {
            let location = CLLocation(
                latitude: points[index].coordinate.latitude,
                longitude: points[index].coordinate.longitude
            )
            if let group = groups.firstIndex(where: { $0.center.distance(from: location) <= radius }) {
                groups[group].weight += points[index].weight
                groups[group].indices.append(index)
            } else {
                groups.append((location, points[index].weight, [index]))
            }
        }
        guard groups.count > 1,
              groups.contains(where: { $0.center.distance(from: groups[0].center) > minimumExtent })
        else { return [] }
        return groups.enumerated()
            .sorted { ($0.element.weight, $1.offset) > ($1.element.weight, $0.offset) }
            .prefix(limit)
            .map(\.element.indices)
    }

    /// Opposite corners that keep a single place from being framed so closely
    /// that its neighborhood is unrecognizable.
    static func surroundings(of center: CLLocationCoordinate2D) -> [[CLLocationCoordinate2D]] {
        let latitude = 0.03
        let longitude = latitude / max(cos(center.latitude * .pi / 180), 0.2)
        return [-1.0, 1.0].map {
            [CLLocationCoordinate2D(
                latitude: center.latitude + $0 * latitude,
                longitude: center.longitude + $0 * longitude
            )]
        }
    }

    /// The stretches of a route that lie within an area, used to frame it.
    static func segments(
        of path: [CLLocationCoordinate2D],
        near center: CLLocationCoordinate2D
    ) -> [[CLLocationCoordinate2D]] {
        let origin = MKMapPoint(center)
        return path
            .split { MKMapPoint($0).distance(to: origin) > radius }
            .map { Array($0) }
    }
}

// MARK: - Sharing images

/// Images written to temporary PNG files, ready for the system share sheet.
/// Present it with `sheet(item:)`, so the sheet always receives the files.
struct ShareImageRequest: Identifiable, Sendable {
    let id = UUID()
    let directory: URL
    let urls: [URL]

    /// Encodes off the main actor because PNG encoding of large images is slow.
    static func make(_ images: [(name: String, image: UIImage)]) async -> ShareImageRequest? {
        guard !images.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> ShareImageRequest? in
            let directory = URL.temporaryDirectory
                .appending(path: "MovesShareImages", directoryHint: .isDirectory)
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let urls = try images.map { entry in
                    guard let data = entry.image.pngData() else { throw CocoaError(.fileWriteUnknown) }
                    let url = directory.appending(path: "\(entry.name).png")
                    try data.write(to: url, options: .atomic)
                    return url
                }
                return ShareImageRequest(directory: directory, urls: urls)
            } catch {
                try? FileManager.default.removeItem(at: directory)
                return nil
            }
        }.value
    }
}

extension View {
    func shareImageSheet(_ request: Binding<ShareImageRequest?>) -> some View {
        modifier(ShareImageSheet(request: request))
    }
}

private struct ShareImageSheet: ViewModifier {
    @Binding var request: ShareImageRequest?
    @State private var presentedDirectory: URL?

    func body(content: Content) -> some View {
        content.sheet(item: $request, onDismiss: removeFiles) { request in
            MovesActivityView(activityItems: request.urls)
                .onAppear { presentedDirectory = request.directory }
        }
    }

    private func removeFiles() {
        guard let presentedDirectory else { return }
        try? FileManager.default.removeItem(at: presentedDirectory)
        self.presentedDirectory = nil
    }
}
