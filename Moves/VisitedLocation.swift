import Foundation
import Combine
import CoreLocation
#if os(iOS)
import CoreMotion
#endif
import MapKit
import Security
import SwiftData
#if canImport(UIKit)
import UIKit
#endif

// LocationChange.swift is excluded from macOS builds because it owns the iOS
// location-capture service. The maintenance pass below still needs the same
// conservative terrestrial-route evidence, so provide that platform's shared
// routing contract here without bringing capture code into the Mac app.
#if os(macOS)
enum TerrestrialRouteEvidence: Equatable, Sendable {
    case routeFound(mode: TransportMode, distance: CLLocationDistance, expectedTravelTime: TimeInterval?)
    case confirmedNoRoute
    case unavailableOrTransientFailure
    case notChecked
}

protocol TerrestrialRouteFeasibilityProber: Sendable {
    func probe(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, directDistance: CLLocationDistance) async -> TerrestrialRouteEvidence
}

struct MapKitTerrestrialRouteProbe: TerrestrialRouteFeasibilityProber, Sendable {
    func probe(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, directDistance: CLLocationDistance) async -> TerrestrialRouteEvidence {
        let modes: [MKDirectionsTransportType]
        if directDistance <= 10_000 {
            modes = [.walking, .automobile]
        } else if directDistance <= 80_000 {
            modes = [.automobile, .walking]
        } else {
            modes = [.automobile, .transit]
        }

        var sawConfirmedNoRoute = false
        for mode in modes {
            let request = MKDirections.Request()
            request.source = MKMapItem(
                location: CLLocation(latitude: from.latitude, longitude: from.longitude),
                address: nil
            )
            request.destination = MKMapItem(
                location: CLLocation(latitude: to.latitude, longitude: to.longitude),
                address: nil
            )
            request.transportType = mode
            request.requestsAlternateRoutes = false

            do {
                let response = try await MKDirections(request: request).calculate()
                if let route = response.routes.first {
                    return .routeFound(
                        mode: Self.transportMode(for: mode),
                        distance: route.distance,
                        expectedTravelTime: route.expectedTravelTime
                    )
                }
                sawConfirmedNoRoute = true
            } catch let error as MKError {
                if error.code == .directionsNotFound {
                    sawConfirmedNoRoute = true
                    continue
                }
                return .unavailableOrTransientFailure
            } catch {
                return .unavailableOrTransientFailure
            }
        }

        return sawConfirmedNoRoute ? .confirmedNoRoute : .unavailableOrTransientFailure
    }

    private static func transportMode(for type: MKDirectionsTransportType) -> TransportMode {
        if type == .walking { return .walking }
        if type == .transit { return .train }
        return .automotive
    }
}
#endif

protocol PlaceNameResolver {
    func resolveName(for coordinate: CLLocationCoordinate2D) async -> String?
}

actor CLGeocoderPlaceNameResolver: PlaceNameResolver {
    private var cache: [String: String] = [:]

    func resolveName(for coordinate: CLLocationCoordinate2D) async -> String? {
        let cacheKey = Self.cacheKey(for: coordinate)
        if let cached = cache[cacheKey] {
            return cached.isEmpty ? nil : cached
        }

        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        do {
            guard let request = MKReverseGeocodingRequest(location: location) else {
                cache[cacheKey] = ""
                return nil
            }
            let mapItems = try await request.mapItems
            let resolvedName = mapItems.first.flatMap(Self.bestName(from:))
            cache[cacheKey] = resolvedName ?? ""
            return resolvedName
        } catch {
            cache[cacheKey] = ""
            return nil
        }
    }

    private static func cacheKey(for coordinate: CLLocationCoordinate2D) -> String {
        let roundedLat = String(format: "%.4f", coordinate.latitude)
        let roundedLon = String(format: "%.4f", coordinate.longitude)
        return "\(roundedLat)|\(roundedLon)"
    }

    private static func bestName(from mapItem: MKMapItem) -> String? {
        let candidates: [String?] = [
            mapItem.name,
            mapItem.address?.shortAddress,
            mapItem.address?.fullAddress,
        ]
        return candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }
}

/// A point of interest from Apple Maps. Derived presentation data only: it is
/// cached on this device and never stored on a visit.
struct NearbyPointOfInterest: Codable, Sendable, Hashable, Identifiable {
    let name: String
    let categoryRawValue: String?
    let latitude: Double
    let longitude: Double

    var id: String { "\(name)|\(latitude)|\(longitude)" }

    func distance(from coordinate: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: latitude, longitude: longitude).distance(
            from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        )
    }

    /// The closest points for a pick list, one entry per name.
    static func closest(
        _ points: [NearbyPointOfInterest],
        to coordinate: CLLocationCoordinate2D,
        limit: Int = 10
    ) -> [NearbyPointOfInterest] {
        var names = Set<String>()
        return Array(
            points.sorted { $0.distance(from: coordinate) < $1.distance(from: coordinate) }
                .filter { names.insert($0.name).inserted }
                .prefix(limit)
        )
    }

    var categoryTitle: String? {
        guard let categoryRawValue else { return nil }
        let words = categoryRawValue
            .replacing("MKPOICategory", with: "")
            .replacing(/([a-z])([A-Z])/) { "\($0.1) \($0.2)" }
        return words.isEmpty ? nil : words
    }

    var symbolName: String {
        guard let categoryRawValue else { return "mappin.and.ellipse" }
        switch MKPointOfInterestCategory(rawValue: categoryRawValue) {
        case .restaurant: return "fork.knife"
        case .cafe, .bakery: return "cup.and.saucer.fill"
        case .brewery, .winery, .nightlife, .distillery: return "wineglass.fill"
        case .foodMarket, .store: return "bag.fill"
        case .hotel: return "bed.double.fill"
        case .park, .nationalPark, .campground, .hiking: return "tree.fill"
        case .beach: return "beach.umbrella.fill"
        case .museum, .castle, .fortress, .landmark, .nationalMonument: return "building.columns.fill"
        case .theater, .movieTheater, .musicVenue: return "theatermasks.fill"
        case .library, .school, .university: return "book.fill"
        case .hospital, .pharmacy: return "cross.case.fill"
        case .fitnessCenter, .stadium: return "figure.run"
        case .gasStation: return "fuelpump.fill"
        case .airport: return "airplane"
        default: return "mappin.and.ellipse"
        }
    }
}

/// What a timeline row may say about the surroundings of a stay.
struct StayPointOfInterestSuggestion: Equatable, Sendable {
    let pointOfInterest: NearbyPointOfInterest
    /// False when several places are plausible; the row then says "Near …".
    let isUnambiguous: Bool
}

/// The coordinates of a stay that is eligible for a point-of-interest lookup.
struct StayPointOfInterestQuery: Hashable, Sendable {
    static let minimumStay: TimeInterval = 10 * 60
    static let maximumAccuracy: CLLocationAccuracy = 200

    let latitude: Double
    let longitude: Double
    let accuracy: CLLocationAccuracy

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// Nil for short stays, named visits and anything at a Regular Place, so
    /// those coordinates are never sent to Apple Maps.
    init?(place: TimelinePlaceSnapshot, regularPlaces: [RegularPlaceDefinitionDTO], now: Date = .now) {
        guard (place.departureDate ?? now).timeIntervalSince(place.arrivalDate) >= Self.minimumStay,
              (place.userLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              place.regularPlaceID == nil,
              (place.regularPlaceName ?? "").isEmpty,
              CLLocationCoordinate2DIsValid(place.coordinate),
              place.horizontalAccuracy.isFinite,
              place.horizontalAccuracy <= Self.maximumAccuracy else { return nil }
        let accuracy = max(place.horizontalAccuracy, 0)
        let location = CLLocation(latitude: place.latitude, longitude: place.longitude)
        guard !regularPlaces.contains(where: {
            location.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude))
                <= max($0.radiusMeters, 0) + accuracy
        }) else { return nil }
        latitude = place.latitude
        longitude = place.longitude
        self.accuracy = accuracy
    }

    /// Airport grounds are far larger than the lookup radius, so a known airport
    /// nearby wins over whichever shop or lift happens to be closest.
    static let airportRadius: CLLocationDistance = 2_000

    func suggestion(from candidates: [NearbyPointOfInterest]) -> StayPointOfInterestSuggestion? {
        if let airport = BundledAirportDatabase.make()
            .candidates(near: FlightCoordinate(coordinate), within: Self.airportRadius).first {
            return StayPointOfInterestSuggestion(
                pointOfInterest: NearbyPointOfInterest(
                    name: airport.name, categoryRawValue: "MKPOICategoryAirport",
                    latitude: airport.coordinate.latitude, longitude: airport.coordinate.longitude
                ),
                isUnambiguous: true
            )
        }
        let radius = min(120, max(60, accuracy + 30))
        let ranked = candidates
            .map { (point: $0, distance: $0.distance(from: coordinate)) }
            .filter { $0.distance <= radius }
            .sorted { $0.distance < $1.distance }
        guard let nearest = ranked.first else { return nil }
        let runnerUp = ranked.first { $0.point.name != nearest.point.name }
        let isUnambiguous = nearest.distance <= 50
            && runnerUp.map { $0.distance - nearest.distance >= 35 } ?? true
        return StayPointOfInterestSuggestion(pointOfInterest: nearest.point, isUnambiguous: isUnambiguous)
    }
}

/// Throttled Apple Maps point-of-interest lookups with a bounded, device-local cache.
actor NearbyPointOfInterestLookup {
    /// An empty array is a completed lookup without results, nil a failed one.
    typealias Search = @Sendable (CLLocationCoordinate2D) async -> [NearbyPointOfInterest]?

    static let shared = NearbyPointOfInterestLookup(
        fileURL: URL.cachesDirectory.appending(path: "NearbyPointsOfInterest.json")
    )

    static let searchRadius: CLLocationDistance = 250
    static let resultLifetime: TimeInterval = 90 * 24 * 60 * 60
    static let emptyResultLifetime: TimeInterval = 7 * 24 * 60 * 60
    private static let maximumPointsPerArea = 25

    private struct Entry: Codable {
        let fetchedAt: Date
        let points: [NearbyPointOfInterest]
    }

    private let search: Search
    private let now: @Sendable () -> Date
    private let fileURL: URL?
    private let maximumAreas: Int
    private let requestInterval: TimeInterval
    private var cache: [String: Entry]?
    private var lastRequest = Date.distantPast

    init(
        fileURL: URL?,
        maximumAreas: Int = 500,
        requestInterval: TimeInterval = 1.5,
        now: @escaping @Sendable () -> Date = { .now },
        search: @escaping Search = { await NearbyPointOfInterestLookup.mapKitSearch(near: $0) }
    ) {
        self.fileURL = fileURL
        self.maximumAreas = maximumAreas
        self.requestInterval = requestInterval
        self.now = now
        self.search = search
    }

    /// Points of interest around `coordinate`, or nil if they could not be looked up.
    func pointsOfInterest(near coordinate: CLLocationCoordinate2D) async -> [NearbyPointOfInterest]? {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        let key = String(format: "%.4f|%.4f", coordinate.latitude, coordinate.longitude)
        while true {
            if let cached = cachedPoints(for: key) { return cached }
            let wait = requestInterval - now().timeIntervalSince(lastRequest)
            guard wait > 0 else { break }
            // Cancelled callers (scrolled-away rows) leave without using a slot.
            do { try await Task.sleep(for: .seconds(min(wait, requestInterval))) } catch { return nil }
        }
        guard !Task.isCancelled else { return nil }
        lastRequest = now()
        guard let found = await search(coordinate) else { return nil }
        let points = Array(
            found.sorted { $0.distance(from: coordinate) < $1.distance(from: coordinate) }
                .prefix(Self.maximumPointsPerArea)
        )
        store(points, for: key)
        return points
    }

    private func cachedPoints(for key: String) -> [NearbyPointOfInterest]? {
        if cache == nil {
            cache = fileURL
                .flatMap { try? Data(contentsOf: $0) }
                .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        }
        guard let entry = cache?[key] else { return nil }
        let lifetime = entry.points.isEmpty ? Self.emptyResultLifetime : Self.resultLifetime
        guard now().timeIntervalSince(entry.fetchedAt) < lifetime else {
            cache?[key] = nil
            return nil
        }
        return entry.points
    }

    private func store(_ points: [NearbyPointOfInterest], for key: String) {
        var entries = cache ?? [:]
        entries[key] = Entry(fetchedAt: now(), points: points)
        while entries.count > maximumAreas,
              let oldest = entries.min(by: { $0.value.fetchedAt < $1.value.fetchedAt }) {
            entries[oldest.key] = nil
        }
        cache = entries
        if let fileURL, let data = try? JSONEncoder().encode(entries) {
            // Only a cache: if the write fails, the area is looked up again later.
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    @MainActor
    static func mapKitSearch(near coordinate: CLLocationCoordinate2D) async -> [NearbyPointOfInterest]? {
        let request = MKLocalPointsOfInterestRequest(center: coordinate, radius: searchRadius)
        request.pointOfInterestFilter = MKPointOfInterestFilter(
            excluding: [.atm, .evCharger, .mailbox, .parking, .publicTransport, .restroom]
        )
        do {
            let items = try await MKLocalSearch(request: request).start().mapItems
            return items.compactMap { item in
                guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { return nil }
                return NearbyPointOfInterest(
                    name: name,
                    categoryRawValue: item.pointOfInterestCategory?.rawValue,
                    latitude: item.location.coordinate.latitude,
                    longitude: item.location.coordinate.longitude
                )
            }
        } catch let error as MKError where error.code == .placemarkNotFound {
            // MapKit reports a completed search without results this way.
            return []
        } catch {
            return nil
        }
    }
}

enum TransportMode: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case stationary
    case walking
    case running
    case swimming
    case cycling
    case automotive
    case motorcycle
    case train
    case plane
    case boat
    case unknown

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stationary: return "Stationary"
        case .walking: return "Walking"
        case .running: return "Running"
        case .swimming: return "Swimming"
        case .cycling: return "Cycling"
        case .automotive: return "Automotive"
        case .motorcycle: return "Motorcycle"
        case .train: return "Train"
        case .plane: return "Plane"
        case .boat: return "Boat"
        case .unknown: return "Unknown"
        }
    }

    var symbolName: String {
        switch self {
        case .stationary: return "pause.circle.fill"
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .swimming: return "figure.pool.swim"
        case .cycling: return "figure.outdoor.cycle"
        case .automotive: return "car.fill"
        case .motorcycle: return "motorcycle.fill"
        case .train: return "tram.fill"
        case .plane: return "airplane"
        case .boat: return "ferry.fill"
        case .unknown: return "questionmark.circle"
        }
    }
}

enum TransportModeConfidence: String, Sendable {
    case weak
    case supported
}

enum TransportModeProvenance: String, Codable, CaseIterable, Sendable {
    case automatic
    case manual
    case imported
    case healthWorkout
}

enum LocationSampleSource: String, Codable, CaseIterable {
    case visit
    case significantChange
    case manualPreciseCapture
    case routeTracking
    case watchRouteTracking
    case fileRouteImport
    case watchSignificantChange
    case healthWorkoutRoute
    case launchBackfill
    case timelineOpen
    case authorizationGrant
}

enum VisitPlaceProvenance: String, Codable, CaseIterable, Sendable {
    case moves
    case applePhotos
    /// Approximate dwell supported by recorded observations, not a CLVisit.
    case inferredLocationSamples
}

extension LocationSampleSource {
    var displayName: String {
        switch self {
        case .visit: "Visit fix"
        case .significantChange: "Background location fix"
        case .manualPreciseCapture: "Manual precise fix"
        case .routeTracking: "Real Route Tracking fix"
        case .watchRouteTracking: "Watch Route Tracking fix"
        case .fileRouteImport: "Imported route point"
        case .watchSignificantChange: "Watch background fix"
        case .healthWorkoutRoute: "Health workout point"
        case .launchBackfill: "Launch backfill fix"
        case .timelineOpen: "Timeline open fix"
        case .authorizationGrant: "Authorization backfill fix"
        }
    }

    var isOSLocationFix: Bool {
        switch self {
        case .visit, .significantChange, .manualPreciseCapture, .routeTracking, .watchRouteTracking,
             .watchSignificantChange, .launchBackfill, .timelineOpen, .authorizationGrant:
            return true
        case .fileRouteImport, .healthWorkoutRoute:
            return false
        }
    }

    var priority: Int {
        switch self {
        case .fileRouteImport: return 7
        case .watchRouteTracking: return 6
        case .healthWorkoutRoute: return 5
        case .routeTracking: return 4
        case .visit: return 3
        case .watchSignificantChange: return 2
        case .significantChange: return 2
        case .manualPreciseCapture: return 3
        case .authorizationGrant: return 1
        case .launchBackfill: return 0
        case .timelineOpen: return 0
        }
    }

    var isRouteTrack: Bool {
        switch self {
        case .routeTracking, .watchRouteTracking, .healthWorkoutRoute, .fileRouteImport:
            return true
        case .visit, .significantChange, .manualPreciseCapture, .watchSignificantChange, .launchBackfill, .timelineOpen, .authorizationGrant:
            return false
        }
    }

    var preservesRouteResolution: Bool {
        switch self {
        case .healthWorkoutRoute, .watchRouteTracking, .fileRouteImport:
            return true
        case .routeTracking, .visit, .significantChange, .manualPreciseCapture, .watchSignificantChange, .launchBackfill, .timelineOpen, .authorizationGrant:
            return false
        }
    }
}

extension Array where Element == LocationSample {
    var preferredRouteDisplaySamples: [LocationSample] {
        RouteDisplaySamples.preferred(self, source: \.source, timestamp: \.timestamp)
    }
}

enum RouteDisplaySamples {
    /// The length from which a hop in a tracked move was not recorded and may follow roads or
    /// paths. `nil` when live tracking covered the whole move, so its shape must not change.
    static func trackGapDistance<Sample>(
        _ samples: [Sample],
        mode: TransportMode,
        source: (Sample) -> LocationSampleSource,
        timestamp: (Sample) -> Date,
        coordinate: (Sample) -> CLLocationCoordinate2D
    ) -> CLLocationDistance? {
        let tracks = samples.lazy.map(source).filter(\.isRouteTrack)
        guard mode != .train, !tracks.isEmpty,
              tracks.allSatisfy({ [.routeTracking, .watchRouteTracking].contains($0) }) else { return nil }
        let displayed = preferred(samples, source: source, timestamp: timestamp)
        let isPartlyTracked = displayed.contains { !source($0).isRouteTrack }
        guard mode == .walking || mode == .running else { return isPartlyTracked ? 500 : nil }

        // On foot a short hop can already cut across blocks, so time tells whether it was recorded.
        // Thinned tracks (`RawDataRetention.shapePoints`) keep hops within 250 m and four minutes.
        var hasGap = isPartlyTracked
        var longestRecordedHop: CLLocationDistance = 0
        let ordered = displayed.sorted { timestamp($0) < timestamp($1) }
        for (from, to) in zip(ordered, ordered.dropFirst()) where source(from).isRouteTrack && source(to).isRouteTrack {
            let distance = RouteCoordinateOps.distanceMeters(from: coordinate(from), to: coordinate(to))
            if timestamp(to).timeIntervalSince(timestamp(from)) <= 4 * 60 {
                longestRecordedHop = max(longestRecordedHop, distance)
            } else if distance >= 50 {
                hasGap = true
            }
        }
        // The margin covers points that are merged with a neighbour before drawing.
        return hasGap ? min(max(longestRecordedHop + 10, 50), 260) : nil
    }

    /// Bounds a move for the map. Ordinary fixes always stay: they may be the only evidence of
    /// the part that was not tracked, and thinning by position would drop most of them.
    static func capped<Sample>(
        _ samples: [Sample],
        limit: Int,
        source: (Sample) -> LocationSampleSource,
        timestamp: (Sample) -> Date
    ) -> [Sample] {
        guard limit > 1, samples.count > limit else { return samples }
        func thinned(_ values: [Sample], to count: Int) -> [Sample] {
            guard count > 1, values.count > count else { return values }
            let ordered = values.sorted { timestamp($0) < timestamp($1) }
            let step = Double(ordered.count - 1) / Double(count - 1)
            return (0..<count).map { ordered[Int((Double($0) * step).rounded())] }
        }
        let ordinary = samples.filter { !source($0).isRouteTrack }
        guard ordinary.count <= limit / 2 else { return thinned(samples, to: limit) }
        return ordinary + thinned(samples.filter { source($0).isRouteTrack }, to: limit - ordinary.count)
    }

    /// Detailed tracks replace the ordinary fixes recorded at the same time. Live tracking may
    /// cover only part of a move, so ordinary fixes from the rest of it stay: a single tracking
    /// fix at the end of a drive must not hide the drive.
    static func preferred<Sample>(
        _ samples: [Sample],
        source: (Sample) -> LocationSampleSource,
        timestamp: (Sample) -> Date
    ) -> [Sample] {
        let tracks = samples.filter { source($0).isRouteTrack }
        guard !tracks.isEmpty else { return samples }
        // Imported and workout routes are complete recordings.
        guard tracks.allSatisfy({ [.routeTracking, .watchRouteTracking].contains(source($0)) }) else { return tracks }

        let trackDates = tracks.map(timestamp).sorted()
        return samples.filter { sample in
            if source(sample).isRouteTrack { return true }
            let date = timestamp(sample)
            var lower = 0, upper = trackDates.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if trackDates[middle] < date { lower = middle + 1 } else { upper = middle }
            }
            let sincePrevious = lower > 0 ? date.timeIntervalSince(trackDates[lower - 1]) : .infinity
            let untilNext = lower < trackDates.count ? trackDates[lower].timeIntervalSince(date) : .infinity
            return min(sincePrevious, untilNext) > 60 && sincePrevious + untilNext > 5 * 60
        }
    }
}

@Model
final class DayTimeline {
    // An index change alone does not alter the model's version hash, so existing
    // stores would silently stay unindexed. Each indexed model therefore carries
    // a `hashModifier`; change it whenever that model's indexes change.
    #Index<DayTimeline>([\.dayKey], [\.dayStart])
    @Attribute(hashModifier: "indexed")
    var dayKey: String = ""
    var dayStart: Date = Date.now
    var createdAt: Date = Date.now

    @Relationship(deleteRule: .cascade, originalName: "places", inverse: \VisitPlace.dayTimeline)
    var placesStorage: [VisitPlace]? = nil

    @Relationship(deleteRule: .cascade, originalName: "moves", inverse: \MoveSegment.dayTimeline)
    var movesStorage: [MoveSegment]? = nil

    @Relationship(deleteRule: .cascade, originalName: "samples", inverse: \LocationSample.dayTimeline)
    var samplesStorage: [LocationSample]? = nil

    var places: [VisitPlace] {
        get { placesStorage ?? [] }
        set { placesStorage = newValue }
    }

    var moves: [MoveSegment] {
        get { movesStorage ?? [] }
        set { movesStorage = newValue }
    }

    var samples: [LocationSample] {
        get { samplesStorage ?? [] }
        set { samplesStorage = newValue }
    }

    var uniqueLocationKeys: Set<String> {
        Set(places.map(\.locationKey))
    }

    var uniqueLocationCount: Int {
        uniqueLocationKeys.count
    }

    init(dayStart: Date) {
        let start = Calendar.current.startOfDay(for: dayStart)
        self.dayStart = start
        self.dayKey = DayTimeline.makeDayKey(for: start)
        self.createdAt = .now
    }

    static func makeDayKey(for date: Date) -> String {
        dayKeyFormatter.string(from: Calendar.current.startOfDay(for: date))
    }

    private static let dayKeyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // Follows the device while traveling, like `Calendar.current` does.
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
}

/// A lightweight CloudKit-synced presence record for a Moves installation.
/// It contains no location data and lets another iPhone discover that this is
/// a multi-device account before either device starts recording a trip.
@Model
final class MovesDeviceProfile {
    var deviceIdentifier: String = ""
    var displayName: String = ""
    var lastSeenAt: Date = Date.now

    init(deviceIdentifier: String, displayName: String) {
        self.deviceIdentifier = deviceIdentifier
        self.displayName = displayName
        self.lastSeenAt = .now
    }
}

extension DayTimeline {
    var hasRecordedActivity: Bool {
        !places.isEmpty || !moves.isEmpty || !samples.isEmpty
    }

    /// The last known place from an earlier day, used when nothing was recorded on this day
    /// (for example when the user never left home) so the day still shows where they were.
    var carriedOverPlace: VisitPlace? {
        guard !hasRecordedActivity, let modelContext else { return nil }

        let start = dayStart
        var descriptor = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { place in
                place.arrivalDate < start
            },
            sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .reverse)]
        )
        descriptor.fetchLimit = 1

        return try? modelContext.fetch(descriptor).first
    }

    /// Places to render for this day, falling back to the carried over place on quiet days.
    var displayPlaces: [VisitPlace] {
        places.isEmpty ? [carriedOverPlace].compactMap { $0 } : places
    }
}

// MARK: - Time zones
//
// Day keys and stored relationships stay as recorded. Everything here is a
// presentation projection over absolute instants.

extension DayTimeline {
    /// The calendar date this row stands for, at noon in the current zone.
    /// `dayStart` is midnight where it was recorded, so formatting it directly
    /// can show the neighboring date after traveling.
    var displayDate: Date {
        TimelineDayProjection.midnight(dayKey: dayKey, in: .current)?.addingTimeInterval(12 * 60 * 60) ?? dayStart
    }
}

/// "From this instant on, the person was in this zone."
struct TimelineZoneFix: Sendable, Equatable {
    let since: Date
    let zone: TimeZone
}

/// Travel facts about one calendar date whose zone changed.
struct TimelineDayTravel: Sendable, Equatable {
    let duration: TimeInterval
    /// Positive when clocks moved forward (eastward).
    let offsetChange: TimeInterval
    let startZoneIdentifier: String
    let endZoneIdentifier: String
    var startLatitude: Double?
    var startLongitude: Double?
    var endLatitude: Double?
    var endLongitude: Double?
    /// `yyyy-MM-dd` dates that never happened for the traveler.
    var skippedDayKeys: [String] = []
}

enum TimelineDayProjection {
    static func midnight(dayKey: String, addingDays days: Int = 0, in zone: TimeZone) -> Date? {
        let parts = dayKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2] + days))
    }

    static func dayKey(for date: Date, in zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The last instant at which the traveler's local date was still earlier
    /// than the requested one. `fixes` must be sorted and not empty.
    private static func boundary(dayKey: String, addingDays days: Int, fixes: [TimelineZoneFix]) -> Date? {
        var result: Date?
        for (index, fix) in fixes.enumerated() {
            guard let midnight = midnight(dayKey: dayKey, addingDays: days, in: fix.zone) else { return nil }
            guard index == 0 || fix.since < midnight else { continue }
            let next = index + 1 < fixes.count ? fixes[index + 1].since : .distantFuture
            let candidate = min(next, midnight)
            result = result.map { max($0, candidate) } ?? candidate
        }
        return result
    }

    /// The absolute interval covered by one calendar date: 33 hours flying
    /// west, 15 flying east. Consecutive dates never overlap or leave gaps.
    /// Nil when no zone is known or the date was skipped entirely.
    static func window(dayKey: String, fixes: [TimelineZoneFix]) -> DateInterval? {
        let sorted = fixes.sorted { $0.since < $1.since }
        guard !sorted.isEmpty,
              let start = boundary(dayKey: dayKey, addingDays: 0, fixes: sorted),
              let end = boundary(dayKey: dayKey, addingDays: 1, fixes: sorted),
              end.timeIntervalSince(start) >= 60 * 60 else { return nil }
        return DateInterval(start: start, end: end)
    }

    /// Dates jumped over by a leg that crossed the date line westward.
    static func skippedDayKeys(departure: Date, from: TimeZone, arrival: Date, to: TimeZone) -> [String] {
        guard to.secondsFromGMT(for: arrival) - from.secondsFromGMT(for: departure) >= 12 * 60 * 60 else { return [] }
        let first = dayKey(for: departure, in: from)
        let last = dayKey(for: arrival, in: to)
        guard let gmt = TimeZone(identifier: "GMT") else { return [] }
        var result: [String] = []
        for offset in 1...3 {
            guard let date = midnight(dayKey: first, addingDays: offset, in: gmt) else { break }
            let key = dayKey(for: date, in: gmt)
            guard key < last else { break }
            result.append(key)
        }
        return result
    }
}

/// The optional fixed zone for showing days. Nil is automatic: every entry in
/// the local time of where it happened.
enum TimelineDisplayZone {
    static let storageKey = "Moves.timelineDisplayTimeZone"

    static var fixed: TimeZone? {
        TimelineTimeZones.zone(UserDefaults.standard.string(forKey: storageKey))
    }

    /// Saved day presentations are only reusable for the same zone choice.
    static var archiveIdentifier: String {
        let device = Calendar.autoupdatingCurrent.timeZone.identifier
        return fixed.map { "\(device)|\($0.identifier)" } ?? device
    }

    /// The calendar date in the fixed zone, when one is chosen.
    static func window(dayKey: String, zone: TimeZone? = fixed) -> DateInterval? {
        zone.flatMap { TimelineDayProjection.window(dayKey: dayKey, fixes: [TimelineZoneFix(since: .distantPast, zone: $0)]) }
    }
}

enum TimelineTimeZones {
    /// The zone in which to show a time recorded at a place.
    static func displayZone(_ identifier: String?) -> TimeZone {
        TimelineDisplayZone.fixed ?? zone(identifier) ?? .current
    }

    static func zone(_ identifier: String?) -> TimeZone? {
        identifier.flatMap { TimeZone(identifier: $0) }
    }

    static func time(_ date: Date, in zone: TimeZone, seconds: Bool = false) -> String {
        var style = Date.FormatStyle(date: .omitted, time: seconds ? .standard : .shortened)
        style.timeZone = zone
        return date.formatted(style)
    }

    static func label(_ zone: TimeZone, at date: Date) -> String {
        zone.abbreviation(for: date) ?? zone.identifier
    }

    static func differs(_ lhs: TimeZone, _ rhs: TimeZone, at date: Date) -> Bool {
        lhs.secondsFromGMT(for: date) != rhs.secondsFromGMT(for: date)
    }

    /// Gives every row a zone: its own when known, otherwise the zone of the
    /// row before it, then of the row after it, then the device's.
    static func fill(_ rows: [(start: TimeZone?, end: TimeZone?)], device: TimeZone) -> [(start: TimeZone, end: TimeZone)] {
        var following = [TimeZone?](repeating: nil, count: rows.count)
        var next: TimeZone?
        for index in rows.indices.reversed() {
            following[index] = next
            next = rows[index].start ?? rows[index].end ?? next
        }
        var previous: TimeZone?
        return rows.indices.map { index in
            let row = rows[index]
            let start = row.start ?? previous ?? row.end ?? following[index] ?? device
            let end = row.end ?? following[index] ?? start
            previous = end
            return (start, end)
        }
    }

    /// "33 h · Munich → San Diego, −9 h"
    static func travelLabel(_ travel: TimelineDayTravel, from: String, to: String) -> String {
        let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
        let hours = (travel.duration / 3600).formatted(style)
        let change = (abs(travel.offsetChange) / 3600).formatted(style)
        let sign = travel.offsetChange < 0 ? "−" : "+"
        return String(localized: "\(hours) h · \(from) → \(to), \(sign)\(change) h")
    }

    static func fallbackPlaceName(_ identifier: String) -> String {
        (identifier.split(separator: "/").last.map(String.init) ?? identifier).replacing("_", with: " ")
    }
}

struct PlaceTimeZoneInfo: Codable, Sendable, Equatable {
    let timeZoneIdentifier: String
    let locality: String?
}

/// Reverse geocodes the zone of a coordinate. Cached on device, one request at
/// a time and spaced out, and quiet for a minute after a failure.
actor PlaceTimeZoneLookup {
    typealias Geocode = @Sendable (CLLocationCoordinate2D) async throws -> PlaceTimeZoneInfo?

    static let shared = PlaceTimeZoneLookup()

    private static let cacheKey = "Moves.placeTimeZones.v1"
    private let geocode: Geocode
    private let interval: TimeInterval
    private let defaults: UserDefaults
    private var cache: [String: PlaceTimeZoneInfo]
    private var unanswered: Set<String> = []
    private var nextRequest = Date.distantPast
    private var retryAfter = Date.distantPast

    init(interval: TimeInterval = 1.5, defaults: UserDefaults = .standard, geocode: Geocode? = nil) {
        self.interval = interval
        self.defaults = defaults
        self.geocode = geocode ?? { coordinate in
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            guard let request = MKReverseGeocodingRequest(location: location),
                  let item = try await request.mapItems.first,
                  let zone = item.timeZone else { return nil }
            return PlaceTimeZoneInfo(timeZoneIdentifier: zone.identifier,
                                     locality: item.addressRepresentations?.cityName)
        }
        cache = defaults.data(forKey: Self.cacheKey)
            .flatMap { try? JSONDecoder().decode([String: PlaceTimeZoneInfo].self, from: $0) } ?? [:]
    }

    func info(for coordinate: CLLocationCoordinate2D) async -> PlaceTimeZoneInfo? {
        guard CLLocationCoordinate2DIsValid(coordinate) else { return nil }
        let key = String(format: "%.2f|%.2f", coordinate.latitude, coordinate.longitude)
        if let cached = cache[key] { return cached }
        guard !unanswered.contains(key), Date.now >= retryAfter else { return nil }
        let slot = max(nextRequest, .now)
        nextRequest = slot.addingTimeInterval(interval)
        if slot > .now {
            try? await Task.sleep(for: .seconds(slot.timeIntervalSinceNow))
        }
        guard !Task.isCancelled, Date.now >= retryAfter else { return nil }
        if let cached = cache[key] { return cached }
        do {
            guard let result = try await geocode(coordinate) else {
                unanswered.insert(key)
                return nil
            }
            cache[key] = result
            if let data = try? JSONEncoder().encode(cache) { defaults.set(data, forKey: Self.cacheKey) }
            return result
        } catch {
            retryAfter = Date.now.addingTimeInterval(60)
            return nil
        }
    }
}

@MainActor
enum PlaceTimeZoneBackfill {
    /// Fills the zone of places around one day that do not have one yet.
    /// Returns true when something was stored.
    static func fill(
        around dayStart: Date,
        in context: ModelContext,
        lookup: PlaceTimeZoneLookup = .shared,
        limit: Int = 40
    ) async -> Bool {
        let lower = dayStart.addingTimeInterval(-2 * 24 * 60 * 60)
        let upper = dayStart.addingTimeInterval(3 * 24 * 60 * 60)
        var nearby = FetchDescriptor<VisitPlace>(
            predicate: #Predicate {
                $0.timeZoneIdentifier == nil && $0.arrivalDate >= lower && $0.arrivalDate < upper
            },
            sortBy: [SortDescriptor(\.arrivalDate)]
        )
        nearby.fetchLimit = limit
        // The place carried into a quiet day can be much older.
        var carried = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { $0.arrivalDate < lower },
            sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
        )
        carried.fetchLimit = 1
        let candidates = ((try? context.fetch(carried)) ?? []).filter { $0.timeZoneIdentifier == nil }
            + ((try? context.fetch(nearby)) ?? [])
        let pending = candidates.map { (id: $0.id, coordinate: $0.coordinate) }

        var resolved: [UUID: String] = [:]
        for item in pending {
            guard !Task.isCancelled else { break }
            if let info = await lookup.info(for: item.coordinate) {
                resolved[item.id] = info.timeZoneIdentifier
            }
        }
        var changed = false
        for (id, identifier) in resolved {
            var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == id })
            descriptor.fetchLimit = 1
            guard let place = try? context.fetch(descriptor).first, place.timeZoneIdentifier == nil else { continue }
            place.timeZoneIdentifier = identifier
            changed = true
        }
        guard changed else { return false }
        do {
            try context.save()
            return true
        } catch {
            return false
        }
    }
}

struct FlightMergePlan: Sendable, Equatable {
    let sourceMoveIDs: [UUID]
    let orderedSourceMoveIDs: [UUID]
    let startDate: Date
    let endDate: Date
    let departureDayKey: String
    let removableIntermediatePlaceIDs: [UUID]
    let preservedIntermediatePlaceIDs: [UUID]

    var gapCount: Int { max(orderedSourceMoveIDs.count - 1, 0) }
}

enum FlightMergeError: LocalizedError, Equatable {
    case requiresAtLeastTwoMoves
    case missingMove(UUID)
    case moveHasInvalidInterval(UUID)
    case movesBelongToDifferentDevices
    case planDoesNotMatchCurrentStore

    var errorDescription: String? {
        switch self {
        case .requiresAtLeastTwoMoves:
            return "Select at least two move fragments."
        case .missingMove(let id):
            return "Move \(id.uuidString) is no longer available."
        case .moveHasInvalidInterval(let id):
            return "Move \(id.uuidString) has an invalid time interval."
        case .movesBelongToDifferentDevices:
            return "Flight fragments from different devices cannot be merged."
        case .planDoesNotMatchCurrentStore:
            return "The selected flight fragments changed before the merge was committed."
        }
    }
}

extension ModelContext {
    /// One record by its stable ID, without reading the rest of the table.
    func existingPlace(id: UUID) -> VisitPlace? {
        var descriptor = FetchDescriptor<VisitPlace>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? fetch(descriptor).first
    }

    /// Prefers the copy that holds data while a day still exists twice.
    func existingDay(key: String) -> DayTimeline? {
        let days = (try? fetch(FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == key }))) ?? []
        return days.first(where: \.hasRecordedActivity) ?? days.first
    }

    func existingMove(id: UUID) -> MoveSegment? {
        var descriptor = FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? fetch(descriptor).first
    }
}

/// Flight-specific merge semantics live beside the model/repository layer. The
/// generic same-day place deletion rules remain intentionally unchanged.
@MainActor
final class FlightMergeService {
    private let modelContext: ModelContext

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func validate(moveIDs: [UUID]) throws -> FlightMergePlan {
        let uniqueIDs = Array(Set(moveIDs))
        guard uniqueIDs.count >= 2 else { throw FlightMergeError.requiresAtLeastTwoMoves }

        let moves = try modelContext.fetch(FetchDescriptor<MoveSegment>(
            predicate: #Predicate { uniqueIDs.contains($0.id) }
        ))
        guard moves.count == uniqueIDs.count else {
            let missing = uniqueIDs.first { id in !moves.contains { $0.id == id } } ?? uniqueIDs[0]
            throw FlightMergeError.missingMove(missing)
        }

        guard moves.allSatisfy({ $0.endDate >= $0.startDate }) else {
            let invalid = moves.first(where: { $0.endDate < $0.startDate })!
            throw FlightMergeError.moveHasInvalidInterval(invalid.id)
        }

        let deviceIDs = Set(moves.map(\.deviceIdentifier).filter { !$0.isEmpty })
        guard deviceIDs.count <= 1 else { throw FlightMergeError.movesBelongToDifferentDevices }

        let ordered = moves.sorted {
            if $0.timelineStartDate != $1.timelineStartDate {
                return $0.timelineStartDate < $1.timelineStartDate
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        let startDate = ordered.map(\.timelineStartDate).min() ?? ordered[0].startDate
        let endDate = ordered.map(\.endDate).max() ?? ordered[0].endDate

        var removable: [UUID] = []
        var preserved: [UUID] = []
        for pair in zip(ordered, ordered.dropFirst()) {
            guard let place = pair.0.endPlace,
                  pair.1.startPlace?.id == place.id else { continue }

            if Self.canConsumeIntermediatePlace(place, selectedMoves: ordered) {
                removable.append(place.id)
            } else {
                preserved.append(place.id)
            }
        }

        return FlightMergePlan(
            sourceMoveIDs: uniqueIDs.sorted { $0.uuidString < $1.uuidString },
            orderedSourceMoveIDs: ordered.map(\.id),
            startDate: startDate,
            endDate: endDate,
            departureDayKey: DayTimeline.makeDayKey(for: startDate),
            removableIntermediatePlaceIDs: removable,
            preservedIntermediatePlaceIDs: preserved
        )
    }

    @discardableResult
    func merge(moveIDs: [UUID]) throws -> UUID {
        let plan = try validate(moveIDs: moveIDs)
        return try merge(plan)
    }

    @discardableResult
    func merge(_ plan: FlightMergePlan) throws -> UUID {
        do {
            let sourceIDs = plan.orderedSourceMoveIDs
            let selected = try modelContext.fetch(FetchDescriptor<MoveSegment>(
                predicate: #Predicate { sourceIDs.contains($0.id) }
            ))
            guard selected.count == plan.orderedSourceMoveIDs.count else {
                throw FlightMergeError.planDoesNotMatchCurrentStore
            }

            let ordered = plan.orderedSourceMoveIDs.compactMap { id in selected.first { $0.id == id } }
            guard ordered.count >= 2,
                  let first = ordered.first,
                  let last = ordered.last else {
                throw FlightMergeError.planDoesNotMatchCurrentStore
            }

            let startDate = ordered.map(\.timelineStartDate).min() ?? plan.startDate
            let endDate = ordered.map(\.endDate).max() ?? plan.endDate
            guard endDate >= startDate else { throw FlightMergeError.planDoesNotMatchCurrentStore }

            var recordedRoute: [CLLocationCoordinate2D] = []
            var allImportedLocations: [CLLocation] = []
            var comments: [String] = []
            var totalDistance = 0.0

            for move in ordered {
                let route = move.manualRouteCoordinates
                    ?? move.importedRouteCoordinates
                    ?? MoveRouteGeometry.rawCoordinates(for: move)
                let validRoute = RouteCoordinateOps.validCoordinates(route)
                RouteCoordinateOps.append(validRoute, to: &recordedRoute)
                totalDistance += Self.routeDistance(validRoute)

                if let imported = ImportedRoutePayloadCodec.decode(move.importedRouteData) {
                    allImportedLocations.append(contentsOf: imported.map(\.asLocation))
                }
                if let comment = move.comment?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !comment.isEmpty,
                   !comments.contains(comment) {
                    comments.append(comment)
                }

                for sample in move.samples {
                    sample.moveSegment = first
                }
            }

            first.startDate = startDate
            first.endDate = endDate
            first.setTransportMode(.plane, provenance: .manual)
            first.startPlace = ordered.first?.startPlace
            first.endPlace = last.endPlace
            first.dayTimeline = try timeline(for: startDate)
            first.stepCount = nil
            first.comment = comments.isEmpty ? nil : comments.joined(separator: "\n\n")
            first.dedupeKey = "flight-merge|\(first.startPlace?.id.uuidString ?? "unknown")|\(first.endPlace?.id.uuidString ?? "unknown")|\(startDate.timeIntervalSince1970)|\(endDate.timeIntervalSince1970)"
            first.clearCachedRouteCoordinates()
            first.routeCacheSignature = nil
            first.routeCacheCoordinatesData = nil
            let endpointDistance: CLLocationDistance
            if let startCoordinate = first.startPlace?.coordinate,
               let endCoordinate = first.endPlace?.coordinate {
                endpointDistance = RouteCoordinateOps.distanceMeters(from: startCoordinate, to: endCoordinate)
            } else {
                endpointDistance = 0
            }
            first.distanceMeters = max(totalDistance, endpointDistance)

            if recordedRoute.count > 1, ordered.contains(where: { $0.hasManualRouteCoordinates }) {
                first.storeManualRouteCoordinates(recordedRoute)
            } else {
                first.clearManualRouteCoordinates()
            }
            if !allImportedLocations.isEmpty {
                first.importedRouteData = ImportedRoutePayloadCodec.encode(allImportedLocations.sorted { $0.timestamp < $1.timestamp })
            }

            for source in ordered.dropFirst() {
                modelContext.delete(source)
            }

            let removableIDs = Set(plan.removableIntermediatePlaceIDs)
            let placeIDs = Array(removableIDs)
            let places = try modelContext.fetch(FetchDescriptor<VisitPlace>(
                predicate: #Predicate { placeIDs.contains($0.id) }
            ))
            for place in places {
                place.incomingMoves = place.incomingMoves.filter { $0.id == first.id }
                place.outgoingMoves = place.outgoingMoves.filter { $0.id == first.id }
                modelContext.delete(place)
            }

            try modelContext.save()
            NotificationCenter.default.post(name: .movesMoveDataDidChange, object: first.id)
            return first.id
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    private func timeline(for date: Date) throws -> DayTimeline {
        let dayKey = DayTimeline.makeDayKey(for: date)
        var descriptor = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == dayKey })
        descriptor.fetchLimit = 1
        if let existing = try modelContext.fetch(descriptor).first {
            return existing
        }
        let timeline = DayTimeline(dayStart: date)
        modelContext.insert(timeline)
        return timeline
    }

    private static func canConsumeIntermediatePlace(_ place: VisitPlace, selectedMoves: [MoveSegment]) -> Bool {
        let selectedIDs = Set(selectedMoves.map(\.id))
        let hasMeaningfulContent = [place.userLabel, place.comment]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains { !$0.isEmpty }
            || !place.photoAssetIDs.isEmpty
            || place.provenance != .moves
        guard !hasMeaningfulContent else { return false }

        let incoming = place.incomingMoves.filter { selectedIDs.contains($0.id) }
        let outgoing = place.outgoingMoves.filter { selectedIDs.contains($0.id) }
        return incoming.count == 1 && outgoing.count == 1
            && place.incomingMoves.allSatisfy { selectedIDs.contains($0.id) }
            && place.outgoingMoves.allSatisfy { selectedIDs.contains($0.id) }
    }

    private static func routeDistance(_ coordinates: [CLLocationCoordinate2D]) -> CLLocationDistance {
        zip(coordinates, coordinates.dropFirst()).reduce(0) { partial, pair in
            partial + RouteCoordinateOps.distanceMeters(from: pair.0, to: pair.1)
        }
    }
}

struct AutomaticPlaneMaintenanceReport: Sendable, Equatable {
    let inspectedCount: Int
    let changedMoveIDs: [UUID]
    let checkpoint: String
}

/// A bounded, idempotent repair pass for planes created by the old sparse-speed
/// heuristic. It deliberately skips every move with explicit provenance.
@MainActor
final class AutomaticPlaneMaintenance {
    static let version = "automatic-plane-repair-v1"

    private let modelContext: ModelContext
    private let routeProber: TerrestrialRouteFeasibilityProber

    init(
        modelContext: ModelContext,
        routeProber: TerrestrialRouteFeasibilityProber = MapKitTerrestrialRouteProbe()
    ) {
        self.modelContext = modelContext
        self.routeProber = routeProber
    }

    func reEvaluateSuspiciousMoves(limit: Int = 64) async throws -> AutomaticPlaneMaintenanceReport {
        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in move.transportModeRawValue == "plane" },
            sortBy: [SortDescriptor(\MoveSegment.startDate, order: .forward)]
        )
        descriptor.fetchLimit = max(limit, 1)
        let candidates = try modelContext.fetch(descriptor).filter { move in
            move.transportModeProvenance == .automatic
                && !move.usesImportedRoute
                && !move.usesHealthWorkoutRoute
                && (move.timelineDuration < 60 || Self.directDistance(for: move) < 50_000)
        }

        var changed: [UUID] = []
        for move in candidates {
            guard let start = move.startPlace?.coordinate,
                  let end = move.endPlace?.coordinate else {
                move.setTransportMode(.unknown, provenance: .automatic)
                changed.append(move.id)
                continue
            }

            let distance = Self.directDistance(for: move)
            let evidence = await routeProber.probe(from: start, to: end, directDistance: distance)
            switch evidence {
            case .routeFound(let mode, _, _):
                move.setTransportMode(mode, provenance: .automatic)
                changed.append(move.id)
            case .confirmedNoRoute:
                break
            case .unavailableOrTransientFailure, .notChecked:
                move.setTransportMode(.unknown, provenance: .automatic)
                changed.append(move.id)
            }
        }

        if !changed.isEmpty {
            try modelContext.save()
            NotificationCenter.default.post(name: .movesMoveDataDidChange, object: nil)
        }
        return AutomaticPlaneMaintenanceReport(
            inspectedCount: candidates.count,
            changedMoveIDs: changed,
            checkpoint: Self.version
        )
    }

    private static func directDistance(for move: MoveSegment) -> CLLocationDistance {
        guard let start = move.startPlace?.coordinate,
              let end = move.endPlace?.coordinate else { return 0 }
        return RouteCoordinateOps.distanceMeters(from: start, to: end)
    }
}

@MainActor
enum TimelineDeletion {
    static func delete(place: VisitPlace, in context: ModelContext, undoManager: UndoManager?) throws {
        try delete(place: place, mergeAdjacentRoutes: false, in: context, undoManager: undoManager)
    }

    static func canMergeAdjacentRoutes(for place: VisitPlace) -> Bool {
        adjacentMoves(for: place) != nil
    }

    static func delete(
        place: VisitPlace,
        mergeAdjacentRoutes: Bool,
        in context: ModelContext,
        undoManager: UndoManager?
    ) throws {
        #if os(iOS)
        TimelinePresentationCacheInvalidator.removePersisted(dayKey: place.dayTimeline?.dayKey)
        #endif
        if mergeAdjacentRoutes, let (incoming, outgoing) = adjacentMoves(for: place) {
            let payload = DeletedTimelineMergedPlace(
                place: place,
                incoming: incoming,
                outgoing: outgoing
            )

            let incomingCoordinates = MoveRouteGeometry.rawCoordinates(for: incoming)
            let outgoingCoordinates = MoveRouteGeometry.rawCoordinates(for: outgoing)
            let shouldStoreMergedRoute = incoming.hasManualRouteCoordinates || outgoing.hasManualRouteCoordinates
            let outgoingEndPlace = outgoing.endPlace
            let outgoingEndDate = outgoing.endDate
            let outgoingDistance = outgoing.distanceMeters
            let outgoingStepCount = outgoing.stepCount
            let outgoingTransportMode = outgoing.transportMode
            let outgoingSamples = outgoing.samples

            context.delete(outgoing)
            incoming.endPlace = outgoingEndPlace
            incoming.endDate = max(incoming.endDate, outgoingEndDate)
            incoming.distanceMeters += max(outgoingDistance, 0)
            if let lhs = incoming.stepCount, let rhs = outgoingStepCount {
                incoming.stepCount = lhs + rhs
            } else {
                incoming.stepCount = nil
            }
            if incoming.transportMode != outgoingTransportMode {
                incoming.transportMode = .unknown
            }
            incoming.clearCachedRouteCoordinates()

            for sample in outgoingSamples {
                sample.moveSegment = incoming
            }

            if shouldStoreMergedRoute {
                let mergedCoordinates = RouteCoordinateOps.dedupeSequentialCoordinates(
                    incomingCoordinates + outgoingCoordinates,
                    minimumDistanceMeters: 0
                )
                if mergedCoordinates.count > 1 {
                    incoming.storeManualRouteCoordinates(mergedCoordinates)
                }
            }

            context.delete(place)
            try context.save()
            NotificationCenter.default.post(name: .movesVisitedPlaceDidChange, object: place.id)
            notifyImportedSummaryChanged()
            registerUndo(payload, in: context, undoManager: undoManager, actionName: "Delete Place and Merge Routes")
            return
        }

        let payload = DeletedTimelinePlace(place: place)
        context.delete(place)
        try context.save()
        NotificationCenter.default.post(name: .movesVisitedPlaceDidChange, object: place.id)
        notifyImportedSummaryChanged()
        registerUndo(payload, in: context, undoManager: undoManager, actionName: "Delete Place")
    }

    private static func adjacentMoves(for place: VisitPlace) -> (incoming: MoveSegment, outgoing: MoveSegment)? {
        guard let incoming = place.incomingMoves
            .filter({ $0.dayTimeline?.dayKey == place.dayTimeline?.dayKey })
            .max(by: { $0.endDate < $1.endDate }),
              let outgoing = place.outgoingMoves
                .filter({ $0.dayTimeline?.dayKey == place.dayTimeline?.dayKey })
                .min(by: { $0.startDate < $1.startDate }),
              incoming.id != outgoing.id else {
            return nil
        }

        return (incoming, outgoing)
    }

    static func delete(move: MoveSegment, in context: ModelContext, undoManager: UndoManager?) throws {
        #if os(iOS)
        TimelinePresentationCacheInvalidator.removePersisted(dayKey: move.dayTimeline?.dayKey)
        #endif
        let payload = DeletedTimelineMove(move: move)
        context.delete(move)
        try context.save()
        notifyImportedSummaryChanged()
        registerUndo(payload, in: context, undoManager: undoManager, actionName: "Delete Move")
    }

    static func delete(sample: LocationSample, in context: ModelContext, undoManager: UndoManager?) throws {
        #if os(iOS)
        TimelinePresentationCacheInvalidator.removePersisted(dayKey: sample.dayTimeline?.dayKey)
        #endif
        let payload = DeletedTimelineSample(sample: sample)
        context.delete(sample)
        try context.save()
        notifyImportedSummaryChanged()
        registerUndo(payload, in: context, undoManager: undoManager, actionName: "Delete Location Sample")
    }

    static func delete(day: DayTimeline, in context: ModelContext, undoManager: UndoManager?) throws {
        #if os(iOS)
        TimelinePresentationCacheInvalidator.removePersisted(dayKey: day.dayKey)
        #endif
        var payload = DeletedTimelineDay(day: day)
        if let end = Calendar.current.date(byAdding: .day, value: 1, to: day.dayStart) {
            payload.motion = try MotionEvidenceDay.remove(in: DateInterval(start: day.dayStart, end: end), context: context)
        }
        context.delete(day)
        try context.save()
        ExplorationIncrementalHooks.enqueueLiveDay(payload.dayKey)
        notifyImportedSummaryChanged()
        registerUndo(payload, in: context, undoManager: undoManager, actionName: "Delete Day")
    }

    private static func registerUndo<T: TimelineDeletionUndoPayload>(
        _ payload: T,
        in context: ModelContext,
        undoManager: UndoManager?,
        actionName: String
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: context) { context in
            payload.restore(in: context)
            do {
                try context.save()
                for dayKey in payload.affectedDayKeys { ExplorationIncrementalHooks.enqueueLiveDay(dayKey) }
                notifyImportedSummaryChanged()
            } catch {
                print("Failed to save restored timeline: \(error.localizedDescription)")
            }
        }
        undoManager.setActionName(actionName)
    }

    private static func notifyImportedSummaryChanged() {
        NotificationCenter.default.post(name: .movesImportedRouteDataDidChange, object: nil)
    }
}

private protocol TimelineDeletionUndoPayload {
    @MainActor var affectedDayKeys: [String] { get }
    @MainActor func restore(in context: ModelContext)
}

private struct DeletedTimelinePlace: TimelineDeletionUndoPayload {
    let id: UUID
    let deviceIdentifier: String
    let arrivalDate: Date
    let departureDate: Date?
    let departureIsInferred: Bool?
    let timeZoneIdentifier: String?
    let latitude: Double
    let longitude: Double
    let horizontalAccuracy: Double
    let userLabel: String?
    let regularPlaceID: UUID?
    let regularPlaceName: String?
    let regularPlaceAssignmentIsManual: Bool?
    let autoLabel: String?
    let comment: String?
    let createdAt: Date
    let day: DayTimeline?
    let outgoingMoves: [MoveSegment]
    let incomingMoves: [MoveSegment]

    init(place: VisitPlace) {
        id = place.id
        deviceIdentifier = place.deviceIdentifier
        arrivalDate = place.arrivalDate
        departureDate = place.departureDate
        departureIsInferred = place.departureIsInferred
        timeZoneIdentifier = place.timeZoneIdentifier
        latitude = place.latitude
        longitude = place.longitude
        horizontalAccuracy = place.horizontalAccuracy
        userLabel = place.userLabel
        regularPlaceID = place.regularPlaceID
        regularPlaceName = place.regularPlaceName
        regularPlaceAssignmentIsManual = place.regularPlaceAssignmentIsManual
        autoLabel = place.autoLabel
        comment = place.comment
        createdAt = place.createdAt
        day = place.dayTimeline
        outgoingMoves = place.outgoingMoves
        incomingMoves = place.incomingMoves
    }

    @MainActor func restore(in context: ModelContext) {
        guard context.existingPlace(id: id) == nil else { return }
        let place = VisitPlace(arrivalDate: arrivalDate, departureDate: departureDate, latitude: latitude, longitude: longitude, horizontalAccuracy: horizontalAccuracy, userLabel: userLabel, autoLabel: autoLabel, comment: comment)
        place.departureIsInferred = departureIsInferred
        place.timeZoneIdentifier = timeZoneIdentifier
        place.regularPlaceID = regularPlaceID
        place.regularPlaceName = regularPlaceName
        place.regularPlaceAssignmentIsManual = regularPlaceAssignmentIsManual
        place.id = id
        place.deviceIdentifier = deviceIdentifier
        place.createdAt = createdAt
        place.dayTimeline = day
        context.insert(place)
        outgoingMoves.forEach { $0.startPlace = place }
        incomingMoves.forEach { $0.endPlace = place }
    }
}

private struct DeletedTimelineMergedPlace: TimelineDeletionUndoPayload {
    let place: DeletedTimelinePlace
    let incoming: DeletedTimelineMove
    let outgoing: DeletedTimelineMove

    init(place: VisitPlace, incoming: MoveSegment, outgoing: MoveSegment) {
        self.place = DeletedTimelinePlace(place: place)
        self.incoming = DeletedTimelineMove(move: incoming)
        self.outgoing = DeletedTimelineMove(move: outgoing)
    }

    @MainActor func restore(in context: ModelContext) {
        place.restore(in: context)
        incoming.restoreExisting(in: context)
        outgoing.restore(in: context)
    }
}

private struct DeletedTimelineMove: TimelineDeletionUndoPayload {
    let id: UUID
    let deviceIdentifier: String
    let dedupeKey: String
    let startDate: Date
    let endDate: Date
    let transportMode: TransportMode
    let transportModeProvenanceRawValue: String
    let transportModeConfidenceRawValue: String?
    let distanceMeters: Double
    let stepCount: Int?
    let comment: String?
    let isExcluded: Bool
    let createdAt: Date
    let startPlace: VisitPlace?
    let endPlace: VisitPlace?
    let day: DayTimeline?
    let routeCacheSignature: String?
    let routeCacheCoordinatesData: Data?
    let manualRouteCoordinatesData: Data?
    let flightMetadataData: Data?
    let reconstructionAnchorsData: Data?
    let samples: [LocationSample]

    init(move: MoveSegment) {
        id = move.id
        deviceIdentifier = move.deviceIdentifier
        dedupeKey = move.dedupeKey
        startDate = move.startDate
        endDate = move.endDate
        transportMode = move.transportMode
        transportModeProvenanceRawValue = move.transportModeProvenanceRawValue
        transportModeConfidenceRawValue = move.transportModeConfidenceRawValue
        distanceMeters = move.distanceMeters
        stepCount = move.stepCount
        comment = move.comment
        isExcluded = move.isExcludedFromConnectionStatistics
        createdAt = move.createdAt
        startPlace = move.startPlace
        endPlace = move.endPlace
        day = move.dayTimeline
        routeCacheSignature = move.routeCacheSignature
        routeCacheCoordinatesData = move.routeCacheCoordinatesData
        manualRouteCoordinatesData = move.manualRouteCoordinatesData
        flightMetadataData = move.flightMetadataData
        reconstructionAnchorsData = move.reconstructionAnchorsData
        samples = move.samples
    }

    @MainActor func restore(in context: ModelContext) {
        guard context.existingMove(id: id) == nil else { return }
        let move = MoveSegment(dedupeKey: dedupeKey, startDate: startDate, endDate: endDate, transportMode: transportMode, distanceMeters: distanceMeters, stepCount: stepCount, comment: comment)
        move.id = id
        move.deviceIdentifier = deviceIdentifier
        move.transportModeProvenanceRawValue = transportModeProvenanceRawValue
        move.transportModeConfidenceRawValue = transportModeConfidenceRawValue
        move.isExcludedFromConnectionStatistics = isExcluded
        move.createdAt = createdAt
        move.startPlace = startPlace
        move.endPlace = endPlace
        move.dayTimeline = day
        move.routeCacheSignature = routeCacheSignature
        move.routeCacheCoordinatesData = routeCacheCoordinatesData
        move.manualRouteCoordinatesData = manualRouteCoordinatesData
        move.flightMetadataData = flightMetadataData
        move.reconstructionAnchorsData = reconstructionAnchorsData
        move.samples = samples
        samples.forEach { $0.moveSegment = move }
        context.insert(move)
    }

    @MainActor func restoreExisting(in context: ModelContext) {
        guard let move = context.existingMove(id: id) else {
            restore(in: context)
            return
        }

        move.deviceIdentifier = deviceIdentifier
        move.dedupeKey = dedupeKey
        move.startDate = startDate
        move.endDate = endDate
        move.transportMode = transportMode
        move.transportModeProvenanceRawValue = transportModeProvenanceRawValue
        move.transportModeConfidenceRawValue = transportModeConfidenceRawValue
        move.distanceMeters = distanceMeters
        move.stepCount = stepCount
        move.comment = comment
        move.isExcludedFromConnectionStatistics = isExcluded
        move.createdAt = createdAt
        move.startPlace = startPlace
        move.endPlace = endPlace
        move.dayTimeline = day
        move.routeCacheSignature = routeCacheSignature
        move.routeCacheCoordinatesData = routeCacheCoordinatesData
        move.manualRouteCoordinatesData = manualRouteCoordinatesData
        move.flightMetadataData = flightMetadataData
        move.reconstructionAnchorsData = reconstructionAnchorsData
        move.samples = samples
        samples.forEach { $0.moveSegment = move }
    }
}

private struct DeletedTimelineSample: TimelineDeletionUndoPayload {
    let dedupeKey: String
    let deviceIdentifier: String
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    let speed: Double
    let sourceRawValue: String
    let createdAt: Date
    let day: DayTimeline?
    let move: MoveSegment?

    init(sample: LocationSample) {
        dedupeKey = sample.dedupeKey
        deviceIdentifier = sample.deviceIdentifier
        timestamp = sample.timestamp
        latitude = sample.latitude
        longitude = sample.longitude
        altitude = sample.altitude
        horizontalAccuracy = sample.horizontalAccuracy
        speed = sample.speed
        sourceRawValue = sample.sourceRawValue
        createdAt = sample.createdAt
        day = sample.dayTimeline
        move = sample.moveSegment
    }

    @MainActor func restore(in context: ModelContext) {
        let key = dedupeKey, time = timestamp
        var existing = FetchDescriptor<LocationSample>(
            predicate: #Predicate { $0.dedupeKey == key && $0.timestamp == time }
        )
        existing.fetchLimit = 1
        guard (try? context.fetchCount(existing)) == 0 else { return }
        let location = CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), altitude: altitude, horizontalAccuracy: horizontalAccuracy, verticalAccuracy: -1, course: -1, speed: speed, timestamp: timestamp)
        let sample = LocationSample(location: location, source: LocationSampleSource(rawValue: sourceRawValue) ?? .significantChange, dedupeKey: dedupeKey, deviceIdentifier: deviceIdentifier)
        sample.createdAt = createdAt
        sample.dayTimeline = day
        sample.moveSegment = move
        context.insert(sample)
    }
}

private struct DeletedTimelineDay: TimelineDeletionUndoPayload {
    var motion: [String: [MotionActivityInterval]] = [:]
    let dayKey: String
    let dayStart: Date
    let createdAt: Date
    let places: [DeletedTimelineDayPlace]
    let moves: [DeletedTimelineDayMove]
    let samples: [DeletedTimelineDaySample]

    init(day: DayTimeline) {
        dayKey = day.dayKey
        dayStart = day.dayStart
        createdAt = day.createdAt
        places = day.places.map(DeletedTimelineDayPlace.init)
        moves = day.moves.map(DeletedTimelineDayMove.init)
        samples = day.samples.map(DeletedTimelineDaySample.init)
    }

    @MainActor func restore(in context: ModelContext) {
        let key = dayKey
        var existing = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == key })
        existing.fetchLimit = 1
        guard (try? context.fetchCount(existing)) == 0 else { return }
        let day = DayTimeline(dayStart: dayStart)
        day.dayKey = dayKey
        day.createdAt = createdAt
        context.insert(day)

        var placesByID: [UUID: VisitPlace] = [:]
        for record in places {
            let place = record.makeModel(day: day)
            placesByID[place.id] = place
            context.insert(place)
        }
        var movesByID: [UUID: MoveSegment] = [:]
        for record in moves {
            let move = record.makeModel(day: day, places: placesByID)
            movesByID[move.id] = move
            context.insert(move)
        }
        for record in samples {
            context.insert(record.makeModel(day: day, moves: movesByID))
        }
        for (device, intervals) in motion {
            try? MotionEvidenceDay.record(intervals, device: device, context: context)
        }
    }
}

private extension DeletedTimelinePlace {
    @MainActor var affectedDayKeys: [String] { [day?.dayKey ?? DayTimeline.makeDayKey(for: arrivalDate)] }
}
private extension DeletedTimelineMove {
    @MainActor var affectedDayKeys: [String] { [day?.dayKey ?? DayTimeline.makeDayKey(for: startDate)] }
}
private extension DeletedTimelineSample {
    @MainActor var affectedDayKeys: [String] { [day?.dayKey ?? DayTimeline.makeDayKey(for: timestamp)] }
}
private extension DeletedTimelineMergedPlace {
    @MainActor var affectedDayKeys: [String] { Array(Set(place.affectedDayKeys + incoming.affectedDayKeys + outgoing.affectedDayKeys)) }
}
private extension DeletedTimelineDay {
    @MainActor var affectedDayKeys: [String] { [dayKey] }
}

private struct DeletedTimelineDayPlace {
    let id: UUID, deviceIdentifier: String, arrivalDate: Date, departureDate: Date?, latitude: Double, longitude: Double, horizontalAccuracy: Double, userLabel: String?, regularPlaceID: UUID?, regularPlaceName: String?, regularPlaceAssignmentIsManual: Bool?, autoLabel: String?, comment: String?, photoAssetIDsRawValue: String?, createdAt: Date, departureIsInferred: Bool?, timeZoneIdentifier: String?
    init(_ place: VisitPlace) { id = place.id; deviceIdentifier = place.deviceIdentifier; arrivalDate = place.arrivalDate; departureDate = place.departureDate; latitude = place.latitude; longitude = place.longitude; horizontalAccuracy = place.horizontalAccuracy; userLabel = place.userLabel; regularPlaceID = place.regularPlaceID; regularPlaceName = place.regularPlaceName; regularPlaceAssignmentIsManual = place.regularPlaceAssignmentIsManual; autoLabel = place.autoLabel; comment = place.comment; photoAssetIDsRawValue = place.photoAssetIDsRawValue; createdAt = place.createdAt; departureIsInferred = place.departureIsInferred; timeZoneIdentifier = place.timeZoneIdentifier }
    func makeModel(day: DayTimeline) -> VisitPlace { let p = VisitPlace(arrivalDate: arrivalDate, departureDate: departureDate, latitude: latitude, longitude: longitude, horizontalAccuracy: horizontalAccuracy, userLabel: userLabel, autoLabel: autoLabel, comment: comment); p.regularPlaceID = regularPlaceID; p.regularPlaceName = regularPlaceName; p.regularPlaceAssignmentIsManual = regularPlaceAssignmentIsManual; p.id = id; p.deviceIdentifier = deviceIdentifier; p.photoAssetIDsRawValue = photoAssetIDsRawValue; p.departureIsInferred = departureIsInferred; p.timeZoneIdentifier = timeZoneIdentifier; p.createdAt = createdAt; p.dayTimeline = day; return p }
}

private struct DeletedTimelineDayMove {
    let id: UUID, deviceIdentifier: String, dedupeKey: String, startDate: Date, endDate: Date, transportMode: TransportMode, transportModeProvenanceRawValue: String, distanceMeters: Double, stepCount: Int?, comment: String?, isExcluded: Bool, createdAt: Date, startPlaceID: UUID?, endPlaceID: UUID?, startPlace: VisitPlace?, endPlace: VisitPlace?, routeCacheSignature: String?, routeCacheCoordinatesData: Data?, manualRouteCoordinatesData: Data?, importedRouteData: Data?, flightMetadataData: Data?, transportModeConfidenceRawValue: String?
    let reconstructionAnchorsData: Data?

    init(_ move: MoveSegment) {
        reconstructionAnchorsData = move.reconstructionAnchorsData
        transportModeConfidenceRawValue = move.transportModeConfidenceRawValue; id = move.id; deviceIdentifier = move.deviceIdentifier; dedupeKey = move.dedupeKey; startDate = move.startDate; endDate = move.endDate; transportMode = move.transportMode; transportModeProvenanceRawValue = move.transportModeProvenanceRawValue; distanceMeters = move.distanceMeters; stepCount = move.stepCount; comment = move.comment; isExcluded = move.isExcludedFromConnectionStatistics; createdAt = move.createdAt; startPlaceID = move.startPlace?.id; endPlaceID = move.endPlace?.id; startPlace = move.startPlace; endPlace = move.endPlace; routeCacheSignature = move.routeCacheSignature; routeCacheCoordinatesData = move.routeCacheCoordinatesData; manualRouteCoordinatesData = move.manualRouteCoordinatesData; importedRouteData = move.importedRouteData; flightMetadataData = move.flightMetadataData
    }

    func makeModel(day: DayTimeline, places: [UUID: VisitPlace]) -> MoveSegment {
        let m = MoveSegment(dedupeKey: dedupeKey, startDate: startDate, endDate: endDate, transportMode: transportMode, distanceMeters: distanceMeters, stepCount: stepCount, comment: comment)
        m.reconstructionAnchorsData = reconstructionAnchorsData
        m.id = id; m.deviceIdentifier = deviceIdentifier; m.transportModeProvenanceRawValue = transportModeProvenanceRawValue; m.transportModeConfidenceRawValue = transportModeConfidenceRawValue; m.isExcludedFromConnectionStatistics = isExcluded; m.createdAt = createdAt; m.startPlace = startPlaceID.flatMap { places[$0] } ?? startPlace; m.endPlace = endPlaceID.flatMap { places[$0] } ?? endPlace; m.dayTimeline = day; m.routeCacheSignature = routeCacheSignature; m.routeCacheCoordinatesData = routeCacheCoordinatesData; m.manualRouteCoordinatesData = manualRouteCoordinatesData; m.importedRouteData = importedRouteData; m.flightMetadataData = flightMetadataData
        return m
    }
}

private struct DeletedTimelineDaySample {
    let dedupeKey: String, deviceIdentifier: String, timestamp: Date, latitude: Double, longitude: Double, altitude: Double, horizontalAccuracy: Double, speed: Double, sourceRawValue: String, createdAt: Date, moveID: UUID?
    init(_ sample: LocationSample) { dedupeKey = sample.dedupeKey; deviceIdentifier = sample.deviceIdentifier; timestamp = sample.timestamp; latitude = sample.latitude; longitude = sample.longitude; altitude = sample.altitude; horizontalAccuracy = sample.horizontalAccuracy; speed = sample.speed; sourceRawValue = sample.sourceRawValue; createdAt = sample.createdAt; moveID = sample.moveSegment?.id }
    func makeModel(day: DayTimeline, moves: [UUID: MoveSegment]) -> LocationSample { let l = CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), altitude: altitude, horizontalAccuracy: horizontalAccuracy, verticalAccuracy: -1, course: -1, speed: speed, timestamp: timestamp); let s = LocationSample(location: l, source: LocationSampleSource(rawValue: sourceRawValue) ?? .significantChange, dedupeKey: dedupeKey, deviceIdentifier: deviceIdentifier); s.createdAt = createdAt; s.dayTimeline = day; s.moveSegment = moveID.flatMap { moves[$0] }; return s }
}

@Model
final class VisitPlace {
    #Index<VisitPlace>([\.arrivalDate])
    var id: UUID = UUID()
    /// The installation that first captured this visit. Empty means a record
    /// created before multi-device support was introduced.
    var deviceIdentifier: String = ""
    @Attribute(hashModifier: "indexed")
    var arrivalDate: Date = Date.now
    var departureDate: Date? = nil
    /// True when `departureDate` was derived from movement evidence instead of
    /// observed. An authoritative departure replaces it and clears the flag.
    var departureIsInferred: Bool? = nil
    var latitude: Double = 0
    var longitude: Double = 0
    var horizontalAccuracy: Double = 0
    var userLabel: String? = nil
    /// Regular Place classification is separate from a one-off user label.
    var regularPlaceID: UUID? = nil
    var regularPlaceName: String? = nil
    /// Explicit assignment is authoritative; nil preserves compatibility with older history.
    var regularPlaceAssignmentIsManual: Bool? = nil
    var autoLabel: String? = nil
    var comment: String? = nil
    /// IANA identifier of the zone this visit happened in. Filled lazily from
    /// reverse geocoding; nil means "not known yet".
    var timeZoneIdentifier: String? = nil

    /// Older releases did not distinguish deliberate and automatic assignments.
    /// A legacy identity therefore keeps user authority until explicitly removed.
    var hasAuthoritativeRegularPlaceAssignment: Bool {
        regularPlaceAssignmentIsManual == true
            || (regularPlaceID != nil && regularPlaceAssignmentIsManual == nil)
    }

    /// The source that created this place. Nil keeps older records unchanged.
    var provenanceRawValue: String? = nil
    /// PhotoKit local identifiers for assets that contributed to this visit.
    /// Stored as JSON in one optional string to keep the SwiftData/CloudKit field simple.
    var photoAssetIDsRawValue: String? = nil
    var createdAt: Date = Date.now

    var dayTimeline: DayTimeline?

    @Relationship(originalName: "outgoingMoves", inverse: \MoveSegment.startPlace)
    var outgoingMovesStorage: [MoveSegment]? = nil

    @Relationship(originalName: "incomingMoves", inverse: \MoveSegment.endPlace)
    var incomingMovesStorage: [MoveSegment]? = nil

    var outgoingMoves: [MoveSegment] {
        get { outgoingMovesStorage ?? [] }
        set { outgoingMovesStorage = newValue }
    }

    var incomingMoves: [MoveSegment] {
        get { incomingMovesStorage ?? [] }
        set { incomingMovesStorage = newValue }
    }

    var provenance: VisitPlaceProvenance {
        get { VisitPlaceProvenance(rawValue: provenanceRawValue ?? "") ?? .moves }
        set { provenanceRawValue = newValue.rawValue }
    }

    var photoAssetIDs: [String] {
        get {
            guard let photoAssetIDsRawValue,
                  let data = photoAssetIDsRawValue.data(using: .utf8),
                  let values = try? JSONDecoder().decode([String].self, from: data) else {
                return []
            }
            return values
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue),
                  let value = String(data: data, encoding: .utf8) else {
                photoAssetIDsRawValue = nil
                return
            }
            photoAssetIDsRawValue = newValue.isEmpty ? nil : value
        }
    }

    init(
        arrivalDate: Date,
        departureDate: Date?,
        latitude: Double,
        longitude: Double,
        horizontalAccuracy: Double,
        userLabel: String? = nil,
        autoLabel: String? = nil,
        comment: String? = nil
    ) {
        self.id = UUID()
        self.arrivalDate = arrivalDate
        self.departureDate = departureDate
        self.latitude = latitude
        self.longitude = longitude
        self.horizontalAccuracy = horizontalAccuracy
        self.userLabel = userLabel
        self.autoLabel = autoLabel
        self.comment = comment
        self.createdAt = .now
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var displayTitle: String {
        if let userLabel, !userLabel.isEmpty {
            return userLabel
        }
        if let regularPlaceName, !regularPlaceName.isEmpty {
            return regularPlaceName
        }
        return UnnamedStayTitle.text(autoLabel: autoLabel, latitude: latitude, longitude: longitude)
    }

    /// Matches every name associated with a visit, including the automatic
    /// geocoded name that may be hidden by a custom label in the timeline.
    func matches(searchQuery: String) -> Bool {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }

        return [userLabel, regularPlaceName, autoLabel, comment, displayTitle]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

fileprivate extension VisitPlace {
    var locationKey: String {
        // Round into ~10m buckets so repeat visits to the same spot count once.
        let latitudeBucket = Int((latitude * 10_000).rounded())
        let longitudeBucket = Int((longitude * 10_000).rounded())
        return "\(latitudeBucket)|\(longitudeBucket)"
    }
}

@Model
final class KnownLocation {
    var id: UUID = UUID()
    var name: String = ""
    var latitude: Double = 0
    var longitude: Double = 0
    var radiusMeters: Double = 120
    var createdAt: Date = Date.now
    var updatedAt: Date = Date.now

    init(
        name: String,
        latitude: Double,
        longitude: Double,
        radiusMeters: Double = 120
    ) {
        self.id = UUID()
        self.name = name
        self.latitude = latitude
        self.longitude = longitude
        self.radiusMeters = radiusMeters
        self.createdAt = .now
        self.updatedAt = .now
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func distance(from coordinate: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: latitude, longitude: longitude).distance(
            from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        )
    }

    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        distance(from: coordinate) <= max(radiusMeters, 0)
    }
}

/// Shared domain matching for the iOS editor and both timeline repositories.
/// Requiring the observation's uncertainty disk to fit inside a saved region
/// avoids assigning a regular-place label to coarse location observations.
enum RegularPlaceMatcher {
    static func match(
        coordinate: CLLocationCoordinate2D,
        accuracy: CLLocationAccuracy,
        among locations: [KnownLocation]
    ) -> KnownLocation? {
        let definitions = locations.map(RegularPlaceDefinitionDTO.init)
        let match = self.match(coordinate: coordinate, accuracy: accuracy, among: definitions)
        return match.flatMap { match in locations.first(where: { $0.id == match.id }) }
    }
}

@Model
final class MoveSegment {
    #Index<MoveSegment>([\.dedupeKey], [\.startDate])
    var id: UUID = UUID()
    /// The installation that assembled this move. This lets presentation keep
    /// simultaneous, unrelated trips from being joined into one route.
    var deviceIdentifier: String = ""
    @Attribute(hashModifier: "indexed")
    var dedupeKey: String = ""
    var startDate: Date = Date.now
    var endDate: Date = Date.now
    var transportModeRawValue: String = TransportMode.unknown.rawValue
    var transportModeProvenanceRawValue: String = TransportModeProvenance.automatic.rawValue
    var distanceMeters: Double = 0
    var stepCount: Int? = nil
    var comment: String? = nil
    /// `TransportModeConfidence` of an automatic classification. Nil for older
    /// records and authoritative choices, which are never flagged as guesses.
    var transportModeConfidenceRawValue: String? = nil
    var isExcludedFromConnectionStatistics: Bool = false
    var createdAt: Date = Date.now

    var startPlace: VisitPlace?
    var endPlace: VisitPlace?
    var dayTimeline: DayTimeline?
    var routeCacheSignature: String? = nil
    var routeCacheCoordinatesData: Data? = nil
    var manualRouteCoordinatesData: Data? = nil
    /// Versioned, externalized payload for dense file imports. Existing sample rows remain
    /// readable during the incremental migration; new route rendering can use this payload
    /// without faulting the sample relationship.
    @Attribute(.externalStorage)
    var importedRouteData: Data? = nil
    /// Derived chronological anchors copied from original sample observations.
    /// Retains shared leg boundaries without duplicating LocationSample rows.
    /// An explicitly empty array denotes a motion-only reconstruction.
    var reconstructionAnchorsData: Data? = nil
    /// Normalized flight enrichment is kept as a small version-tolerant blob so
    /// provider fields can evolve without making them SwiftData columns.
    var flightMetadataData: Data? = nil

    @Relationship(deleteRule: .nullify, originalName: "samples", inverse: \LocationSample.moveSegment)
    var samplesStorage: [LocationSample]? = nil

    var samples: [LocationSample] {
        get { samplesStorage ?? [] }
        set { samplesStorage = newValue }
    }

    init(
        dedupeKey: String,
        startDate: Date,
        endDate: Date,
        transportMode: TransportMode,
        distanceMeters: Double,
        stepCount: Int?,
        comment: String? = nil
    ) {
        self.id = UUID()
        self.dedupeKey = dedupeKey
        self.startDate = startDate
        self.endDate = endDate
        self.transportModeRawValue = transportMode.rawValue
        self.distanceMeters = distanceMeters
        self.stepCount = stepCount
        self.comment = comment
        self.createdAt = .now
    }

    var transportMode: TransportMode {
        get { TransportMode(rawValue: transportModeRawValue) ?? .unknown }
        set {
            let oldValue = TransportMode(rawValue: transportModeRawValue) ?? .unknown
            transportModeRawValue = newValue.rawValue
            if oldValue != newValue { transportModeConfidenceRawValue = nil }
            if oldValue == .plane && newValue != .plane {
                markFlightMatchStale()
            }
        }
    }

    var transportModeProvenance: TransportModeProvenance {
        get { TransportModeProvenance(rawValue: transportModeProvenanceRawValue) ?? .automatic }
        set { transportModeProvenanceRawValue = newValue.rawValue }
    }

    func setTransportMode(_ mode: TransportMode, provenance: TransportModeProvenance) {
        transportMode = mode
        transportModeProvenance = provenance
        if provenance != .automatic { transportModeConfidenceRawValue = nil }
    }

    /// An automatic classification without enough evidence to state as fact.
    var isTransportModeGuess: Bool {
        transportModeConfidenceRawValue == TransportModeConfidence.weak.rawValue
            && transportModeProvenance == .automatic
            && transportMode != .stationary
    }

    var timelineStartDate: Date {
        let departureBasedStart = startPlace?.departureDate ?? startDate
        let normalizedStart = max(departureBasedStart, startDate)
        return min(normalizedStart, endDate)
    }

    var timelineDuration: TimeInterval {
        max(endDate.timeIntervalSince(timelineStartDate), 0)
    }

    var usesHighAccuracyRouteTracking: Bool {
        samples.contains { $0.source.isRouteTrack }
    }

    /// Hops of at least this length may follow roads or paths; the tracked part never changes.
    var trackGapDistance: CLLocationDistance? {
        RouteDisplaySamples.trackGapDistance(samples, mode: transportMode, source: \.source,
                                             timestamp: \.timestamp, coordinate: \.coordinate)
    }

    var allowsRouteMatching: Bool {
        !isMotionOnlyRoundTrip && (!usesHighAccuracyRouteTracking || trackGapDistance != nil)
    }

    var usesHealthWorkoutRoute: Bool {
        samples.contains { $0.source == .healthWorkoutRoute }
    }

    var usesImportedRoute: Bool {
        importedRouteData != nil || samples.contains { $0.source == .fileRouteImport }
    }

    // A recorded reconstruction always has anchors. Reuse the synced payload
    // to distinguish a motion-only move from legacy moves without the field.
    nonisolated static let motionOnlyReconstructionAnchors = Data("[]".utf8)

    var isMotionOnlyRoundTrip: Bool {
        reconstructionAnchorsData == Self.motionOnlyReconstructionAnchors
    }

    var reconstructionAnchorCoordinates: [CLLocationCoordinate2D]? {
        guard dedupeKey.hasPrefix("journey-v2|"),
              let data = reconstructionAnchorsData,
              let anchors = try? JSONDecoder().decode([RouteCoordinateStoragePoint].self, from: data),
              anchors.count > 1 else { return nil }
        return anchors.map(\.coordinate)
    }

    func cachedRouteCoordinates(for signature: String) -> [CLLocationCoordinate2D]? {
        guard !isMotionOnlyRoundTrip else { return nil }
        let synced = RouteCoordinateStorage.decode(routeCacheCoordinatesData)
        if routeCacheSignature == signature, !synced.isEmpty {
            MoveRouteCacheStore.shared.store(synced, moveID: id, signature: signature)
            return synced
        }

        let local = MoveRouteCacheStore.shared.load(moveID: id, signature: signature)
        return local?.isEmpty == false ? local : nil
    }

    func storeCachedRouteCoordinates(_ coordinates: [CLLocationCoordinate2D], signature: String) {
        MoveRouteCacheStore.shared.store(coordinates, moveID: id, signature: signature)
    }

    /// Stores derived road geometry in both the immediate device cache and the
    /// CloudKit-backed model fields. Recorded samples remain unchanged.
    func storeSyncedRouteCoordinates(_ coordinates: [CLLocationCoordinate2D], signature: String) {
        guard let data = RouteCoordinateStorage.encode(coordinates), !coordinates.isEmpty else { return }
        MoveRouteCacheStore.shared.store(coordinates, moveID: id, signature: signature)
        routeCacheSignature = signature
        routeCacheCoordinatesData = data
    }

    @discardableResult
    func promoteCachedRouteCoordinatesToSynced(for signature: String) -> Bool {
        let synced = RouteCoordinateStorage.decode(routeCacheCoordinatesData)
        if routeCacheSignature == signature, !synced.isEmpty {
            return false
        }
        guard let local = MoveRouteCacheStore.shared.load(moveID: id, signature: signature),
              !local.isEmpty else {
            return false
        }
        storeSyncedRouteCoordinates(local, signature: signature)
        return true
    }

    func clearCachedRouteCoordinates() {
        MoveRouteCacheStore.shared.remove(moveID: id)
        routeCacheSignature = nil
        routeCacheCoordinatesData = nil
    }

    var importedRouteCoordinates: [CLLocationCoordinate2D]? {
        ImportedRoutePayloadCodec.decode(importedRouteData)?.map {
            CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
        }
    }
}

struct ImportedRoutePayloadPoint: Codable, Sendable {
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    let speed: Double

    init(_ location: CLLocation) {
        timestamp = location.timestamp
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        altitude = location.altitude
        horizontalAccuracy = location.horizontalAccuracy
        speed = location.speed
    }

    var asLocation: CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude,
            horizontalAccuracy: horizontalAccuracy,
            verticalAccuracy: -1,
            course: -1,
            speed: speed,
            timestamp: timestamp
        )
    }
}

enum ImportedRoutePayloadCodec {
    private struct Envelope: Codable {
        let version: Int
        let points: [ImportedRoutePayloadPoint]
    }

    private static let currentVersion = 1

    static func encode(_ locations: [CLLocation]) -> Data? {
        var encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try? encoder.encode(Envelope(version: currentVersion, points: locations.map(ImportedRoutePayloadPoint.init)))
    }

    static func decode(_ data: Data?) -> [ImportedRoutePayloadPoint]? {
        guard let data,
              let envelope = try? PropertyListDecoder().decode(Envelope.self, from: data),
              envelope.version == currentVersion else { return nil }
        return envelope.points
    }
}

/// Serializes persisted OS observations only. Never reads move geometry, route
/// caches, endpoint places, or imported payloads, and never synthesizes timestamps.
enum RawLocationFixExporter {
    static func csvData(days: [DayTimeline]) -> Data? {
        csvData(samples: days.flatMap(\.samples))
    }

    static func csvData(samples: [LocationSample]) -> Data? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var seen = Set<PersistentIdentifier>()
        let fixes = samples.filter {
            LocationSampleSource(rawValue: $0.sourceRawValue)?.isOSLocationFix == true
                && seen.insert($0.persistentModelID).inserted
        }.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            if $0.deviceIdentifier != $1.deviceIdentifier { return $0.deviceIdentifier < $1.deviceIdentifier }
            return $0.dedupeKey < $1.dedupeKey
        }
        guard !fixes.isEmpty else { return nil }
        var rows = ["timestamp,timestamp_unix_seconds,latitude,longitude,altitude_meters,horizontal_accuracy_meters,speed_meters_per_second,source,device_identifier,day_key,record_type,motion_activity,motion_confidence"]
        for fix in fixes {
            let fields = [
                formatter.string(from: fix.timestamp), String(fix.timestamp.timeIntervalSince1970),
                String(fix.latitude), String(fix.longitude),
                String(fix.altitude), String(fix.horizontalAccuracy), String(fix.speed),
                fix.sourceRawValue, fix.deviceIdentifier, fix.dayTimeline?.dayKey ?? "",
                "location", "", ""
            ]
            rows.append(row(fields))
        }
        return data(rows: rows)
    }

    /// A Core Motion state transition exactly as iOS reports it. Several
    /// activity flags can be set at once.
    struct MotionRecord: Sendable {
        let startDate: Date
        let activities: [String]
        let confidence: String
    }

    /// Interleaves motion records with the location rows of an export.
    static func merging(_ motion: [MotionRecord], into csv: Data, deviceIdentifier: String) -> Data {
        guard !motion.isEmpty, let text = String(data: csv, encoding: .utf8) else { return csv }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var rows = text.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        guard !rows.isEmpty else { return csv }
        let header = rows.removeFirst()
        rows += motion.map { record in
            row([
                formatter.string(from: record.startDate), String(record.startDate.timeIntervalSince1970),
                "", "", "", "", "", "coreMotion", deviceIdentifier,
                DayTimeline.makeDayKey(for: record.startDate),
                "motion", record.activities.joined(separator: "|"), record.confidence
            ])
        }
        // Every row starts with the same fixed-width UTC timestamp.
        return data(rows: [header] + rows.sorted()) ?? csv
    }

    /// Adds this device's motion history. iOS keeps about seven days and the
    /// app does not store it, so it is queried while the file is written.
    static func addingMotion(
        to csv: Data, during interval: DateInterval?, stored: [String: [MotionActivityInterval]] = [:]
    ) async -> Data {
        #if os(iOS)
        guard let interval, CMMotionActivityManager.isActivityAvailable(),
              CMMotionActivityManager.authorizationStatus() == .authorized else { return csv }
        let manager = CMMotionActivityManager()
        defer { withExtendedLifetime(manager) {} }
        let motion: [MotionRecord] = await withCheckedContinuation { continuation in
            manager.queryActivityStarting(from: interval.start, to: interval.end, to: OperationQueue()) { activities, _ in
                continuation.resume(returning: (activities ?? []).map { activity in
                    let flags = [
                        (activity.stationary, "stationary"), (activity.walking, "walking"),
                        (activity.running, "running"), (activity.cycling, "cycling"),
                        (activity.automotive, "automotive"), (activity.unknown, "unknown")
                    ].filter(\.0).map(\.1)
                    let confidence = switch activity.confidence {
                    case .low: "low"
                    case .medium: "medium"
                    case .high: "high"
                    @unknown default: "unknown"
                    }
                    return MotionRecord(startDate: activity.startDate, activities: flags, confidence: confidence)
                })
            }
        }
        let local = DeviceIdentityStore.currentIdentifier
        return mergingStored(stored, before: motion.map(\.startDate).min(), localDevice: local,
                             into: merging(motion, into: csv, deviceIdentifier: local))
        #else
        return mergingStored(stored, before: nil, localDevice: DeviceIdentityStore.currentIdentifier, into: csv)
        #endif
    }

    /// Adds evidence Moves kept: other devices', and this device's own where the
    /// live history no longer reaches.
    static func mergingStored(
        _ stored: [String: [MotionActivityInterval]], before liveStart: Date?, localDevice: String, into csv: Data
    ) -> Data {
        stored.sorted { $0.key < $1.key }.reduce(csv) { data, entry in
            let records = entry.value
                .filter { record in entry.key != localDevice || liveStart.map { record.startDate < $0 } ?? true }
                .map {
                    MotionRecord(startDate: $0.startDate, activities: [$0.mode.rawValue],
                                 confidence: $0.confidence >= 3 ? "high" : ($0.confidence == 2 ? "medium" : "low"))
                }
            return merging(records, into: data, deviceIdentifier: entry.key)
        }
    }

    private static func row(_ fields: [String]) -> String {
        fields.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ",")
    }

    private static func data(rows: [String]) -> Data? {
        (rows.joined(separator: "\r\n") + "\r\n").data(using: .utf8)
    }
}

/// Observed motion transitions one installation kept for one UTC day, so that
/// repairing a day stays possible after iOS discards its own history. Only the
/// owning installation writes a row.
@Model
final class MotionEvidenceDay {
    #Index<MotionEvidenceDay>([\.dayStart])
    var deviceIdentifier: String = ""
    var dayStart: Date = Date.distantPast
    var schemaVersion: Int = 1
    var payload: Data = Data()

    init(deviceIdentifier: String, dayStart: Date, payload: Data) {
        self.deviceIdentifier = deviceIdentifier
        self.dayStart = dayStart
        self.schemaVersion = MotionEvidenceCodec.schemaVersion
        self.payload = payload
    }

    var intervals: [MotionActivityInterval] { MotionEvidenceCodec.decode(payload, dayStart: dayStart) }

    /// Kept evidence overlapping `interval`, per installation.
    static func intervals(in interval: DateInterval, context: ModelContext) throws -> [String: [MotionActivityInterval]] {
        let lower = MotionEvidenceCodec.dayStart(containing: interval.start)
        let upper = interval.end
        let rows = try context.fetch(FetchDescriptor<MotionEvidenceDay>(
            predicate: #Predicate { $0.dayStart >= lower && $0.dayStart <= upper }
        ))
        var result: [String: [MotionActivityInterval]] = [:]
        for row in rows {
            result[row.deviceIdentifier] = MotionEvidenceCodec.merge(result[row.deviceIdentifier] ?? [], with: row.intervals)
        }
        return result.mapValues { intervals in
            intervals.compactMap {
                let start = max($0.startDate, interval.start), end = min($0.endDate, interval.end)
                guard end > start else { return nil }
                return MotionActivityInterval(startDate: start, endDate: end, mode: $0.mode, confidence: $0.confidence)
            }
        }
    }

    /// Merges observations into the installation's day rows without saving.
    static func record(_ observed: [MotionActivityInterval], device: String, context: ModelContext) throws {
        var byDay: [Date: [MotionActivityInterval]] = [:]
        for interval in observed {
            var start = interval.startDate
            while start < interval.endDate {
                let day = MotionEvidenceCodec.dayStart(containing: start)
                let end = min(interval.endDate, day.addingTimeInterval(MotionEvidenceCodec.dayLength))
                byDay[day, default: []].append(MotionActivityInterval(
                    startDate: start, endDate: end, mode: interval.mode, confidence: interval.confidence))
                start = end
            }
        }
        for (day, intervals) in byDay {
            let rows = try context.fetch(FetchDescriptor<MotionEvidenceDay>(
                predicate: #Predicate { $0.deviceIdentifier == device && $0.dayStart == day }
            ))
            // Never rewrite a row a newer version of the app understands better.
            guard rows.allSatisfy({ $0.schemaVersion <= MotionEvidenceCodec.schemaVersion }) else { continue }
            var stored: [MotionActivityInterval] = []
            for row in rows { stored = MotionEvidenceCodec.merge(stored, with: row.intervals) }
            let payload = MotionEvidenceCodec.encode(MotionEvidenceCodec.merge(stored, with: intervals), dayStart: day)
            if let row = rows.first {
                if row.payload != payload { row.payload = payload }
                for duplicate in rows.dropFirst() { context.delete(duplicate) }
            } else {
                context.insert(MotionEvidenceDay(deviceIdentifier: device, dayStart: day, payload: payload))
            }
        }
    }

    /// Removes a deleted timeline day's evidence and returns it for Undo.
    static func remove(in interval: DateInterval, context: ModelContext) throws -> [String: [MotionActivityInterval]] {
        let removed = try intervals(in: interval, context: context)
        let lower = MotionEvidenceCodec.dayStart(containing: interval.start)
        let upper = interval.end
        for row in try context.fetch(FetchDescriptor<MotionEvidenceDay>(
            predicate: #Predicate { $0.dayStart >= lower && $0.dayStart < upper }
        )) {
            let rest = row.intervals.flatMap { old -> [MotionActivityInterval] in
                [(old.startDate, min(old.endDate, interval.start)), (max(old.startDate, interval.end), old.endDate)]
                    .filter { $0.1 > $0.0 }
                    .map { MotionActivityInterval(startDate: $0.0, endDate: $0.1, mode: old.mode, confidence: old.confidence) }
            }
            if rest.isEmpty {
                context.delete(row)
            } else {
                row.payload = MotionEvidenceCodec.encode(rest, dayStart: row.dayStart)
            }
        }
        return removed
    }
}

@Model
final class LocationSample {
    #Index<LocationSample>([\.timestamp], [\.dedupeKey])
    @Attribute(hashModifier: "indexed")
    var dedupeKey: String = ""
    /// A private, per-installation identifier. It is deliberately not an
    /// Apple hardware identifier and is only used to resolve our own iCloud
    /// records after two phones have captured at the same time.
    var deviceIdentifier: String = ""
    var timestamp: Date = Date.now
    var latitude: Double = 0
    var longitude: Double = 0
    var altitude: Double = 0
    var horizontalAccuracy: Double = 0
    var speed: Double = 0
    var sourceRawValue: String = LocationSampleSource.significantChange.rawValue
    var createdAt: Date = Date.now

    var dayTimeline: DayTimeline?
    var moveSegment: MoveSegment?

    init(
        location: CLLocation,
        source: LocationSampleSource,
        dedupeKey: String,
        deviceIdentifier: String = DeviceIdentityStore.currentIdentifier
    ) {
        self.dedupeKey = dedupeKey
        self.deviceIdentifier = deviceIdentifier
        self.timestamp = location.timestamp
        self.latitude = location.coordinate.latitude
        self.longitude = location.coordinate.longitude
        self.altitude = location.altitude
        self.horizontalAccuracy = location.horizontalAccuracy
        self.speed = location.speed
        self.sourceRawValue = source.rawValue
        self.createdAt = .now
    }

    var source: LocationSampleSource {
        get { LocationSampleSource(rawValue: sourceRawValue) ?? .significantChange }
        set { sourceRawValue = newValue.rawValue }
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var asLocation: CLLocation {
        CLLocation(
            coordinate: coordinate,
            altitude: altitude,
            horizontalAccuracy: horizontalAccuracy,
            verticalAccuracy: -1,
            course: -1,
            speed: speed,
            timestamp: timestamp
        )
    }
}

struct JourneyReconstructionEvidence {
    let samples: [LocationSample]
    let visits: [VisitPlace]
}

enum JourneyReconstructionError: LocalizedError {
    case staleEvidence

    var errorDescription: String? {
        switch self {
        case .staleEvidence: "The recorded evidence changed during reconstruction. Please try again."
        }
    }
}

protocol TimelineRepository {
    func addOrUpdateVisit(from visit: CLVisit) throws -> VisitPlace
    func appendSamples(from locations: [CLLocation], source: LocationSampleSource) throws -> [LocationSample]
    func appendSamples(
        from locations: [CLLocation],
        source: LocationSampleSource,
        saveImmediately: Bool
    ) throws -> [LocationSample]
    func latestPlace(before date: Date, excluding placeID: UUID?) throws -> VisitPlace?
    func placesForGapFilling(onDayWithKey dayKey: String) throws -> [VisitPlace]
    func recoverRouteFromLocationFixes(onDayWithKey dayKey: String) throws -> Int
    func journeyEvidence(onDayWithKey dayKey: String) throws -> JourneyReconstructionEvidence
    func reconcileJourney(windows: [ReconstructedJourneyWindow], onDayWithKey dayKey: String, replacingExisting: Bool) throws -> [MoveSegment]
    func samples(from startDate: Date, to endDate: Date) throws -> [LocationSample]
    /// Keeps this installation's new observations and returns all evidence in range.
    func motionEvidence(recording observed: [MotionActivityInterval], from startDate: Date, to endDate: Date) throws -> MotionEvidence
    func move(withID moveID: UUID) throws -> MoveSegment?
    func hasAutomaticMoveContaining(
        startPlace: VisitPlace,
        endPlace: VisitPlace,
        startDate: Date,
        endDate: Date,
        transportMode: TransportMode,
        samples: [LocationSample]
    ) throws -> Bool
    func upsertMove(
        startPlace: VisitPlace,
        endPlace: VisitPlace,
        startDate: Date,
        endDate: Date,
        transportMode: TransportMode,
        distanceMeters: Double,
        stepCount: Int?,
        samples: [LocationSample]
    ) throws -> MoveSegment
    func setAutomaticLabel(_ label: String, for placeID: UUID) throws
    func saveIfNeeded() throws
}

struct HistoricalDeduplicationReport {
    let removedDayTimelineCount: Int
    let removedPlaceCount: Int
    let removedMoveCount: Int

    var totalRemovedCount: Int {
        removedDayTimelineCount + removedPlaceCount + removedMoveCount
    }
}

struct TimelineDeduplicationUndoSnapshot: Codable {
    let capturedAt: Date
    let dayTimelines: [DayTimelineSnapshot]
    let places: [VisitPlaceSnapshot]
    let moves: [MoveSegmentSnapshot]
    let samples: [LocationSampleSnapshot]
}

struct DayTimelineSnapshot: Codable {
    let dayKey: String
    let dayStart: Date
    let createdAt: Date
}

struct VisitPlaceSnapshot: Codable {
    let id: UUID
    let deviceIdentifier: String?
    let arrivalDate: Date
    let departureDate: Date?
    let latitude: Double
    let longitude: Double
    let horizontalAccuracy: Double
    let userLabel: String?
    let autoLabel: String?
    let comment: String?
    let provenanceRawValue: String?
    let photoAssetIDsRawValue: String?
    let createdAt: Date
    let dayKey: String?
    var regularPlaceID: UUID? = nil
    var regularPlaceName: String? = nil
    var regularPlaceAssignmentIsManual: Bool? = nil
    var departureIsInferred: Bool? = nil
    var timeZoneIdentifier: String? = nil
}

struct MoveSegmentSnapshot: Codable {
    let id: UUID
    let deviceIdentifier: String?
    let dedupeKey: String
    let startDate: Date
    let endDate: Date
    let transportModeRawValue: String
    let transportModeProvenanceRawValue: String?
    let distanceMeters: Double
    let stepCount: Int?
    let comment: String?
    let isExcludedFromConnectionStatistics: Bool?
    let createdAt: Date
    let startPlaceID: UUID?
    let endPlaceID: UUID?
    let dayKey: String?
    let routeCacheSignature: String?
    let routeCacheCoordinatesData: Data?
    let manualRouteCoordinatesData: Data?
    let flightMetadataData: Data?
    var reconstructionAnchorsData: Data? = nil
    var transportModeConfidenceRawValue: String? = nil
}

struct LocationSampleSnapshot: Codable {
    let dedupeKey: String
    let deviceIdentifier: String?
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    let speed: Double
    let sourceRawValue: String
    let createdAt: Date
    let dayKey: String?
    let moveID: UUID?
}

enum TimelineDeduplicationSnapshotStore {
    enum SnapshotError: Error {
        case missingSnapshot
    }

    private static let filename = "timeline-deduplication-undo-snapshot.json"
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static var hasSnapshot: Bool {
        FileManager.default.fileExists(atPath: snapshotURL.path)
    }

    static func save(_ snapshot: TimelineDeduplicationUndoSnapshot) throws {
        let data = try encoder.encode(snapshot)
        let directory = snapshotURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: snapshotURL, options: .atomic)
    }

    static func load() throws -> TimelineDeduplicationUndoSnapshot {
        guard hasSnapshot else {
            throw SnapshotError.missingSnapshot
        }

        let data = try Data(contentsOf: snapshotURL)
        return try decoder.decode(TimelineDeduplicationUndoSnapshot.self, from: data)
    }

    static func clear() throws {
        guard hasSnapshot else { return }
        try FileManager.default.removeItem(at: snapshotURL)
    }

    private static var snapshotURL: URL {
        let fileManager = FileManager.default
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let movesDirectory = appSupport.appendingPathComponent("Moves", isDirectory: true)
        return movesDirectory.appendingPathComponent(filename, isDirectory: false)
    }
}

final class SwiftDataTimelineRepository: TimelineRepository {
    private let modelContext: ModelContext
    private let deviceIdentifier: String
    private static let placeDedupeArrivalWindow: TimeInterval = 3 * 60
    private static let placeDedupeDepartureWindow: TimeInterval = 3 * 60
    private static let placeDedupeDistanceThreshold: CLLocationDistance = 90
    private static let coveredStopDistanceThreshold: CLLocationDistance = 200
    private static let moveDedupeTimeWindow: TimeInterval = 3 * 60
    private static let moveDedupeDurationWindow: TimeInterval = 4 * 60
    private static let moveDedupeDistanceAbsoluteThreshold: CLLocationDistance = 220
    private static let moveDedupeDistanceRelativeThreshold: Double = 0.14
    private static let moveDedupeEndpointDistanceThreshold: CLLocationDistance = 140
    private static let moveParallelEndpointDistanceThreshold: CLLocationDistance = 320
    private static let moveParallelTimeWindow: TimeInterval = 5 * 60
    private static let containedMoveSearchWindow: TimeInterval = 3 * 60 * 60
    private static let containedMoveMinimumCoverage = 0.90
    private static let containedMoveArrivalTolerance: TimeInterval = 2 * 60
    private static let containedMoveSampleTimeTolerance: TimeInterval = 3 * 60
    private static let containedMoveMaximumSampleDistance: CLLocationDistance = 250
    private static let moveTransientStayMaximumDuration: TimeInterval = 8 * 60
    private static let synthesizedStayMinimumGap: TimeInterval = 10 * 60
    private static let synthesizedStayTimeTolerance: TimeInterval = 60
    private static let placeNeighborMoveWindow: TimeInterval = 4 * 60 * 60
    private static let placeNeighborMoveInferenceSlack: TimeInterval = 20 * 60
    private static let placeNeighborMoveEndpointDistanceThreshold: CLLocationDistance = 180

    init(
        modelContainer: ModelContainer,
        deviceIdentifier: String = DeviceIdentityStore.currentIdentifier
    ) {
        self.modelContext = ModelContext(modelContainer)
        self.deviceIdentifier = deviceIdentifier
    }

    init(
        modelContext: ModelContext,
        deviceIdentifier: String = DeviceIdentityStore.currentIdentifier
    ) {
        self.modelContext = modelContext
        self.deviceIdentifier = deviceIdentifier
    }

    private func belongsToCurrentDevice(_ recordDeviceIdentifier: String) -> Bool {
        // Legacy records predate device attribution and remain available during
        // migration. New records must never be assembled across two phones.
        recordDeviceIdentifier.isEmpty || recordDeviceIdentifier == deviceIdentifier
    }

    func createUndoSnapshot() throws -> TimelineDeduplicationUndoSnapshot {
        let dayTimelines = try modelContext.fetch(
            FetchDescriptor<DayTimeline>(
                sortBy: [SortDescriptor(\DayTimeline.dayStart, order: .forward)]
            )
        )
        let places = try modelContext.fetch(
            FetchDescriptor<VisitPlace>(
                sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .forward)]
            )
        )
        let moves = try modelContext.fetch(
            FetchDescriptor<MoveSegment>(
                sortBy: [SortDescriptor(\MoveSegment.startDate, order: .forward)]
            )
        )
        let samples = try modelContext.fetch(
            FetchDescriptor<LocationSample>(
                sortBy: [SortDescriptor(\LocationSample.timestamp, order: .forward)]
            )
        )

        return TimelineDeduplicationUndoSnapshot(
            capturedAt: .now,
            dayTimelines: dayTimelines.map { timeline in
                DayTimelineSnapshot(
                    dayKey: timeline.dayKey,
                    dayStart: timeline.dayStart,
                    createdAt: timeline.createdAt
                )
            },
            places: places.map { place in
                VisitPlaceSnapshot(
                    id: place.id,
                    deviceIdentifier: place.deviceIdentifier,
                    arrivalDate: place.arrivalDate,
                    departureDate: place.departureDate,
                    latitude: place.latitude,
                    longitude: place.longitude,
                    horizontalAccuracy: place.horizontalAccuracy,
                    userLabel: place.userLabel,
                    autoLabel: place.autoLabel,
                    comment: place.comment,
                    provenanceRawValue: place.provenanceRawValue,
                    photoAssetIDsRawValue: place.photoAssetIDsRawValue,
                    createdAt: place.createdAt,
                    dayKey: place.dayTimeline?.dayKey,
                    regularPlaceID: place.regularPlaceID,
                    regularPlaceName: place.regularPlaceName,
                    regularPlaceAssignmentIsManual: place.regularPlaceAssignmentIsManual,
                    departureIsInferred: place.departureIsInferred,
                    timeZoneIdentifier: place.timeZoneIdentifier
                )
            },
            moves: moves.map { move in
                MoveSegmentSnapshot(
                    id: move.id,
                    deviceIdentifier: move.deviceIdentifier,
                    dedupeKey: move.dedupeKey,
                    startDate: move.startDate,
                    endDate: move.endDate,
                    transportModeRawValue: move.transportModeRawValue,
                    transportModeProvenanceRawValue: move.transportModeProvenanceRawValue,
                    distanceMeters: move.distanceMeters,
                    stepCount: move.stepCount,
                    comment: move.comment,
                    isExcludedFromConnectionStatistics: move.isExcludedFromConnectionStatistics,
                    createdAt: move.createdAt,
                    startPlaceID: move.startPlace?.id,
                    endPlaceID: move.endPlace?.id,
                    dayKey: move.dayTimeline?.dayKey,
                    routeCacheSignature: move.routeCacheSignature,
                    routeCacheCoordinatesData: move.routeCacheCoordinatesData,
                    manualRouteCoordinatesData: move.manualRouteCoordinatesData,
                    flightMetadataData: move.flightMetadataData,
                    reconstructionAnchorsData: move.reconstructionAnchorsData,
                    transportModeConfidenceRawValue: move.transportModeConfidenceRawValue
                )
            },
            samples: samples.map { sample in
                LocationSampleSnapshot(
                    dedupeKey: sample.dedupeKey,
                    deviceIdentifier: sample.deviceIdentifier,
                    timestamp: sample.timestamp,
                    latitude: sample.latitude,
                    longitude: sample.longitude,
                    altitude: sample.altitude,
                    horizontalAccuracy: sample.horizontalAccuracy,
                    speed: sample.speed,
                    sourceRawValue: sample.sourceRawValue,
                    createdAt: sample.createdAt,
                    dayKey: sample.dayTimeline?.dayKey,
                    moveID: sample.moveSegment?.id
                )
            }
        )
    }

    func restoreFromUndoSnapshot(_ snapshot: TimelineDeduplicationUndoSnapshot) throws {
        try deleteAllTimelineData()

        var timelinesByDayKey: [String: DayTimeline] = [:]
        timelinesByDayKey.reserveCapacity(snapshot.dayTimelines.count)

        for timelineSnapshot in snapshot.dayTimelines {
            let timeline = DayTimeline(dayStart: timelineSnapshot.dayStart)
            timeline.dayKey = timelineSnapshot.dayKey
            timeline.dayStart = timelineSnapshot.dayStart
            timeline.createdAt = timelineSnapshot.createdAt
            modelContext.insert(timeline)

            if timelinesByDayKey[timelineSnapshot.dayKey] == nil {
                timelinesByDayKey[timelineSnapshot.dayKey] = timeline
            }
        }

        var placesByID: [UUID: VisitPlace] = [:]
        placesByID.reserveCapacity(snapshot.places.count)

        for placeSnapshot in snapshot.places {
            let place = VisitPlace(
                arrivalDate: placeSnapshot.arrivalDate,
                departureDate: placeSnapshot.departureDate,
                latitude: placeSnapshot.latitude,
                longitude: placeSnapshot.longitude,
                horizontalAccuracy: placeSnapshot.horizontalAccuracy,
                userLabel: placeSnapshot.userLabel,
                autoLabel: placeSnapshot.autoLabel,
                comment: placeSnapshot.comment
            )
            place.departureIsInferred = placeSnapshot.departureIsInferred
            place.timeZoneIdentifier = placeSnapshot.timeZoneIdentifier
            place.id = placeSnapshot.id
            place.deviceIdentifier = placeSnapshot.deviceIdentifier ?? ""
            place.createdAt = placeSnapshot.createdAt
            place.regularPlaceID = placeSnapshot.regularPlaceID
            place.regularPlaceName = placeSnapshot.regularPlaceName
            place.regularPlaceAssignmentIsManual = placeSnapshot.regularPlaceAssignmentIsManual
            place.provenanceRawValue = placeSnapshot.provenanceRawValue
            place.photoAssetIDsRawValue = placeSnapshot.photoAssetIDsRawValue
            if let dayKey = placeSnapshot.dayKey {
                place.dayTimeline = timelinesByDayKey[dayKey]
            }
            modelContext.insert(place)
            placesByID[place.id] = place
        }

        var movesByID: [UUID: MoveSegment] = [:]
        movesByID.reserveCapacity(snapshot.moves.count)

        for moveSnapshot in snapshot.moves {
            let move = MoveSegment(
                dedupeKey: moveSnapshot.dedupeKey,
                startDate: moveSnapshot.startDate,
                endDate: moveSnapshot.endDate,
                transportMode: TransportMode(rawValue: moveSnapshot.transportModeRawValue) ?? .unknown,
                distanceMeters: moveSnapshot.distanceMeters,
                stepCount: moveSnapshot.stepCount,
                comment: moveSnapshot.comment
            )
            move.id = moveSnapshot.id
            move.deviceIdentifier = moveSnapshot.deviceIdentifier ?? ""
            move.createdAt = moveSnapshot.createdAt
            move.isExcludedFromConnectionStatistics = moveSnapshot.isExcludedFromConnectionStatistics ?? false
            move.transportModeRawValue = moveSnapshot.transportModeRawValue
            move.transportModeProvenanceRawValue = moveSnapshot.transportModeProvenanceRawValue ?? TransportModeProvenance.automatic.rawValue
            move.routeCacheSignature = moveSnapshot.routeCacheSignature
            move.routeCacheCoordinatesData = moveSnapshot.routeCacheCoordinatesData
            move.manualRouteCoordinatesData = moveSnapshot.manualRouteCoordinatesData
            move.flightMetadataData = moveSnapshot.flightMetadataData
            move.reconstructionAnchorsData = moveSnapshot.reconstructionAnchorsData
            move.transportModeConfidenceRawValue = moveSnapshot.transportModeConfidenceRawValue
            if let dayKey = moveSnapshot.dayKey {
                move.dayTimeline = timelinesByDayKey[dayKey]
            }
            move.startPlace = moveSnapshot.startPlaceID.flatMap { placesByID[$0] }
            move.endPlace = moveSnapshot.endPlaceID.flatMap { placesByID[$0] }
            modelContext.insert(move)
            movesByID[move.id] = move
        }

        for sampleSnapshot in snapshot.samples {
            let location = CLLocation(
                coordinate: CLLocationCoordinate2D(
                    latitude: sampleSnapshot.latitude,
                    longitude: sampleSnapshot.longitude
                ),
                altitude: sampleSnapshot.altitude,
                horizontalAccuracy: sampleSnapshot.horizontalAccuracy,
                verticalAccuracy: -1,
                course: -1,
                speed: sampleSnapshot.speed,
                timestamp: sampleSnapshot.timestamp
            )
            let sample = LocationSample(
                location: location,
                source: LocationSampleSource(rawValue: sampleSnapshot.sourceRawValue) ?? .significantChange,
                dedupeKey: sampleSnapshot.dedupeKey,
                deviceIdentifier: sampleSnapshot.deviceIdentifier ?? ""
            )
            sample.timestamp = sampleSnapshot.timestamp
            sample.latitude = sampleSnapshot.latitude
            sample.longitude = sampleSnapshot.longitude
            sample.altitude = sampleSnapshot.altitude
            sample.horizontalAccuracy = sampleSnapshot.horizontalAccuracy
            sample.speed = sampleSnapshot.speed
            sample.sourceRawValue = sampleSnapshot.sourceRawValue
            sample.createdAt = sampleSnapshot.createdAt
            if let dayKey = sampleSnapshot.dayKey {
                sample.dayTimeline = timelinesByDayKey[dayKey]
            }
            if let moveID = sampleSnapshot.moveID {
                sample.moveSegment = movesByID[moveID]
            }
            modelContext.insert(sample)
        }

        try saveIfNeeded()
    }

    func runHistoricalDeduplication() throws -> HistoricalDeduplicationReport {
        let removedDayTimelineCount = try mergeDuplicateDayTimelines()
        let definitions = try regularPlaceDefinitions()
        let placeCountBefore = try modelContext.fetchCount(FetchDescriptor<VisitPlace>())
        let moveCountBefore = try modelContext.fetchCount(FetchDescriptor<MoveSegment>())

        let placeIDs = try modelContext.fetch(
            FetchDescriptor<VisitPlace>(
                sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .forward)]
            )
        )
        .map(\.id)

        for placeID in placeIDs {
            guard let place = try findPlace(byID: placeID) else { continue }
            _ = try collapseDuplicatePlaces(around: place, definitions: definitions)
        }

        let moveIDs = try modelContext.fetch(
            FetchDescriptor<MoveSegment>(
                sortBy: [SortDescriptor(\MoveSegment.startDate, order: .forward)]
            )
        )
        .map(\.id)

        for moveID in moveIDs {
            guard let move = try move(withID: moveID) else { continue }
            _ = try collapseDuplicateMoves(around: move)
        }

        try repairMissingStaysAroundMoves()
        try saveIfNeeded()

        let placeCountAfter = try modelContext.fetchCount(FetchDescriptor<VisitPlace>())
        let moveCountAfter = try modelContext.fetchCount(FetchDescriptor<MoveSegment>())

        return HistoricalDeduplicationReport(
            removedDayTimelineCount: removedDayTimelineCount,
            removedPlaceCount: max(placeCountBefore - placeCountAfter, 0),
            removedMoveCount: max(moveCountBefore - moveCountAfter, 0)
        )
    }

    /// CloudKit identifies model objects by record identity, not by `dayKey`. Two devices can
    /// therefore create the same calendar day before either sees the other's record. Reparent
    /// every child before deleting the redundant records so cascade deletion cannot remove data.
    @discardableResult
    func mergeDuplicateDayTimelines(onlyDayKeys dayKeys: Set<String>? = nil) throws -> Int {
        var descriptor = FetchDescriptor<DayTimeline>(
            sortBy: [
                SortDescriptor(\DayTimeline.createdAt, order: .forward),
                SortDescriptor(\DayTimeline.dayStart, order: .forward),
            ]
        )
        if let dayKeys {
            guard !dayKeys.isEmpty else { return 0 }
            let persistedKeys = Array(dayKeys)
            descriptor.predicate = #Predicate { persistedKeys.contains($0.dayKey) || $0.dayKey.isEmpty }
        }
        let timelines = try modelContext.fetch(descriptor)

        let groups = Dictionary(grouping: timelines) { timeline in
            timeline.dayKey.isEmpty
                ? DayTimeline.makeDayKey(for: timeline.dayStart)
                : timeline.dayKey
        }
        var duplicatesToDelete: [DayTimeline] = []

        for (dayKey, group) in groups where group.count > 1 {
            guard dayKeys?.contains(dayKey) != false else { continue }
            guard let canonical = group.first else { continue }
            canonical.dayKey = dayKey
            canonical.dayStart = group.map(\.dayStart).min() ?? canonical.dayStart
            canonical.createdAt = group.map(\.createdAt).min() ?? canonical.createdAt

            for duplicate in group.dropFirst() {
                Array(duplicate.places).forEach { $0.dayTimeline = canonical }
                Array(duplicate.moves).forEach { $0.dayTimeline = canonical }
                Array(duplicate.samples).forEach { $0.dayTimeline = canonical }
                duplicatesToDelete.append(duplicate)
            }
        }

        guard !duplicatesToDelete.isEmpty else { return 0 }

        // Persist the new parents before applying the cascade deletes.
        try saveIfNeeded()
        duplicatesToDelete.forEach(modelContext.delete)
        try saveIfNeeded()
        return duplicatesToDelete.count
    }

    func addOrUpdateVisit(from visit: CLVisit) throws -> VisitPlace {
        let definitions = try regularPlaceDefinitions()
        var recognitionDiagnostics = RegularPlaceRecognitionDiagnostics(definitions: definitions, source: "OSVisit")
        recognitionDiagnostics.record(coordinate: visit.coordinate, accuracy: visit.horizontalAccuracy)
        defer { recognitionDiagnostics.log() }
        let arrival = normalizedArrivalDate(for: visit)
        let departure = normalizedDepartureDate(for: visit)

        let existing = try existingVisit(near: arrival, coordinate: visit.coordinate)
            ?? inferredVisit(containing: arrival, coordinate: visit.coordinate)
        if let existing {
            if existing.provenance == .inferredLocationSamples {
                existing.arrivalDate = arrival
                existing.latitude = visit.coordinate.latitude
                existing.longitude = visit.coordinate.longitude
                existing.horizontalAccuracy = visit.horizontalAccuracy
                existing.departureDate = departure
                existing.departureIsInferred = nil
                existing.provenance = .moves
                if existing.autoLabel == "Inferred stop" || existing.autoLabel == "Possible stay" { existing.autoLabel = nil }
            }
            // An arrival-only redelivery keeps whatever departure is already known.
            if let departure {
                existing.departureDate = departure
                existing.departureIsInferred = nil
            }
            existing.horizontalAccuracy = min(existing.horizontalAccuracy, visit.horizontalAccuracy)
            RegularPlaceMatcher.refreshAutomaticAssociation(of: existing, coordinate: visit.coordinate,
                                                            accuracy: visit.horizontalAccuracy, definitions: definitions)
            existing.dayTimeline = try timeline(for: arrival)
            let canonical = try collapseDuplicatePlaces(around: existing, definitions: definitions)
            try absorbEstimatedStays(into: canonical, definitions: definitions)
            try saveIfNeeded()
            postVisitChange(canonical)
            return canonical
        }

        let regularPlace = RegularPlaceMatcher.automaticMatch(coordinate: visit.coordinate,
                                                              accuracy: visit.horizontalAccuracy, among: definitions)

        let place = VisitPlace(
            arrivalDate: arrival,
            departureDate: departure,
            latitude: visit.coordinate.latitude,
            longitude: visit.coordinate.longitude,
            horizontalAccuracy: visit.horizontalAccuracy,
            userLabel: nil
        )
        place.regularPlaceID = regularPlace?.id
        place.regularPlaceName = regularPlace?.name
        if regularPlace != nil { place.regularPlaceAssignmentIsManual = false }
        place.deviceIdentifier = deviceIdentifier
        place.dayTimeline = try timeline(for: arrival)
        modelContext.insert(place)
        let canonical = try collapseDuplicatePlaces(around: place, definitions: definitions)
        try absorbEstimatedStays(into: canonical, definitions: definitions)
        try saveIfNeeded()
        postVisitChange(canonical)
        return canonical
    }

    private func inferredVisit(containing arrival: Date, coordinate: CLLocationCoordinate2D) throws -> VisitPlace? {
        let source = VisitPlaceProvenance.inferredLocationSamples.rawValue
        var query = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { $0.provenanceRawValue == source && $0.arrivalDate <= arrival },
            sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
        )
        query.fetchLimit = 24
        return try modelContext.fetch(query).first {
            belongsToCurrentDevice($0.deviceIdentifier)
                && ($0.departureDate ?? $0.arrivalDate) >= arrival
                && Self.distanceMeters(from: $0.coordinate, to: coordinate) <= max(100, $0.horizontalAccuracy)
        }
    }

    /// A device is only ever in one place, so an estimate made while a stay was
    /// observed is that stay. Indoors, in a terminal for example, the two can
    /// lie further apart than the usual duplicate reach.
    private static func observedStay(_ place: VisitPlace, covers start: Date, to end: Date,
                                     at coordinate: CLLocationCoordinate2D) -> Bool {
        guard place.provenance != .inferredLocationSamples, place.departureIsInferred != true,
              let departure = place.departureDate, departure != .distantFuture else { return false }
        return place.arrivalDate <= start.addingTimeInterval(placeDedupeArrivalWindow)
            && departure >= end.addingTimeInterval(-placeDedupeArrivalWindow)
            && distanceMeters(from: place.coordinate, to: coordinate) <= coveredStopDistanceThreshold
    }

    /// Nothing the user added or protected depends on this stay.
    private func isRebuildableStop(_ place: VisitPlace) -> Bool {
        !place.hasAuthoritativeRegularPlaceAssignment
            && place.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            && place.comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            && (place.incomingMoves + place.outgoingMoves).allSatisfy(isEligibleForJourneyReconstruction)
    }

    /// Folds inferred stops, visits closed by estimate and arrival-only reports
    /// of the same visit into an observed stay.
    @discardableResult
    private func absorbEstimatedStays(into visit: VisitPlace,
                                      definitions: [RegularPlaceDefinitionDTO]) throws -> Bool {
        guard visit.provenance != .inferredLocationSamples, visit.departureIsInferred != true,
              let departure = visit.departureDate, departure != .distantFuture else { return false }
        let earliest = visit.arrivalDate.addingTimeInterval(-Self.placeDedupeArrivalWindow)
        var query = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { $0.arrivalDate >= earliest && $0.arrivalDate <= departure }
        )
        query.fetchLimit = 24
        var absorbed = false
        for stop in try modelContext.fetch(query) {
            guard stop.id != visit.id, !stop.isDeleted,
                  stop.deviceIdentifier == visit.deviceIdentifier,
                  stop.photoAssetIDsRawValue == nil else { continue }
            let isEstimate = stop.provenance == .inferredLocationSamples || stop.departureIsInferred == true
            let sameArrival = abs(stop.arrivalDate.timeIntervalSince(visit.arrivalDate))
                <= Self.placeDedupeArrivalWindow
            // With the same arrival an estimated end says nothing; a later stop
            // must lie within the observed stay as a whole.
            let end = sameArrival ? stop.arrivalDate : stop.departureDate ?? stop.arrivalDate
            guard isEstimate || (stop.departureDate == nil && sameArrival),
                  Self.observedStay(visit, covers: stop.arrivalDate, to: end, at: stop.coordinate),
                  isRebuildableStop(stop) else { continue }
            if visit.autoLabel?.isEmpty ?? true, stop.autoLabel != "Inferred stop",
               stop.autoLabel != "Possible stay" {
                visit.autoLabel = stop.autoLabel
            }
            RegularPlaceMatcher.mergeAssociation(from: stop, into: visit, definitions: definitions)
            detachInferredJourneyVisit(stop, replacingWith: visit)
            modelContext.delete(stop)
            absorbed = true
        }
        return absorbed
    }

    func appendSamples(from locations: [CLLocation], source: LocationSampleSource) throws -> [LocationSample] {
        try appendSamples(from: locations, source: source, saveImmediately: true)
    }

    func appendSamples(
        from locations: [CLLocation],
        source: LocationSampleSource,
        saveImmediately: Bool
    ) throws -> [LocationSample] {
        let inserted = try insertSamples(from: locations, source: source)
        if saveImmediately {
            try saveIfNeeded()
            postChange(.movesLocationSamplesDidChange, dates: inserted.map(\.timestamp))
        }
        return inserted
    }

    private func insertSamples(from locations: [CLLocation], source: LocationSampleSource) throws -> [LocationSample] {
        guard !locations.isEmpty else { return [] }

        var inserted: [LocationSample] = []
        inserted.reserveCapacity(locations.count)

        for location in locations {
            let dedupeKey = Self.makeSampleDedupeKey(for: location)
            // Keep a detailed route as a separate source from an existing sparse phone
            // sample, even when the coordinates happen to be identical. This allows an
            // imported Garmin/Suunto route to become the preferred display route while the
            // phone trace remains available as a fallback/comparison route. Re-imports stay
            // idempotent because an existing route sample with the same key is reused.
            let exactMatches = try findSamples(byDedupeKey: dedupeKey)
            // Only the same fix delivered twice is merged. A nearby one is a separate
            // observation, and every observation is kept so that trips can be rebuilt.
            let existing = source.preservesRouteResolution
                ? exactMatches.first(where: { $0.source.isRouteTrack })
                : exactMatches.first
            if let existing {
                existing.source = Self.preferredSource(existing: existing.source, new: source)
                inserted.append(existing)
                continue
            }

            let sample = LocationSample(
                location: location,
                source: source,
                dedupeKey: dedupeKey,
                deviceIdentifier: deviceIdentifier
            )
            sample.dayTimeline = try timeline(for: location.timestamp)
            modelContext.insert(sample)
            inserted.append(sample)
        }

        return inserted
    }

    @discardableResult
    func importRouteTrack(
        locations: [CLLocation],
        source: LocationSampleSource,
        transportMode: TransportMode,
        resolvePlaceNames: Bool = true,
        continuingFrom visit: VisitPlace? = nil,
        saveImmediately: Bool = true
    ) throws -> MoveSegment? {
        let orderedLocations = locations
            .filter {
                CLLocationCoordinate2DIsValid($0.coordinate)
                    && $0.horizontalAccuracy >= 0
                    && $0.horizontalAccuracy <= 200
                    && $0.timestamp.timeIntervalSinceReferenceDate.isFinite
            }
            .sorted(by: { $0.timestamp < $1.timestamp })

        guard let firstLocation = orderedLocations.first,
              let lastLocation = orderedLocations.last,
              lastLocation.timestamp > firstLocation.timestamp else {
            return nil
        }

        // Dense file routes are authoritative in importedRouteData. Keeping one
        // SwiftData entity per point would duplicate the same payload in CloudKit
        // and can backlog unrelated live Places/Moves. Legacy and live route
        // sources continue to use LocationSample rows.
        let samples: [LocationSample]
        if source == .fileRouteImport {
            samples = []
        } else {
            samples = try insertSamples(from: orderedLocations, source: source)
        }
        let distance = Self.totalDistance(for: orderedLocations)

        let startPlace: VisitPlace
        if let visit {
            visit.departureDate = firstLocation.timestamp
            visit.departureIsInferred = nil
            startPlace = visit
        } else {
            startPlace = try routeEndpointPlace(
                at: firstLocation,
                arrivalDate: firstLocation.timestamp,
                departureDate: firstLocation.timestamp,
                resolvePlaceName: resolvePlaceNames
            )
        }
        let endPlace = try routeEndpointPlace(
            at: lastLocation,
            arrivalDate: lastLocation.timestamp,
            departureDate: nil,
            resolvePlaceName: resolvePlaceNames
        )

        let move = try upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: firstLocation.timestamp,
            endDate: lastLocation.timestamp,
            transportMode: transportMode,
            distanceMeters: distance,
            stepCount: nil,
            samples: samples,
            saveImmediately: saveImmediately,
            transportModeProvenance: source == .fileRouteImport
                ? .imported
                : (source == .healthWorkoutRoute ? .healthWorkout : .automatic)
        )

        if source == .fileRouteImport {
            move.importedRouteData = ImportedRoutePayloadCodec.encode(orderedLocations)
        }

        if saveImmediately {
            try saveIfNeeded()
            postChange(.movesLocationSamplesDidChange, dates: orderedLocations.map(\.timestamp))
        }
        return move
    }

    func latestPlace(before date: Date, excluding placeID: UUID?) throws -> VisitPlace? {
        var descriptor = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { place in
                place.arrivalDate < date
            },
            sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .reverse)]
        )
        descriptor.fetchLimit = 24

        let candidates = try modelContext.fetch(descriptor)
        return candidates.first {
            belongsToCurrentDevice($0.deviceIdentifier)
                && $0.id != placeID
                && ($0.departureDate ?? $0.arrivalDate) < date
        }
    }

    func placesForGapFilling(onDayWithKey dayKey: String) throws -> [VisitPlace] {
        var descriptor = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { timeline in
                timeline.dayKey == dayKey
            }
        )
        descriptor.fetchLimit = 1

        guard let timeline = try modelContext.fetch(descriptor).first else { return [] }
        var places = timeline.places
            .filter { belongsToCurrentDevice($0.deviceIdentifier) }
            .sorted { $0.arrivalDate < $1.arrivalDate }

        // The first move of a day normally starts at a visit that began the previous day
        // (for example, leaving home in the morning). Include that carried-over visit so a
        // retrospective repair produces the same move as live visit ingestion.
        if let firstPlace = places.first,
           let carriedOverPlace = try latestPlace(
               before: firstPlace.arrivalDate,
               excluding: firstPlace.id
           ) {
            places.insert(carriedOverPlace, at: 0)
        }

        return places
    }

    func samples(from startDate: Date, to endDate: Date) throws -> [LocationSample] {
        guard startDate <= endDate else { return [] }

        let descriptor = FetchDescriptor<LocationSample>(
            predicate: #Predicate { sample in
                sample.timestamp >= startDate && sample.timestamp <= endDate
            },
            sortBy: [SortDescriptor(\LocationSample.timestamp, order: .forward)]
        )

        return try modelContext.fetch(descriptor).filter {
            belongsToCurrentDevice($0.deviceIdentifier)
        }
    }

    func motionEvidence(recording observed: [MotionActivityInterval], from startDate: Date, to endDate: Date) throws -> MotionEvidence {
        try MotionEvidenceDay.record(observed, device: deviceIdentifier, context: modelContext)
        if modelContext.hasChanges { try modelContext.save() }
        let byDevice = startDate < endDate
            ? try MotionEvidenceDay.intervals(in: DateInterval(start: startDate, end: endDate), context: modelContext)
            : [:]
        return MotionEvidence(byDevice: byDevice, localDeviceIdentifier: deviceIdentifier)
    }

    /// Replay is scoped to a selected day, not a fixed record count. Database
    /// faults are batched so a dense day is never rejected or silently truncated.
    private func journeyRecords<Record: PersistentModel>(_ descriptor: FetchDescriptor<Record>) throws -> [Record] {
        // SwiftData's batched fetch API requires persisted-only descriptors.
        // Save prior capture/editor work first so protection sees current data.
        if modelContext.hasChanges { try modelContext.save() }
        var persisted = descriptor
        persisted.includePendingChanges = false
        return Array(try modelContext.fetch(persisted, batchSize: 256))
    }

    /// Retain the preceding observation and visit for each installation so day
    /// boundaries do not silently discard an outgoing anchor.
    /// The absolute time a recorded day's observations cover. A day is stored with
    /// the midnight where it began, so after flying west its later fixes lie
    /// more than 24 hours after `dayStart` and still belong to it.
    private func evidenceInterval(of day: DayTimeline) throws -> DateInterval {
        var start = day.dayStart
        var end = Calendar.current.date(byAdding: .day, value: 1, to: start)
            ?? start.addingTimeInterval(24 * 60 * 60)
        let key: String? = day.dayKey
        let lower = start.addingTimeInterval(-24 * 60 * 60), nominalStart = start
        var earliest = FetchDescriptor<LocationSample>(
            predicate: #Predicate {
                $0.timestamp >= lower && $0.timestamp < nominalStart && $0.dayTimeline?.dayKey == key
            },
            sortBy: [SortDescriptor(\.timestamp)]
        )
        earliest.fetchLimit = 1
        let upper = end.addingTimeInterval(24 * 60 * 60), nominalEnd = end
        var latest = FetchDescriptor<LocationSample>(
            predicate: #Predicate {
                $0.timestamp >= nominalEnd && $0.timestamp < upper && $0.dayTimeline?.dayKey == key
            },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        latest.fetchLimit = 1
        if let sample = try modelContext.fetch(earliest).first { start = sample.timestamp }
        // Callers use a half-open range.
        if let sample = try modelContext.fetch(latest).first { end = sample.timestamp.addingTimeInterval(1) }
        return DateInterval(start: start, end: end)
    }

    func journeyEvidence(onDayWithKey dayKey: String) throws -> JourneyReconstructionEvidence {
        var dayQuery = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == dayKey })
        dayQuery.fetchLimit = 1
        guard let day = try modelContext.fetch(dayQuery).first else {
            return JourneyReconstructionEvidence(samples: [], visits: [])
        }
        let span = try evidenceInterval(of: day)
        let start = span.start, end = span.end
        let samplesQuery = FetchDescriptor<LocationSample>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end },
            sortBy: [SortDescriptor(\.timestamp)]
        )
        var samples = try journeyRecords(samplesQuery)
        let boundaryStart = start.addingTimeInterval(-45 * 60)
        let representedDevices = Set(samples.map(\.deviceIdentifier))
        // One contextual row per installation, rather than a global cap that a
        // single densely recording device could exhaust before another device.
        for device in representedDevices.sorted() {
            var boundaryQuery = FetchDescriptor<LocationSample>(
                predicate: #Predicate {
                    $0.deviceIdentifier == device && $0.timestamp >= boundaryStart && $0.timestamp < start
                },
                sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
            )
            boundaryQuery.fetchLimit = 1
            guard let sample = try modelContext.fetch(boundaryQuery).first else { continue }
            if sample.source == .routeTracking, let owner = sample.moveSegment,
               owner.endDate < start, owner.transportMode != .plane,
               samples.lazy.filter({ $0.deviceIdentifier == device && $0.source == .routeTracking })
                .prefix(2).count == 2 {
                // Today's recording can start at its own first fix. Carrying
                // yesterday's owned fix into the window would make the
                // ownership checks reject the entire continuation.
                continue
            }
            samples.insert(sample, at: 0)
        }
        let lower = samples.map(\.timestamp).min() ?? start
        let visitsQuery = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { $0.arrivalDate >= lower && $0.arrivalDate < end },
            sortBy: [SortDescriptor(\.arrivalDate)]
        )
        var visits = try journeyRecords(visitsQuery)
        for device in representedDevices.sorted() {
            var previousVisitQuery = FetchDescriptor<VisitPlace>(
                predicate: #Predicate { $0.deviceIdentifier == device && $0.arrivalDate < lower },
                sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
            )
            previousVisitQuery.fetchLimit = 1
            if let place = try modelContext.fetch(previousVisitQuery).first { visits.insert(place, at: 0) }
        }
        return JourneyReconstructionEvidence(samples: samples, visits: visits)
    }

    /// Atomically refines only inferred history. Original sample entities and
    /// their day ownership survive every replay, including shared leg anchors.
    func reconcileJourney(
        windows: [ReconstructedJourneyWindow],
        onDayWithKey dayKey: String,
        replacingExisting: Bool
    ) throws -> [MoveSegment] {
        let ordered = windows.filter { !$0.samples.isEmpty && $0.endDate > $0.startDate }
            .sorted { $0.startDate < $1.startDate }
        guard let lower = ordered.map(\.startDate).min(),
              let upper = ordered.map(\.endDate).max() else { return [] }
        // Inferred journey times can fall inside the original observations
        // attached to a window. Validate all of the evidence at its actual time.
        var firstSampleDate = lower
        var lastSampleDate = upper
        for window in ordered {
            for sample in window.samples {
                firstSampleDate = min(firstSampleDate, sample.timestamp)
                lastSampleDate = max(lastSampleDate, sample.timestamp)
            }
        }
        let sampleStart = firstSampleDate
        let sampleEnd = lastSampleDate
        let sampleQuery = FetchDescriptor<LocationSample>(
            predicate: #Predicate { $0.timestamp >= sampleStart && $0.timestamp <= sampleEnd },
            sortBy: [SortDescriptor(\.timestamp)]
        )
        let originalSamples = try journeyRecords(sampleQuery)
        var samplesByKey: [String: LocationSample] = [:]
        for sample in originalSamples {
            samplesByKey[Self.journeySampleKey(sample)] = sample
        }
        for window in ordered {
            guard Set(window.samples.map(\.deviceIdentifier)).count == 1 else {
                throw JourneyReconstructionError.staleEvidence
            }
            for snapshot in window.samples {
                guard let original = samplesByKey[Self.journeySampleKey(snapshot)],
                      original.latitude == snapshot.latitude,
                      original.longitude == snapshot.longitude,
                      original.horizontalAccuracy == snapshot.horizontalAccuracy,
                      original.sourceRawValue == snapshot.sourceRawValue else {
                    throw JourneyReconstructionError.staleEvidence
                }
            }
        }
        let moveQuery = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { $0.startDate <= upper && $0.endDate >= lower },
            sortBy: [SortDescriptor(\.startDate)]
        )
        let existingMoves = try journeyRecords(moveQuery)
        let placeQuery = FetchDescriptor<VisitPlace>(
            predicate: #Predicate {
                $0.arrivalDate <= upper && ($0.arrivalDate >= lower
                    || ($0.departureDate != nil && $0.departureDate! >= lower))
            },
            sortBy: [SortDescriptor(\.arrivalDate)]
        )
        var existingPlaces = try journeyRecords(placeQuery)
        // An old open visit is not evidence that the user stayed there until
        // today. Include it only when an affected move explicitly references it.
        var placeIDs = Set(existingPlaces.map(\.id))
        for move in existingMoves {
            for place in [move.startPlace, move.endPlace].compactMap({ $0 }) {
                if placeIDs.insert(place.id).inserted { existingPlaces.append(place) }
            }
        }
        let evidenceKeys = Set(ordered.flatMap(\.samples).map(Self.journeySampleKey))
        let replaceable = existingMoves.filter { move in
            guard isEligibleForJourneyReconstruction(move), !move.samples.isEmpty,
                  move.samples.allSatisfy({ evidenceKeys.contains(Self.journeySampleKey($0)) }) else { return false }
            // Keep established motion-only history when a new pass no longer
            // has activity intervals. A replacement needs fresh motion or
            // observations showing travel during this move.
            if move.isMotionOnlyRoundTrip, !ordered.contains(where: { window in
                window.kind == .movement && window.samples.first?.deviceIdentifier == move.deviceIdentifier
                    && window.startDate < move.endDate && window.endDate > move.startDate
                    && (window.isMotionOnlyRoundTrip || Self.hasMeaningfulJourneyExcursion(
                        window.routeSamples.filter { $0.timestamp >= move.startDate && $0.timestamp <= move.endDate }
                    ))
            }) { return false }
            return move.dedupeKey.hasPrefix("journey-v2|") || replacingExisting
        }
        let originalKeysByMoveID = Dictionary(uniqueKeysWithValues: replaceable.map {
            ($0.id, Set($0.samples.map(Self.journeySampleKey)))
        })
        let replaceableIDs = Set(replaceable.map(\.id))
        let protectedMoves = existingMoves.filter { !replaceableIDs.contains($0.id) }
        var accepted = ordered.filter { window in
            guard let device = window.samples.first?.deviceIdentifier else { return false }
            // An untouched manual/imported/workout route wins over all automatic
            // windows, not merely over a matching endpoint pair. Live tracking on
            // this device is ordinary evidence: without it a tracked trip has no move.
            guard !window.samples.contains(where: {
                switch $0.source {
                case .fileRouteImport, .healthWorkoutRoute, .manualPreciseCapture, .watchRouteTracking: return true
                default: return false
                }
            }) else { return false }
            return !protectedMoves.contains {
                $0.deviceIdentifier == device && $0.startDate < window.endDate && $0.endDate > window.startDate
            } && !window.samples.contains { snapshot in
                guard let owner = samplesByKey[Self.journeySampleKey(snapshot)]?.moveSegment else { return false }
                return !replaceableIDs.contains(owner.id)
            }
        }
        // Never split just one side of a coarse move when protected history
        // blocks the rest: retaining its full interval would double-count travel.
        while !accepted.isEmpty {
            let acceptedKeys = Set(accepted.flatMap(\.samples).map(Self.journeySampleKey))
            let incomplete = replaceable.filter {
                !(originalKeysByMoveID[$0.id] ?? []).isSubset(of: acceptedKeys)
            }
            let remaining = accepted.filter { window in
                !incomplete.contains {
                    $0.deviceIdentifier == window.samples.first?.deviceIdentifier
                        && $0.startDate < window.endDate && $0.endDate > window.startDate
                }
            }
            if remaining.count == accepted.count { break }
            accepted = remaining
        }
        func hasExcursion(_ window: ReconstructedJourneyWindow) -> Bool {
            (window.kind == .movement || window.kind == .unknown)
                && (window.isMotionOnlyRoundTrip || Self.hasMeaningfulJourneyExcursion(window.routeSamples))
        }
        // A protected leg is never rewritten, but an endpoint it never had may
        // still be filled (for example after it was linked to a saved place).
        let unlinked = protectedMoves.compactMap { move -> (MoveSegment, ReconstructedJourneyWindow)? in
            guard move.dedupeKey.hasPrefix("journey-v2|"), move.startPlace == nil || move.endPlace == nil,
                  isEligibleForAutomaticContainmentReconciliation(move), !move.usesHighAccuracyRouteTracking,
                  let window = ordered.first(where: {
                      hasExcursion($0) && $0.samples.first?.deviceIdentifier == move.deviceIdentifier
                          && abs($0.startDate.timeIntervalSince(move.startDate)) < 1
                          && abs($0.endDate.timeIntervalSince(move.endDate)) < 1
                  }) else { return nil }
            return (move, window)
        }
        guard !accepted.isEmpty || !unlinked.isEmpty else { return [] }
        // Commit prior capture/editor work before establishing the rollback
        // boundary. A failed reconstruction must never roll back someone else's
        // pending samples or edits on this shared context.
        if modelContext.hasChanges { try modelContext.save() }
        let definitions = try regularPlaceDefinitions()
        var recognitionDiagnostics = RegularPlaceRecognitionDiagnostics(definitions: definitions, source: "inferred")
        defer { recognitionDiagnostics.log() }
        var changedMoves: [MoveSegment] = []
        var hasChanges = false
        var closedOriginDays = Set<String>()
        do {
            var places = existingPlaces
            let movementWindows = accepted.filter(hasExcursion)
            func openOrigin(for window: ReconstructedJourneyWindow,
                            anchor: TimelineSampleSnapshot) throws -> VisitPlace? {
                try openJourneyOrigin(matching: anchor, departure: window.startDate,
                                      movementWindows: movementWindows, replaceableIDs: replaceableIDs)
            }
            func departureOrigin(for window: ReconstructedJourneyWindow,
                                 first: TimelineSampleSnapshot) throws -> VisitPlace? {
                guard let origin = try openOrigin(for: window, anchor: first) else {
                    return journeyEndpoint(near: first, at: window.startDate, isDeparture: true, places: places)
                }
                if origin.departureDate != window.startDate {
                    origin.departureDate = window.startDate
                    origin.departureIsInferred = true
                    closedOriginDays.insert(DayTimeline.makeDayKey(for: origin.arrivalDate))
                    hasChanges = true
                }
                return origin
            }
            // A stay that is still open may have begun before the evidence
            // window. Offer it to stationary windows so they do not duplicate it.
            for window in accepted where window.kind == .stationary {
                guard let anchor = window.routeSamples.min(by: { $0.horizontalAccuracy < $1.horizontalAccuracy }),
                      let origin = try openOrigin(for: window, anchor: anchor),
                      !places.contains(where: { $0.id == origin.id }) else { continue }
                places.append(origin)
            }
            for window in accepted where window.kind == .stationary {
                guard let anchor = window.routeSamples.min(by: { $0.horizontalAccuracy < $1.horizontalAccuracy }),
                      anchor.horizontalAccuracy >= 0, anchor.horizontalAccuracy <= 250 else { continue }
                let coordinate = anchor.coordinate
                recognitionDiagnostics.record(coordinate: coordinate, accuracy: anchor.horizontalAccuracy)
                let extent = window.routeSamples.map {
                    Self.distanceMeters(from: coordinate, to: $0.coordinate)
                }.max() ?? 0
                let inferredAccuracy = max(20, anchor.horizontalAccuracy,
                    window.confidence == .weak ? extent : 0)
                let inferredLabel = window.confidence == .weak ? "Possible stay" : "Inferred stop"
                let recognitionAnchor = supportedRegularPlaceAnchor(in: window, definitions: definitions)
                let near = places.filter { place in
                    place.deviceIdentifier == anchor.deviceIdentifier
                        && place.arrivalDate <= window.endDate
                        && (place.departureDate ?? window.endDate) >= window.startDate
                        && (Self.distanceMeters(from: place.coordinate, to: coordinate)
                            <= max(100, place.horizontalAccuracy + inferredAccuracy)
                            || Self.observedStay(place, covers: window.startDate, to: window.endDate, at: coordinate))
                }
                // Actual CLVisit metadata and user labels are authoritative.
                if let authoritative = near.first(where: { $0.provenance != .inferredLocationSamples }) {
                    if RegularPlaceMatcher.refreshAutomaticAssociation(of: authoritative, definitions: definitions) {
                        hasChanges = true
                    }
                    for inferred in near where inferred.provenance == .inferredLocationSamples {
                        guard isRebuildableStop(inferred) else { continue }
                        let inferredID = inferred.id
                        if RegularPlaceMatcher.mergeAssociation(from: inferred, into: authoritative, definitions: definitions) {
                            hasChanges = true
                        }
                        detachInferredJourneyVisit(inferred, replacingWith: authoritative)
                        places.removeAll { $0.id == inferredID }
                        modelContext.delete(inferred)
                        hasChanges = true
                    }
                    continue
                }
                if let inferred = near.first(where: { $0.provenance == .inferredLocationSamples }) {
                    guard !inferred.hasAuthoritativeRegularPlaceAssignment,
                              inferred.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                          inferred.comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                          (inferred.incomingMoves + inferred.outgoingMoves).allSatisfy(isEligibleForJourneyReconstruction) else { continue }
                    if inferred.arrivalDate != window.startDate || inferred.departureDate != window.endDate
                        || inferred.latitude != coordinate.latitude || inferred.longitude != coordinate.longitude
                        || inferred.horizontalAccuracy != inferredAccuracy
                        || ((inferred.autoLabel == "Inferred stop" || inferred.autoLabel == "Possible stay")
                            && inferred.autoLabel != inferredLabel) {
                        inferred.arrivalDate = window.startDate
                        inferred.departureDate = window.endDate
                        inferred.latitude = coordinate.latitude
                        inferred.longitude = coordinate.longitude
                        inferred.horizontalAccuracy = inferredAccuracy
                        if inferred.autoLabel == "Inferred stop" || inferred.autoLabel == "Possible stay" {
                            inferred.autoLabel = inferredLabel
                        }
                        inferred.dayTimeline = try timeline(for: window.startDate)
                        hasChanges = true
                    }
                    if recognitionAnchor != nil || inferred.regularPlaceID != nil,
                       RegularPlaceMatcher.refreshAutomaticAssociation(of: inferred,
                        coordinate: recognitionAnchor?.coordinate ?? inferred.coordinate,
                        accuracy: recognitionAnchor?.horizontalAccuracy ?? inferred.horizontalAccuracy,
                        definitions: definitions) {
                        hasChanges = true
                    }
                    continue
                }
                let place = VisitPlace(
                    arrivalDate: window.startDate, departureDate: window.endDate,
                    latitude: coordinate.latitude, longitude: coordinate.longitude,
                    horizontalAccuracy: inferredAccuracy, autoLabel: inferredLabel
                )
                place.provenance = .inferredLocationSamples
                place.deviceIdentifier = anchor.deviceIdentifier
                if let recognitionAnchor {
                    RegularPlaceMatcher.refreshAutomaticAssociation(of: place, coordinate: recognitionAnchor.coordinate,
                                                                    accuracy: recognitionAnchor.horizontalAccuracy,
                                                                    definitions: definitions)
                }
                place.dayTimeline = try timeline(for: window.startDate)
                modelContext.insert(place)
                places.append(place)
                hasChanges = true
            }
            // An observation-derived dwell is rebuildable. Remove it only when
            // this complete evidence window no longer supports any stay there;
            // actual visits, annotations, and protected linked routes survive.
            let stationary = accepted.filter { $0.kind == .stationary }
            for inferred in places where !accepted.isEmpty && inferred.provenance == .inferredLocationSamples {
                guard !inferred.hasAuthoritativeRegularPlaceAssignment,
                      inferred.arrivalDate >= lower, (inferred.departureDate ?? inferred.arrivalDate) <= upper,
                      inferred.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                      inferred.comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                      (inferred.incomingMoves + inferred.outgoingMoves).allSatisfy(isEligibleForJourneyReconstruction),
                      !stationary.contains(where: { window in
                          window.samples.first?.deviceIdentifier == inferred.deviceIdentifier
                              && window.startDate <= (inferred.departureDate ?? inferred.arrivalDate)
                              && window.endDate >= inferred.arrivalDate
                      }) else { continue }
                let id = inferred.id
                detachInferredJourneyVisit(inferred)
                places.removeAll { $0.id == id }
                modelContext.delete(inferred)
                hasChanges = true
            }
            var usedMoveIDs = Set<UUID>()
            var claimedSampleKeys = Set<String>()
            // Later windows own a shared boundary fix. Both legs keep their
            // observed boundary geometry in reconstructionAnchorsData.
            for window in movementWindows.reversed() {
                guard let first = window.routeSamples.first, let last = window.routeSamples.last else { continue }
                let key = "journey-v2|\(first.deviceIdentifier)|\(window.startDate.timeIntervalSince1970)"
                let equivalent = replaceable.first { !usedMoveIDs.contains($0.id) && $0.dedupeKey == key }
                    ?? replaceable.first {
                        !usedMoveIDs.contains($0.id) && $0.deviceIdentifier == first.deviceIdentifier
                            && abs($0.startDate.timeIntervalSince(window.startDate)) < 1
                            && abs($0.endDate.timeIntervalSince(window.endDate)) < 1
                    }
                let assigned = window.samples.compactMap { snapshot -> LocationSample? in
                    let sampleKey = Self.journeySampleKey(snapshot)
                    guard claimedSampleKeys.insert(sampleKey).inserted else { return nil }
                    return samplesByKey[sampleKey]
                }
                let anchors: Data
                let distance: Double
                if window.isMotionOnlyRoundTrip {
                    anchors = MoveSegment.motionOnlyReconstructionAnchors
                    let previous = equivalent.flatMap { move in
                        move.isMotionOnlyRoundTrip && move.transportMode == window.transportMode
                            && abs(move.startDate.timeIntervalSince(window.startDate)) < 1
                            && abs(move.endDate.timeIntervalSince(window.endDate)) < 1
                            ? move.distanceMeters : nil
                    }
                    distance = [window.pedometerDistanceMeters, previous]
                        .compactMap { $0 }.first { $0.isFinite && $0 > 0 } ?? 0
                } else {
                    let coordinates = window.routeSamples.map(\.coordinate)
                    // Compared with the stored bytes below, so key order must be stable.
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .sortedKeys
                    // A tracked leg draws its own dense samples; only its ends may belong to a neighbour.
                    let isTracked = window.samples.contains { $0.source.isRouteTrack }
                    anchors = try encoder.encode((isTracked ? [first.coordinate, last.coordinate] : coordinates)
                        .map(RouteCoordinateStoragePoint.init))
                    distance = zip(coordinates, coordinates.dropFirst()).reduce(0.0) {
                        $0 + Self.distanceMeters(from: $1.0, to: $1.1)
                    }
                }
                let startPlace = try departureOrigin(for: window, first: first)
                var endPlace = journeyEndpoint(near: last, at: window.endDate, isDeparture: false, places: places)
                if endPlace?.id == startPlace?.id { endPlace = nil }
                let move = equivalent ?? MoveSegment(
                    dedupeKey: key, startDate: window.startDate, endDate: window.endDate,
                    transportMode: window.transportMode, distanceMeters: distance, stepCount: nil
                )
                if equivalent == nil { modelContext.insert(move) }
                // Without motion evidence, a leg older than the OS history must
                // not lose a classification that was made while it existed.
                var mode = window.kind == .unknown ? TransportMode.unknown : window.transportMode
                if let decision = window.evidence, decision.motionCoverage == 0, mode != .plane,
                   window.endDate < Date.now.addingTimeInterval(-7 * 24 * 60 * 60),
                   let previous = replaceable.first(where: {
                       $0.deviceIdentifier == first.deviceIdentifier && $0.transportMode != .unknown
                           && $0.transportMode != .plane
                           && min($0.endDate, window.endDate).timeIntervalSince(max($0.startDate, window.startDate))
                               >= window.endDate.timeIntervalSince(window.startDate) / 2
                   })?.transportMode {
                    mode = previous
                }
                if mode == .automotive, window.isRailUnchecked, replaceable.contains(where: {
                    $0.deviceIdentifier == first.deviceIdentifier && $0.transportMode == .train
                        && min($0.endDate, window.endDate).timeIntervalSince(max($0.startDate, window.startDate))
                            >= window.endDate.timeIntervalSince(window.startDate) / 2
                }) {
                    mode = .train
                }
                // A mode kept from an earlier pass keeps that pass's confidence.
                var confidence: String? = mode == window.transportMode
                    ? (window.confidence == .weak ? TransportModeConfidence.weak : .supported).rawValue
                    : replaceable.first(where: {
                        $0.deviceIdentifier == first.deviceIdentifier && $0.transportMode == mode
                            && $0.startDate < window.endDate && $0.endDate > window.startDate
                    })?.transportModeConfidenceRawValue
                if window.kind == .movement, !window.isMotionOnlyRoundTrip,
                   let learned = try learnedTransportMode(
                       replacing: mode, from: first.coordinate, to: last.coordinate,
                       distanceMeters: distance, startDate: window.startDate, endDate: window.endDate
                   ) {
                    mode = learned
                    confidence = TransportModeConfidence.supported.rawValue
                }
                usedMoveIDs.insert(move.id)
                let oldKeys = Set(move.samples.map(Self.journeySampleKey))
                let newKeys = Set(assigned.map(Self.journeySampleKey))
                // An explicit repair must also retry derived matching when the
                // inferred leg boundaries themselves have not changed.
                let changed = replacingExisting || equivalent == nil || move.startDate != window.startDate || move.endDate != window.endDate
                    || move.transportMode != mode || move.reconstructionAnchorsData != anchors
                    || move.startPlace?.id != startPlace?.id || move.endPlace?.id != endPlace?.id || oldKeys != newKeys
                    || (window.isMotionOnlyRoundTrip && move.distanceMeters != distance)
                    || (window.stepCount != nil && move.stepCount != window.stepCount)
                if changed {
                    move.dedupeKey = key
                    move.deviceIdentifier = first.deviceIdentifier
                    move.startDate = window.startDate
                    move.endDate = window.endDate
                    move.transportMode = mode
                    move.distanceMeters = distance
                    move.stepCount = window.stepCount ?? move.stepCount
                    move.startPlace = startPlace
                    move.endPlace = endPlace
                    move.dayTimeline = try timeline(for: window.startDate)
                    move.reconstructionAnchorsData = anchors
                    move.clearCachedRouteCoordinates()
                    for sample in move.samples where !newKeys.contains(Self.journeySampleKey(sample)) && sample.moveSegment?.id == move.id { sample.moveSegment = nil }
                    for sample in assigned { sample.moveSegment = move }
                    move.transportModeConfidenceRawValue = confidence
                    changedMoves.append(move)
                    hasChanges = true
                } else if move.transportModeConfidenceRawValue != nil,
                          move.transportModeConfidenceRawValue != confidence {
                    // Records without a stored confidence are never flagged later.
                    move.transportModeConfidenceRawValue = confidence
                    changedMoves.append(move)
                    hasChanges = true
                }
            }
            let acceptedKeys = Set(accepted.flatMap(\.samples).map(Self.journeySampleKey))
            for move in replaceable where !usedMoveIDs.contains(move.id) {
                // A partial plan must not erase unprocessed history.
                guard let originalKeys = originalKeysByMoveID[move.id], !originalKeys.isEmpty,
                      originalKeys.isSubset(of: acceptedKeys) else { continue }
                detachJourneyMove(move)
                modelContext.delete(move)
                hasChanges = true
            }
            for (move, window) in unlinked {
                guard let first = window.routeSamples.first, let last = window.routeSamples.last else { continue }
                var linked = false
                if move.startPlace == nil, let start = try departureOrigin(for: window, first: first),
                   start.id != move.endPlace?.id {
                    move.startPlace = start
                    linked = true
                }
                if move.endPlace == nil,
                   let end = journeyEndpoint(near: last, at: window.endDate, isDeparture: false, places: places),
                   end.id != move.startPlace?.id {
                    move.endPlace = end
                    linked = true
                }
                if linked {
                    changedMoves.append(move)
                    hasChanges = true
                }
            }
            // Also repairs duplicates stored before they were recognised.
            for visit in places where !visit.isDeleted {
                if try absorbEstimatedStays(into: visit, definitions: definitions) { hasChanges = true }
            }
            if hasChanges {
                try modelContext.save()
                let affectedDays = closedOriginDays.union(
                    [dayKey] + accepted.map { DayTimeline.makeDayKey(for: $0.startDate) }
                )
                for affectedDay in affectedDays { ExplorationIncrementalHooks.enqueueLiveDay(affectedDay) }
                NotificationCenter.default.post(name: .movesMoveDataDidChange, object: nil,
                                                userInfo: ["dayKeys": Array(affectedDays)])
                NotificationCenter.default.post(name: .movesVisitedPlaceDidChange, object: nil,
                                                userInfo: ["dayKeys": Array(affectedDays)])
            }
            return changedMoves.sorted { $0.startDate < $1.startDate }
        } catch {
            modelContext.rollback()
            throw error
        }
    }

    /// Clear both sides while all participants are still registered models.
    /// Deletion notifications may cause consumers to inspect these inverse
    /// collections before SwiftData has completed its own nullification pass.
    private func detachJourneyMove(_ move: MoveSegment) {
        let id = move.id
        let day = move.dayTimeline
        let start = move.startPlace
        let end = move.endPlace
        for sample in move.samples where sample.moveSegment?.id == id { sample.moveSegment = nil }
        move.samples = []
        move.startPlace = nil
        move.endPlace = nil
        move.dayTimeline = nil
        if let start { start.outgoingMoves = start.outgoingMoves.filter { !$0.isDeleted && $0.modelContext != nil && $0.id != id } }
        if let end { end.incomingMoves = end.incomingMoves.filter { !$0.isDeleted && $0.modelContext != nil && $0.id != id } }
        if let day { day.moves = day.moves.filter { !$0.isDeleted && $0.modelContext != nil && $0.id != id } }
    }

    private func detachInferredJourneyVisit(_ place: VisitPlace, replacingWith replacement: VisitPlace? = nil) {
        let id = place.id
        let day = place.dayTimeline
        let incoming = place.incomingMoves.filter { $0.endPlace?.id == id }
        let outgoing = place.outgoingMoves.filter { $0.startPlace?.id == id }
        for move in incoming { move.endPlace = nil }
        for move in outgoing { move.startPlace = nil }
        place.incomingMoves = []
        place.outgoingMoves = []
        place.dayTimeline = nil
        if let day { day.places = day.places.filter { !$0.isDeleted && $0.modelContext != nil && $0.id != id } }
        // Retarget only after the old inverse graph is detached, so clearing
        // the source collections cannot also clear the replacement's links.
        for move in incoming { move.endPlace = replacement }
        for move in outgoing { move.startPlace = replacement }
    }

    /// Movement needs an observation outside the origin's uncertainty area.
    /// Assess every original anchor, not only endpoint displacement: a genuine
    /// out-and-back can finish at exactly the coordinate where it started.
    private static func hasMeaningfulJourneyExcursion(_ samples: [TimelineSampleSnapshot]) -> Bool {
        guard samples.count >= 2, let origin = samples.first,
              CLLocationCoordinate2DIsValid(origin.coordinate), origin.horizontalAccuracy >= 0 else { return false }
        return samples.contains { sample in
            guard CLLocationCoordinate2DIsValid(sample.coordinate), sample.horizontalAccuracy >= 0 else { return false }
            let radius = max(25, origin.horizontalAccuracy + sample.horizontalAccuracy)
            return Self.distanceMeters(from: origin.coordinate, to: sample.coordinate) > radius
        }
    }

    private static func journeySampleKey(_ sample: LocationSample) -> String {
        "\(sample.deviceIdentifier)|\(sample.dedupeKey)|\(sample.timestamp.timeIntervalSinceReferenceDate)"
    }

    private static func journeySampleKey(_ sample: TimelineSampleSnapshot) -> String {
        "\(sample.deviceIdentifier)|\(sample.dedupeKey)|\(sample.timestamp.timeIntervalSinceReferenceDate)"
    }

    private func isEligibleForJourneyReconstruction(_ move: MoveSegment) -> Bool {
        guard isEligibleForAutomaticContainmentReconciliation(move) else { return false }
        // Only a move that reconstruction itself built from live tracking may change again.
        let tracks = move.samples.filter { $0.source.isRouteTrack }
        guard tracks.isEmpty || (move.dedupeKey.hasPrefix("journey-v2|")
                                 && tracks.allSatisfy { $0.source == .routeTracking }) else { return false }
        return !move.samples.contains { $0.source == .manualPreciseCapture }
            && [move.startPlace, move.endPlace].compactMap { $0 }.allSatisfy {
                !$0.hasAuthoritativeRegularPlaceAssignment
                    && $0.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
                    && $0.comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            }
    }

    private func supportedRegularPlaceAnchor(in window: ReconstructedJourneyWindow,
                                             definitions: [RegularPlaceDefinitionDTO]) -> TimelineSampleSnapshot? {
        let samples = window.routeSamples.filter { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy <= 250 }
        guard let best = samples.min(by: { $0.horizontalAccuracy < $1.horizontalAccuracy }),
              let definition = RegularPlaceMatcher.automaticMatch(coordinate: best.coordinate,
                  accuracy: best.horizontalAccuracy, among: definitions) else { return nil }
        if window.confidence == .supported { return best }
        // A broad Possible stay needs repeated precise observations at the same
        // saved place. A single good fix must not name an entire uncertain area.
        let corroborating = samples.filter {
            RegularPlaceMatcher.automaticMatch(coordinate: $0.coordinate, accuracy: $0.horizontalAccuracy,
                                               among: definitions)?.id == definition.id
        }
        guard let first = corroborating.map(\.timestamp).min(), let last = corroborating.map(\.timestamp).max(),
              last.timeIntervalSince(first) >= 60,
              samples.allSatisfy({ Self.distanceMeters(from: $0.coordinate, to: definition.coordinate)
                  <= definition.radiusMeters + $0.horizontalAccuracy }) else { return nil }
        return best
    }

    private func journeyEndpoint(
        near sample: TimelineSampleSnapshot, at timestamp: Date, isDeparture: Bool, places: [VisitPlace]
    ) -> VisitPlace? {
        places.filter { place in
            guard place.deviceIdentifier == sample.deviceIdentifier,
                  Self.distanceMeters(from: place.coordinate, to: sample.coordinate)
                    <= max(100, place.horizontalAccuracy + sample.horizontalAccuracy)
                    || Self.observedStay(place, covers: timestamp, to: timestamp, at: sample.coordinate)
            else { return false }
            let boundary = isDeparture ? (place.departureDate ?? place.arrivalDate) : place.arrivalDate
            return abs(boundary.timeIntervalSince(timestamp)) <= 3 * 60
        }.min { lhs, rhs in
            if lhs.provenance != rhs.provenance {
                return lhs.provenance != .inferredLocationSamples
            }
            return lhs.horizontalAccuracy < rhs.horizontalAccuracy
        }
    }

    /// The visit a movement left while it was still open (or closed only by an
    /// earlier inference). Requires the same installation, an origin fix that
    /// agrees with the visit, and nothing contradicting an uninterrupted stay.
    private func openJourneyOrigin(
        matching sample: TimelineSampleSnapshot, departure: Date,
        movementWindows: [ReconstructedJourneyWindow], replaceableIDs: Set<UUID>
    ) throws -> VisitPlace? {
        guard sample.horizontalAccuracy >= 0, sample.horizontalAccuracy <= 250 else { return nil }
        func agrees(_ place: VisitPlace, _ coordinate: CLLocationCoordinate2D, _ accuracy: Double) -> Bool {
            Self.distanceMeters(from: place.coordinate, to: coordinate)
                <= max(100, place.horizontalAccuracy + accuracy)
        }
        let device = sample.deviceIdentifier
        var visitQuery = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { $0.deviceIdentifier == device && $0.arrivalDate <= departure },
            sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
        )
        visitQuery.fetchLimit = 8
        // An unlabelled inferred stop at the same spot is derived from this stay.
        let visits = try modelContext.fetch(visitQuery).filter {
            !($0.provenance == .inferredLocationSamples && $0.userLabel == nil
                && agrees($0, sample.coordinate, sample.horizontalAccuracy))
        }
        guard let origin = visits.first,
              origin.departureDate == nil || origin.departureDate == .distantFuture
                || origin.departureIsInferred == true,
              agrees(origin, sample.coordinate, sample.horizontalAccuracy),
              departure.timeIntervalSince(origin.arrivalDate) > 60,
              sample.timestamp >= origin.arrivalDate.addingTimeInterval(-Self.placeDedupeArrivalWindow),
              !visits.dropFirst().contains(where: {
                  abs($0.arrivalDate.timeIntervalSince(origin.arrivalDate)) <= Self.placeDedupeArrivalWindow
                      && agrees($0, sample.coordinate, sample.horizontalAccuracy)
              }) else { return nil }

        let after = origin.arrivalDate.addingTimeInterval(Self.placeDedupeArrivalWindow)
        guard !movementWindows.contains(where: {
            $0.samples.first?.deviceIdentifier == device && $0.startDate >= after && $0.startDate < departure
        }) else { return nil }
        var moveQuery = FetchDescriptor<MoveSegment>(
            predicate: #Predicate {
                $0.deviceIdentifier == device && $0.startDate < departure && $0.endDate > after
            }
        )
        moveQuery.fetchLimit = 64
        guard try modelContext.fetch(moveQuery).allSatisfy({ replaceableIDs.contains($0.id) }) else { return nil }

        var sampleQuery = FetchDescriptor<LocationSample>(
            predicate: #Predicate {
                $0.deviceIdentifier == device && $0.timestamp > after && $0.timestamp < departure
            },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        sampleQuery.fetchLimit = 4_000
        let between = try modelContext.fetch(sampleQuery)
        // A day without any observation is an unexplained gap, not a long stay.
        guard between.count < 4_000,
              departure.timeIntervalSince(between.first?.timestamp ?? origin.arrivalDate) <= 24 * 60 * 60,
              between.allSatisfy({
                  $0.horizontalAccuracy < 0 || $0.horizontalAccuracy > 250
                      || agrees(origin, $0.coordinate, $0.horizontalAccuracy)
              }) else { return nil }
        return origin
    }

    /// Recovers sample-only days without inventing visits, departure times, or GPS points.
    /// Only our own untouched recovery move may grow when later fixes arrive.
    func recoverRouteFromLocationFixes(onDayWithKey dayKey: String) throws -> Int {
        var dayDescriptor = FetchDescriptor<DayTimeline>(predicate: #Predicate { $0.dayKey == dayKey })
        dayDescriptor.fetchLimit = 1
        guard let day = try modelContext.fetch(dayDescriptor).first else { return 0 }
        let span = try evidenceInterval(of: day)
        let start = span.start, end = span.end
        var descriptor = FetchDescriptor<LocationSample>(
            predicate: #Predicate { $0.timestamp >= start && $0.timestamp < end },
            sortBy: [SortDescriptor(\.timestamp)]
        )
        descriptor.fetchLimit = 4_001
        let fetched = try modelContext.fetch(descriptor)
        guard fetched.count <= 4_000 else { return 0 }
        let moves = try modelContext.fetch(FetchDescriptor<MoveSegment>(
            predicate: #Predicate { $0.startDate < end && $0.endDate >= start }
        ))
        var recovered = 0
        // Never join observations from different installations.
        for (device, observations) in Dictionary(grouping: fetched, by: \.deviceIdentifier) {
            let key = "sample-recovery|\(dayKey)|\(device)"
            let existing = moves.first { $0.dedupeKey == key }
            guard !moves.contains(where: { $0.deviceIdentifier == device && $0.id != existing?.id }) else { continue }
            if let existing {
                guard existing.transportModeProvenance == .automatic,
                      existing.transportMode == .unknown,
                      existing.manualRouteCoordinatesData == nil,
                      existing.importedRouteData == nil,
                      existing.comment == nil,
                      !existing.isExcludedFromConnectionStatistics else { continue }
            }
            let samples = observations.filter { sample in
                guard CLLocationCoordinate2DIsValid(sample.coordinate),
                      sample.horizontalAccuracy >= 0, sample.horizontalAccuracy <= 250,
                      sample.moveSegment == nil || sample.moveSegment?.id == existing?.id else { return false }
                switch sample.source {
                case .fileRouteImport, .healthWorkoutRoute, .manualPreciseCapture: return false
                default: return true
                }
            }
            guard let first = samples.first, let last = samples.last,
                  last.timestamp > first.timestamp,
                  samples.contains(where: {
                      first.asLocation.distance(from: $0.asLocation) > max(100, first.horizontalAccuracy + $0.horizontalAccuracy)
                  }) else { continue }
            if let existing, existing.samples.count == samples.count,
               existing.startDate == first.timestamp, existing.endDate == last.timestamp { continue }
            let distance = zip(samples, samples.dropFirst()).reduce(0.0) {
                $0 + $1.0.asLocation.distance(from: $1.1.asLocation)
            }
            let move = existing ?? MoveSegment(
                dedupeKey: key, startDate: first.timestamp, endDate: last.timestamp,
                transportMode: .unknown, distanceMeters: distance, stepCount: nil
            )
            if existing == nil { modelContext.insert(move) }
            move.deviceIdentifier = device
            move.dayTimeline = day
            move.startDate = first.timestamp
            move.endDate = last.timestamp
            move.distanceMeters = distance
            move.routeCacheSignature = nil
            move.routeCacheCoordinatesData = nil
            for sample in samples { sample.moveSegment = move }
            recovered += 1
        }
        if recovered > 0 { try modelContext.save() }
        return recovered
    }

    func hasAutomaticMoveContaining(
        startPlace: VisitPlace,
        endPlace: VisitPlace,
        startDate: Date,
        endDate: Date,
        transportMode: TransportMode,
        samples: [LocationSample]
    ) throws -> Bool {
        guard endDate > startDate else { return false }
        let locations = samples.sorted { $0.timestamp < $1.timestamp }.map(\.asLocation)
        let path = [startPlace.coordinate] + locations.map(\.coordinate) + [endPlace.coordinate]
        let distance = zip(path, path.dropFirst()).reduce(0.0) { $0 + Self.distanceMeters(from: $1.0, to: $1.1) }
        let transportMode = try learnedTransportMode(
            replacing: transportMode, from: startPlace.coordinate, to: endPlace.coordinate,
            distanceMeters: distance, startDate: startDate, endDate: endDate
        ) ?? transportMode
        let candidate = MoveSegment(
            dedupeKey: "containment-check",
            startDate: startDate,
            endDate: endDate,
            transportMode: transportMode,
            distanceMeters: 0,
            stepCount: nil
        )
        candidate.startPlace = startPlace
        candidate.endPlace = endPlace

        let windowStart = startDate.addingTimeInterval(-Self.containedMoveSearchWindow)
        let windowEnd = endDate.addingTimeInterval(Self.containedMoveSearchWindow)
        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.startDate <= windowEnd && move.endDate >= windowStart
            },
            sortBy: [SortDescriptor(\MoveSegment.startDate, order: .forward)]
        )
        descriptor.fetchLimit = 128
        return try modelContext.fetch(descriptor).contains { existing in
            belongsToCurrentDevice(existing.deviceIdentifier)
                && containedAutomaticDuplicatePair(
                    existing,
                    candidate,
                    additionalSamplesForAnchor: samples,
                    anchorID: candidate.id
                )?.longer.id == existing.id
        }
    }

    func upsertMove(
        startPlace: VisitPlace,
        endPlace: VisitPlace,
        startDate: Date,
        endDate: Date,
        transportMode: TransportMode,
        distanceMeters: Double,
        stepCount: Int?,
        samples: [LocationSample]
    ) throws -> MoveSegment {
        try upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: startDate,
            endDate: endDate,
            transportMode: learnedTransportMode(
                replacing: transportMode, from: startPlace.coordinate, to: endPlace.coordinate,
                distanceMeters: distanceMeters, startDate: startDate, endDate: endDate
            ) ?? transportMode,
            distanceMeters: distanceMeters,
            stepCount: stepCount,
            samples: samples,
            saveImmediately: true
        )
    }

    /// An automatic motorized or unknown leg takes the mode the user has
    /// repeatedly chosen for earlier trips between the same two places. It needs
    /// at least two manual choices of one motorized mode, more than of any other.
    private func learnedTransportMode(
        replacing mode: TransportMode,
        from start: CLLocationCoordinate2D, to end: CLLocationCoordinate2D,
        distanceMeters: CLLocationDistance, startDate: Date, endDate: Date
    ) throws -> TransportMode? {
        guard mode == .automotive || mode == .train || mode == .unknown else { return nil }
        let endpointRadius: CLLocationDistance = 400
        let duration = endDate.timeIntervalSince(startDate)
        // Short hops and walking-pace legs say too little about the connection.
        guard duration > 0, distanceMeters / duration >= 3,
              Self.distanceMeters(from: start, to: end) >= 2 * endpointRadius else { return nil }
        let manual = TransportModeProvenance.manual.rawValue
        let minimumDistance = distanceMeters * 0.7
        let maximumDistance = distanceMeters * 1.4
        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate {
                $0.transportModeProvenanceRawValue == manual && $0.startDate < startDate
                    && $0.distanceMeters >= minimumDistance && $0.distanceMeters <= maximumDistance
            },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        descriptor.fetchLimit = 200
        var counts: [TransportMode: Int] = [:]
        for move in try modelContext.fetch(descriptor) {
            let anchors = move.reconstructionAnchorsData
                .flatMap { try? JSONDecoder().decode([RouteCoordinateStoragePoint].self, from: $0) }
            guard let from = move.startPlace?.coordinate ?? anchors?.first?.coordinate,
                  let to = move.endPlace?.coordinate ?? anchors?.last?.coordinate else { continue }
            func near(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Bool {
                Self.distanceMeters(from: a, to: b) <= endpointRadius
            }
            guard (near(from, start) && near(to, end)) || (near(from, end) && near(to, start)) else { continue }
            counts[move.transportMode, default: 0] += 1
        }
        let motorized: Set<TransportMode> = [.automotive, .motorcycle, .train, .boat]
        guard let best = counts.max(by: { $0.value < $1.value }),
              motorized.contains(best.key), best.value >= 2,
              counts.values.filter({ $0 == best.value }).count == 1 else { return nil }
        return best.key
    }

    private func upsertMove(
        startPlace: VisitPlace,
        endPlace: VisitPlace,
        startDate: Date,
        endDate: Date,
        transportMode: TransportMode,
        distanceMeters: Double,
        stepCount: Int?,
        samples: [LocationSample],
        saveImmediately: Bool,
        transportModeProvenance: TransportModeProvenance = .automatic
    ) throws -> MoveSegment {
        let dedupeKey = Self.makeMoveDedupeKey(
            startPlaceID: startPlace.id,
            endPlaceID: endPlace.id,
            startDate: startDate,
            endDate: endDate
        )

        let timeline = try timeline(for: startDate)

        let existing = try findMove(byDedupeKey: dedupeKey)
            ?? findMove(
                startPlaceID: startPlace.id,
                endPlaceID: endPlace.id,
                nearStartDate: startDate,
                nearEndDate: endDate
            )
            ?? findSimilarMove(
                startCoordinate: startPlace.coordinate,
                endCoordinate: endPlace.coordinate,
                startDate: startDate,
                endDate: endDate,
                distanceMeters: distanceMeters,
                transportMode: transportMode
            )

        let move: MoveSegment
        let mayUpdateExisting = existing.map {
            isEligibleForAutomaticContainmentReconciliation($0)
                || (transportModeProvenance != .automatic
                    && $0.transportModeProvenance == transportModeProvenance)
        } ?? false
        if let existing, mayUpdateExisting {
            move = existing
            move.dedupeKey = dedupeKey
            move.transportMode = transportMode
            move.distanceMeters = distanceMeters
            // A later, less capable source may not have pedometer access. Do not
            // erase steps already attached to the same move in that case.
            move.stepCount = stepCount ?? move.stepCount
            move.startDate = startDate
            move.endDate = endDate
        } else {
            move = MoveSegment(
                dedupeKey: dedupeKey,
                startDate: startDate,
                endDate: endDate,
                transportMode: transportMode,
                distanceMeters: distanceMeters,
                stepCount: stepCount
            )
            move.deviceIdentifier = deviceIdentifier
            modelContext.insert(move)
        }

        move.startPlace = startPlace
        move.endPlace = endPlace
        move.dayTimeline = timeline
        move.transportModeProvenance = transportModeProvenance

        let canonical = try collapseDuplicateMoves(around: move, addingSamples: samples)
        for sample in samples {
            sample.moveSegment = canonical
        }

        // A sparse sample-only excursion may initially use the known origin
        // as both endpoints. If a later CLVisit creates a distinct place at
        // that same coordinate and interval, preserve the canonical move but
        // retarget its endpoint instead of letting duplicate collapse restore
        // the provisional self-loop.
        if transportModeProvenance == .automatic,
           canonical.endPlace?.id != endPlace.id,
           let canonicalEndPlace = canonical.endPlace,
           Self.distanceMeters(from: canonicalEndPlace.coordinate, to: endPlace.coordinate) <= Self.placeDedupeDistanceThreshold,
           abs(canonical.endDate.timeIntervalSince(endDate)) <= Self.moveDedupeTimeWindow {
            canonical.endPlace = endPlace
        }
        if saveImmediately {
            try saveIfNeeded()
            postChange(.movesLocationSamplesDidChange,
                       dates: samples.map(\.timestamp) + [canonical.startDate, canonical.endDate, startDate, endDate])
        }
        return canonical
    }

    func setAutomaticLabel(_ label: String, for placeID: UUID) throws {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        var descriptor = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { place in
                place.id == placeID
            }
        )
        descriptor.fetchLimit = 1

        guard let place = try modelContext.fetch(descriptor).first else {
            return
        }

        if let userLabel = place.userLabel, !userLabel.isEmpty {
            return
        }
        if let existingAuto = place.autoLabel, !existingAuto.isEmpty {
            return
        }

        place.autoLabel = trimmed
        try saveIfNeeded()
    }

    func saveIfNeeded() throws {
        guard modelContext.hasChanges else { return }
        try modelContext.save()
        NotificationCenter.default.post(name: .movesTimelineDidChange, object: nil)
    }

    private func timeline(for date: Date) throws -> DayTimeline {
        let dayStart = Calendar.current.startOfDay(for: date)
        let dayKey = DayTimeline.makeDayKey(for: dayStart)

        var descriptor = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { timeline in
                timeline.dayKey == dayKey
            }
        )
        descriptor.fetchLimit = 1

        if let existing = try modelContext.fetch(descriptor).first {
            return existing
        }

        let timeline = DayTimeline(dayStart: dayStart)
        modelContext.insert(timeline)
        return timeline
    }

    /// Names the affected days, so that views keep their caches for all others.
    private func postChange(_ name: Notification.Name, object: Any? = nil, dates: [Date]) {
        let dayKeys = Set(dates.map { DayTimeline.makeDayKey(for: $0) }).sorted()
        NotificationCenter.default.post(name: name, object: object,
                                        userInfo: dayKeys.isEmpty ? nil : ["dayKeys": dayKeys])
    }

    private func postVisitChange(_ place: VisitPlace) {
        let moves = place.incomingMoves + place.outgoingMoves
        postChange(.movesVisitedPlaceDidChange, object: place.id,
                   dates: [place.arrivalDate, place.departureDate].compactMap { $0 }.filter { $0 != .distantFuture }
                       + moves.flatMap { [$0.startDate, $0.endDate] })
    }

    private func routeEndpointPlace(
        at location: CLLocation,
        arrivalDate: Date,
        departureDate: Date?,
        resolvePlaceName: Bool = true
    ) throws -> VisitPlace {
        let definitions = try regularPlaceDefinitions()
        if let existing = try existingVisit(near: arrivalDate, coordinate: location.coordinate) {
            existing.horizontalAccuracy = min(existing.horizontalAccuracy, max(location.horizontalAccuracy, 20))
            if resolvePlaceName {
                RegularPlaceMatcher.refreshAutomaticAssociation(of: existing, coordinate: location.coordinate,
                    accuracy: location.horizontalAccuracy, definitions: definitions)
            }
            if existing.departureDate == nil {
                existing.departureDate = departureDate
            }
            existing.dayTimeline = try timeline(for: arrivalDate)
            let canonical = try collapseDuplicatePlaces(around: existing, definitions: definitions)
            postVisitChange(canonical)
            return canonical
        }

        let place = VisitPlace(
            arrivalDate: arrivalDate,
            departureDate: departureDate,
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            horizontalAccuracy: max(location.horizontalAccuracy, 20),
            userLabel: nil
        )
        if resolvePlaceName {
            RegularPlaceMatcher.refreshAutomaticAssociation(of: place, definitions: definitions)
        }
        place.deviceIdentifier = deviceIdentifier
        place.dayTimeline = try timeline(for: arrivalDate)
        modelContext.insert(place)
        let canonical = try collapseDuplicatePlaces(around: place, definitions: definitions)
        postVisitChange(canonical)
        return canonical
    }

    private func existingVisit(near arrivalDate: Date, coordinate: CLLocationCoordinate2D) throws -> VisitPlace? {
        let windowStart = arrivalDate.addingTimeInterval(-Self.placeDedupeArrivalWindow)
        let windowEnd = arrivalDate.addingTimeInterval(Self.placeDedupeArrivalWindow)

        var descriptor = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { place in
                place.arrivalDate >= windowStart && place.arrivalDate <= windowEnd
            },
            sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .reverse)]
        )
        descriptor.fetchLimit = 8

        let candidates = try modelContext.fetch(descriptor)
        return candidates.first {
            belongsToCurrentDevice($0.deviceIdentifier)
                && Self.distanceMeters(
                from: coordinate,
                to: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
            ) <= Self.placeDedupeDistanceThreshold
        }
    }

    private func findSample(byDedupeKey dedupeKey: String) throws -> LocationSample? {
        try findSamples(byDedupeKey: dedupeKey).first
    }

    private func findSamples(byDedupeKey dedupeKey: String) throws -> [LocationSample] {
        var descriptor = FetchDescriptor<LocationSample>(
            predicate: #Predicate { sample in
                sample.dedupeKey == dedupeKey
            }
        )
        descriptor.fetchLimit = 32
        return try modelContext.fetch(descriptor).filter {
            belongsToCurrentDevice($0.deviceIdentifier)
        }
    }

    private func findMove(byDedupeKey dedupeKey: String) throws -> MoveSegment? {
        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.dedupeKey == dedupeKey
            }
        )
        descriptor.fetchLimit = 16
        return try modelContext.fetch(descriptor).first {
            belongsToCurrentDevice($0.deviceIdentifier)
        }
    }

    private func findMove(
        startPlaceID: UUID,
        endPlaceID: UUID,
        nearStartDate: Date,
        nearEndDate: Date
    ) throws -> MoveSegment? {
        let windowStart = nearStartDate.addingTimeInterval(-Self.containedMoveSearchWindow)
        let windowEnd = nearEndDate.addingTimeInterval(Self.containedMoveSearchWindow)
        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.startPlace?.id == startPlaceID
                    && move.endPlace?.id == endPlaceID
                    && move.startDate <= windowEnd
                    && move.endDate >= windowStart
            },
            sortBy: [SortDescriptor(\MoveSegment.createdAt, order: .forward)]
        )
        descriptor.fetchLimit = 16
        return try modelContext.fetch(descriptor).first {
            belongsToCurrentDevice($0.deviceIdentifier)
        }
    }

    private func findPlace(byID placeID: UUID) throws -> VisitPlace? {
        var descriptor = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { place in
                place.id == placeID
            }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    func move(withID moveID: UUID) throws -> MoveSegment? {
        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.id == moveID
            }
        )
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func deleteAllTimelineData() throws {
        let allSamples = try modelContext.fetch(FetchDescriptor<LocationSample>())
        allSamples.forEach(modelContext.delete)

        let allMoves = try modelContext.fetch(FetchDescriptor<MoveSegment>())
        allMoves.forEach(modelContext.delete)

        let allPlaces = try modelContext.fetch(FetchDescriptor<VisitPlace>())
        allPlaces.forEach(modelContext.delete)

        let allTimelines = try modelContext.fetch(FetchDescriptor<DayTimeline>())
        allTimelines.forEach(modelContext.delete)
    }

    private func findSimilarMove(
        startCoordinate: CLLocationCoordinate2D,
        endCoordinate: CLLocationCoordinate2D,
        startDate: Date,
        endDate: Date,
        distanceMeters: CLLocationDistance,
        transportMode: TransportMode
    ) throws -> MoveSegment? {
        let windowStart = startDate.addingTimeInterval(-Self.moveDedupeTimeWindow)
        let windowEnd = startDate.addingTimeInterval(Self.moveDedupeTimeWindow)

        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.startDate >= windowStart && move.startDate <= windowEnd
            },
            sortBy: [SortDescriptor(\MoveSegment.createdAt, order: .forward)]
        )
        descriptor.fetchLimit = 32

        let candidates = try modelContext.fetch(descriptor)
        return candidates.first { candidate in
            belongsToCurrentDevice(candidate.deviceIdentifier)
                && isDuplicateMove(
                candidate,
                comparedToStartCoordinate: startCoordinate,
                endCoordinate: endCoordinate,
                startDate: startDate,
                endDate: endDate,
                distanceMeters: distanceMeters,
                transportMode: transportMode
            )
        }
    }

    private func collapseDuplicatePlaces(around anchor: VisitPlace,
                                         definitions snapshot: [RegularPlaceDefinitionDTO]? = nil) throws -> VisitPlace {
        let windowStart = anchor.arrivalDate.addingTimeInterval(-Self.placeDedupeArrivalWindow)
        let windowEnd = anchor.arrivalDate.addingTimeInterval(Self.placeDedupeArrivalWindow)

        var descriptor = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { place in
                place.arrivalDate >= windowStart && place.arrivalDate <= windowEnd
            }
        )
        descriptor.fetchLimit = 32

        let candidates = try modelContext.fetch(descriptor)
        let duplicateGroup = candidates.filter { candidate in
            belongsToCurrentDevice(candidate.deviceIdentifier)
                && (candidate.id == anchor.id || isDuplicatePlace(anchor, comparedTo: candidate))
        }

        guard duplicateGroup.count > 1 else {
            return anchor
        }

        let definitions = try snapshot ?? regularPlaceDefinitions()
        let canonical = try canonicalPlace(from: duplicateGroup)
        for candidate in duplicateGroup where candidate.id != canonical.id {
            mergePlace(candidate, into: canonical, definitions: definitions)
            modelContext.delete(candidate)
        }

        return canonical
    }

    private func mergePlace(_ source: VisitPlace, into destination: VisitPlace,
                            definitions: [RegularPlaceDefinitionDTO]) {
        if let incoming = source.departureDate,
           destination.departureDate == nil
            || (destination.departureIsInferred == true && source.departureIsInferred != true) {
            destination.departureDate = incoming
            destination.departureIsInferred = source.departureIsInferred
        }

        if destination.userLabel?.isEmpty ?? true,
           let userLabel = source.userLabel,
           !userLabel.isEmpty {
            destination.userLabel = userLabel
        }

        if destination.comment?.isEmpty ?? true, let comment = source.comment, !comment.isEmpty {
            destination.comment = comment
        }

        if destination.autoLabel?.isEmpty ?? true,
           let autoLabel = source.autoLabel,
           !autoLabel.isEmpty {
            destination.autoLabel = autoLabel
        }

        if destination.dayTimeline == nil {
            destination.dayTimeline = source.dayTimeline
        }

        RegularPlaceMatcher.mergeAssociation(from: source, into: destination, definitions: definitions)
        // Accuracy belongs to the stored coordinate, not a different duplicate's fix.

        for move in source.outgoingMoves {
            move.startPlace = destination
        }

        for move in source.incomingMoves {
            move.endPlace = destination
        }
    }

    private struct PlaceDedupCandidateScore {
        let id: UUID
        let evidenceCount: Int
        let linkedSideCount: Int
        let fitError: TimeInterval
        let duration: TimeInterval
        let horizontalAccuracy: Double
        let createdAt: Date
    }

    private func canonicalPlace(from duplicates: [VisitPlace]) throws -> VisitPlace {
        guard duplicates.count > 1 else {
            return duplicates[0]
        }

        let nearbyMoves = try nearbyMoves(for: duplicates)
        let scoredCandidates = duplicates.map { place in
            (place, placeDedupScore(for: place, nearbyMoves: nearbyMoves))
        }

        let best = scoredCandidates.min { lhs, rhs in
            let left = lhs.1
            let right = rhs.1

            if left.evidenceCount != right.evidenceCount {
                return left.evidenceCount > right.evidenceCount
            }

            if left.evidenceCount > 0 && abs(left.fitError - right.fitError) > 1 {
                return left.fitError < right.fitError
            }

            if left.linkedSideCount != right.linkedSideCount {
                return left.linkedSideCount > right.linkedSideCount
            }

            if abs(left.duration - right.duration) > 1 {
                return left.duration > right.duration
            }

            if abs(left.horizontalAccuracy - right.horizontalAccuracy) > 0.1 {
                return left.horizontalAccuracy < right.horizontalAccuracy
            }

            if left.createdAt != right.createdAt {
                return left.createdAt < right.createdAt
            }

            return left.id.uuidString < right.id.uuidString
        }

        return best?.0 ?? duplicates[0]
    }

    private func placeDedupScore(
        for place: VisitPlace,
        nearbyMoves: [MoveSegment]
    ) -> PlaceDedupCandidateScore {
        let arrival = place.arrivalDate
        let departure = place.departureDate ?? place.arrivalDate

        let linkedIncoming = nearestDate(to: arrival, in: place.incomingMoves.map(\.endDate))
        let linkedOutgoing = nearestDate(to: departure, in: place.outgoingMoves.map(\.startDate))

        let inferredIncoming = linkedIncoming ?? nearestIncomingMoveEndDate(for: place, from: nearbyMoves)
        let inferredOutgoing = linkedOutgoing ?? nearestOutgoingMoveStartDate(for: place, from: nearbyMoves)

        var fitError: TimeInterval = 0
        var evidenceCount = 0

        if let incomingDate = inferredIncoming {
            evidenceCount += 1
            fitError += abs(incomingDate.timeIntervalSince(arrival))
        }

        if let outgoingDate = inferredOutgoing {
            evidenceCount += 1
            fitError += abs(outgoingDate.timeIntervalSince(departure))
        }

        if evidenceCount == 0 {
            fitError = .greatestFiniteMagnitude
        }

        let linkedSideCount = (linkedIncoming == nil ? 0 : 1) + (linkedOutgoing == nil ? 0 : 1)
        let duration = max(departure.timeIntervalSince(arrival), 0)

        return PlaceDedupCandidateScore(
            id: place.id,
            evidenceCount: evidenceCount,
            linkedSideCount: linkedSideCount,
            fitError: fitError,
            duration: duration,
            horizontalAccuracy: place.horizontalAccuracy,
            createdAt: place.createdAt
        )
    }

    private func nearbyMoves(for places: [VisitPlace]) throws -> [MoveSegment] {
        let arrivals = places.map(\.arrivalDate)
        let departures = places.map { $0.departureDate ?? $0.arrivalDate }

        guard let minArrival = arrivals.min(),
              let maxDeparture = departures.max() else {
            return []
        }

        let windowStart = minArrival.addingTimeInterval(-Self.placeNeighborMoveWindow)
        let windowEnd = maxDeparture.addingTimeInterval(Self.placeNeighborMoveWindow)

        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.endDate >= windowStart && move.startDate <= windowEnd
            },
            sortBy: [SortDescriptor(\MoveSegment.startDate, order: .forward)]
        )
        descriptor.fetchLimit = 256
        return try modelContext.fetch(descriptor)
    }

    private func nearestIncomingMoveEndDate(
        for place: VisitPlace,
        from nearbyMoves: [MoveSegment]
    ) -> Date? {
        let coordinate = place.coordinate
        let arrival = place.arrivalDate
        let departure = place.departureDate ?? arrival
        let upperBound = departure.addingTimeInterval(Self.placeNeighborMoveInferenceSlack)

        let candidates = nearbyMoves
            .compactMap { move -> Date? in
                guard let endPlace = move.endPlace else { return nil }
                guard Self.distanceMeters(from: endPlace.coordinate, to: coordinate) <= Self.placeNeighborMoveEndpointDistanceThreshold else {
                    return nil
                }
                guard move.endDate <= upperBound else { return nil }
                return move.endDate
            }

        return nearestDate(to: arrival, in: candidates)
    }

    private func nearestOutgoingMoveStartDate(
        for place: VisitPlace,
        from nearbyMoves: [MoveSegment]
    ) -> Date? {
        let coordinate = place.coordinate
        let arrival = place.arrivalDate
        let departure = place.departureDate ?? arrival
        let lowerBound = arrival.addingTimeInterval(-Self.placeNeighborMoveInferenceSlack)

        let candidates = nearbyMoves
            .compactMap { move -> Date? in
                guard let startPlace = move.startPlace else { return nil }
                guard Self.distanceMeters(from: startPlace.coordinate, to: coordinate) <= Self.placeNeighborMoveEndpointDistanceThreshold else {
                    return nil
                }
                guard move.startDate >= lowerBound else { return nil }
                return move.startDate
            }

        return nearestDate(to: departure, in: candidates)
    }

    private func nearestDate(to target: Date, in dates: [Date]) -> Date? {
        dates.min { lhs, rhs in
            abs(lhs.timeIntervalSince(target)) < abs(rhs.timeIntervalSince(target))
        }
    }

    private func isDuplicatePlace(_ lhs: VisitPlace, comparedTo rhs: VisitPlace) -> Bool {
        if let left = lhs.userLabel, !left.isEmpty, let right = rhs.userLabel, !right.isEmpty, left != right { return false }
        if let left = lhs.comment, !left.isEmpty, let right = rhs.comment, !right.isEmpty, left != right { return false }
        if lhs.hasAuthoritativeRegularPlaceAssignment, rhs.hasAuthoritativeRegularPlaceAssignment,
           lhs.regularPlaceID != rhs.regularPlaceID { return false }
        let coordinateDistance = Self.distanceMeters(from: lhs.coordinate, to: rhs.coordinate)
        guard coordinateDistance <= Self.placeDedupeDistanceThreshold else {
            return false
        }

        let arrivalDelta = abs(lhs.arrivalDate.timeIntervalSince(rhs.arrivalDate))
        guard arrivalDelta <= Self.placeDedupeArrivalWindow else {
            return false
        }

        switch (lhs.departureDate, rhs.departureDate) {
        case (.none, .none):
            return true
        case let (.some(lhsDeparture), .some(rhsDeparture)):
            return abs(lhsDeparture.timeIntervalSince(rhsDeparture)) <= Self.placeDedupeDepartureWindow
        default:
            return false
        }
    }

    private func collapseDuplicateMoves(
        around anchor: MoveSegment,
        addingSamples: [LocationSample] = []
    ) throws -> MoveSegment {
        // Keep the historical exact/near-exact window while also retrieving moves
        // whose intervals overlap the anchor. The query is bounded around the
        // anchor and the result count is capped for long histories.
        let windowStart = anchor.startDate.addingTimeInterval(-Self.containedMoveSearchWindow)
        let windowEnd = anchor.endDate.addingTimeInterval(Self.containedMoveSearchWindow)

        var descriptor = FetchDescriptor<MoveSegment>(
            predicate: #Predicate { move in
                move.startDate <= windowEnd && move.endDate >= windowStart
            }
        )
        descriptor.fetchLimit = 128

        let candidates = try modelContext.fetch(descriptor)

        var canonical = anchor

        for candidate in candidates where candidate.id != canonical.id && belongsToCurrentDevice(candidate.deviceIdentifier) {
            guard let canonicalStartCoordinate = canonical.startPlace?.coordinate,
                  let canonicalEndCoordinate = canonical.endPlace?.coordinate else {
                continue
            }

            let canAutomaticallyReconcile = isEligibleForAutomaticContainmentReconciliation(candidate)
                && isEligibleForAutomaticContainmentReconciliation(canonical)
                && !candidate.dedupeKey.hasPrefix("journey-v2|")
                && !canonical.dedupeKey.hasPrefix("journey-v2|")
            let isStrictDuplicate = canAutomaticallyReconcile && isDuplicateMove(
                candidate,
                comparedToStartCoordinate: canonicalStartCoordinate,
                endCoordinate: canonicalEndCoordinate,
                startDate: canonical.startDate,
                endDate: canonical.endDate,
                distanceMeters: canonical.distanceMeters,
                transportMode: canonical.transportMode
            )
            let isParallelDuplicate = canAutomaticallyReconcile
                && isLikelyParallelDuplicateMove(candidate, comparedTo: canonical)
            let containedPair = containedAutomaticDuplicatePair(
                canonical,
                candidate,
                additionalSamplesForAnchor: addingSamples,
                anchorID: anchor.id
            )

            guard isStrictDuplicate || isParallelDuplicate || containedPair != nil else {
                continue
            }

            let preferred = containedPair?.longer ?? preferredMove(between: canonical, and: candidate)
            if preferred.id == canonical.id {
                mergeMove(candidate, into: canonical, allowRouteCacheTransfer: containedPair == nil)
                modelContext.delete(candidate)
            } else {
                mergeMove(canonical, into: candidate, allowRouteCacheTransfer: containedPair == nil)
                modelContext.delete(canonical)
                canonical = candidate
            }
        }

        return canonical
    }

    private func containedAutomaticDuplicatePair(
        _ lhs: MoveSegment,
        _ rhs: MoveSegment,
        additionalSamplesForAnchor: [LocationSample] = [],
        anchorID: UUID? = nil
    ) -> (longer: MoveSegment, shorter: MoveSegment)? {
        guard lhs.id != rhs.id,
              !lhs.dedupeKey.hasPrefix("journey-v2|"),
              !rhs.dedupeKey.hasPrefix("journey-v2|"),
              isEligibleForAutomaticContainmentReconciliation(lhs),
              isEligibleForAutomaticContainmentReconciliation(rhs),
              areTransportModesCompatible(lhs.transportMode, rhs.transportMode) else {
            return nil
        }

        let longer: MoveSegment
        let shorter: MoveSegment
        if lhs.startDate <= rhs.startDate && lhs.endDate >= rhs.endDate {
            longer = lhs
            shorter = rhs
        } else if rhs.startDate <= lhs.startDate && rhs.endDate >= lhs.endDate {
            longer = rhs
            shorter = lhs
        } else {
            return nil
        }

        let shorterDuration = shorter.endDate.timeIntervalSince(shorter.startDate)
        let shorterHasIncomingPreciseTrack = shorter.id == anchorID
            && additionalSamplesForAnchor.contains(where: { $0.source.isRouteTrack })
        guard shorterDuration > 0,
              !shorter.usesHighAccuracyRouteTracking,
              !shorterHasIncomingPreciseTrack else { return nil }
        let overlapDuration = max(
            min(lhs.endDate, rhs.endDate).timeIntervalSince(max(lhs.startDate, rhs.startDate)),
            0
        )
        let overlapRatio = overlapDuration / shorterDuration
        guard overlapRatio >= Self.containedMoveMinimumCoverage,
              abs(longer.endDate.timeIntervalSince(shorter.endDate)) <= Self.containedMoveArrivalTolerance,
              let longerEnd = longer.endPlace,
              let shorterEnd = shorter.endPlace else {
            return nil
        }

        let endpointDistance = Self.distanceMeters(from: longerEnd.coordinate, to: shorterEnd.coordinate)
        let endpointLimit = min(
            max(180, longerEnd.horizontalAccuracy + shorterEnd.horizontalAccuracy + 40),
            350
        )
        guard endpointDistance <= endpointLimit else { return nil }

        let shorterDistanceLimit = longer.distanceMeters * 1.25
            + max(250, longer.distanceMeters * 0.10)
        guard shorter.distanceMeters <= shorterDistanceLimit else { return nil }

        guard let shorterStart = shorter.startPlace else { return nil }
        var routeSamples = longer.samples
        if longer.id == anchorID {
            routeSamples.append(contentsOf: additionalSamplesForAnchor)
        }
        let nearbyRouteSamples = routeSamples.filter {
            abs($0.timestamp.timeIntervalSince(shorter.startDate)) <= Self.containedMoveSampleTimeTolerance
        }
        let sampleEvidence = nearbyRouteSamples.map { sample in
            (
                sample: sample,
                distance: Self.distanceMeters(from: sample.coordinate, to: shorterStart.coordinate),
                limit: min(
                    max(100, sample.horizontalAccuracy + shorterStart.horizontalAccuracy + 35),
                    Self.containedMoveMaximumSampleDistance
                )
            )
        }.first { $0.distance <= $0.limit }

        #if DEBUG
        let reason = sampleEvidence == nil
            ? "rejected: no timestamped route sample near contained origin"
            : "matched: automatic interval containment and route continuity"
        let spatialDistance = sampleEvidence?.distance ?? -1
        print("Move containment \(reason); longer=\(longer.id.uuidString) shorter=\(shorter.id.uuidString) provenance=\(longer.transportModeProvenance.rawValue)/\(shorter.transportModeProvenance.rawValue) start=\(longer.startDate.timeIntervalSince1970)..\(longer.endDate.timeIntervalSince1970) contained=\(shorter.startDate.timeIntervalSince1970)..\(shorter.endDate.timeIntervalSince1970) overlap=\(String(format: "%.3f", overlapRatio)) endpointMeters=\(Int(endpointDistance.rounded())) sampleMeters=\(Int(spatialDistance.rounded())) routeSamples=\(nearbyRouteSamples.count) samples=\(longer.samples.count)/\(shorter.samples.count)")
        #endif

        guard sampleEvidence != nil else { return nil }
        return (longer, shorter)
    }

    private func isEligibleForAutomaticContainmentReconciliation(_ move: MoveSegment) -> Bool {
        guard move.transportModeProvenance == .automatic,
              move.manualRouteCoordinatesData == nil,
              move.importedRouteData == nil,
              move.comment?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
              !move.isExcludedFromConnectionStatistics,
              !move.usesHealthWorkoutRoute,
              !move.usesImportedRoute else {
            return false
        }
        return true
    }

    private func mergeMove(
        _ source: MoveSegment,
        into destination: MoveSegment,
        allowRouteCacheTransfer: Bool = true
    ) {
        destination.startDate = min(destination.startDate, source.startDate)
        destination.endDate = max(destination.endDate, source.endDate)
        destination.distanceMeters = max(destination.distanceMeters, source.distanceMeters)
        destination.isExcludedFromConnectionStatistics = destination.isExcludedFromConnectionStatistics
            || source.isExcludedFromConnectionStatistics

        if destination.stepCount == nil {
            destination.stepCount = source.stepCount
        } else if let sourceStepCount = source.stepCount, let destinationStepCount = destination.stepCount {
            destination.stepCount = max(destinationStepCount, sourceStepCount)
        }

        if destination.transportMode == .unknown, source.transportMode != .unknown {
            destination.transportMode = source.transportMode
        }

        if destination.startPlace == nil {
            destination.startPlace = source.startPlace
        }
        if destination.endPlace == nil {
            destination.endPlace = source.endPlace
        }
        if destination.dayTimeline == nil {
            destination.dayTimeline = source.dayTimeline
        }

        if destination.flightMetadataData == nil ||
            (destination.flightMetadata?.provenance == .providerSuggested && source.hasAuthoritativeFlightMetadata) {
            destination.flightMetadataData = source.flightMetadataData
        }

        if allowRouteCacheTransfer,
           destination.routeCacheCoordinatesData == nil,
           let sourceCoordinates = source.routeCacheCoordinatesData {
            destination.routeCacheCoordinatesData = sourceCoordinates
            destination.routeCacheSignature = source.routeCacheSignature
        }

        for sample in source.samples {
            sample.moveSegment = destination
        }
    }

    private func repairMissingStaysAroundMoves() throws {
        let places = try modelContext.fetch(
            FetchDescriptor<VisitPlace>(
                sortBy: [SortDescriptor(\VisitPlace.arrivalDate, order: .forward)]
            )
        )

        for place in places {
            guard let latestIncomingEnd = place.incomingMoves.map(\.endDate).max(),
                  let earliestOutgoingStart = place.outgoingMoves.map(\.startDate).min() else {
                continue
            }

            let gap = earliestOutgoingStart.timeIntervalSince(latestIncomingEnd)
            guard gap >= Self.synthesizedStayMinimumGap else {
                continue
            }

            let arrivalNeedsRepair = place.arrivalDate.timeIntervalSince(latestIncomingEnd) > Self.synthesizedStayTimeTolerance
            let currentDeparture = place.departureDate ?? place.arrivalDate
            let departureNeedsRepair = earliestOutgoingStart.timeIntervalSince(currentDeparture) > Self.synthesizedStayTimeTolerance

            guard arrivalNeedsRepair || departureNeedsRepair else {
                continue
            }

            if arrivalNeedsRepair {
                place.arrivalDate = latestIncomingEnd
            }
            if departureNeedsRepair {
                place.departureDate = earliestOutgoingStart
                place.departureIsInferred = true
            }

            if place.dayTimeline == nil {
                place.dayTimeline = try timeline(for: place.arrivalDate)
            }
        }
    }

    private func isLikelyParallelDuplicateMove(_ candidate: MoveSegment, comparedTo anchor: MoveSegment) -> Bool {
        guard let anchorStart = anchor.startPlace?.coordinate,
              let anchorEnd = anchor.endPlace?.coordinate,
              let candidateStart = candidate.startPlace?.coordinate,
              let candidateEnd = candidate.endPlace?.coordinate else {
            return false
        }

        let startDelta = abs(candidate.startDate.timeIntervalSince(anchor.startDate))
        guard startDelta <= Self.moveParallelTimeWindow else {
            return false
        }

        let durationDelta = abs(candidate.timelineDuration - anchor.timelineDuration)
        guard durationDelta <= Self.moveParallelTimeWindow else {
            return false
        }

        let startDistance = Self.distanceMeters(from: candidateStart, to: anchorStart)
        let endDistance = Self.distanceMeters(from: candidateEnd, to: anchorEnd)
        guard startDistance <= Self.moveDedupeEndpointDistanceThreshold,
              endDistance <= Self.moveParallelEndpointDistanceThreshold else {
            return false
        }

        let distanceDelta = abs(candidate.distanceMeters - anchor.distanceMeters)
        let normalizedDistance = max(max(candidate.distanceMeters, anchor.distanceMeters), 1)
        let maxDistanceDelta = max(
            Self.moveDedupeDistanceAbsoluteThreshold,
            normalizedDistance * Self.moveDedupeDistanceRelativeThreshold
        )
        guard distanceDelta <= maxDistanceDelta else {
            return false
        }

        return areTransportModesCompatible(candidate.transportMode, anchor.transportMode)
    }

    private func preferredMove(between lhs: MoveSegment, and rhs: MoveSegment) -> MoveSegment {
        let lhsScore = moveRetentionScore(lhs)
        let rhsScore = moveRetentionScore(rhs)

        if lhsScore != rhsScore {
            return lhsScore > rhsScore ? lhs : rhs
        }

        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt ? lhs : rhs
        }

        return lhs.id.uuidString < rhs.id.uuidString ? lhs : rhs
    }

    private func moveRetentionScore(_ move: MoveSegment) -> Int {
        guard let endPlace = move.endPlace else { return 0 }
        var score = 0

        if let label = endPlace.userLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            score += 4
        } else if let label = endPlace.autoLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            score += 2
        }

        let endDuration = max((endPlace.departureDate ?? endPlace.arrivalDate).timeIntervalSince(endPlace.arrivalDate), 0)
        if endDuration > Self.moveTransientStayMaximumDuration {
            score += 3
        }

        if endPlace.outgoingMoves.count > 0 {
            score += 1
        }

        return score
    }

    private func isDuplicateMove(
        _ candidate: MoveSegment,
        comparedToStartCoordinate startCoordinate: CLLocationCoordinate2D,
        endCoordinate: CLLocationCoordinate2D,
        startDate: Date,
        endDate: Date,
        distanceMeters: CLLocationDistance,
        transportMode: TransportMode
    ) -> Bool {
        guard let candidateStart = candidate.startPlace?.coordinate,
              let candidateEnd = candidate.endPlace?.coordinate else {
            return false
        }

        let startDelta = abs(candidate.startDate.timeIntervalSince(startDate))
        guard startDelta <= Self.moveDedupeTimeWindow else {
            return false
        }

        let endDelta = abs(candidate.endDate.timeIntervalSince(endDate))
        guard endDelta <= Self.moveDedupeTimeWindow else {
            return false
        }

        let durationDelta = abs(candidate.timelineDuration - endDate.timeIntervalSince(startDate))
        guard durationDelta <= Self.moveDedupeDurationWindow else {
            return false
        }

        let startDistance = Self.distanceMeters(from: candidateStart, to: startCoordinate)
        let endDistance = Self.distanceMeters(from: candidateEnd, to: endCoordinate)
        guard startDistance <= Self.moveDedupeEndpointDistanceThreshold,
              endDistance <= Self.moveDedupeEndpointDistanceThreshold else {
            return false
        }

        let distanceDelta = abs(candidate.distanceMeters - distanceMeters)
        let normalizedDistance = max(max(candidate.distanceMeters, distanceMeters), 1)
        let maxDistanceDelta = max(
            Self.moveDedupeDistanceAbsoluteThreshold,
            normalizedDistance * Self.moveDedupeDistanceRelativeThreshold
        )
        guard distanceDelta <= maxDistanceDelta else {
            return false
        }

        return areTransportModesCompatible(candidate.transportMode, transportMode)
    }

    private func areTransportModesCompatible(_ lhs: TransportMode, _ rhs: TransportMode) -> Bool {
        if lhs == rhs { return true }
        if lhs == .unknown || rhs == .unknown { return true }

        let walkingSet: Set<TransportMode> = [.walking, .running]
        if walkingSet.contains(lhs) && walkingSet.contains(rhs) {
            return true
        }

        return false
    }

    private func normalizedArrivalDate(for visit: CLVisit) -> Date {
        if visit.arrivalDate == .distantPast {
            if let departure = normalizedDepartureDate(for: visit) {
                return departure.addingTimeInterval(-300)
            }
            return .now
        }
        return visit.arrivalDate
    }

    private func normalizedDepartureDate(for visit: CLVisit) -> Date? {
        if visit.departureDate == .distantFuture {
            return nil
        }
        return visit.departureDate
    }

    private static func makeSampleDedupeKey(for location: CLLocation) -> String {
        let roundedSecond = Int(location.timestamp.timeIntervalSince1970.rounded())
        let roundedLat = roundedCoordinate(location.coordinate.latitude)
        let roundedLon = roundedCoordinate(location.coordinate.longitude)
        return "\(roundedSecond)|\(roundedLat)|\(roundedLon)"
    }

    private static func makeMoveDedupeKey(
        startPlaceID: UUID,
        endPlaceID: UUID,
        startDate: Date,
        endDate: Date
    ) -> String {
        let startSeconds = Int(startDate.timeIntervalSince1970.rounded())
        let endSeconds = Int(endDate.timeIntervalSince1970.rounded())
        return "\(startPlaceID.uuidString)|\(endPlaceID.uuidString)|\(startSeconds)|\(endSeconds)"
    }

    private static func roundedCoordinate(_ value: Double) -> String {
        String(format: "%.5f", value)
    }

    private static func preferredSource(
        existing: LocationSampleSource,
        new: LocationSampleSource
    ) -> LocationSampleSource {
        return new.priority > existing.priority ? new : existing
    }

    private static func totalDistance(for locations: [CLLocation]) -> CLLocationDistance {
        guard locations.count > 1 else { return 0 }

        return zip(locations, locations.dropFirst()).reduce(0) { partialResult, pair in
            partialResult + pair.0.distance(from: pair.1)
        }
    }

    private func regularPlaceDefinitions() throws -> [RegularPlaceDefinitionDTO] {
        try modelContext.fetch(FetchDescriptor<KnownLocation>()).map(RegularPlaceDefinitionDTO.init)
    }

    private static func distanceMeters(from lhs: CLLocationCoordinate2D, to rhs: CLLocationCoordinate2D) -> CLLocationDistance {
        let left = CLLocation(latitude: lhs.latitude, longitude: lhs.longitude)
        let right = CLLocation(latitude: rhs.latitude, longitude: rhs.longitude)
        return left.distance(from: right)
    }
}

/// Provides a private identifier for one Moves installation. It is intentionally
/// not derived from an Apple device identifier, so it cannot be used outside the
/// user's own iCloud timeline to recognise a handset.
enum DeviceIdentityStore {
    private static let service = "de.holgerkrupp.Moves"
    private static let account = "multi-device-installation-id"
    private static let fallbackDefaultsKey = "Moves.multiDevice.installationID"

    static let currentIdentifier: String = loadOrCreateIdentifier()

    static var displayName: String {
        let stored = UserDefaults.standard.string(forKey: "Moves.multiDevice.displayName")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let stored, !stored.isEmpty {
            return stored
        }
        #if canImport(UIKit)
        return UIDevice.current.name
        #else
        return Host.current().localizedName ?? "Mac"
        #endif
    }

    private static func loadOrCreateIdentifier() -> String {
        if let existing = readKeychainValue(), !existing.isEmpty {
            return existing
        }

        if let existing = UserDefaults.standard.string(forKey: fallbackDefaultsKey), !existing.isEmpty {
            saveKeychainValue(existing)
            return existing
        }

        let identifier = UUID().uuidString.lowercased()
        UserDefaults.standard.set(identifier, forKey: fallbackDefaultsKey)
        saveKeychainValue(identifier)
        return identifier
    }

    private static func readKeychainValue() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func saveKeychainValue(_ value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            attributes.forEach { addQuery[$0.key] = $0.value }
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }
}

#if canImport(UIKit)
enum MultiDeviceLocationRole: String {
    case tracking
    case management
}

@MainActor
final class MultiDevicePresenceManager: ObservableObject {
    @Published var shouldChooseLocationRole = false
    @Published private(set) var otherDeviceNames: [String] = []

    private let modelContainer: ModelContainer

    init(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
    }

    var promptMessage: String {
        guard !otherDeviceNames.isEmpty else {
            return "Should this device record location changes for your timeline, or remain read-only and manage the shared timeline?"
        }

        let names = otherDeviceNames.joined(separator: ", ")
        return "Moves found \(names) in this iCloud account. Should this device record location changes, or only manage and view the shared timeline?"
    }

    func refreshPresence() {
        MovesStartupInstrumentation.event("devicePresenceRefresh")
        let context = ModelContext(modelContainer)
        let currentIdentifier = DeviceIdentityStore.currentIdentifier

        do {
            MovesStartupInstrumentation.event("devicePresenceFetch")
            let profiles = try context.fetch(FetchDescriptor<MovesDeviceProfile>())
            if let currentProfile = profiles.first(where: { $0.deviceIdentifier == currentIdentifier }) {
                currentProfile.displayName = DeviceIdentityStore.displayName
                currentProfile.lastSeenAt = .now
            } else {
                context.insert(MovesDeviceProfile(
                    deviceIdentifier: currentIdentifier,
                    displayName: DeviceIdentityStore.displayName
                ))
            }
            MovesStartupInstrumentation.event("devicePresenceSave")
            try context.save()

            MovesStartupInstrumentation.event("devicePresenceFetch")
            let refreshedProfiles = try context.fetch(FetchDescriptor<MovesDeviceProfile>())
            otherDeviceNames = refreshedProfiles
                .filter { $0.deviceIdentifier != currentIdentifier }
                .map { profile in
                    profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "Another device"
                        : profile.displayName
                }
                .sorted()

            if UserDefaults.standard.object(
                forKey: MovesLocationCaptureManager.BackgroundLocationListeningSettings.roleWasChosenKey
            ) == nil {
                shouldChooseLocationRole = true
            }
        } catch {
            print("Failed to publish multi-device presence: \(error.localizedDescription)")
        }
    }

    func choose(_ role: MultiDeviceLocationRole, captureManager: MovesLocationCaptureManager) {
        shouldChooseLocationRole = false
        captureManager.applyMultiDeviceLocationRole(role)
    }
}
#endif

enum MultiDeviceActivityKind: Equatable {
    case singleJourney
    case coTravelling
    case independentJourneys
}

struct MultiDeviceDayResolution: Equatable {
    let kind: MultiDeviceActivityKind
    let visibleDeviceIdentifier: String?
    let otherMovingDeviceIdentifiers: [String]

    func includes(_ deviceIdentifier: String) -> Bool {
        // Pre-migration records remain visible. New records are resolved using
        // their installation identity.
        guard !deviceIdentifier.isEmpty else { return true }
        return visibleDeviceIdentifier == nil || deviceIdentifier == visibleDeviceIdentifier
    }
}

/// A deterministic, local projection of the synced sample stream. CloudKit
/// continues to retain every observation; this resolver decides which device's
/// records should form the personal timeline on this handset.
enum MultiDeviceTimelineResolver {
    private static let minimumMovingDistance: CLLocationDistance = 250
    private static let matchingTimeWindow: TimeInterval = 5 * 60
    private static let matchingDistance: CLLocationDistance = 250
    private static let minimumCoTravelMatches = 3
    private static let coTravelMatchRatio = 0.7

    static func resolve(
        samples: [LocationSample],
        preferredDeviceIdentifier: String = DeviceIdentityStore.currentIdentifier
    ) -> MultiDeviceDayResolution {
        let groups = Dictionary(grouping: samples.filter { !$0.deviceIdentifier.isEmpty }) {
            $0.deviceIdentifier
        }
        guard groups.count > 1 else {
            return MultiDeviceDayResolution(
                kind: .singleJourney,
                visibleDeviceIdentifier: groups.keys.first,
                otherMovingDeviceIdentifiers: []
            )
        }

        let profiles = groups.map { DeviceProfile(identifier: $0.key, samples: $0.value) }
        let moving = profiles.filter(\.isMoving)
        guard moving.count > 1 else {
            return MultiDeviceDayResolution(
                kind: .singleJourney,
                visibleDeviceIdentifier: moving.first?.identifier ?? preferredDeviceIdentifier,
                otherMovingDeviceIdentifiers: []
            )
        }

        let areAllCoTravelling = moving.dropFirst().allSatisfy {
            areCoTravelling(moving[0].samples, $0.samples)
        }
        if areAllCoTravelling {
            let representative = preferredRepresentative(from: moving)
            return MultiDeviceDayResolution(
                kind: .coTravelling,
                visibleDeviceIdentifier: representative.identifier,
                otherMovingDeviceIdentifiers: moving.map(\.identifier).filter { $0 != representative.identifier }
            )
        }

        let selected = moving.first(where: { $0.identifier == preferredDeviceIdentifier })
            ?? preferredRepresentative(from: moving)
        return MultiDeviceDayResolution(
            kind: .independentJourneys,
            visibleDeviceIdentifier: selected.identifier,
            otherMovingDeviceIdentifiers: moving.map(\.identifier).filter { $0 != selected.identifier }
        )
    }

    private static func areCoTravelling(_ left: [LocationSample], _ right: [LocationSample]) -> Bool {
        let orderedRight = right.sorted { $0.timestamp < $1.timestamp }
        let matched = left.filter { sample in
            orderedRight.contains { other in
                abs(other.timestamp.timeIntervalSince(sample.timestamp)) <= matchingTimeWindow
                    && sample.asLocation.distance(from: other.asLocation) <= matchingDistance
            }
        }
        guard matched.count >= minimumCoTravelMatches else { return false }
        return Double(matched.count) / Double(max(left.count, 1)) >= coTravelMatchRatio
    }

    private static func preferredRepresentative(from profiles: [DeviceProfile]) -> DeviceProfile {
        profiles.sorted {
            if $0.qualityScore == $1.qualityScore {
                return $0.identifier < $1.identifier
            }
            return $0.qualityScore > $1.qualityScore
        }.first!
    }

    private struct DeviceProfile {
        let identifier: String
        let samples: [LocationSample]
        let travelledDistance: CLLocationDistance
        let qualityScore: Double

        init(identifier: String, samples: [LocationSample]) {
            self.identifier = identifier
            self.samples = samples.sorted { $0.timestamp < $1.timestamp }
            self.travelledDistance = zip(self.samples, self.samples.dropFirst()).reduce(0) {
                $0 + $1.0.asLocation.distance(from: $1.1.asLocation)
            }
            self.qualityScore = self.samples.reduce(0) { score, sample in
                score + Double(sample.source.priority * 1_000) - min(max(sample.horizontalAccuracy, 0), 999)
            }
        }

        var isMoving: Bool {
            samples.count >= 2 && travelledDistance >= MultiDeviceTimelineResolver.minimumMovingDistance
        }
    }
}

#if DEBUG
@MainActor
enum DemoDataSeeder {
    private static var roadCoordinatesCache: [String: [CLLocationCoordinate2D]] = [:]
    private static var roadCoordinatesRequestCount = 0
    private static let roadCoordinatesRequestLimit = 20

    static func makeDemoModelContainer() throws -> ModelContainer {
        let schema = Schema([
            DayTimeline.self,
            VisitPlace.self,
            KnownLocation.self,
            MoveSegment.self,
            LocationSample.self,
            MovesDeviceProfile.self,
            MotionEvidenceDay.self,
        ])
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    static func seedIfNeeded(in container: ModelContainer) {
        do {
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<DayTimeline>()

            guard try context.fetch(descriptor).isEmpty else {
                return
            }

            Task { @MainActor in
                do {
                    let context = ModelContext(container)
                    try await seed(in: context)
                } catch {
                    print("Failed to seed simulator demo data: \(error.localizedDescription)")
                }
            }
        } catch {
            print("Failed to seed simulator demo data: \(error.localizedDescription)")
        }
    }

    private static func seed(in context: ModelContext) async throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())

        for (index, route) in demoRoutes.enumerated() {
            let dayOffset = demoRoutes.count - index - 1
            guard let dayStart = calendar.date(byAdding: .day, value: -dayOffset, to: today) else {
                continue
            }

            try await seed(route: route, routeIndex: index, dayStart: dayStart, calendar: calendar, context: context)
        }

        try context.save()
    }

    private static func seed(
        route: RouteBlueprint,
        routeIndex: Int,
        dayStart: Date,
        calendar: Calendar,
        context: ModelContext
    ) async throws {
        let timeline = DayTimeline(dayStart: dayStart)
        context.insert(timeline)

        let plannedStops = plannedStops(for: route)
        guard let firstMode = plannedStops.first?.transportMode else {
            return
        }

        guard let routeStart = calendar.date(
            byAdding: .minute,
            value: startOffsetMinutes(for: firstMode, routeIndex: routeIndex),
            to: dayStart
        ) else {
            return
        }

        var currentTime = routeStart
        var places: [VisitPlace] = []
        var pendingMoves: [PendingMove] = []

        for (stopIndex, plannedStop) in plannedStops.enumerated() {
            let dwellMinutes = dwellMinutes(for: routeIndex, stopIndex: stopIndex)
            let arrival = currentTime
            let departure = arrival.addingTimeInterval(TimeInterval(dwellMinutes * 60))

            let place = VisitPlace(
                arrivalDate: arrival,
                departureDate: departure,
                latitude: plannedStop.stop.coordinate.latitude,
                longitude: plannedStop.stop.coordinate.longitude,
                horizontalAccuracy: horizontalAccuracy(for: plannedStop.transportMode),
                userLabel: plannedStop.stop.label
            )
            place.dayTimeline = timeline
            context.insert(place)
            places.append(place)

            currentTime = departure

            guard stopIndex < plannedStops.count - 1 else {
                continue
            }

            let nextStop = plannedStops[stopIndex + 1]
            let legGeometry = await makeLegGeometry(
                from: plannedStop.stop.coordinate,
                to: nextStop.stop.coordinate,
                routeIndex: routeIndex,
                legIndex: stopIndex,
                mode: nextStop.transportMode
            )
            let travelDurationMinutes = travelDurationMinutes(
                for: legGeometry.distanceMeters,
                mode: nextStop.transportMode
            )
            let moveStart = departure
            let moveEnd = departure.addingTimeInterval(TimeInterval(travelDurationMinutes * 60))
            let samples = makeSamples(
                from: legGeometry.coordinates,
                moveStart: moveStart,
                moveEnd: moveEnd,
                routeIndex: routeIndex,
                legIndex: stopIndex,
                mode: nextStop.transportMode
            )

            pendingMoves.append(
                PendingMove(
                    startIndex: stopIndex,
                    endIndex: stopIndex + 1,
                    startDate: moveStart,
                    endDate: moveEnd,
                    transportMode: nextStop.transportMode,
                    distanceMeters: legGeometry.distanceMeters,
                    stepCount: stepCount(for: legGeometry.distanceMeters, mode: nextStop.transportMode),
                    samples: samples
                )
            )

            currentTime = moveEnd
        }

        for (moveIndex, pendingMove) in pendingMoves.enumerated() {
        let move = MoveSegment(
                dedupeKey: moveDedupeKey(
                    routeIndex: routeIndex,
                    moveIndex: moveIndex,
                    startDate: pendingMove.startDate,
                    endDate: pendingMove.endDate
                ),
                startDate: pendingMove.startDate,
                endDate: pendingMove.endDate,
                transportMode: pendingMove.transportMode,
                distanceMeters: pendingMove.distanceMeters,
                stepCount: pendingMove.stepCount
            )
            move.startPlace = places[pendingMove.startIndex]
            move.endPlace = places[pendingMove.endIndex]
            move.dayTimeline = timeline
            context.insert(move)

            for sample in pendingMove.samples {
                sample.dayTimeline = timeline
                sample.moveSegment = move
                context.insert(sample)
            }
        }
    }

    private static func makeLegGeometry(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        routeIndex: Int,
        legIndex: Int,
        mode: TransportMode
    ) async -> LegGeometry {
        let directDistance = distanceMeters(from: start, to: end)
        let sampleCount = max(4, min(7, Int(directDistance / 850) + 4))
        let bendDirection = ((routeIndex + legIndex) % 2 == 0) ? 1.0 : -1.0
        let bendStrength = 0.10 + Double((routeIndex + legIndex) % 3) * 0.03

        let pathCoordinates = await roadCoordinates(
            from: start,
            to: end,
            mode: mode
        ) ?? curvedPoints(
            from: start,
            to: end,
            count: sampleCount,
            bendDirection: bendDirection,
            bendStrength: bendStrength
        )
        let coordinates = sampleCoordinates(
            from: pathCoordinates,
            maximumCount: sampleCount
        )
        let distanceMeters = pathDistance(for: [start] + pathCoordinates + [end])

        return LegGeometry(coordinates: coordinates, distanceMeters: distanceMeters)
    }

    private static func makeSamples(
        from coordinates: [CLLocationCoordinate2D],
        moveStart: Date,
        moveEnd: Date,
        routeIndex: Int,
        legIndex: Int,
        mode: TransportMode
    ) -> [LocationSample] {
        guard !coordinates.isEmpty else { return [] }

        let duration = moveEnd.timeIntervalSince(moveStart)
        let sampleSpeed = speedMetersPerSecond(for: mode)

        return coordinates.enumerated().map { index, coordinate in
            let fraction = Double(index + 1) / Double(coordinates.count + 1)
            let timestamp = moveStart.addingTimeInterval(duration * fraction)
            let location = CLLocation(
                coordinate: coordinate,
                altitude: 0,
                horizontalAccuracy: horizontalAccuracy(for: mode),
                verticalAccuracy: -1,
                course: -1,
                speed: sampleSpeed,
                timestamp: timestamp
            )

            return LocationSample(
                location: location,
                source: .significantChange,
                dedupeKey: "demo-leg-\(routeIndex)-\(legIndex)-\(index)"
            )
        }
    }

    private static func roadCoordinates(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        mode: TransportMode
    ) async -> [CLLocationCoordinate2D]? {
        let cacheKey = roadCoordinatesCacheKey(from: start, to: end, mode: mode)
        if let cached = roadCoordinatesCache[cacheKey] {
            return cached
        }

        guard roadCoordinatesRequestCount < roadCoordinatesRequestLimit else {
            return nil
        }

        let transportTypes = mapTransportTypes(for: mode)
        guard !transportTypes.isEmpty else {
            return nil
        }

        roadCoordinatesRequestCount += 1

        for transportType in transportTypes {
            guard await DirectionsRequestLimiter.shared.reserveSlot() else {
                return nil
            }

            let request = MKDirections.Request()
            request.source = mapItem(for: start)
            request.destination = mapItem(for: end)
            request.transportType = transportType
            request.requestsAlternateRoutes = false

            do {
                let response = try await MKDirections(request: request).calculate()
                guard let route = response.routes.first else {
                    continue
                }

                let coordinates = polylineCoordinates(route.polyline)
                guard coordinates.count > 1 else {
                    continue
                }

                roadCoordinatesCache[cacheKey] = coordinates
                return coordinates
            } catch {
                let throttled = await DirectionsRequestLimiter.shared.registerFailure(error)
                if throttled {
                    return nil
                }
                continue
            }
        }

        return nil
    }

    private static func roadCoordinatesCacheKey(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        mode: TransportMode
    ) -> String {
        [
            mode.rawValue,
            String(format: "%.4f", start.latitude),
            String(format: "%.4f", start.longitude),
            String(format: "%.4f", end.latitude),
            String(format: "%.4f", end.longitude)
        ]
        .joined(separator: "|")
    }

    private static func curvedPoints(
        from start: CLLocationCoordinate2D,
        to end: CLLocationCoordinate2D,
        count: Int,
        bendDirection: Double,
        bendStrength: Double
    ) -> [CLLocationCoordinate2D] {
        guard count > 0 else { return [] }

        let latDelta = end.latitude - start.latitude
        let lonDelta = end.longitude - start.longitude
        let scale = max(abs(latDelta), abs(lonDelta))
        let perpendicularLat = -lonDelta
        let perpendicularLon = latDelta

        return (1...count).map { index in
            let t = Double(index) / Double(count + 1)
            let wave = sin(.pi * t)
            let offset = scale * bendStrength * wave * bendDirection

            return CLLocationCoordinate2D(
                latitude: start.latitude + (latDelta * t) + (perpendicularLat * offset),
                longitude: start.longitude + (lonDelta * t) + (perpendicularLon * offset)
            )
        }
    }

    private static func sampleCoordinates(
        from coordinates: [CLLocationCoordinate2D],
        maximumCount: Int
    ) -> [CLLocationCoordinate2D] {
        guard coordinates.count > maximumCount, maximumCount > 1 else {
            return coordinates
        }

        let step = Double(coordinates.count - 1) / Double(maximumCount - 1)
        return (0..<maximumCount).map { index in
            let rawIndex = Int((Double(index) * step).rounded(.toNearestOrAwayFromZero))
            return coordinates[min(rawIndex, coordinates.count - 1)]
        }
    }

    private static func polylineCoordinates(_ polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        guard polyline.pointCount > 0 else { return [] }

        var coordinates = Array(
            repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0),
            count: polyline.pointCount
        )
        polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: polyline.pointCount))
        return coordinates
    }

    private static func pathDistance(for coordinates: [CLLocationCoordinate2D]) -> Double {
        guard coordinates.count > 1 else { return 0 }

        return zip(coordinates, coordinates.dropFirst()).reduce(0) { partialResult, pair in
            partialResult + distanceMeters(from: pair.0, to: pair.1)
        }
    }

    private static func distanceMeters(
        from lhs: CLLocationCoordinate2D,
        to rhs: CLLocationCoordinate2D
    ) -> CLLocationDistance {
        let left = CLLocation(latitude: lhs.latitude, longitude: lhs.longitude)
        let right = CLLocation(latitude: rhs.latitude, longitude: rhs.longitude)
        return left.distance(from: right)
    }

    private static func travelDurationMinutes(
        for distanceMeters: CLLocationDistance,
        mode: TransportMode
    ) -> Int {
        let metersPerMinute: Double
        let minimumMinutes: Int

        switch mode {
        case .walking:
            metersPerMinute = 85
            minimumMinutes = 12
        case .running:
            metersPerMinute = 180
            minimumMinutes = 8
        case .cycling:
            metersPerMinute = 260
            minimumMinutes = 10
        case .swimming:
            metersPerMinute = 55
            minimumMinutes = 12
        case .automotive, .motorcycle:
            metersPerMinute = 700
            minimumMinutes = 12
        case .train:
            metersPerMinute = 1_200
            minimumMinutes = 14
        case .plane:
            metersPerMinute = 6_000
            minimumMinutes = 25
        case .boat, .stationary, .unknown:
            metersPerMinute = 85
            minimumMinutes = 12
        }

        let estimatedMinutes = Int((distanceMeters / metersPerMinute).rounded(.up))
        return max(estimatedMinutes, minimumMinutes)
    }

    private static func stepCount(
        for distanceMeters: CLLocationDistance,
        mode: TransportMode
    ) -> Int? {
        switch mode {
        case .walking:
            return max(Int((distanceMeters / 0.76).rounded()), 0)
        case .running:
            return max(Int((distanceMeters / 1.02).rounded()), 0)
        case .swimming, .cycling, .automotive, .motorcycle, .train, .plane, .boat, .stationary, .unknown:
            return nil
        }
    }

    private static func speedMetersPerSecond(for mode: TransportMode) -> Double {
        switch mode {
        case .walking:
            return 1.4
        case .running:
            return 3.0
        case .swimming:
            return 1.2
        case .cycling:
            return 4.6
        case .automotive, .motorcycle:
            return 11.5
        case .train:
            return 28
        case .plane:
            return 140
        case .boat, .stationary, .unknown:
            return 1.0
        }
    }

    private static func horizontalAccuracy(for mode: TransportMode) -> Double {
        switch mode {
        case .walking, .running:
            return 16
        case .swimming:
            return 22
        case .cycling:
            return 20
        case .automotive, .motorcycle:
            return 24
        case .train:
            return 28
        case .plane:
            return 40
        case .boat, .stationary, .unknown:
            return 18
        }
    }

    private static func startOffsetMinutes(
        for mode: TransportMode,
        routeIndex: Int
    ) -> Int {
        let baseMinutes: Int

        switch mode {
        case .running:
            baseMinutes = 6 * 60 + 40
        case .walking:
            baseMinutes = 8 * 60 + 15
        case .cycling:
            baseMinutes = 9 * 60 + 5
        case .swimming:
            baseMinutes = 12 * 60 + 25
        case .automotive, .motorcycle:
            baseMinutes = 10 * 60 + 20
        case .train:
            baseMinutes = 7 * 60 + 50
        case .plane:
            baseMinutes = 11 * 60 + 10
        case .boat, .stationary, .unknown:
            baseMinutes = 8 * 60
        }

        return baseMinutes + ((routeIndex % 3) * 14)
    }

    private static func dwellMinutes(
        for routeIndex: Int,
        stopIndex: Int
    ) -> Int {
        let pattern = [24, 36, 28, 42]
        return pattern[(routeIndex + stopIndex) % pattern.count]
    }

    private static func moveDedupeKey(
        routeIndex: Int,
        moveIndex: Int,
        startDate: Date,
        endDate: Date
    ) -> String {
        let startSeconds = Int(startDate.timeIntervalSince1970.rounded())
        let endSeconds = Int(endDate.timeIntervalSince1970.rounded())
        return "demo|\(routeIndex)|\(moveIndex)|\(startSeconds)|\(endSeconds)"
    }

    private static func route(
        _ title: String,
        mode: TransportMode,
        _ stops: [RouteStop]
    ) -> RouteBlueprint {
        RouteBlueprint(title: title, stages: [stage(mode, stops)])
    }

    private static func route(
        _ title: String,
        stages: [RouteStage]
    ) -> RouteBlueprint {
        RouteBlueprint(title: title, stages: stages)
    }

    private static func stage(
        _ mode: TransportMode,
        _ stops: [RouteStop]
    ) -> RouteStage {
        RouteStage(transportMode: mode, stops: stops)
    }

    private static func plannedStops(for route: RouteBlueprint) -> [PlannedStop] {
        route.stages.flatMap { stage in
            stage.stops.map { stop in
                PlannedStop(stop: stop, transportMode: stage.transportMode)
            }
        }
    }

    private static func stop(
        _ label: String,
        _ latitude: Double,
        _ longitude: Double
    ) -> RouteStop {
        RouteStop(
            label: label,
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        )
    }

    private static let demoRoutes: [RouteBlueprint] = [
        route(
            "Amsterdam Canal Ring Cycle",
            mode: .cycling,
            [
                stop("Rijksmuseum", 52.359997, 4.885218),
                stop("Vondelpark", 52.358400, 4.868500),
                stop("De Hallen", 52.367200, 4.873300),
                stop("NDSM Wharf", 52.408400, 4.894900)
            ]
        ),
        route(
            "Paris Left Bank Drift",
            mode: .walking,
            [
                stop("Jardin du Luxembourg", 48.846200, 2.337200),
                stop("Shakespeare and Company", 48.852800, 2.347000),
                stop("Musee d'Orsay", 48.860000, 2.326600),
                stop("Eiffel Tower", 48.858400, 2.294500)
            ]
        ),
        route(
            "London South Bank Loop",
            mode: .walking,
            [
                stop("Tower Bridge", 51.505500, -0.075400),
                stop("Tate Modern", 51.507600, -0.099400),
                stop("Covent Garden", 51.512900, -0.124800),
                stop("Regent's Park", 51.531300, -0.156900)
            ]
        ),
        route(
            "Barcelona Coast and Crest",
            mode: .cycling,
            [
                stop("Sagrada Familia", 41.403600, 2.174400),
                stop("Gothic Quarter", 41.383900, 2.176000),
                stop("Barceloneta", 41.378500, 2.192900),
                stop("Park Guell", 41.414500, 2.152700)
            ]
        ),
        route(
            "Rome Ancient-to-River Walk",
            mode: .walking,
            [
                stop("Colosseum", 41.890200, 12.492200),
                stop("Piazza Venezia", 41.895500, 12.482300),
                stop("Trastevere", 41.889500, 12.470800),
                stop("Vatican Museums", 41.906500, 12.453600)
            ]
        ),
        route(
            "Copenhagen Harbor Hop",
            mode: .cycling,
            [
                stop("Nyhavn", 55.679800, 12.589200),
                stop("Christianshavn", 55.673600, 12.599900),
                stop("Designmuseum Danmark", 55.692900, 12.581900),
                stop("CopenHill", 55.696000, 12.589400)
            ]
        ),
        route(
            "New York High Line Circuit",
            mode: .walking,
            [
                stop("Hudson Yards", 40.754000, -74.001800),
                stop("Chelsea Market", 40.742300, -74.006000),
                stop("The Met", 40.779400, -73.963200),
                stop("Central Park South", 40.766100, -73.977600)
            ]
        ),
        route(
            "Tokyo Neon Loop",
            mode: .walking,
            [
                stop("Shibuya Crossing", 35.659500, 139.700500),
                stop("Meiji Jingu", 35.676400, 139.699300),
                stop("Akihabara", 35.698400, 139.773000),
                stop("Asakusa Senso-ji", 35.714800, 139.796700)
            ]
        ),
        route(
            "Kyoto Temple Run",
            mode: .running,
            [
                stop("Arashiyama Bamboo Grove", 35.009400, 135.671800),
                stop("Tenryu-ji", 35.016900, 135.670400),
                stop("Kinkaku-ji", 35.039400, 135.729200),
                stop("Fushimi Inari", 34.967100, 135.772700)
            ]
        ),
        route(
            "Singapore Bay Orbit",
            mode: .walking,
            [
                stop("Gardens by the Bay", 1.281600, 103.863600),
                stop("Marina Bay Sands", 1.283400, 103.860000),
                stop("Chinatown", 1.283700, 103.843100),
                stop("Little India", 1.306600, 103.849500)
            ]
        ),
        route(
            "San Francisco Hills Tour",
            mode: .cycling,
            [
                stop("Ferry Building", 37.795500, -122.393700),
                stop("Coit Tower", 37.802400, -122.405800),
                stop("Lombard Street", 37.802100, -122.418700),
                stop("Golden Gate Bridge Vista", 37.819900, -122.478300)
            ]
        ),
        route(
            "Kona Ironman Bike + Marathon",
            stages: [
                stage(
                    .cycling,
                    [
                        stop("Kailua Pier", 19.639400, -155.996000),
                        stop("Queen K Highway", 19.623500, -155.972000),
                        stop("Keauhou Bay", 19.558000, -155.964800),
                        stop("Waikoloa Beach", 19.938600, -155.859000),
                        stop("Hawi Turnaround", 20.239600, -155.822200),
                        stop("T2 / Kailua Pier", 19.639400, -155.996000)
                    ]
                ),
                stage(
                    .running,
                    [
                        stop("Alii Drive Sunrise", 19.637900, -155.989300),
                        stop("Natural Energy Lab", 19.615200, -155.987400),
                        stop("Palani Road Climb", 19.643300, -155.980900),
                        stop("Kailua Pier Finish", 19.639400, -155.996000)
                    ]
                )
            ]
        ),
        route(
            "Las Vegas Heist Escape",
            mode: .automotive,
            [
                stop("Bellagio", 36.112600, -115.177100),
                stop("Caesars Palace", 36.116300, -115.174500),
                stop("The Venetian", 36.121100, -115.171300),
                stop("Fremont Street", 36.170900, -115.140900),
                stop("Harry Reid Airport", 36.084000, -115.153700)
            ]
        ),
        route(
            "Istanbul Bosphorus Crossing",
            mode: .walking,
            [
                stop("Hagia Sophia", 41.008600, 28.980200),
                stop("Grand Bazaar", 41.010500, 28.968000),
                stop("Galata Bridge", 41.019800, 28.973500),
                stop("Kadikoy Pier", 40.990900, 29.026200)
            ]
        ),
        route(
            "Mexico City Culture Arc",
            mode: .cycling,
            [
                stop("Zocalo", 19.432600, -99.133200),
                stop("Alameda Central", 19.435200, -99.141500),
                stop("Chapultepec", 19.420400, -99.181200),
                stop("Coyoacan", 19.349900, -99.162100)
            ]
        ),
        route(
            "Rio Skyline Loop",
            mode: .automotive,
            [
                stop("Copacabana", -22.971100, -43.182200),
                stop("Sugarloaf", -22.948600, -43.158300),
                stop("Santa Teresa", -22.917700, -43.189700),
                stop("Christ the Redeemer", -22.951900, -43.210500)
            ]
        ),
        route(
            "Monaco Grand Prix Circuit",
            mode: .automotive,
            [
                stop("Casino Square", 43.739700, 7.428900),
                stop("Fairmont Hairpin", 43.737000, 7.430600),
                stop("Tunnel", 43.734500, 7.426900),
                stop("Port Hercule", 43.733000, 7.421000),
                stop("Tabac Corner", 43.732000, 7.423300),
                stop("La Rascasse", 43.731300, 7.424900)
            ]
        ),
        route(
            "Boston Marathon Finish Push",
            mode: .running,
            [
                stop("Hopkinton Center", 42.215000, -71.515000),
                stop("Wellesley College", 42.295000, -71.292000),
                stop("Heartbreak Hill", 42.333300, -71.212000),
                stop("Boston College", 42.335200, -71.168000),
                stop("Kenmore Square", 42.348000, -71.095000),
                stop("Copley Square", 42.350600, -71.076000)
            ]
        ),
        route(
            "Seoul Palace-to-River Loop",
            mode: .walking,
            [
                stop("Gyeongbokgung", 37.579600, 126.977000),
                stop("Insadong", 37.574000, 126.986400),
                stop("Dongdaemun Design Plaza", 37.566400, 127.009600),
                stop("Banpo Bridge", 37.516500, 126.996300)
            ]
        ),
        route(
            "Sydney Harbour Sweep",
            mode: .running,
            [
                stop("Circular Quay", -33.861100, 151.210900),
                stop("Opera House", -33.856800, 151.215300),
                stop("Royal Botanic Garden", -33.864700, 151.216800),
                stop("Bondi Beach", -33.890800, 151.274300)
            ]
        )
    ]

    private struct RouteBlueprint {
        let title: String
        let stages: [RouteStage]
    }

    private struct RouteStage {
        let transportMode: TransportMode
        let stops: [RouteStop]
    }

    private struct RouteStop {
        let label: String
        let coordinate: CLLocationCoordinate2D
    }

    private struct PlannedStop {
        let stop: RouteStop
        let transportMode: TransportMode
    }

    private struct PendingMove {
        let startIndex: Int
        let endIndex: Int
        let startDate: Date
        let endDate: Date
        let transportMode: TransportMode
        let distanceMeters: CLLocationDistance
        let stepCount: Int?
        let samples: [LocationSample]
    }

    private struct LegGeometry {
        let coordinates: [CLLocationCoordinate2D]
        let distanceMeters: CLLocationDistance
    }

    private static func mapItem(for coordinate: CLLocationCoordinate2D) -> MKMapItem {
        if #unavailable(iOS 26.0) {
            return MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        }

        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return MKMapItem(location: location, address: nil)
    }

    private static func mapTransportTypes(for mode: TransportMode) -> [MKDirectionsTransportType] {
        switch mode {
        case .automotive, .motorcycle:
            // Some POI points are inside buildings, so walking fallback improves route seeding.
            return [.automobile, .walking]
        case .walking, .running:
            return [.walking]
        case .cycling:
            return [.cycling, .walking]
        case .swimming:
            return []
        case .train:
            return [.transit, .automobile]
        case .plane:
            return []
        case .boat, .stationary, .unknown:
            return []
        }
    }
}
#endif
