import CoreLocation
import Foundation
import Security

/// The identifier used by flight matching is deliberately independent of any
/// provider's identifiers. A Move's UUID is stable for the lifetime of the
/// record and is enough to associate a result with the local Move.
typealias StableMoveID = UUID

struct FlightCoordinate: Codable, Equatable, Hashable, Sendable {
    let latitude: Double
    let longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ coordinate: CLLocationCoordinate2D) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    var clCoordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func distance(to other: FlightCoordinate) -> Double {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude))
    }
}

/// A bounded, Sendable projection of a flight Move. It intentionally contains
/// no SwiftData objects and can therefore cross an actor/network boundary.
struct FlightFingerprint: Codable, Equatable, Sendable {
    let moveID: StableMoveID
    let start: Date
    let end: Date
    let startCoordinate: FlightCoordinate?
    let endCoordinate: FlightCoordinate?
    let sampledRoute: [FlightCoordinate]
    let distanceMeters: Double?
    let originCountry: String?
    let destinationCountry: String?

    init(
        moveID: StableMoveID,
        start: Date,
        end: Date,
        startCoordinate: FlightCoordinate?,
        endCoordinate: FlightCoordinate?,
        sampledRoute: [FlightCoordinate],
        distanceMeters: Double?,
        originCountry: String? = nil,
        destinationCountry: String? = nil
    ) {
        self.moveID = moveID
        self.start = start
        self.end = max(end, start)
        self.startCoordinate = startCoordinate
        self.endCoordinate = endCoordinate
        self.sampledRoute = Self.boundedRoute(sampledRoute)
        self.distanceMeters = distanceMeters.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.originCountry = originCountry
        self.destinationCountry = destinationCountry
    }

    init(move: MoveSegment, route: [CLLocationCoordinate2D]? = nil, maxRoutePoints: Int = 24) {
        let rawRoute = route ?? MoveRouteGeometry.rawCoordinates(for: move)
        let boundedRoute = Self.boundedRoute(rawRoute.map(FlightCoordinate.init), maxCount: maxRoutePoints)
        self.init(
            moveID: move.id,
            start: move.timelineStartDate,
            end: move.endDate,
            startCoordinate: move.startPlace.map { FlightCoordinate($0.coordinate) } ?? boundedRoute.first,
            endCoordinate: move.endPlace.map { FlightCoordinate($0.coordinate) } ?? boundedRoute.last,
            sampledRoute: boundedRoute,
            distanceMeters: move.distanceMeters
        )
    }

    private static func boundedRoute(_ coordinates: [FlightCoordinate], maxCount: Int = 24) -> [FlightCoordinate] {
        guard maxCount > 0, coordinates.count > maxCount else { return coordinates }
        guard maxCount > 2 else { return [coordinates.first, coordinates.last].compactMap { $0 } }

        let step = Double(coordinates.count - 1) / Double(maxCount - 1)
        return (0..<maxCount).map { index in
            coordinates[Int((Double(index) * step).rounded())]
        }
    }

    private static func boundedRoute(_ coordinates: [CLLocationCoordinate2D], maxCount: Int = 24) -> [FlightCoordinate] {
        boundedRoute(coordinates.map(FlightCoordinate.init), maxCount: maxCount)
    }

    var timeInterval: TimeInterval { max(0, end.timeIntervalSince(start)) }
}

enum AirportType: String, Codable, Equatable, Sendable {
    case largeAirport
    case mediumAirport
    case smallAirport
    case heliport
}

struct AirportRecord: Codable, Equatable, Hashable, Sendable, Identifiable {
    let icaoCode: String
    let iataCode: String?
    let name: String
    let coordinate: FlightCoordinate
    let municipality: String?
    let countryCode: String?
    let airportType: AirportType
    /// Needed to ask a provider for flights in the airport's local time.
    var timeZoneIdentifier: String? = nil

    var id: String { icaoCode }
}

struct AirportCandidate: Codable, Equatable, Hashable, Sendable, Identifiable {
    let airport: AirportRecord
    let distanceMeters: Double

    var id: String { airport.id }
    var icaoCode: String { airport.icaoCode }
    var iataCode: String? { airport.iataCode }
    var coordinate: FlightCoordinate { airport.coordinate }
    var name: String { airport.name }
    var municipality: String? { airport.municipality }
    var countryCode: String? { airport.countryCode }

    init(airport: AirportRecord, distanceMeters: Double) {
        self.airport = airport
        self.distanceMeters = distanceMeters
    }
}

protocol AirportDatabase: Sendable {
    func candidates(near coordinate: FlightCoordinate, within radiusMeters: Double) -> [AirportCandidate]
}

struct StaticAirportDatabase: AirportDatabase, Sendable {
    let records: [AirportRecord]

    init(records: [AirportRecord]) {
        self.records = records
    }

    func candidates(near coordinate: FlightCoordinate, within radiusMeters: Double) -> [AirportCandidate] {
        records.compactMap { airport in
            let distance = airport.coordinate.distance(to: coordinate)
            guard distance <= radiusMeters else { return nil }
            return AirportCandidate(airport: airport, distanceMeters: distance)
        }
        .sorted { lhs, rhs in
            if lhs.distanceMeters != rhs.distanceMeters { return lhs.distanceMeters < rhs.distanceMeters }
            return lhs.icaoCode < rhs.icaoCode
        }
    }
}

/// Large and medium airports with scheduled service from OurAirports
/// (public domain, https://ourairports.com/data/), read once per launch.
enum BundledAirportDatabase {
    static let version = "ourairports-2026-12"

    static func make() -> StaticAirportDatabase { database }

    private static let database: StaticAirportDatabase = {
        guard let url = Bundle.main.url(forResource: "Airports", withExtension: "tsv"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            assertionFailure("Airports.tsv is missing from the app")
            return StaticAirportDatabase(records: [])
        }
        return StaticAirportDatabase(records: text.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 8, let latitude = Double(fields[5]), let longitude = Double(fields[6]) else { return nil }
            return AirportRecord(
                icaoCode: fields[0], iataCode: fields[1], name: fields[2],
                coordinate: FlightCoordinate(latitude: latitude, longitude: longitude),
                municipality: fields[3].isEmpty ? nil : fields[3], countryCode: fields[4],
                airportType: fields[7] == "L" ? .largeAirport : .mediumAirport
            )
        })
    }()
}

extension StaticAirportDatabase {
    /// The airport named by confirmed flight metadata, otherwise the one next
    /// to the recorded endpoint.
    func flightEndpoint(
        icaoCode: String? = nil,
        iataCode: String? = nil,
        near coordinate: CLLocationCoordinate2D?
    ) -> AirportRecord? {
        if let icaoCode, let match = records.first(where: { $0.icaoCode == icaoCode }) { return match }
        if let iataCode, !iataCode.isEmpty,
           let match = records.first(where: { $0.iataCode == iataCode }) { return match }
        guard let coordinate else { return nil }
        // Positions recorded around a flight are often a little outside the
        // airport, so this reaches further than the lookup for a stay.
        return candidates(near: FlightCoordinate(coordinate), within: 5_000).first?.airport
    }
}

/// The title of a stay that neither the user nor a saved place has named: an
/// automatic name, else the airport it is on, else the coordinates.
enum UnnamedStayTitle {
    /// Older versions stored these as the name of a stay they had worked out.
    static let legacyPlaceholders: Set<String> = ["Inferred stop", "Possible stay"]

    static func text(
        autoLabel: String?,
        latitude: Double,
        longitude: Double,
        database: @autoclosure () -> StaticAirportDatabase = BundledAirportDatabase.make()
    ) -> String {
        if let autoLabel, !autoLabel.isEmpty, !legacyPlaceholders.contains(autoLabel) { return autoLabel }
        let here = FlightCoordinate(latitude: latitude, longitude: longitude)
        // The latitude check keeps this cheap enough for every row and export line.
        let airport = database().records.lazy
            .filter { abs($0.coordinate.latitude - latitude) < 0.02 }
            .map { (name: $0.name, distance: $0.coordinate.distance(to: here)) }
            .filter { $0.distance <= StayPointOfInterestQuery.airportRadius }
            .min { $0.distance < $1.distance }
        return airport?.name ?? String(format: "%.5f, %.5f", latitude, longitude)
    }
}

extension MoveSegment {
    /// Where a flight started and ended, for the timeline and the flight ticket
    /// alike. A linked stay locates an end, otherwise the outermost sample.
    /// Callers pass both because the timeline reads them separately.
    func flightAirports(
        startPlace: CLLocationCoordinate2D?,
        endPlace: CLLocationCoordinate2D?,
        samples: [LocationSample],
        database: StaticAirportDatabase = BundledAirportDatabase.make()
    ) -> (origin: AirportRecord?, destination: AirportRecord?) {
        let metadata = hasAuthoritativeFlightMetadata ? flightMetadata : nil
        return (
            database.flightEndpoint(
                icaoCode: metadata?.originICAO, iataCode: metadata?.originIATA,
                near: startPlace ?? samples.min { $0.timestamp < $1.timestamp }?.coordinate
            ),
            database.flightEndpoint(
                icaoCode: metadata?.destinationICAO, iataCode: metadata?.destinationIATA,
                near: endPlace ?? samples.max { $0.timestamp < $1.timestamp }?.coordinate
            )
        )
    }
}

struct FlightAirportResolution: Codable, Equatable, Sendable {
    let originCandidates: [AirportCandidate]
    let destinationCandidates: [AirportCandidate]
}

enum FlightAirportResolver {
    static let defaultRadiusMeters = 150_000.0
    static let maximumCandidates = 4

    static func resolve(
        fingerprint: FlightFingerprint,
        database: AirportDatabase,
        radiusMeters: Double = defaultRadiusMeters
    ) -> FlightAirportResolution {
        func resolveEndpoint(_ coordinate: FlightCoordinate?, routeIndex: Int) -> [AirportCandidate] {
            guard let coordinate else { return [] }
            let endpointCandidates = database.candidates(near: coordinate, within: radiusMeters)
            guard !endpointCandidates.isEmpty else { return [] }

            // GPS capture commonly starts after the terminal or shortly after
            // takeoff. Let the first/last useful route points corroborate the
            // endpoint without ever forcing the nearest airport into a match.
            let routePoint = fingerprint.sampledRoute.indices.contains(routeIndex) ? fingerprint.sampledRoute[routeIndex] : nil
            return endpointCandidates
                .map { candidate in
                    let routeDistance = routePoint.map { candidate.coordinate.distance(to: $0) } ?? candidate.distanceMeters
                    return (candidate: candidate, distance: min(candidate.distanceMeters, routeDistance))
                }
                .sorted { lhs, rhs in
                    if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
                    return lhs.candidate.icaoCode < rhs.candidate.icaoCode
                }
                .prefix(maximumCandidates)
                .map { $0.candidate }
        }

        return FlightAirportResolution(
            originCandidates: resolveEndpoint(fingerprint.startCoordinate, routeIndex: 0),
            destinationCandidates: resolveEndpoint(fingerprint.endCoordinate, routeIndex: max(fingerprint.sampledRoute.count - 1, 0))
        )
    }
}

struct HistoricalFlightCandidate: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let airlineName: String?
    let airlineIATA: String?
    let airlineICAO: String?
    let marketedFlightNumber: String?
    let callsign: String?
    let origin: AirportCandidate
    let destination: AirportCandidate
    let scheduledDeparture: Date?
    let actualDeparture: Date?
    let scheduledArrival: Date?
    let actualArrival: Date?
    let aircraftRegistration: String?
    let aircraftType: String?
    let historicalTrack: [FlightCoordinate]
    let routeDistanceMeters: Double?
    let sourceIdentifier: String

    var departure: Date? { actualDeparture ?? scheduledDeparture }
    var arrival: Date? { actualArrival ?? scheduledArrival }
    var duration: TimeInterval? {
        guard let departure, let arrival else { return nil }
        return max(0, arrival.timeIntervalSince(departure))
    }

    var displayFlightNumber: String {
        if let marketedFlightNumber, !marketedFlightNumber.isEmpty { return marketedFlightNumber }
        return callsign ?? "Unknown flight"
    }
}

enum HistoricalFlightProviderError: Error, Equatable {
    case unavailable
    case invalidRequest
}

protocol HistoricalFlightProvider: Sendable {
    func flights(
        origin: AirportCandidate,
        destination: AirportCandidate,
        around: DateInterval
    ) async throws -> [HistoricalFlightCandidate]

    /// The provider's own airports near a flight's end, or `nil` to use the
    /// bundled database.
    func airports(near coordinate: FlightCoordinate) async throws -> [AirportCandidate]?
}

extension HistoricalFlightProvider {
    func airports(near coordinate: FlightCoordinate) async throws -> [AirportCandidate]? { nil }
}

struct UnavailableHistoricalFlightProvider: HistoricalFlightProvider {
    func flights(origin: AirportCandidate, destination: AirportCandidate, around: DateInterval) async throws -> [HistoricalFlightCandidate] {
        throw HistoricalFlightProviderError.unavailable
    }
}

struct InMemoryHistoricalFlightProvider: HistoricalFlightProvider {
    let candidates: [HistoricalFlightCandidate]

    func flights(origin: AirportCandidate, destination: AirportCandidate, around: DateInterval) async throws -> [HistoricalFlightCandidate] {
        candidates.filter { candidate in
            candidate.origin.icaoCode == origin.icaoCode &&
            candidate.destination.icaoCode == destination.icaoCode &&
            [candidate.departure, candidate.arrival].compactMap { $0 }.contains { around.contains($0) }
        }
    }
}

enum FlightMatchEvidenceSignal: String, Codable, Equatable, Sendable {
    case originAirport
    case destinationAirport
    case departureTime
    case arrivalTime
    case duration
    case distance
    case trajectory
    case country
}

struct FlightMatchEvidence: Codable, Equatable, Sendable {
    let signal: FlightMatchEvidenceSignal
    let contribution: Double
    let detail: String
}

struct FlightMatch: Codable, Equatable, Sendable, Identifiable {
    let candidate: HistoricalFlightCandidate
    let score: Double
    let confidence: Double
    let evidence: [FlightMatchEvidence]

    var id: String { candidate.id }
}

enum FlightMatchRanker {
    static let minimumUsefulScore = 0.45

    static func isUseful(_ match: FlightMatch, for fingerprint: FlightFingerprint) -> Bool {
        guard match.score >= minimumUsefulScore else { return false }
        guard !fingerprint.sampledRoute.isEmpty, !match.candidate.historicalTrack.isEmpty else { return true }

        // A provider track that is hundreds of kilometres away is stronger
        // negative evidence than a matching callsign is positive evidence.
        let averageDistance = fingerprint.sampledRoute.reduce(0.0) { partial, point in
            partial + (match.candidate.historicalTrack.map { point.distance(to: $0) }.min() ?? 0)
        } / Double(fingerprint.sampledRoute.count)
        return averageDistance <= 250_000
    }

    static func rank(
        fingerprint: FlightFingerprint,
        candidate: HistoricalFlightCandidate
    ) -> FlightMatch {
        var evidence: [FlightMatchEvidence] = []
        var total = 0.0
        var activeWeight = 0.0

        func add(_ signal: FlightMatchEvidenceSignal, weight: Double, value: Double, detail: String) {
            activeWeight += weight
            let contribution = max(0, min(1, value)) * weight
            total += contribution
            evidence.append(FlightMatchEvidence(signal: signal, contribution: contribution, detail: detail))
        }

        add(.originAirport, weight: 0.20, value: airportScore(candidate.origin.distanceMeters), detail: "Origin " + formattedDistance(candidate.origin.distanceMeters) + " from recorded endpoint")
        add(.destinationAirport, weight: 0.20, value: airportScore(candidate.destination.distanceMeters), detail: "Destination " + formattedDistance(candidate.destination.distanceMeters) + " from recorded endpoint")

        if let departure = candidate.departure {
            add(.departureTime, weight: 0.20, value: timeScore(abs(departure.timeIntervalSince(fingerprint.start))), detail: "Departure " + formattedDelta(departure.timeIntervalSince(fingerprint.start)) + " from recording")
        }
        if let arrival = candidate.arrival {
            add(.arrivalTime, weight: 0.20, value: timeScore(abs(arrival.timeIntervalSince(fingerprint.end))), detail: "Arrival " + formattedDelta(arrival.timeIntervalSince(fingerprint.end)) + " from recording")
        }
        if let duration = candidate.duration {
            add(.duration, weight: 0.10, value: durationScore(abs(duration - fingerprint.timeInterval)), detail: "Duration differs by " + formattedDelta(duration - fingerprint.timeInterval))
        }
        if let routeDistance = candidate.routeDistanceMeters, let recordedDistance = fingerprint.distanceMeters {
            add(.distance, weight: 0.05, value: relativeScore(routeDistance, recordedDistance, tolerance: 0.45), detail: "Route distance " + formattedDistance(abs(routeDistance - recordedDistance)) + " different")
        }
        if let trackDistance = trajectoryDistance(fingerprint.sampledRoute, candidate.historicalTrack), !candidate.historicalTrack.isEmpty {
            add(.trajectory, weight: 0.05, value: distanceScore(trackDistance, tolerance: 120_000), detail: "Recorded route is " + formattedDistance(trackDistance) + " from provider track")
        }
        if let originCountry = fingerprint.originCountry, let candidateCountry = candidate.origin.countryCode {
            add(.country, weight: 0.025, value: originCountry.caseInsensitiveCompare(candidateCountry) == .orderedSame ? 1 : 0, detail: "Origin country " + candidateCountry)
        }
        if let destinationCountry = fingerprint.destinationCountry, let candidateCountry = candidate.destination.countryCode {
            add(.country, weight: 0.025, value: destinationCountry.caseInsensitiveCompare(candidateCountry) == .orderedSame ? 1 : 0, detail: "Destination country " + candidateCountry)
        }

        let normalizedScore = activeWeight == 0 ? 0 : total / activeWeight
        return FlightMatch(candidate: candidate, score: normalizedScore, confidence: normalizedScore, evidence: evidence)
    }

    private static func airportScore(_ distance: Double) -> Double {
        distanceScore(distance, tolerance: 45_000)
    }

    private static func timeScore(_ delta: TimeInterval) -> Double {
        exp(-delta / (2 * 3_600))
    }

    private static func durationScore(_ delta: TimeInterval) -> Double {
        exp(-delta / (2 * 1_800))
    }

    private static func distanceScore(_ distance: Double, tolerance: Double) -> Double {
        exp(-max(distance, 0) / tolerance)
    }

    private static func relativeScore(_ lhs: Double, _ rhs: Double, tolerance: Double) -> Double {
        guard max(lhs, rhs) > 0 else { return 0 }
        return max(0, 1 - abs(lhs - rhs) / max(lhs, rhs) / tolerance)
    }

    private static func trajectoryDistance(_ route: [FlightCoordinate], _ track: [FlightCoordinate]) -> Double? {
        guard !route.isEmpty, !track.isEmpty else { return nil }
        let total = route.reduce(0.0) { partial, point in
            partial + (track.map { point.distance(to: $0) }.min() ?? 0)
        }
        return total / Double(route.count)
    }

    private static func formattedDistance(_ meters: Double) -> String {
        Measurement(value: max(meters, 0), unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road))
    }

    private static func formattedDelta(_ seconds: TimeInterval) -> String {
        let minutes = Int((abs(seconds) / 60).rounded())
        return (seconds < 0 ? "−" : "+") + "\(minutes) min"
    }
}

struct FlightMatchResponse: Codable, Equatable, Sendable {
    let fingerprint: FlightFingerprint
    let airportResolution: FlightAirportResolution
    let matches: [FlightMatch]
    let providerUnavailable: Bool
    /// Why the provider could not answer, when it said why.
    var providerErrorMessage: String? = nil

    var bestMatch: FlightMatch? { matches.first }
    var hasAmbiguity: Bool {
        guard matches.count > 1 else { return false }
        return matches[0].confidence - matches[1].confidence < 0.08
    }
}

/// User-triggered matching pipeline. There is intentionally no call site in
/// ExplorationPreparation: creating this service and calling `match` is the
/// explicit opt-in boundary for network enrichment.
actor FlightMatchingService {
    private let database: AirportDatabase
    private let provider: HistoricalFlightProvider
    private var cache: [String: FlightMatchResponse] = [:]

    init(
        database: AirportDatabase = BundledAirportDatabase.make(),
        provider: HistoricalFlightProvider
    ) {
        self.database = database
        self.provider = provider
    }

    func match(_ fingerprint: FlightFingerprint) async throws -> FlightMatchResponse {
        let cacheKey = Self.cacheKey(for: fingerprint)
        if let cached = cache[cacheKey] { return cached }

        var resolution = FlightAirportResolver.resolve(fingerprint: fingerprint, database: database)
        var providerErrorMessage: String?
        do {
            if let start = fingerprint.startCoordinate, let end = fingerprint.endCoordinate,
               let origins = try await provider.airports(near: start),
               let destinations = try await provider.airports(near: end) {
                resolution = FlightAirportResolution(originCandidates: origins, destinationCandidates: destinations)
            }
        } catch {
            return FlightMatchResponse(
                fingerprint: fingerprint, airportResolution: resolution, matches: [],
                providerUnavailable: true, providerErrorMessage: error.localizedDescription
            )
        }
        guard !resolution.originCandidates.isEmpty, !resolution.destinationCandidates.isEmpty else {
            let response = FlightMatchResponse(fingerprint: fingerprint, airportResolution: resolution, matches: [], providerUnavailable: false)
            cache[cacheKey] = response
            return response
        }

        // The recorded start is at or before takeoff: the last fix on the ground
        // or the first motion. Twelve hours is one request on every provider plan.
        let interval = DateInterval(
            start: fingerprint.start.addingTimeInterval(-3 * 3_600),
            duration: 12 * 3_600
        )
        var candidates: [HistoricalFlightCandidate] = []
        var providerUnavailable = false

        for origin in resolution.originCandidates {
            for destination in resolution.destinationCandidates {
                do {
                    candidates += try await provider.flights(origin: origin, destination: destination, around: interval)
                } catch {
                    providerUnavailable = true
                    providerErrorMessage = error.localizedDescription
                }
            }
        }

        var unique: [String: HistoricalFlightCandidate] = [:]
        for candidate in candidates { unique[candidate.id] = candidate }
        let ranked = unique.values
            .map { FlightMatchRanker.rank(fingerprint: fingerprint, candidate: $0) }
            .filter { FlightMatchRanker.isUseful($0, for: fingerprint) }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.candidate.id < $1.candidate.id
            }

        let response = FlightMatchResponse(
            fingerprint: fingerprint,
            airportResolution: resolution,
            matches: ranked,
            providerUnavailable: providerUnavailable,
            providerErrorMessage: providerErrorMessage
        )
        if !providerUnavailable { cache[cacheKey] = response }
        return response
    }

    private static func cacheKey(for fingerprint: FlightFingerprint) -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = (try? encoder.encode(fingerprint)) ?? Data()
        return data.base64EncodedString()
    }
}

enum FlightMetadataProvenance: String, Codable, CaseIterable, Sendable {
    case providerSuggested
    case userConfirmed
    case userEntered
    case imported
}

struct FlightMetadata: Codable, Equatable, Sendable {
    let airlineName: String?
    let airlineIATA: String?
    let airlineICAO: String?
    let marketedFlightNumber: String?
    let callsign: String?
    let originIATA: String?
    let originICAO: String?
    let destinationIATA: String?
    let destinationICAO: String?
    let scheduledDeparture: Date?
    let actualDeparture: Date?
    let scheduledArrival: Date?
    let actualArrival: Date?
    let aircraftRegistration: String?
    let aircraftType: String?
    let providerSourceIdentifier: String?
    let provenance: FlightMetadataProvenance
    let recordedAt: Date
    var isStale: Bool
    /// Set while the move's edited route is a flight path downloaded from this
    /// provider rather than a route the user drew.
    var trackSourceIdentifier: String? = nil

    init(
        airlineName: String?,
        airlineIATA: String? = nil,
        airlineICAO: String? = nil,
        marketedFlightNumber: String?,
        callsign: String? = nil,
        originIATA: String?,
        originICAO: String? = nil,
        destinationIATA: String?,
        destinationICAO: String? = nil,
        scheduledDeparture: Date? = nil,
        actualDeparture: Date? = nil,
        scheduledArrival: Date? = nil,
        actualArrival: Date? = nil,
        aircraftRegistration: String? = nil,
        aircraftType: String? = nil,
        providerSourceIdentifier: String? = nil,
        provenance: FlightMetadataProvenance,
        recordedAt: Date = .now,
        isStale: Bool = false
    ) {
        self.airlineName = airlineName
        self.airlineIATA = airlineIATA
        self.airlineICAO = airlineICAO
        self.marketedFlightNumber = marketedFlightNumber
        self.callsign = callsign
        self.originIATA = originIATA
        self.originICAO = originICAO
        self.destinationIATA = destinationIATA
        self.destinationICAO = destinationICAO
        self.scheduledDeparture = scheduledDeparture
        self.actualDeparture = actualDeparture
        self.scheduledArrival = scheduledArrival
        self.actualArrival = actualArrival
        self.aircraftRegistration = aircraftRegistration
        self.aircraftType = aircraftType
        self.providerSourceIdentifier = providerSourceIdentifier
        self.provenance = provenance
        self.recordedAt = recordedAt
        self.isStale = isStale
    }

    init(match: FlightMatch, provenance: FlightMetadataProvenance, recordedAt: Date = .now) {
        let candidate = match.candidate
        self.init(
            airlineName: candidate.airlineName,
            airlineIATA: candidate.airlineIATA,
            airlineICAO: candidate.airlineICAO,
            marketedFlightNumber: candidate.marketedFlightNumber,
            callsign: candidate.callsign,
            originIATA: candidate.origin.iataCode,
            originICAO: candidate.origin.icaoCode,
            destinationIATA: candidate.destination.iataCode,
            destinationICAO: candidate.destination.icaoCode,
            scheduledDeparture: candidate.scheduledDeparture,
            actualDeparture: candidate.actualDeparture,
            scheduledArrival: candidate.scheduledArrival,
            actualArrival: candidate.actualArrival,
            aircraftRegistration: candidate.aircraftRegistration,
            aircraftType: candidate.aircraftType,
            providerSourceIdentifier: candidate.sourceIdentifier,
            provenance: provenance,
            recordedAt: recordedAt
        )
    }

    var displayName: String {
        [airlineName, marketedFlightNumber].compactMap { $0 }.joined(separator: " ")
    }
}

extension MoveSegment {
    private static let flightMetadataEncoder: PropertyListEncoder = {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }()

    var flightMetadata: FlightMetadata? {
        get {
            guard let data = flightMetadataData else { return nil }
            return try? PropertyListDecoder().decode(FlightMetadata.self, from: data)
        }
        set {
            flightMetadataData = newValue.flatMap { try? Self.flightMetadataEncoder.encode($0) }
        }
    }

    var hasAuthoritativeFlightMetadata: Bool {
        guard let provenance = flightMetadata?.provenance else { return false }
        return provenance == .userConfirmed || provenance == .userEntered || provenance == .imported
    }

    @discardableResult
    func storeProviderSuggestion(_ match: FlightMatch) -> Bool {
        guard transportMode == .plane else { return false }
        if let current = flightMetadata,
           current.provenance == .userConfirmed || current.provenance == .userEntered || current.provenance == .imported {
            return false
        }
        flightMetadata = FlightMetadata(match: match, provenance: .providerSuggested)
        return true
    }

    @discardableResult
    func confirmFlightMatch(_ match: FlightMatch) -> Bool {
        guard transportMode == .plane else { return false }
        if let current = flightMetadata,
           current.provenance == .userEntered || current.provenance == .imported {
            return false
        }
        flightMetadata = FlightMetadata(match: match, provenance: .userConfirmed)
        return true
    }

    @discardableResult
    func setUserEnteredFlightMetadata(_ metadata: FlightMetadata) -> Bool {
        guard metadata.provenance == .userEntered || metadata.provenance == .imported else { return false }
        flightMetadata = metadata
        return true
    }

    @discardableResult
    func rejectProviderSuggestion() -> Bool {
        guard flightMetadata?.provenance == .providerSuggested else { return false }
        flightMetadata = nil
        return true
    }

    func markFlightMatchStale() {
        guard var metadata = flightMetadata, metadata.provenance == .providerSuggested else { return }
        metadata.isStale = true
        flightMetadata = metadata
    }
}

// MARK: - AeroDataBox

/// The one place that decides who may look flights up. Today anyone with their
/// own provider key may; a purchase requirement would be checked here.
enum FlightLookupAccess {
    static var isAllowed: Bool { true }
}

/// Where the user's AeroDataBox key was issued. Each gateway has its own address
/// and header.
enum AeroDataBoxGateway: String, CaseIterable, Codable, Identifiable, Sendable {
    case rapidAPI
    case apiMarket
    case direct

    var id: String { rawValue }

    var title: String {
        switch self {
        case .rapidAPI: "RapidAPI"
        case .apiMarket: "API.Market"
        case .direct: "AeroDataBox"
        }
    }

    var signupURL: URL {
        switch self {
        case .rapidAPI: URL(string: "https://rapid.aerodatabox.com/")!
        case .apiMarket: URL(string: "https://apimarket.aerodatabox.com/")!
        case .direct: URL(string: "https://aerodatabox.com/pricing/")!
        }
    }

    var baseURL: String {
        switch self {
        case .rapidAPI: "https://aerodatabox.p.rapidapi.com"
        case .apiMarket: "https://prod.api.market/api/v1/aedbx/aerodatabox"
        case .direct: "https://api.aerodatabox.com"
        }
    }

    func headers(key: String) -> [String: String] {
        switch self {
        case .rapidAPI: ["X-RapidAPI-Key": key, "X-RapidAPI-Host": "aerodatabox.p.rapidapi.com"]
        case .apiMarket: ["x-api-market-key": key]
        case .direct: ["X-Api-Key": key]
        }
    }
}

struct AeroDataBoxCredentials: Codable, Equatable, Sendable {
    var gateway: AeroDataBoxGateway
    var key: String

    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.holgerkrupp.Moves.aerodatabox",
        kSecAttrAccount as String: "api-key",
    ]

    /// Kept in this device's Keychain only, never synced or exported.
    static func load() -> AeroDataBoxCredentials? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    @discardableResult
    func save() -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        SecItemDelete(Self.query as CFDictionary)
        var item = Self.query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove() {
        SecItemDelete(query as CFDictionary)
    }
}

enum AeroDataBoxError: LocalizedError, Equatable {
    case invalidKey
    case limitReached
    case rejected(Int)

    var errorDescription: String? {
        switch self {
        case .invalidKey: String(localized: "AeroDataBox did not accept your key. Check the key, the gateway and your plan in Settings → Integrations.")
        case .limitReached: String(localized: "Your AeroDataBox plan has no requests left for now. Try again later.")
        case .rejected(let status): String(localized: "AeroDataBox could not answer (\(status)). Your plan may not reach back to this date.")
        }
    }
}

/// Looks up past departures with the user's own key. One lookup is two airport
/// searches and one departure list. Results are only stored on a flight the user
/// confirms, which AeroDataBox's terms allow as the user's own record.
actor AeroDataBoxProvider: HistoricalFlightProvider {
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let sourceIdentifier = "aerodatabox"
    static let attributionURL = URL(string: "https://aerodatabox.com/")!

    private let credentials: AeroDataBoxCredentials
    private let load: Load
    private let minimumRequestSpacing: Duration
    private var lastRequest: ContinuousClock.Instant?

    init(
        credentials: AeroDataBoxCredentials,
        minimumRequestSpacing: Duration = .milliseconds(1_100),
        load: @escaping Load = { try await URLSession(configuration: .ephemeral).data(for: $0) }
    ) {
        self.credentials = credentials
        self.minimumRequestSpacing = minimumRequestSpacing
        self.load = load
    }

    private struct Airport: Decodable {
        struct Location: Decodable { let lat: Double; let lon: Double }
        let icao: String?
        let iata: String?
        let name: String
        let municipalityName: String?
        let countryCode: String?
        let timeZone: String?
        let location: Location?
    }

    private struct AirportSearch: Decodable { let items: [Airport]? }

    private struct Time: Decodable { let utc: String }

    private struct Movement: Decodable {
        let airport: Airport?
        let scheduledTime: Time?
        let revisedTime: Time?
        let runwayTime: Time?
    }

    private struct Flight: Decodable {
        struct Airline: Decodable { let name: String; let iata: String?; let icao: String? }
        struct Aircraft: Decodable { let reg: String?; let model: String? }
        let departure: Movement?
        let arrival: Movement?
        let number: String
        let callSign: String?
        let airline: Airline?
        let aircraft: Aircraft?
    }

    private struct Departures: Decodable { let departures: [Flight]? }

    func airports(near coordinate: FlightCoordinate) async throws -> [AirportCandidate]? {
        // About a kilometre is precise enough to find an airport.
        let found: AirportSearch? = try await get("/airports/search/location", query: [
            "lat": String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), coordinate.latitude),
            "lon": String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), coordinate.longitude),
            "radiusKm": "60", "limit": "5", "withFlightInfoOnly": "true",
        ])
        let candidates = (found?.items ?? []).compactMap { airport -> AirportCandidate? in
            guard let icao = airport.icao, let location = airport.location else { return nil }
            let position = FlightCoordinate(latitude: location.lat, longitude: location.lon)
            return AirportCandidate(
                airport: AirportRecord(
                    icaoCode: icao, iataCode: airport.iata, name: airport.name, coordinate: position,
                    municipality: airport.municipalityName, countryCode: airport.countryCode,
                    airportType: .largeAirport, timeZoneIdentifier: airport.timeZone
                ),
                distanceMeters: position.distance(to: coordinate)
            )
        }
        // Only the nearest: every further pair costs the user another request.
        return Array(candidates.sorted { $0.distanceMeters < $1.distanceMeters }.prefix(1))
    }

    func flights(
        origin: AirportCandidate,
        destination: AirportCandidate,
        around interval: DateInterval
    ) async throws -> [HistoricalFlightCandidate] {
        guard let timeZone = origin.airport.timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) else {
            throw HistoricalFlightProviderError.invalidRequest
        }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.calendar = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        local.dateFormat = "yyyy-MM-dd'T'HH:mm"
        let path = "/flights/airports/Icao/\(origin.icaoCode)/"
            + "\(local.string(from: interval.start))/\(local.string(from: interval.end))"
        let result: Departures? = try await get(path, query: [
            "direction": "Departure", "withLeg": "true", "withCancelled": "false",
            "withCodeshared": "false", "withCargo": "false", "withPrivate": "false",
        ])
        return (result?.departures ?? []).compactMap { flight in
            guard let arrival = flight.arrival, arrival.airport?.icao == destination.icaoCode else { return nil }
            let scheduledDeparture = Self.date(flight.departure?.scheduledTime)
            let number = flight.number.replacing(" ", with: "")
            return HistoricalFlightCandidate(
                id: "\(number)-\(flight.departure?.scheduledTime?.utc ?? "")",
                airlineName: flight.airline?.name,
                airlineIATA: flight.airline?.iata,
                airlineICAO: flight.airline?.icao,
                marketedFlightNumber: number,
                callsign: flight.callSign,
                origin: origin,
                destination: destination,
                scheduledDeparture: scheduledDeparture,
                actualDeparture: Self.date(flight.departure?.runwayTime ?? flight.departure?.revisedTime),
                scheduledArrival: Self.date(arrival.scheduledTime),
                actualArrival: Self.date(arrival.runwayTime ?? arrival.revisedTime),
                aircraftRegistration: flight.aircraft?.reg,
                aircraftType: flight.aircraft?.model,
                historicalTrack: [],
                routeDistanceMeters: nil,
                sourceIdentifier: Self.sourceIdentifier
            )
        }
    }

    /// AeroDataBox writes UTC as `2026-12-19 12:00Z`; accept ISO 8601 too.
    private static func date(_ time: Time?) -> Date? {
        guard let time else { return nil }
        var text = time.utc.replacing(" ", with: "T")
        if text.count == 17, text.hasSuffix("Z") { text = text.dropLast() + ":00Z" }
        return ISO8601DateFormatter().date(from: text)
    }

    /// `nil` when the provider has nothing for the request.
    private func get<Value: Decodable>(_ path: String, query: [String: String]) async throws -> Value? {
        if let lastRequest {
            try await Task.sleep(until: lastRequest.advanced(by: minimumRequestSpacing), clock: .continuous)
        }
        lastRequest = .now
        guard var components = URLComponents(string: credentials.gateway.baseURL + path) else {
            throw HistoricalFlightProviderError.invalidRequest
        }
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw HistoricalFlightProviderError.invalidRequest }
        var request = URLRequest(url: url, timeoutInterval: 20)
        for (name, value) in credentials.gateway.headers(key: credentials.key) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response) = try await load(request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return try JSONDecoder().decode(Value.self, from: data)
        case 204, 404: return nil
        case 401, 403: throw AeroDataBoxError.invalidKey
        case 429: throw AeroDataBoxError.limitReached
        case let status: throw AeroDataBoxError.rejected(status)
        }
    }
}

// MARK: - FlightAware flight path

/// The user's own AeroAPI key, kept in this device's Keychain only.
enum FlightAwareKey {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "de.holgerkrupp.Moves.flightaware",
        kSecAttrAccount as String: "api-key",
    ]

    static func load() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove() {
        SecItemDelete(query as CFDictionary)
    }
}

enum FlightAwareError: LocalizedError, Equatable {
    case invalidKey
    case limitReached
    case olderFlightUnavailable
    case noTrack
    case rejected(Int)

    var errorDescription: String? {
        switch self {
        case .invalidKey: String(localized: "FlightAware did not accept your key. Check it in Settings → Integrations.")
        case .limitReached: String(localized: "FlightAware’s request limit is reached. Wait a minute and try again, or check your account’s usage.")
        case .olderFlightUnavailable: String(localized: "FlightAware did not return this older flight. Flights more than 10 days old need a FlightAware Standard plan.")
        case .noTrack: String(localized: "FlightAware has no recorded path for this flight.")
        case .rejected(let status): String(localized: "FlightAware could not answer (\(status)).")
        }
    }
}

/// Finds past flights between two airports and downloads one flight's recorded
/// positions. Only airport codes and a time window are sent.
struct FlightAwareProvider: Sendable {
    typealias Load = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let sourceIdentifier = "flightaware"
    static let attributionURL = URL(string: "https://www.flightaware.com/")!
    static let signupURL = URL(string: "https://www.flightaware.com/commercial/aeroapi/")!
    /// How far back the endpoints of every plan reach. Older flights are only in
    /// the history endpoints.
    static let recentInterval: TimeInterval = 10 * 24 * 3_600

    let key: String
    var load: Load = { try await URLSession(configuration: .ephemeral).data(for: $0) }

    struct Flight: Sendable, Identifiable {
        let candidate: HistoricalFlightCandidate
        let isHistorical: Bool
        var id: String { candidate.id }
    }

    private struct Response: Decodable {
        struct Segment: Decodable {
            let fa_flight_id: String?
            let ident: String?
            let ident_icao: String?
            let ident_iata: String?
            let atc_ident: String?
            let operator_iata: String?
            let operator_icao: String?
            let registration: String?
            let aircraft_type: String?
            let cancelled: Bool?
            let scheduled_off: String?
            let actual_off: String?
            let scheduled_on: String?
            let actual_on: String?
        }
        /// Recent results nest each flight in `segments`; history results do not.
        struct Item: Decodable {
            let flights: [Segment]

            private enum CodingKeys: CodingKey { case segments }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                flights = try container.decodeIfPresent([Segment].self, forKey: .segments) ?? [Segment(from: decoder)]
            }
        }
        let flights: [Item]
    }

    private struct Track: Decodable {
        struct Position: Decodable {
            let latitude: Double
            let longitude: Double
            let timestamp: String
        }
        let positions: [Position]
    }

    /// Flights from `origin` to `destination` around a recorded departure,
    /// nearest departure first.
    func flights(
        origin: AirportCandidate,
        destination: AirportCandidate,
        departure: Date,
        now: Date = .now
    ) async throws -> [Flight] {
        // Delayed flights are searched by their planned time, so look well back.
        var start = departure.addingTimeInterval(-6 * 3_600)
        var end = departure.addingTimeInterval(9 * 3_600)
        let oldest = now.addingTimeInterval(-Self.recentInterval + 300)
        let isHistorical = departure < oldest
        if isHistorical {
            end = min(end, now)
        } else {
            start = max(start, oldest)
            end = min(end, now.addingTimeInterval(2 * 24 * 3_600 - 300))
        }
        var query = [
            "start": start.ISO8601Format(), "end": end.ISO8601Format(), "max_pages": "2",
        ]
        if !isHistorical { query["connection"] = "nonstop" }
        let path = (isHistorical ? "/history" : "")
            + "/airports/\(origin.icaoCode)/flights/to/\(destination.icaoCode)"
        let response: Response? = try await get(path, query: query, isHistorical: isHistorical)
        return (response?.flights ?? []).flatMap(\.flights).compactMap { flight -> Flight? in
            guard let id = flight.fa_flight_id, flight.cancelled != true else { return nil }
            return Flight(
                candidate: HistoricalFlightCandidate(
                    id: id,
                    airlineName: nil,
                    airlineIATA: flight.operator_iata,
                    airlineICAO: flight.operator_icao,
                    marketedFlightNumber: flight.ident_iata ?? flight.ident,
                    callsign: flight.atc_ident ?? flight.ident_icao,
                    origin: origin,
                    destination: destination,
                    scheduledDeparture: Self.date(flight.scheduled_off),
                    actualDeparture: Self.date(flight.actual_off),
                    scheduledArrival: Self.date(flight.scheduled_on),
                    actualArrival: Self.date(flight.actual_on),
                    aircraftRegistration: flight.registration,
                    aircraftType: flight.aircraft_type,
                    historicalTrack: [],
                    routeDistanceMeters: nil,
                    sourceIdentifier: Self.sourceIdentifier
                ),
                isHistorical: isHistorical
            )
        }
        .sorted {
            abs($0.candidate.departure?.timeIntervalSince(departure) ?? .infinity)
                < abs($1.candidate.departure?.timeIntervalSince(departure) ?? .infinity)
        }
    }

    /// The recorded positions of one flight in the order they were flown.
    func path(of flight: Flight) async throws -> [FlightCoordinate] {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.")
        guard let id = flight.id.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw HistoricalFlightProviderError.invalidRequest
        }
        let track: Track? = try await get(
            (flight.isHistorical ? "/history" : "") + "/flights/\(id)/track",
            query: [:], isHistorical: flight.isHistorical
        )
        let coordinates = (track?.positions ?? [])
            .sorted { $0.timestamp < $1.timestamp }
            .map { FlightCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
            .filter { CLLocationCoordinate2DIsValid($0.clCoordinate) }
        guard coordinates.count > 1 else { throw FlightAwareError.noTrack }
        return coordinates
    }

    /// A request FlightAware does not charge for, to check a key before saving it.
    func verifyKey() async throws {
        struct Usage: Decodable {}
        let usage: Usage? = try await get("/account/usage", query: [:], isHistorical: false)
        guard usage != nil else { throw FlightAwareError.rejected(404) }
    }

    private static func date(_ text: String?) -> Date? {
        text.flatMap { try? Date($0, strategy: .iso8601) }
    }

    /// `nil` when FlightAware has nothing for the request.
    private func get<Value: Decodable>(_ path: String, query: [String: String], isHistorical: Bool) async throws -> Value? {
        guard var components = URLComponents(string: "https://aeroapi.flightaware.com/aeroapi") else {
            throw HistoricalFlightProviderError.invalidRequest
        }
        components.percentEncodedPath += path
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw HistoricalFlightProviderError.invalidRequest }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(key, forHTTPHeaderField: "x-apikey")
        let (data, response) = try await load(request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return try JSONDecoder().decode(Value.self, from: data)
        case 204, 404: return nil
        case 429: throw FlightAwareError.limitReached
        case 400...403 where isHistorical: throw FlightAwareError.olderFlightUnavailable
        case 401, 403: throw FlightAwareError.invalidKey
        case let status: throw FlightAwareError.rejected(status)
        }
    }
}

extension MoveSegment {
    var hasDownloadedFlightPath: Bool {
        hasManualRouteCoordinates && flightMetadata?.trackSourceIdentifier != nil
    }

    /// Shows a downloaded flight path as the move's route. Recorded samples and
    /// timings stay as they are, and reverting the route restores them.
    @discardableResult
    func storeFlightPath(_ path: [FlightCoordinate], of flight: HistoricalFlightCandidate) -> Bool {
        guard transportMode == .plane, path.count > 1 else { return false }
        let coordinates = path.map(\.clCoordinate)
        storeManualRouteCoordinates(coordinates)
        distanceMeters = routeDistance(for: coordinates)
        // Details the user typed or imported are kept.
        confirmFlightMatch(FlightMatch(candidate: flight, score: 1, confidence: 1, evidence: []))
        var metadata = flightMetadata
        metadata?.trackSourceIdentifier = flight.sourceIdentifier
        flightMetadata = metadata
        return true
    }
}
