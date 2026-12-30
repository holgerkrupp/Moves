#if DEBUG
import CoreLocation
import CoreGraphics
import MapKit
import SwiftData
import SwiftUI
import Synchronization

struct ExplorationFogPresentationStyle: Sendable, Equatable {
    var fogOpacity: UInt8
    /// Width of the antialiased transition around a mask edge, as a fraction
    /// of coverage. This affects only presentation alpha, not canonical cells.
    var edgeTransition: Double

    static let `default` = ExplorationFogPresentationStyle(fogOpacity: 160, edgeTransition: 0.2)
}

/// Fog images for Web Mercator XYZ tiles, made synchronously on MapKit's drawing
/// threads. MapKit keeps the previous zoom level on screen until a synchronous
/// renderer has drawn the next one; an asynchronous tile overlay leaves a gap.
final class ExplorationFogTileSource: Sendable {
    private struct Key: Hashable { let z: Int; let x: Int; let y: Int }
    /// A nil image is a tile without any coverage, which is plain fog.
    private struct Entry { let image: CGImage?; var access: UInt64 }
    private struct State {
        var entries: [Key: Entry] = [:]
        var access: UInt64 = 0
        var generation: UInt64 = 0
        var includeFlights = false
    }

    static let maximumZoom = 22
    static let imageSide = 256
    private static let maskSide = 64
    /// One render level per zoom; level zero is a single canonical block.
    private static let blockZoom = 16

    let style: ExplorationFogPresentationStyle
    private let hierarchy: ExplorationRenderHierarchy
    private let capacity: Int
    private let state = Mutex(State())

    init(
        rootURL: URL = ExplorationStorageLocations.rootURL,
        capacity: Int = 256,
        style: ExplorationFogPresentationStyle = .default
    ) {
        hierarchy = ExplorationRenderHierarchy(rootURL: rootURL)
        self.capacity = max(1, capacity)
        self.style = style
    }

    var cachedTileCount: Int { state.withLock { $0.entries.count } }

    /// Returns nil where nothing is explored.
    func image(x rawX: Int, y rawY: Int, z: Int) -> CGImage? {
        let zoom = min(max(z, 0), Self.maximumZoom)
        let dimension = 1 << zoom
        let key = Key(z: zoom, x: ((rawX % dimension) + dimension) % dimension, y: min(max(rawY, 0), dimension - 1))
        let (cached, includeFlights, generation) = state.withLock { state in
            state.access &+= 1
            state.entries[key]?.access = state.access
            return (state.entries[key], state.includeFlights, state.generation)
        }
        if let cached { return cached.image }

        // Draw outside the lock so neighbouring tiles can be drawn in parallel.
        let image = makeImage(key, includeFlights: includeFlights)
        state.withLock { state in
            // An update during drawing must not keep the older image.
            guard state.generation == generation else { return }
            state.entries[key] = Entry(image: image, access: state.access)
            guard state.entries.count > capacity else { return }
            let excess = state.entries.count - capacity * 3 / 4
            for victim in state.entries.sorted(by: { $0.value.access < $1.value.access }).prefix(excess) {
                state.entries.removeValue(forKey: victim.key)
            }
        }
        return image
    }

    /// Returns whether the setting changed.
    func setIncludeFlights(_ value: Bool) -> Bool {
        state.withLock { state in
            guard state.includeFlights != value else { return false }
            state.includeFlights = value
            state.generation &+= 1
            state.entries.removeAll()
            return true
        }
    }

    /// Forgets the tiles showing `blocks`, or everything for nil.
    func invalidate(_ blocks: [FogBlockID]?) {
        let affected = blocks.map { blocks in
            Set(blocks.flatMap { block in
                (0...Self.blockZoom).map { zoom in
                    Key(z: zoom, x: Int(block.x) >> (Self.blockZoom - zoom), y: Int(block.y) >> (Self.blockZoom - zoom))
                }
            })
        }
        state.withLock { state in
            state.generation &+= 1
            guard let affected else { return state.entries.removeAll() }
            state.entries = state.entries.filter { key, _ in
                let extra = max(0, key.z - Self.blockZoom)
                return !affected.contains(Key(z: key.z - extra, x: key.x >> extra, y: key.y >> extra))
            }
        }
    }

    private func makeImage(_ key: Key, includeFlights: Bool) -> CGImage? {
        let extra = max(0, key.z - Self.blockZoom)
        let id = ExplorationRenderTileID(level: UInt8(max(0, Self.blockZoom - key.z)),
                                         x: UInt32(key.x >> extra), y: UInt32(key.y >> extra))
        guard let tile = hierarchy.readForDrawing(id) else { return nil }
        // Like Fog of World, a travelled path stays visible at every zoom. Parent
        // masks hold area-averaged values that fade a single route to nothing, so
        // presentation treats any coverage in a mask pixel as explored.
        var coverage = tile.standardMask.map { $0 == 0 ? 0 : 255 }
        if includeFlights {
            for (index, value) in tile.flightMask.enumerated() where value != 0 { coverage[index] = 255 }
        }
        guard coverage.contains(255) else { return nil }
        return Self.image(coverage: coverage, divisions: 1 << extra,
                          column: key.x & ((1 << extra) - 1), row: key.y & ((1 << extra) - 1), style: style)
    }

    /// Scales one of `divisions`² parts of a mask smoothly to a fog image. Uses
    /// integers and lookup tables because debug builds draw this unoptimized.
    private static func image(coverage: [Int], divisions: Int, column: Int, row: Int,
                              style: ExplorationFogPresentationStyle) -> CGImage? {
        let side = imageSide
        func samples(part: Int) -> [(low: Int, high: Int, fraction: Int)] {
            (0..<side).map { pixel in
                let unit = (Double(part) + (Double(pixel) + 0.5) / Double(side)) / Double(divisions)
                let position = min(max(unit * Double(maskSide) - 0.5, 0), Double(maskSide - 1))
                let low = Int(position)
                return (low, min(low + 1, maskSide - 1), Int((position - Double(low)) * 256))
            }
        }
        let columns = samples(part: column), rows = samples(part: row)
        let transition = min(max(style.edgeTransition, 0.001), 1)
        // Below one half so diagonal neighbours join instead of beading.
        let lower = 0.35 - transition / 2
        let alpha = (0...255).map { value in
            let t = min(max((Double(value) / 255 - lower) / transition, 0), 1)
            return UInt8((Double(style.fogOpacity) * (1 - t * t * (3 - 2 * t))).rounded())
        }

        func expanded(_ maskRow: Int) -> [Int] {
            columns.map { sample in
                coverage[maskRow * maskSide + sample.low] * (256 - sample.fraction)
                    + coverage[maskRow * maskSide + sample.high] * sample.fraction
            }
        }
        var expandedRows = [Int: [Int]]()
        for sample in rows {
            for maskRow in [sample.low, sample.high] where expandedRows[maskRow] == nil {
                expandedRows[maskRow] = expanded(maskRow)
            }
        }
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        rgba.withUnsafeMutableBufferPointer { output in
            alpha.withUnsafeBufferPointer { alpha in
                for (y, sample) in rows.enumerated() {
                    guard let above = expandedRows[sample.low], let below = expandedRows[sample.high] else { continue }
                    above.withUnsafeBufferPointer { above in
                        below.withUnsafeBufferPointer { below in
                            var index = y * side * 4 + 3
                            for x in 0..<side {
                                output[index] = alpha[(above[x] * (256 - sample.fraction) + below[x] * sample.fraction) >> 16]
                                index += 4
                            }
                        }
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

private final class ExplorationFogOverlay: NSObject, MKOverlay {
    let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
    let boundingMapRect = MKMapRect.world
}

private final class ExplorationFogRenderer: MKOverlayRenderer {
    private let source: ExplorationFogTileSource

    init(overlay: any MKOverlay, source: ExplorationFogTileSource) {
        self.source = source
        super.init(overlay: overlay)
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let world = MKMapSize.world.width
        let exactZoom = log2(world * Double(zoomScale) / Double(ExplorationFogTileSource.imageSide))
        let zoom = min(max(Int(exactZoom.rounded()), 0), ExplorationFogTileSource.maximumZoom)
        let dimension = 1 << zoom
        let side = world / Double(dimension)
        let columns = Int((mapRect.minX / side).rounded(.down))..<Int((mapRect.maxX / side).rounded(.up))
        let rows = max(0, Int((mapRect.minY / side).rounded(.down)))..<min(dimension, max(0, Int((mapRect.maxY / side).rounded(.up))))
        guard rows.lowerBound < rows.upperBound else { return }
        // Neighbouring tiles share exact edges; smoothing them would draw a seam.
        context.setShouldAntialias(false)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: CGFloat(source.style.fogOpacity) / 255)
        for y in rows {
            for x in columns {
                let frame = rect(for: MKMapRect(x: Double(x) * side, y: Double(y) * side, width: side, height: side))
                guard let image = source.image(x: x, y: y, z: zoom) else {
                    context.fill(frame)
                    continue
                }
                context.saveGState()
                context.translateBy(x: frame.minX, y: frame.maxY)
                context.scaleBy(x: 1, y: -1)
                context.draw(image, in: CGRect(origin: .zero, size: frame.size))
                context.restoreGState()
            }
        }
    }
}

@MainActor
final class ExplorationFogMapCoordinator: NSObject, MKMapViewDelegate {
    private let source = ExplorationFogTileSource()
    private var renderer: ExplorationFogRenderer?
    private var updates: Task<Void, Never>?

    deinit { updates?.cancel() }

    func makeMap(region: MKCoordinateRegion) -> MKMapView {
        let map = MKMapView(frame: .zero)
        map.isRotateEnabled = true
        map.isPitchEnabled = true
        map.setRegion(region, animated: false)
        map.delegate = self
        map.addOverlay(ExplorationFogOverlay(), level: .aboveLabels)
        updates = Task { [weak self] in
            let changes = NotificationCenter.default.notifications(named: .explorationRenderTilesDidUpdate)
                .map { $0.userInfo?[ExplorationRenderHierarchy.changedBlocksKey] as? [FogBlockID] }
            for await blocks in changes { self?.redraw(blocks) }
        }
        return map
    }

    func update(_ map: MKMapView, includeFlights: Bool, satellite: Bool) {
        map.mapType = satellite ? .satellite : .standard
        if source.setIncludeFlights(includeFlights) { renderer?.setNeedsDisplay() }
    }

    private func redraw(_ blocks: [FogBlockID]?) {
        source.invalidate(blocks)
        guard let blocks else { renderer?.setNeedsDisplay(); return }
        let side = MKMapSize.world.width / 65_536
        let changed = blocks.reduce(MKMapRect.null) {
            $0.union(MKMapRect(x: Double($1.x) * side, y: Double($1.y) * side, width: side, height: side))
        }
        if !changed.isNull { renderer?.setNeedsDisplay(changed) }
    }

    func mapView(_ mapView: MKMapView, rendererFor overlay: any MKOverlay) -> MKOverlayRenderer {
        let renderer = ExplorationFogRenderer(overlay: overlay, source: source)
        self.renderer = renderer
        return renderer
    }
}

#if os(iOS)
struct ExplorationFogMapRepresentable: UIViewRepresentable {
    let region: MKCoordinateRegion
    var includeFlights = false
    var satellite = false
    func makeCoordinator() -> ExplorationFogMapCoordinator { ExplorationFogMapCoordinator() }
    func makeUIView(context: Context) -> MKMapView { context.coordinator.makeMap(region: region) }
    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.update(map, includeFlights: includeFlights, satellite: satellite)
    }
}
#elseif os(macOS)
struct ExplorationFogMapRepresentable: NSViewRepresentable {
    let region: MKCoordinateRegion
    var includeFlights = false
    var satellite = false
    func makeCoordinator() -> ExplorationFogMapCoordinator { ExplorationFogMapCoordinator() }
    func makeNSView(context: Context) -> MKMapView { context.coordinator.makeMap(region: region) }
    func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.update(map, includeFlights: includeFlights, satellite: satellite)
    }
}
#endif

struct ExplorationPreparedMapDebugView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var includeFlights = false
    @State private var satellite = false
    @State private var message: String?
    var body: some View {
        ZStack(alignment: .bottom) {
            ExplorationFogMapRepresentable(region: initialRegion, includeFlights: includeFlights, satellite: satellite)
            VStack(alignment: .trailing, spacing: 8) {
                Toggle(String("Include flights"), isOn: $includeFlights)
                    .toggleStyle(.switch)
                Picker(String("Map style"), selection: $satellite) {
                    Text(verbatim: "Standard").tag(false)
                    Text(verbatim: "Satellite").tag(true)
                }
                .pickerStyle(.segmented)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .frame(maxWidth: 240)
            .frame(maxHeight: .infinity, alignment: .topTrailing)
            .padding()
            if let message {
                Text(message)
                    .font(.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding()
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(String("Prepared Fog Map"))
#if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
#endif
        .task {
            await keepRecentDaysCurrent()
        }
    }

    /// Reveals recent days now and what is recorded while the map stays open.
    private func keepRecentDaysCurrent() async {
        let container = modelContext.container
        var dayKeys: [String]?
        while !Task.isCancelled {
            do {
                if dayKeys == nil {
                    message = "Updating recent days…"
                    try await ExplorationPreparation.renderMissingTiles()
                }
                guard ExplorationPreparation.isEnabled() else {
                    message = "Preparation is off. Turn it on under Preparation, import, and export to reveal new days."
                    return
                }
                let recent: [String]
                if let dayKeys { recent = dayKeys }
                else { recent = try await ExplorationPreparation.queueMissingRecentDays(in: container) }
                try await ExplorationPreparation.prepareQueuedDays(recent, in: container, executionContext: .visibleMap)
                dayKeys = recent
                message = nil
            } catch is CancellationError {
                return
            } catch {
                message = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private var initialRegion: MKCoordinateRegion {
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 20, longitude: 0),
            span: MKCoordinateSpan(latitudeDelta: 120, longitudeDelta: 180)
        )
    }
}
#endif
