import Foundation

enum ExplorationLayer: UInt8, CaseIterable, Codable, Sendable {
    case ground = 0
    case visits = 1
    case flight = 2
    case importedFog = 3
}

struct ExplorationLayerBitmap: Equatable, Sendable {
    let layer: ExplorationLayer
    let bitmap: FogBitmapBlock
}

struct ExplorationShardBlock: Equatable, Sendable {
    let id: FogBlockID
    let layers: [ExplorationLayerBitmap]

    init(id: FogBlockID, layers: [ExplorationLayerBitmap]) {
        self.id = id
        self.layers = layers.sorted { $0.layer.rawValue < $1.layer.rawValue }
    }

    func bitmap(for layer: ExplorationLayer) -> FogBitmapBlock? {
        layers.first { $0.layer == layer }?.bitmap
    }

    /// Whether every cell of `other` is still set here, layer by layer.
    func covers(_ other: Self) -> Bool {
        other.layers.allSatisfy { previous in
            guard let current = bitmap(for: previous.layer) else { return previous.bitmap.isEmpty }
            return current.union(previous.bitmap) == current
        }
    }
}

/// Immutable bitmap collection. File-backed shards retain their mapped canonical
/// bytes and a compact offset index, decoding only the requested 64×64 block.
struct ExplorationShardBlocks: RandomAccessCollection, Equatable, Sendable, ExpressibleByArrayLiteral {
    typealias Index = Int
    typealias Element = ExplorationShardBlock
    struct Location: Sendable { let id: FogBlockID; let offset: Int; let mask: UInt8 }
    private let materialized: [ExplorationShardBlock]?
    private let encoded: Data?
    private let locations: [Location]
    init(_ blocks: [ExplorationShardBlock]) { materialized = blocks; encoded = nil; locations = [] }
    init(arrayLiteral elements: ExplorationShardBlock...) { self.init(elements) }
    init(data: Data, locations: [Location]) { materialized = nil; encoded = data; self.locations = locations }
    var startIndex: Int { 0 }
    var endIndex: Int { materialized?.count ?? locations.count }
    func blockID(at index: Int) -> FogBlockID { materialized?[index].id ?? locations[index].id }
    subscript(index: Int) -> ExplorationShardBlock {
        if let materialized { return materialized[index] }
        let location = locations[index]
        let data = encoded!
        var offset = location.offset
        let layers = ExplorationLayer.allCases.compactMap { layer -> ExplorationLayerBitmap? in
            guard location.mask & (1 << layer.rawValue) != 0 else { return nil }
            defer { offset += FogBitmapBlock.byteCount }
            // Bounds were validated once when reading the immutable shard.
            return ExplorationLayerBitmap(layer: layer, bitmap: try! FogBitmapBlock(data: Data(data[offset..<offset + FogBitmapBlock.byteCount])))
        }
        return ExplorationShardBlock(id: location.id, layers: layers)
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.elementsEqual(rhs) }
}

struct ExplorationShard: Equatable, Sendable {
    static let schemaVersion: UInt16 = 1
    static let rasterVersion = FogRasterVersion.fogRasterV1

    let sourceID: String
    let revision: UInt64
    let logicalStart: Date?
    let logicalEnd: Date?
    let blocks: ExplorationShardBlocks
    fileprivate let originalEncoding: Data?
    fileprivate let backingURL: URL?
    fileprivate let backingIdentity: ExplorationFileIdentity?

    init(
        sourceID: String,
        revision: UInt64,
        logicalStart: Date? = nil,
        logicalEnd: Date? = nil,
        blocks: [ExplorationShardBlock]
    ) {
        self.sourceID = sourceID
        self.revision = revision
        self.logicalStart = logicalStart
        self.logicalEnd = logicalEnd
        self.blocks = ExplorationShardBlocks(blocks.sorted { $0.id < $1.id })
        self.originalEncoding = nil
        backingURL = nil; backingIdentity = nil
    }

    init(sourceID: String, revision: UInt64, logicalStart: Date?, logicalEnd: Date?, blocks: ExplorationShardBlocks, originalEncoding: Data? = nil, backingURL: URL? = nil, backingIdentity: ExplorationFileIdentity? = nil) {
        self.sourceID = sourceID; self.revision = revision
        self.logicalStart = logicalStart; self.logicalEnd = logicalEnd; self.blocks = blocks
        self.originalEncoding = originalEncoding
        self.backingURL = backingURL; self.backingIdentity = backingIdentity
    }

    func block(withID id: FogBlockID) -> ExplorationShardBlock? {
        var lower = 0, upper = blocks.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let candidate = blocks.blockID(at: middle)
            if candidate < id { lower = middle + 1 } else { upper = middle }
        }
        guard lower < blocks.count, blocks.blockID(at: lower) == id else { return nil }
        return blocks[lower]
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sourceID == rhs.sourceID && lhs.revision == rhs.revision && lhs.logicalStart == rhs.logicalStart &&
        lhs.logicalEnd == rhs.logicalEnd && lhs.blocks == rhs.blocks
    }
}

enum ExplorationShardError: Error, Equatable {
    case invalidMagic
    case unsupportedSchema(UInt16)
    case unsupportedRaster(String)
    case truncated
    case invalidUTF8
    case invalidSourceID
    case invalidBlockCoordinate
    case duplicateBlock
    case duplicateLayer
    case invalidChecksum
    case invalidBlockCount
    case invalidLayerMask
    case invalidDate
    case invalidDateRange
}

enum ExplorationShardCodec {
    private static let magic = Data("MVEXPLR1".utf8)
    private static let maximumBlockCount: UInt32 = 1_000_000

    static func encode(_ shard: ExplorationShard) throws -> Data {
        guard !shard.sourceID.isEmpty, shard.sourceID.utf8.count <= UInt16.max else {
            throw ExplorationShardError.invalidSourceID
        }
        try validateDates(start: shard.logicalStart, end: shard.logicalEnd)
        guard shard.blocks.count <= Int(maximumBlockCount) else {
            throw ExplorationShardError.invalidBlockCount
        }

        var data = magic
        appendUInt16(ExplorationShard.schemaVersion, to: &data)
        appendString(FogRasterVersion.fogRasterV1.rawValue, to: &data)
        appendString(shard.sourceID, to: &data)
        appendUInt64(shard.revision, to: &data)
        appendDate(shard.logicalStart, to: &data)
        appendDate(shard.logicalEnd, to: &data)
        appendUInt32(UInt32(shard.blocks.count), to: &data)

        var previousID: FogBlockID?
        for block in shard.blocks {
            guard block.id.x < FogRasterV1.globalCellDimension / FogRasterV1.cellsPerBlock,
                  block.id.y < FogRasterV1.globalCellDimension / FogRasterV1.cellsPerBlock else {
                throw ExplorationShardError.invalidBlockCoordinate
            }
            if previousID == block.id { throw ExplorationShardError.duplicateBlock }
            previousID = block.id
            appendUInt32(block.id.x, to: &data)
            appendUInt32(block.id.y, to: &data)

            var layerMask: UInt8 = 0
            var seenLayers = Set<ExplorationLayer>()
            for layer in block.layers {
                if !seenLayers.insert(layer.layer).inserted { throw ExplorationShardError.duplicateLayer }
                layerMask |= 1 << layer.layer.rawValue
            }
            data.append(layerMask)
            for layer in ExplorationLayer.allCases where layerMask & (1 << layer.rawValue) != 0 {
                guard let bitmap = block.bitmap(for: layer) else { throw ExplorationShardError.duplicateLayer }
                data.append(contentsOf: bitmap.bytes)
            }
        }
        appendUInt32(crc32(data), to: &data)
        return data
    }

    static func decode(_ data: Data) throws -> ExplorationShard {
        try decode(data, backingURL: nil, backingIdentity: nil)
    }

    private static func decode(_ data: Data, backingURL: URL?, backingIdentity: ExplorationFileIdentity?) throws -> ExplorationShard {
        guard data.count >= magic.count + 2 + 4 else { throw ExplorationShardError.truncated }
        let payload = data
        let expectedChecksum = readUInt32(from: data, at: data.count - 4)
        guard crc32(data.prefix(data.count - 4)) == expectedChecksum else { throw ExplorationShardError.invalidChecksum }

        var reader = DataReader(data: payload)
        guard try reader.readData(count: magic.count) == magic else { throw ExplorationShardError.invalidMagic }
        let schema = try reader.readUInt16()
        guard schema == ExplorationShard.schemaVersion else { throw ExplorationShardError.unsupportedSchema(schema) }
        let raster = try reader.readString()
        guard raster == FogRasterVersion.fogRasterV1.rawValue else { throw ExplorationShardError.unsupportedRaster(raster) }
        let sourceID = try reader.readString()
        guard !sourceID.isEmpty else { throw ExplorationShardError.invalidSourceID }
        let revision = try reader.readUInt64()
        let logicalStart = try reader.readDate()
        let logicalEnd = try reader.readDate()
        try validateDates(start: logicalStart, end: logicalEnd)
        let blockCount = try reader.readUInt32()
        guard blockCount <= maximumBlockCount else { throw ExplorationShardError.invalidBlockCount }

        var locations: [ExplorationShardBlocks.Location] = []
        locations.reserveCapacity(Int(blockCount))
        var previousID: FogBlockID?
        for _ in 0..<blockCount {
            let id = FogBlockID(x: try reader.readUInt32(), y: try reader.readUInt32())
            guard id.x < FogRasterV1.globalCellDimension / FogRasterV1.cellsPerBlock,
                  id.y < FogRasterV1.globalCellDimension / FogRasterV1.cellsPerBlock else {
                throw ExplorationShardError.invalidBlockCoordinate
            }
            if let previousID, id <= previousID { throw ExplorationShardError.duplicateBlock }
            previousID = id
            let layerMask = try reader.readByte()
            guard layerMask & ~UInt8((1 << ExplorationLayer.allCases.count) - 1) == 0 else {
                throw ExplorationShardError.invalidLayerMask
            }
            let bytes = layerMask.nonzeroBitCount * FogBitmapBlock.byteCount
            guard reader.offset <= data.count - 4 - bytes else { throw ExplorationShardError.truncated }
            locations.append(.init(id: id, offset: reader.offset, mask: layerMask))
            reader.offset += bytes
        }
        guard reader.offset == data.count - 4 else { throw ExplorationShardError.truncated }
        return ExplorationShard(sourceID: sourceID, revision: revision, logicalStart: logicalStart, logicalEnd: logicalEnd,
                                blocks: ExplorationShardBlocks(data: data, locations: locations), originalEncoding: data,
                                backingURL: backingURL, backingIdentity: backingIdentity)
    }

    static func read(from url: URL) throws -> ExplorationShard {
        let snapshot = try ExplorationFileStorage.readMappedSnapshot(from: url)
        return try decode(snapshot.data, backingURL: url, backingIdentity: snapshot.identity)
    }

    /// Writes canonical bytes with constant bitmap scratch space. The temporary
    /// file is private until the complete checksum has been durably written.
    static func write(_ shard: ExplorationShard, to destination: URL) throws {
        if let source = shard.backingURL, let identity = shard.backingIdentity {
            let manager = FileManager.default
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temporary = destination.deletingLastPathComponent().appendingPathComponent(".snapshot-\(UUID().uuidString)")
            defer { try? manager.removeItem(at: temporary) }
            if (try? manager.linkItem(at: source, to: temporary)) != nil,
               (try? ExplorationFileIdentity.read(from: temporary)) == identity {
                // The link is checked after creation, so a replaced source path
                // can never publish a different revision than the mapped value.
                if manager.fileExists(atPath: destination.path) { _ = try manager.replaceItemAt(destination, withItemAt: temporary) }
                else { try manager.moveItem(at: temporary, to: destination) }
                try ExplorationFileStorage.applyProtection(to: destination)
                return
            }
        }
        if let data = shard.originalEncoding {
            // Filesystems that cannot hard-link still copy the immutable mapped
            // bytes in bounded buffers, never decode and rebuild all bitmaps.
            let manager = FileManager.default
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temporary = destination.deletingLastPathComponent().appendingPathComponent(".snapshot-copy-\(UUID().uuidString)")
            manager.createFile(atPath: temporary.path, contents: nil)
            defer { try? manager.removeItem(at: temporary) }
            try ExplorationFileStorage.applyProtection(to: temporary)
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            for offset in stride(from: 0, to: data.count, by: 262_144) {
                try Task.checkCancellation()
                try handle.write(contentsOf: data[offset..<min(offset + 262_144, data.count)])
            }
            try handle.synchronize(); try handle.close()
            if manager.fileExists(atPath: destination.path) { _ = try manager.replaceItemAt(destination, withItemAt: temporary) }
            else { try manager.moveItem(at: temporary, to: destination) }
            try ExplorationFileStorage.applyProtection(to: destination)
            return
        }
        var iterator = shard.blocks.makeIterator()
        try write(sourceID: shard.sourceID, revision: shard.revision,
                  logicalStart: shard.logicalStart, logicalEnd: shard.logicalEnd,
                  blockCount: shard.blocks.count, next: { iterator.next()! }, to: destination)
    }

    static func write(sourceID: String, revision: UInt64, logicalStart: Date?, logicalEnd: Date?,
                      blockCount: Int, next: () throws -> ExplorationShardBlock, to destination: URL) throws {
        let header = try header(sourceID: sourceID, revision: revision, logicalStart: logicalStart,
                                logicalEnd: logicalEnd, blockCount: blockCount)
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".shard-\(UUID().uuidString)")
        manager.createFile(atPath: temporary.path, contents: nil)
        defer { try? manager.removeItem(at: temporary) }
        try ExplorationFileStorage.applyProtection(to: temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        var checksum = ExplorationShardChecksum()
        func emit(_ bytes: Data) throws { try handle.write(contentsOf: bytes); checksum.update(bytes) }
        try emit(header)
        var previous: FogBlockID?
        for _ in 0..<blockCount {
            let block = try next()
            if let previous, block.id <= previous { throw ExplorationShardError.duplicateBlock }
            previous = block.id
            let bytes = try blockBytes(block)
            try emit(bytes)
        }
        try handle.write(contentsOf: checksumTrailer(checksum)); try handle.synchronize(); try handle.close()
        if manager.fileExists(atPath: destination.path) { _ = try manager.replaceItemAt(destination, withItemAt: temporary) }
        else { try manager.moveItem(at: temporary, to: destination) }
        try ExplorationFileStorage.applyProtection(to: destination)
    }

    static func header(sourceID: String, revision: UInt64, logicalStart: Date?, logicalEnd: Date?, blockCount: Int) throws -> Data {
        guard !sourceID.isEmpty, sourceID.utf8.count <= UInt16.max else { throw ExplorationShardError.invalidSourceID }
        try validateDates(start: logicalStart, end: logicalEnd)
        guard blockCount >= 0, blockCount <= Int(maximumBlockCount) else { throw ExplorationShardError.invalidBlockCount }
        var data = magic
        appendUInt16(ExplorationShard.schemaVersion, to: &data)
        appendString(FogRasterVersion.fogRasterV1.rawValue, to: &data)
        appendString(sourceID, to: &data); appendUInt64(revision, to: &data)
        appendDate(logicalStart, to: &data); appendDate(logicalEnd, to: &data)
        appendUInt32(UInt32(blockCount), to: &data)
        return data
    }

    static func blockBytes(_ block: ExplorationShardBlock) throws -> Data {
        guard block.id.x < FogRasterV1.globalCellDimension / FogRasterV1.cellsPerBlock,
              block.id.y < FogRasterV1.globalCellDimension / FogRasterV1.cellsPerBlock else { throw ExplorationShardError.invalidBlockCoordinate }
        var data = Data(); appendUInt32(block.id.x, to: &data); appendUInt32(block.id.y, to: &data)
        var mask: UInt8 = 0
        for layer in block.layers {
            guard mask & (1 << layer.layer.rawValue) == 0 else { throw ExplorationShardError.duplicateLayer }
            mask |= 1 << layer.layer.rawValue
        }
        data.append(mask)
        for layer in block.layers { data.append(contentsOf: layer.bitmap.bytes) }
        return data
    }

    static func checksumTrailer(_ checksum: ExplorationShardChecksum) -> Data {
        var data = Data(); appendUInt32(checksum.value, to: &data); return data
    }

    private static func appendString(_ value: String, to data: inout Data) {
        let stringData = Data(value.utf8)
        appendUInt16(UInt16(stringData.count), to: &data)
        data.append(stringData)
    }

    private static func appendDate(_ value: Date?, to data: inout Data) {
        data.append(value == nil ? 0 : 1)
        appendUInt64(value.map { $0.timeIntervalSince1970.bitPattern } ?? 0, to: &data)
    }

    private static func validateDates(start: Date?, end: Date?) throws {
        for date in [start, end].compactMap({ $0 }) where !date.timeIntervalSince1970.isFinite {
            throw ExplorationShardError.invalidDate
        }
        if let start, let end, start > end {
            throw ExplorationShardError.invalidDateRange
        }
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xff)); data.append(UInt8(value >> 8))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xff)); data.append(UInt8((value >> 8) & 0xff)); data.append(UInt8((value >> 16) & 0xff)); data.append(UInt8(value >> 24))
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        for shift in stride(from: 0, through: 56, by: 8) { data.append(UInt8((value >> UInt64(shift)) & 0xff)) }
    }

    private static func readUInt32(from data: Data, at offset: Int) -> UInt32 {
        let bytes = Array(data[offset..<offset + 4])
        return UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
    }
}

private struct DataReader {
    let data: Data
    var offset = 0

    var isAtEnd: Bool { offset == data.count }

    mutating func readByte() throws -> UInt8 {
        guard offset < data.count else { throw ExplorationShardError.truncated }
        defer { offset += 1 }
        return data[offset]
    }

    mutating func readData(count: Int) throws -> Data {
        guard count >= 0, offset <= data.count - count else { throw ExplorationShardError.truncated }
        defer { offset += count }
        return Data(data[offset..<offset + count])
    }

    mutating func readUInt16() throws -> UInt16 {
        let bytes = try readData(count: 2)
        return UInt16(bytes[bytes.startIndex]) | UInt16(bytes[bytes.index(bytes.startIndex, offsetBy: 1)]) << 8
    }

    mutating func readUInt32() throws -> UInt32 {
        let bytes = try readData(count: 4)
        return UInt32(bytes[bytes.startIndex])
            | UInt32(bytes[bytes.index(bytes.startIndex, offsetBy: 1)]) << 8
            | UInt32(bytes[bytes.index(bytes.startIndex, offsetBy: 2)]) << 16
            | UInt32(bytes[bytes.index(bytes.startIndex, offsetBy: 3)]) << 24
    }

    mutating func readUInt64() throws -> UInt64 {
        let bytes = try readData(count: 8)
        return bytes.enumerated().reduce(UInt64(0)) { partial, item in
            partial | UInt64(item.element) << UInt64(item.offset * 8)
        }
    }

    mutating func readString() throws -> String {
        let length = Int(try readUInt16())
        guard let string = String(data: try readData(count: length), encoding: .utf8) else {
            throw ExplorationShardError.invalidUTF8
        }
        return string
    }

    mutating func readDate() throws -> Date? {
        let hasValue = try readByte()
        let bits = try readUInt64()
        guard hasValue == 0 || hasValue == 1 else { throw ExplorationShardError.invalidDate }
        guard hasValue == 1 else { return nil }
        let date = Date(timeIntervalSince1970: Double(bitPattern: bits))
        guard date.timeIntervalSince1970.isFinite else { throw ExplorationShardError.invalidDate }
        return date
    }
}

struct ExplorationShardChecksum: Codable, Sendable {
    private static let table: [UInt32] = (0..<256).map { value in
        var crc = UInt32(value)
        for _ in 0..<8 { crc = (crc >> 1) ^ ((crc & 1) == 0 ? 0 : 0xedb88320) }
        return crc
    }
    private var crc: UInt32 = 0xffffffff
    mutating func update(_ data: Data) {
        for byte in data { crc = (crc >> 8) ^ Self.table[Int((crc ^ UInt32(byte)) & 0xff)] }
    }
    var value: UInt32 { ~crc }
}
private func crc32(_ data: Data) -> UInt32 {
    var checksum = ExplorationShardChecksum(); checksum.update(data); return checksum.value
}

private func lexicographicallyPrecedes(_ lhs: Data, _ rhs: Data) -> Bool {
    for (left, right) in zip(lhs, rhs) where left != right {
        return left < right
    }
    return lhs.count < rhs.count
}

actor ExplorationShardFileStore {
    private struct ManifestMutation: Codable {
        let sourceID: String
    }
    let rootURL: URL
    private let fileManager: FileManager
    /// The block index is large and read once per rebuilt block. Keyed by file
    /// identity so an atomic rewrite by another store instance is picked up.
    private var cachedManifest: (identity: ExplorationFileIdentity, value: [String: [String]])?

    init(rootURL: URL, fileManager: FileManager = .default) {
        self.rootURL = rootURL
        self.fileManager = fileManager
    }

    func read(sourceID: String) throws -> ExplorationShard? {
        let url = try url(for: sourceID)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return try ExplorationShardCodec.read(from: url)
    }

    func allShards() throws -> [ExplorationShard] {
        let directory = rootURL.appendingPathComponent("v1/sources", isDirectory: true)
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        let urls = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "exploration" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return try urls.map { try ExplorationShardCodec.read(from: $0) }
    }

    func sourceIDs(containing blockID: FogBlockID) throws -> [String] {
        try indexedSources()[Self.blockKey(blockID), default: []].sorted()
    }

    func sourceIDs(containing blockIDs: some Sequence<FogBlockID>) throws -> [FogBlockID: [String]] {
        let index = try indexedSources()
        return Dictionary(uniqueKeysWithValues: Set(blockIDs).map { ($0, index[Self.blockKey($0), default: []]) })
    }

    private func indexedSources() throws -> [String: [String]] {
        try recoverManifestMutationIfNeeded()
        if let manifest = storedManifest() { return manifest }
        // One-time bounded recovery path for installs predating the manifest.
        let shards = try allShards()
        var manifest = [String: Set<String>]()
        for shard in shards {
            for block in shard.blocks { manifest[Self.blockKey(block.id), default: []].insert(shard.sourceID) }
        }
        try saveManifest(manifest)
        return manifest.mapValues { $0.sorted() }
    }

    func write(_ shard: ExplorationShard, failBeforeReplacement: Bool = false, deadline: ContinuousClock.Instant? = nil) throws {
        try check(deadline)
        let old = try read(sourceID: shard.sourceID)
        let destination = try url(for: shard.sourceID)
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: temporary) }
        try ExplorationShardCodec.write(shard, to: temporary)
        if failBeforeReplacement {
            throw CocoaError(.fileWriteUnknown)
        }
        try saveManifestMutation(sourceID: shard.sourceID)
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: destination)
        }
        try ExplorationFileStorage.applyProtection(to: destination)
        try updateManifest(old: old, new: shard, deadline: deadline)
        try clearManifestMutation()
    }

    /// Publishes many sources with a single index update. An interrupted call leaves
    /// the index marker behind, so the next reader repairs the index from the sources.
    func write(_ shards: [ExplorationShard]) throws {
        guard let first = shards.first else { return }
        var manifest = try indexedSources().mapValues(Set.init)
        try saveManifestMutation(sourceID: first.sourceID)
        for shard in shards {
            if let old = try read(sourceID: shard.sourceID) {
                for block in old.blocks { manifest[Self.blockKey(block.id)]?.remove(shard.sourceID) }
            }
            try ExplorationFileStorage.writeAtomically(ExplorationShardCodec.encode(shard), to: url(for: shard.sourceID))
            for block in shard.blocks { manifest[Self.blockKey(block.id), default: []].insert(shard.sourceID) }
        }
        try saveManifest(manifest.filter { !$0.value.isEmpty })
        try clearManifestMutation()
    }

    /// Applies a shard received from another producer without allowing an old
    /// revision to resurrect deleted cells. Equal revisions use the encoded
    /// bytes as a deterministic tie-break so two devices converge even when a
    /// transport delivers conflicting content for the same generation.
    @discardableResult
    func writeIfPreferred(_ shard: ExplorationShard, deadline: ContinuousClock.Instant? = nil) throws -> Bool {
        try check(deadline)
        if let existing = try read(sourceID: shard.sourceID) {
            if existing.revision > shard.revision { return false }
            if existing.revision == shard.revision {
                let incoming = try shard.originalEncoding ?? ExplorationShardCodec.encode(shard)
                let current = try existing.originalEncoding ?? ExplorationShardCodec.encode(existing)
                if !lexicographicallyPrecedes(incoming, current) { return false }
            }
        }
        try write(shard, deadline: deadline)
        return true
    }

    @discardableResult
    func remove(sourceID: String) throws -> ExplorationShard? {
        let existing = try read(sourceID: sourceID)
        if let existing {
            try saveManifestMutation(sourceID: sourceID)
            try fileManager.removeItem(at: try url(for: sourceID))
            try updateManifest(old: existing, new: nil)
            try clearManifestMutation()
        }
        return existing
    }

    private static func blockKey(_ id: FogBlockID) -> String { "\(id.x)-\(id.y)" }

    private func updateManifest(old: ExplorationShard?, new: ExplorationShard?, deadline: ContinuousClock.Instant? = nil) throws {
        try check(deadline)
        var manifest: [String: Set<String>] = [:]
        if let decoded = storedManifest() {
            manifest = decoded.mapValues(Set.init)
        } else {
            for shard in try allShards() {
                for block in shard.blocks { manifest[Self.blockKey(block.id), default: []].insert(shard.sourceID) }
            }
        }
        if let old {
            for block in old.blocks {
                try check(deadline)
                manifest[Self.blockKey(block.id)]?.remove(old.sourceID)
            }
        }
        if let new {
            for block in new.blocks {
                try check(deadline)
                manifest[Self.blockKey(block.id), default: []].insert(new.sourceID)
            }
        }
        manifest = manifest.filter { !$0.value.isEmpty }
        try saveManifest(manifest, deadline: deadline)
    }

    private func saveManifest(_ manifest: [String: Set<String>], deadline: ContinuousClock.Instant? = nil) throws {
        try check(deadline)
        let normalized = manifest.mapValues { $0.sorted() }
        let data = try JSONEncoder().encode(normalized)
        try check(deadline)
        try ExplorationFileStorage.writeAtomically(data, to: manifestURL)
        cachedManifest = (try? ExplorationFileIdentity.read(from: manifestURL)).map { ($0, normalized) }
    }

    private var manifestURL: URL { rootURL.appendingPathComponent("v1/source-index.json") }

    private func storedManifest() -> [String: [String]]? {
        guard fileManager.fileExists(atPath: manifestURL.path),
              let identity = try? ExplorationFileIdentity.read(from: manifestURL) else { return nil }
        if let cachedManifest, cachedManifest.identity == identity { return cachedManifest.value }
        guard let value = try? JSONDecoder().decode([String: [String]].self,
                                                    from: ExplorationFileStorage.readData(from: manifestURL)) else { return nil }
        cachedManifest = (identity, value)
        return value
    }

    private func saveManifestMutation(sourceID: String) throws {
        let data = try JSONEncoder().encode(ManifestMutation(sourceID: sourceID))
        try ExplorationFileStorage.writeAtomically(data, to: rootURL.appendingPathComponent("v1/source-index.pending"))
    }

    private func clearManifestMutation() throws {
        let url = rootURL.appendingPathComponent("v1/source-index.pending")
        if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
    }

    private func recoverManifestMutationIfNeeded() throws {
        let pendingURL = rootURL.appendingPathComponent("v1/source-index.pending")
        guard fileManager.fileExists(atPath: pendingURL.path) else { return }
        // A crash between the source replacement and manifest commit is rare;
        // repair the index from durable source files once, then resume indexed reads.
        var manifest = [String: Set<String>]()
        for shard in try allShards() {
            for block in shard.blocks { manifest[Self.blockKey(block.id), default: []].insert(shard.sourceID) }
        }
        try saveManifest(manifest)
        try clearManifestMutation()
    }

    private func url(for sourceID: String) throws -> URL {
        guard !sourceID.isEmpty else { throw ExplorationShardError.invalidSourceID }
        let encoded = Data(sourceID.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return rootURL.appendingPathComponent("v1/sources", isDirectory: true).appendingPathComponent(encoded).appendingPathExtension("exploration")
    }

    private func check(_ deadline: ContinuousClock.Instant?) throws {
        try Task.checkCancellation()
        if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
    }
}
