import CoreLocation
import Foundation
import SwiftData

enum TimelineDayPresentationLimits {
    static let maxLoadedMoves = 240
    static let maxLoadedPlaces = 240
    /// About five hours of route tracking at driving speed.
    static let maxLoadedSamples = 20_000
    static let maxRouteSamplesPerMove = 500
    static let maxTrackedSamplesPerMove = 2_000
}

struct TimelinePlaceSnapshot: Identifiable, Sendable, Hashable, Codable {
    let id: UUID
    let deviceIdentifier: String
    let arrivalDate: Date
    let departureDate: Date?
    let latitude: Double
    let longitude: Double
    let horizontalAccuracy: Double
    let userLabel: String?
    let regularPlaceID: UUID?
    let regularPlaceName: String?
    let autoLabel: String?
    let comment: String?
    let dayKey: String?
    var provenanceRawValue: String? = nil
    var departureIsInferred: Bool? = nil
    var timeZoneIdentifier: String? = nil

    var isInferredStay: Bool {
        provenanceRawValue == VisitPlaceProvenance.inferredLocationSamples.rawValue
    }

    var hasApproximateDuration: Bool { isInferredStay || departureIsInferred == true }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var displayTitle: String {
        if let userLabel, !userLabel.isEmpty { return userLabel }
        if let regularPlaceName, !regularPlaceName.isEmpty { return regularPlaceName }
        return UnnamedStayTitle.text(autoLabel: autoLabel, latitude: latitude, longitude: longitude)
    }

    init(_ place: VisitPlace) { self.init(place, definitions: nil) }

    init(_ place: VisitPlace, definitions: [RegularPlaceDefinitionDTO]?) {
        id = place.id
        deviceIdentifier = place.deviceIdentifier
        arrivalDate = place.arrivalDate
        departureDate = place.departureDate
        latitude = place.latitude
        longitude = place.longitude
        horizontalAccuracy = place.horizontalAccuracy
        userLabel = place.userLabel
        if let definitions, let id = place.regularPlaceID {
            let current = definitions.first { $0.id == id }
            regularPlaceID = current?.id
            regularPlaceName = current?.name
        } else {
            regularPlaceID = place.regularPlaceID
            regularPlaceName = place.regularPlaceName
        }
        autoLabel = place.autoLabel
        comment = place.comment
        dayKey = place.dayTimeline?.dayKey
        provenanceRawValue = place.provenanceRawValue
        departureIsInferred = place.departureIsInferred
        timeZoneIdentifier = place.timeZoneIdentifier
    }
}

struct TimelineSampleSnapshot: Identifiable, Sendable, Hashable, Codable {
    var id: String { dedupeKey + "|" + String(timestamp.timeIntervalSince1970) }
    let dedupeKey: String
    let deviceIdentifier: String
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double
    let horizontalAccuracy: Double
    let speed: Double
    let sourceRawValue: String
    let moveID: UUID?

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    var source: LocationSampleSource {
        LocationSampleSource(rawValue: sourceRawValue) ?? .significantChange
    }

    init(
        dedupeKey: String,
        deviceIdentifier: String,
        timestamp: Date,
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        speed: Double,
        sourceRawValue: String,
        moveID: UUID?
    ) {
        self.dedupeKey = dedupeKey
        self.deviceIdentifier = deviceIdentifier
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.sourceRawValue = sourceRawValue
        self.moveID = moveID
    }

    init(_ sample: LocationSample) {
        dedupeKey = sample.dedupeKey
        deviceIdentifier = sample.deviceIdentifier
        timestamp = sample.timestamp
        latitude = sample.latitude
        longitude = sample.longitude
        altitude = sample.altitude
        horizontalAccuracy = sample.horizontalAccuracy
        speed = sample.speed
        sourceRawValue = sample.sourceRawValue
        moveID = sample.moveSegment?.id
    }
}

struct TimelineMoveSnapshot: Identifiable, Sendable, Hashable, Codable {
    let id: UUID
    let deviceIdentifier: String
    let startDate: Date
    let endDate: Date
    let timelineStartDate: Date
    let transportModeRawValue: String
    let distanceMeters: Double
    let stepCount: Int?
    let comment: String?
    let isExcludedFromConnectionStatistics: Bool
    let usesImportedRoute: Bool
    let usesHealthWorkoutRoute: Bool
    let usesRouteTracking: Bool
    var trackGapDistance: Double? = nil
    let startPlace: TimelinePlaceSnapshot?
    let endPlace: TimelinePlaceSnapshot?
    var startRegularPlaceName: String? = nil
    var endRegularPlaceName: String? = nil
    var manualRouteCoordinates: [RouteCoordinateStoragePoint]?
    var cachedRouteCoordinates: [RouteCoordinateStoragePoint]?
    var rawRouteCoordinates: [RouteCoordinateStoragePoint]
    var routeCacheSignature: String
    let dayKey: String?
    var isTransportModeGuess: Bool? = nil
    var startAirportName: String? = nil
    var endAirportName: String? = nil
    /// Walking the phone's motion data saw but no location explains. Not a stored
    /// move, so it has no route and no details to open.
    var isMotionOnlyEpisode: Bool? = nil
    var isMotionOnlyRoundTrip: Bool? = nil

    var isMotionOnly: Bool { isMotionOnlyEpisode == true || isMotionOnlyRoundTrip == true }

    var transportMode: TransportMode {
        TransportMode(rawValue: transportModeRawValue) ?? .unknown
    }

    var displayedRouteCoordinates: [RouteCoordinateStoragePoint] {
        manualRouteCoordinates ?? cachedRouteCoordinates ?? rawRouteCoordinates
    }

    var startEndpointTitle: String {
        Self.endpointTitle(startPlace, airport: startAirportName, regularPlace: startRegularPlaceName) ?? "Unknown start"
    }
    var endEndpointTitle: String {
        Self.endpointTitle(endPlace, airport: endAirportName, regularPlace: endRegularPlaceName) ?? "Unknown destination"
    }

    /// Names the user chose win; a flight's airport beats a geocoded or
    /// coordinate title.
    private static func endpointTitle(
        _ place: TimelinePlaceSnapshot?, airport: String?, regularPlace: String?
    ) -> String? {
        if let place, place.userLabel?.isEmpty == false || place.regularPlaceName?.isEmpty == false {
            return place.displayTitle
        }
        return regularPlace ?? airport ?? place?.displayTitle
    }

    var timelineDuration: TimeInterval {
        max(endDate.timeIntervalSince(timelineStartDate), 0)
    }

    init(motionOnly episode: MotionOnlyEpisode, deviceIdentifier: String, dayKey: String?) {
        let id = MotionOnlyWalks.identifier(for: episode.start)
        self.id = id
        self.deviceIdentifier = deviceIdentifier
        startDate = episode.start
        endDate = episode.end
        timelineStartDate = episode.start
        transportModeRawValue = episode.mode.rawValue
        distanceMeters = episode.distanceMeters ?? 0
        stepCount = episode.stepCount
        comment = nil
        isExcludedFromConnectionStatistics = true
        usesImportedRoute = false
        usesHealthWorkoutRoute = false
        usesRouteTracking = false
        startPlace = nil
        endPlace = nil
        manualRouteCoordinates = nil
        cachedRouteCoordinates = nil
        rawRouteCoordinates = []
        routeCacheSignature = "motion-only|\(id.uuidString)"
        self.dayKey = dayKey
        isMotionOnlyEpisode = true
    }

    init(
        _ move: MoveSegment,
        startPlace: TimelinePlaceSnapshot?,
        endPlace: TimelinePlaceSnapshot?,
        samples: [TimelineSampleSnapshot],
        flightSamples: [LocationSample] = [],
        usesImportedRoute: Bool,
        usesHealthWorkoutRoute: Bool,
        usesRouteTracking: Bool,
        regularPlaceDefinitions: [RegularPlaceDefinitionDTO] = []
    ) {
        id = move.id
        isMotionOnlyRoundTrip = move.isMotionOnlyRoundTrip ? true : nil
        deviceIdentifier = move.deviceIdentifier
        startDate = move.startDate
        endDate = move.endDate
        let departureStart = startPlace?.departureDate ?? move.startDate
        timelineStartDate = min(max(departureStart, move.startDate), move.endDate)
        transportModeRawValue = move.transportModeRawValue
        distanceMeters = move.distanceMeters
        stepCount = move.stepCount
        comment = move.comment
        isExcludedFromConnectionStatistics = move.isExcludedFromConnectionStatistics
        self.usesImportedRoute = usesImportedRoute || move.importedRouteData != nil
        self.usesHealthWorkoutRoute = usesHealthWorkoutRoute
        self.usesRouteTracking = usesRouteTracking
        trackGapDistance = RouteDisplaySamples.trackGapDistance(
            samples, mode: move.transportMode, source: \.source, timestamp: \.timestamp, coordinate: \.coordinate
        )
        self.startPlace = startPlace
        self.endPlace = endPlace
        // Labels describe actual endpoint observations, never synthetic VisitPlace models.
        if move.transportModeProvenance == .automatic, !self.usesImportedRoute, !usesHealthWorkoutRoute {
            if startPlace == nil, let first = samples.min(by: { $0.timestamp < $1.timestamp }) {
                startRegularPlaceName = RegularPlaceMatcher.automaticMatch(coordinate: first.coordinate,
                    accuracy: first.horizontalAccuracy, among: regularPlaceDefinitions)?.name
            }
            if endPlace == nil, let last = samples.max(by: { $0.timestamp < $1.timestamp }) {
                endRegularPlaceName = RegularPlaceMatcher.automaticMatch(coordinate: last.coordinate,
                    accuracy: last.horizontalAccuracy, among: regularPlaceDefinitions)?.name
            }
        }
        manualRouteCoordinates = nil
        routeCacheSignature = "deferred|\(move.id.uuidString)"
        cachedRouteCoordinates = nil
        rawRouteCoordinates = []
        if move.transportMode == .plane {
            let airports = move.flightAirports(
                startPlace: startPlace?.coordinate, endPlace: endPlace?.coordinate, samples: flightSamples
            )
            startAirportName = airports.origin?.name
            endAirportName = airports.destination?.name
        }
        dayKey = move.dayTimeline?.dayKey
        isTransportModeGuess = move.isTransportModeGuess && !self.usesImportedRoute && !usesHealthWorkoutRoute
    }
}

/// Bounded, model-free inputs needed to construct route geometry after the
/// first Timeline rows are on screen. Imported route payload decoding and route
/// deduplication are intentionally deferred by the staged snapshot API.
struct TimelineMoveRouteGeometryInput: Sendable, Hashable {
    let moveID: UUID
    var transportMode: TransportMode = .unknown
    let importedRouteData: Data?
    var reconstructionAnchorsData: Data? = nil
    var manualRouteData: Data? = nil
    var syncedRouteData: Data? = nil
    var syncedRouteSignature: String? = nil
    let startPlace: TimelinePlaceSnapshot?
    let endPlace: TimelinePlaceSnapshot?
    let samples: [TimelineSampleSnapshot]
    let usesHealthWorkoutRoute: Bool
}

struct TimelinePreparedRouteGeometry: Sendable, Hashable {
    let moveID: UUID
    let rawCoordinates: [RouteCoordinateStoragePoint]
}

enum TimelineRouteGeometryPreparer {
    /// Pure value work suitable for a detached task. Its input is capped by
    /// `maxRouteSamplesPerMove` before crossing the actor boundary.
    nonisolated static func prepare(
        _ inputs: [TimelineMoveRouteGeometryInput]
    ) throws -> [TimelinePreparedRouteGeometry] {
        var prepared: [TimelinePreparedRouteGeometry] = []
        prepared.reserveCapacity(inputs.count)
        for input in inputs {
            try Task.checkCancellation()
            let anchors = input.reconstructionAnchorsData.flatMap {
                try? JSONDecoder().decode([RouteCoordinateStoragePoint].self, from: $0)
            } ?? []
            let coordinates: [CLLocationCoordinate2D]
            if input.reconstructionAnchorsData == MoveSegment.motionOnlyReconstructionAnchors {
                coordinates = []
            } else if let imported = ImportedRoutePayloadCodec.decode(input.importedRouteData), imported.count > 1 {
                coordinates = imported.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) }
            } else if !input.samples.contains(where: { $0.source.isRouteTrack }), anchors.count > 1 {
                coordinates = anchors.map(\.coordinate)
            } else {
                let samples = RouteDisplaySamples.trackGapDistance(
                    input.samples, mode: input.transportMode, source: \.source, timestamp: \.timestamp,
                    coordinate: \.coordinate
                ) != nil
                    ? RouteDisplaySamples.capped(input.samples, limit: TimelineDayPresentationLimits.maxTrackedSamplesPerMove,
                                                 source: \.source, timestamp: \.timestamp)
                    : input.samples
                let orderedSamples = RouteDisplaySamples
                    .preferred(samples, source: \.source, timestamp: \.timestamp)
                    .sorted { $0.timestamp < $1.timestamp }
                    .map(\.coordinate)
                if input.usesHealthWorkoutRoute, orderedSamples.count > 1 {
                    coordinates = orderedSamples
                } else {
                    let start = input.startPlace?.coordinate ?? anchors.first?.coordinate
                    let end = input.endPlace?.coordinate ?? anchors.last?.coordinate
                    coordinates = (start.map { [$0] } ?? []) + orderedSamples + (end.map { [$0] } ?? [])
                }
            }
            prepared.append(TimelinePreparedRouteGeometry(
                moveID: input.moveID,
                rawCoordinates: RouteCoordinateOps.dedupeSequentialCoordinates(
                    coordinates,
                    minimumDistanceMeters: input.usesHealthWorkoutRoute ? 0 : 6
                ).map(RouteCoordinateStoragePoint.init)
            ))
        }
        return prepared
    }
}

struct TimelineDaySnapshot: Sendable {
    let places: [TimelinePlaceSnapshot]
    var moves: [TimelineMoveSnapshot]
    let samples: [TimelineSampleSnapshot]
    let sourcesByMoveID: [UUID: UInt8]
    let importedMoveIDs: Set<UUID>
    let carriedOverPlace: TimelinePlaceSnapshot?
    let totalMoveCount: Int
    let totalSampleCount: Int
    let hasImportedRouteData: Bool
    var routeGeometryInputs: [TimelineMoveRouteGeometryInput]
    let countsAreExact: Bool
    /// The absolute interval this calendar date covered.
    var window: DateInterval? = nil
    var travel: TimelineDayTravel? = nil

    nonisolated func preparingRouteGeometry() throws -> TimelineDaySnapshot {
        let prepared = try TimelineRouteGeometryPreparer.prepare(routeGeometryInputs)
        var copy = self
        let indexes = Dictionary(uniqueKeysWithValues: copy.moves.indices.map { (copy.moves[$0].id, $0) })
        for (input, route) in zip(routeGeometryInputs, prepared) {
            try Task.checkCancellation()
            guard let index = indexes[input.moveID] else { continue }
            let manual = RouteCoordinateStorage.decode(input.manualRouteData)
            if manual.count > 1 {
                copy.moves[index].manualRouteCoordinates = manual.map(RouteCoordinateStoragePoint.init)
            }
            guard copy.moves[index].isMotionOnlyRoundTrip != true else { continue }
            let move = copy.moves[index]
            let signature = MoveRouteGeometry.cacheSignature(
                moveID: move.id, transportMode: move.transportMode, startDate: move.timelineStartDate,
                endDate: move.endDate, fallback: route.rawCoordinates.map(\.coordinate),
                hasTrackGaps: move.trackGapDistance != nil
            )
            copy.moves[index].routeCacheSignature = signature
            copy.moves[index].rawRouteCoordinates = route.rawCoordinates
            guard RoadRouteMatchingPolicy.shouldMatch(move.transportMode) else { continue }
            let synced = input.syncedRouteSignature == signature ? RouteCoordinateStorage.decode(input.syncedRouteData) : []
            let cached = synced.isEmpty ? MoveRouteCacheStore.shared.load(moveID: move.id, signature: signature) ?? [] : synced
            copy.moves[index].cachedRouteCoordinates = cached.isEmpty ? nil : cached.map(RouteCoordinateStoragePoint.init)
        }
        return copy
    }

}

enum TimelineRouteMatchRequestBuilder {
    static func requests(from moves: [TimelineMoveSnapshot]) -> [InferredMoveRouteMatchRequest] {
        moves.compactMap { move in
            guard RoadRouteMatchingPolicy.shouldMatch(move.transportMode),
                  move.manualRouteCoordinates == nil,
                  move.cachedRouteCoordinates == nil,
                  !move.usesImportedRoute,
                  !move.usesRouteTracking || move.trackGapDistance != nil,
                  move.rawRouteCoordinates.count > 1
            else {
                return nil
            }

            return InferredMoveRouteMatchRequest(
                moveID: move.id,
                cacheSignature: move.routeCacheSignature,
                transportMode: move.transportMode,
                fallback: move.rawRouteCoordinates,
                trackGapDistance: move.trackGapDistance
            )
        }
    }
}

@ModelActor
actor TimelineDayPresentationWorker {
    func snapshot(
        dayStart recordedDayStart: Date,
        dayKey: String? = nil,
        loadAll: Bool = false,
        includeExactCounts: Bool = true,
        includeRouteGeometry: Bool = true,
        retainGeometryInputs: Bool = false
    ) throws -> TimelineDaySnapshot {
        try Task.checkCancellation()
        // Without any known zone this is the recorded local day, as before.
        let key = dayKey ?? DayTimeline.makeDayKey(for: recordedDayStart.addingTimeInterval(12 * 60 * 60))
        let fixes = try zoneFixes(around: recordedDayStart)
        let projected = TimelineDayProjection.window(dayKey: key, fixes: fixes.map(\.fix))
        // A fixed display zone moves the day's boundaries. The travel line
        // below still describes the traveler's own day.
        let shown = TimelineDisplayZone.window(dayKey: key) ?? projected
        let dayStart = shown?.start ?? recordedDayStart
        let dayEnd = shown?.end
            ?? Calendar.current.date(byAdding: .day, value: 1, to: recordedDayStart)
            ?? recordedDayStart.addingTimeInterval(24 * 60 * 60)
        let movePredicate = #Predicate<MoveSegment> { $0.startDate < dayEnd && $0.endDate >= dayStart }
        let placePredicate = #Predicate<VisitPlace> { $0.arrivalDate >= dayStart && $0.arrivalDate < dayEnd }
        let samplePredicate = #Predicate<LocationSample> { $0.timestamp >= dayStart && $0.timestamp < dayEnd }
        let importedSource = LocationSampleSource.fileRouteImport.rawValue
        let importedPredicate = #Predicate<LocationSample> {
            $0.timestamp >= dayStart && $0.timestamp < dayEnd && $0.sourceRawValue == importedSource
        }

        var moveDescriptor = FetchDescriptor<MoveSegment>(
            predicate: movePredicate,
            sortBy: [SortDescriptor(\.endDate, order: .reverse)]
        )
        var placeDescriptor = FetchDescriptor<VisitPlace>(
            predicate: placePredicate,
            sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
        )
        var sampleDescriptor = FetchDescriptor<LocationSample>(
            predicate: samplePredicate,
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
        )
        if !loadAll {
            moveDescriptor.fetchLimit = TimelineDayPresentationLimits.maxLoadedMoves + 1
            placeDescriptor.fetchLimit = TimelineDayPresentationLimits.maxLoadedPlaces + 1
            sampleDescriptor.fetchLimit = TimelineDayPresentationLimits.maxLoadedSamples + 1
        }

        let fetchedMoves = try modelContext.fetch(moveDescriptor)
        let fetchedPlaces = try modelContext.fetch(placeDescriptor)
        let fetchedSamples = try modelContext.fetch(sampleDescriptor)
        try Task.checkCancellation()
        let moves = loadAll ? fetchedMoves : Array(fetchedMoves.prefix(TimelineDayPresentationLimits.maxLoadedMoves))
        let places = loadAll ? fetchedPlaces : Array(fetchedPlaces.prefix(TimelineDayPresentationLimits.maxLoadedPlaces))
        let samples = loadAll ? fetchedSamples : Array(fetchedSamples.prefix(TimelineDayPresentationLimits.maxLoadedSamples))
        // Keep exact summary counts without materializing records beyond the interactive cap.
        let totalMoveCount: Int
        let totalSampleCount: Int
        if includeExactCounts {
            totalMoveCount = try modelContext.fetchCount(FetchDescriptor(predicate: movePredicate))
            totalSampleCount = try modelContext.fetchCount(FetchDescriptor(predicate: samplePredicate))
        } else {
            totalMoveCount = loadAll ? fetchedMoves.count : min(fetchedMoves.count, TimelineDayPresentationLimits.maxLoadedMoves)
            totalSampleCount = loadAll ? fetchedSamples.count : min(fetchedSamples.count, TimelineDayPresentationLimits.maxLoadedSamples)
        }
        var importedDescriptor = FetchDescriptor<LocationSample>(predicate: importedPredicate)
        importedDescriptor.fetchLimit = 1
        let hasImportedSamples = try !modelContext.fetch(importedDescriptor).isEmpty

        let resolution = MultiDeviceTimelineResolver.resolve(samples: samples)
        let visibleSamples = samples.filter { resolution.includes($0.deviceIdentifier) }
        let visibleMoves = moves.filter { resolution.includes($0.deviceIdentifier) }
        let visiblePlaces = places.filter { resolution.includes($0.deviceIdentifier) }

        var placeModelsByID = Dictionary(uniqueKeysWithValues: visiblePlaces.map { ($0.id, $0) })
        for move in visibleMoves {
            if let place = move.startPlace { placeModelsByID[place.id] = place }
            if let place = move.endPlace { placeModelsByID[place.id] = place }
        }
        let regularPlaceDefinitions = try modelContext.fetch(FetchDescriptor<KnownLocation>()).map(RegularPlaceDefinitionDTO.init)
        let placeSnapshots = placeModelsByID.mapValues { TimelinePlaceSnapshot($0, definitions: regularPlaceDefinitions) }

        let flightIDs = Set(visibleMoves.lazy.filter { $0.transportMode == .plane }.map(\.id))
        var flightSamples: [UUID: [LocationSample]] = [:]
        var snapshotsByMove: [UUID: [TimelineSampleSnapshot]] = [:]
        var sourceFlags: [UUID: UInt8] = [:]
        let sampleSnapshots = visibleSamples.map { sample in
            let value = TimelineSampleSnapshot(sample)
            if let moveID = value.moveID {
                let source = value.source
                if flightIDs.contains(moveID) { flightSamples[moveID, default: []].append(sample) }
                if source.isRouteTrack { sourceFlags[moveID, default: 0] |= 1 << 1 }
                if source == .healthWorkoutRoute { sourceFlags[moveID, default: 0] |= 1 << 2 }
                if source == .fileRouteImport { sourceFlags[moveID, default: 0] |= 1 << 0 }
                snapshotsByMove[moveID, default: []].append(value)
            }
            return value
        }
        snapshotsByMove = snapshotsByMove.mapValues(Self.routeSamples)
        let moveSnapshots = visibleMoves.map { move in
            let routeSamples = snapshotsByMove[move.id] ?? []
            let isHealth = sourceFlags[move.id, default: 0] & (1 << 2) != 0
            let isImported = sourceFlags[move.id, default: 0] & (1 << 0) != 0
            if move.importedRouteData != nil { sourceFlags[move.id, default: 0] |= 1 << 0 }
            return TimelineMoveSnapshot(
                move,
                startPlace: move.startPlace.flatMap { placeSnapshots[$0.id] },
                endPlace: move.endPlace.flatMap { placeSnapshots[$0.id] },
                samples: routeSamples,
                flightSamples: flightSamples[move.id] ?? [],
                usesImportedRoute: isImported,
                usesHealthWorkoutRoute: isHealth,
                usesRouteTracking: sourceFlags[move.id, default: 0] & (1 << 1) != 0,
                regularPlaceDefinitions: regularPlaceDefinitions
            )
        }
        let geometryInputs: [TimelineMoveRouteGeometryInput] = includeRouteGeometry || retainGeometryInputs ? visibleMoves.map { move in
            let routeSamples = snapshotsByMove[move.id] ?? []
            return TimelineMoveRouteGeometryInput(
                moveID: move.id,
                transportMode: move.transportMode,
                importedRouteData: move.importedRouteData,
                reconstructionAnchorsData: move.dedupeKey.hasPrefix("journey-v2|") || move.isMotionOnlyRoundTrip
                    ? move.reconstructionAnchorsData : nil,
                manualRouteData: move.manualRouteCoordinatesData,
                syncedRouteData: move.routeCacheCoordinatesData,
                syncedRouteSignature: move.routeCacheSignature,
                startPlace: move.startPlace.flatMap { placeSnapshots[$0.id] },
                endPlace: move.endPlace.flatMap { placeSnapshots[$0.id] },
                samples: routeSamples,
                usesHealthWorkoutRoute: sourceFlags[move.id, default: 0] & (1 << 2) != 0
            )
        } : []
        let carriedOverPlace: TimelinePlaceSnapshot?
        if visibleMoves.isEmpty, visiblePlaces.isEmpty, totalSampleCount == 0 {
            var carriedDescriptor = FetchDescriptor<VisitPlace>(
                predicate: #Predicate { $0.arrivalDate < dayStart },
                sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
            )
            carriedDescriptor.fetchLimit = 1
            carriedOverPlace = try modelContext.fetch(carriedDescriptor).first.map(TimelinePlaceSnapshot.init)
        } else {
            carriedOverPlace = nil
        }

        let importedMoveIDs = Set(moveSnapshots.filter(\.usesImportedRoute).map(\.id))
        let snapshot = TimelineDaySnapshot(
            places: Array(placeSnapshots.values),
            moves: moveSnapshots,
            samples: sampleSnapshots,
            sourcesByMoveID: sourceFlags,
            importedMoveIDs: importedMoveIDs,
            carriedOverPlace: carriedOverPlace,
            totalMoveCount: totalMoveCount,
            totalSampleCount: totalSampleCount,
            hasImportedRouteData: hasImportedSamples || importedMoveIDs.isEmpty == false,
            routeGeometryInputs: geometryInputs,
            countsAreExact: includeExactCounts || loadAll,
            window: DateInterval(start: dayStart, end: max(dayEnd, dayStart)),
            travel: projected.flatMap { Self.travel(window: $0, fixes: fixes, moves: moveSnapshots) }
        )
        return includeRouteGeometry ? try snapshot.preparingRouteGeometry() : snapshot
    }

    private struct PlacedZoneFix {
        let fix: TimelineZoneFix
        let latitude: Double
        let longitude: Double
    }

    private func zoneFixes(around dayStart: Date) throws -> [PlacedZoneFix] {
        let lower = dayStart.addingTimeInterval(-3 * 24 * 60 * 60)
        let upper = dayStart.addingTimeInterval(4 * 24 * 60 * 60)
        var nearby = FetchDescriptor<VisitPlace>(
            predicate: #Predicate {
                $0.timeZoneIdentifier != nil && $0.arrivalDate >= lower && $0.arrivalDate < upper
            },
            sortBy: [SortDescriptor(\.arrivalDate)]
        )
        nearby.fetchLimit = 500
        nearby.propertiesToFetch = [\.arrivalDate, \.timeZoneIdentifier, \.latitude, \.longitude]
        var earlier = FetchDescriptor<VisitPlace>(
            predicate: #Predicate { $0.timeZoneIdentifier != nil && $0.arrivalDate < lower },
            sortBy: [SortDescriptor(\.arrivalDate, order: .reverse)]
        )
        earlier.fetchLimit = 1
        return try (modelContext.fetch(earlier) + modelContext.fetch(nearby)).compactMap { place in
            TimelineTimeZones.zone(place.timeZoneIdentifier).map {
                PlacedZoneFix(fix: TimelineZoneFix(since: place.arrivalDate, zone: $0),
                              latitude: place.latitude, longitude: place.longitude)
            }
        }
    }

    private static func travel(
        window: DateInterval,
        fixes: [PlacedZoneFix],
        moves: [TimelineMoveSnapshot]
    ) -> TimelineDayTravel? {
        let skipped = moves.flatMap { move -> [String] in
            guard let from = TimelineTimeZones.zone(move.startPlace?.timeZoneIdentifier),
                  let to = TimelineTimeZones.zone(move.endPlace?.timeZoneIdentifier) else { return [] }
            return TimelineDayProjection.skippedDayKeys(departure: move.timelineStartDate, from: from,
                                                        arrival: move.endDate, to: to)
        }
        // The zone in effect at the first and last instant of the date.
        guard let start = fixes.last(where: { $0.fix.since <= window.start }) ?? fixes.first,
              let end = fixes.last(where: { $0.fix.since < window.end }) ?? fixes.first else { return nil }
        let change = end.fix.zone.secondsFromGMT(for: window.end) - start.fix.zone.secondsFromGMT(for: window.start)
        let changedZone = start.fix.zone.identifier != end.fix.zone.identifier && change != 0
        guard changedZone || !skipped.isEmpty else { return nil }
        return TimelineDayTravel(
            duration: window.duration,
            offsetChange: TimeInterval(change),
            startZoneIdentifier: start.fix.zone.identifier,
            endZoneIdentifier: end.fix.zone.identifier,
            startLatitude: start.latitude, startLongitude: start.longitude,
            endLatitude: end.latitude, endLongitude: end.longitude,
            skippedDayKeys: Array(Set(skipped)).sorted()
        )
    }

    private static func routeSamples(_ samples: [TimelineSampleSnapshot]) -> [TimelineSampleSnapshot] {
        guard samples.count > TimelineDayPresentationLimits.maxRouteSamplesPerMove else { return samples }
        return RouteDisplaySamples.capped(
            samples,
            limit: samples.contains { $0.source.isRouteTrack } ? TimelineDayPresentationLimits.maxTrackedSamplesPerMove
                : TimelineDayPresentationLimits.maxRouteSamplesPerMove,
            source: \.source, timestamp: \.timestamp
        )
    }
}
