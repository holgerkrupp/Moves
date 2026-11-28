import CoreLocation
import Foundation

/// The only canonical leaf grid used by Exploration.
///
/// These values mirror the base raster used by Fog of World: Web Mercator at z=9,
/// 128 64x64 blocks per base tile. The representation is intentionally independent
/// of SwiftData, MapKit rendering, and any future transport.
enum FogRasterVersion: String, Codable, Sendable {
    case fogRasterV1
}

struct FogRasterCoordinate: Hashable, Codable, Sendable, Comparable {
    let x: UInt32
    let y: UInt32

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.y == rhs.y ? lhs.x < rhs.x : lhs.y < rhs.y
    }
}

struct FogCell: Hashable, Codable, Sendable {
    let coordinate: FogRasterCoordinate
}

struct FogBaseTileID: Hashable, Codable, Sendable, Comparable {
    let x: UInt16
    let y: UInt16

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.y == rhs.y ? lhs.x < rhs.x : lhs.y < rhs.y
    }
}

/// A block address in global block coordinates. Global blocks are 0...65535 on
/// each axis, which makes this address stable across Fog and Moves storage.
struct FogBlockID: Hashable, Codable, Sendable, Comparable {
    let x: UInt32
    let y: UInt32

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.y == rhs.y ? lhs.x < rhs.x : lhs.y < rhs.y
    }

    var baseTile: FogBaseTileID {
        FogBaseTileID(
            x: UInt16(x / FogRasterV1.blocksPerBaseTile),
            y: UInt16(y / FogRasterV1.blocksPerBaseTile)
        )
    }

    var localBlockX: UInt8 {
        UInt8(x % FogRasterV1.blocksPerBaseTile)
    }

    var localBlockY: UInt8 {
        UInt8(y % FogRasterV1.blocksPerBaseTile)
    }
}

struct FogRasterAddress: Hashable, Sendable {
    let cell: FogCell
    let baseTile: FogBaseTileID
    let block: FogBlockID
    let localCellX: UInt8
    let localCellY: UInt8
}

struct FogCellGeographicBounds: Equatable, Sendable {
    let west: Double
    let south: Double
    let east: Double
    let north: Double
}

/// A Fog-compatible 64x64 bitmap. Rows are stored top-to-bottom and each byte is
/// most-significant-bit first: cell x=0 is bit 7, x=7 is bit 0.
struct FogBitmapBlock: Equatable, Sendable {
    static let width = 64
    static let byteCount = 512

    private(set) var bytes: [UInt8]

    init(bytes: [UInt8] = Array(repeating: 0, count: Self.byteCount)) throws {
        guard bytes.count == Self.byteCount else {
            throw FogRasterError.invalidBitmapLength(bytes.count)
        }
        self.bytes = bytes
    }

    init(data: Data) throws {
        try self.init(bytes: Array(data))
    }

    func isSet(x: Int, y: Int) -> Bool {
        guard (0..<Self.width).contains(x), (0..<Self.width).contains(y) else { return false }
        let byteIndex = y * 8 + x / 8
        return bytes[byteIndex] & (1 << (7 - (x % 8))) != 0
    }

    mutating func set(x: Int, y: Int, _ value: Bool = true) {
        guard (0..<Self.width).contains(x), (0..<Self.width).contains(y) else { return }
        let byteIndex = y * 8 + x / 8
        let mask = UInt8(1 << (7 - (x % 8)))
        if value {
            bytes[byteIndex] |= mask
        } else {
            bytes[byteIndex] &= ~mask
        }
    }

    func data() -> Data {
        Data(bytes)
    }

    func union(_ other: Self) -> Self {
        var result = bytes
        for index in result.indices {
            result[index] |= other.bytes[index]
        }
        return try! Self(bytes: result)
    }

    var isEmpty: Bool {
        bytes.allSatisfy { $0 == 0 }
    }
}

enum FogRasterError: Error, Equatable {
    case invalidCoordinate
    case invalidBitmapLength(Int)
    case invalidBlockCoordinate
}

/// The result of consuming one bounded cursor batch.
///
/// Callers persist their cursor only after the corresponding staged output has
/// been committed. A cursor that is not complete is therefore an explicit
/// continuation, not a successfully processed day.
struct ExplorationCursorBatch: Codable, Equatable, Sendable {
    let consumed: Int
    let isComplete: Bool
}

/// The common contract for bounded, resumable streams used by Exploration.
///
/// Implementations must leave their cursor on the current element when
/// `visit` throws. This lets cancellation or a resource deadline retry that
/// element without silently losing it.
protocol ExplorationBoundedCursor {
    associatedtype Element

    var isComplete: Bool { get }

    @discardableResult
    mutating func advance(
        maximumElements: Int,
        visit: (Element) throws -> Void
    ) rethrows -> ExplorationCursorBatch
}

/// A persisted position inside one complete day source unit.
///
/// The preparation adapter owns the route and visit inputs. It uses this
/// value to resume at `routeIndex`/`segmentIndex`, or at `visitIndex` after all
/// routes are staged. `lineCursor` carries the cell-level position inside the
/// current segment. `dayKey` and `sourceRevision` prevent resuming a cursor
/// against edited or deleted source geometry.
struct ExplorationRouteDayCursor: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case routes
        case visits
        case complete
    }

    let dayKey: String
    let sourceRevision: String
    var stage: Stage
    /// The next route to process, or the route containing `lineCursor`.
    var routeIndex: Int
    /// The next segment start coordinate within `routeIndex`.
    var segmentIndex: Int
    /// The next visit to process once `stage == .visits`.
    var visitIndex: Int
    var lineCursor: FogRasterLineCursor?

    init(
        dayKey: String,
        sourceRevision: String,
        stage: Stage = .routes,
        routeIndex: Int = 0,
        segmentIndex: Int = 0,
        visitIndex: Int = 0,
        lineCursor: FogRasterLineCursor? = nil
    ) {
        self.dayKey = dayKey
        self.sourceRevision = sourceRevision
        self.stage = stage
        self.routeIndex = max(0, routeIndex)
        self.segmentIndex = max(0, segmentIndex)
        self.visitIndex = max(0, visitIndex)
        self.lineCursor = lineCursor
    }

    var isComplete: Bool {
        stage == .complete
    }

    /// Starts or restores a segment. The caller should stage the route's first
    /// cell separately when `segmentIndex == 0`; subsequent segments include
    /// both endpoints and the caller's set operation remains idempotent.
    mutating func beginSegment(
        routeIndex: Int,
        segmentIndex: Int,
        from: FogCell,
        to: FogCell
    ) {
        stage = .routes
        self.routeIndex = max(0, routeIndex)
        self.segmentIndex = max(0, segmentIndex)
        lineCursor = FogRasterLineCursor(from: from, to: to)
    }

    /// Marks the current segment as staged and advances to the next segment.
    mutating func finishSegment() {
        segmentIndex += 1
        lineCursor = nil
    }

    /// Marks the current route as staged and starts at its next route.
    mutating func finishRoute() {
        routeIndex += 1
        segmentIndex = 0
        lineCursor = nil
    }

    mutating func beginVisits() {
        stage = .visits
        lineCursor = nil
    }

    mutating func finishVisit() {
        visitIndex += 1
    }

    mutating func finish() {
        stage = .complete
        lineCursor = nil
    }
}

/// A lazy Bresenham traversal in canonical Fog cell coordinates.
///
/// X is unwrapped only for the duration of the traversal. The shorter direct
/// or wrapped delta is selected, while every yielded cell is normalized back
/// into the canonical `0 ..< globalCellDimension` range. No cell array is
/// allocated and the complete state is Codable for durable continuation.
struct FogRasterLineCursor: Codable, Equatable, Sendable, IteratorProtocol, ExplorationBoundedCursor {
    typealias Element = FogCell

    private let endX: Int
    private let endY: Int
    private let stepX: Int
    private let stepY: Int
    private let deltaX: Int
    private let deltaY: Int
    private var x: Int
    private var y: Int
    private var error: Int
    private var finished = false

    init(from start: FogCell, to end: FogCell) {
        let startX = Int(start.coordinate.x)
        let startY = Int(start.coordinate.y)
        let directDelta = Int(end.coordinate.x) - startX
        let dimension = Int(FogRasterV1.globalCellDimension)
        let wrappedDelta = directDelta >= 0 ? directDelta - dimension : directDelta + dimension
        let chosenDelta = abs(wrappedDelta) < abs(directDelta) ? wrappedDelta : directDelta

        self.x = startX
        self.y = startY
        self.endX = startX + chosenDelta
        self.endY = Int(end.coordinate.y)
        self.deltaX = abs(chosenDelta)
        self.deltaY = -abs(self.endY - startY)
        self.stepX = startX < self.endX ? 1 : -1
        self.stepY = startY < self.endY ? 1 : -1
        self.error = self.deltaX + self.deltaY
    }

    var isComplete: Bool {
        finished
    }

    /// Returns the next canonical cell, or nil after the endpoint has been
    /// consumed. `advance(maximumElements:visit:)` is preferable when output
    /// must be committed atomically before the cursor moves past a cell.
    mutating func next() -> FogCell? {
        guard !finished else { return nil }
        let cell = currentCell
        consumeCurrent()
        return cell
    }

    @discardableResult
    mutating func advance(
        maximumElements: Int,
        visit: (FogCell) throws -> Void
    ) rethrows -> ExplorationCursorBatch {
        guard maximumElements > 0, !finished else {
            return ExplorationCursorBatch(consumed: 0, isComplete: finished)
        }

        var consumed = 0
        while consumed < maximumElements, !finished {
            // Consume only after the callback succeeds. A thrown cancellation
            // or deadline therefore resumes at this exact cell.
            try visit(currentCell)
            consumeCurrent()
            consumed += 1
        }
        return ExplorationCursorBatch(consumed: consumed, isComplete: finished)
    }

    private var currentCell: FogCell {
        let dimension = Int(FogRasterV1.globalCellDimension)
        let wrappedX = ((x % dimension) + dimension) % dimension
        return FogCell(coordinate: FogRasterCoordinate(x: UInt32(wrappedX), y: UInt32(y)))
    }

    private mutating func consumeCurrent() {
        if x == endX && y == endY {
            finished = true
            return
        }

        let twiceError = 2 * error
        if twiceError >= deltaY {
            error += deltaY
            x += stepX
        }
        if twiceError <= deltaX {
            error += deltaX
            y += stepY
        }
    }
}

enum FogRasterV1 {
    static let version = FogRasterVersion.fogRasterV1
    static let baseTileZoom = 9
    static let baseTileCount: UInt32 = 512
    static let blocksPerBaseTile: UInt32 = 128
    static let cellsPerBlock: UInt32 = 64
    static let cellsPerBaseTile: UInt32 = blocksPerBaseTile * cellsPerBlock
    static let globalCellDimension: UInt32 = baseTileCount * cellsPerBaseTile
    static let webMercatorMaximumLatitude = 85.0511287798066
    static let earthRadiusMeters = 6_378_137.0

    static func address(for coordinate: CLLocationCoordinate2D) throws -> FogRasterAddress {
        guard coordinate.latitude.isFinite, coordinate.longitude.isFinite else {
            throw FogRasterError.invalidCoordinate
        }

        let longitude = normalizedLongitude(coordinate.longitude)
        let latitude = min(max(coordinate.latitude, -webMercatorMaximumLatitude), webMercatorMaximumLatitude)
        let x = ((longitude + 180) / 360) * Double(globalCellDimension)
        let latitudeRadians = latitude * .pi / 180
        let y = ((.pi - asinh(tan(latitudeRadians))) / (2 * .pi)) * Double(globalCellDimension)

        let globalX = UInt32(min(max(floor(x), 0), Double(globalCellDimension - 1)))
        let globalY = UInt32(min(max(floor(y), 0), Double(globalCellDimension - 1)))
        let raster = FogRasterCoordinate(x: globalX, y: globalY)
        let cell = FogCell(coordinate: raster)
        let baseTile = FogBaseTileID(
            x: UInt16(globalX / cellsPerBaseTile),
            y: UInt16(globalY / cellsPerBaseTile)
        )
        let block = FogBlockID(x: globalX / cellsPerBlock, y: globalY / cellsPerBlock)
        return FogRasterAddress(
            cell: cell,
            baseTile: baseTile,
            block: block,
            localCellX: UInt8(globalX % cellsPerBlock),
            localCellY: UInt8(globalY % cellsPerBlock)
        )
    }

    static func address(for cell: FogCell) throws -> FogRasterAddress {
        guard cell.coordinate.x < globalCellDimension, cell.coordinate.y < globalCellDimension else {
            throw FogRasterError.invalidBlockCoordinate
        }
        let x = cell.coordinate.x
        let y = cell.coordinate.y
        return FogRasterAddress(
            cell: cell,
            baseTile: FogBaseTileID(x: UInt16(x / cellsPerBaseTile), y: UInt16(y / cellsPerBaseTile)),
            block: FogBlockID(x: x / cellsPerBlock, y: y / cellsPerBlock),
            localCellX: UInt8(x % cellsPerBlock),
            localCellY: UInt8(y % cellsPerBlock)
        )
    }

    static func bitmapBit(for cell: FogCell) throws -> (x: Int, y: Int) {
        let address = try address(for: cell)
        return (Int(address.localCellX), Int(address.localCellY))
    }

    static func geographicBounds(for cell: FogCell) throws -> FogCellGeographicBounds {
        _ = try address(for: cell)
        let x = Double(cell.coordinate.x)
        let y = Double(cell.coordinate.y)
        let dimension = Double(globalCellDimension)
        func latitude(for y: Double) -> Double {
            atan(sinh(.pi - (2 * .pi * y / dimension))) * 180 / .pi
        }
        return FogCellGeographicBounds(
            west: x / dimension * 360 - 180,
            south: latitude(for: y + 1),
            east: (x + 1) / dimension * 360 - 180,
            north: latitude(for: y)
        )
    }

    /// Spherical Earth area of the geographic cell footprint. The canonical
    /// identity remains Web Mercator; this is only for latitude-aware metrics.
    static func areaSquareMeters(for cell: FogCell) throws -> Double {
        _ = try address(for: cell)
        return cellAreaSquareMeters(forGlobalY: cell.coordinate.y)
    }

    static func cellAreaSquareMeters(forGlobalY globalY: UInt32) -> Double {
        let dimension = Double(globalCellDimension)
        let latitude: (Double) -> Double = { y in
            atan(sinh(.pi - (2 * .pi * y / dimension))) * 180 / .pi
        }
        let westToEastRadians = 360.0 / dimension * .pi / 180
        let south = latitude(Double(globalY) + 1) * .pi / 180
        let north = latitude(Double(globalY)) * .pi / 180
        return earthRadiusMeters * earthRadiusMeters * westToEastRadians * (sin(north) - sin(south))
    }

    static func normalizedLongitude(_ longitude: Double) -> Double {
        var result = longitude.truncatingRemainder(dividingBy: 360)
        if result <= -180 { result += 360 }
        if result >= 180 { result -= 360 }
        return result
    }

    /// Creates a lazy, resumable traversal in the canonical Fog raster.
    static func lineCursor(from start: FogCell, to end: FogCell) -> FogRasterLineCursor {
        FogRasterLineCursor(from: start, to: end)
    }

    /// The small collector retained for tests and compatibility. Production
    /// callers should use `lineCursor(from:to:)` and consume bounded batches.
    static func cellsAlongLine(from start: FogCell, to end: FogCell) -> [FogCell] {
        var result: [FogCell] = []
        var cursor = lineCursor(from: start, to: end)
        _ = cursor.advance(maximumElements: Int.max) { result.append($0) }
        return result
    }

    static func forEachCellAlongLine(
        from start: FogCell,
        to end: FogCell,
        _ visit: (FogCell) throws -> Void
    ) rethrows {
        var cursor = lineCursor(from: start, to: end)
        _ = try cursor.advance(maximumElements: Int.max, visit: visit)
    }
}
