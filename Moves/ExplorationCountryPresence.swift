import CoreLocation
import Foundation

/// Compact source facts accumulated beside the raster cursor. They contain no
/// raw coordinates and survive a yield without a second history traversal.
struct ExplorationCountrySourceFacts: Codable, Equatable, Sendable {
    var datasetVersion: Int?
    var moveCounts: [String: Int] = [:]
    var visitCounts: [String: Int] = [:]
    var distanceMeters: [String: Double] = [:]
    var moveDurations: [String: TimeInterval] = [:]
    var statuses: [String: ExplorationTravelStatus] = [:]
    var provenance: [String: Set<ExplorationTravelProvenance>] = [:]
    var firstPresence: [String: Date] = [:]
    var lastPresence: [String: Date] = [:]
    private var activeMove: Move?

    private struct Move: Codable, Equatable, Sendable {
        let id: UUID
        let start: Date
        let end: Date
        let distance: Double
        let provenance: ExplorationTravelProvenance
        let isFlight: Bool
        var geometryLength = 0.0
        var countryLengths: [String: Double] = [:]
        var countries = Set<String>()
    }

    init() {}

    mutating func beginMove(id: UUID, start: Date, end: Date, distance: Double,
                            provenance: ExplorationTravelProvenance, isFlight: Bool) {
        activeMove = Move(id: id, start: start, end: end, distance: distance,
                          provenance: provenance, isFlight: isFlight)
    }

    mutating func addPoint(_ coordinate: CLLocationCoordinate2D, resolver: ExplorationCountryResolver) {
        datasetVersion = resolver.datasetVersion
        guard activeMove?.isFlight == false,
              let country = resolver.country(at: coordinate) else { return }
        activeMove?.countries.insert(country.id)
    }

    mutating func addSegment(from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D,
                             resolver: ExplorationCountryResolver) {
        datasetVersion = resolver.datasetVersion
        guard var move = activeMove, !move.isFlight,
              CLLocationCoordinate2DIsValid(start), CLLocationCoordinate2DIsValid(end) else { return }
        let length = CLLocation(latitude: start.latitude, longitude: start.longitude)
            .distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))
        move.geometryLength += length
        for (country, fraction) in resolver.countryFractions(from: start, to: end) {
            move.countryLengths[country, default: 0] += length * fraction
            move.countries.insert(country)
        }
        activeMove = move
    }

    mutating func finishMove() {
        defer { activeMove = nil }
        guard let move = activeMove, !move.isFlight else { return }
        for country in move.countries {
            moveCounts[country, default: 0] += 1
            let fraction = move.geometryLength > 0 ? move.countryLengths[country, default: 0] / move.geometryLength : 0
            // Apportion only the observed geometry share. Ocean/unresolved
            // spans are not reassigned to the nearest known country.
            if move.distance.isFinite, move.distance >= 0 {
                distanceMeters[country, default: 0] += move.distance * fraction
            }
            moveDurations[country, default: 0] += max(0, move.end.timeIntervalSince(move.start)) * fraction
            add(country: country, start: move.start, end: move.end, status: .transit, source: move.provenance)
        }
    }

    mutating func addVisit(coordinate: CLLocationCoordinate2D, arrival: Date, departure: Date?,
                           provenance: ExplorationTravelProvenance, resolver: ExplorationCountryResolver) {
        datasetVersion = resolver.datasetVersion
        guard let country = resolver.country(at: coordinate) else { return }
        visitCounts[country.id, default: 0] += 1
        let end = departure.flatMap { $0 == .distantFuture ? nil : $0 } ?? arrival
        let meaningful = end.timeIntervalSince(arrival) >= 5 * 60
        add(country: country.id, start: arrival, end: max(arrival, end),
            status: meaningful ? .visited : .transit, source: provenance)
    }

    private mutating func add(country: String, start: Date, end: Date,
                              status: ExplorationTravelStatus, source: ExplorationTravelProvenance) {
        if status.rank > statuses[country, default: .notVisited].rank { statuses[country] = status }
        provenance[country, default: []].insert(source)
        firstPresence[country] = min(firstPresence[country] ?? start, start)
        lastPresence[country] = max(lastPresence[country] ?? end, end)
    }
}

/// Compact prepared country presence for day-level navigation. It is derived
/// from dated source shards and never replaces the canonical block cache.
struct ExplorationCountryPresenceEntry: Codable, Equatable, Sendable, Identifiable {
    let dayKey: String
    let date: Date
    let countryCellCounts: [String: Int]
    /// Normal preparation supplies source facts beside the canonical bitmap.
    /// Legacy shard-only entries keep unknown source totals empty and expose
    /// partial readiness until the bounded source reconciliation rebuilds them.
    let countryMoveCounts: [String: Int]
    let countryVisitCounts: [String: Int]
    let countryDistanceMeters: [String: Double]
    let countryMoveDurations: [String: TimeInterval]
    let countryStatuses: [String: ExplorationTravelStatus]
    let countryProvenance: [String: [ExplorationTravelProvenance]]
    let countryFirstPresence: [String: Date]
    let countryLastPresence: [String: Date]
    let sourceRevision: UInt64?
    let geographyVersion: Int?
    let hasSourceFacts: Bool

    var id: String { dayKey }
    var countryIDs: [String] {
        Set(countryCellCounts.keys).union(countryMoveCounts.keys).union(countryVisitCounts.keys)
            .union(countryStatuses.keys).sorted()
    }

    init(
        dayKey: String,
        date: Date,
        countryCellCounts: [String: Int],
        countryMoveCounts: [String: Int] = [:],
        countryVisitCounts: [String: Int] = [:],
        countryDistanceMeters: [String: Double] = [:],
        countryMoveDurations: [String: TimeInterval] = [:],
        countryStatuses: [String: ExplorationTravelStatus] = [:],
        countryProvenance: [String: [ExplorationTravelProvenance]] = [:],
        countryFirstPresence: [String: Date] = [:],
        countryLastPresence: [String: Date] = [:],
        sourceRevision: UInt64? = nil,
        geographyVersion: Int? = nil,
        hasSourceFacts: Bool = false
    ) {
        self.dayKey = dayKey
        self.date = date
        self.countryCellCounts = countryCellCounts
        self.countryMoveCounts = countryMoveCounts
        self.countryVisitCounts = countryVisitCounts
        self.countryDistanceMeters = countryDistanceMeters
        self.countryMoveDurations = countryMoveDurations
        self.countryStatuses = countryStatuses
        self.countryProvenance = countryProvenance
        self.countryFirstPresence = countryFirstPresence
        self.countryLastPresence = countryLastPresence
        self.sourceRevision = sourceRevision
        self.geographyVersion = geographyVersion
        self.hasSourceFacts = hasSourceFacts
    }

    private enum CodingKeys: String, CodingKey {
        case dayKey, date, countryCellCounts
        case countryMoveCounts, countryVisitCounts, countryDistanceMeters
        case countryMoveDurations, countryStatuses, countryProvenance
        case countryFirstPresence, countryLastPresence
        case sourceRevision, geographyVersion, hasSourceFacts
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            dayKey: try container.decode(String.self, forKey: .dayKey),
            date: try container.decode(Date.self, forKey: .date),
            countryCellCounts: try container.decode([String: Int].self, forKey: .countryCellCounts),
            countryMoveCounts: try container.decodeIfPresent([String: Int].self, forKey: .countryMoveCounts) ?? [:],
            countryVisitCounts: try container.decodeIfPresent([String: Int].self, forKey: .countryVisitCounts) ?? [:],
            countryDistanceMeters: try container.decodeIfPresent([String: Double].self, forKey: .countryDistanceMeters) ?? [:],
            countryMoveDurations: try container.decodeIfPresent([String: TimeInterval].self, forKey: .countryMoveDurations) ?? [:],
            countryStatuses: try container.decodeIfPresent([String: ExplorationTravelStatus].self, forKey: .countryStatuses) ?? [:],
            countryProvenance: try container.decodeIfPresent([String: [ExplorationTravelProvenance]].self, forKey: .countryProvenance) ?? [:],
            countryFirstPresence: try container.decodeIfPresent([String: Date].self, forKey: .countryFirstPresence) ?? [:],
            countryLastPresence: try container.decodeIfPresent([String: Date].self, forKey: .countryLastPresence) ?? [:],
            sourceRevision: try container.decodeIfPresent(UInt64.self, forKey: .sourceRevision),
            geographyVersion: try container.decodeIfPresent(Int.self, forKey: .geographyVersion),
            hasSourceFacts: try container.decodeIfPresent(Bool.self, forKey: .hasSourceFacts) ?? false
        )
    }
}

struct ExplorationCountryHistorySummary: Codable, Equatable, Sendable, Identifiable {
    let countryID: String
    let matchingDayCount: Int
    let cellCount: Int
    let moveCount: Int
    let visitCount: Int
    let distanceMeters: Double
    let moveDuration: TimeInterval
    let firstPresence: Date?
    let lastPresence: Date?
    let statuses: [ExplorationTravelStatus]
    let provenance: [ExplorationTravelProvenance]
    let hasCompleteSourceFacts: Bool
    let geographyVersion: Int?

    var id: String { countryID }
}

struct ExplorationCountryPresenceIndex: Codable, Equatable, Sendable {
    static let schemaVersion = 1
    let schemaVersion: Int
    let rasterVersion: FogRasterVersion
    let generatedAt: Date
    let includeFlight: Bool
    let entries: [ExplorationCountryPresenceEntry]
}

actor ExplorationCountryPresenceIndexStore {
    private let rootURL: URL
    private let url: URL

    init(rootURL: URL = ExplorationStorageLocations.rootURL) {
        self.rootURL = rootURL
        url = rootURL.appendingPathComponent("v1/derived/country-presence.json")
    }

    func load() throws -> ExplorationCountryPresenceIndex? {
        let dayDirectory = url.deletingLastPathComponent().appendingPathComponent("country-presence-days", isDirectory: true)
        if FileManager.default.fileExists(atPath: dayDirectory.path) {
            let files = try FileManager.default.contentsOfDirectory(at: dayDirectory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            let entries = try files.map { try JSONDecoder().decode(ExplorationCountryPresenceEntry.self, from: ExplorationFileStorage.readData(from: $0)) }
            return ExplorationCountryPresenceIndex(schemaVersion: ExplorationCountryPresenceIndex.schemaVersion, rasterVersion: .fogRasterV1, generatedAt: .now, includeFlight: false, entries: entries)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(ExplorationCountryPresenceIndex.self, from: ExplorationFileStorage.readData(from: url))
    }

    func save(_ index: ExplorationCountryPresenceIndex) throws {
        let directory = url.deletingLastPathComponent().appendingPathComponent("country-presence-days", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let desired = Set(index.entries.map(\.dayKey))
        let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in existing where file.pathExtension == "json" && !desired.contains(file.deletingPathExtension().lastPathComponent) {
            try FileManager.default.removeItem(at: file)
        }
        for entry in index.entries { try write(entry, to: directory) }
        for derived in [countriesDirectory, summariesDirectory] where FileManager.default.fileExists(atPath: derived.path) {
            try FileManager.default.removeItem(at: derived)
        }
        for entry in index.entries { try replaceEntry(entry) }
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func remove() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        for directory in [daysDirectory, countriesDirectory, summariesDirectory,
                          url.deletingLastPathComponent().appendingPathComponent("country-source-facts")] {
            if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
        }
        if FileManager.default.fileExists(atPath: pendingURL.path) { try FileManager.default.removeItem(at: pendingURL) }
    }

    /// Reads one compact aggregate per country, independent of raw history and
    /// the number of prepared day files. A legacy index is upgraded by the worker.
    func countrySummaries() throws -> [ExplorationCountryHistorySummary] {
        try recoverPendingIndexUpdate()
        let directory = summariesDirectory
        let files = FileManager.default.fileExists(atPath: directory.path)
            ? try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) : []
        let currentVersion = try? ExplorationCountryResolver.bundled().datasetVersion
        var summaries = try Dictionary(uniqueKeysWithValues: files.filter { $0.pathExtension == "json" }.map {
            let value = try JSONDecoder().decode(ExplorationCountryHistorySummary.self, from: ExplorationFileStorage.readData(from: $0))
            let current = value.geographyVersion != nil && value.geographyVersion == currentVersion
            let summary = ExplorationCountryHistorySummary(
                countryID: value.countryID, matchingDayCount: value.matchingDayCount, cellCount: value.cellCount,
                moveCount: value.moveCount, visitCount: value.visitCount, distanceMeters: value.distanceMeters,
                moveDuration: value.moveDuration, firstPresence: value.firstPresence, lastPresence: value.lastPresence,
                statuses: value.statuses, provenance: value.provenance,
                hasCompleteSourceFacts: value.hasCompleteSourceFacts && current, geographyVersion: value.geographyVersion)
            return (summary.countryID, summary)
        })
        for (countryID, records) in Dictionary(grouping: try manualEvidence(), by: \.countryID) {
            let old = summaries[countryID]
            let dates = records.compactMap(\.date)
            let manualDays = Set(dates.map(Self.dayKey(for:)))
            let additionalDays = try manualDays.filter { day in
                !(try sourceEntry(dayKey: day)?.countryIDs.contains(countryID) ?? false)
            }.count
            summaries[countryID] = ExplorationCountryHistorySummary(
                countryID: countryID, matchingDayCount: (old?.matchingDayCount ?? 0) + additionalDays,
                cellCount: old?.cellCount ?? 0, moveCount: old?.moveCount ?? 0,
                visitCount: old?.visitCount ?? 0, distanceMeters: old?.distanceMeters ?? 0,
                moveDuration: old?.moveDuration ?? 0,
                firstPresence: (dates + [old?.firstPresence].compactMap { $0 }).min(),
                lastPresence: (dates + [old?.lastPresence].compactMap { $0 }).max(),
                statuses: Set((old?.statuses ?? []) + records.map(\.status)).sorted { $0.rank < $1.rank },
                provenance: Set((old?.provenance ?? []) + records.map(\.provenance)).sorted { $0.rawValue < $1.rawValue },
                hasCompleteSourceFacts: old?.hasCompleteSourceFacts ?? true,
                geographyVersion: old?.geographyVersion ?? currentVersion)
        }
        return summaries.values.sorted { $0.countryID < $1.countryID }
    }

    /// The reverse index reads only this country's compact day dictionary.
    func dayKeys(for countryID: String) throws -> [String] {
        try recoverPendingIndexUpdate()
        let entries = try countryDocument(countryID).entries
        let manualDays = try manualEvidence().filter { $0.countryID == countryID }.compactMap { $0.date.map(Self.dayKey(for:)) }
        return Set(entries.keys).union(manualDays).sorted()
    }

    func presence(for countryID: String, dayKey: String) throws -> ExplorationCountryPresenceEntry? {
        try recoverPendingIndexUpdate()
        let entry = try sourceEntry(dayKey: dayKey)
        let records = try manualEvidence().filter {
            $0.countryID == countryID && $0.date.map(Self.dayKey(for:)) == dayKey
        }
        guard !records.isEmpty else { return entry?.countryIDs.contains(countryID) == true ? entry : nil }
        let dates = records.compactMap(\.date)
        var statuses = entry?.countryStatuses ?? [:]
        if let status = records.map(\.status).max(by: { $0.rank < $1.rank }),
           statuses[countryID] == nil || status.rank > statuses[countryID, default: .notVisited].rank { statuses[countryID] = status }
        var provenance = entry?.countryProvenance ?? [:]
        provenance[countryID] = Set(provenance[countryID, default: []] + records.map(\.provenance)).sorted { $0.rawValue < $1.rawValue }
        var first = entry?.countryFirstPresence ?? [:], last = entry?.countryLastPresence ?? [:]
        first[countryID] = (dates + [first[countryID]].compactMap { $0 }).min()
        last[countryID] = (dates + [last[countryID]].compactMap { $0 }).max()
        return ExplorationCountryPresenceEntry(dayKey: dayKey, date: entry?.date ?? dates.min()!,
            countryCellCounts: entry?.countryCellCounts ?? [:], countryMoveCounts: entry?.countryMoveCounts ?? [:],
            countryVisitCounts: entry?.countryVisitCounts ?? [:], countryDistanceMeters: entry?.countryDistanceMeters ?? [:],
            countryMoveDurations: entry?.countryMoveDurations ?? [:], countryStatuses: statuses,
            countryProvenance: provenance, countryFirstPresence: first, countryLastPresence: last,
            sourceRevision: entry?.sourceRevision, geographyVersion: entry?.geographyVersion,
            hasSourceFacts: entry?.hasSourceFacts ?? true)
    }

    /// Replaces the dated entry contributed by one source shard. Preparation
    /// calls this after an atomic shard/cache replacement, so a revised day
    /// cannot leave stale country presence behind and no complete index scan is
    /// needed for normal incremental work.
    func update(with shard: ExplorationShard, sourceFacts: ExplorationCountrySourceFacts? = nil,
                includeFlight: Bool = false, deadline: ContinuousClock.Instant? = nil) throws {
        guard let date = shard.logicalStart ?? shard.logicalEnd else { return }
        let resolver = try ExplorationCountryResolver.bundled()
        try migrateLegacyIndexIfNeeded()
        try recoverPendingIndexUpdate()

        let dayKey = shard.sourceID.hasPrefix("day:")
            ? String(shard.sourceID.dropFirst("day:".count))
            : Self.dayKey(for: date)
        let savedFacts = try readSourceFacts(dayKey: dayKey)
        let facts = sourceFacts ?? savedFacts.flatMap {
            $0.revision == shard.revision && $0.facts.datasetVersion == resolver.datasetVersion ? $0.facts : nil
        }
        if let facts, facts.datasetVersion == resolver.datasetVersion || shard.blocks.isEmpty {
            try check(deadline)
            try replaceEntries([saveFacts(facts, of: shard, dayKey: dayKey, date: date, geographyVersion: resolver.datasetVersion)],
                               deadline: deadline)
            return
        }
        var visibleByBlock = [FogBlockID: FogBitmapBlock]()
        var importedByBlock = [FogBlockID: FogBitmapBlock]()
        for block in shard.blocks {
            try check(deadline)
            var visible = try FogBitmapBlock()
            for layer in block.layers where includeFlight || layer.layer != .flight {
                visible = visible.union(layer.bitmap)
                if layer.layer == .importedFog {
                    importedByBlock[block.id] = layer.bitmap
                }
            }
            visibleByBlock[block.id] = visible
        }

        var counts = [String: Int]()
        var provenance = [String: Set<ExplorationTravelProvenance>]()
        for (blockID, bitmap) in visibleByBlock {
            try check(deadline)
            let imported = importedByBlock[blockID]
            let first = FogCell(coordinate: FogRasterCoordinate(x: blockID.x * FogRasterV1.cellsPerBlock,
                                                                y: blockID.y * FogRasterV1.cellsPerBlock))
            let last = FogCell(coordinate: FogRasterCoordinate(x: (blockID.x + 1) * FogRasterV1.cellsPerBlock - 1,
                                                               y: (blockID.y + 1) * FogRasterV1.cellsPerBlock - 1))
            let a = try FogRasterV1.geographicBounds(for: first), b = try FogRasterV1.geographicBounds(for: last)
            if let country = resolver.interiorCountry(in: FogCellGeographicBounds(west: a.west, south: b.south,
                                                                                 east: b.east, north: a.north)) {
                counts[country.id, default: 0] += bitmap.bytes.reduce(0) { $0 + $1.nonzeroBitCount }
                if imported != nil { provenance[country.id, default: []].insert(.imported) }
                if imported != bitmap { provenance[country.id, default: []].insert(.recorded) }
                continue
            }
            for row in 0..<FogBitmapBlock.width {
                try check(deadline)
                for column in 0..<FogBitmapBlock.width where bitmap.isSet(x: column, y: row) {
                    let cell = FogCell(coordinate: FogRasterCoordinate(
                        x: blockID.x * FogRasterV1.cellsPerBlock + UInt32(column),
                        y: blockID.y * FogRasterV1.cellsPerBlock + UInt32(row)
                    ))
                    guard let country = try resolver.country(for: cell, sampleGrid: 3) else { continue }
                    counts[country.id, default: 0] += 1
                    provenance[country.id, default: []].insert(
                        imported?.isSet(x: column, y: row) == true ? .imported : .recorded
                    )
                }
            }
        }

        let entry = ExplorationCountryPresenceEntry(
            dayKey: dayKey,
            date: date,
            countryCellCounts: counts,
            countryStatuses: counts.mapValues { _ in .transit },
            countryProvenance: provenance.mapValues { $0.sorted { $0.rawValue < $1.rawValue } },
            countryFirstPresence: counts.mapValues { _ in date },
            countryLastPresence: counts.mapValues { _ in shard.logicalEnd ?? date },
            sourceRevision: shard.revision, geographyVersion: resolver.datasetVersion
        )
        try replaceEntry(entry, deadline: deadline)
    }

    /// Records many days at once, writing each country's files a single time.
    func update(withDays days: [(shard: ExplorationShard, facts: ExplorationCountrySourceFacts)]) throws {
        let resolver = try ExplorationCountryResolver.bundled()
        try migrateLegacyIndexIfNeeded()
        try replaceEntries(days.compactMap { day in
            guard let date = day.shard.logicalStart ?? day.shard.logicalEnd else { return nil }
            return try saveFacts(day.facts, of: day.shard, dayKey: String(day.shard.sourceID.dropFirst("day:".count)),
                                 date: date, geographyVersion: resolver.datasetVersion)
        })
    }

    private func saveFacts(_ facts: ExplorationCountrySourceFacts, of shard: ExplorationShard, dayKey: String, date: Date,
                           geographyVersion: Int) throws -> ExplorationCountryPresenceEntry {
        let envelope = SourceFacts(revision: shard.revision, facts: facts)
        try ExplorationFileStorage.writeAtomically(try JSONEncoder().encode(envelope), to: sourceFactsURL(dayKey))
        return ExplorationCountryPresenceEntry(
            dayKey: dayKey, date: date, countryCellCounts: [:],
            countryMoveCounts: facts.moveCounts, countryVisitCounts: facts.visitCounts,
            countryDistanceMeters: facts.distanceMeters, countryMoveDurations: facts.moveDurations,
            countryStatuses: facts.statuses,
            countryProvenance: facts.provenance.mapValues { $0.sorted { $0.rawValue < $1.rawValue } },
            countryFirstPresence: facts.firstPresence, countryLastPresence: facts.lastPresence,
            sourceRevision: shard.revision, geographyVersion: geographyVersion,
            hasSourceFacts: true)
    }

    func removeDay(for shard: ExplorationShard) throws {
        guard let date = shard.logicalStart ?? shard.logicalEnd else { return }
        try migrateLegacyIndexIfNeeded()
        let dayKey = shard.sourceID.hasPrefix("day:") ? String(shard.sourceID.dropFirst(4)) : Self.dayKey(for: date)
        let empty = ExplorationCountryPresenceEntry(dayKey: dayKey, date: date, countryCellCounts: [:])
        try replaceEntry(empty)
        let factsURL = sourceFactsURL(dayKey)
        if FileManager.default.fileExists(atPath: factsURL.path) { try FileManager.default.removeItem(at: factsURL) }
    }

    /// Builds only from dated source shards. Undated Fog imports intentionally
    /// have no invented day and therefore do not appear in this index.
    func rebuild(includeFlight: Bool = false) async throws -> ExplorationCountryPresenceIndex {
        let shards = try await ExplorationShardFileStore(rootURL: rootURL).allShards()
        var retained = Set<String>()
        for shard in shards where shard.logicalStart != nil || shard.logicalEnd != nil {
            try Task.checkCancellation()
            let date = shard.logicalStart ?? shard.logicalEnd!
            retained.insert(shard.sourceID.hasPrefix("day:") ? String(shard.sourceID.dropFirst(4)) : Self.dayKey(for: date))
            // Reuse revision-matched compact source facts when available.
            try update(with: shard, includeFlight: includeFlight)
        }
        if let current = try load() {
            for entry in current.entries where !retained.contains(entry.dayKey) {
                try replaceEntry(ExplorationCountryPresenceEntry(dayKey: entry.dayKey, date: entry.date, countryCellCounts: [:]))
            }
        }
        return try load() ?? ExplorationCountryPresenceIndex(
            schemaVersion: ExplorationCountryPresenceIndex.schemaVersion, rasterVersion: .fogRasterV1,
            generatedAt: .now, includeFlight: includeFlight, entries: [])
    }

    private static func dayKey(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        // Match Timeline's day labels; dates remain absolute instants for
        // ordering and duration. Explicit day shards retain their stored key.
        calendar.timeZone = .current
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    private func write(_ entry: ExplorationCountryPresenceEntry, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(entry)
        try ExplorationFileStorage.writeAtomically(data, to: directory.appendingPathComponent("\(entry.dayKey).json"))
    }

    private func check(_ deadline: ContinuousClock.Instant?) throws {
        try Task.checkCancellation()
        if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
    }

    private func migrateLegacyIndexIfNeeded() throws {
        let directory = url.deletingLastPathComponent().appendingPathComponent("country-presence-days", isDirectory: true)
        guard FileManager.default.fileExists(atPath: url.path),
              !FileManager.default.fileExists(atPath: directory.path) else { return }
        let legacy = try JSONDecoder().decode(ExplorationCountryPresenceIndex.self, from: ExplorationFileStorage.readData(from: url))
        try save(legacy)
    }

    private var daysDirectory: URL { url.deletingLastPathComponent().appendingPathComponent("country-presence-days", isDirectory: true) }
    private var countriesDirectory: URL { url.deletingLastPathComponent().appendingPathComponent("country-presence-countries", isDirectory: true) }
    private var summariesDirectory: URL { url.deletingLastPathComponent().appendingPathComponent("country-presence-summaries", isDirectory: true) }
    private var pendingURL: URL { url.deletingLastPathComponent().appendingPathComponent("country-presence-pending.json") }

    private struct SourceFacts: Codable {
        let revision: UInt64
        let facts: ExplorationCountrySourceFacts
    }

    private struct CountryDocument: Codable {
        var entries: [String: ExplorationCountryPresenceEntry] = [:]
    }

    private struct PendingIndexUpdate: Codable {
        let entry: ExplorationCountryPresenceEntry
        let countryIDs: [String]
    }

    private func manualEvidence() throws -> [ExplorationManualTravelEvidence] {
        let target = rootURL.appendingPathComponent("v1/travel-evidence.json")
        guard FileManager.default.fileExists(atPath: target.path) else { return [] }
        return try JSONDecoder().decode([ExplorationManualTravelEvidence].self,
                                        from: ExplorationFileStorage.readData(from: target))
    }

    private func sourceEntry(dayKey: String) throws -> ExplorationCountryPresenceEntry? {
        let target = daysDirectory.appendingPathComponent("\(dayKey).json")
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        return try JSONDecoder().decode(ExplorationCountryPresenceEntry.self, from: ExplorationFileStorage.readData(from: target))
    }

    private func sourceFactsURL(_ dayKey: String) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("country-source-facts/\(dayKey).json")
    }

    private func readSourceFacts(dayKey: String) throws -> SourceFacts? {
        let target = sourceFactsURL(dayKey)
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        return try JSONDecoder().decode(SourceFacts.self, from: ExplorationFileStorage.readData(from: target))
    }

    private func countryURL(_ countryID: String, in directory: URL) -> URL {
        // IDs come from the bundled boundary dataset, but never interpret them as paths.
        directory.appendingPathComponent(Data(countryID.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-") + ".json")
    }

    private func countryDocument(_ countryID: String) throws -> CountryDocument {
        let target = countryURL(countryID, in: countriesDirectory)
        guard FileManager.default.fileExists(atPath: target.path) else { return CountryDocument() }
        return try JSONDecoder().decode(CountryDocument.self, from: ExplorationFileStorage.readData(from: target))
    }

    private func replaceEntry(_ entry: ExplorationCountryPresenceEntry, deadline: ContinuousClock.Instant? = nil) throws {
        try replaceEntries([entry], deadline: deadline)
    }

    private func replaceEntries(_ entries: [ExplorationCountryPresenceEntry], deadline: ContinuousClock.Instant? = nil) throws {
        try recoverPendingIndexUpdate()
        try check(deadline)
        let pending = try entries.map { entry in
            let old = try sourceEntry(dayKey: entry.dayKey)
            return PendingIndexUpdate(entry: entry, countryIDs: Set(old?.countryIDs ?? []).union(entry.countryIDs).sorted())
        }
        try ExplorationFileStorage.writeAtomically(try JSONEncoder().encode(pending), to: pendingURL)
        try apply(pending, deadline: deadline)
    }

    private func recoverPendingIndexUpdate() throws {
        guard FileManager.default.fileExists(atPath: pendingURL.path) else { return }
        let data = try ExplorationFileStorage.readData(from: pendingURL)
        // Earlier versions journaled a single day.
        let pending = try (try? JSONDecoder().decode([PendingIndexUpdate].self, from: data))
            ?? [JSONDecoder().decode(PendingIndexUpdate.self, from: data)]
        try apply(pending)
    }

    private func apply(_ pending: [PendingIndexUpdate], deadline: ContinuousClock.Instant? = nil) throws {
        // The small journal is replayed idempotently if the process dies between
        // the day record, reverse index and summary writes.
        for entry in pending.map(\.entry) {
            if entry.countryIDs.isEmpty {
                let target = daysDirectory.appendingPathComponent("\(entry.dayKey).json")
                if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            } else { try write(entry, to: daysDirectory) }
        }
        for countryID in Set(pending.flatMap(\.countryIDs)).sorted() {
            try check(deadline)
            var document = try countryDocument(countryID)
            for update in pending where update.countryIDs.contains(countryID) {
                document.entries[update.entry.dayKey] = update.entry.countryIDs.contains(countryID) ? update.entry : nil
            }
            let countryFile = countryURL(countryID, in: countriesDirectory)
            let summaryFile = countryURL(countryID, in: summariesDirectory)
            if document.entries.isEmpty {
                for target in [countryFile, summaryFile] where FileManager.default.fileExists(atPath: target.path) {
                    try FileManager.default.removeItem(at: target)
                }
            } else {
                try ExplorationFileStorage.writeAtomically(try JSONEncoder().encode(document), to: countryFile)
                let summary = summary(for: countryID, entries: Array(document.entries.values))
                try ExplorationFileStorage.writeAtomically(try JSONEncoder().encode(summary), to: summaryFile)
            }
        }
        if FileManager.default.fileExists(atPath: pendingURL.path) { try FileManager.default.removeItem(at: pendingURL) }
    }

    private func summary(for countryID: String, entries: [ExplorationCountryPresenceEntry]) -> ExplorationCountryHistorySummary {
        ExplorationCountryHistorySummary(
            countryID: countryID, matchingDayCount: entries.count,
            cellCount: entries.reduce(0) { $0 + $1.countryCellCounts[countryID, default: 0] },
            moveCount: entries.reduce(0) { $0 + $1.countryMoveCounts[countryID, default: 0] },
            visitCount: entries.reduce(0) { $0 + $1.countryVisitCounts[countryID, default: 0] },
            distanceMeters: entries.reduce(0) { $0 + $1.countryDistanceMeters[countryID, default: 0] },
            moveDuration: entries.reduce(0) { $0 + $1.countryMoveDurations[countryID, default: 0] },
            firstPresence: entries.map { $0.countryFirstPresence[countryID] ?? $0.date }.min(),
            lastPresence: entries.map { $0.countryLastPresence[countryID] ?? $0.date }.max(),
            statuses: Set(entries.map { $0.countryStatuses[countryID, default: .transit] }).sorted { $0.rank < $1.rank },
            provenance: Set(entries.flatMap { $0.countryProvenance[countryID, default: [.recorded]] }).sorted { $0.rawValue < $1.rawValue },
            hasCompleteSourceFacts: entries.allSatisfy(\.hasSourceFacts),
            geographyVersion: Set(entries.compactMap(\.geographyVersion)).count == 1 ? entries.first?.geographyVersion : nil)
    }
}
