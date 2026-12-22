import CoreLocation
import Foundation
import Synchronization

private final class ExplorationResourceBundleAnchor: NSObject {}

private func explorationResourceURL(
    named name: String,
    bundle: Bundle
) -> URL? {
    var bundles = [bundle, Bundle(for: ExplorationResourceBundleAnchor.self)]
    bundles.append(contentsOf: Bundle.allBundles)
    bundles.append(contentsOf: Bundle.allFrameworks)
    for candidate in bundles {
        if let url = candidate.url(forResource: name, withExtension: "json") {
            return url
        }
    }
    return nil
}

struct ExplorationCountry: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let name: String
}

enum ExplorationGeographyError: Error, Equatable {
    case missingDataset
    case invalidDataset
}

private struct ExplorationBoundaryBounds: Sendable {
    let minLongitude: Double
    let maxLongitude: Double
    let minLatitude: Double
    let maxLatitude: Double

    private var crossesAntimeridian: Bool {
        maxLongitude - minLongitude > 180
            && minLongitude > -180
            && maxLongitude < 180
    }

    func contains(longitude: Double, latitude: Double) -> Bool {
        latitude >= minLatitude && latitude <= maxLatitude
            && longitudeContains(longitude, min: minLongitude, max: maxLongitude)
    }

    func intersects(_ bounds: FogCellGeographicBounds) -> Bool {
        bounds.north >= minLatitude && bounds.south <= maxLatitude
            && longitudeIntersects(bounds, min: minLongitude, max: maxLongitude)
    }

    func longitudeBuckets(offset: Double, width: Double, count: Int) -> [Int] {
        let minimum = min(max(Int(floor((minLongitude + offset) / width)), 0), count - 1)
        let maximum = min(max(Int(floor((maxLongitude + offset) / width)), 0), count - 1)
        guard crossesAntimeridian else { return Array(minimum...maximum) }
        return Array(0...minimum) + Array(maximum..<count)
    }
}

private func longitudeContains(_ longitude: Double, min minimum: Double, max maximum: Double) -> Bool {
    if maximum - minimum > 180 && minimum > -180 && maximum < 180 {
        return longitude >= maximum || longitude <= minimum
    }
    return longitude >= minimum && longitude <= maximum
}

private func longitudeIntersects(
    _ bounds: FogCellGeographicBounds,
    min minimum: Double,
    max maximum: Double
) -> Bool {
    if maximum - minimum > 180 && minimum > -180 && maximum < 180 {
        return bounds.west <= minimum || bounds.east >= maximum
    }
    return bounds.east >= minimum && bounds.west <= maximum
}

private func validBoundaryPolygons(_ polygons: [[[[Double]]]]) -> Bool {
    !polygons.isEmpty && polygons.allSatisfy { polygon in
        !polygon.isEmpty && polygon.allSatisfy { ring in
            ring.count >= 3 && ring.allSatisfy { point in
                point.count >= 2 && point[0].isFinite && point[1].isFinite
            }
        }
    }
}

/// What a tenth-of-a-degree tile holds. Without a boundary inside it, every
/// point of the tile has the same answer.
private enum ExplorationCountryTile: Sendable {
    case mixed
    case uniform(String?)
}

private final class ExplorationCountryTileCache: Sendable {
    let tiles = Mutex<[Int: ExplorationCountryTile]>([:])
}

/// Offline country resolver backed by the vendored Natural Earth admin-0
/// dataset. Country assignment is separate from the Fog raster identity.
struct ExplorationCountryResolver: Sendable {
    let datasetVersion: Int
    let datasetSource: String
    private let tileCache = ExplorationCountryTileCache()
    private let countries: [BoundaryCountry]
    private let bucketIndex: [Int: [Int]]

    var availableCountries: [ExplorationCountry] {
        countries
            .map { ExplorationCountry(id: $0.id, name: $0.name) }
            .sorted { $0.id < $1.id }
    }

    /// Returns outer rings for debug/presentation maps. These coordinates are
    /// derived from the boundary dataset; canonical Fog cells remain the
    /// authoritative exploration representation.
    func boundaryRings(for countryID: String) -> [[CLLocationCoordinate2D]] {
        countries
            .filter { $0.id == countryID }
            .flatMap { country in
                country.polygons.compactMap { polygon in
                    guard let outer = polygon.first else { return nil }
                    return outer.compactMap { point in
                        guard point.count >= 2 else { return nil }
                        return CLLocationCoordinate2D(latitude: point[1], longitude: point[0])
                    }
                }
            }
    }

    init(data: Data) throws {
        let decoded = try JSONDecoder().decode(BoundaryDataset.self, from: data)
        guard decoded.version == 1, !decoded.countries.isEmpty,
              decoded.countries.allSatisfy({ validBoundaryPolygons($0.polygons) }) else {
            throw ExplorationGeographyError.invalidDataset
        }
        datasetVersion = decoded.version
        datasetSource = decoded.source
        countries = decoded.countries.map(BoundaryCountry.init)
        var index = [Int: [Int]]()
        for (countryIndex, country) in countries.enumerated() {
            let minLatitudeBucket = Self.bucketCoordinate(country.minLatitude, offset: 90, width: 10, count: 18)
            let maxLatitudeBucket = Self.bucketCoordinate(country.maxLatitude, offset: 90, width: 10, count: 18)
            for latitudeBucket in minLatitudeBucket...maxLatitudeBucket {
                for longitudeBucket in country.longitudeBuckets {
                    index[Self.bucketKey(longitude: longitudeBucket, latitude: latitudeBucket), default: []].append(countryIndex)
                }
            }
        }
        bucketIndex = index
    }

    /// Preparation asks for the resolver several times per slice. Decoding the
    /// boundary JSON costs far more than a typical day's raster, so the app
    /// bundle's copy is parsed once per process.
    private static let mainBundleResolver = Result { try load(bundle: .main) }

    static func bundled(bundle: Bundle = .main) throws -> Self {
        if bundle == .main { return try mainBundleResolver.get() }
        return try load(bundle: bundle)
    }

    private static func load(bundle: Bundle) throws -> Self {
        guard let url = explorationResourceURL(named: "ExplorationCountryBoundaries", bundle: bundle) else {
            throw ExplorationGeographyError.missingDataset
        }
        return try Self(data: Data(contentsOf: url))
    }

    func country(at coordinate: CLLocationCoordinate2D) -> ExplorationCountry? {
        guard coordinate.latitude.isFinite, coordinate.longitude.isFinite else { return nil }
        let longitude = FogRasterV1.normalizedLongitude(coordinate.longitude)
        let longitudeBucket = Self.bucketCoordinate(longitude, offset: 180, width: 10, count: 36)
        let latitudeBucket = Self.bucketCoordinate(coordinate.latitude, offset: 90, width: 10, count: 18)
        let candidateIndexes = bucketIndex[Self.bucketKey(longitude: longitudeBucket, latitude: latitudeBucket)] ?? []
        let candidates = candidateIndexes.compactMap { countries[$0] }
            .filter { $0.contains(longitude: longitude, latitude: coordinate.latitude) }
        guard let country = candidates.sorted(by: { $0.id < $1.id }).first else { return nil }
        return ExplorationCountry(id: country.id, name: country.name)
    }

    /// Assigns a canonical cell to the country with the largest covered area.
    /// The clipping happens in the same Web-Mercator coordinate space as the
    /// raster, so border cells do not depend on an arbitrary sample grid.
    func country(for cell: FogCell, sampleGrid: Int = 5) throws -> ExplorationCountry? {
        let bounds = try FogRasterV1.geographicBounds(for: cell)
        let candidates = candidateCountries(for: bounds)
        if let interior = candidates.first(where: { candidates.count == 1 && $0.containsEntirely(bounds) }) {
            return ExplorationCountry(id: interior.id, name: interior.name)
        }
        let covered = candidates.compactMap { country -> (ExplorationCountry, Double)? in
            let area = country.coveredArea(in: bounds)
            guard area > 0 else { return nil }
            return (ExplorationCountry(id: country.id, name: country.name), area)
        }
        if let best = covered.sorted(by: { $0.1 == $1.1 ? $0.0.id < $1.0.id : $0.1 > $1.1 }).first {
            return best.0
        }
        // Keep the previous deterministic fallback for datasets containing a
        // deliberately incomplete coastline or a disputed sentinel polygon.
        return sampleCountry(in: bounds, grid: max(1, sampleGrid))
    }

    /// Safe block/route shortcut: no boundary or hole may enter the rectangle.
    func interiorCountry(in bounds: FogCellGeographicBounds) -> ExplorationCountry? {
        let candidates = candidateCountries(for: bounds).filter {
            $0.maxLatitude >= bounds.south && $0.minLatitude <= bounds.north
                && longitudeIntersects(bounds, min: $0.minLongitude, max: $0.maxLongitude)
        }
        guard candidates.count == 1, let country = candidates.first,
              country.containsEntirely(bounds) else { return nil }
        return ExplorationCountry(id: country.id, name: country.name)
    }

    /// Splits an observed geometry segment at every candidate boundary. Testing
    /// interval interiors retains a crossing even when both endpoints are in the
    /// same country, without classifying the millions of raster cells it spans.
    func countryFractions(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D) -> [String: Double] {
        guard CLLocationCoordinate2DIsValid(start), CLLocationCoordinate2DIsValid(end) else { return [:] }
        let x0 = FogRasterV1.normalizedLongitude(start.longitude)
        var delta = FogRasterV1.normalizedLongitude(end.longitude) - x0
        if delta > 180 { delta -= 360 }
        if delta < -180 { delta += 360 }
        let x1 = x0 + delta
        let y0 = start.latitude, y1 = end.latitude
        if abs(delta) + abs(y1 - y0) < 1e-12 {
            return country(at: start).map { [$0.id: 1] } ?? [:]
        }
        // Days repeat the same places, so most segments need no boundary math.
        if case .uniform(let id) = tile(west: min(x0, x1), south: min(y0, y1), east: max(x0, x1), north: max(y0, y1)) {
            return id.map { [$0: 1] } ?? [:]
        }
        if min(x0, x1) >= -180, max(x0, x1) <= 180,
           let interior = interiorCountry(in: FogCellGeographicBounds(
               west: min(x0, x1), south: min(y0, y1), east: max(x0, x1), north: max(y0, y1))) {
            return [interior.id: 1]
        }
        let west = min(x0, x1), east = max(x0, x1)
        let south = min(y0, y1), north = max(y0, y1)
        let bounds = FogCellGeographicBounds(west: max(-180, west), south: south, east: min(180, east), north: north)
        var candidates = candidateCountries(for: bounds)
        if east > 180 {
            candidates += candidateCountries(for: FogCellGeographicBounds(west: -180, south: south, east: east - 360, north: north))
        } else if west < -180 {
            candidates += candidateCountries(for: FogCellGeographicBounds(west: west + 360, south: south, east: 180, north: north))
        }
        var cuts = [0.0, 1.0]
        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate.id).inserted {
            for polygon in candidate.polygons {
                for ring in polygon {
                    guard ring.count > 1 else { continue }
                    for i in ring.indices {
                        let a = ring[i], b = ring[(i + 1) % ring.count]
                        if (a[1] < south && b[1] < south) || (a[1] > north && b[1] > north) { continue }
                        // Shift each edge near this segment; do not interpolate
                        // the long way around the international date line.
                        var ax = a[0], bx = b[0]
                        while ax - x0 > 180 { ax -= 360 }
                        while ax - x0 < -180 { ax += 360 }
                        while bx - ax > 180 { bx -= 360 }
                        while bx - ax < -180 { bx += 360 }
                        if (ax < west && bx < west) || (ax > east && bx > east) { continue }
                        if let t = explorationSegmentIntersection(
                            x0: x0, y0: y0, x1: x1, y1: y1,
                            ax: ax, ay: a[1], bx: bx, by: b[1]) { cuts.append(t) }
                    }
                }
            }
        }
        cuts.sort()
        var result = [String: Double]()
        for (lower, upper) in zip(cuts, cuts.dropFirst()) where upper - lower > 1e-12 {
            let t = (lower + upper) / 2
            let point = CLLocationCoordinate2D(latitude: y0 + (y1 - y0) * t,
                                               longitude: FogRasterV1.normalizedLongitude(x0 + delta * t))
            if let country = country(at: point) { result[country.id, default: 0] += upper - lower }
        }
        return result
    }

    /// The shared answer of the tiles under a short segment, else `.mixed`.
    private func tile(west: Double, south: Double, east: Double, north: Double) -> ExplorationCountryTile {
        guard west >= -180, east < 180, south >= -90, north < 90 else { return .mixed }
        let columns = Int(floor(west * 10))...Int(floor(east * 10))
        let rows = Int(floor(south * 10))...Int(floor(north * 10))
        guard columns.count <= 2, rows.count <= 2 else { return .mixed }
        var shared: String??
        for row in rows {
            for column in columns {
                guard case .uniform(let id) = tile(column: column, row: row), shared == nil || shared == .some(id) else { return .mixed }
                shared = .some(id)
            }
        }
        return shared.map { .uniform($0) } ?? .mixed
    }

    private func tile(column: Int, row: Int) -> ExplorationCountryTile {
        let key = (row + 900) * 3_600 + column + 1_800
        if let cached = tileCache.tiles.withLock({ $0[key] }) { return cached }
        let bounds = FogCellGeographicBounds(west: Double(column) / 10, south: Double(row) / 10,
                                             east: Double(column + 1) / 10, north: Double(row + 1) / 10)
        let result: ExplorationCountryTile = candidateCountries(for: bounds).contains(where: { $0.hasBoundary(in: bounds) })
            ? .mixed
            : .uniform(country(at: CLLocationCoordinate2D(latitude: (bounds.south + bounds.north) / 2,
                                                          longitude: (bounds.west + bounds.east) / 2))?.id)
        tileCache.tiles.withLock { $0[key] = result }
        return result
    }

    private static func bucketCoordinate(_ value: Double, offset: Double, width: Double, count: Int) -> Int {
        min(max(Int(floor((value + offset) / width)), 0), count - 1)
    }

    private static func bucketKey(longitude: Int, latitude: Int) -> Int {
        latitude * 36 + longitude
    }

    private func candidateCountries(for bounds: FogCellGeographicBounds) -> [BoundaryCountry] {
        let minLongitude = Self.bucketCoordinate(bounds.west, offset: 180, width: 10, count: 36)
        let maxLongitude = Self.bucketCoordinate(bounds.east, offset: 180, width: 10, count: 36)
        let minLatitude = Self.bucketCoordinate(bounds.south, offset: 90, width: 10, count: 18)
        let maxLatitude = Self.bucketCoordinate(bounds.north, offset: 90, width: 10, count: 18)
        let indexes = Set((minLatitude...maxLatitude).flatMap { latitude in
            (minLongitude...maxLongitude).flatMap { longitude in
                bucketIndex[Self.bucketKey(longitude: longitude, latitude: latitude)] ?? []
            }
        })
        return indexes.compactMap { countries[$0] }
    }

    private func sampleCountry(in bounds: FogCellGeographicBounds, grid: Int) -> ExplorationCountry? {
        var counts = [String: (country: ExplorationCountry, count: Int)]()
        for row in 0..<grid {
            for column in 0..<grid {
                let latitude = bounds.south + (bounds.north - bounds.south) * (Double(row) + 0.5) / Double(grid)
                let longitude = bounds.west + (bounds.east - bounds.west) * (Double(column) + 0.5) / Double(grid)
                guard let country = country(at: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)) else { continue }
                counts[country.id, default: (country, 0)].count += 1
            }
        }
        return counts.values.sorted {
            $0.count == $1.count ? $0.country.id < $1.country.id : $0.count > $1.count
        }.first?.country
    }

    func aggregate(cells: [FogCell], sampleGrid: Int = 5) throws -> [ExplorationCountry: Int] {
        var result = [ExplorationCountry: Int]()
        for cell in cells {
            try Task.checkCancellation()
            if let country = try country(for: cell, sampleGrid: sampleGrid) {
                result[country, default: 0] += 1
            }
        }
        return result
    }

    private struct BoundaryDataset: Decodable {
        let version: Int
        let source: String
        let countries: [BoundaryRecord]
    }

    private struct BoundaryRecord: Decodable {
        let id: String
        let name: String
        let polygons: [[[[Double]]]]
    }

    private struct BoundaryCountry: Sendable {
        let id: String
        let name: String
        let polygons: [[[[Double]]]]
        private let polygonBounds: [ExplorationBoundaryBounds]
        let minLongitude: Double
        let maxLongitude: Double
        let minLatitude: Double
        let maxLatitude: Double

        var longitudeBuckets: [Int] {
            let bounds = ExplorationBoundaryBounds(
                minLongitude: minLongitude,
                maxLongitude: maxLongitude,
                minLatitude: minLatitude,
                maxLatitude: maxLatitude
            )
            return bounds.longitudeBuckets(offset: 180, width: 10, count: 36)
        }

        init(_ record: BoundaryRecord) {
            // Natural Earth's `-99` sentinel is used for a small number of
            // disputed/special polygons and, in some releases, for France
            // and Norway. Keep the source geometry but normalize the common
            // country identifiers at the resolver boundary.
            id = Self.canonicalID(for: record.name, fallback: record.id)
            name = record.name
            polygons = record.polygons
            polygonBounds = record.polygons.map { polygon in
                let points = polygon.flatMap { $0 }
                return ExplorationBoundaryBounds(
                    minLongitude: points.map { $0[0] }.min() ?? -180,
                    maxLongitude: points.map { $0[0] }.max() ?? 180,
                    minLatitude: points.map { $0[1] }.min() ?? -90,
                    maxLatitude: points.map { $0[1] }.max() ?? 90
                )
            }
            let points = record.polygons.flatMap { $0 }.flatMap { $0 }
            minLongitude = points.map { $0[0] }.min() ?? -180
            maxLongitude = points.map { $0[0] }.max() ?? 180
            minLatitude = points.map { $0[1] }.min() ?? -90
            maxLatitude = points.map { $0[1] }.max() ?? 90
        }

        func contains(longitude: Double, latitude: Double) -> Bool {
            guard longitudeContains(longitude, min: minLongitude, max: maxLongitude),
                  latitude >= minLatitude, latitude <= maxLatitude else { return false }
            return zip(polygons, polygonBounds).contains { pair in
                let (polygon, bounds) = pair
                guard bounds.contains(longitude: longitude, latitude: latitude) else { return false }
                guard let outer = polygon.first, pointInRing(longitude: longitude, latitude: latitude, ring: outer) else { return false }
                return !polygon.dropFirst().contains { pointInRing(longitude: longitude, latitude: latitude, ring: $0) }
            }
        }

        func containsEntirely(_ bounds: FogCellGeographicBounds) -> Bool {
            // A ring entering the box (enclave, hole, coastline) makes it an
            // edge case, not an interior. Without one, all of it is on the same side.
            !hasBoundary(in: bounds)
                && contains(longitude: (bounds.west + bounds.east) / 2, latitude: (bounds.south + bounds.north) / 2)
        }

        func hasBoundary(in bounds: FogCellGeographicBounds) -> Bool {
            for polygon in polygons {
                for ring in polygon {
                    for i in ring.indices {
                        let a = ring[i], b = ring[(i + 1) % ring.count]
                        // Almost every edge lies wholly to one side of the box.
                        if (a[0] < bounds.west && b[0] < bounds.west) || (a[0] > bounds.east && b[0] > bounds.east)
                            || (a[1] < bounds.south && b[1] < bounds.south) || (a[1] > bounds.north && b[1] > bounds.north) { continue }
                        if a[0] >= bounds.west, a[0] <= bounds.east,
                           a[1] >= bounds.south, a[1] <= bounds.north { return true }
                        for edge in [(bounds.west, bounds.south, bounds.east, bounds.south),
                                     (bounds.east, bounds.south, bounds.east, bounds.north),
                                     (bounds.east, bounds.north, bounds.west, bounds.north),
                                     (bounds.west, bounds.north, bounds.west, bounds.south)] {
                            if explorationSegmentIntersection(x0: a[0], y0: a[1], x1: b[0], y1: b[1],
                                ax: edge.0, ay: edge.1, bx: edge.2, by: edge.3) != nil { return true }
                        }
                    }
                }
            }
            // No boundary enters the box, so all of it is on the same side.
            return false
        }

        func coveredArea(in bounds: FogCellGeographicBounds) -> Double {
            return zip(polygons, polygonBounds).reduce(0) { total, pair in
                let (polygon, polygonBounds) = pair
                guard polygonBounds.intersects(bounds) else { return total }
                guard let outer = polygon.first else { return total }
                let outerArea = projectedClippedRingArea(outer, in: bounds)
                let holeArea = polygon.dropFirst().reduce(0) { $0 + projectedClippedRingArea($1, in: bounds) }
                return total + max(0, outerArea - holeArea)
            }
        }

        private static func canonicalID(for name: String, fallback: String) -> String {
            switch name {
            case "France": return "FR"
            case "Norway": return "NO"
            case "Kosovo": return "XK"
            case "Northern Cyprus": return "XC"
            case "Dhekelia Sovereign Base Area", "Akrotiri Sovereign Base Area": return "CY"
            default: return fallback
            }
        }
    }
}

private func pointInRing(longitude: Double, latitude: Double, ring: [[Double]]) -> Bool {
    // The datasets' coordinates are validated when they are decoded.
    guard ring.count >= 3 else { return false }
    var inside = false
    var previous = ring[ring.count - 1]
    for current in ring {
        if (current[1] > latitude) != (previous[1] > latitude) {
            let currentLongitude = longitudeNear(current[0], center: longitude)
            let previousLongitude = longitudeNear(previous[0], center: longitude)
            if longitude < (previousLongitude - currentLongitude) * (latitude - current[1]) / (previous[1] - current[1]) + currentLongitude {
                inside.toggle()
            }
        }
        previous = current
    }
    return inside
}

private func longitudeNear(_ value: Double, center: Double) -> Double {
    var result = FogRasterV1.normalizedLongitude(value)
    while result - center > 180 { result -= 360 }
    while result - center < -180 { result += 360 }
    return result
}

struct ExplorationAdministrativeRegion: Codable, Equatable, Hashable, Sendable, Identifiable {
    let id: String
    let countryID: String
    let name: String
}

/// Offline first-level administrative resolver. It uses the same deterministic
/// cell sampling policy as country attribution and remains independent from the
/// canonical raster identity.
struct ExplorationAdministrativeRegionResolver: Sendable {
    private let regions: [BoundaryRegion]
    private let bucketIndex: [Int: [Int]]

    init(data: Data) throws {
        let decoded = try JSONDecoder().decode(BoundaryDataset.self, from: data)
        guard decoded.version == 1, !decoded.regions.isEmpty,
              decoded.regions.allSatisfy({ validBoundaryPolygons($0.polygons) }) else {
            throw ExplorationGeographyError.invalidDataset
        }
        regions = decoded.regions.map(BoundaryRegion.init)
        var index = [Int: [Int]]()
        for (regionIndex, region) in regions.enumerated() {
            let minLat = Self.bucketCoordinate(region.minLatitude, offset: 90, width: 10, count: 18)
            let maxLat = Self.bucketCoordinate(region.maxLatitude, offset: 90, width: 10, count: 18)
            for latitude in minLat...maxLat {
                for longitude in region.longitudeBuckets {
                    index[Self.bucketKey(longitude: longitude, latitude: latitude), default: []].append(regionIndex)
                }
            }
        }
        bucketIndex = index
    }

    static func bundled(bundle: Bundle = .main) throws -> Self {
        guard let url = explorationResourceURL(named: "ExplorationAdministrativeBoundaries", bundle: bundle) else {
            throw ExplorationGeographyError.missingDataset
        }
        return try Self(data: Data(contentsOf: url))
    }

    var availableRegions: [ExplorationAdministrativeRegion] {
        regions.map { ExplorationAdministrativeRegion(id: $0.id, countryID: $0.countryID, name: $0.name) }
            .sorted { $0.id < $1.id }
    }

    func region(at coordinate: CLLocationCoordinate2D) -> ExplorationAdministrativeRegion? {
        guard coordinate.latitude.isFinite, coordinate.longitude.isFinite else { return nil }
        let longitude = FogRasterV1.normalizedLongitude(coordinate.longitude)
        let key = Self.bucketKey(
            longitude: Self.bucketCoordinate(longitude, offset: 180, width: 10, count: 36),
            latitude: Self.bucketCoordinate(coordinate.latitude, offset: 90, width: 10, count: 18)
        )
        let candidates = (bucketIndex[key] ?? []).compactMap { regions[$0] }
            .filter { $0.contains(longitude: longitude, latitude: coordinate.latitude) }
            .sorted { $0.id < $1.id }
        guard let region = candidates.first else { return nil }
        return ExplorationAdministrativeRegion(id: region.id, countryID: region.countryID, name: region.name)
    }

    func region(for cell: FogCell, sampleGrid: Int = 5) throws -> ExplorationAdministrativeRegion? {
        let bounds = try FogRasterV1.geographicBounds(for: cell)
        let minLongitude = Self.bucketCoordinate(bounds.west, offset: 180, width: 10, count: 36)
        let maxLongitude = Self.bucketCoordinate(bounds.east, offset: 180, width: 10, count: 36)
        let minLatitude = Self.bucketCoordinate(bounds.south, offset: 90, width: 10, count: 18)
        let maxLatitude = Self.bucketCoordinate(bounds.north, offset: 90, width: 10, count: 18)
        let indexes = Set((minLatitude...maxLatitude).flatMap { latitude in
            (minLongitude...maxLongitude).flatMap { longitude in
                bucketIndex[Self.bucketKey(longitude: longitude, latitude: latitude)] ?? []
            }
        })
        if let interior = indexes.compactMap({ regions[$0] }).first(where: {
            indexes.count == 1 && $0.containsEntirely(bounds)
        }) {
            return ExplorationAdministrativeRegion(id: interior.id, countryID: interior.countryID, name: interior.name)
        }
        let covered = indexes.compactMap { index -> (ExplorationAdministrativeRegion, Double)? in
            let region = regions[index]
            let area = region.coveredArea(in: bounds)
            guard area > 0 else { return nil }
            return (ExplorationAdministrativeRegion(id: region.id, countryID: region.countryID, name: region.name), area)
        }
        if let best = covered.sorted(by: { $0.1 == $1.1 ? $0.0.id < $1.0.id : $0.1 > $1.1 }).first {
            return best.0
        }
        var counts = [String: (region: ExplorationAdministrativeRegion, count: Int)]()
        let grid = max(1, sampleGrid)
        for row in 0..<grid {
            for column in 0..<grid {
                let latitude = bounds.south + (bounds.north - bounds.south) * (Double(row) + 0.5) / Double(grid)
                let longitude = bounds.west + (bounds.east - bounds.west) * (Double(column) + 0.5) / Double(grid)
                guard let region = region(at: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)) else { continue }
                counts[region.id, default: (region, 0)].count += 1
            }
        }
        return counts.values.sorted {
            $0.count == $1.count ? $0.region.id < $1.region.id : $0.count > $1.count
        }.first?.region
    }

    private struct BoundaryDataset: Decodable {
        let version: Int
        let source: String
        let regions: [BoundaryRecord]
    }

    private struct BoundaryRecord: Decodable {
        let id: String
        let countryID: String
        let name: String
        let polygons: [[[[Double]]]]
    }

    private struct BoundaryRegion: Sendable {
        let id: String
        let countryID: String
        let name: String
        let polygons: [[[[Double]]]]
        private let polygonBounds: [ExplorationBoundaryBounds]
        let minLongitude: Double
        let maxLongitude: Double
        let minLatitude: Double
        let maxLatitude: Double

        init(_ record: BoundaryRecord) {
            id = record.id
            countryID = record.countryID
            name = record.name
            polygons = record.polygons
            polygonBounds = record.polygons.map { polygon in
                let points = polygon.flatMap { $0 }
                return ExplorationBoundaryBounds(
                    minLongitude: points.map { $0[0] }.min() ?? -180,
                    maxLongitude: points.map { $0[0] }.max() ?? 180,
                    minLatitude: points.map { $0[1] }.min() ?? -90,
                    maxLatitude: points.map { $0[1] }.max() ?? 90
                )
            }
            let points = record.polygons.flatMap { $0 }.flatMap { $0 }
            minLongitude = points.map { $0[0] }.min() ?? -180
            maxLongitude = points.map { $0[0] }.max() ?? 180
            minLatitude = points.map { $0[1] }.min() ?? -90
            maxLatitude = points.map { $0[1] }.max() ?? 90
        }

        var longitudeBuckets: [Int] {
            let bounds = ExplorationBoundaryBounds(
                minLongitude: minLongitude,
                maxLongitude: maxLongitude,
                minLatitude: minLatitude,
                maxLatitude: maxLatitude
            )
            return bounds.longitudeBuckets(offset: 180, width: 10, count: 36)
        }

        func contains(longitude: Double, latitude: Double) -> Bool {
            guard latitude >= minLatitude, latitude <= maxLatitude,
                  longitudeContains(longitude, min: minLongitude, max: maxLongitude) else { return false }
            return zip(polygons, polygonBounds).contains { polygon, bounds in
                guard bounds.contains(longitude: longitude, latitude: latitude) else { return false }
                guard let outer = polygon.first, pointInRing(longitude: longitude, latitude: latitude, ring: outer) else { return false }
                return !polygon.dropFirst().contains { pointInRing(longitude: longitude, latitude: latitude, ring: $0) }
            }
        }

        func containsEntirely(_ bounds: FogCellGeographicBounds) -> Bool {
            let points = [
                (longitude: bounds.west, latitude: bounds.south),
                (longitude: bounds.west, latitude: bounds.north),
                (longitude: bounds.east, latitude: bounds.south),
                (longitude: bounds.east, latitude: bounds.north),
                (longitude: (bounds.west + bounds.east) / 2, latitude: (bounds.south + bounds.north) / 2)
            ]
            return points.allSatisfy { contains(longitude: $0.longitude, latitude: $0.latitude) }
        }

        func coveredArea(in bounds: FogCellGeographicBounds) -> Double {
            return zip(polygons, polygonBounds).reduce(0) { total, pair in
                let (polygon, polygonBounds) = pair
                guard polygonBounds.intersects(bounds) else { return total }
                guard let outer = polygon.first else { return total }
                let outerArea = projectedClippedRingArea(outer, in: bounds)
                let holeArea = polygon.dropFirst().reduce(0) { $0 + projectedClippedRingArea($1, in: bounds) }
                return total + max(0, outerArea - holeArea)
            }
        }
    }

    private static func bucketCoordinate(_ value: Double, offset: Double, width: Double, count: Int) -> Int {
        min(max(Int(floor((value + offset) / width)), 0), count - 1)
    }

    private static func bucketKey(longitude: Int, latitude: Int) -> Int { latitude * 36 + longitude }
}

private struct ExplorationProjectedPoint {
    var x: Double
    var y: Double
}

private func projectedClippedRingArea(_ ring: [[Double]], in bounds: FogCellGeographicBounds) -> Double {
    guard ring.count >= 3 else { return 0 }
    let centerLongitude = (bounds.west + bounds.east) / 2
    let southY = mercatorY(bounds.south)
    let northY = mercatorY(bounds.north)
    var polygon = ring.compactMap { point -> ExplorationProjectedPoint? in
        guard point.count >= 2, point[0].isFinite, point[1].isFinite else { return nil }
        var longitude = FogRasterV1.normalizedLongitude(point[0])
        while longitude - centerLongitude > 180 { longitude -= 360 }
        while longitude - centerLongitude < -180 { longitude += 360 }
        return ExplorationProjectedPoint(x: longitude, y: mercatorY(point[1]))
    }
    guard polygon.count >= 3 else { return 0 }
    polygon = clip(polygon, edge: { $0.x >= bounds.west }, intersection: { intersection($0, $1, axis: .x, value: bounds.west) })
    polygon = clip(polygon, edge: { $0.x <= bounds.east }, intersection: { intersection($0, $1, axis: .x, value: bounds.east) })
    polygon = clip(polygon, edge: { $0.y >= southY }, intersection: { intersection($0, $1, axis: .y, value: southY) })
    polygon = clip(polygon, edge: { $0.y <= northY }, intersection: { intersection($0, $1, axis: .y, value: northY) })
    guard polygon.count >= 3 else { return 0 }
    var area = 0.0
    for index in polygon.indices {
        let next = polygon[(index + 1) % polygon.count]
        area += polygon[index].x * next.y - next.x * polygon[index].y
    }
    return abs(area) / 2
}

private enum ProjectionAxis { case x, y }

private func clip(
    _ polygon: [ExplorationProjectedPoint],
    edge: (ExplorationProjectedPoint) -> Bool,
    intersection: (ExplorationProjectedPoint, ExplorationProjectedPoint) -> ExplorationProjectedPoint
) -> [ExplorationProjectedPoint] {
    guard let first = polygon.last else { return [] }
    var result = [ExplorationProjectedPoint]()
    var previous = first
    var previousInside = edge(previous)
    for current in polygon {
        let currentInside = edge(current)
        if currentInside != previousInside {
            result.append(intersection(previous, current))
        }
        if currentInside { result.append(current) }
        previous = current
        previousInside = currentInside
    }
    return result
}

private func intersection(
    _ first: ExplorationProjectedPoint,
    _ second: ExplorationProjectedPoint,
    axis: ProjectionAxis,
    value: Double
) -> ExplorationProjectedPoint {
    let denominator = axis == .x ? second.x - first.x : second.y - first.y
    guard abs(denominator) > .ulpOfOne else { return first }
    let fraction = (value - (axis == .x ? first.x : first.y)) / denominator
    return ExplorationProjectedPoint(
        x: first.x + (second.x - first.x) * fraction,
        y: first.y + (second.y - first.y) * fraction
    )
}

private func mercatorY(_ latitude: Double) -> Double {
    let clamped = min(max(latitude, -FogRasterV1.webMercatorMaximumLatitude), FogRasterV1.webMercatorMaximumLatitude)
    return log(tan(.pi / 4 + clamped * .pi / 360))
}

/// Parametric intersection on the locally unwrapped longitude/latitude plane.
private func explorationSegmentIntersection(x0: Double, y0: Double, x1: Double, y1: Double,
                                           ax: Double, ay: Double, bx: Double, by: Double) -> Double? {
    let dx = x1 - x0, dy = y1 - y0, ex = bx - ax, ey = by - ay
    let denominator = dx * ey - dy * ex
    guard abs(denominator) > 1e-14 else { return nil }
    let t = ((ax - x0) * ey - (ay - y0) * ex) / denominator
    let u = ((ax - x0) * dy - (ay - y0) * dx) / denominator
    guard t >= 0, t <= 1, u >= 0, u <= 1 else { return nil }
    return t
}
