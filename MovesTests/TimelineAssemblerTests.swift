import XCTest
import os
import CoreLocation
import MapKit
import SwiftData
@testable import Moves

@MainActor
final class TimelineMutationNotifierTests: XCTestCase {
    func testPlaceLabelChangePublishesAffectedDayAfterSave() throws {
        let (container, context, day, place) = try makeFixture()
        _ = container
        let dayKey = day.dayKey
        let notification = expectation(forNotification: .movesMoveDataDidChange, object: nil) { notification in
            XCTAssertEqual(notification.userInfo?["dayKey"] as? String, dayKey)
            return true
        }
        place.userLabel = "New name"
        try context.save()

        TimelineMutationNotifier.didChange(dayKey: day.dayKey, objectID: place.id)
        wait(for: [notification], timeout: 1)
        XCTAssertEqual(place.userLabel, "New name")
    }

    func testManualRouteChangePublishesAffectedDayAfterSave() throws {
        let (container, context, day, _, move) = try makeFixtureWithMove()
        _ = container
        let dayKey = day.dayKey
        let notification = expectation(forNotification: .movesMoveDataDidChange, object: nil) { notification in
            XCTAssertEqual(notification.userInfo?["dayKey"] as? String, dayKey)
            return true
        }
        let coordinates = [
            CLLocationCoordinate2D(latitude: 52.5, longitude: 13.4),
            CLLocationCoordinate2D(latitude: 52.6, longitude: 13.5),
        ]
        move.storeManualRouteCoordinates(coordinates)
        try context.save()

        TimelineMutationNotifier.didChange(dayKey: day.dayKey, objectID: move.id)
        wait(for: [notification], timeout: 1)
        XCTAssertEqual(move.manualRouteCoordinates?.count, 2)
    }

    private func makeFixture() throws -> (ModelContainer, ModelContext, DayTimeline, VisitPlace) {
        let (container, day) = try makeContainer()
        let place = VisitPlace(
            arrivalDate: day.dayStart,
            departureDate: nil,
            latitude: 52.5,
            longitude: 13.4,
            horizontalAccuracy: 10
        )
        place.dayTimeline = day
        container.mainContext.insert(day)
        container.mainContext.insert(place)
        try container.mainContext.save()
        return (container, container.mainContext, day, place)
    }

    private func makeFixtureWithMove() throws -> (ModelContainer, ModelContext, DayTimeline, VisitPlace, MoveSegment) {
        let (container, day) = try makeContainer()
        let place = VisitPlace(
            arrivalDate: day.dayStart,
            departureDate: day.dayStart.addingTimeInterval(600),
            latitude: 52.5,
            longitude: 13.4,
            horizontalAccuracy: 10
        )
        let move = MoveSegment(
            dedupeKey: "timeline-mutation-test",
            startDate: day.dayStart.addingTimeInterval(600),
            endDate: day.dayStart.addingTimeInterval(1_200),
            transportMode: .walking,
            distanceMeters: 1_000,
            stepCount: nil
        )
        place.dayTimeline = day
        move.dayTimeline = day
        container.mainContext.insert(day)
        container.mainContext.insert(place)
        container.mainContext.insert(move)
        try container.mainContext.save()
        return (container, container.mainContext, day, place, move)
    }

    private func makeContainer() throws -> (ModelContainer, DayTimeline) {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_790_000_000))
        return (container, day)
    }
}

final class MockVisit: CLVisit {
    private let mockedCoordinate: CLLocationCoordinate2D
    private let mockedHorizontalAccuracy: CLLocationAccuracy
    private let mockedArrivalDate: Date
    private let mockedDepartureDate: Date

    init(
        coordinate: CLLocationCoordinate2D,
        horizontalAccuracy: CLLocationAccuracy,
        arrivalDate: Date,
        departureDate: Date
    ) {
        self.mockedCoordinate = coordinate
        self.mockedHorizontalAccuracy = horizontalAccuracy
        self.mockedArrivalDate = arrivalDate
        self.mockedDepartureDate = departureDate
        super.init()
    }

    override var coordinate: CLLocationCoordinate2D { mockedCoordinate }
    override var horizontalAccuracy: CLLocationAccuracy { mockedHorizontalAccuracy }
    override var arrivalDate: Date { mockedArrivalDate }
    override var departureDate: Date { mockedDepartureDate }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class MovesTimelinePeriodTests: XCTestCase {
    func testTodayUsesCalendarDayBoundaries() throws {
        let calendar = testCalendar
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 9,
            day: 10,
            hour: 14,
            minute: 30
        )))
        let interval = try XCTUnwrap(
            MovesTimelinePeriod.today.dateInterval(containing: now, calendar: calendar)
        )

        XCTAssertEqual(calendar.component(.day, from: interval.start), 10)
        XCTAssertEqual(calendar.component(.hour, from: interval.start), 0)
        XCTAssertEqual(calendar.component(.day, from: interval.end), 11)
    }

    func testLastSevenDaysIncludesTodayAndSixPreviousDays() throws {
        let calendar = testCalendar
        let now = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 9,
            day: 10,
            hour: 14
        )))
        let interval = try XCTUnwrap(
            MovesTimelinePeriod.lastSevenDays.dateInterval(containing: now, calendar: calendar)
        )

        XCTAssertEqual(calendar.dateComponents([.day], from: interval.start, to: interval.end).day, 7)
        XCTAssertTrue(interval.contains(now))
    }

    func testAllTimeHasNoDateLimit() {
        XCTAssertNil(MovesTimelinePeriod.allTime.dateInterval())
    }

    private var testCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
}

final class DayTransportSummaryTests: XCTestCase {
    func testChangingTrainToCarMovesTotalsIntoTheCarBucket() {
        let start = Date(timeIntervalSince1970: 1_790_280_000)
        let move = MoveSegment(
            dedupeKey: "transport-summary-test",
            startDate: start,
            endDate: start.addingTimeInterval(3 * 60 * 60 + 30 * 60),
            transportMode: .train,
            distanceMeters: 292_000,
            stepCount: nil
        )

        move.transportMode = .automotive
        let values = DayTransportSummaryCalculator.aggregate([move])

        XCTAssertNil(values[.train])
        XCTAssertEqual(values[.automotive]?.duration, 3.5 * 60 * 60)
        XCTAssertEqual(values[.automotive]?.distanceMeters, 292_000)
    }
}

final class TimelineRowPresentationTests: XCTestCase {
    func testMaterializedPresentationMatchesTimelineEntryValuesAcrossEntryKinds() throws {
        let start = Date(timeIntervalSince1970: 1_790_280_000)
        let startPlace = VisitPlace(
            arrivalDate: start,
            departureDate: start.addingTimeInterval(10 * 60),
            latitude: 53.46,
            longitude: 9.70,
            horizontalAccuracy: 10,
            userLabel: "Home"
        )
        let endPlace = VisitPlace(
            arrivalDate: start.addingTimeInterval(30 * 60),
            departureDate: start.addingTimeInterval(45 * 60),
            latitude: 53.47,
            longitude: 9.69,
            horizontalAccuracy: 10,
            userLabel: "Office"
        )

        let normalMove = MoveSegment(
            dedupeKey: "normal",
            startDate: start.addingTimeInterval(10 * 60),
            endDate: start.addingTimeInterval(30 * 60),
            transportMode: .walking,
            distanceMeters: 1_500,
            stepCount: 2_000
        )
        normalMove.startPlace = startPlace
        normalMove.endPlace = endPlace

        let routeMove = MoveSegment(
            dedupeKey: "route",
            startDate: start.addingTimeInterval(50 * 60),
            endDate: start.addingTimeInterval(80 * 60),
            transportMode: .automotive,
            distanceMeters: 12_000,
            stepCount: nil
        )
        routeMove.startPlace = endPlace
        routeMove.endPlace = startPlace

        let routeSample = LocationSample(
            location: CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 53.465, longitude: 9.695),
                altitude: 0,
                horizontalAccuracy: 10,
                verticalAccuracy: -1,
                course: -1,
                speed: 8,
                timestamp: start.addingTimeInterval(60 * 60)
            ),
            source: .routeTracking,
            dedupeKey: "route-sample"
        )
        routeSample.moveSegment = routeMove
        routeMove.samples = [routeSample]

        let healthMove = MoveSegment(
            dedupeKey: "health",
            startDate: start.addingTimeInterval(90 * 60),
            endDate: start.addingTimeInterval(120 * 60),
            transportMode: .cycling,
            distanceMeters: 8_000,
            stepCount: nil
        )
        let healthSample = LocationSample(
            location: CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 53.466, longitude: 9.696),
                altitude: 0,
                horizontalAccuracy: 10,
                verticalAccuracy: -1,
                course: -1,
                speed: 5,
                timestamp: start.addingTimeInterval(100 * 60)
            ),
            source: .healthWorkoutRoute,
            dedupeKey: "health-sample"
        )
        healthSample.moveSegment = healthMove
        healthMove.samples = [healthSample]

        let importedMove = MoveSegment(
            dedupeKey: "imported",
            startDate: start.addingTimeInterval(130 * 60),
            endDate: start.addingTimeInterval(160 * 60),
            transportMode: .train,
            distanceMeters: 20_000,
            stepCount: nil
        )
        let importedSample = LocationSample(
            location: CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 53.467, longitude: 9.697),
                altitude: 0,
                horizontalAccuracy: 10,
                verticalAccuracy: -1,
                course: -1,
                speed: 20,
                timestamp: start.addingTimeInterval(140 * 60)
            ),
            source: .fileRouteImport,
            dedupeKey: "imported-sample"
        )
        importedSample.moveSegment = importedMove
        importedMove.samples = [importedSample]

        func moveSnapshot(
            _ move: MoveSegment,
            samples: [LocationSample] = [],
            imported: Bool = false,
            health: Bool = false,
            tracked: Bool = false
        ) -> TimelineMoveSnapshot {
            TimelineMoveSnapshot(
                move,
                startPlace: move.startPlace.map(TimelinePlaceSnapshot.init),
                endPlace: move.endPlace.map(TimelinePlaceSnapshot.init),
                samples: samples.map(TimelineSampleSnapshot.init),
                usesImportedRoute: imported,
                usesHealthWorkoutRoute: health,
                usesRouteTracking: tracked
            )
        }

        let startPlaceSnapshot = TimelinePlaceSnapshot(startPlace)
        let entries: [(TimelineEntry, TimelineMoveSourceFlags, TimelineTintKind)] = [
            (.move(moveSnapshot(normalMove)), [], .move(.walking)),
            (.move(moveSnapshot(routeMove, samples: [routeSample], tracked: true)), [.routeTracking], .move(.automotive)),
            (.move(moveSnapshot(healthMove, samples: [healthSample], health: true, tracked: true)), [.routeTracking, .healthWorkout], .move(.cycling)),
            (.move(moveSnapshot(importedMove, samples: [importedSample], imported: true)), [.imported, .routeTracking], .move(.train)),
            (.place(startPlaceSnapshot), [], .place),
            (.start(place: startPlaceSnapshot, timestamp: start.addingTimeInterval(-1)), [], .start)
        ]

        for (entry, sources, tintKind) in entries {
            let expected = TimelineRowPresentation(entry: entry, moveSources: sources)
            let legacy = TimelineEntryPresentationValues(entry: entry)
            XCTAssertEqual(expected.clockText, legacy.clockText)
            XCTAssertEqual(expected.titleText, legacy.titleText)
            XCTAssertEqual(expected.subtitleText, legacy.subtitleText)
            XCTAssertEqual(expected.tertiaryText, legacy.tertiaryText)
            XCTAssertEqual(expected.iconName, legacy.iconName)
            XCTAssertEqual(expected.iconTintKind, tintKind)
            XCTAssertEqual(expected.showsHealthSourceBadge, legacy.showsHealthSourceBadge)
        }

        let provisionalSample = LocationSample(
            location: CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 53.468, longitude: 9.698),
                altitude: 0,
                horizontalAccuracy: 10,
                verticalAccuracy: -1,
                course: -1,
                speed: 0,
                timestamp: start.addingTimeInterval(170 * 60)
            ),
            source: .significantChange,
            dedupeKey: "provisional"
        )
        let sampleEntry = TimelineEntry.sample(
            location: TimelineSampleSnapshot(provisionalSample),
            sampleCount: 3,
            resolvedName: "Current place"
        )
        let samplePresentation = TimelineRowPresentation(entry: sampleEntry)
        XCTAssertEqual(samplePresentation.titleText, "Current place")
        XCTAssertEqual(samplePresentation.subtitleText, TimelineEntryPresentationValues(entry: sampleEntry).subtitleText)
        XCTAssertEqual(samplePresentation.tertiaryText, "3 location samples captured")
    }

    func testMoveColorAlwaysFollowsTransportMode() {
        let start = Date(timeIntervalSince1970: 1_790_280_000)
        let sourceCases: [TimelineMoveSourceFlags] = [[], [.routeTracking], [.healthWorkout], [.routeTracking, .healthWorkout]]
        for mode in TransportMode.allCases {
            let move = MoveSegment(
                dedupeKey: mode.rawValue,
                startDate: start,
                endDate: start.addingTimeInterval(600),
                transportMode: mode,
                distanceMeters: 700,
                stepCount: nil
            )
            for sources in sourceCases {
                let tracked = sources.contains(.routeTracking)
                let health = sources.contains(.healthWorkout)
                let entry = TimelineEntry.move(TimelineMoveSnapshot(
                    move, startPlace: nil, endPlace: nil, samples: [],
                    usesImportedRoute: false, usesHealthWorkoutRoute: health, usesRouteTracking: tracked
                ))
                let route = RenderedRoute(
                    id: mode.rawValue, coordinates: [], usesHighAccuracyRouteTracking: tracked,
                    usesHealthWorkoutRoute: health, transportMode: mode
                )
                let expected = MovesPalette.transport(mode)
                XCTAssertEqual(
                    TimelineRowPresentation(entry: entry, moveSources: sources).iconTint, expected, mode.rawValue
                )
                XCTAssertEqual(route.tint, expected, mode.rawValue)
            }
        }
    }

    func testRawFixTimelineRowShowsSourceAccuracyCoordinatesAndMapSelection() {
        let date = Date(timeIntervalSince1970: 1_790_280_000)
        let sample = LocationSample(
            location: CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: 53.465, longitude: 9.695),
                altitude: 0,
                horizontalAccuracy: 2,
                verticalAccuracy: -1,
                course: -1,
                speed: -1,
                timestamp: date
            ),
            source: .routeTracking,
            dedupeKey: "os-fix-example"
        )

        let entry = TimelineEntry.rawFix(TimelineSampleSnapshot(sample))
        let row = TimelineRowPresentation(entry: entry)

        XCTAssertEqual(row.titleText, "OS location fix")
        XCTAssertTrue(row.subtitleText.contains(sample.source.displayName))
        XCTAssertTrue(row.subtitleText.contains("±2 m"))
        XCTAssertEqual(row.tertiaryText, "53.46500, 9.69500")
        XCTAssertEqual(row.iconTintKind, .routeTracking)
        XCTAssertEqual(entry.startDate, date)
        XCTAssertEqual(entry.mapSelection, .sample("os-fix-example"))
    }
}

final class TimelineScrollOverlayPresentationTests: XCTestCase {
    func testScrollOpacityIsClampedAndFadesAcrossMapThreshold() {
        XCTAssertEqual(TimelineScrollOverlayPresentation.buttonOpacity(for: -20), 1)
        XCTAssertEqual(TimelineScrollOverlayPresentation.buttonOpacity(for: 0), 1)
        XCTAssertEqual(TimelineScrollOverlayPresentation.buttonOpacity(for: 14), 0.5, accuracy: 0.001)
        XCTAssertEqual(TimelineScrollOverlayPresentation.buttonOpacity(for: 28), 0)
        XCTAssertEqual(TimelineScrollOverlayPresentation.buttonOpacity(for: 100), 0)
    }

    func testMapRawFixPresentationUsesAStableVisibleLimit() {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let samples = (0..<(TimelinePresentationLimits.maxTimelineRawFixes + 100)).map { index in
            TimelineSampleSnapshot(LocationSample(
                location: CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: 41 + Double(index) / 100_000, longitude: -85),
                    altitude: 0,
                    horizontalAccuracy: 5,
                    verticalAccuracy: -1,
                    course: -1,
                    speed: 0,
                    timestamp: start.addingTimeInterval(Double(index))
                ),
                source: .routeTracking,
                dedupeKey: "fix-\(index)"
            ))
        }

        let fixes = TimelineMapRawFixPresentation.fixes(from: samples)

        XCTAssertEqual(fixes.count, TimelinePresentationLimits.maxTimelineRawFixes)
        XCTAssertEqual(fixes.first?.dedupeKey, "fix-100")
        XCTAssertEqual(fixes.last?.dedupeKey, "fix-\(TimelinePresentationLimits.maxTimelineRawFixes + 99)")
    }
}

private struct TimelineEntryPresentationValues {
    let clockText: String
    let titleText: String
    let subtitleText: String
    let tertiaryText: String?
    let iconName: String
    let showsHealthSourceBadge: Bool

    init(entry: TimelineEntry) {
        clockText = entry.clockText
        titleText = entry.titleText
        subtitleText = entry.subtitleText
        tertiaryText = entry.tertiaryText
        iconName = entry.iconName
        showsHealthSourceBadge = entry.showsHealthSourceBadge
    }
}

@MainActor
final class TimelineAssemblerTests: XCTestCase {
    func testAppStartupCreatesCurrentDaySynchronouslyAndOnlyOnce() throws {
        let container = try makeInMemoryContainer()
        let todayKey = DayTimeline.makeDayKey(for: Calendar.current.startOfDay(for: .now))
        let descriptor = FetchDescriptor<DayTimeline>(
            predicate: #Predicate { day in
                day.dayKey == todayKey
            }
        )

        XCTAssertEqual(try ModelContext(container).fetchCount(descriptor), 0)

        try MovesApp.ensureCurrentDayExists(in: container)
        try MovesApp.ensureCurrentDayExists(in: container)

        XCTAssertEqual(try ModelContext(container).fetchCount(descriptor), 1)
    }

    func testVisitGapFillingDefaultsToEnabledButRespectsAnExplicitOptOut() throws {
        let suiteName = "TimelineAssemblerTests.VisitGapFilling.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(VisitGapFillingSettings.isEnabled(userDefaults: defaults))

        defaults.set(false, forKey: VisitGapFillingSettings.isEnabledKey)
        XCTAssertFalse(VisitGapFillingSettings.isEnabled(userDefaults: defaults))
    }

    func testMainLowEnergyTrackingPipelineIsEnabledAndPersistsSamplesAndMoves() async throws {
        let suiteName = "TimelineAssemblerTests.LowEnergyTracking.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let container = try makeInMemoryContainer()
        let activatingManager = MovesLocationCaptureManager(
            modelContainer: container,
            userDefaults: defaults
        )
        activatingManager.setBackgroundLocationListeningEnabled(true)

        // Recreate the service to prove the production opt-in survives an app relaunch.
        let captureManager = MovesLocationCaptureManager(
            modelContainer: container,
            userDefaults: defaults
        )
        let locationManager = CLLocationManager()
        let start = Date(timeIntervalSince1970: 1_790_280_000)
        let firstDeparture = start.addingTimeInterval(10 * 60)
        let secondArrival = start.addingTimeInterval(20 * 60)

        XCTAssertTrue(captureManager.isBackgroundLocationListeningEnabled)
        XCTAssertTrue(captureManager.isTrackingRoleDecided)
        XCTAssertTrue(captureManager.isUsingLowEnergyLocationConfiguration)
        XCTAssertTrue(VisitGapFillingSettings.isEnabled(userDefaults: defaults))

        captureManager.locationManager(locationManager, didVisit: MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.4685, longitude: 9.7020),
            horizontalAccuracy: 20,
            arrivalDate: start,
            departureDate: firstDeparture
        ))
        try await waitUntil("the first low-energy visit is saved") {
            try ModelContext(container).fetchCount(FetchDescriptor<VisitPlace>()) == 1
        }

        captureManager.locationManager(locationManager, didUpdateLocations: [
            makeLocation(
                latitude: 53.4705,
                longitude: 9.6980,
                speed: 9,
                timestamp: start.addingTimeInterval(15 * 60)
            )
        ])
        try await waitUntil("the significant-change sample is saved") {
            let samples = try ModelContext(container).fetch(FetchDescriptor<LocationSample>())
            return samples.contains { $0.source == .significantChange }
        }

        captureManager.locationManager(locationManager, didVisit: MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.4755, longitude: 9.6900),
            horizontalAccuracy: 20,
            arrivalDate: secondArrival,
            departureDate: .distantFuture
        ))
        try await waitUntil("the automatically recognized move is saved") {
            // The arrival fix is handled first, the visit that names the place right after it.
            try ModelContext(container).fetch(FetchDescriptor<MoveSegment>()).first?.endPlace != nil
        }

        let context = ModelContext(container)
        let samples = try context.fetch(FetchDescriptor<LocationSample>())
        let move = try XCTUnwrap(context.fetch(FetchDescriptor<MoveSegment>()).first)
        let startPlace = try XCTUnwrap(move.startPlace)
        let endPlace = try XCTUnwrap(move.endPlace)
        XCTAssertGreaterThanOrEqual(samples.count, 3)
        XCTAssertEqual(startPlace.latitude, 53.4685, accuracy: 0.000_001)
        XCTAssertEqual(startPlace.longitude, 9.7020, accuracy: 0.000_001)
        XCTAssertEqual(endPlace.latitude, 53.4755, accuracy: 0.000_001)
        XCTAssertEqual(endPlace.longitude, 9.6900, accuracy: 0.000_001)
        XCTAssertEqual(move.dayTimeline?.dayKey, DayTimeline.makeDayKey(for: firstDeparture))
    }

    func testMapRegionAndPolylineIgnoreMalformedCoordinates() {
        let coordinates = [
            CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            CLLocationCoordinate2D(latitude: .nan, longitude: 13.4060),
            CLLocationCoordinate2D(latitude: 52.5210, longitude: .infinity),
            CLLocationCoordinate2D(latitude: 52.5220, longitude: 13.4070)
        ]

        let region = MapRegionFactory.region(for: coordinates)
        let segments = RouteCoordinateOps.mapPolylineSegments(coordinates)

        XCTAssertEqual(region.center.latitude, 52.521, accuracy: 0.001)
        XCTAssertEqual(region.center.longitude, 13.406, accuracy: 0.001)
        XCTAssertTrue(region.span.latitudeDelta.isFinite)
        XCTAssertTrue(region.span.longitudeDelta.isFinite)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments.first?.count, 2)
    }

    func testImportedRoutePresentationUsesRecordedGeometryWithoutPersisting() async {
        let move = MoveSegment(
            dedupeKey: "imported-route",
            startDate: Date(timeIntervalSince1970: 1_700_000_000),
            endDate: Date(timeIntervalSince1970: 1_700_000_060),
            transportMode: .cycling,
            distanceMeters: 999,
            stepCount: nil
        )
        let first = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            altitude: 0,
            horizontalAccuracy: 5,
            verticalAccuracy: -1,
            timestamp: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let second = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 52.5210, longitude: 13.4060),
            altitude: 0,
            horizontalAccuracy: 5,
            verticalAccuracy: -1,
            timestamp: Date(timeIntervalSince1970: 1_700_000_060)
        )
        move.samples = [
            LocationSample(location: first, source: .fileRouteImport, dedupeKey: "1"),
            LocationSample(location: second, source: .fileRouteImport, dedupeKey: "2")
        ]

        let coordinates = await RoadRouteMatcher.matchedCoordinates(for: move, persistResult: false)

        XCTAssertEqual(coordinates.count, 2)
        XCTAssertEqual(coordinates.first?.latitude ?? .nan, first.coordinate.latitude, accuracy: 0.000_001)
        XCTAssertEqual(coordinates.last?.longitude ?? .nan, second.coordinate.longitude, accuracy: 0.000_001)
        XCTAssertEqual(move.distanceMeters, 999)
        XCTAssertNil(move.routeCacheSignature)
        XCTAssertNil(move.routeCacheCoordinatesData)
    }

    func testPreloadedRouteGeometryDoesNotRequireMoveSampleRelationship() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let move = MoveSegment(
            dedupeKey: "preloaded-route",
            startDate: start,
            endDate: start.addingTimeInterval(60),
            transportMode: .walking,
            distanceMeters: 100,
            stepCount: nil
        )
        let samples = [
            LocationSample(
                location: CLLocation(
                    latitude: 52.5200,
                    longitude: 13.4050
                ),
                source: .fileRouteImport,
                dedupeKey: "preloaded-1"
            ),
            LocationSample(
                location: CLLocation(
                    latitude: 52.5210,
                    longitude: 13.4060
                ),
                source: .fileRouteImport,
                dedupeKey: "preloaded-2"
            ),
        ]

        let coordinates = MoveRouteGeometry.rawCoordinates(
            for: move,
            samples: samples,
            usesHealthWorkoutRoute: false
        )

        XCTAssertTrue(move.samples.isEmpty)
        XCTAssertEqual(coordinates.count, 2)
        XCTAssertEqual(coordinates.first?.latitude ?? .nan, 52.5200, accuracy: 0.000_001)
        XCTAssertEqual(coordinates.last?.longitude ?? .nan, 13.4060, accuracy: 0.000_001)
    }

    func testTimelineMoveLimitUsesPrecomputedImportIndex() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let moves = (0..<20).map { index in
            MoveSegment(
                dedupeKey: "move-\(index)",
                startDate: start.addingTimeInterval(Double(index)),
                endDate: start.addingTimeInterval(Double(index + 1)),
                transportMode: .walking,
                distanceMeters: 1,
                stepCount: nil
            )
        }
        let importedIDs = Set(moves.prefix(15).map(\.id))

        let selection = TimelinePresentationLimits.selection(
            from: moves,
            maxImportedMoves: 5,
            maxTotalMoves: 20,
            importedMoveIDs: importedIDs
        )

        XCTAssertEqual(selection.moves.count, 10)
        XCTAssertEqual(selection.omittedCount, 10)
        XCTAssertEqual(
            Set(selection.moves.filter { importedIDs.contains($0.id) }.map(\.id)),
            Set(moves[10..<15].map(\.id))
        )
    }

    func testTrackSplitInterpolatesTimeBetweenSurroundingSamples() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let route = [
            CLLocationCoordinate2D(latitude: 53.0, longitude: 10.000),
            CLLocationCoordinate2D(latitude: 53.0, longitude: 10.010),
            CLLocationCoordinate2D(latitude: 53.0, longitude: 10.020),
        ]
        let references = [
            TrackSplitReferencePoint(
                coordinate: CLLocationCoordinate2D(latitude: 53.0, longitude: 10.005),
                timestamp: start.addingTimeInterval(5 * 60)
            ),
            TrackSplitReferencePoint(
                coordinate: CLLocationCoordinate2D(latitude: 53.0, longitude: 10.015),
                timestamp: start.addingTimeInterval(25 * 60)
            ),
        ]

        let plan = try XCTUnwrap(TrackSplitPlanner.makePlan(
            routeCoordinates: route,
            splitSegmentIndex: 1,
            segmentFraction: 0,
            referencePoints: references,
            startDate: start,
            endDate: start.addingTimeInterval(30 * 60)
        ))

        XCTAssertEqual(plan.timestamp.timeIntervalSince(start), 15 * 60, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(plan.leadingCoordinates.last).longitude, 10.010, accuracy: 0.000_001)
        XCTAssertEqual(try XCTUnwrap(plan.trailingCoordinates.first).longitude, 10.010, accuracy: 0.000_001)
    }

    func testTrackSplitFallsBackToMoveEndpointsWithoutSamples() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let route = [
            CLLocationCoordinate2D(latitude: 0, longitude: 0),
            CLLocationCoordinate2D(latitude: 0, longitude: 0.01),
        ]

        let plan = try XCTUnwrap(TrackSplitPlanner.makePlan(
            routeCoordinates: route,
            splitSegmentIndex: 0,
            segmentFraction: 0.25,
            referencePoints: [],
            startDate: start,
            endDate: start.addingTimeInterval(40 * 60)
        ))

        XCTAssertEqual(plan.timestamp.timeIntervalSince(start), 10 * 60, accuracy: 1)
    }

    func testDurationFormatterUsesLocalizedMinuteUnit() {
        let locale = Locale(identifier: "en_US")

        XCTAssertEqual(DurationFormatter.text(for: 0, locale: locale), "0 min")
        XCTAssertEqual(DurationFormatter.text(for: 12 * 60, locale: locale), "12 min")
        XCTAssertEqual(DurationFormatter.text(for: 61 * 60, locale: locale), "1 hr, 1 min")
    }

    func testDurationFormatterOnlyShowsSpeedForAtLeastOneDisplayedMinute() {
        XCTAssertFalse(DurationFormatter.showsNonzeroMinutes(for: 0))
        XCTAssertFalse(DurationFormatter.showsNonzeroMinutes(for: 59.9))
        XCTAssertTrue(DurationFormatter.showsNonzeroMinutes(for: 60))
    }

    func testDurationFormatterLocalizesWideAndExtendedUnits() {
        XCTAssertEqual(
            DurationFormatter.wideText(
                for: 30 * 60,
                locale: Locale(identifier: "de_DE")
            ),
            "30 Minuten"
        )
        XCTAssertEqual(
            DurationFormatter.extendedText(
                for: 25 * 60 * 60,
                locale: Locale(identifier: "en_US")
            ),
            "1 day, 1 hr"
        )
    }

    func testMeasurementFormatterUsesLocalePreferredUnits() {
        XCTAssertEqual(
            MovesMeasurementFormatter.distance(
                meters: 450,
                locale: Locale(identifier: "de_DE")
            ),
            "450 m"
        )
        XCTAssertEqual(
            MovesMeasurementFormatter.speed(
                kilometersPerHour: 10,
                locale: Locale(identifier: "en_US")
            ),
            "6.2 mph"
        )
    }

    func testVisitGapFillingCreatesMoveForShortGapWhenEnabled() async throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let assembler = DefaultTimelineAssembler(
            repository: repository,
            motionClassifier: StubMotionClassifier(),
            placeNameResolver: StubPlaceNameResolver(),
            automaticallyFillsVisitGaps: { true }
        )
        let firstArrival = Date(timeIntervalSince1970: 1_710_000_000)
        let firstDeparture = firstArrival.addingTimeInterval(12 * 60)

        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5511, longitude: 9.9937),
            horizontalAccuracy: 20,
            arrivalDate: firstArrival,
            departureDate: firstDeparture
        ))
        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5520, longitude: 10.0000),
            horizontalAccuracy: 20,
            arrivalDate: firstDeparture.addingTimeInterval(30),
            departureDate: .distantFuture
        ))

        let context = ModelContext(container)
        let moves = try context.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(moves.first?.startDate, firstDeparture)
        XCTAssertEqual(moves.first?.endDate, firstDeparture.addingTimeInterval(30))
    }

    func testSparseSignificantChangeMoveSchedulesMatchingWithoutPresentation() async throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let scheduler = RecordingInferredMoveRouteMatchingScheduler()
        let assembler = DefaultTimelineAssembler(
            repository: repository,
            motionClassifier: StubMotionClassifier(),
            placeNameResolver: StubPlaceNameResolver(),
            routeMatchingScheduler: scheduler,
            automaticallyFillsVisitGaps: { true }
        )
        let start = Date(timeIntervalSince1970: 1_710_100_000)
        let departure = start.addingTimeInterval(10 * 60)
        let arrival = start.addingTimeInterval(70 * 60)

        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5511, longitude: 9.9937),
            horizontalAccuracy: 20,
            arrivalDate: start,
            departureDate: departure
        ))
        assembler.ingestLocations([
            makeLocation(
                latitude: 53.5660,
                longitude: 10.0020,
                speed: 1.2,
                timestamp: start.addingTimeInterval(35 * 60)
            )
        ], source: .significantChange)
        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5790, longitude: 10.0180),
            horizontalAccuracy: 20,
            arrivalDate: arrival,
            departureDate: .distantFuture
        ))

        let context = ModelContext(container)
        let move = try XCTUnwrap(context.fetch(FetchDescriptor<MoveSegment>()).first)
        XCTAssertEqual(scheduler.scheduledMoveIDs, [move.id])
        XCTAssertEqual(scheduler.scheduledModes, [.walking])
        XCTAssertEqual(try context.fetch(FetchDescriptor<LocationSample>()).count, 1)
        XCTAssertEqual(move.samples.count, 1)
        XCTAssertEqual(move.samples.first?.source, .significantChange)
        XCTAssertTrue(RoadRouteMatchingPolicy.shouldMatch(move.transportMode))
    }

    func testRouteMatchingPolicyIncludesTerrestrialModesAndExcludesNonRoadModes() {
        for mode in [TransportMode.walking, .running, .cycling, .automotive, .motorcycle, .train] {
            XCTAssertTrue(RoadRouteMatchingPolicy.shouldMatch(mode), "Expected (mode) to be routable")
        }

        for mode in [TransportMode.plane, .boat, .swimming, .stationary, .unknown] {
            XCTAssertFalse(RoadRouteMatchingPolicy.shouldMatch(mode), "Expected (mode) to remain raw")
        }
    }

    func testAutomaticSchedulingRespectsManualRoutesAndSignatureChanges() {
        let scheduler = RecordingInferredMoveRouteMatchingScheduler()
        let start = Date(timeIntervalSince1970: 1_710_100_000)
        let move = MoveSegment(
            dedupeKey: "manual-route-scheduling",
            startDate: start,
            endDate: start.addingTimeInterval(60 * 60),
            transportMode: .automotive,
            distanceMeters: 1_000,
            stepCount: nil
        )
        let raw = [
            CLLocationCoordinate2D(latitude: 53.5511, longitude: 9.9937),
            CLLocationCoordinate2D(latitude: 53.5790, longitude: 10.0180)
        ]
        move.startPlace = VisitPlace(
            arrivalDate: start,
            departureDate: start,
            latitude: raw[0].latitude,
            longitude: raw[0].longitude,
            horizontalAccuracy: 20
        )
        move.endPlace = VisitPlace(
            arrivalDate: move.endDate,
            departureDate: nil,
            latitude: raw[1].latitude,
            longitude: raw[1].longitude,
            horizontalAccuracy: 20
        )

        scheduler.scheduleRouteMatching(for: move)
        XCTAssertEqual(scheduler.scheduledMoveIDs, [move.id])

        let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: raw)
        move.storeCachedRouteCoordinates(raw, signature: signature)
        move.transportMode = .cycling
        XCTAssertNil(
            move.cachedRouteCoordinates(
                for: MoveRouteGeometry.cacheSignature(for: move, fallback: raw)
            )
        )
        scheduler.scheduleRouteMatching(for: move)
        XCTAssertEqual(scheduler.scheduledMoveIDs.count, 2)

        move.storeManualRouteCoordinates(raw)
        scheduler.scheduleRouteMatching(for: move)
        XCTAssertEqual(scheduler.scheduledMoveIDs.count, 2)
    }

    func testVisitGapFillingLeavesGapEmptyWhenDisabled() async throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let assembler = DefaultTimelineAssembler(
            repository: repository,
            motionClassifier: StubMotionClassifier(),
            placeNameResolver: StubPlaceNameResolver(),
            automaticallyFillsVisitGaps: { false }
        )
        let firstArrival = Date(timeIntervalSince1970: 1_710_000_000)
        let firstDeparture = firstArrival.addingTimeInterval(12 * 60)

        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5511, longitude: 9.9937),
            horizontalAccuracy: 20,
            arrivalDate: firstArrival,
            departureDate: firstDeparture
        ))
        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5520, longitude: 10.0000),
            horizontalAccuracy: 20,
            arrivalDate: firstDeparture.addingTimeInterval(30),
            departureDate: .distantFuture
        ))

        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<VisitPlace>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
    }

    func testManualDayGapFillingCreatesOnlyMissingMoves() async throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let assembler = DefaultTimelineAssembler(
            repository: repository,
            motionClassifier: StubMotionClassifier(),
            placeNameResolver: StubPlaceNameResolver(),
            automaticallyFillsVisitGaps: { false }
        )
        let firstArrival = Date(timeIntervalSince1970: 1_710_000_000)
        let firstDeparture = firstArrival.addingTimeInterval(12 * 60)

        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5511, longitude: 9.9937),
            horizontalAccuracy: 20,
            arrivalDate: firstArrival,
            departureDate: firstDeparture
        ))
        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.5520, longitude: 10.0000),
            horizontalAccuracy: 20,
            arrivalDate: firstDeparture.addingTimeInterval(30),
            departureDate: .distantFuture
        ))

        let dayKey = DayTimeline.makeDayKey(for: firstArrival)
        let firstFilledCount = await assembler.fillVisitGaps(onDayWithKey: dayKey)
        let context = ModelContext(container)
        XCTAssertEqual(firstFilledCount, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 1)

        let secondFilledCount = await assembler.fillVisitGaps(onDayWithKey: dayKey)
        XCTAssertEqual(secondFilledCount, 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
    }

    func testManualDayGapFillingConnectsTheCarriedOverPlaceToTheFirstVisit() async throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let assembler = DefaultTimelineAssembler(
            repository: repository,
            motionClassifier: StubMotionClassifier(),
            placeNameResolver: StubPlaceNameResolver(),
            automaticallyFillsVisitGaps: { false }
        )
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let currentDay = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026,
            month: 9,
            day: 25
        )))
        let previousDay = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: currentDay))
        let homeArrival = previousDay.addingTimeInterval(21 * 60 * 60)
        let destinationArrival = currentDay.addingTimeInterval(11 * 60 * 60)

        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.4685, longitude: 9.7020),
            horizontalAccuracy: 20,
            arrivalDate: homeArrival,
            departureDate: .distantFuture
        ))
        assembler.ingestLocations([
            makeLocation(
                latitude: 53.4705,
                longitude: 9.6980,
                speed: 9,
                timestamp: currentDay.addingTimeInterval(10 * 60 * 60 + 58 * 60)
            )
        ], source: .significantChange)
        await assembler.ingestVisit(MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 53.4755, longitude: 9.6900),
            horizontalAccuracy: 20,
            arrivalDate: destinationArrival,
            departureDate: .distantFuture
        ))

        let dayKey = DayTimeline.makeDayKey(for: currentDay)
        let filledGapCount = await assembler.fillVisitGaps(onDayWithKey: dayKey)
        XCTAssertEqual(filledGapCount, 1)

        let context = ModelContext(container)
        let move = try XCTUnwrap(context.fetch(FetchDescriptor<MoveSegment>()).first)
        XCTAssertEqual(move.dayTimeline?.dayKey, dayKey)
        XCTAssertEqual(move.endPlace?.dayTimeline?.dayKey, dayKey)
    }

    func testQuietDayUsesMostRecentPriorPlaceForDisplay() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let firstDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 9, day: 10)))
        let quietDay = try XCTUnwrap(calendar.date(byAdding: .day, value: 2, to: firstDay))

        let recordedDay = DayTimeline(dayStart: firstDay)
        let emptyDay = DayTimeline(dayStart: quietDay)
        let place = VisitPlace(
            arrivalDate: firstDay.addingTimeInterval(8 * 60 * 60),
            departureDate: nil,
            latitude: 53.5511,
            longitude: 9.9937,
            horizontalAccuracy: 20
        )
        place.dayTimeline = recordedDay
        context.insert(recordedDay)
        context.insert(emptyDay)
        context.insert(place)
        try context.save()

        XCTAssertFalse(emptyDay.hasRecordedActivity)
        XCTAssertEqual(emptyDay.displayPlaces.map(\.id), [place.id])
    }

    func testLocationSamplesAreDeduplicatedAcrossSourcesForTheSameFix() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let timestamp = Date(timeIntervalSince1970: 1_710_000_000)
        let location = makeLocation(
            latitude: 52.520008,
            longitude: 13.404954,
            speed: 1.2,
            timestamp: timestamp
        )

        _ = try repository.appendSamples(from: [location], source: .launchBackfill)
        _ = try repository.appendSamples(from: [location], source: .significantChange)

        let samples = try repository.samples(
            from: timestamp.addingTimeInterval(-30),
            to: timestamp.addingTimeInterval(30)
        )

        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.source, .significantChange)
    }

    func testNearbyLocationFixesAreAllKeptAsDelivered() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let firstLocation = makeLocation(
            latitude: 52.520008,
            longitude: 13.404954,
            speed: 1.0,
            timestamp: start
        )
        let secondLocation = makeLocation(
            latitude: 52.520215,
            longitude: 13.405115,
            speed: 1.1,
            timestamp: start.addingTimeInterval(45)
        )

        _ = try repository.appendSamples(from: [firstLocation], source: .authorizationGrant)
        _ = try repository.appendSamples(from: [secondLocation], source: .significantChange)

        let samples = try repository.samples(
            from: start.addingTimeInterval(-60),
            to: start.addingTimeInterval(120)
        ).sorted { $0.timestamp < $1.timestamp }

        XCTAssertEqual(samples.map(\.source), [.authorizationGrant, .significantChange])
        XCTAssertEqual(samples.map(\.latitude), [firstLocation, secondLocation].map(\.coordinate.latitude))
    }

    func testRouteTrackingSamplesOverrideWeakerSourcesWhenTheyDeduplicate() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let timestamp = Date(timeIntervalSince1970: 1_710_000_000)
        let location = makeLocation(
            latitude: 52.520008,
            longitude: 13.404954,
            speed: 1.2,
            timestamp: timestamp
        )

        _ = try repository.appendSamples(from: [location], source: .significantChange)
        _ = try repository.appendSamples(from: [location], source: .routeTracking)

        let samples = try repository.samples(
            from: timestamp.addingTimeInterval(-30),
            to: timestamp.addingTimeInterval(30)
        )

        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples.first?.source, .routeTracking)
    }

    func testRouteDisplayPrefersRouteTrackingSamplesWhenAvailable() {
        let timestamp = Date(timeIntervalSince1970: 1_710_000_000)
        let significantChangeLocation = makeLocation(
            latitude: 52.520008,
            longitude: 13.404954,
            speed: 1.0,
            timestamp: timestamp
        )
        let routeTrackingLocation = makeLocation(
            latitude: 52.521008,
            longitude: 13.405954,
            speed: 1.1,
            timestamp: timestamp.addingTimeInterval(15)
        )

        let samples = [
            LocationSample(location: significantChangeLocation, source: .significantChange, dedupeKey: "a"),
            LocationSample(location: routeTrackingLocation, source: .routeTracking, dedupeKey: "b"),
        ]

        XCTAssertEqual(samples.preferredRouteDisplaySamples.count, 1)
        XCTAssertEqual(samples.preferredRouteDisplaySamples.first?.source, .routeTracking)
    }

    func testTrackedWalkFollowsPathsOnlyWhereTrackingPaused() async throws {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        func fix(_ seconds: Double, meters: Double, _ source: LocationSampleSource = .routeTracking) -> LocationSample {
            LocationSample(location: makeLocation(latitude: 52.5 + meters / 111_195, longitude: 13.4, speed: 1,
                                                  timestamp: start.addingTimeInterval(seconds)),
                           source: source, dedupeKey: "\(seconds)")
        }
        func gap(_ samples: [LocationSample], _ mode: TransportMode = .walking) -> CLLocationDistance? {
            RouteDisplaySamples.trackGapDistance(samples, mode: mode, source: \.source, timestamp: \.timestamp,
                                                 coordinate: \.coordinate)
        }
        // A few fixes at each end and 237 m without any in between.
        let paused = [fix(0, meters: 0), fix(20, meters: 20), fix(700, meters: 257), fix(720, meters: 280)]
        let threshold = try XCTUnwrap(gap(paused))
        XCTAssertGreaterThan(threshold, 23, "Recorded steps keep their shape")
        XCTAssertLessThan(threshold, 237)
        XCTAssertNil(gap(paused, .automotive), "In a vehicle this can be a thinned straight stretch")

        // Thinning leaves straight stretches of up to 250 m and four minutes.
        XCTAssertNil(gap([fix(0, meters: 0), fix(200, meters: 245), fix(400, meters: 490)]))
        // Standing still for a while is not a gap in the route.
        XCTAssertNil(gap([fix(0, meters: 0), fix(20, meters: 20), fix(900, meters: 30), fix(920, meters: 50)]))
        XCTAssertNil(gap([fix(0, meters: 0, .healthWorkoutRoute), fix(700, meters: 237, .healthWorkoutRoute)]))
        XCTAssertNil(gap([fix(0, meters: 0, .significantChange), fix(700, meters: 237, .significantChange)]),
                     "Without tracking the whole walk is matched")

        // The timeline and the detail map must look for the same stored route.
        let context = ModelContext(try makeInMemoryContainer())
        let move = MoveSegment(dedupeKey: "paused-walk", startDate: start, endDate: start.addingTimeInterval(780),
                               transportMode: .walking, distanceMeters: 280, stepCount: nil)
        context.insert(move)
        paused.forEach { context.insert($0); $0.moveSegment = move }
        let day = DayTimeline(dayStart: start)
        context.insert(day)
        move.dayTimeline = day
        paused.forEach { $0.dayTimeline = day }
        try context.save()
        XCTAssertTrue(move.allowsRouteMatching)
        let raw = MoveRouteGeometry.rawCoordinates(for: move)
        let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: raw)
        XCTAssertNotEqual(signature, MoveRouteGeometry.cacheSignature(
            moveID: move.id, transportMode: .walking, startDate: move.timelineStartDate, endDate: move.endDate, fallback: raw
        ), "A straight line stored by an earlier version must not be reused")
        let snapshot = try await TimelineDayPresentationWorker(modelContainer: context.container)
            .snapshot(dayStart: day.dayStart, dayKey: day.dayKey)
        let presented = try XCTUnwrap(snapshot.moves.first)
        XCTAssertEqual(presented.routeCacheSignature, signature)
        XCTAssertEqual(TimelineRouteMatchRequestBuilder.requests(from: [presented]).first?.trackGapDistance, threshold)
    }

    /// Live tracking recorded both ends of a drive, but nothing for five minutes in between.
    func testTrackedDriveFollowsRoadsWhereTrackingPaused() async throws {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        func fix(_ seconds: Double, meters: Double) -> LocationSample {
            LocationSample(location: makeLocation(latitude: 52.5 + meters / 111_195, longitude: 13.4, speed: 10,
                                                  timestamp: start.addingTimeInterval(seconds)),
                           source: .routeTracking, dedupeKey: "\(seconds)")
        }
        func gap(_ samples: [LocationSample], _ mode: TransportMode = .automotive) -> CLLocationDistance? {
            RouteDisplaySamples.trackGapDistance(samples, mode: mode, source: \.source, timestamp: \.timestamp,
                                                 coordinate: \.coordinate)
        }
        let before = (0...10).map { fix(Double($0) * 2, meters: Double($0) * 20) }
        let after = (0...10).map { fix(306 + Double($0) * 2, meters: 1_945 + Double($0) * 20) }
        let threshold = try XCTUnwrap(gap(before + after))
        XCTAssertGreaterThan(threshold, 20, "Recorded steps keep their shape")
        XCTAssertLessThan(threshold, 1_745)
        for mode in [TransportMode.cycling, .motorcycle] { XCTAssertNotNil(gap(before + after, mode)) }
        XCTAssertNil(gap(before + after, .plane))
        XCTAssertNil(gap(before))
        // The points kept of a very long drive are far apart, but only seconds.
        XCTAssertNil(gap((0...20).map { fix(Double($0) * 10, meters: Double($0) * 330) }))

        let context = ModelContext(try makeInMemoryContainer())
        let move = MoveSegment(dedupeKey: "paused-drive", startDate: start, endDate: start.addingTimeInterval(326),
                               transportMode: .automotive, distanceMeters: 2_145, stepCount: nil)
        context.insert(move)
        for sample in before + after { context.insert(sample); sample.moveSegment = move }
        XCTAssertTrue(move.allowsRouteMatching)

        let points = MoveRouteGeometry.rawCoordinates(for: move)
        let detour = CLLocationCoordinate2D(latitude: 52.51, longitude: 13.405)
        let requested = OSAllocatedUnfairLock(initialState: 0)
        let route = await RecordedPathRouting.route(
            through: points, transportMode: .automotive, gapDistance: move.trackGapDistance
        ) { from, to in
            requested.withLock { $0 += 1 }
            return [[from, detour, to]]
        }
        XCTAssertEqual(requested.withLock { $0 }, 1, "Only the gap is requested")
        XCTAssertEqual(route.coordinates.count, points.count + 1, "Every recorded point stays")
        XCTAssertTrue(route.coordinates.contains { $0.longitude == detour.longitude })
        XCTAssertTrue(EstimatedRouteSections.hops(in: route.coordinates, recorded: points).isEmpty, "Nothing is dashed")
    }

    func testSingleTrackingFixDoesNotHideTheRestOfADrive() async throws {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        func sample(_ minutes: Double, _ source: LocationSampleSource) -> LocationSample {
            LocationSample(
                location: makeLocation(latitude: 52.5 + minutes * 0.01, longitude: 13.4, speed: 20,
                                       timestamp: start.addingTimeInterval(minutes * 60)),
                source: source, dedupeKey: "\(minutes)"
            )
        }
        let drive = [0.0, 5, 5.1, 10, 14.5].map { sample($0, .significantChange) } + [sample(15, .routeTracking)]
        // The ordinary fix 30 seconds before the tracking fix is replaced by it.
        XCTAssertEqual(drive.preferredRouteDisplaySamples.map(\.dedupeKey), ["0.0", "5.0", "5.1", "10.0", "15.0"])

        let prepared = try await TimelineRouteGeometryPreparer.prepare([TimelineMoveRouteGeometryInput(
            moveID: UUID(), importedRouteData: nil, startPlace: nil, endPlace: nil,
            samples: drive.map(TimelineSampleSnapshot.init), usesHealthWorkoutRoute: false
        )])
        XCTAssertEqual(prepared.first?.rawCoordinates.count, 5)

        let tracked = [sample(0, .routeTracking), sample(1.5, .significantChange), sample(3, .routeTracking)]
        XCTAssertEqual(tracked.preferredRouteDisplaySamples.count, 2, "A detailed track still wins while it runs")
        let imported = [sample(0, .significantChange), sample(15, .fileRouteImport)]
        XCTAssertEqual(imported.preferredRouteDisplaySamples.count, 1)
    }

    /// Tracking that starts during a drive must not hide the drive or cut it short.
    func testDriveWithRouteTrackingBecomesATripAndKeepsGrowing() async throws {
        let container = try makeInMemoryContainer()
        let assembler = DefaultTimelineAssembler(
            repository: SwiftDataTimelineRepository(modelContainer: container),
            motionClassifier: StubMotionClassifier(), placeNameResolver: StubPlaceNameResolver(),
            automaticallyFillsVisitGaps: { true }
        )
        let start = Date(timeIntervalSince1970: 1_710_072_000)
        let dayKey = DayTimeline.makeDayKey(for: start)
        func fix(_ seconds: Double) -> CLLocation { // 20 m/s due north
            makeLocation(latitude: 52.5 + seconds * 20 / 111_195, longitude: 13.4, speed: 20,
                         timestamp: start.addingTimeInterval(seconds))
        }
        assembler.ingestLocations([fix(0)], source: .significantChange)
        assembler.ingestLocations([fix(120)], source: .significantChange)
        assembler.ingestLocations(stride(from: 121, through: 300, by: 1).map { fix($0) }, source: .routeTracking)
        _ = try await assembler.reconstructDay(onDayWithKey: dayKey, replacingExisting: false)
        assembler.ingestLocations(stride(from: 301, through: 900, by: 1).map { fix($0) }, source: .routeTracking)
        _ = try await assembler.reconstructDay(onDayWithKey: dayKey, replacingExisting: false)

        let moves = try ModelContext(container).fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(moves.count, 1)
        let move = try XCTUnwrap(moves.first)
        XCTAssertEqual(move.startDate, start)
        XCTAssertEqual(move.endDate, start.addingTimeInterval(900))
        XCTAssertEqual(move.distanceMeters, 18_000, accuracy: 100)
        XCTAssertGreaterThan(MoveRouteGeometry.rawCoordinates(for: move).count, 700)
        // The untracked first two minutes can still follow roads.
        move.transportMode = .automotive
        XCTAssertEqual(move.trackGapDistance, 260)
        XCTAssertTrue(move.allowsRouteMatching)
        move.samples = move.samples.filter { $0.source == .routeTracking }
        XCTAssertFalse(move.allowsRouteMatching)
    }

    /// The replay reads and writes in the background, so edits can be saved while it runs.
    func testEditSavedDuringAReplayIsKept() async throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let classifier = EditingMotionClassifier()
        let assembler = DefaultTimelineAssembler(
            repository: repository, motionClassifier: classifier,
            placeNameResolver: StubPlaceNameResolver(), automaticallyFillsVisitGaps: { true }
        )
        let start = Date(timeIntervalSince1970: 1_710_072_000)
        let dayKey = DayTimeline.makeDayKey(for: start)
        assembler.ingestLocations(stride(from: 0.0, through: 900, by: 10).map { seconds in
            makeLocation(latitude: 52.5 + seconds * 20 / 111_195, longitude: 13.4, speed: 20,
                         timestamp: start.addingTimeInterval(seconds))
        }, source: .routeTracking)
        let created = try await assembler.reconstructDay(onDayWithKey: dayKey, replacingExisting: false)
        XCTAssertEqual(created, 1)

        let end = start.addingTimeInterval(900)
        let before = try repository.savedEdits(from: start, to: end)
        classifier.edit = {
            let context = ModelContext(container)
            let move = try XCTUnwrap(context.fetch(FetchDescriptor<MoveSegment>()).first)
            move.transportMode = .cycling
            move.transportModeProvenance = .manual
            try context.save()
        }
        _ = try await assembler.reconstructDay(onDayWithKey: dayKey, replacingExisting: true)

        let moves = try ModelContext(container).fetch(FetchDescriptor<MoveSegment>())
        XCTAssertNil(classifier.edit, "The edit was made during the replay")
        XCTAssertEqual(moves.map(\.transportMode), [.cycling])
        XCTAssertEqual(moves.map(\.transportModeProvenance), [.manual])
        XCTAssertNotEqual(try repository.savedEdits(from: start, to: end), before)
    }

    func testInferredStaysGetAnAddressAndLosePlaceholderNames() async throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let day = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_710_072_000))
        context.insert(day)
        context.insert(KnownLocation(name: "Home", latitude: 52.6, longitude: 13.4, radiusMeters: 100))
        func addStay(latitude: Double, accuracy: Double = 20, autoLabel: String?, userLabel: String? = nil) -> UUID {
            let stay = VisitPlace(arrivalDate: day.dayStart.addingTimeInterval(3_600),
                                  departureDate: day.dayStart.addingTimeInterval(4_000),
                                  latitude: latitude, longitude: 13.4, horizontalAccuracy: accuracy,
                                  userLabel: userLabel, autoLabel: autoLabel)
            stay.provenance = .inferredLocationSamples
            stay.dayTimeline = day
            context.insert(stay)
            return stay.id
        }
        let old = addStay(latitude: 52.5, autoLabel: "Inferred stop")
        let new = addStay(latitude: 52.51, autoLabel: nil)
        let broad = addStay(latitude: 52.52, accuracy: 600, autoLabel: "Possible stay")
        let nearHome = addStay(latitude: 52.6, autoLabel: nil)
        let labelled = addStay(latitude: 52.53, autoLabel: nil, userLabel: "Lunch")
        try context.save()

        let assembler = DefaultTimelineAssembler(
            repository: SwiftDataTimelineRepository(modelContainer: container),
            motionClassifier: StubMotionClassifier(), placeNameResolver: LatitudePlaceNameResolver(),
            automaticallyFillsVisitGaps: { true }
        )
        _ = try await assembler.reconstructDay(onDayWithKey: day.dayKey, replacingExisting: false)
        await assembler.stayNamingTask?.value

        let names = Dictionary(uniqueKeysWithValues: try ModelContext(container)
            .fetch(FetchDescriptor<VisitPlace>()).map { ($0.id, $0.autoLabel) })
        XCTAssertEqual(names[old], "Street 52.50")
        XCTAssertEqual(names[new], "Street 52.51")
        XCTAssertEqual(names[broad], .some(nil), "A broad area has no address")
        XCTAssertEqual(names[nearHome], .some(nil), "Regular Places are not looked up")
        XCTAssertEqual(names[labelled], .some(nil), "Labelled stays are not looked up")
    }

    func testAutomaticJourneyReplayEndsTheDriveAtItsTrailingFix() async throws {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "fixture-phone")
        let assembler = DefaultTimelineAssembler(
            repository: repository, motionClassifier: StubMotionClassifier(),
            placeNameResolver: StubPlaceNameResolver(), routeReconciliationInterval: .milliseconds(20),
            automaticallyFillsVisitGaps: { true }
        )
        let start = Date(timeIntervalSince1970: 1_710_072_000)
        let end = start.addingTimeInterval(210)
        let dayKey = DayTimeline.makeDayKey(for: start)
        let drive = stride(from: 0.0, through: 90, by: 10).map { seconds in
            makeLocation(latitude: 52.5 + seconds * 20 / 111_195, longitude: 13.4,
                         speed: 20, timestamp: start.addingTimeInterval(seconds))
        }
        let trailingFix = makeLocation(latitude: 52.5 + 1_805 / 111_195, longitude: 13.4,
                                       speed: 0, timestamp: end)
        assembler.ingestLocations(drive, source: .routeTracking)
        assembler.ingestLocations([trailingFix], source: .significantChange)

        let evidence = try repository.journeyEvidence(onDayWithKey: dayKey)
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence.samples.map(TimelineSampleSnapshot.init))
        let window = try XCTUnwrap(windows.last)
        XCTAssertEqual(window.endDate, end)
        XCTAssertEqual(window.samples.last?.timestamp, trailingFix.timestamp)
        let originals = Dictionary(uniqueKeysWithValues: evidence.samples.map { ($0.dedupeKey, $0.timestamp) })

        try await waitUntil("the automatic reconstruction saves the drive") {
            try context.fetchCount(FetchDescriptor<MoveSegment>()) == 1
        }
        let originalMove = try XCTUnwrap(context.fetch(FetchDescriptor<MoveSegment>()).first)
        let secondPass = await assembler.fillVisitGaps(onDayWithKey: dayKey)
        XCTAssertEqual(secondPass, 0)
        _ = try await assembler.reconstructDay(onDayWithKey: dayKey, replacingExisting: true)

        let moves = try context.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(moves.map(\.id), [originalMove.id])
        XCTAssertEqual(moves.first?.startDate, start)
        XCTAssertEqual(moves.first?.endDate, end)
        let saved = try context.fetch(FetchDescriptor<LocationSample>())
        XCTAssertEqual(saved.count, drive.count + 1)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: saved.map { ($0.dedupeKey, $0.timestamp) }), originals)
        XCTAssertTrue(saved.allSatisfy { $0.dayTimeline?.dayKey == dayKey && $0.moveSegment?.id == originalMove.id })
    }

    func testRouteOnlyBatchesAutomaticallyCreateAndExtendOneDrive() async throws {
        let container = try makeInMemoryContainer()
        let assembler = DefaultTimelineAssembler(
            repository: SwiftDataTimelineRepository(modelContainer: container),
            motionClassifier: StubMotionClassifier(), placeNameResolver: StubPlaceNameResolver(),
            routeReconciliationInterval: .milliseconds(100), automaticallyFillsVisitGaps: { true }
        )
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(3_600)
        func moves() throws -> [MoveSegment] { try ModelContext(container).fetch(FetchDescriptor<MoveSegment>()) }
        for batch in [0...120, 130...300] {
            assembler.ingestLocations(recordedDrive(from: start, seconds: batch), source: .routeTracking)
            assembler.flushPendingChanges()
        }
        XCTAssertTrue(try moves().isEmpty)
        try await waitUntil("first automatic route refresh") {
            try moves().first?.endDate == start.addingTimeInterval(300)
        }
        let first = try XCTUnwrap(moves().first)
        assembler.ingestLocations(recordedDrive(from: start, seconds: 310...600), source: .routeTracking)
        assembler.flushPendingChanges()
        try await waitUntil("automatic route extension") {
            try moves().first?.endDate == start.addingTimeInterval(600)
        }
        XCTAssertEqual(try moves().map(\.id), [first.id])
    }

    func testFinalRouteRefreshFollowsInFlightReplayAndIncludesBothDays() async throws {
        let container = try makeInMemoryContainer()
        let motion = PausedRouteReplayClassifier()
        let assembler = DefaultTimelineAssembler(
            repository: SwiftDataTimelineRepository(modelContainer: container),
            motionClassifier: motion, placeNameResolver: StubPlaceNameResolver(),
            routeReconciliationInterval: .milliseconds(100), automaticallyFillsVisitGaps: { true }
        )
        let midnight = Calendar.current.startOfDay(for: .now)
        let previous = midnight.addingTimeInterval(-600)
        assembler.ingestLocations(recordedDrive(from: previous, seconds: 0...300), source: .routeTracking)
        assembler.flushPendingChanges()
        try await waitUntil("route refresh awaiting motion") { motion.isPaused }

        assembler.ingestLocations(recordedDrive(from: previous, seconds: 310...900), source: .routeTracking)
        let final = Task { await assembler.finishRouteTracking(from: previous, through: midnight.addingTimeInterval(300)) }
        try await waitUntil("final fixes saved while motion is pending") {
            try ModelContext(container).fetchCount(FetchDescriptor<LocationSample>()) == 91
        }
        motion.resume()
        await final.value

        let moves = try ModelContext(container).fetch(FetchDescriptor<MoveSegment>(sortBy: [SortDescriptor(\.startDate)]))
        XCTAssertEqual(moves.map(\.endDate), [midnight.addingTimeInterval(-10), midnight.addingTimeInterval(300)])
        XCTAssertEqual(moves.map { $0.dayTimeline?.dayKey }, [
            DayTimeline.makeDayKey(for: previous), DayTimeline.makeDayKey(for: midnight),
        ])
    }

    func testFinalRouteRefreshSavesFixesWithAutomaticGapFillingOff() async throws {
        let container = try makeInMemoryContainer()
        let assembler = DefaultTimelineAssembler(
            repository: SwiftDataTimelineRepository(modelContainer: container),
            motionClassifier: StubMotionClassifier(), placeNameResolver: StubPlaceNameResolver(),
            automaticallyFillsVisitGaps: { false }
        )
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(3_600)
        let fixes = recordedDrive(from: start, seconds: 0...300)
        assembler.ingestLocations(fixes, source: .routeTracking)
        await assembler.finishRouteTracking(from: start, through: start.addingTimeInterval(300))
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocationSample>()), fixes.count)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
    }

    private func recordedDrive(from start: Date, seconds: ClosedRange<Int>) -> [CLLocation] {
        stride(from: seconds.lowerBound, through: seconds.upperBound, by: 10).map { second in
            makeLocation(latitude: 52.5 + Double(second) * 20 / 111_195, longitude: 13.4, speed: 20,
                         timestamp: start.addingTimeInterval(Double(second)))
        }
    }

    func testDenseFixesWithoutMotionHistoryFormTwoDrivesAroundOneStop() throws {
        let start = Date(timeIntervalSince1970: 1_710_072_000)
        var north = 0.0
        let samples: [TimelineSampleSnapshot] = (0...1_620).map { second in
            let isStopped = second > 600 && second <= 1_020
            if second > 0, !isStopped { north += 20 }
            let location = makeLocation(latitude: 52.5 + north / 111_195, longitude: 13.4, speed: isStopped ? 0 : 20,
                                        timestamp: start.addingTimeInterval(Double(second)))
            return TimelineSampleSnapshot(LocationSample(location: location, source: .routeTracking, dedupeKey: "\(second)"))
        }
        let windows = JourneyEvidenceSegmentation.windows(samples: samples)
        XCTAssertEqual(windows.map(\.kind), [.movement, .stationary, .movement])
        let stop = try XCTUnwrap(windows.dropFirst().first)
        XCTAssertEqual(stop.startDate.timeIntervalSince(start), 600, accuracy: 10)
        XCTAssertEqual(stop.endDate.timeIntervalSince(start), 1_020, accuracy: 10)
        XCTAssertEqual(Set(windows.flatMap(\.samples).map(\.id)).count, samples.count, "No fix may be lost")
    }

    func testOldRawDataIsDeletedButTripsKeepTheirShape() async throws {
        let schema = MovesTimelineStore.authoritativeSchema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(
            schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let suite = "RawDataRetention-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date.now
        let context = ModelContext(container)

        func addDay(daysAgo: Int) throws -> (dayKey: String, moveID: UUID) {
            let noon = Calendar.current.startOfDay(for: now.addingTimeInterval(Double(-daysAgo) * 86_400))
                .addingTimeInterval(12 * 3_600)
            let day = DayTimeline(dayStart: noon)
            context.insert(day)
            let move = MoveSegment(dedupeKey: "journey-v2|\(daysAgo)", startDate: noon, endDate: noon.addingTimeInterval(999),
                                   transportMode: .automotive, distanceMeters: 15_000, stepCount: nil)
            context.insert(move)
            move.dayTimeline = day
            func add(_ location: CLLocation, _ source: LocationSampleSource, to move: MoveSegment?) {
                let sample = LocationSample(location: location, source: source, dedupeKey: UUID().uuidString)
                sample.createdAt = location.timestamp
                context.insert(sample)
                sample.dayTimeline = day
                sample.moveSegment = move
            }
            // A curved drive with a fix every 15 m, then two loose fixes and one taken by hand.
            for second in 0..<1_000 {
                add(makeLocation(latitude: 52.5 + 0.02 * sin(Double(second) / 150), longitude: 13.4 + Double(second) * 0.00015,
                                 speed: 15, timestamp: noon.addingTimeInterval(Double(second))), .routeTracking, to: move)
            }
            for (minute, source) in [(60, LocationSampleSource.significantChange), (90, .visit), (120, .manualPreciseCapture)] {
                add(makeLocation(latitude: 52.6, longitude: 13.6, speed: 0,
                                 timestamp: noon.addingTimeInterval(Double(minute) * 60)), source, to: nil)
            }
            try MotionEvidenceDay.record([MotionActivityInterval(startDate: noon, endDate: noon.addingTimeInterval(999),
                                                                 mode: .automotive, confidence: 3)], device: "phone", context: context)
            return (day.dayKey, move.id)
        }
        let old = try addDay(daysAgo: 40), recent = try addDay(daysAgo: 5)
        try context.save()

        func route(_ id: UUID) throws -> [CLLocationCoordinate2D] {
            let move = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<MoveSegment>(predicate: #Predicate { $0.id == id })).first)
            XCTAssertTrue(move.usesHighAccuracyRouteTracking)
            return MoveRouteGeometry.rawCoordinates(for: move)
        }
        func samples(_ dayKey: String) throws -> [LocationSample] {
            try ModelContext(container).fetch(FetchDescriptor<LocationSample>(predicate: #Predicate { $0.dayTimeline?.dayKey == dayKey }))
        }
        let before = try route(old.moveID)

        try await RawDataRetention.deleteOldRawData(in: container, uploadedThrough: nil, now: now, defaults: defaults)
        XCTAssertEqual(try samples(old.dayKey).count, 1_003, "The option is off by default")
        defaults.set(true, forKey: RawDataRetention.isEnabledKey)
        try await RawDataRetention.deleteOldRawData(in: container, uploadedThrough: now.addingTimeInterval(-50 * 86_400), now: now, defaults: defaults)
        XCTAssertEqual(try samples(old.dayKey).count, 1_003, "Fixes that still have to be uploaded stay")

        try await RawDataRetention.deleteOldRawData(in: container, uploadedThrough: nil, now: now, defaults: defaults)
        let left = try samples(old.dayKey)
        XCTAssertLessThan(left.count, 250)
        XCTAssertEqual(left.filter { $0.moveSegment == nil }.map(\.source), [.manualPreciseCapture])
        let after = try route(old.moveID).map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        for coordinate in before {
            XCTAssertLessThan(RouteMatchPlausibility.accuracyAdjustedDeviation(
                [CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)], from: after.map(\.coordinate)), 6)
        }
        XCTAssertEqual(try samples(recent.dayKey).count, 1_003)
        XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<MotionEvidenceDay>()), 1)
        XCTAssertTrue(RawDataRetention.isDeleted(dayKey: old.dayKey, defaults: defaults))
        XCTAssertFalse(RawDataRetention.isDeleted(dayKey: recent.dayKey, defaults: defaults))
    }

    func testThinningALongTripKeepsItsOrdinaryFixes() {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let samples: [LocationSample] = (0..<3_000).map { index in
            let isOrdinary = index < 5
            let seconds: Double = isOrdinary ? Double(index) * 200 : 1_000 + Double(index)
            let latitude: Double = 52.5 + Double(index) * 0.0002
            let location = makeLocation(latitude: latitude, longitude: 13.4, speed: 20,
                                        timestamp: start.addingTimeInterval(seconds))
            return LocationSample(location: location, source: isOrdinary ? .significantChange : .routeTracking,
                                  dedupeKey: "\(index)")
        }
        let capped = RouteDisplaySamples.capped(samples, limit: 500, source: \.source, timestamp: \.timestamp)
        XCTAssertEqual(capped.count, 500)
        XCTAssertEqual(capped.filter { $0.source == .significantChange }.count, 5)
        XCTAssertEqual(RouteDisplaySamples.capped(capped, limit: 500, source: \.source, timestamp: \.timestamp).map(\.dedupeKey),
                       capped.map(\.dedupeKey))
    }

    func testLiveRouteStartsOnlyFromAPlaceJustLeft() {
        let arrival = Date(timeIntervalSince1970: 1_710_000_000)
        let day = DayTimeline(dayStart: arrival)
        let place = VisitPlace(arrivalDate: arrival, departureDate: arrival.addingTimeInterval(600),
                               latitude: 52.5, longitude: 13.4, horizontalAccuracy: 20)
        day.places = [place]
        XCTAssertNotNil(liveRouteAnchorCoordinate(for: day, startDate: arrival.addingTimeInterval(660)))
        XCTAssertNil(liveRouteAnchorCoordinate(for: day, startDate: arrival.addingTimeInterval(1_500)))
    }

    func testRouteTrackingFixRules() {
        let now = Date(timeIntervalSince1970: 1_710_000_000)
        func fix(speed: Double, speedAccuracy: Double = 1, age: TimeInterval = 0, latitude: Double = 52.5) -> CLLocation {
            CLLocation(coordinate: .init(latitude: latitude, longitude: 13.4), altitude: 0, horizontalAccuracy: 5,
                       verticalAccuracy: 5, course: 0, courseAccuracy: 1, speed: speed, speedAccuracy: speedAccuracy,
                       timestamp: now.addingTimeInterval(-age))
        }
        XCTAssertTrue(RouteTrackingFixRules.indicatesDriving(fix(speed: 12.6), now: now))
        XCTAssertFalse(RouteTrackingFixRules.indicatesDriving(fix(speed: 1.4), now: now))
        XCTAssertFalse(RouteTrackingFixRules.indicatesDriving(fix(speed: 12.6, age: 300), now: now))
        XCTAssertFalse(RouteTrackingFixRules.indicatesDriving(fix(speed: 12.6, speedAccuracy: -1), now: now))

        let steps = (0..<6).map { fix(speed: 1, latitude: 52.5 + Double($0) * 0.00005) } // about 5.6 m apart
        XCTAssertEqual(RouteTrackingFixRules.thinned(steps, after: nil).count, 3)
        XCTAssertEqual(RouteTrackingFixRules.thinned([steps[0]], after: steps[0]).count, 0)
        XCTAssertEqual(RouteTrackingFixRules.thinned([steps[0]], after: fix(speed: 0, age: 90)).count, 1)
    }

    func testPedestrianFixesNeedSustainedDisplacementAndReliableSpeed() {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let now = start.addingTimeInterval(60)
        func fix(
            seconds: TimeInterval,
            latitude: Double = 52.5007,
            horizontalAccuracy: Double = 8,
            speed: Double = 1.3,
            speedAccuracy: Double = 0.5
        ) -> CLLocation {
            CLLocation(
                coordinate: .init(latitude: latitude, longitude: 13.4), altitude: 0,
                horizontalAccuracy: horizontalAccuracy, verticalAccuracy: 5, course: 0, courseAccuracy: 1,
                speed: speed, speedAccuracy: speedAccuracy, timestamp: start.addingTimeInterval(seconds)
            )
        }

        let first = fix(seconds: 0, latitude: 52.5)
        let second = fix(seconds: 60)
        XCTAssertTrue(RouteTrackingFixRules.isWalkingCandidate(first, now: start))
        XCTAssertTrue(RouteTrackingFixRules.confirmsWalking(from: first, to: second, now: now))
        XCTAssertFalse(RouteTrackingFixRules.confirmsWalking(from: first, to: first, now: start))
        XCTAssertFalse(RouteTrackingFixRules.confirmsWalking(from: second, to: first, now: now))
        XCTAssertFalse(RouteTrackingFixRules.confirmsWalking(from: first, to: fix(seconds: 20), now: start.addingTimeInterval(20)))
        XCTAssertFalse(RouteTrackingFixRules.confirmsWalking(from: first, to: fix(seconds: 60, latitude: 52.5001), now: now))
        XCTAssertFalse(RouteTrackingFixRules.confirmsWalking(from: first, to: fix(seconds: 60, latitude: 52.503), now: now))
        XCTAssertFalse(RouteTrackingFixRules.confirmsWalking(from: first, to: fix(seconds: 60, horizontalAccuracy: 45), now: now))
        XCTAssertFalse(RouteTrackingFixRules.confirmsWalking(from: first, to: second, now: now.addingTimeInterval(31)))
        XCTAssertFalse(RouteTrackingFixRules.isWalkingCandidate(fix(seconds: 61), now: now))
        XCTAssertFalse(RouteTrackingFixRules.isWalkingCandidate(fix(seconds: 60, speed: -1), now: now))
        XCTAssertFalse(RouteTrackingFixRules.isWalkingCandidate(fix(seconds: 60, speedAccuracy: -1), now: now))
        XCTAssertFalse(RouteTrackingFixRules.isWalkingCandidate(fix(seconds: 60, speedAccuracy: 1.2), now: now))
        XCTAssertFalse(RouteTrackingFixRules.isWalkingCandidate(fix(seconds: 60, speed: 12), now: now))
    }

    func testMotionConfirmationUsesTheCurrentActivityStartDate() {
        let now = Date(timeIntervalSince1970: 1_710_000_000)
        XCTAssertEqual(MotionMovementWatcher.remainingConfirmationDelay(startDate: now.addingTimeInterval(-10), now: now), 20)
        XCTAssertEqual(MotionMovementWatcher.remainingConfirmationDelay(startDate: now.addingTimeInterval(-45), now: now), 0)
        XCTAssertEqual(MotionMovementWatcher.remainingConfirmationDelay(startDate: now.addingTimeInterval(10), now: now), 30)
    }

    func testPassiveDepartureSignalRespectsMovementOptOutPermissionAndDeviceRole() throws {
        let suiteName = "TimelineAssemblerTests.PassiveDepartureSignal.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func keepsPassiveUpdatesAvailable(_ authorization: CLAuthorizationStatus, listening: Bool = true) -> Bool {
            MotionRouteTrackingSettings.keepsPassiveUpdatesAvailable(
                backgroundListeningEnabled: listening, authorizationStatus: authorization, userDefaults: defaults
            )
        }

        XCTAssertTrue(keepsPassiveUpdatesAvailable(.authorizedAlways))
        XCTAssertFalse(keepsPassiveUpdatesAvailable(.authorizedWhenInUse))
        XCTAssertFalse(keepsPassiveUpdatesAvailable(.denied))
        XCTAssertFalse(keepsPassiveUpdatesAvailable(.authorizedAlways, listening: false))
        defaults.set(false, forKey: MotionRouteTrackingSettings.isEnabledKey)
        XCTAssertFalse(keepsPassiveUpdatesAvailable(.authorizedAlways))
        XCTAssertFalse(MotionRouteTrackingSettings.canObserveMovement(
            backgroundListeningEnabled: true, authorizationStatus: .authorizedAlways, userDefaults: defaults
        ))
    }

    func testMoveSegmentFlagsHighAccuracyRoutesWhenRouteTrackingSamplesArePresent() {
        let startDate = Date(timeIntervalSince1970: 1_710_000_000)
        let endDate = startDate.addingTimeInterval(900)
        let segment = MoveSegment(
            dedupeKey: "move-1",
            startDate: startDate,
            endDate: endDate,
            transportMode: .cycling,
            distanceMeters: 1_200,
            stepCount: 800
        )

        segment.samples = [
            LocationSample(
                location: makeLocation(
                    latitude: 52.520008,
                    longitude: 13.404954,
                    speed: 1.0,
                    timestamp: startDate.addingTimeInterval(120)
                ),
                source: .significantChange,
                dedupeKey: "sig"
            ),
            LocationSample(
                location: makeLocation(
                    latitude: 52.521008,
                    longitude: 13.405954,
                    speed: 2.0,
                    timestamp: startDate.addingTimeInterval(240)
                ),
                source: .routeTracking,
                dedupeKey: "route"
            ),
        ]

        XCTAssertTrue(segment.usesHighAccuracyRouteTracking)

        segment.samples = segment.samples.filter { $0.source != .routeTracking }

        XCTAssertFalse(segment.usesHighAccuracyRouteTracking)
    }

    func testHealthWorkoutRouteGeometryKeepsCloseSpacedPoints() {
        let startDate = Date(timeIntervalSince1970: 1_710_000_000)
        let segment = MoveSegment(
            dedupeKey: "health-route-detail",
            startDate: startDate,
            endDate: startDate.addingTimeInterval(30),
            transportMode: .walking,
            distanceMeters: 4,
            stepCount: nil
        )

        segment.samples = [
            LocationSample(
                location: makeLocation(
                    latitude: 52.520000,
                    longitude: 13.405000,
                    speed: 1,
                    timestamp: startDate
                ),
                source: .healthWorkoutRoute,
                dedupeKey: "health-1"
            ),
            LocationSample(
                location: makeLocation(
                    latitude: 52.520018,
                    longitude: 13.405000,
                    speed: 1,
                    timestamp: startDate.addingTimeInterval(10)
                ),
                source: .healthWorkoutRoute,
                dedupeKey: "health-2"
            ),
            LocationSample(
                location: makeLocation(
                    latitude: 52.520036,
                    longitude: 13.405000,
                    speed: 1,
                    timestamp: startDate.addingTimeInterval(20)
                ),
                source: .healthWorkoutRoute,
                dedupeKey: "health-3"
            ),
        ]
        segment.startPlace = VisitPlace(
            arrivalDate: startDate,
            departureDate: startDate,
            latitude: 52.519000,
            longitude: 13.404000,
            horizontalAccuracy: 20
        )
        segment.endPlace = VisitPlace(
            arrivalDate: startDate.addingTimeInterval(30),
            departureDate: nil,
            latitude: 52.521000,
            longitude: 13.406000,
            horizontalAccuracy: 20
        )

        XCTAssertTrue(segment.usesHealthWorkoutRoute)
        let coordinates = MoveRouteGeometry.rawCoordinates(for: segment)
        XCTAssertEqual(coordinates.count, 3)
        XCTAssertEqual(coordinates.first?.latitude, 52.520000)
        XCTAssertEqual(coordinates.last?.latitude, 52.520036)
    }

    func testHealthWorkoutRouteImportPreservesDenseRouteSamples() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let startDate = Date(timeIntervalSince1970: 1_710_000_000)
        let routeLocations = [
            makeLocation(
                latitude: 52.520000,
                longitude: 13.405000,
                speed: 1,
                timestamp: startDate
            ),
            makeLocation(
                latitude: 52.520018,
                longitude: 13.405000,
                speed: 1,
                timestamp: startDate.addingTimeInterval(10)
            ),
            makeLocation(
                latitude: 52.520036,
                longitude: 13.405000,
                speed: 1,
                timestamp: startDate.addingTimeInterval(20)
            ),
        ]

        let move = try repository.importRouteTrack(
            locations: routeLocations,
            source: .healthWorkoutRoute,
            transportMode: .walking
        )

        XCTAssertNotNil(move)
        guard let move else { return }
        XCTAssertEqual(move.samples.count, 3)
        XCTAssertEqual(MoveRouteGeometry.rawCoordinates(for: move).count, 3)
    }

    func testMoveSegmentSyncedRouteCacheRoundTripsAndHonorsSignatureChanges() {
        let segment = MoveSegment(
            dedupeKey: "move-cache",
            startDate: Date(timeIntervalSince1970: 1_710_000_000),
            endDate: Date(timeIntervalSince1970: 1_710_000_900),
            transportMode: .walking,
            distanceMeters: 1200,
            stepCount: 1400
        )
        let signature = "signature-1"
        let coordinates = [
            CLLocationCoordinate2D(latitude: 52.520008, longitude: 13.404954),
            CLLocationCoordinate2D(latitude: 52.521008, longitude: 13.405954),
        ]

        XCTAssertNil(segment.cachedRouteCoordinates(for: signature))

        segment.storeSyncedRouteCoordinates(coordinates, signature: signature)

        let cached = segment.cachedRouteCoordinates(for: signature)
        XCTAssertEqual(segment.routeCacheSignature, signature)
        XCTAssertEqual(
            RouteCoordinateStorage.decode(segment.routeCacheCoordinatesData).count,
            coordinates.count
        )
        XCTAssertEqual(cached?.count, 2)
        XCTAssertEqual(cached?.first?.latitude, coordinates.first?.latitude)
        XCTAssertEqual(cached?.first?.longitude, coordinates.first?.longitude)
        XCTAssertEqual(cached?.last?.latitude, coordinates.last?.latitude)
        XCTAssertEqual(cached?.last?.longitude, coordinates.last?.longitude)
        XCTAssertNil(segment.cachedRouteCoordinates(for: "signature-2"))

        segment.clearCachedRouteCoordinates()
        XCTAssertNil(segment.cachedRouteCoordinates(for: signature))
        XCTAssertNil(segment.routeCacheSignature)
        XCTAssertNil(segment.routeCacheCoordinatesData)
    }

    func testDeviceLocalRouteCacheDoesNotPopulateSyncedFields() {
        let segment = MoveSegment(
            dedupeKey: "device-local-cache",
            startDate: .now,
            endDate: .now.addingTimeInterval(60),
            transportMode: .walking,
            distanceMeters: 100,
            stepCount: nil
        )
        let signature = "device-local-signature"
        let coordinates = [
            CLLocationCoordinate2D(latitude: 52.52, longitude: 13.40),
            CLLocationCoordinate2D(latitude: 52.521, longitude: 13.401),
        ]

        segment.storeCachedRouteCoordinates(coordinates, signature: signature)

        XCTAssertEqual(segment.cachedRouteCoordinates(for: signature)?.count, coordinates.count)
        XCTAssertNil(segment.routeCacheSignature)
        XCTAssertNil(segment.routeCacheCoordinatesData)
    }

    func testDeviceLocalRouteCacheCanBePromotedToSyncedFields() {
        let segment = MoveSegment(
            dedupeKey: "promoted-cache",
            startDate: .now,
            endDate: .now.addingTimeInterval(60),
            transportMode: .cycling,
            distanceMeters: 100,
            stepCount: nil
        )
        let signature = "promoted-signature"
        let coordinates = [
            CLLocationCoordinate2D(latitude: 52.52, longitude: 13.40),
            CLLocationCoordinate2D(latitude: 52.521, longitude: 13.401),
        ]
        segment.storeCachedRouteCoordinates(coordinates, signature: signature)

        XCTAssertTrue(segment.promoteCachedRouteCoordinatesToSynced(for: signature))
        XCTAssertFalse(segment.promoteCachedRouteCoordinatesToSynced(for: signature))
        XCTAssertEqual(segment.routeCacheSignature, signature)
        XCTAssertEqual(
            RouteCoordinateStorage.decode(segment.routeCacheCoordinatesData).count,
            coordinates.count
        )
    }

    func testSyncedRouteCacheTakesPrecedenceOverDeviceLocalCache() {
        let segment = MoveSegment(
            dedupeKey: "synced-cache",
            startDate: .now,
            endDate: .now.addingTimeInterval(60),
            transportMode: .walking,
            distanceMeters: 100,
            stepCount: nil
        )
        let signature = "synced-signature"
        let localCoordinates = [
            CLLocationCoordinate2D(latitude: 52.52, longitude: 13.40),
            CLLocationCoordinate2D(latitude: 52.521, longitude: 13.401),
        ]
        let syncedCoordinates = [
            CLLocationCoordinate2D(latitude: 52.52, longitude: 13.40),
            CLLocationCoordinate2D(latitude: 52.5205, longitude: 13.402),
            CLLocationCoordinate2D(latitude: 52.521, longitude: 13.401),
        ]
        segment.storeCachedRouteCoordinates(localCoordinates, signature: signature)
        segment.routeCacheSignature = signature
        segment.routeCacheCoordinatesData = RouteCoordinateStorage.encode(syncedCoordinates)

        let resolved = segment.cachedRouteCoordinates(for: signature)
        XCTAssertEqual(resolved?.count, syncedCoordinates.count)
        XCTAssertEqual(resolved?[1].longitude, syncedCoordinates[1].longitude)
    }

    func testMatchedRouteSynchronizesMoveDistanceWithDisplayedCoordinates() async {
        let displayedCoordinates = [
            CLLocationCoordinate2D(latitude: 53.481587, longitude: 9.695481),
            CLLocationCoordinate2D(latitude: 53.482779, longitude: 9.684570),
            CLLocationCoordinate2D(latitude: 53.480376, longitude: 9.687597),
        ]
        let segment = MoveSegment(
            dedupeKey: "displayed-route-distance",
            startDate: Date(timeIntervalSince1970: 1_789_195_419),
            endDate: Date(timeIntervalSince1970: 1_789_195_547),
            transportMode: .automotive,
            distanceMeters: 539,
            stepCount: nil
        )
        segment.storeManualRouteCoordinates(displayedCoordinates)

        let matchedCoordinates = await RoadRouteMatcher.matchedCoordinates(for: segment)

        XCTAssertEqual(matchedCoordinates.count, displayedCoordinates.count)
        XCTAssertEqual(
            segment.distanceMeters,
            routeDistance(for: matchedCoordinates),
            accuracy: 0.01
        )
        XCTAssertEqual(segment.distanceMeters, 1_071, accuracy: 1)
    }

    func testPlaneArcBendsAboveShadowInNorthernHemisphere() {
        let start = CLLocationCoordinate2D(latitude: 37.6213, longitude: -122.3790)
        let end = CLLocationCoordinate2D(latitude: 40.6413, longitude: -73.7781)
        let shadowMidLatitude = (start.latitude + end.latitude) / 2

        let arc = PlaneRouteGeometry.arcCoordinates(from: [start, end])
        XCTAssertGreaterThan(arc.count, 2)

        guard let arcMidPoint = arc[safe: arc.count / 2] else {
            XCTFail("Expected a midpoint in the generated arc")
            return
        }

        XCTAssertGreaterThan(arcMidPoint.latitude, shadowMidLatitude)
    }

    func testPlaneArcBendsBelowShadowInSouthernHemisphere() {
        let start = CLLocationCoordinate2D(latitude: -33.9399, longitude: 151.1753)
        let end = CLLocationCoordinate2D(latitude: -37.6733, longitude: 144.8430)
        let shadowMidLatitude = (start.latitude + end.latitude) / 2

        let arc = PlaneRouteGeometry.arcCoordinates(from: [start, end])
        XCTAssertGreaterThan(arc.count, 2)

        guard let arcMidPoint = arc[safe: arc.count / 2] else {
            XCTFail("Expected a midpoint in the generated arc")
            return
        }

        XCTAssertLessThan(arcMidPoint.latitude, shadowMidLatitude)
    }

    func testMotionOnlyWalksMergeShortPausesAndSkipRecordedMoves() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func interval(_ start: Double, _ minutes: Double, _ mode: TransportMode, confidence: Int = 3) -> MotionActivityInterval {
            MotionActivityInterval(
                startDate: base.addingTimeInterval(start * 60),
                endDate: base.addingTimeInterval((start + minutes) * 60), mode: mode, confidence: confidence
            )
        }
        let intervals = [
            interval(0, 3, .walking), interval(3, 2, .stationary), interval(5, 4, .walking),   // one walk, 0–9 min
            interval(60, 6, .cycling, confidence: 1),                                          // too uncertain
            interval(120, 5, .walking),                                                        // covered by a move
            interval(200, 4, .running), interval(204, 1, .walking),                            // mostly running
        ]
        let covered = [DateInterval(start: base.addingTimeInterval(118 * 60), end: base.addingTimeInterval(126 * 60))]
        let episodes = MotionOnlyWalks.candidates(from: intervals, excluding: covered)

        XCTAssertEqual(episodes.map(\.mode), [.walking, .running])
        XCTAssertEqual(episodes[0].start, base)
        XCTAssertEqual(episodes[0].end, base.addingTimeInterval(9 * 60))
    }

    func testRefreshKeepsMotionOnlyWalksUntilARecordedMoveReplacesThem() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func walk(_ minute: Double) -> TimelineMoveSnapshot {
            let start = base.addingTimeInterval(minute * 60)
            return TimelineMoveSnapshot(
                motionOnly: MotionOnlyEpisode(start: start, end: start.addingTimeInterval(600), mode: .walking),
                deviceIdentifier: "phone", dayKey: "2027-01-15"
            )
        }
        let walks = [walk(0), walk(60)]

        XCTAssertEqual(MotionOnlyWalks.stillUnexplained(walks, by: []).map(\.id), walks.map(\.id))
        XCTAssertEqual(MotionOnlyWalks.stillUnexplained(walks, by: [walk(65)]).map(\.id), [walks[0].id])
    }

    func testMotionOnlyWalksAreSavedOnceUntilARecordedMoveExplainsThem() throws {
        let now = Date(timeIntervalSince1970: 1_800_057_000)
        func walk(_ hoursAgo: Double) -> MotionOnlyEpisode {
            let start = now.addingTimeInterval(-hoursAgo * 3_600)
            return MotionOnlyEpisode(start: start, end: start.addingTimeInterval(600), mode: .walking,
                                     distanceMeters: 700, stepCount: 900)
        }
        // The latest walk may still be growing; the oldest was handled before.
        let settled = MotionOnlyWalks.settled([walk(30), walk(3), walk(0.5)], after: walk(20).start, now: now)
        XCTAssertEqual(settled.episodes, [walk(3)])
        XCTAssertEqual(settled.through, now.addingTimeInterval(-3_600))

        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let interval = DateInterval(start: now.addingTimeInterval(-86_400), end: now)
        try repository.updateMotionOnlyWalks(in: interval, adding: settled.episodes)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 0, "No day is created for a walk")

        context.insert(DayTimeline(dayStart: Calendar.current.startOfDay(for: walk(3).start)))
        try repository.updateMotionOnlyWalks(in: interval, adding: settled.episodes)
        try repository.updateMotionOnlyWalks(in: interval, adding: settled.episodes)
        let saved = try XCTUnwrap(context.fetch(FetchDescriptor<MoveSegment>()).first)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
        XCTAssertEqual(saved.id, MotionOnlyWalks.identifier(for: walk(3).start), "The row keeps its identity")
        XCTAssertTrue(saved.isMotionOnlyRoundTrip)
        XCTAssertEqual(saved.stepCount, 900)
        XCTAssertNotNil(saved.dayTimeline)

        let workout = MoveSegment(dedupeKey: "workout", startDate: walk(3).start.addingTimeInterval(60),
                                  endDate: walk(3).end, transportMode: .walking, distanceMeters: 650, stepCount: nil)
        workout.deviceIdentifier = saved.deviceIdentifier
        context.insert(workout)
        try repository.updateMotionOnlyWalks(in: interval, adding: [])
        XCTAssertEqual(try context.fetch(FetchDescriptor<MoveSegment>()).map(\.dedupeKey), ["workout"])
    }

    func testMotionOnlyWalkNeedsDistanceOrTimeAndRowsCannotBeOpened() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var short = MotionOnlyEpisode(start: start, end: start.addingTimeInterval(240), mode: .walking)
        XCTAssertFalse(MotionOnlyWalks.isWorthShowing(short))
        short.distanceMeters = 80
        XCTAssertFalse(MotionOnlyWalks.isWorthShowing(short))
        short.distanceMeters = 900
        XCTAssertTrue(MotionOnlyWalks.isWorthShowing(short))
        let longWithoutDistance = MotionOnlyEpisode(start: start, end: start.addingTimeInterval(600), mode: .walking)
        XCTAssertTrue(MotionOnlyWalks.isWorthShowing(longWithoutDistance))

        let snapshot = TimelineMoveSnapshot(motionOnly: short, deviceIdentifier: "phone", dayKey: "2026-12-21")
        XCTAssertTrue(snapshot.isMotionOnly)
        XCTAssertEqual(snapshot.id, MotionOnlyWalks.identifier(for: start))
        let entry = TimelineEntry.move(snapshot)
        XCTAssertFalse(entry.isDeletable)
        let row = TimelineRowPresentation(entry: entry)
        XCTAssertEqual(row.titleText, "Walking, location unknown")
    }

    func testOnlyStraightLinesBetweenRecordedPointsAreDashed() {
        func point(_ north: Double, _ east: Double = 0) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: 52 + north / 111_320, longitude: 13 + east / 68_500)
        }
        let recorded = [point(0), point(1_000), point(2_000), point(2_100)]
        // The first kilometre follows a street, the second is unknown, the last 100 m are short.
        let route = [point(0), point(500, 300), point(1_000), point(2_000), point(2_100)]
        let hops = EstimatedRouteSections.hops(in: route, recorded: recorded)
        XCTAssertEqual(hops, [2])

        let drawn = RenderedRoute(id: "a", coordinates: route, usesHighAccuracyRouteTracking: false,
                                  usesHealthWorkoutRoute: false, transportMode: .walking, estimatedHops: hops)
        XCTAssertEqual(drawn.coordinateSegments.map(\.count), [3, 2])
        XCTAssertEqual(drawn.estimatedCoordinateSegments.map(\.count), [2])
        XCTAssertTrue(EstimatedRouteSections.hops(in: route, recorded: []).isEmpty, "Imported routes are given")

        let flight = RenderedRoute(id: "b", coordinates: route, usesHighAccuracyRouteTracking: true,
                                   usesHealthWorkoutRoute: false, transportMode: .plane, estimatedHops: hops)
        XCTAssertTrue(flight.estimatedCoordinateSegments.isEmpty)
    }

    func testSparseFlightIsDrawnAsArcOverItsShadow() {
        let route = RenderedRoute(
            id: "sparse-flight",
            coordinates: [
                CLLocationCoordinate2D(latitude: 53.633, longitude: 10.003),
                CLLocationCoordinate2D(latitude: 53.630, longitude: 10.006),
                CLLocationCoordinate2D(latitude: 48.354, longitude: 11.799),
            ],
            usesHighAccuracyRouteTracking: false,
            usesHealthWorkoutRoute: false,
            transportMode: .plane
        )

        XCTAssertGreaterThan(route.coordinates.count, 20)
        XCTAssertEqual(route.shadowCoordinates.count, 2)
    }

    func testDetailedPlaneRouteDoesNotAddSyntheticShadow() {
        let coordinates = [
            CLLocationCoordinate2D(latitude: 21.30645, longitude: -157.91229),
            CLLocationCoordinate2D(latitude: -17.75539, longitude: 177.44338),
        ]
        let route = RenderedRoute(
            id: "imported-flight",
            coordinates: coordinates,
            usesHighAccuracyRouteTracking: true,
            usesHealthWorkoutRoute: false,
            transportMode: .plane
        )

        XCTAssertTrue(route.shadowCoordinates.isEmpty)
        XCTAssertEqual(route.coordinates.count, 2)
    }

    func testDetailedRouteIsSplitAtTheAntimeridian() {
        let coordinates = [
            CLLocationCoordinate2D(latitude: 10, longitude: -170),
            CLLocationCoordinate2D(latitude: 11, longitude: -174),
            CLLocationCoordinate2D(latitude: 12, longitude: 178),
            CLLocationCoordinate2D(latitude: 13, longitude: 174),
        ]

        let segments = RouteCoordinateOps.mapPolylineSegments(coordinates)

        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].map(\.longitude), [-170, -174])
        XCTAssertEqual(segments[1].map(\.longitude), [178, 174])
    }

    func testMapRegionUsesShortArcAcrossAntimeridian() {
        let region = MapRegionFactory.region(for: [
            CLLocationCoordinate2D(latitude: 35.4, longitude: -176.3),
            CLLocationCoordinate2D(latitude: 61.8, longitude: 178.1),
        ])

        XCTAssertLessThan(region.span.longitudeDelta, 10)
        XCTAssertLessThanOrEqual(region.span.latitudeDelta, 179)
        XCTAssertGreaterThan(abs(region.center.longitude), 170)
    }

    func testMapRegionClampsGlobalSpanToMapKitLimits() {
        let region = MapRegionFactory.region(for: stride(from: -180.0, through: 180.0, by: 30).map {
            CLLocationCoordinate2D(latitude: $0 / 2, longitude: $0)
        })

        XCTAssertLessThan(region.span.longitudeDelta, 360)
        XCTAssertLessThan(region.span.latitudeDelta, 180)
    }

    func testFlightDesignatorsAreInferredAsPlaneRoutes() {
        XCTAssertEqual(inferTransportMode(from: "OZ610-2276b3db.kml"), .plane)
        XCTAssertEqual(inferTransportMode(from: "FJI821.gpx"), .plane)
        XCTAssertEqual(inferTransportMode(from: "FlightAware_VOZ176_NFFN_YBBN_20200324.kml"), .plane)
    }

    func testGXTrackPreservesDetailedFlightCoordinatesAndTimes() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2" xmlns:gx="http://www.google.com/kml/ext/2.2">
          <Document><name>VOZ176</name><Placemark><gx:Track>
            <when>2020-03-24T03:53:11Z</when>
            <when>2020-03-24T03:53:27Z</when>
            <gx:coord>177.42361 -17.77998 343</gx:coord>
            <gx:coord>177.41479 -17.79149 503</gx:coord>
          </gx:Track></Placemark></Document>
        </kml>
        """

        let tracks = try XMLRouteTrackParser.parse(data: Data(xml.utf8), fileName: "route.kml")
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(track.transportMode, .plane)
        XCTAssertEqual(track.locations.count, 2)
        XCTAssertTrue(track.hasOriginalTimestamps)
        XCTAssertEqual(track.locations[0].coordinate.longitude, 177.42361, accuracy: 0.000_001)
        XCTAssertEqual(track.locations[1].timestamp.timeIntervalSince(track.locations[0].timestamp), 16, accuracy: 0.01)
    }

    func testTimestampedKMLPointsAreCombinedWithoutDuplicatingRouteLines() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2"><Document><name>OZ610/AAR610</name>
          <Placemark><TimeStamp><when>2019-10-13T23:12:36Z</when></TimeStamp>
            <Point><coordinates>132.111023,29.151152,10965.18</coordinates></Point></Placemark>
          <Placemark><TimeStamp><when>2019-10-13T23:13:36Z</when></TimeStamp>
            <Point><coordinates>132.023026,29.257849,10965.18</coordinates></Point></Placemark>
          <Placemark><LineString><coordinates>
            132.111023,29.151152,10965.18 132.023026,29.257849,10965.18
          </coordinates></LineString></Placemark>
        </Document></kml>
        """

        let tracks = try XMLRouteTrackParser.parse(data: Data(xml.utf8), fileName: "route.kml")
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertEqual(track.transportMode, .plane)
        XCTAssertEqual(track.locations.count, 2)
        XCTAssertTrue(track.hasOriginalTimestamps)
        XCTAssertEqual(track.locations[1].timestamp.timeIntervalSince(track.locations[0].timestamp), 60, accuracy: 0.01)
    }

    func testKMLPointTimestampsCanBeReadFromPlacemarkNames() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2"><Document>
          <Placemark><name>2019-10-15 07:08:59 UTC</name>
            <Point><coordinates>140.38298,35.76150,0</coordinates></Point></Placemark>
          <Placemark><name>2019-10-15 07:09:59 UTC</name>
            <Point><coordinates>140.38384,35.76194,0</coordinates></Point></Placemark>
        </Document></kml>
        """

        let tracks = try XMLRouteTrackParser.parse(data: Data(xml.utf8), fileName: "UA804.kml")
        let track = try XCTUnwrap(tracks.first)
        XCTAssertTrue(track.hasOriginalTimestamps)
        XCTAssertEqual(track.locations.count, 2)
        XCTAssertEqual(track.locations[1].timestamp.timeIntervalSince(track.locations[0].timestamp), 60, accuracy: 0.01)
    }

    func testKMLTimestampAfterPointStillAppliesToThatPlacemark() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2"><Document>
          <Placemark><Point><coordinates>140.38298,35.76150,0</coordinates></Point>
            <TimeStamp><when>2019-10-15T07:08:59+00:00</when></TimeStamp></Placemark>
          <Placemark><Point><coordinates>140.38384,35.76194,0</coordinates></Point>
            <TimeStamp><when>2019-10-15T07:09:59+00:00</when></TimeStamp></Placemark>
        </Document></kml>
        """

        let tracks = try XMLRouteTrackParser.parse(data: Data(xml.utf8), fileName: "UA804.kml")
        let track = try XCTUnwrap(tracks.first)
        XCTAssertTrue(track.hasOriginalTimestamps)
        XCTAssertEqual(track.locations[1].timestamp.timeIntervalSince(track.locations[0].timestamp), 60, accuracy: 0.01)
    }

    func testGPXSingleSegmentIsSplitIntoMovesAroundAVisitGap() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx xmlns="http://www.topografix.com/GPX/1/1"><trk><trkseg>
          <trkpt lat="53.50749" lon="9.72955"><time>2026-09-07T05:20:54Z</time></trkpt>
          <trkpt lat="53.53766" lon="9.86435"><time>2026-09-07T05:40:56Z</time></trkpt>
          <trkpt lat="53.53525" lon="9.85789"><time>2026-09-07T10:09:53Z</time></trkpt>
          <trkpt lat="53.50407" lon="9.72819"><time>2026-09-07T10:29:54Z</time></trkpt>
        </trkseg></trk></gpx>
        """

        let tracks = try XMLRouteTrackParser.parse(data: Data(xml.utf8), fileName: "commute.gpx")

        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks.map(\.locations.count), [2, 2])
        XCTAssertFalse(tracks[0].startsAfterVisitGap)
        XCTAssertTrue(tracks[1].startsAfterVisitGap)
        XCTAssertTrue(tracks.allSatisfy(\.hasOriginalTimestamps))
    }

    func testUntimestampedKMLLineIsMarkedUnsafeForTimelineImport() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2"><Document>
          <Placemark><LineString><coordinates>
            140.38298,35.76150,0 140.38384,35.76194,0
          </coordinates></LineString></Placemark>
        </Document></kml>
        """

        let tracks = try XMLRouteTrackParser.parse(data: Data(xml.utf8), fileName: "flight.kml")
        let track = try XCTUnwrap(tracks.first)
        XCTAssertFalse(track.hasOriginalTimestamps)
    }

    func testRemovingImportedRouteAlsoRemovesGeneratedPlacesAndEmptyDay() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let locations = [
            makeLocation(latitude: 35.76150, longitude: 140.38298, speed: 100, timestamp: start),
            makeLocation(latitude: 35.76035, longitude: 140.38342, speed: 100, timestamp: start.addingTimeInterval(60)),
            makeLocation(latitude: 35.75865, longitude: 140.38467, speed: 100, timestamp: start.addingTimeInterval(120)),
        ]

        _ = try repository.importRouteTrack(
            locations: locations,
            source: .fileRouteImport,
            transportMode: .plane,
            resolvePlaceNames: false
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocationSample>()), 3)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<VisitPlace>()), 2)
        XCTAssertTrue(try XCTUnwrap(context.fetch(FetchDescriptor<DayTimeline>()).first).hasImportedRouteData)
        let importedSamples = try context.fetch(FetchDescriptor<LocationSample>())
        let importedMoves = try context.fetch(FetchDescriptor<MoveSegment>())
        let importedMoveID = try XCTUnwrap(importedMoves.first?.persistentModelID)
        XCTAssertTrue(importedSamples.allSatisfy {
            $0.moveSegment?.persistentModelID == importedMoveID
        })

        let manager = ImportedRouteDataManager(modelContext: context)
        try manager.remove(using: ImportedRouteDataFilter())

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocationSample>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<VisitPlace>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<DayTimeline>()), 0)
    }

    func testImportedRouteKeepsPhoneSamplesAsFallbackRoute() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let start = Date(timeIntervalSince1970: 1_710_100_000)
        let locations = [
            makeLocation(latitude: 52.5200, longitude: 13.4050, speed: 4, timestamp: start),
            makeLocation(latitude: 52.5210, longitude: 13.4070, speed: 4, timestamp: start.addingTimeInterval(60)),
            makeLocation(latitude: 52.5220, longitude: 13.4090, speed: 4, timestamp: start.addingTimeInterval(120)),
        ]

        _ = try repository.importRouteTrack(
            locations: locations,
            source: .significantChange,
            transportMode: .walking,
            resolvePlaceNames: false
        )
        let importedMove = try XCTUnwrap(repository.importRouteTrack(
            locations: locations,
            source: .fileRouteImport,
            transportMode: .walking,
            resolvePlaceNames: false
        ))

        XCTAssertEqual(importedMove.samples.filter { $0.source == .significantChange }.count, locations.count)
        XCTAssertEqual(importedMove.samples.filter { $0.source == .fileRouteImport }.count, locations.count)
        XCTAssertEqual(importedMove.samples.preferredRouteDisplaySamples.count, locations.count)
        XCTAssertTrue(importedMove.usesHighAccuracyRouteTracking)
        XCTAssertEqual(RouteFileImportConfiguration().existingDataPolicy, .keepExistingData)
    }

    func testInvalidImportedTrackDoesNotCreateIndependentSamplesOrVisits() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let location = makeLocation(
            latitude: 35.76150,
            longitude: 140.38298,
            speed: 0,
            timestamp: Date(timeIntervalSince1970: 1_710_000_000)
        )

        let move = try repository.importRouteTrack(
            locations: [location],
            source: .fileRouteImport,
            transportMode: .unknown,
            resolvePlaceNames: false
        )

        XCTAssertNil(move)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocationSample>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<VisitPlace>()), 0)
    }

    func testConsecutiveImportedTracksShareTheVisitBetweenMoves() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let repository = SwiftDataTimelineRepository(modelContext: context)
        let start = Date(timeIntervalSince1970: 1_789_000_000)
        let outbound = [
            makeLocation(latitude: 53.50749, longitude: 9.72955, speed: 8, timestamp: start),
            makeLocation(latitude: 53.53766, longitude: 9.86435, speed: 8, timestamp: start.addingTimeInterval(20 * 60)),
        ]
        let returnStart = start.addingTimeInterval(5 * 60 * 60)
        let inbound = [
            makeLocation(latitude: 53.53525, longitude: 9.85789, speed: 8, timestamp: returnStart),
            makeLocation(latitude: 53.50407, longitude: 9.72819, speed: 8, timestamp: returnStart.addingTimeInterval(20 * 60)),
        ]

        let firstMove = try XCTUnwrap(repository.importRouteTrack(
            locations: outbound,
            source: .fileRouteImport,
            transportMode: .automotive,
            resolvePlaceNames: false
        ))
        let sharedVisit = try XCTUnwrap(firstMove.endPlace)
        let secondMove = try XCTUnwrap(repository.importRouteTrack(
            locations: inbound,
            source: .fileRouteImport,
            transportMode: .automotive,
            resolvePlaceNames: false,
            continuingFrom: sharedVisit
        ))

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocationSample>()), 4)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<VisitPlace>()), 3)
        XCTAssertEqual(firstMove.endPlace?.persistentModelID, secondMove.startPlace?.persistentModelID)
        XCTAssertEqual(sharedVisit.arrivalDate, outbound.last?.timestamp)
        XCTAssertEqual(sharedVisit.departureDate, inbound.first?.timestamp)
    }

    func testMoveRouteCacheSignatureIsStableForTheSameCoordinates() {
        let segment = MoveSegment(
            dedupeKey: "move-signature",
            startDate: Date(timeIntervalSince1970: 1_710_000_000),
            endDate: Date(timeIntervalSince1970: 1_710_000_900),
            transportMode: .walking,
            distanceMeters: 1200,
            stepCount: 1400
        )
        let fallback = [
            CLLocationCoordinate2D(latitude: 52.520008, longitude: 13.404954),
            CLLocationCoordinate2D(latitude: 52.521008, longitude: 13.405954),
        ]

        let first = MoveRouteGeometry.cacheSignature(for: segment, fallback: fallback)
        let second = MoveRouteGeometry.cacheSignature(for: segment, fallback: fallback)

        XCTAssertEqual(first, second)

        let changedFallback = [
            CLLocationCoordinate2D(latitude: 52.520008, longitude: 13.404954),
            CLLocationCoordinate2D(latitude: 52.522008, longitude: 13.406954),
        ]

        XCTAssertNotEqual(first, MoveRouteGeometry.cacheSignature(for: segment, fallback: changedFallback))
    }

    func testRoadRouteAnchorsKeepIntermediatePointsForShortRoutes() {
        let coordinates = [
            CLLocationCoordinate2D(latitude: 52.520000, longitude: 13.405000),
            CLLocationCoordinate2D(latitude: 52.521000, longitude: 13.406000),
            CLLocationCoordinate2D(latitude: 52.522000, longitude: 13.407000),
            CLLocationCoordinate2D(latitude: 52.523000, longitude: 13.408000),
            CLLocationCoordinate2D(latitude: 52.524000, longitude: 13.409000),
        ]

        let anchors = RoadRouteMatcher.routeAnchors(for: coordinates, transportMode: .automotive)

        XCTAssertEqual(anchors.first?.latitude, coordinates.first?.latitude)
        XCTAssertEqual(anchors.last?.latitude, coordinates.last?.latitude)
        XCTAssertTrue(
            anchors.dropFirst().dropLast().contains { anchor in
                coordinates.dropFirst().dropLast().contains { coordinate in
                    anchor.latitude == coordinate.latitude && anchor.longitude == coordinate.longitude
                }
            },
            "Expected route matching anchors to include intermediate route points."
        )
    }

    /// Meters east and north of a fixed point.
    private nonisolated func gridPoint(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: north / 111_195, longitude: 10 + east / 111_195)
    }

    func testRouteFollowsEveryRecordedPoint() async {
        // The map prefers going straight along the river; the trip went over the hill.
        let bends = [(0.0, 0.0), (1_000, 600), (2_000, 1_200), (3_000, 1_500), (4_000, 1_200), (5_000, 600),
                     (6_000, 0), (7_000, 0), (8_000, 0), (9_000, 0)].map { gridPoint($0.0, $0.1) }
        let route = await RecordedPathRouting.route(through: bends, transportMode: .automotive) { [[$0, $1]] }
        XCTAssertTrue(route.isComplete)
        for point in bends {
            XCTAssertLessThanOrEqual(RouteMatchPlausibility.minimumDistance(from: point, to: route.coordinates),
                                     RecordedPathRouting.tolerance(for: .automotive))
        }

        // One request is enough when the way there passes all points.
        let asked = OSAllocatedUnfairLock(initialState: 0)
        _ = await RecordedPathRouting.route(through: Array(bends.suffix(4)), transportMode: .automotive) {
            asked.withLock { $0 += 1 }
            return [[$0, $1]]
        }
        XCTAssertEqual(asked.withLock { $0 }, 1)
    }

    func testRoundTripIsRoutedThroughItsFarthestPoint() async {
        let loop = [gridPoint(0, 0), gridPoint(500, 0), gridPoint(1_000, 0), gridPoint(500, 10), gridPoint(0, 5)]
        let route = await RecordedPathRouting.route(through: loop, transportMode: .walking) { [[$0, $1]] }
        XCTAssertEqual(routeDistance(for: route.coordinates), 2_000, accuracy: 50)
    }

    func testOneUnansweredSectionKeepsTheOthersMatched() async {
        // The street bends 60 m aside; the second half of the trip gets no answer.
        let points = [gridPoint(0, 0), gridPoint(1_000, 0), gridPoint(1_000, 1_000)]
        let corner = gridPoint(500, 60)
        let route = await RecordedPathRouting.route(through: points, transportMode: .automotive) { start, end in
            if end.latitude > 0.001 { return start.longitude > 10.001 ? nil : [[start, end]] }
            return [[start, corner, end]]
        }
        XCTAssertFalse(route.isComplete, "The missing section is asked for again")
        XCTAssertTrue(route.coordinates.contains { $0.latitude == corner.latitude && $0.longitude == corner.longitude })
        XCTAssertEqual(route.coordinates.last?.latitude, points[2].latitude)
    }

    func testRouteKeepsTheRecordedLineWhereTheMapOnlyKnowsADetour() async {
        let points = [gridPoint(0, 0), gridPoint(300, 0)]
        let detour = [points[0], gridPoint(0, 800), gridPoint(300, 800), points[1]]
        let kept = await RecordedPathRouting.route(through: points, transportMode: .walking) { _, _ in [detour] }
        XCTAssertEqual(kept.coordinates.count, 2)
        let placed = await RecordedPathRouting.route(through: points, transportMode: .walking, visitsEveryPoint: true) { _, _ in [detour] }
        XCTAssertEqual(placed.coordinates.count, 4, "Points placed by hand are followed as asked")
    }

    func testTrackedPartsKeepTheirShape() async {
        let points = [gridPoint(0, 0), gridPoint(20, 10), gridPoint(40, 0), gridPoint(400, 0), gridPoint(420, 10)]
        let bend = gridPoint(200, 30)
        let route = await RecordedPathRouting.route(through: points, transportMode: .walking, gapDistance: 50) {
            [[$0, bend, $1]]
        }
        XCTAssertEqual(route.coordinates.count, 6)
        XCTAssertTrue(route.isComplete)
    }

    func testRouteMatchRejectsAStreetRouteThatIsMuchLongerThanTheRecordedTrack() {
        let recorded = [
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1100, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1200, longitude: 11.5000),
        ]
        let detour = [
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.5500),
            CLLocationCoordinate2D(latitude: 48.1200, longitude: 11.5500),
            CLLocationCoordinate2D(latitude: 48.1200, longitude: 11.5000),
        ]

        XCTAssertFalse(
            RouteMatchPlausibility.isAcceptable(
                detour,
                comparedTo: recorded,
                transportMode: .automotive
            )
        )
    }

    func testRouteMatchAcceptsHamburgHarbourDetourForSparseAutomotiveSamples() {
        let recorded = [
            CLLocationCoordinate2D(latitude: 53.454711, longitude: 10.005495),
            CLLocationCoordinate2D(latitude: 53.456483, longitude: 9.998037),
            CLLocationCoordinate2D(latitude: 53.469600, longitude: 9.962907),
            CLLocationCoordinate2D(latitude: 53.477734, longitude: 9.926796),
            CLLocationCoordinate2D(latitude: 53.500552, longitude: 9.910364),
            CLLocationCoordinate2D(latitude: 53.516257, longitude: 9.894392),
            CLLocationCoordinate2D(latitude: 53.534548, longitude: 9.875896),
            CLLocationCoordinate2D(latitude: 53.536387, longitude: 9.867895),
        ]
        var matched = recorded
        matched.insert(
            CLLocationCoordinate2D(latitude: 53.477734, longitude: 9.985000),
            at: 4
        )
        matched.insert(
            CLLocationCoordinate2D(latitude: 53.500552, longitude: 9.985000),
            at: 5
        )

        XCTAssertGreaterThan(routeDistance(for: matched), routeDistance(for: recorded) * 1.5)
        XCTAssertTrue(
            RouteMatchPlausibility.isAcceptable(
                matched,
                comparedTo: recorded,
                transportMode: .automotive
            )
        )
    }

    func testRouteMatchRejectsAHighwayRouteFarFromRecordedIntermediatePoints() {
        let recorded = [
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1500, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.6000),
        ]
        let endpointRoute = [
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.6000),
        ]

        XCTAssertFalse(
            RouteMatchPlausibility.isAcceptable(
                endpointRoute,
                comparedTo: recorded,
                transportMode: .automotive
            )
        )
    }

    func testRouteMatchAcceptsAStreetRouteCloseToRecordedPoints() {
        let recorded = [
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1100, longitude: 11.5100),
            CLLocationCoordinate2D(latitude: 48.1200, longitude: 11.5200),
        ]
        let matched = [
            CLLocationCoordinate2D(latitude: 48.1000, longitude: 11.5000),
            CLLocationCoordinate2D(latitude: 48.1105, longitude: 11.5105),
            CLLocationCoordinate2D(latitude: 48.1200, longitude: 11.5200),
        ]

        XCTAssertTrue(
            RouteMatchPlausibility.isAcceptable(
                matched,
                comparedTo: recorded,
                transportMode: .automotive
            )
        )
    }

    func testTemporaryRouteTrackingEndOfDayFallsBackToTheStartOfTomorrow() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let start = Date(timeIntervalSince1970: 1_710_000_000)
        guard let expectedEnd = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start)) else {
            XCTFail("Expected a valid end-of-day boundary")
            return
        }

        XCTAssertEqual(
            TemporaryRouteTrackingDuration.endOfDay.endDate(from: start, calendar: calendar),
            expectedEnd
        )
    }

    func testMoveUpsertIsIdempotentForSameEndpointsAndTimeWindow() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let startDate = Date(timeIntervalSince1970: 1_710_000_000)
        let endDate = startDate.addingTimeInterval(900)

        let startPlace = VisitPlace(
            arrivalDate: startDate.addingTimeInterval(-300),
            departureDate: startDate,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 25
        )
        let endPlace = VisitPlace(
            arrivalDate: endDate,
            departureDate: nil,
            latitude: 52.5300,
            longitude: 13.4100,
            horizontalAccuracy: 25
        )

        let sampleLocation = makeLocation(
            latitude: 52.5250,
            longitude: 13.4075,
            speed: 4.0,
            timestamp: startDate.addingTimeInterval(450)
        )
        let samples = try repository.appendSamples(from: [sampleLocation], source: .significantChange)

        _ = try repository.upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: startDate,
            endDate: endDate,
            transportMode: .cycling,
            distanceMeters: 1200,
            stepCount: 1400,
            samples: samples
        )

        _ = try repository.upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: startDate,
            endDate: endDate,
            transportMode: .cycling,
            distanceMeters: 1200,
            stepCount: 1400,
            samples: samples
        )

        let verificationContext = ModelContext(container)
        let descriptor = FetchDescriptor<MoveSegment>()
        let moves = try verificationContext.fetch(descriptor)

        XCTAssertEqual(moves.count, 1)
    }

    func testClassifierRetainsSeptemberAutomotiveEstimateWhenMotionUnavailable() async {
        let classifier = CoreMotionTransportClassifier()

        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let end = start.addingTimeInterval(180)

        let locations = [
            makeLocation(latitude: 52.5200, longitude: 13.4050, speed: 12.5, timestamp: start),
            makeLocation(latitude: 52.5250, longitude: 13.4100, speed: 14.0, timestamp: start.addingTimeInterval(90)),
            makeLocation(latitude: 52.5300, longitude: 13.4150, speed: 13.5, timestamp: end),
        ]

        let mode = await classifier.classifyTransport(start: start, end: end, locations: locations)
        XCTAssertEqual(mode, .automotive)
    }

    func testFortWayneFoxIslandSparseAndDenseEvidenceRemainDistinct() {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let sparse = [
            LocationSample(location: makeLocation(latitude: 41.0793, longitude: -85.1394, speed: -1, timestamp: start), source: .significantChange, dedupeKey: "sparse-a"),
            LocationSample(location: makeLocation(latitude: 41.0800, longitude: -85.1370, speed: -1, timestamp: start.addingTimeInterval(3_600)), source: .significantChange, dedupeKey: "sparse-b")
        ]
        let dense = (0..<24).map { index in
            LocationSample(
                location: makeLocation(
                    latitude: 41.0793 + Double(index) * 0.0001,
                    longitude: -85.1394 + sin(Double(index) / 3) * 0.001,
                    speed: 1.3,
                    timestamp: start.addingTimeInterval(Double(index) * 60)
                ),
                source: .routeTracking,
                dedupeKey: "dense-\(index)"
            )
        }
        let move = MoveSegment(
            dedupeKey: "fox-island-synthetic",
            startDate: start,
            endDate: start.addingTimeInterval(23 * 60),
            transportMode: .walking,
            distanceMeters: 1_500,
            stepCount: nil
        )
        move.startPlace = VisitPlace(
            arrivalDate: start,
            departureDate: start,
            latitude: 41.0793,
            longitude: -85.1394,
            horizontalAccuracy: 5
        )
        move.endPlace = VisitPlace(
            arrivalDate: start.addingTimeInterval(23 * 60),
            departureDate: nil,
            latitude: 41.0816,
            longitude: -85.1394 + sin(23.0 / 3) * 0.001,
            horizontalAccuracy: 5
        )

        let sparseGeometry = MoveRouteGeometry.rawCoordinates(for: move, samples: sparse, usesHealthWorkoutRoute: false)
        let denseGeometry = MoveRouteGeometry.rawCoordinates(for: move, samples: dense, usesHealthWorkoutRoute: false)

        XCTAssertGreaterThanOrEqual(sparseGeometry.count, 2, "Sparse endpoint anchors remain available for plausible reconstruction.")
        XCTAssertGreaterThan(denseGeometry.count, sparseGeometry.count)
        XCTAssertEqual(denseGeometry.count, dense.count, "Recorded routeTracking geometry must remain the displayed source; coincident visit anchors are deduplicated.")
        XCTAssertTrue(dense.allSatisfy { $0.source == .routeTracking }, "Observed OS anchors retain their source provenance.")
    }

    func testRawLocationFixModeKeepsOSFixesAndSavedMoveRoutesSeparate() {
        let time = Date(timeIntervalSince1970: 1_710_000_000)
        let samples = [
            LocationSample(location: makeLocation(latitude: 41.1, longitude: -85.1, speed: 1, timestamp: time.addingTimeInterval(20)), source: .routeTracking, dedupeKey: "later"),
            LocationSample(location: makeLocation(latitude: 41.0, longitude: -85.0, speed: -1, timestamp: time), source: .significantChange, dedupeKey: "earlier"),
            LocationSample(location: makeLocation(latitude: 41.2, longitude: -85.2, speed: 1, timestamp: time.addingTimeInterval(10)), source: .fileRouteImport, dedupeKey: "imported")
        ]

        let fixes = RawLocationFixPresentation.orderedOSFixes(from: samples)

        XCTAssertEqual(fixes.map(\.dedupeKey), ["earlier", "later"])
        XCTAssertEqual(fixes.map(\.coordinate.latitude), [41.0, 41.1])
        XCTAssertFalse(RawLocationFixPresentation.drawsConnectingGeometry(in: .rawOSLocationFixes))
        XCTAssertTrue(RawLocationFixPresentation.showsSavedMoveRoutes(in: .rawOSLocationFixes))
        XCTAssertTrue(RawLocationFixPresentation.showsSavedMoveRoutes(in: .reconstructed))
        XCTAssertFalse(RawLocationFixPresentation.schedulesRouteMatching(in: .rawOSLocationFixes))
        XCTAssertTrue(RawLocationFixPresentation.drawsConnectingGeometry(in: .reconstructed))
        XCTAssertTrue(RawLocationFixPresentation.schedulesRouteMatching(in: .reconstructed))
    }

    func testMappedMoveRouteColorsUseTransportSpecificPalette() {
        XCTAssertEqual(MovesPalette.transportColorAssetName(for: .walking), "MovesTransportWalking")
        XCTAssertEqual(MovesPalette.transportColorAssetName(for: .cycling), "MovesTransportCycling")
        XCTAssertEqual(MovesPalette.transportColorAssetName(for: .automotive), "MovesTransportAutomotive")
        XCTAssertEqual(MovesPalette.transportColorAssetName(for: .train), "MovesTransportTrain")
        XCTAssertEqual(MovesPalette.transportColorAssetName(for: .plane), "MovesTransportPlane")
        XCTAssertEqual(MovesPalette.transportColorAssetName(for: .boat), "MovesTransportBoat")
    }

    func testRawOSFixTimelineSelectionExcludesImportedDataAndKeepsLatestChronologically() {
        let time = Date(timeIntervalSince1970: 1_710_000_000)
        let samples = [
            LocationSample(location: makeLocation(latitude: 41.3, longitude: -85, speed: -1, timestamp: time.addingTimeInterval(30)), source: .routeTracking, dedupeKey: "newest"),
            LocationSample(location: makeLocation(latitude: 41.0, longitude: -85, speed: -1, timestamp: time), source: .significantChange, dedupeKey: "oldest"),
            LocationSample(location: makeLocation(latitude: 41.2, longitude: -85, speed: -1, timestamp: time.addingTimeInterval(20)), source: .routeTracking, dedupeKey: "middle"),
            LocationSample(location: makeLocation(latitude: 41.1, longitude: -85, speed: -1, timestamp: time.addingTimeInterval(10)), source: .fileRouteImport, dedupeKey: "imported")
        ]

        let selected = RawLocationFixPresentation.orderedTimelineFixes(from: samples, limit: 2)
        XCTAssertEqual(selected.map(\.dedupeKey), ["middle", "newest"])
        XCTAssertTrue(RawLocationFixPresentation.orderedTimelineFixes(from: samples, limit: 0).isEmpty)
        XCTAssertEqual(RawLocationFixPresentation.orderedTimelineFixes(from: samples, limit: 10).count, 3)
    }

    func testRawLocationFixDisplayModeUsesPersistableDefaultOffValue() {
        let suiteName = "RawLocationFixDisplayModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(TrackingRouteDisplayMode(rawValue: defaults.string(forKey: TrackingRouteDisplayMode.storageKey) ?? "reconstructed"), .reconstructed)
        defaults.set(TrackingRouteDisplayMode.rawOSLocationFixes.rawValue, forKey: TrackingRouteDisplayMode.storageKey)
        XCTAssertEqual(TrackingRouteDisplayMode(rawValue: defaults.string(forKey: TrackingRouteDisplayMode.storageKey) ?? ""), .rawOSLocationFixes)
    }

    func testClassifierPrefersSustainedWalkingTraceOverStaleAutomotiveSpeed() async {
        let classifier = CoreMotionTransportClassifier()

        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let end = start.addingTimeInterval(20 * 60)
        let locations = [
            makeLocation(latitude: 52.5200, longitude: 13.4050, speed: 14.0, timestamp: start),
            makeLocation(latitude: 52.5240, longitude: 13.4090, speed: 1.4, timestamp: start.addingTimeInterval(5 * 60)),
            makeLocation(latitude: 52.5280, longitude: 13.4130, speed: 1.5, timestamp: start.addingTimeInterval(10 * 60)),
            makeLocation(latitude: 52.5320, longitude: 13.4170, speed: 1.3, timestamp: end),
        ]

        let mode = await classifier.classifyTransport(start: start, end: end, locations: locations)
        XCTAssertEqual(mode, .walking)
    }

    func testMoveUpsertDoesNotEraseExistingStepsWhenNewSampleHasNone() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let end = start.addingTimeInterval(20 * 60)
        let startPlace = VisitPlace(
            arrivalDate: start,
            departureDate: start,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        let endPlace = VisitPlace(
            arrivalDate: end,
            departureDate: nil,
            latitude: 52.5320,
            longitude: 13.4170,
            horizontalAccuracy: 20
        )

        let first = try repository.upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: start,
            endDate: end,
            transportMode: .walking,
            distanceMeters: 1_800,
            stepCount: 2_400,
            samples: []
        )
        let second = try repository.upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: start,
            endDate: end,
            transportMode: .walking,
            distanceMeters: 1_800,
            stepCount: nil,
            samples: []
        )

        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(second.stepCount, 2_400)
    }

    func testClassifierDoesNotCallAFastLongDriveATrain() async {
        let classifier = CoreMotionTransportClassifier()

        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let end = start.addingTimeInterval(900)

        let locations = [
            makeLocation(latitude: 52.5200, longitude: 13.4050, speed: 24.0, timestamp: start),
            makeLocation(latitude: 52.6200, longitude: 13.5050, speed: 31.0, timestamp: start.addingTimeInterval(450)),
            makeLocation(latitude: 52.7200, longitude: 13.6050, speed: 29.0, timestamp: end),
        ]

        let mode = await classifier.classifyTransport(start: start, end: end, locations: locations)
        XCTAssertEqual(mode, .automotive)
    }

    func testFixesOnlyAnAircraftCouldConnectAreAFlight() {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let end = start.addingTimeInterval(1_800)

        let locations = [
            makeLocation(latitude: 48.3538, longitude: 11.7861, speed: 85.0, timestamp: start),
            makeLocation(latitude: 50.1109, longitude: 8.6821, speed: 92.0, timestamp: start.addingTimeInterval(900)),
            makeLocation(latitude: 52.3086, longitude: 4.7639, speed: 95.0, timestamp: end),
        ]

        XCTAssertTrue(AutomaticPlaneResolver.isFlight(locations))
    }

    func testClassifierDoesNotMarkLongDistanceAsStationaryWhenSpeedIsZero() async {
        let classifier = CoreMotionTransportClassifier()

        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let end = start.addingTimeInterval(5_400)

        let locations = [
            makeLocation(latitude: 52.5200, longitude: 13.4050, speed: 0, timestamp: start),
            makeLocation(latitude: 52.5550, longitude: 13.4600, speed: 0, timestamp: start.addingTimeInterval(2_700)),
            makeLocation(latitude: 52.5900, longitude: 13.5150, speed: 0, timestamp: end),
        ]

        let mode = await classifier.classifyTransport(start: start, end: end, locations: locations)
        XCTAssertNotEqual(mode, .stationary)
    }

    func testMoveUpsertUpdatesExistingSegmentForSamePlacePairWhenWindowChanges() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let arrival = Date(timeIntervalSince1970: 1_710_000_000)
        let correctedStart = arrival.addingTimeInterval(4 * 60 * 60)
        let endDate = correctedStart.addingTimeInterval(5 * 60)

        let startPlace = VisitPlace(
            arrivalDate: arrival,
            departureDate: correctedStart,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 25
        )
        let endPlace = VisitPlace(
            arrivalDate: endDate,
            departureDate: nil,
            latitude: 52.5300,
            longitude: 13.4100,
            horizontalAccuracy: 25
        )

        let sample = makeLocation(
            latitude: 52.5250,
            longitude: 13.4075,
            speed: 4.5,
            timestamp: correctedStart.addingTimeInterval(150)
        )
        let samples = try repository.appendSamples(from: [sample], source: .significantChange)

        _ = try repository.upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: arrival,
            endDate: endDate,
            transportMode: .cycling,
            distanceMeters: 1_250,
            stepCount: 700,
            samples: samples
        )

        _ = try repository.upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: correctedStart,
            endDate: endDate,
            transportMode: .cycling,
            distanceMeters: 1_250,
            stepCount: 700,
            samples: samples
        )

        let verificationContext = ModelContext(container)
        let descriptor = FetchDescriptor<MoveSegment>()
        let moves = try verificationContext.fetch(descriptor)

        XCTAssertEqual(moves.count, 1)
        XCTAssertEqual(moves.first?.startDate, correctedStart)
    }

    func testDayTimelineCountsRepeatedVisitsToTheSameLocationOnce() {
        let dayTimeline = DayTimeline(dayStart: Date(timeIntervalSince1970: 1_710_000_000))

        let firstHomeVisit = VisitPlace(
            arrivalDate: Date(timeIntervalSince1970: 1_710_000_000),
            departureDate: Date(timeIntervalSince1970: 1_710_000_900),
            latitude: 52.52001,
            longitude: 13.40501,
            horizontalAccuracy: 20
        )
        let cafeVisit = VisitPlace(
            arrivalDate: Date(timeIntervalSince1970: 1_710_001_800),
            departureDate: Date(timeIntervalSince1970: 1_710_002_100),
            latitude: 52.53000,
            longitude: 13.41500,
            horizontalAccuracy: 20
        )
        let secondHomeVisit = VisitPlace(
            arrivalDate: Date(timeIntervalSince1970: 1_710_002_400),
            departureDate: nil,
            latitude: 52.52004,
            longitude: 13.40504,
            horizontalAccuracy: 20
        )

        dayTimeline.places = [firstHomeVisit, cafeVisit, secondHomeVisit]

        XCTAssertEqual(dayTimeline.uniqueLocationCount, 2)
    }

    func testAddOrUpdateVisitDeduplicatesNearlyIdenticalVisits() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let baseArrival = Date(timeIntervalSince1970: 1_710_000_000)
        let baseDeparture = baseArrival.addingTimeInterval(15 * 60)

        let firstVisit = MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 52.520008, longitude: 13.404954),
            horizontalAccuracy: 20,
            arrivalDate: baseArrival,
            departureDate: baseDeparture
        )
        let secondVisit = MockVisit(
            coordinate: CLLocationCoordinate2D(latitude: 52.520245, longitude: 13.405111),
            horizontalAccuracy: 18,
            arrivalDate: baseArrival.addingTimeInterval(150),
            departureDate: baseDeparture.addingTimeInterval(150)
        )

        let firstPlace = try repository.addOrUpdateVisit(from: firstVisit)
        let secondPlace = try repository.addOrUpdateVisit(from: secondVisit)

        XCTAssertEqual(firstPlace.id, secondPlace.id)

        let verificationContext = ModelContext(container)
        let places = try verificationContext.fetch(FetchDescriptor<VisitPlace>())
        XCTAssertEqual(places.count, 1)
    }

    func testHistoricalDeduplicationKeepsLongerDuplicateStayWithoutMoveContext() throws {
        let container = try makeInMemoryContainer()
        let seedContext = ModelContext(container)

        let dayStart = Date(timeIntervalSince1970: 1_710_000_000)
        let timeline = DayTimeline(dayStart: dayStart)
        seedContext.insert(timeline)

        let arrival = dayStart.addingTimeInterval(2 * 60 * 60)
        let shortDeparture = arrival.addingTimeInterval(6 * 60)
        let longDeparture = arrival.addingTimeInterval(9 * 60)

        let shortStay = VisitPlace(
            arrivalDate: arrival,
            departureDate: shortDeparture,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        shortStay.dayTimeline = timeline

        let longStay = VisitPlace(
            arrivalDate: arrival.addingTimeInterval(15),
            departureDate: longDeparture,
            latitude: 52.5201,
            longitude: 13.4051,
            horizontalAccuracy: 18
        )
        longStay.dayTimeline = timeline

        seedContext.insert(shortStay)
        seedContext.insert(longStay)
        try seedContext.save()

        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let report = try repository.runHistoricalDeduplication()

        let verificationContext = ModelContext(container)
        let places = try verificationContext.fetch(FetchDescriptor<VisitPlace>())

        XCTAssertEqual(places.count, 1)
        XCTAssertEqual(places.first?.id, longStay.id)
        XCTAssertEqual(places.first?.departureDate, longDeparture)
        XCTAssertGreaterThanOrEqual(report.removedPlaceCount, 1)
    }

    func testHistoricalDeduplicationKeepsDuplicateStayThatFitsSurroundingMoves() throws {
        let container = try makeInMemoryContainer()
        let seedContext = ModelContext(container)

        let dayStart = Date(timeIntervalSince1970: 1_710_000_000)
        let timeline = DayTimeline(dayStart: dayStart)
        seedContext.insert(timeline)

        let arrival = dayStart.addingTimeInterval(2 * 60 * 60)
        let shortDeparture = arrival.addingTimeInterval(6 * 60)
        let longDeparture = arrival.addingTimeInterval(9 * 60)

        let previousPlace = VisitPlace(
            arrivalDate: arrival.addingTimeInterval(-30 * 60),
            departureDate: arrival.addingTimeInterval(-20 * 60),
            latitude: 52.5100,
            longitude: 13.3950,
            horizontalAccuracy: 25
        )
        previousPlace.dayTimeline = timeline

        let shortStay = VisitPlace(
            arrivalDate: arrival,
            departureDate: shortDeparture,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 18
        )
        shortStay.dayTimeline = timeline

        let longStay = VisitPlace(
            arrivalDate: arrival.addingTimeInterval(20),
            departureDate: longDeparture,
            latitude: 52.5201,
            longitude: 13.4051,
            horizontalAccuracy: 18
        )
        longStay.dayTimeline = timeline

        let nextPlace = VisitPlace(
            arrivalDate: shortDeparture.addingTimeInterval(12 * 60),
            departureDate: nil,
            latitude: 52.5350,
            longitude: 13.4200,
            horizontalAccuracy: 25
        )
        nextPlace.dayTimeline = timeline

        seedContext.insert(previousPlace)
        seedContext.insert(shortStay)
        seedContext.insert(longStay)
        seedContext.insert(nextPlace)

        let incomingMove = MoveSegment(
            dedupeKey: "incoming-fit",
            startDate: arrival.addingTimeInterval(-20 * 60),
            endDate: arrival,
            transportMode: .walking,
            distanceMeters: 1_300,
            stepCount: 1_600
        )
        incomingMove.startPlace = previousPlace
        incomingMove.endPlace = shortStay
        incomingMove.dayTimeline = timeline

        let outgoingMove = MoveSegment(
            dedupeKey: "outgoing-fit",
            startDate: shortDeparture,
            endDate: shortDeparture.addingTimeInterval(12 * 60),
            transportMode: .walking,
            distanceMeters: 1_350,
            stepCount: 1_650
        )
        outgoingMove.startPlace = shortStay
        outgoingMove.endPlace = nextPlace
        outgoingMove.dayTimeline = timeline

        seedContext.insert(incomingMove)
        seedContext.insert(outgoingMove)
        try seedContext.save()

        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let report = try repository.runHistoricalDeduplication()

        let verificationContext = ModelContext(container)
        let places = try verificationContext.fetch(FetchDescriptor<VisitPlace>())
        let moves = try verificationContext.fetch(FetchDescriptor<MoveSegment>())

        XCTAssertEqual(places.count, 3)
        XCTAssertGreaterThanOrEqual(report.removedPlaceCount, 1)

        let remainingIDs = Set(places.map(\.id))
        XCTAssertTrue(remainingIDs.contains(shortStay.id))
        XCTAssertFalse(remainingIDs.contains(longStay.id))

        let retainedStay = places.first { $0.id == shortStay.id }
        XCTAssertEqual(retainedStay?.departureDate, shortDeparture)

        XCTAssertEqual(moves.count, 2)
        XCTAssertTrue(moves.contains(where: { $0.endPlace?.id == shortStay.id }))
        XCTAssertTrue(moves.contains(where: { $0.startPlace?.id == shortStay.id }))
    }

    func testUpsertMoveDeduplicatesSimilarMovesAcrossEquivalentEndpoints() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let startDate = Date(timeIntervalSince1970: 1_710_000_000)
        let endDate = startDate.addingTimeInterval(18 * 60)

        let firstStartPlace = VisitPlace(
            arrivalDate: startDate.addingTimeInterval(-8 * 60),
            departureDate: startDate,
            latitude: 52.520000,
            longitude: 13.405000,
            horizontalAccuracy: 25
        )
        let firstEndPlace = VisitPlace(
            arrivalDate: endDate,
            departureDate: nil,
            latitude: 52.580000,
            longitude: 13.470000,
            horizontalAccuracy: 25
        )

        let secondStartPlace = VisitPlace(
            arrivalDate: startDate.addingTimeInterval(-7 * 60),
            departureDate: startDate.addingTimeInterval(25),
            latitude: 52.520260,
            longitude: 13.405220,
            horizontalAccuracy: 20
        )
        let secondEndPlace = VisitPlace(
            arrivalDate: endDate.addingTimeInterval(25),
            departureDate: nil,
            latitude: 52.580240,
            longitude: 13.470180,
            horizontalAccuracy: 20
        )

        let sampleOne = makeLocation(
            latitude: 52.548000,
            longitude: 13.438000,
            speed: 11.0,
            timestamp: startDate.addingTimeInterval(8 * 60)
        )
        let sampleTwo = makeLocation(
            latitude: 52.549100,
            longitude: 13.439300,
            speed: 11.5,
            timestamp: startDate.addingTimeInterval(9 * 60)
        )

        let firstSamples = try repository.appendSamples(from: [sampleOne], source: .significantChange)
        let secondSamples = try repository.appendSamples(from: [sampleTwo], source: .routeTracking)

        _ = try repository.upsertMove(
            startPlace: firstStartPlace,
            endPlace: firstEndPlace,
            startDate: startDate,
            endDate: endDate,
            transportMode: .automotive,
            distanceMeters: 10_200,
            stepCount: nil,
            samples: firstSamples
        )

        _ = try repository.upsertMove(
            startPlace: secondStartPlace,
            endPlace: secondEndPlace,
            startDate: startDate.addingTimeInterval(20),
            endDate: endDate.addingTimeInterval(20),
            transportMode: .automotive,
            distanceMeters: 10_260,
            stepCount: nil,
            samples: secondSamples
        )

        let verificationContext = ModelContext(container)
        let moves = try verificationContext.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(moves.count, 1)
    }

    func testContainedAutomaticCyclingMovesKeepLongTripRegardlessOfArrivalOrder() throws {
        for shorterFirst in [false, true] {
            let container = try makeInMemoryContainer()
            let repository = SwiftDataTimelineRepository(modelContainer: container)
            let start = Date(timeIntervalSince1970: 1_760_000_000)
            let longEnd = start.addingTimeInterval(12 * 60)
            let shortStart = start.addingTimeInterval(6 * 60)
            let shortEnd = start.addingTimeInterval(11 * 60)
            let longOrigin = VisitPlace(
                arrivalDate: start.addingTimeInterval(-5 * 60),
                departureDate: start,
                latitude: 52.5200,
                longitude: 13.4050,
                horizontalAccuracy: 20
            )
            let shortOrigin = VisitPlace(
                arrivalDate: start.addingTimeInterval(4 * 60),
                departureDate: shortStart,
                latitude: 52.5208,
                longitude: 13.4050,
                horizontalAccuracy: 20
            )
            let longDestination = VisitPlace(
                arrivalDate: longEnd,
                departureDate: nil,
                latitude: 52.5300,
                longitude: 13.4150,
                horizontalAccuracy: 20
            )
            let shortDestination = VisitPlace(
                arrivalDate: shortEnd,
                departureDate: nil,
                latitude: 52.5300,
                longitude: 13.4150,
                horizontalAccuracy: 20
            )
            let longSamples = try repository.appendSamples(from: [
                makeLocation(
                    latitude: 52.5208,
                    longitude: 13.4050,
                    speed: 4,
                    timestamp: shortStart.addingTimeInterval(10)
                ),
                makeLocation(
                    latitude: 52.5250,
                    longitude: 13.4100,
                    speed: 4,
                    timestamp: start.addingTimeInterval(9 * 60)
                )
            ], source: .significantChange)
            let shortSamples = try repository.appendSamples(from: [
                makeLocation(
                    latitude: 52.5220,
                    longitude: 13.4070,
                    speed: 4,
                    timestamp: start.addingTimeInterval(8 * 60)
                )
            ], source: .significantChange)

            var retainedLongMove: MoveSegment?
            if shorterFirst {
                _ = try repository.upsertMove(
                    startPlace: shortOrigin,
                    endPlace: shortDestination,
                    startDate: shortStart,
                    endDate: shortEnd,
                    transportMode: .cycling,
                    distanceMeters: 1_400,
                    stepCount: 500,
                    samples: shortSamples
                )
                retainedLongMove = try repository.upsertMove(
                    startPlace: longOrigin,
                    endPlace: longDestination,
                    startDate: start,
                    endDate: longEnd,
                    transportMode: .cycling,
                    distanceMeters: 2_100,
                    stepCount: 900,
                    samples: longSamples
                )
            } else {
                retainedLongMove = try repository.upsertMove(
                    startPlace: longOrigin,
                    endPlace: longDestination,
                    startDate: start,
                    endDate: longEnd,
                    transportMode: .cycling,
                    distanceMeters: 2_100,
                    stepCount: 900,
                    samples: longSamples
                )
                _ = try repository.upsertMove(
                    startPlace: shortOrigin,
                    endPlace: shortDestination,
                    startDate: shortStart,
                    endDate: shortEnd,
                    transportMode: .cycling,
                    distanceMeters: 1_400,
                    stepCount: 500,
                    samples: shortSamples
                )
            }

            let verificationContext = ModelContext(container)
            let moves = try verificationContext.fetch(FetchDescriptor<MoveSegment>())
            let canonical = try XCTUnwrap(moves.first)
            XCTAssertEqual(moves.count, 1)
            XCTAssertEqual(canonical.id, retainedLongMove?.id)
            XCTAssertEqual(canonical.startDate, start)
            XCTAssertEqual(canonical.endDate, longEnd)
            XCTAssertEqual(canonical.startPlace?.id, longOrigin.id)
            XCTAssertEqual(canonical.dayTimeline?.dayKey, DayTimeline.makeDayKey(for: start))
            XCTAssertEqual(canonical.samples.count, 3)
            XCTAssertEqual(try verificationContext.fetchCount(FetchDescriptor<LocationSample>()), 3)
            XCTAssertEqual(try verificationContext.fetchCount(FetchDescriptor<VisitPlace>()), 4)
        }
    }

    func testContainedAutomaticMovePreservesPreciseShortRouteTrack() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_760_100_000)
        let longEnd = start.addingTimeInterval(12 * 60)
        let shortStart = start.addingTimeInterval(6 * 60)
        let shortEnd = start.addingTimeInterval(11 * 60)
        let longOrigin = VisitPlace(
            arrivalDate: start.addingTimeInterval(-5 * 60),
            departureDate: start,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        let shortOrigin = VisitPlace(
            arrivalDate: start.addingTimeInterval(4 * 60),
            departureDate: shortStart,
            latitude: 52.5208,
            longitude: 13.4050,
            horizontalAccuracy: 5
        )
        let destination = VisitPlace(
            arrivalDate: longEnd,
            departureDate: nil,
            latitude: 52.5300,
            longitude: 13.4150,
            horizontalAccuracy: 20
        )
        let longRouteSample = try repository.appendSamples(from: [
            makeLocation(
                latitude: 52.5208,
                longitude: 13.4050,
                speed: 4,
                timestamp: shortStart.addingTimeInterval(10)
            )
        ], source: .significantChange)
        _ = try repository.upsertMove(
            startPlace: longOrigin,
            endPlace: destination,
            startDate: start,
            endDate: longEnd,
            transportMode: .cycling,
            distanceMeters: 2_100,
            stepCount: nil,
            samples: longRouteSample
        )

        let preciseSample = try repository.appendSamples(from: [
            makeLocation(
                latitude: 52.5208,
                longitude: 13.4050,
                speed: 4,
                timestamp: shortStart.addingTimeInterval(10)
            )
        ], source: .routeTracking)
        _ = try repository.upsertMove(
            startPlace: shortOrigin,
            endPlace: destination,
            startDate: shortStart,
            endDate: shortEnd,
            transportMode: .cycling,
            distanceMeters: 1_400,
            stepCount: nil,
            samples: preciseSample
        )

        let verificationContext = ModelContext(container)
        let moves = try verificationContext.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(moves.count, 2)
        XCTAssertTrue(moves.contains { $0.samples.contains(where: { $0.source == .routeTracking }) })
    }

    func testHistoricalDeduplicationSweepMergesExistingDuplicatePlacesAndMoves() throws {
        let container = try makeInMemoryContainer()
        let seedContext = ModelContext(container)

        let dayStart = Date(timeIntervalSince1970: 1_710_000_000)
        let timeline = DayTimeline(dayStart: dayStart)
        seedContext.insert(timeline)

        let startOne = VisitPlace(
            arrivalDate: dayStart.addingTimeInterval(30 * 60),
            departureDate: dayStart.addingTimeInterval(36 * 60),
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        startOne.dayTimeline = timeline

        let startTwo = VisitPlace(
            arrivalDate: dayStart.addingTimeInterval(31 * 60),
            departureDate: dayStart.addingTimeInterval(37 * 60),
            latitude: 52.5203,
            longitude: 13.4052,
            horizontalAccuracy: 18
        )
        startTwo.dayTimeline = timeline

        let endOne = VisitPlace(
            arrivalDate: dayStart.addingTimeInterval(54 * 60),
            departureDate: nil,
            latitude: 52.5800,
            longitude: 13.4700,
            horizontalAccuracy: 20
        )
        endOne.dayTimeline = timeline

        let endTwo = VisitPlace(
            arrivalDate: dayStart.addingTimeInterval(55 * 60),
            departureDate: nil,
            latitude: 52.5802,
            longitude: 13.4702,
            horizontalAccuracy: 18
        )
        endTwo.dayTimeline = timeline

        seedContext.insert(startOne)
        seedContext.insert(startTwo)
        seedContext.insert(endOne)
        seedContext.insert(endTwo)

        let moveOne = MoveSegment(
            dedupeKey: "legacy-1",
            startDate: dayStart.addingTimeInterval(36 * 60),
            endDate: dayStart.addingTimeInterval(54 * 60),
            transportMode: .automotive,
            distanceMeters: 10_200,
            stepCount: nil
        )
        moveOne.startPlace = startOne
        moveOne.endPlace = endOne
        moveOne.dayTimeline = timeline

        let moveTwo = MoveSegment(
            dedupeKey: "legacy-2",
            startDate: dayStart.addingTimeInterval(36 * 60 + 40),
            endDate: dayStart.addingTimeInterval(54 * 60 + 40),
            transportMode: .automotive,
            distanceMeters: 10_260,
            stepCount: nil
        )
        moveTwo.startPlace = startTwo
        moveTwo.endPlace = endTwo
        moveTwo.dayTimeline = timeline

        seedContext.insert(moveOne)
        seedContext.insert(moveTwo)
        try seedContext.save()

        let repository = SwiftDataTimelineRepository(modelContainer: container)
        let report = try repository.runHistoricalDeduplication()

        let verificationContext = ModelContext(container)
        let places = try verificationContext.fetch(FetchDescriptor<VisitPlace>())
        let moves = try verificationContext.fetch(FetchDescriptor<MoveSegment>())

        XCTAssertEqual(places.count, 2)
        XCTAssertEqual(moves.count, 1)
        XCTAssertGreaterThanOrEqual(report.removedPlaceCount, 2)
        XCTAssertGreaterThanOrEqual(report.removedMoveCount, 1)
    }

    func testHistoricalDeduplicationRepairsMissingStayBetweenIncomingAndOutgoingMove() throws {
        let container = try makeInMemoryContainer()
        let seedContext = ModelContext(container)

        let dayStart = Date(timeIntervalSince1970: 1_710_000_000)
        let timeline = DayTimeline(dayStart: dayStart)
        seedContext.insert(timeline)

        let incomingEnd = dayStart.addingTimeInterval(9 * 60 * 60)
        let outgoingStart = incomingEnd.addingTimeInterval(62 * 60)
        let outgoingEnd = outgoingStart.addingTimeInterval(20 * 60)

        let previousPlace = VisitPlace(
            arrivalDate: incomingEnd.addingTimeInterval(-40 * 60),
            departureDate: incomingEnd.addingTimeInterval(-30 * 60),
            latitude: 52.5000,
            longitude: 13.3900,
            horizontalAccuracy: 25
        )
        previousPlace.dayTimeline = timeline

        let origin = VisitPlace(
            arrivalDate: outgoingStart,
            departureDate: outgoingStart,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 18
        )
        origin.dayTimeline = timeline

        let home = VisitPlace(
            arrivalDate: outgoingEnd,
            departureDate: nil,
            latitude: 52.5400,
            longitude: 13.4250,
            horizontalAccuracy: 18
        )
        home.dayTimeline = timeline

        let nearHome = VisitPlace(
            arrivalDate: outgoingEnd.addingTimeInterval(20),
            departureDate: outgoingEnd.addingTimeInterval(2 * 60),
            latitude: 52.5415,
            longitude: 13.4270,
            horizontalAccuracy: 20
        )
        nearHome.dayTimeline = timeline

        seedContext.insert(previousPlace)
        seedContext.insert(origin)
        seedContext.insert(home)
        seedContext.insert(nearHome)

        let incomingMove = MoveSegment(
            dedupeKey: "incoming-gap",
            startDate: incomingEnd.addingTimeInterval(-30 * 60),
            endDate: incomingEnd,
            transportMode: .automotive,
            distanceMeters: 6_200,
            stepCount: nil
        )
        incomingMove.startPlace = previousPlace
        incomingMove.endPlace = origin
        incomingMove.dayTimeline = timeline

        let moveToHome = MoveSegment(
            dedupeKey: "out-home",
            startDate: outgoingStart,
            endDate: outgoingEnd,
            transportMode: .automotive,
            distanceMeters: 7_300,
            stepCount: nil
        )
        moveToHome.startPlace = origin
        moveToHome.endPlace = home
        moveToHome.dayTimeline = timeline

        let moveToNearHome = MoveSegment(
            dedupeKey: "out-near-home",
            startDate: outgoingStart.addingTimeInterval(15),
            endDate: outgoingEnd.addingTimeInterval(15),
            transportMode: .automotive,
            distanceMeters: 7_340,
            stepCount: nil
        )
        moveToNearHome.startPlace = origin
        moveToNearHome.endPlace = nearHome
        moveToNearHome.dayTimeline = timeline

        seedContext.insert(incomingMove)
        seedContext.insert(moveToHome)
        seedContext.insert(moveToNearHome)
        try seedContext.save()

        let repository = SwiftDataTimelineRepository(modelContainer: container)
        _ = try repository.runHistoricalDeduplication()

        let verificationContext = ModelContext(container)
        let moves = try verificationContext.fetch(FetchDescriptor<MoveSegment>())
        let allPlaces = try verificationContext.fetch(FetchDescriptor<VisitPlace>())
        let repairedOrigin = try XCTUnwrap(allPlaces.first(where: { $0.id == origin.id }))

        XCTAssertEqual(moves.count, 2)
        XCTAssertTrue(moves.contains(where: { $0.endPlace?.id == home.id }))
        XCTAssertFalse(moves.contains(where: { $0.endPlace?.id == nearHome.id }))
        XCTAssertEqual(repairedOrigin.arrivalDate, incomingEnd)
        XCTAssertEqual(repairedOrigin.departureDate, outgoingStart)
    }

    func testUndoSnapshotRestoresPreviousTimelineState() throws {
        let container = try makeInMemoryContainer()
        let repository = SwiftDataTimelineRepository(modelContainer: container)

        let startDate = Date(timeIntervalSince1970: 1_710_000_000)
        let endDate = startDate.addingTimeInterval(15 * 60)
        let startPlace = VisitPlace(
            arrivalDate: startDate.addingTimeInterval(-4 * 60),
            departureDate: startDate,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        let endPlace = VisitPlace(
            arrivalDate: endDate,
            departureDate: nil,
            latitude: 52.5300,
            longitude: 13.4120,
            horizontalAccuracy: 20
        )

        let sampleLocation = makeLocation(
            latitude: 52.5250,
            longitude: 13.4080,
            speed: 4.0,
            timestamp: startDate.addingTimeInterval(8 * 60)
        )
        let samples = try repository.appendSamples(from: [sampleLocation], source: .significantChange)
        _ = try repository.upsertMove(
            startPlace: startPlace,
            endPlace: endPlace,
            startDate: startDate,
            endDate: endDate,
            transportMode: .cycling,
            distanceMeters: 1_500,
            stepCount: 1_800,
            samples: samples
        )

        let snapshot = try repository.createUndoSnapshot()

        let mutationContext = ModelContext(container)
        let allMoves = try mutationContext.fetch(FetchDescriptor<MoveSegment>())
        allMoves.forEach(mutationContext.delete)
        try mutationContext.save()

        try repository.restoreFromUndoSnapshot(snapshot)

        let verificationContext = ModelContext(container)
        let restoredMoves = try verificationContext.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(restoredMoves.count, 1)
        XCTAssertEqual(restoredMoves.first?.transportMode, .cycling)
    }

    func testDuplicateDayTimelinesAreMergedWithoutDeletingChildren() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let date = Date(timeIntervalSince1970: 1_710_000_000)
        let first = DayTimeline(dayStart: date)
        let duplicate = DayTimeline(dayStart: date)
        duplicate.dayKey = first.dayKey
        context.insert(first)
        context.insert(duplicate)

        let firstPlace = VisitPlace(
            arrivalDate: date,
            departureDate: date.addingTimeInterval(60),
            latitude: 53.5,
            longitude: 9.9,
            horizontalAccuracy: 10
        )
        firstPlace.dayTimeline = first
        context.insert(firstPlace)

        let duplicatePlace = VisitPlace(
            arrivalDate: date.addingTimeInterval(120),
            departureDate: nil,
            latitude: 35.7,
            longitude: 140.3,
            horizontalAccuracy: 10
        )
        duplicatePlace.dayTimeline = duplicate
        context.insert(duplicatePlace)
        try context.save()

        let repository = SwiftDataTimelineRepository(modelContext: context)
        XCTAssertEqual(try repository.mergeDuplicateDayTimelines(), 1)

        let timelines = try context.fetch(FetchDescriptor<DayTimeline>())
        let places = try context.fetch(FetchDescriptor<VisitPlace>())
        XCTAssertEqual(timelines.count, 1)
        XCTAssertEqual(places.count, 2)
        XCTAssertTrue(places.allSatisfy { $0.dayTimeline?.persistentModelID == timelines[0].persistentModelID })
    }

    func testDeleteMoveUndoRegistrationRestoresMoveSnapshot() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let undoManager = UndoManager()

        let startDate = Date(timeIntervalSince1970: 1_710_000_000)
        let endDate = startDate.addingTimeInterval(15 * 60)

        let timeline = DayTimeline(dayStart: startDate)
        context.insert(timeline)

        let startPlace = VisitPlace(
            arrivalDate: startDate.addingTimeInterval(-5 * 60),
            departureDate: startDate,
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 20
        )
        startPlace.dayTimeline = timeline
        context.insert(startPlace)

        let endPlace = VisitPlace(
            arrivalDate: endDate,
            departureDate: nil,
            latitude: 52.5300,
            longitude: 13.4120,
            horizontalAccuracy: 20
        )
        endPlace.dayTimeline = timeline
        context.insert(endPlace)

        let move = MoveSegment(
            dedupeKey: "undo-delete-move",
            startDate: startDate,
            endDate: endDate,
            transportMode: .walking,
            distanceMeters: 1_200,
            stepCount: 1_500
        )
        move.startPlace = startPlace
        move.endPlace = endPlace
        move.dayTimeline = timeline
        context.insert(move)
        try context.save()

        let payload = (
            id: move.id,
            dedupeKey: move.dedupeKey,
            startDate: move.startDate,
            endDate: move.endDate,
            transportMode: move.transportMode,
            distanceMeters: move.distanceMeters,
            stepCount: move.stepCount,
            createdAt: move.createdAt,
            startPlace: move.startPlace,
            endPlace: move.endPlace,
            dayTimeline: move.dayTimeline,
            routeCacheSignature: move.routeCacheSignature,
            routeCacheCoordinatesData: move.routeCacheCoordinatesData,
            samples: move.samples
        )

        context.delete(move)
        try context.save()

        undoManager.registerUndo(withTarget: context) { context in
            let restored = MoveSegment(
                dedupeKey: payload.dedupeKey,
                startDate: payload.startDate,
                endDate: payload.endDate,
                transportMode: payload.transportMode,
                distanceMeters: payload.distanceMeters,
                stepCount: payload.stepCount
            )
            restored.id = payload.id
            restored.createdAt = payload.createdAt
            restored.startPlace = payload.startPlace
            restored.endPlace = payload.endPlace
            restored.dayTimeline = payload.dayTimeline
            restored.routeCacheSignature = payload.routeCacheSignature
            restored.routeCacheCoordinatesData = payload.routeCacheCoordinatesData
            context.insert(restored)

            for sample in payload.samples {
                sample.moveSegment = restored
            }
        }

        XCTAssertTrue(undoManager.canUndo)

        undoManager.undo()
        if context.hasChanges {
            try context.save()
        }

        let restoredMoves = try context.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(restoredMoves.count, 1)
        XCTAssertEqual(restoredMoves.first?.dedupeKey, "undo-delete-move")
    }

    func testSharePeriodsUseCalendarBoundariesWithoutIncludingTheNextPeriod() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.firstWeekday = 2

        let selectedDate = calendar.date(from: DateComponents(
            year: 2026,
            month: 9,
            day: 10,
            hour: 12
        ))!

        for period in [MovesSharePeriod.day, .week, .month, .year] {
            let interval = try XCTUnwrap(period.dateInterval(containing: selectedDate, calendar: calendar))
            let lastMoment = interval.end.addingTimeInterval(-1)

            XCTAssertTrue(
                period.contains(lastMoment, periodStart: selectedDate, calendar: calendar),
                "\(period.rawValue) should include its last moment"
            )
            XCTAssertFalse(
                period.contains(interval.end, periodStart: selectedDate, calendar: calendar),
                "\(period.rawValue) must not include the first moment of the next period"
            )
        }

        XCTAssertTrue(
            MovesSharePeriod.forever.contains(
                .distantFuture,
                periodStart: selectedDate,
                calendar: calendar
            )
        )
    }

    func testShareGPXFilenamesFollowTheSelectedPeriod() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.firstWeekday = 2

        let selectedDate = calendar.date(from: DateComponents(
            year: 2026,
            month: 9,
            day: 10,
            hour: 12
        ))!

        XCTAssertEqual(
            MovesSharePeriod.day.gpxFileStem(for: selectedDate, calendar: calendar),
            "moves-2026-09-10"
        )
        XCTAssertEqual(
            MovesSharePeriod.week.gpxFileStem(for: selectedDate, calendar: calendar),
            "moves-week-2026-09-07"
        )
        XCTAssertEqual(
            MovesSharePeriod.month.gpxFileStem(for: selectedDate, calendar: calendar),
            "moves-2026-09"
        )
        XCTAssertEqual(
            MovesSharePeriod.year.gpxFileStem(for: selectedDate, calendar: calendar),
            "moves-2026"
        )
        XCTAssertEqual(
            MovesSharePeriod.forever.gpxFileStem(for: selectedDate, calendar: calendar),
            "moves-all-days"
        )
    }

    func testShareHeatIntensityChangesGraduallyWithFrequency() {
        let once = MovesShareHeatScale.intensity(frequency: 1, maximum: 100)
        let twice = MovesShareHeatScale.intensity(frequency: 2, maximum: 100)
        let fourTimes = MovesShareHeatScale.intensity(frequency: 4, maximum: 100)
        let sixteenTimes = MovesShareHeatScale.intensity(frequency: 16, maximum: 100)
        let maximum = MovesShareHeatScale.intensity(frequency: 100, maximum: 100)

        XCTAssertEqual(once, 0)
        XCTAssertGreaterThan(twice, once)
        XCTAssertGreaterThan(fourTimes, twice)
        XCTAssertGreaterThan(sixteenTimes, fourTimes)
        XCTAssertGreaterThan(maximum, sixteenTimes)
        XCTAssertLessThanOrEqual(maximum, 1)

        // A low-frequency route must not become fully hot just because it is the
        // most-used route in a short selected period.
        XCTAssertLessThan(MovesShareHeatScale.intensity(frequency: 2, maximum: 2), 0.5)
    }

    func testShareMapFramesRoutesAroundTheWholeWorld() throws {
        let route = [0, 100, -160, -60].map {
            CLLocationCoordinate2D(latitude: 50, longitude: $0)
        }
        let frame = try XCTUnwrap(ShareMapFrame.fitting(
            paths: [route],
            maximumSize: CGSize(width: 944, height: 1_540)
        ))

        XCTAssertEqual(frame.rect.width, MKMapSize.world.width, accuracy: 1)
        for coordinate in route {
            let point = frame.point(for: coordinate)
            XCTAssertTrue((0...frame.size.width).contains(point.x))
            XCTAssertTrue((0...frame.size.height).contains(point.y))
        }
        // No snapshot may cover more than half the world.
        XCTAssertTrue(frame.tiles.allSatisfy { frame.mapRect(for: $0).width <= MKMapSize.world.width / 2 })
    }

    func testShareMapFramesPacificCrossingTheShortWay() throws {
        let tokyo = CLLocationCoordinate2D(latitude: 35.7, longitude: 139.7)
        let seattle = CLLocationCoordinate2D(latitude: 47.6, longitude: -122.3)
        let frame = try XCTUnwrap(ShareMapFrame.fitting(
            paths: [[tokyo, seattle]],
            maximumSize: CGSize(width: 944, height: 1_540)
        ))

        XCTAssertLessThan(frame.rect.width, MKMapSize.world.width / 2)
        XCTAssertLessThan(frame.point(for: tokyo).x, frame.point(for: seattle).x)
        XCTAssertGreaterThan(frame.point(for: tokyo).x, 0)
        XCTAssertLessThan(frame.point(for: seattle).x, frame.size.width)
    }

    func testShareBusiestAreasGroupNearbyPlacesOnlyForLargeMaps() {
        func point(_ latitude: Double, _ longitude: Double, _ weight: Int) -> (CLLocationCoordinate2D, Int) {
            (CLLocationCoordinate2D(latitude: latitude, longitude: longitude), weight)
        }
        let hamburg = point(53.55, 9.99, 5)
        let hamburgAirport = point(53.63, 9.99, 1)
        let tokyo = point(35.68, 139.76, 9)
        let lueneburg = point(53.25, 10.41, 2)

        XCTAssertEqual(
            ShareMapAreas.busiest([hamburg, hamburgAirport, tokyo].map { (coordinate: $0.0, weight: $0.1) }, limit: 6),
            [[2], [0, 1]]
        )
        // Close enough to be read on one map.
        XCTAssertTrue(
            ShareMapAreas.busiest([hamburg, lueneburg].map { (coordinate: $0.0, weight: $0.1) }, limit: 6).isEmpty
        )
    }

    func testSharePeriodsChooseDirectOrAggregatedTrackRendering() {
        XCTAssertTrue(MovesSharePeriod.day.includesAllTracks)
        XCTAssertTrue(MovesSharePeriod.week.includesAllTracks)
        XCTAssertTrue(MovesSharePeriod.month.includesAllTracks)
        XCTAssertTrue(MovesSharePeriod.year.includesAllTracks)
        XCTAssertFalse(MovesSharePeriod.forever.includesAllTracks)

        XCTAssertTrue(MovesSharePeriod.day.buildsTracksDirectly)
        XCTAssertTrue(MovesSharePeriod.week.buildsTracksDirectly)
        XCTAssertTrue(MovesSharePeriod.month.buildsTracksDirectly)
        XCTAssertFalse(MovesSharePeriod.year.buildsTracksDirectly)
        XCTAssertFalse(MovesSharePeriod.forever.buildsTracksDirectly)
    }

    func testShareCalendarIsOnlyAvailableForMonths() {
        XCTAssertFalse(MovesSharePeriod.day.includesCalendar)
        XCTAssertFalse(MovesSharePeriod.week.includesCalendar)
        XCTAssertTrue(MovesSharePeriod.month.includesCalendar)
        XCTAssertFalse(MovesSharePeriod.year.includesCalendar)
        XCTAssertFalse(MovesSharePeriod.forever.includesCalendar)
    }

    func testShareMapAggregateRoundTripsThroughSwiftData() throws {
        let schema = Schema([ShareMapAggregate.self])
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = ModelContext(container)
        let periodStart = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let tracks = [
            ShareMapAggregateTrack(
                id: UUID(),
                transportMode: .cycling,
                coordinates: [
                    CLLocationCoordinate2D(latitude: 53.55, longitude: 9.99),
                    CLLocationCoordinate2D(latitude: 53.56, longitude: 10.01)
                ],
                usesDetailedRoute: true
            )
        ]
        let key = try XCTUnwrap(
            ShareMapAggregateStore.periodKey(for: .year, date: periodStart)
        )
        context.insert(ShareMapAggregate(
            periodKey: key,
            period: .year,
            periodStart: periodStart,
            sourceSignature: ShareMapAggregateStore.sourceSignature(for: []),
            tracksData: try ShareMapAggregateStore.encodeTracks(tracks)
        ))
        try context.save()

        let restored = try XCTUnwrap(ShareMapAggregateStore.cachedTracks(
            for: .year,
            periodStart: periodStart,
            timelines: [],
            in: context
        ))
        XCTAssertEqual(restored.count, 1)
        let restoredTrack = try XCTUnwrap(restored.first)
        XCTAssertEqual(restoredTrack.transportMode, .cycling)
        XCTAssertEqual(restoredTrack.coordinates.count, 2)
        XCTAssertTrue(restoredTrack.usesDetailedRoute)
        XCTAssertEqual(restoredTrack.coordinates.first?.latitude ?? 0, 53.55, accuracy: 0.000_001)
    }

    func testVisitedPlaceEntityIndexesUsefulMetadataWithoutPrivateCoordinatesOrComments() {
        let arrival = Date(timeIntervalSince1970: 1_800_000_000)
        let timeline = DayTimeline(dayStart: arrival)
        let place = VisitPlace(
            arrivalDate: arrival,
            departureDate: arrival.addingTimeInterval(45 * 60),
            latitude: 52.5200,
            longitude: 13.4050,
            horizontalAccuracy: 15,
            userLabel: "Favorite Café",
            autoLabel: "Coffee Shop",
            comment: "Private meeting notes"
        )
        place.dayTimeline = timeline

        let entity = VisitedPlaceEntity(place: place)
        let attributes = entity.attributeSet

        XCTAssertEqual(entity.id, place.id.uuidString)
        XCTAssertEqual(entity.name, "Favorite Café")
        XCTAssertEqual(entity.dayKey, timeline.dayKey)
        XCTAssertEqual(attributes.displayName, "Favorite Café")
        XCTAssertNil(attributes.latitude)
        XCTAssertNil(attributes.longitude)
        XCTAssertFalse(attributes.contentDescription?.contains("Private meeting notes") ?? true)
        XCTAssertFalse(attributes.contentDescription?.contains("52.52") ?? true)
    }

    func testMultiDeviceResolverUsesMovingPhoneWhenCompanionIsStationary() {
        let samples = multiDeviceSamples(
            device: "moving",
            coordinates: [(52.5200, 13.4050), (52.5220, 13.4050), (52.5240, 13.4050)]
        ) + multiDeviceSamples(
            device: "home",
            coordinates: [(52.5000, 13.4000), (52.5001, 13.4000), (52.5000, 13.4001)]
        )

        let resolution = MultiDeviceTimelineResolver.resolve(
            samples: samples,
            preferredDeviceIdentifier: "home"
        )

        XCTAssertEqual(resolution.kind, .singleJourney)
        XCTAssertEqual(resolution.visibleDeviceIdentifier, "moving")
        XCTAssertTrue(resolution.includes("moving"))
        XCTAssertFalse(resolution.includes("home"))
    }

    func testMultiDeviceResolverSilentlyMergesCoTravellingPhones() {
        let samples = multiDeviceSamples(
            device: "phone-a",
            coordinates: [(52.5200, 13.4050), (52.5220, 13.4050), (52.5240, 13.4050)]
        ) + multiDeviceSamples(
            device: "phone-b",
            coordinates: [(52.5201, 13.4051), (52.5221, 13.4051), (52.5241, 13.4051)]
        )

        let resolution = MultiDeviceTimelineResolver.resolve(
            samples: samples,
            preferredDeviceIdentifier: "phone-b"
        )

        XCTAssertEqual(resolution.kind, .coTravelling)
        XCTAssertEqual(resolution.visibleDeviceIdentifier, "phone-a")
        XCTAssertTrue(resolution.includes("phone-a"))
        XCTAssertFalse(resolution.includes("phone-b"))
    }

    func testMultiDeviceResolverSeparatesIndependentMovingPhones() {
        let samples = multiDeviceSamples(
            device: "owner",
            coordinates: [(52.5200, 13.4050), (52.5220, 13.4050), (52.5240, 13.4050)]
        ) + multiDeviceSamples(
            device: "loaner",
            coordinates: [(52.4200, 13.1050), (52.4220, 13.1050), (52.4240, 13.1050)]
        )

        let resolution = MultiDeviceTimelineResolver.resolve(
            samples: samples,
            preferredDeviceIdentifier: "owner"
        )

        XCTAssertEqual(resolution.kind, .independentJourneys)
        XCTAssertEqual(resolution.visibleDeviceIdentifier, "owner")
        XCTAssertEqual(resolution.otherMovingDeviceIdentifiers, ["loaner"])
        XCTAssertTrue(resolution.includes("owner"))
        XCTAssertFalse(resolution.includes("loaner"))
    }

    func testRepositoryKeepsNewSamplesScopedToCapturingPhone() throws {
        let container = try makeInMemoryContainer()
        let phoneA = SwiftDataTimelineRepository(modelContainer: container, deviceIdentifier: "phone-a")
        let phoneB = SwiftDataTimelineRepository(modelContainer: container, deviceIdentifier: "phone-b")
        let timestamp = Date(timeIntervalSinceReferenceDate: 800_000_000)

        _ = try phoneA.appendSamples(
            from: [makeLocation(latitude: 52.52, longitude: 13.405, speed: 3, timestamp: timestamp)],
            source: .routeTracking
        )
        _ = try phoneB.appendSamples(
            from: [makeLocation(latitude: 52.42, longitude: 13.105, speed: 3, timestamp: timestamp)],
            source: .routeTracking
        )

        let phoneASamples = try phoneA.samples(
            from: timestamp.addingTimeInterval(-1),
            to: timestamp.addingTimeInterval(1)
        )
        let phoneBSamples = try phoneB.samples(
            from: timestamp.addingTimeInterval(-1),
            to: timestamp.addingTimeInterval(1)
        )

        XCTAssertEqual(phoneASamples.map(\.deviceIdentifier), ["phone-a"])
        XCTAssertEqual(phoneBSamples.map(\.deviceIdentifier), ["phone-b"])
    }

    private func multiDeviceSamples(
        device: String,
        coordinates: [(CLLocationDegrees, CLLocationDegrees)]
    ) -> [LocationSample] {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        return coordinates.enumerated().map { index, coordinate in
            LocationSample(
                location: makeLocation(
                    latitude: coordinate.0,
                    longitude: coordinate.1,
                    speed: 4,
                    timestamp: start.addingTimeInterval(TimeInterval(index * 5 * 60))
                ),
                source: .routeTracking,
                dedupeKey: "\(device)-\(index)",
                deviceIdentifier: device
            )
        }
    }

    func testSavedTrainSurvivesRepairUnlessTracksWereChecked() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
        _ = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        func trains() throws -> Int {
            try fixture.context.fetch(FetchDescriptor<MoveSegment>()).filter { $0.transportMode == .train }.count
        }
        let saved = try trains()
        XCTAssertGreaterThan(saved, 0)

        func asDrives(unchecked: Bool) -> [ReconstructedJourneyWindow] {
            windows.map {
                ReconstructedJourneyWindow(
                    kind: $0.kind, samples: $0.samples, startDate: $0.startDate, endDate: $0.endDate,
                    transportMode: $0.transportMode == .train ? .automotive : $0.transportMode,
                    confidence: .weak, isRailUnchecked: unchecked
                )
            }
        }
        _ = try fixture.repository.reconcileJourney(
            windows: asDrives(unchecked: true), onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertEqual(try trains(), saved)
        _ = try fixture.repository.reconcileJourney(
            windows: asDrives(unchecked: false), onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertEqual(try trains(), 0)
    }

    func testJourneyReconstructionSplitsCoarseLoopAndPreservesOriginalFixes() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
        let expectedLegs = windows.filter { $0.kind != .stationary }
        XCTAssertGreaterThan(expectedLegs.count, 2)
        let originalLoopID = fixture.loop.id
        let originalLoopDuration = fixture.loop.endDate.timeIntervalSince(fixture.loop.startDate)
        let originalIDs = Set(fixture.samples.map(\.persistentModelID))
        let originalValues = fixture.samples.map { "\($0.timestamp)|\($0.latitude)|\($0.longitude)|\($0.deviceIdentifier)|\($0.dayTimeline?.dayKey ?? "")" }
        let changed = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        let persisted = try fixture.context.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(changed.count, expectedLegs.count)
        XCTAssertEqual(persisted.count, expectedLegs.count, "The obsolete coarse loop must be removed after its fixes are reassigned")
        XCTAssertFalse(persisted.contains { $0.id == originalLoopID })
        XCTAssertTrue(persisted.contains { $0.transportMode == .train })
        XCTAssertTrue(persisted.contains { $0.transportMode == .walking })
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        XCTAssertEqual(fixture.samples.map { "\($0.timestamp)|\($0.latitude)|\($0.longitude)|\($0.deviceIdentifier)|\($0.dayTimeline?.dayKey ?? "")" }, originalValues)
        XCTAssertTrue(persisted.allSatisfy { MoveRouteGeometry.rawCoordinates(for: $0).count >= 2 })
        let stableIDs = Set(persisted.map(\.id))
        let replay = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: false)
        XCTAssertTrue(replay.isEmpty)
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<MoveSegment>()).map(\.id)), stableIDs)
        let movesDuration = persisted.reduce(0.0) { $0 + $1.timelineDuration }
        XCTAssertLessThan(movesDuration, originalLoopDuration)
        persisted[0].routeCacheSignature = "obsolete-matching"
        try fixture.context.save()
        let rematched = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertEqual(rematched.count, expectedLegs.count, "Explicit repair retries derived matching even for unchanged boundaries")
        XCTAssertTrue(rematched.allSatisfy { $0.routeCacheSignature == nil })
        XCTAssertEqual(Set(rematched.map(\.id)), stableIDs)
    }

    func testJourneyRepairDetachesDeletedLoopFromEndpointAndDayInverses() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        let oldMoveID = fixture.loop.id
        let origin = try XCTUnwrap(fixture.loop.startPlace)
        let originID = origin.id
        XCTAssertTrue(origin.outgoingMoves.contains { $0.id == oldMoveID })
        XCTAssertTrue(origin.incomingMoves.contains { $0.id == oldMoveID })
        XCTAssertTrue(fixture.day.moves.contains { $0.id == oldMoveID })
        let rawIDs = Set(fixture.samples.map(\.persistentModelID))
        let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
        _ = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        let moves = try fixture.context.fetch(FetchDescriptor<MoveSegment>())
        let retainedIDs = Set(moves.map(\.id))
        XCTAssertFalse(retainedIDs.contains(oldMoveID))
        XCTAssertFalse(fixture.day.moves.contains { $0.id == oldMoveID })
        XCTAssertFalse(origin.incomingMoves.contains { $0.id == oldMoveID })
        XCTAssertFalse(origin.outgoingMoves.contains { $0.id == oldMoveID })
        XCTAssertTrue(origin.incomingMoves.allSatisfy { retainedIDs.contains($0.id) })
        XCTAssertTrue(origin.outgoingMoves.allSatisfy { retainedIDs.contains($0.id) })
        XCTAssertTrue(fixture.day.moves.allSatisfy { retainedIDs.contains($0.id) })
        XCTAssertTrue(fixture.day.places.contains { $0.id == originID }, "The actual origin visit must survive the inferred-loop replacement")
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), rawIDs)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.dayTimeline?.dayKey == fixture.day.dayKey })
    }

    func testSelectedDayRepairIgnoresUnrelatedHistoricalVisitsWithoutDepartures() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        var rawFixes = fixture.samples
        let known = MultimodalJourneyFixture.locations()
        // Forty-four synthetic captured observations of the shared journey,
        // independent of the reconstructed route and its eventual number of legs.
        for index in 0..<14 {
            let first = known[index]
            let last = known[index + 1]
            for fraction in [1.0 / 3.0, 2.0 / 3.0] {
                let location = makeLocation(
                    latitude: first.coordinate.latitude + (last.coordinate.latitude - first.coordinate.latitude) * fraction,
                    longitude: first.coordinate.longitude + (last.coordinate.longitude - first.coordinate.longitude) * fraction,
                    speed: first.speed,
                    timestamp: first.timestamp.addingTimeInterval(last.timestamp.timeIntervalSince(first.timestamp) * fraction)
                )
                let sample = LocationSample(location: location, source: .significantChange,
                                            dedupeKey: "additional-\(index)-\(fraction)", deviceIdentifier: "fixture-phone")
                sample.dayTimeline = fixture.day
                sample.moveSegment = fixture.loop
                fixture.context.insert(sample)
                rawFixes.append(sample)
            }
        }
        var historicalValues: [UUID: String] = [:]
        for index in 0..<320 {
            let arrival = fixture.day.dayStart.addingTimeInterval(-Double(index + 2) * 24 * 60 * 60)
            let place = VisitPlace(arrivalDate: arrival, departureDate: nil,
                                   latitude: 51.0 + Double(index) * 0.0001, longitude: 8.0,
                                   horizontalAccuracy: 20, userLabel: "Historical visit \(index)")
            place.deviceIdentifier = "fixture-phone"
            fixture.context.insert(place)
            historicalValues[place.id] = "\(arrival.timeIntervalSinceReferenceDate)|\(place.latitude)|\(place.longitude)|\(place.userLabel ?? "")"
        }
        try fixture.context.save()
        let originalIDs = Set(rawFixes.map(\.persistentModelID))
        let originalLoopID = fixture.loop.id
        let evidence = try fixture.repository.journeyEvidence(onDayWithKey: fixture.day.dayKey)
        XCTAssertEqual(evidence.samples.count, 44)
        XCTAssertLessThan(evidence.visits.count, 320, "Unrelated nil-departure history must not fill the selected day's repair query")
        let windows = MultimodalJourneyFixture.windows(samples: evidence.samples)
        let changed = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertGreaterThan(changed.count, 1)
        XCTAssertFalse(try fixture.context.fetch(FetchDescriptor<MoveSegment>()).contains { $0.id == originalLoopID })
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        let remainingHistory = try fixture.context.fetch(FetchDescriptor<VisitPlace>()).filter { historicalValues[$0.id] != nil }
        XCTAssertEqual(remainingHistory.count, 320)
        for place in remainingHistory {
            XCTAssertNil(place.departureDate)
            XCTAssertEqual("\(place.arrivalDate.timeIntervalSinceReferenceDate)|\(place.latitude)|\(place.longitude)|\(place.userLabel ?? "")", historicalValues[place.id])
        }
    }

    func testSelectedDayRepairRetainsMoreThanFourThousandGenuineOSFixes() throws {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "fixture-phone")
        let day = DayTimeline(dayStart: MultimodalJourneyFixture.start)
        context.insert(day)
        let firstTimestamp = day.dayStart.addingTimeInterval(6 * 60 * 60)
        let samples = (0..<4_005).map { index in
            let location = makeLocation(latitude: 52.0 + Double(index) * 0.0001, longitude: 13.0,
                                        speed: 1.2, timestamp: firstTimestamp.addingTimeInterval(Double(index) * 10))
            let sample = LocationSample(location: location, source: .significantChange,
                                        dedupeKey: "many-raw-fixes-\(index)", deviceIdentifier: "fixture-phone")
            sample.dayTimeline = day
            context.insert(sample)
            return sample
        }
        try context.save()
        let originalIDs = Set(samples.map(\.persistentModelID))
        let originalValues = samples.map { "\($0.timestamp.timeIntervalSinceReferenceDate)|\($0.latitude)|\($0.longitude)|\($0.sourceRawValue)" }
        let evidence = try repository.journeyEvidence(onDayWithKey: day.dayKey)
        XCTAssertEqual(evidence.samples.count, samples.count, "Fetching must batch actual observations instead of imposing a 4,000-record day limit")
        let windows = JourneyEvidenceSegmentation.windows(samples: evidence.samples.map(TimelineSampleSnapshot.init))
        XCTAssertFalse(windows.isEmpty)
        let representedKeys = Set(windows.flatMap(\.samples).map(\.dedupeKey))
        XCTAssertEqual(representedKeys, Set(samples.map(\.dedupeKey)), "Segmentation must retain every captured fix")
        let changed = try repository.reconcileJourney(windows: windows, onDayWithKey: day.dayKey, replacingExisting: true)
        XCTAssertFalse(changed.isEmpty)
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        XCTAssertEqual(samples.map { "\($0.timestamp.timeIntervalSinceReferenceDate)|\($0.latitude)|\($0.longitude)|\($0.sourceRawValue)" }, originalValues)
        XCTAssertTrue(samples.allSatisfy { $0.dayTimeline?.dayKey == day.dayKey })
    }

    func testConfirmedRepairRemovesOvernightThreeMeterNoiseWithoutDeletingRawFixes() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 2, 3], duration: (6 * 60 + 16) * 60, existingNoise: true)
        let originalIDs = Set(fixture.samples.map(\.persistentModelID))
        let originalValues = fixture.samples.map { "\($0.timestamp)|\($0.latitude)|\($0.longitude)|\($0.horizontalAccuracy)|\($0.dayTimeline?.dayKey ?? "")" }
        let changed = try fixture.repository.reconcileJourney(windows: [fixture.window], onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertTrue(changed.isEmpty, "Stationary uncertainty must not create a replacement movement")
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        XCTAssertEqual(fixture.samples.map { "\($0.timestamp)|\($0.latitude)|\($0.longitude)|\($0.horizontalAccuracy)|\($0.dayTimeline?.dayKey ?? "")" }, originalValues)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.moveSegment == nil })
    }

    func testNinetyMinuteTwentyMeterUncertainWindowDoesNotBecomeJourney() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 12, 20], duration: 91 * 60, existingNoise: false)
        let originalIDs = Set(fixture.samples.map(\.persistentModelID))
        XCTAssertTrue(try fixture.repository.reconcileJourney(windows: [fixture.window], onDayWithKey: fixture.day.dayKey, replacingExisting: false).isEmpty)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.dayTimeline?.dayKey == fixture.day.dayKey && $0.moveSegment == nil })
    }

    func testSameOriginLoopRetainsIntermediateFiveHundredMeterExcursion() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 500, 0], duration: 60 * 60, existingNoise: false)
        let originalIDs = Set(fixture.samples.map(\.persistentModelID))
        let changed = try fixture.repository.reconcileJourney(windows: [fixture.window], onDayWithKey: fixture.day.dayKey, replacingExisting: false)
        let move = try XCTUnwrap(changed.first)
        XCTAssertEqual(changed.count, 1)
        XCTAssertGreaterThan(move.distanceMeters, 900)
        XCTAssertEqual(MoveRouteGeometry.rawCoordinates(for: move).count, 3)
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.dayTimeline?.dayKey == fixture.day.dayKey })
    }

    func testNoiseRepairPreservesManualImportedAndHealthRoutes() throws {
        for source in ["manual", "imported", "health"] {
            let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 2, 3], duration: 6 * 60 * 60, existingNoise: true)
            let move = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<MoveSegment>()).first)
            switch source {
            case "manual": move.setTransportMode(.walking, provenance: .manual)
            case "imported": move.importedRouteData = Data([1])
            default: fixture.samples[0].source = .healthWorkoutRoute
            }
            try fixture.context.save()
            let window = ReconstructedJourneyWindow(kind: .unknown, samples: fixture.samples.map(TimelineSampleSnapshot.init),
                                                    startDate: fixture.window.startDate, endDate: fixture.window.endDate,
                                                    transportMode: .unknown, confidence: .weak)
            XCTAssertTrue(try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: true).isEmpty, source)
            XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 1, source)
            XCTAssertTrue(fixture.samples.allSatisfy { $0.moveSegment?.id == move.id }, source)
        }
    }

    func testNoiseRepairDoesNotDeletePartiallyCoveredAutomaticHistory() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 2, 3], duration: 6 * 60 * 60, existingNoise: true)
        let move = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<MoveSegment>()).first)
        let covered = Array(fixture.samples.prefix(2))
        let partial = ReconstructedJourneyWindow(kind: .unknown, samples: covered.map(TimelineSampleSnapshot.init),
                                                 startDate: covered[0].timestamp, endDate: covered[1].timestamp,
                                                 transportMode: .unknown, confidence: .weak)
        XCTAssertTrue(try fixture.repository.reconcileJourney(windows: [partial], onDayWithKey: fixture.day.dayKey, replacingExisting: true).isEmpty)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.moveSegment?.id == move.id })
    }

    func testUnobservedThreeHourIntervalDoesNotInventMoveOrVisit() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 500], duration: 3 * 60 * 60, existingNoise: false)
        let originalIDs = Set(fixture.samples.map(\.persistentModelID))
        let originalValues = fixture.samples.map(TimelineSampleSnapshot.init)
        let window = ReconstructedJourneyWindow(kind: .unobserved, samples: originalValues,
                                                startDate: fixture.window.startDate, endDate: fixture.window.endDate,
                                                transportMode: .unknown, confidence: .weak)
        _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<VisitPlace>()), 0)
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        XCTAssertEqual(fixture.samples.map(TimelineSampleSnapshot.init), originalValues)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.dayTimeline?.dayKey == fixture.day.dayKey })
    }

    func testWeakThreeHourStayCreatesOneApproximateAreaAndIsIdempotent() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 500], duration: 3 * 60 * 60, existingNoise: false)
        let originalIDs = Set(fixture.samples.map(\.persistentModelID))
        let originalValues = fixture.samples.map(TimelineSampleSnapshot.init)
        let window = ReconstructedJourneyWindow(kind: .stationary, samples: originalValues,
                                                startDate: fixture.window.startDate, endDate: fixture.window.endDate,
                                                transportMode: .stationary, confidence: .weak)
        _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        let places = try fixture.context.fetch(FetchDescriptor<VisitPlace>())
        XCTAssertEqual(places.count, 1)
        let place = try XCTUnwrap(places.first)
        let originalPlaceID = place.id
        XCTAssertEqual(place.provenance, .inferredLocationSamples)
        XCTAssertNil(place.autoLabel, "Moves has no name for this place")
        XCTAssertGreaterThanOrEqual(place.horizontalAccuracy, 400, "A possible stay must cover the observed area instead of claiming a precise venue")
        XCTAssertEqual(place.arrivalDate, fixture.window.startDate)
        XCTAssertEqual(place.departureDate, fixture.window.endDate)
        _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: false)
        let replayed = try fixture.context.fetch(FetchDescriptor<VisitPlace>())
        XCTAssertEqual(replayed.count, 1)
        XCTAssertEqual(replayed.first?.id, originalPlaceID)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 0)
        XCTAssertEqual(Set(try fixture.context.fetch(FetchDescriptor<LocationSample>()).map(\.persistentModelID)), originalIDs)
        XCTAssertEqual(fixture.samples.map(TimelineSampleSnapshot.init), originalValues)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.dayTimeline?.dayKey == fixture.day.dayKey })
    }

    private func makeLocalJourneyPersistenceFixture(offsetsMeters: [Double], duration: TimeInterval, existingNoise: Bool) throws -> (
        context: ModelContext, repository: SwiftDataTimelineRepository, day: DayTimeline,
        samples: [LocationSample], window: ReconstructedJourneyWindow
    ) {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "fixture-phone")
        let day = DayTimeline(dayStart: MultimodalJourneyFixture.start)
        context.insert(day)
        let start = day.dayStart.addingTimeInterval(60 * 60)
        let samples = offsetsMeters.enumerated().map { index, offset in
            let location = CLLocation(coordinate: CLLocationCoordinate2D(latitude: 52 + offset / 111_320, longitude: 13),
                                      altitude: 10, horizontalAccuracy: 5, verticalAccuracy: 5, course: -1, speed: -1,
                                      timestamp: start.addingTimeInterval(duration * Double(index) / Double(offsetsMeters.count - 1)))
            let sample = LocationSample(location: location, source: .significantChange,
                                        dedupeKey: "local-noise-\(index)", deviceIdentifier: "fixture-phone")
            sample.dayTimeline = day
            context.insert(sample)
            return sample
        }
        if existingNoise {
            let move = MoveSegment(dedupeKey: "journey-v2|fixture-phone|\(start.timeIntervalSince1970)",
                                   startDate: start, endDate: start.addingTimeInterval(duration),
                                   transportMode: .unknown, distanceMeters: 3, stepCount: nil)
            move.deviceIdentifier = "fixture-phone"
            move.dayTimeline = day
            context.insert(move)
            for sample in samples { sample.moveSegment = move }
        }
        try context.save()
        let window = ReconstructedJourneyWindow(kind: .unknown, samples: samples.map(TimelineSampleSnapshot.init),
                                                startDate: start, endDate: start.addingTimeInterval(duration),
                                                transportMode: .unknown, confidence: .weak)
        return (context, repository, day, samples, window)
    }

    func testJourneyReplayProtectsManualCommentedImportedAndHealthHistory() throws {
        for protection in ["manual", "comment", "imported", "health", "precise"] {
            let fixture = try makeMultimodalPersistenceFixture()
            switch protection {
            case "manual": fixture.loop.setTransportMode(.automotive, provenance: .manual)
            case "comment": fixture.loop.comment = "Keep this journey"
            case "imported": fixture.loop.importedRouteData = Data([1])
            case "health": fixture.samples[0].source = .healthWorkoutRoute
            default: fixture.samples[0].source = .routeTracking
            }
            try fixture.context.save()
            let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
            XCTAssertTrue(try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true).isEmpty, protection)
            XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 1, protection)
            XCTAssertTrue(fixture.samples.allSatisfy { $0.moveSegment?.id == fixture.loop.id }, protection)
        }
    }

    func testPartialProtectedIntervalDoesNotLeaveOverlappingCoarseHistory() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
        let manual = MoveSegment(dedupeKey: "protected-interior", startDate: fixture.loop.startDate.addingTimeInterval(20 * 60),
                                 endDate: fixture.loop.startDate.addingTimeInterval(30 * 60), transportMode: .walking,
                                 distanceMeters: 100, stepCount: nil)
        manual.deviceIdentifier = "fixture-phone"
        manual.dayTimeline = fixture.day
        manual.setTransportMode(.walking, provenance: .manual)
        fixture.context.insert(manual)
        try fixture.context.save()
        let changed = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        XCTAssertTrue(changed.isEmpty)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 2)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.moveSegment?.id == fixture.loop.id })
    }

    func testJourneyReplayRefusesStaleEvidenceBeforeMutatingHistory() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
        fixture.samples[0].longitude += 0.001
        try fixture.context.save()
        XCTAssertThrowsError(try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)) {
            guard case JourneyReconstructionError.staleEvidence = $0 else {
                return XCTFail("Expected staleEvidence, received \($0)")
            }
        }
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
        XCTAssertTrue(fixture.samples.allSatisfy { $0.moveSegment?.id == fixture.loop.id })
    }

    func testJourneyReplayValidatesLeadingEvidenceAndRejectsItsRemoval() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(
            offsetsMeters: [0, 200, 400], duration: 180, existingNoise: false
        )
        let originals = fixture.samples.map(TimelineSampleSnapshot.init)
        let start = fixture.window.startDate.addingTimeInterval(30)
        let end = fixture.window.endDate
        let window = ReconstructedJourneyWindow(
            kind: .movement, samples: originals, startDate: start, endDate: end,
            transportMode: .walking, confidence: .supported
        )
        let originalMove = try XCTUnwrap(fixture.repository.reconcileJourney(
            windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: true
        ).first)
        XCTAssertEqual(originalMove.startDate, start)
        XCTAssertEqual(originalMove.endDate, end)
        XCTAssertEqual(Set(originalMove.samples.map(\.dedupeKey)), Set(originals.map(\.dedupeKey)))
        XCTAssertTrue(fixture.samples.allSatisfy { $0.dayTimeline?.dayKey == fixture.day.dayKey })

        fixture.context.delete(fixture.samples[0])
        try fixture.context.save()
        XCTAssertThrowsError(try fixture.repository.reconcileJourney(
            windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: true
        )) {
            guard case JourneyReconstructionError.staleEvidence = $0 else {
                return XCTFail("Expected staleEvidence, received \($0)")
            }
        }
        let moves = try fixture.context.fetch(FetchDescriptor<MoveSegment>())
        XCTAssertEqual(moves.map(\.id), [originalMove.id])
        XCTAssertEqual(moves.first?.startDate, start)
        XCTAssertEqual(moves.first?.endDate, end)
        XCTAssertTrue(fixture.samples.dropFirst().allSatisfy { $0.moveSegment?.id == originalMove.id })
    }

    func testRepairRecognizesExistingInferredStayAndLateVisitWithoutChangingEvidence() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 5, 0], duration: 600, existingNoise: false)
        let snapshots = fixture.samples.map(TimelineSampleSnapshot.init)
        let window = ReconstructedJourneyWindow(kind: .stationary, samples: snapshots,
            startDate: fixture.window.startDate, endDate: fixture.window.endDate,
            transportMode: .stationary, confidence: .weak)
        _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        let original = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<VisitPlace>()).first)
        XCTAssertNil(original.regularPlaceID)
        let home = KnownLocation(name: "Home", latitude: snapshots[0].latitude, longitude: snapshots[0].longitude, radiusMeters: 50)
        fixture.context.insert(home)
        try fixture.context.save()
        _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: false)
        XCTAssertEqual(original.regularPlaceID, home.id)
        XCTAssertEqual(original.regularPlaceName, "Home")
        let confirmed = try fixture.repository.addOrUpdateVisit(from: MockVisit(coordinate: original.coordinate,
            horizontalAccuracy: 10, arrivalDate: original.arrivalDate.addingTimeInterval(30),
            departureDate: try XCTUnwrap(original.departureDate)))
        XCTAssertEqual(confirmed.id, original.id)
        XCTAssertEqual(confirmed.regularPlaceID, home.id)
        XCTAssertNil(confirmed.autoLabel)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<VisitPlace>()), 1)
        XCTAssertEqual(fixture.samples.map(TimelineSampleSnapshot.init), snapshots)
    }

    /// A terminal layover: the observed visit and the recorded fixes lie 115 m apart.
    func testStopInsideAnObservedStayIsNotListedTwice() throws {
        for order in ["visit first", "visit last", "already stored twice"] {
            let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 5], duration: 51 * 60, existingNoise: false)
            let window = ReconstructedJourneyWindow(kind: .stationary, samples: fixture.window.samples,
                startDate: fixture.window.startDate, endDate: fixture.window.endDate,
                transportMode: .stationary, confidence: .supported)
            let coordinate = CLLocationCoordinate2D(latitude: 52 + 115 / 111_320, longitude: 13)
            let visit = MockVisit(coordinate: coordinate, horizontalAccuracy: 20,
                                  arrivalDate: window.startDate.addingTimeInterval(-30),
                                  departureDate: window.endDate.addingTimeInterval(29 * 60))
            func reconcile() throws {
                _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey,
                                                            replacingExisting: true)
            }
            switch order {
            case "visit first":
                _ = try fixture.repository.addOrUpdateVisit(from: visit)
                try reconcile()
            case "visit last":
                try reconcile()
                _ = try fixture.repository.addOrUpdateVisit(from: visit)
            default:
                try reconcile()
                let observed = VisitPlace(arrivalDate: visit.arrivalDate, departureDate: visit.departureDate,
                                          latitude: coordinate.latitude, longitude: coordinate.longitude,
                                          horizontalAccuracy: 20)
                observed.deviceIdentifier = "fixture-phone"
                observed.dayTimeline = fixture.day
                fixture.context.insert(observed)
                try fixture.context.save()
                try reconcile()
            }
            let places = try fixture.context.fetch(FetchDescriptor<VisitPlace>())
            XCTAssertEqual(places.count, 1, order)
            XCTAssertEqual(places.first?.departureDate, visit.departureDate, order)
        }
    }

    /// An arrival reported twice 115 m apart: one visit was later closed by
    /// estimate, the other completed by the system.
    func testEstimatedVisitInsideAnObservedStayIsMergedAndKeepsItsMove() throws {
        for order in ["system visit last", "already stored twice"] {
            let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 5], duration: 51 * 60, existingNoise: false)
            let arrival = fixture.window.startDate
            let estimated = VisitPlace(arrivalDate: arrival, departureDate: fixture.window.endDate,
                                       latitude: 52, longitude: 13, horizontalAccuracy: 20)
            estimated.departureIsInferred = true
            estimated.deviceIdentifier = "fixture-phone"
            estimated.dayTimeline = fixture.day
            fixture.context.insert(estimated)
            let flight = MoveSegment(dedupeKey: "flight", startDate: arrival.addingTimeInterval(-90 * 60),
                                     endDate: arrival, transportMode: .plane, distanceMeters: 600_000, stepCount: nil)
            flight.deviceIdentifier = "fixture-phone"
            flight.dayTimeline = fixture.day
            flight.endPlace = estimated
            fixture.context.insert(flight)
            try fixture.context.save()

            let departure = fixture.window.endDate.addingTimeInterval(29 * 60)
            let coordinate = CLLocationCoordinate2D(latitude: 52 + 115 / 111_320, longitude: 13)
            if order == "system visit last" {
                _ = try fixture.repository.addOrUpdateVisit(from: MockVisit(
                    coordinate: coordinate, horizontalAccuracy: 20, arrivalDate: arrival, departureDate: departure))
            } else {
                let observed = VisitPlace(arrivalDate: arrival, departureDate: departure,
                                          latitude: coordinate.latitude, longitude: coordinate.longitude,
                                          horizontalAccuracy: 20)
                observed.deviceIdentifier = "fixture-phone"
                observed.dayTimeline = fixture.day
                fixture.context.insert(observed)
                try fixture.context.save()
                let window = ReconstructedJourneyWindow(kind: .stationary, samples: fixture.window.samples,
                    startDate: arrival, endDate: fixture.window.endDate,
                    transportMode: .stationary, confidence: .supported)
                _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey,
                                                            replacingExisting: true)
            }
            let places = try fixture.context.fetch(FetchDescriptor<VisitPlace>())
            XCTAssertEqual(places.count, 1, order)
            XCTAssertEqual(places.first?.departureDate, departure, order)
            XCTAssertEqual(flight.endPlace?.id, places.first?.id, order)
        }
    }

    func testWeakStayDoesNotNameBroadAreaFromOnePreciseAnchor() throws {
        let fixture = try makeLocalJourneyPersistenceFixture(offsetsMeters: [0, 500], duration: 600, existingNoise: false)
        let first = fixture.samples[0]
        let home = KnownLocation(name: "Home", latitude: first.latitude, longitude: first.longitude, radiusMeters: 50)
        fixture.context.insert(home)
        try fixture.context.save()
        let window = ReconstructedJourneyWindow(kind: .stationary, samples: fixture.samples.map(TimelineSampleSnapshot.init),
            startDate: fixture.window.startDate, endDate: fixture.window.endDate,
            transportMode: .stationary, confidence: .weak)
        _ = try fixture.repository.reconcileJourney(windows: [window], onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        let stay = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<VisitPlace>()).first)
        XCTAssertNil(stay.regularPlaceID)
        XCTAssertNil(stay.autoLabel)
    }

    func testLateCLVisitUpgradesInferredStationaryStopWithoutDuplication() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
        _ = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        let inferred = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<VisitPlace>()).first { $0.provenance == .inferredLocationSamples })
        let count = try fixture.context.fetchCount(FetchDescriptor<VisitPlace>())
        let oldID = inferred.id
        let confirmed = try fixture.repository.addOrUpdateVisit(from: MockVisit(
            coordinate: inferred.coordinate, horizontalAccuracy: 10,
            arrivalDate: inferred.arrivalDate.addingTimeInterval(30),
            departureDate: inferred.departureDate ?? inferred.arrivalDate.addingTimeInterval(300)
        ))
        XCTAssertEqual(confirmed.id, oldID)
        XCTAssertEqual(confirmed.provenance, .moves)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<VisitPlace>()), count)
        _ = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: false)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<VisitPlace>()), count)
    }

    func testAccessWalkSplitReplacesTheUnsplitLegAndReplaysIdempotently() throws {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "phone")
        let day = DayTimeline(dayStart: Calendar.current.startOfDay(for: AccessWalkFixture.start))
        context.insert(day)
        let snapshots = AccessWalkFixture.snapshots()
        for snapshot in snapshots {
            let sample = LocationSample(location: JourneyEvidenceSegmentation.location(snapshot),
                                        source: .significantChange, dedupeKey: snapshot.dedupeKey, deviceIdentifier: "phone")
            sample.dayTimeline = day
            context.insert(sample)
        }
        try context.save()
        let whole = AccessWalkFixture.window()
        _ = try repository.reconcileJourney(windows: [whole], onDayWithKey: day.dayKey, replacingExisting: false)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MoveSegment>()), 1)
        let split = JourneyEvidenceSegmentation.splitAtSustainedModeChanges(whole, motion: AccessWalkFixture.motion())
        XCTAssertEqual(split.count, 2)
        _ = try repository.reconcileJourney(windows: split, onDayWithKey: day.dayKey, replacingExisting: false)
        let moves = try context.fetch(FetchDescriptor<MoveSegment>(sortBy: [SortDescriptor(\.startDate)]))
        XCTAssertEqual(moves.map(\.transportMode), [.walking, .automotive])
        let replay = try repository.reconcileJourney(windows: split, onDayWithKey: day.dayKey, replacingExisting: false)
        XCTAssertTrue(replay.isEmpty)
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<MoveSegment>()).map(\.id)), Set(moves.map(\.id)))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<LocationSample>()), snapshots.count)
    }

    func testAutomaticMoveLearnsRepeatedManualModeForTheSameConnection() throws {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "phone")
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        func place(_ latitude: Double, _ date: Date) -> VisitPlace {
            let place = VisitPlace(arrivalDate: date, departureDate: date.addingTimeInterval(60),
                                   latitude: latitude, longitude: 10, horizontalAccuracy: 20)
            place.deviceIdentifier = "phone"
            context.insert(place)
            return place
        }
        var manualMoves: [MoveSegment] = []
        func addManual(_ mode: TransportMode, day: Double, reversed: Bool = false) throws {
            let date = base.addingTimeInterval(day * 86_400)
            let move = MoveSegment(dedupeKey: "manual-\(manualMoves.count)", startDate: date,
                                   endDate: date.addingTimeInterval(1_200), transportMode: mode,
                                   distanceMeters: 11_500, stepCount: nil)
            move.setTransportMode(mode, provenance: .manual)
            context.insert(move)
            move.startPlace = place(reversed ? 50.1 : 50.001, date)
            move.endPlace = place(reversed ? 50.001 : 50.1, date.addingTimeInterval(1_200))
            manualMoves.append(move)
            try context.save()
        }
        var day = 10.0
        func record(_ mode: TransportMode, to latitude: Double = 50.1) throws -> MoveSegment {
            let date = base.addingTimeInterval(day * 86_400)
            day += 1
            return try repository.upsertMove(
                startPlace: place(50, date.addingTimeInterval(-60)), endPlace: place(latitude, date.addingTimeInterval(1_200)),
                startDate: date, endDate: date.addingTimeInterval(1_200), transportMode: mode,
                distanceMeters: 11_200, stepCount: nil, samples: [])
        }

        try addManual(.train, day: 0)
        XCTAssertEqual(try record(.automotive).transportMode, .automotive, "One correction is not a habit")
        try addManual(.train, day: 1, reversed: true)
        let learned = try record(.automotive)
        XCTAssertEqual(learned.transportMode, .train)
        XCTAssertEqual(learned.transportModeProvenance, .automatic)
        XCTAssertEqual(try record(.unknown).transportMode, .train)
        XCTAssertEqual(try record(.cycling).transportMode, .cycling)
        XCTAssertEqual(try record(.automotive, to: 50.11).transportMode, .automotive, "Different destination")
        XCTAssertTrue(manualMoves.allSatisfy { $0.transportMode == .train && $0.transportModeProvenance == .manual })

        try addManual(.cycling, day: 2)
        try addManual(.cycling, day: 3)
        XCTAssertEqual(try record(.automotive).transportMode, .automotive, "No single most common choice")
        for offset in 4..<7 { try addManual(.plane, day: Double(offset)) }
        XCTAssertEqual(try record(.automotive).transportMode, .automotive, "Plane is never learned")
    }

    func testReconstructedLegLearnsRepeatedManualMode() throws {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "phone")
        let start = AccessWalkFixture.start
        let snapshots = AccessWalkFixture.snapshots()
        let coordinates = [try XCTUnwrap(snapshots.first).coordinate, try XCTUnwrap(snapshots.last).coordinate]
        let distance = JourneyEvidenceSegmentation.location(snapshots[0])
            .distance(from: JourneyEvidenceSegmentation.location(snapshots[snapshots.count - 1]))
        for index in 0..<2 {
            let date = start.addingTimeInterval(Double(index - 5) * 86_400)
            let move = MoveSegment(dedupeKey: "manual-\(index)", startDate: date, endDate: date.addingTimeInterval(900),
                                   transportMode: .motorcycle, distanceMeters: distance, stepCount: nil)
            move.setTransportMode(.motorcycle, provenance: .manual)
            move.reconstructionAnchorsData = try JSONEncoder().encode(coordinates.map(RouteCoordinateStoragePoint.init))
            context.insert(move)
        }
        let day = DayTimeline(dayStart: Calendar.current.startOfDay(for: start))
        context.insert(day)
        for snapshot in snapshots {
            let sample = LocationSample(location: JourneyEvidenceSegmentation.location(snapshot),
                                        source: .significantChange, dedupeKey: snapshot.dedupeKey, deviceIdentifier: "phone")
            sample.dayTimeline = day
            context.insert(sample)
        }
        try context.save()
        let window = ReconstructedJourneyWindow(kind: .movement, samples: snapshots, startDate: start,
                                                endDate: start.addingTimeInterval(960),
                                                transportMode: .automotive, confidence: .weak)
        let changed = try repository.reconcileJourney(windows: [window], onDayWithKey: day.dayKey, replacingExisting: false)
        XCTAssertEqual(changed.map(\.transportMode), [.motorcycle])
        XCTAssertEqual(changed.map(\.transportModeProvenance), [.automatic])
        XCTAssertTrue(try repository.reconcileJourney(windows: [window], onDayWithKey: day.dayKey, replacingExisting: false).isEmpty)
    }

    func testJourneyReplayExtendsSupportedDwellAndRemovesOnlyUneditedObsoleteDwell() throws {
        let fixture = try makeMultimodalPersistenceFixture()
        let windows = MultimodalJourneyFixture.windows(samples: fixture.samples)
        _ = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: true)
        let inferred = try fixture.context.fetch(FetchDescriptor<VisitPlace>(sortBy: [SortDescriptor(\.arrivalDate)]))
            .filter { $0.provenance == .inferredLocationSamples }
        // Only a stop between two movements is inside the evidence window once
        // the stationary windows are withheld; the fetch order is arbitrary.
        let moving = windows.filter { $0.kind != .stationary }
        let firstStart = try XCTUnwrap(moving.map(\.startDate).min())
        let lastEnd = try XCTUnwrap(moving.map(\.endDate).max())
        let place = try XCTUnwrap(inferred.first {
            $0.arrivalDate >= firstStart && ($0.departureDate ?? .distantFuture) <= lastEnd
        })
        let originalArrival = place.arrivalDate
        let originalDeparture = place.departureDate
        let originalID = place.id
        place.arrivalDate = place.arrivalDate.addingTimeInterval(30)
        place.departureDate = place.departureDate?.addingTimeInterval(-30)
        try fixture.context.save()
        _ = try fixture.repository.reconcileJourney(windows: windows, onDayWithKey: fixture.day.dayKey, replacingExisting: false)
        XCTAssertEqual(place.id, originalID)
        XCTAssertEqual(place.arrivalDate, originalArrival)
        XCTAssertEqual(place.departureDate, originalDeparture)
        // A leg into an annotated stop is protected, and so is the stop at its
        // other end; annotate one that is not a neighbor.
        let protected = try XCTUnwrap(inferred.last { other in
            other.id != originalID && !(other.incomingMoves + other.outgoingMoves).contains {
                $0.startPlace?.id == originalID || $0.endPlace?.id == originalID
            }
        })
        protected.userLabel = "Keep this annotation"
        try fixture.context.save()
        let withoutStays = windows.filter { $0.kind != .stationary }
        _ = try fixture.repository.reconcileJourney(windows: withoutStays, onDayWithKey: fixture.day.dayKey, replacingExisting: false)
        let remaining = try fixture.context.fetch(FetchDescriptor<VisitPlace>())
        XCTAssertFalse(remaining.contains { $0.id == originalID })
        XCTAssertFalse(fixture.day.places.contains { $0.id == originalID }, "Removed inferred stops must also leave the day's inverse collection")
        XCTAssertTrue(remaining.contains { $0.id == protected.id && $0.userLabel == "Keep this annotation" })
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<LocationSample>()), fixture.samples.count)
    }

    func testGPSFallbackKeepsSparseCarMotorizedDespiteStoppedSamples() {
        let leg = Array(SanitizedSparseJourneyFixture.locations()[7...10])
        XCTAssertEqual(TransportEvidenceResolver.gpsCandidate(locations: leg), .automotive,
                       "A precise fast reading corroborated by the traveled coordinates must not be diluted into Cycling")
    }

    func testGPSFallbackDoesNotClaimRailFromSparseMotorizedSpeedsAlone() {
        let outbound = Array(SanitizedSparseJourneyFixture.locations()[11...23])
        let inbound = Array(SanitizedSparseJourneyFixture.locations()[24...37])
        for leg in [outbound, inbound] {
            let mode = TransportEvidenceResolver.gpsCandidate(locations: leg)
            XCTAssertEqual(mode, .automotive, "This remains a provisional motorized candidate without independent rail evidence")
        }
    }

    func testGPSFallbackLeavesSlowReturnConnectionAmbiguous() {
        let leg = Array(SanitizedSparseJourneyFixture.locations()[37...40])
        XCTAssertEqual(TransportEvidenceResolver.gpsCandidate(locations: leg), .unknown,
                       "Sparse covered movement cannot distinguish slow road travel from running or cycling")
    }

    func testGPSFallbackPreservesWalkingAndRejectsOneImpossibleSpeed() async {
        let start = Date(timeIntervalSince1970: 1_710_000_000)
        let walking = (0..<5).map { index in
            makeLocation(latitude: 52 + Double(index) * 0.0012, longitude: 13,
                         speed: index == 2 ? 150 : 1.2,
                         timestamp: start.addingTimeInterval(Double(index) * 120))
        }
        XCTAssertEqual(TransportEvidenceResolver.gpsCandidate(locations: walking), .walking)
        let mode = await CoreMotionTransportClassifier().classifyTransport(start: start, end: start.addingTimeInterval(480), locations: walking)
        XCTAssertEqual(mode, .walking)
    }

    func testRailwayTrackDecoderExcludesInactiveRailAndNonMotorizedPaths() throws {
        let geometry: [[String: Double]] = [["lat": 40, "lon": -80], ["lat": 40, "lon": -79.99]]
        let rejectedRailTags: [[String: String]] = [
            ["railway": "disused"], ["disused:railway": "rail"], ["railway": "abandoned"],
            ["railway": "construction", "construction": "rail"], ["railway": "rail", "disused": "yes"],
            ["railway": "tram"], ["railway": "rail", "service": "yard"],
            ["railway": "rail", "service": "siding"]
        ]
        var elements: [[String: Any]] = [
            ["type": "way", "id": 1, "tags": ["railway": "rail"], "geometry": geometry],
            ["type": "way", "id": 2, "tags": ["highway": "residential"], "geometry": geometry],
            ["type": "way", "id": 3, "tags": ["highway": "footway"], "geometry": geometry],
            ["type": "way", "id": 4, "tags": ["highway": "path"], "geometry": geometry],
            ["type": "way", "id": 5, "tags": ["highway": "cycleway"], "geometry": geometry],
            ["type": "way", "id": 6, "tags": ["highway": "residential", "access": "no"], "geometry": geometry],
            ["type": "way", "id": 7, "tags": ["highway": "track"], "geometry": geometry]
        ]
        elements += rejectedRailTags.enumerated().map { index, tags in
            ["type": "way", "id": index + 10, "tags": tags, "geometry": geometry] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: ["elements": elements])
        let network = try RailwayTrackEvidence.decode(data)
        XCTAssertEqual(network.railway.count, 1)
        XCTAssertEqual(network.railway.first?.count, 2)
    }

    func testRailRouteFollowsCurvedTrackAcrossConnectedWays() throws {
        func point(_ latitude: Double, _ longitude: Double) -> CLLocationCoordinate2D {
            .init(latitude: latitude, longitude: longitude)
        }
        // A bend to the north, split into two ways that share a node, and an
        // unconnected parallel track beside the start.
        let network = RailwayTrackEvidence.Network(railway: [
            [point(52.000, 10.000), point(52.010, 10.020), point(52.015, 10.050)],
            [point(52.015, 10.050), point(52.010, 10.080), point(52.000, 10.100)],
            [point(51.999, 10.000), point(51.999, 10.010)]
        ])
        let route = try XCTUnwrap(RailRouteGeometry.coordinates(
            following: [point(52.0001, 10.000), point(52.0001, 10.100)], network: network))

        XCTAssertEqual(route.map(\.latitude).max() ?? 0, 52.015, accuracy: 0.000_001)
        XCTAssertEqual(route.last?.longitude ?? 0, 10.100, accuracy: 0.000_001)
        XCTAssertNil(RailRouteGeometry.coordinates(
            following: [point(53.0, 10.0), point(53.0, 10.1)], network: network), "No track nearby")
    }

    func testRailRoutingAreasCoverTheTripAndRefuseContinentSizedOnes() throws {
        let trip = (0...20).map { CLLocationCoordinate2D(latitude: 52.0, longitude: 10.0 + Double($0) * 0.05) }
        let areas = try XCTUnwrap(RailwayTrackEvidence.routingAreas(for: trip))
        XCTAssertTrue(trip.allSatisfy { coordinate in
            areas.contains { $0.contains([CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)]) }
        })
        XCTAssertNil(RailwayTrackEvidence.routingAreas(for: [
            .init(latitude: 48.1, longitude: 11.6), .init(latitude: 53.5, longitude: 10.0)
        ]))
    }

    func testRailwayTrackDecoderNeverBridgesMissingGeometry() throws {
        let geometry: [Any] = [
            ["lat": 40.0, "lon": -80.0], ["lat": 40.0, "lon": -79.99], NSNull(),
            ["lat": 40.0, "lon": -79.95], ["lat": 40.0, "lon": -79.94]
        ]
        let data = try JSONSerialization.data(withJSONObject: ["elements": [
            ["type": "way", "tags": ["railway": "rail"], "geometry": geometry],
            ["type": "way", "tags": ["railway": "rail"]],
            ["type": "way", "tags": ["railway": "rail"], "geometry": [["lat": 40.0], ["lon": -80.0]]]
        ]])
        let network = try RailwayTrackEvidence.decode(data)
        XCTAssertEqual(network.railway.count, 2)
        XCTAssertTrue(network.railway.allSatisfy { $0.count == 2 })
        XCTAssertEqual(network.railway[0].last?.longitude, -79.99)
        XCTAssertEqual(network.railway[1].first?.longitude, -79.95)
    }

    func testRailwayTrackDecoderRejectsBrokenAndExplicitlyPartialResponses() throws {
        XCTAssertThrowsError(try RailwayTrackEvidence.decode(Data("{\"elements\":[".utf8)))
        let partial = try JSONSerialization.data(withJSONObject: [
            "remark": "runtime error: query incomplete", "elements": []
        ])
        XCTAssertThrowsError(try RailwayTrackEvidence.decode(partial))
    }

    // MARK: - Open intermediate visit reconciliation (#207)

    func testOutAndBackClosesOpenIntermediateVisitAndLinksBothCyclingLegs() async throws {
        let journey = try makeOpenVisitJourney()
        try journey.append(OutAndBackFixture.locations(start: journey.start))
        let originalID = journey.intermediate.id
        journey.intermediate.userLabel = "Intermediate"
        try journey.context.save()

        try await journey.reconcile()

        let moves = try journey.moves()
        XCTAssertEqual(moves.map(\.transportMode), [.cycling, .cycling])
        XCTAssertEqual(moves.first?.endPlace?.id, originalID)
        XCTAssertEqual(moves.last?.startPlace?.id, originalID)
        XCTAssertEqual(moves.last?.endPlace?.id, journey.homeAfter.id)
        XCTAssertEqual(moves.last?.stepCount, 375)
        XCTAssertEqual(journey.intermediate.id, originalID)
        XCTAssertEqual(journey.intermediate.userLabel, "Intermediate")
        XCTAssertEqual(journey.intermediate.arrivalDate, journey.at(OutAndBackFixture.arrival))
        let departure = try XCTUnwrap(journey.intermediate.departureDate)
        XCTAssertEqual(departure.timeIntervalSince(journey.intermediate.arrivalDate), 43 * 60, accuracy: 3 * 60)
        XCTAssertNil(journey.homeAfter.departureDate, "The next stay remains open and valid")
    }

    func testRepeatedOpenVisitReconciliationIsIdempotent() async throws {
        let journey = try makeOpenVisitJourney()
        try journey.append(OutAndBackFixture.locations(start: journey.start))
        try await journey.reconcile()
        let moveIDs = try journey.moves().map(\.id)
        let departure = journey.intermediate.departureDate
        let placeCount = try journey.context.fetchCount(FetchDescriptor<VisitPlace>())
        let sampleCount = try journey.context.fetchCount(FetchDescriptor<LocationSample>())

        try await journey.reconcile()
        try await journey.reconcile(replacingExisting: false)

        XCTAssertEqual(try journey.moves().map(\.id), moveIDs)
        XCTAssertEqual(journey.intermediate.departureDate, departure)
        XCTAssertEqual(try journey.moves().last?.startPlace?.id, journey.intermediate.id)
        XCTAssertEqual(try journey.context.fetchCount(FetchDescriptor<VisitPlace>()), placeCount)
        XCTAssertEqual(try journey.context.fetchCount(FetchDescriptor<LocationSample>()), sampleCount)
    }

    func testLateCLVisitDepartureConvergesWithoutDuplicates() async throws {
        let journey = try makeOpenVisitJourney()
        try journey.append(OutAndBackFixture.locations(start: journey.start))
        try await journey.reconcile()
        let placeCount = try journey.context.fetchCount(FetchDescriptor<VisitPlace>())
        let authoritative = journey.at(OutAndBackFixture.departure - 60)

        let updated = try journey.repository.addOrUpdateVisit(from: MockVisit(
            coordinate: journey.intermediate.coordinate, horizontalAccuracy: 20,
            arrivalDate: journey.at(OutAndBackFixture.arrival), departureDate: authoritative
        ))
        try await journey.reconcile()

        XCTAssertEqual(updated.id, journey.intermediate.id)
        XCTAssertEqual(journey.intermediate.departureDate, authoritative)
        XCTAssertEqual(try journey.context.fetchCount(FetchDescriptor<VisitPlace>()), placeCount)
        XCTAssertEqual(try journey.moves().count, 2)
        XCTAssertEqual(try journey.moves().last?.startPlace?.id, journey.intermediate.id)
    }

    func testOpenVisitIsClosedAcrossMidnight() async throws {
        let day = Calendar.current.startOfDay(for: OutAndBackFixture.start)
        let journey = try makeOpenVisitJourney(start: day.addingTimeInterval(24 * 3600 - 30 * 60))
        try journey.append(OutAndBackFixture.locations(start: journey.start))

        try await journey.reconcile(on: journey.at(OutAndBackFixture.departure))

        let departure = try XCTUnwrap(journey.intermediate.departureDate)
        XCTAssertEqual(departure.timeIntervalSince(journey.at(OutAndBackFixture.departure)), 0, accuracy: 3 * 60)
        let returnMove = try XCTUnwrap(journey.moves().last)
        XCTAssertEqual(returnMove.startPlace?.id, journey.intermediate.id)
        XCTAssertEqual(returnMove.transportMode, .cycling)
    }

    func testOpenVisitStaysOpenWithoutSupportedOriginFix() async throws {
        let journey = try makeOpenVisitJourney()
        var fixes = OutAndBackFixture.locations(start: journey.start)
        fixes[4] = OutAndBackFixture.location(meters: 1_700, speed: 0.3, at: journey.at(OutAndBackFixture.departure))
        try journey.append(fixes)

        try await journey.reconcile()

        XCTAssertNil(journey.intermediate.departureDate)
        XCTAssertFalse(try journey.moves().contains { $0.startPlace?.id == journey.intermediate.id })
    }

    func testOpenVisitIsNotClosedByAnotherDevice() async throws {
        let journey = try makeOpenVisitJourney()
        let fixes = OutAndBackFixture.locations(start: journey.start)
        try journey.append(Array(fixes.prefix(4)))
        let other = SwiftDataTimelineRepository(modelContext: journey.context, deviceIdentifier: "other-phone")
        _ = try other.appendSamples(from: Array(fixes.dropFirst(4)), source: .significantChange)

        try await journey.reconcile()

        XCTAssertNil(journey.intermediate.departureDate)
        XCTAssertFalse(try journey.moves().contains { $0.startPlace?.id == journey.intermediate.id })
    }

    func testOpenVisitIsNotLinkedAcrossAnInterveningVisit() async throws {
        let journey = try makeOpenVisitJourney()
        _ = try journey.repository.addOrUpdateVisit(from: MockVisit(
            coordinate: OutAndBackFixture.coordinate(meters: 5_000), horizontalAccuracy: 20,
            arrivalDate: journey.at(1_500), departureDate: journey.at(2_100)
        ))
        try journey.append(OutAndBackFixture.locations(start: journey.start))

        try await journey.reconcile()

        XCTAssertNil(journey.intermediate.departureDate)
        XCTAssertFalse(try journey.moves().contains { $0.startPlace?.id == journey.intermediate.id })
    }

    func testOpenVisitReconciliationPreservesManualTransportMode() async throws {
        let journey = try makeOpenVisitJourney()
        try journey.append(OutAndBackFixture.locations(start: journey.start))
        try await journey.reconcile()
        let returnMove = try XCTUnwrap(journey.moves().last)
        returnMove.setTransportMode(.automotive, provenance: .manual)
        try journey.context.save()

        try await journey.reconcile()

        XCTAssertEqual(try journey.moves().count, 2)
        XCTAssertEqual(try journey.moves().last?.id, returnMove.id)
        XCTAssertEqual(returnMove.transportMode, .automotive)
        XCTAssertEqual(returnMove.transportModeProvenance, .manual)
    }

    func testOpenVisitReconciliationPreservesImportedReturnRoute() async throws {
        let journey = try makeOpenVisitJourney()
        let samples = try journey.append(OutAndBackFixture.locations(start: journey.start))
        let imported = MoveSegment(
            dedupeKey: "imported-return", startDate: journey.at(OutAndBackFixture.departure),
            endDate: journey.at(OutAndBackFixture.returnArrival), transportMode: .walking,
            distanceMeters: 1_300, stepCount: nil
        )
        imported.deviceIdentifier = "fixture-phone"
        imported.importedRouteData = Data([1])
        imported.dayTimeline = samples.last?.dayTimeline
        journey.context.insert(imported)
        for sample in samples.suffix(4) { sample.moveSegment = imported }
        try journey.context.save()

        try await journey.reconcile()

        XCTAssertEqual(imported.importedRouteData, Data([1]))
        XCTAssertEqual(imported.transportMode, .walking)
        XCTAssertEqual(imported.startDate, journey.at(OutAndBackFixture.departure))
        XCTAssertEqual(imported.samples.count, 4)
        XCTAssertEqual(try journey.moves().filter { $0.startDate >= imported.startDate }.map(\.id), [imported.id])
    }

    @MainActor
    private struct OpenVisitJourney {
        let context: ModelContext
        let repository: SwiftDataTimelineRepository
        let start: Date
        let intermediate: VisitPlace
        let homeAfter: VisitPlace

        func at(_ offset: TimeInterval) -> Date { start.addingTimeInterval(offset) }

        @discardableResult
        func append(_ locations: [CLLocation]) throws -> [LocationSample] {
            try repository.appendSamples(from: locations, source: .significantChange)
        }

        func moves() throws -> [MoveSegment] {
            try context.fetch(FetchDescriptor<MoveSegment>(sortBy: [SortDescriptor(\.startDate)]))
        }

        /// The production selected-day path: bounded evidence, per-leg
        /// reconstruction, then atomic persistence.
        func reconcile(on date: Date? = nil, replacingExisting: Bool = true) async throws {
            let dayKey = DayTimeline.makeDayKey(for: date ?? start)
            let evidence = try repository.journeyEvidence(onDayWithKey: dayKey)
            let windows = await LocationSampleReconciliation().reconstruct(
                samples: evidence.samples, visits: evidence.visits,
                motionClassifier: OutAndBackClassifier(start: start), allowsRouteCorroboration: false
            )
            _ = try repository.reconcileJourney(windows: windows, onDayWithKey: dayKey,
                                                replacingExisting: replacingExisting)
        }
    }

    private func makeOpenVisitJourney(start: Date? = nil) throws -> OpenVisitJourney {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "fixture-phone")
        let start = start ?? Calendar.current.startOfDay(for: OutAndBackFixture.start).addingTimeInterval(12 * 3600)
        func visit(meters: Double, arrival: TimeInterval, departure: TimeInterval?) throws -> VisitPlace {
            try repository.addOrUpdateVisit(from: MockVisit(
                coordinate: OutAndBackFixture.coordinate(meters: meters), horizontalAccuracy: 20,
                arrivalDate: start.addingTimeInterval(arrival),
                departureDate: departure.map { start.addingTimeInterval($0) } ?? .distantFuture
            ))
        }
        _ = try visit(meters: 0, arrival: -3_600, departure: 0)
        let intermediate = try visit(meters: 1_300, arrival: OutAndBackFixture.arrival, departure: nil)
        let homeAfter = try visit(meters: 0, arrival: OutAndBackFixture.returnArrival, departure: nil)
        return OpenVisitJourney(context: context, repository: repository, start: start,
                                intermediate: intermediate, homeAfter: homeAfter)
    }

    private func makeMultimodalPersistenceFixture() throws -> (
        context: ModelContext, repository: SwiftDataTimelineRepository, day: DayTimeline,
        samples: [LocationSample], loop: MoveSegment
    ) {
        let context = ModelContext(try makeInMemoryContainer())
        let repository = SwiftDataTimelineRepository(modelContext: context, deviceIdentifier: "fixture-phone")
        let locations = MultimodalJourneyFixture.locations()
        let first = try XCTUnwrap(locations.first)
        let last = try XCTUnwrap(locations.last)
        let day = DayTimeline(dayStart: first.timestamp)
        context.insert(day)
        let origin = VisitPlace(arrivalDate: first.timestamp.addingTimeInterval(-60), departureDate: nil,
                                latitude: first.coordinate.latitude, longitude: first.coordinate.longitude, horizontalAccuracy: 20)
        origin.deviceIdentifier = "fixture-phone"
        origin.dayTimeline = day
        context.insert(origin)
        let loop = MoveSegment(dedupeKey: "legacy-coarse-loop", startDate: first.timestamp, endDate: last.timestamp,
                               transportMode: .automotive, distanceMeters: 52_000, stepCount: nil)
        loop.deviceIdentifier = "fixture-phone"
        loop.dayTimeline = day
        loop.startPlace = origin
        loop.endPlace = origin
        context.insert(loop)
        let samples = locations.enumerated().map { index, location in
            let sample = LocationSample(location: location, source: .significantChange,
                                        dedupeKey: "multimodal-\(index)", deviceIdentifier: "fixture-phone")
            sample.dayTimeline = day
            sample.moveSegment = loop
            context.insert(sample)
            return sample
        }
        try context.save()
        return (context, repository, day, samples, loop)
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        let schema = Schema([
            DayTimeline.self,
            VisitPlace.self,
            KnownLocation.self,
            MoveSegment.self,
            LocationSample.self,
        ])

        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: true,
            cloudKitDatabase: .none
        )

        return try ModelContainer(
            for: schema,
            configurations: [configuration]
        )
    }

    private func makeLocation(
        latitude: CLLocationDegrees,
        longitude: CLLocationDegrees,
        speed: CLLocationSpeed,
        timestamp: Date
    ) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: 0,
            horizontalAccuracy: 20,
            verticalAccuracy: 20,
            course: 0,
            speed: speed,
            timestamp: timestamp
        )
    }

    private func waitUntil(
        _ description: String,
        condition: () throws -> Bool
    ) async throws {
        for _ in 0..<200 {
            if try condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTFail("Timed out waiting for \(description).")
    }
}

@MainActor
private final class PausedRouteReplayClassifier: MotionClassifier {
    private var didPause = false
    private var continuation: CheckedContinuation<Void, Never>?
    var isPaused: Bool { continuation != nil }

    func activityIntervals(from start: Date, to end: Date) async -> [MotionActivityInterval] {
        if !didPause {
            didPause = true
            await withCheckedContinuation { continuation = $0 }
        }
        return []
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }

    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode { .automotive }
    func stepCount(start: Date, end: Date) async -> Int? { nil }
}

@MainActor
private final class EditingMotionClassifier: MotionClassifier {
    var edit: (() throws -> Void)?

    func activityIntervals(from start: Date, to end: Date) async -> [MotionActivityInterval] {
        try? edit?()
        edit = nil
        return []
    }
    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode { .walking }
    func stepCount(start: Date, end: Date) async -> Int? { nil }
}

private struct StubMotionClassifier: MotionClassifier {
    func classifyTransport(start: Date, end: Date, locations: [CLLocation]) async -> TransportMode {
        .walking
    }

    func stepCount(start: Date, end: Date) async -> Int? {
        nil
    }
}

@MainActor
private final class RecordingInferredMoveRouteMatchingScheduler: InferredMoveRouteMatchingScheduler {
    private(set) var scheduledMoveIDs: [UUID] = []
    private(set) var scheduledModes: [TransportMode] = []

    func scheduleRouteMatching(for move: MoveSegment) {
        scheduledMoveIDs.append(move.id)
        scheduledModes.append(move.transportMode)
    }

    func schedulePendingRouteMatches(limit: Int) {}
}

private struct LatitudePlaceNameResolver: PlaceNameResolver {
    func resolveName(for coordinate: CLLocationCoordinate2D) async -> String? {
        String(format: "Street %.2f", coordinate.latitude)
    }
}

private struct StubPlaceNameResolver: PlaceNameResolver {
    func resolveName(for coordinate: CLLocationCoordinate2D) async -> String? {
        nil
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard indices.contains(index) else { return nil }
        return self[index]
    }
}

@MainActor
final class TimelinePresentationEpochTests: XCTestCase {
    func testDayInvalidationMakesAnInFlightSnapshotEpochStale() {
        let dayKey = "2026-10-20"
        let staleToken = TimelinePresentationEpochLedger.token(for: dayKey)
        let otherDayToken = TimelinePresentationEpochLedger.token(for: "2026-10-19")

        TimelinePresentationEpochLedger.invalidate(dayKey: dayKey)

        XCTAssertFalse(TimelinePresentationEpochLedger.isCurrent(staleToken, for: dayKey))
        XCTAssertTrue(TimelinePresentationEpochLedger.isCurrent(otherDayToken, for: "2026-10-19"))
        XCTAssertTrue(TimelinePresentationEpochLedger.isCurrent(
            TimelinePresentationEpochLedger.token(for: dayKey),
            for: dayKey
        ))
    }

    func testCoalescerMergesAllAffectedDaysAndPlaceIDs() throws {
        let dayOne = UUID()
        let dayTwo = UUID()
        let notifications = [
            Notification(name: .movesMoveDataDidChange, object: nil, userInfo: ["dayKey": "day-a"]),
            Notification(name: .movesVisitedPlaceDidChange, object: dayOne, userInfo: ["dayKeys": ["day-b"]]),
            Notification(name: .movesVisitedPlaceDidChange, object: dayTwo, userInfo: ["dayKeys": ["day-a", "day-c"]])
        ]

        let merged = try XCTUnwrap(TimelineNotificationCoalescer.merged(
            notifications,
            named: .movesVisitedPlaceDidChange
        ))

        XCTAssertEqual(TimelineNotificationCoalescer.affectedDayKeys(in: merged), Set(["day-a", "day-b", "day-c"]))
        XCTAssertEqual(merged.userInfo?["objectIDs"] as? [String], [dayOne.uuidString, dayTwo.uuidString].sorted())
    }

    @MainActor
    func testMergingAnUnscopedChangeInvalidatesEverything() throws {
        let merged = try XCTUnwrap(TimelineNotificationCoalescer.merged([
            Notification(name: .movesMoveDataDidChange, object: nil, userInfo: ["dayKeys": ["2026-10-20"]]),
            Notification(name: .movesMoveDataDidChange, object: nil),
        ], named: .movesMoveDataDidChange))
        XCTAssertNil(TimelineNotificationCoalescer.affectedDayKeys(in: merged))
    }

    /// Runs the ID- and key-based lookups behind undo, flight merging and import removal.
    @MainActor
    func testUndoFlightMergeAndImportRemovalFindTheirRecords() throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let context = ModelContext(container)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let day = DayTimeline(dayStart: start)
        context.insert(day)
        let places = (0..<3).map { index -> VisitPlace in
            let time = start.addingTimeInterval(Double(index) * 7_200)
            let place = VisitPlace(arrivalDate: time, departureDate: time.addingTimeInterval(60),
                                   latitude: 50 + Double(index), longitude: 9, horizontalAccuracy: 10,
                                   userLabel: nil, autoLabel: nil, comment: nil)
            context.insert(place)
            place.dayTimeline = day
            return place
        }
        let moves = (0..<2).map { index -> MoveSegment in
            let move = MoveSegment(dedupeKey: "leg-\(index)",
                                   startDate: start.addingTimeInterval(Double(index) * 7_200 + 60),
                                   endDate: start.addingTimeInterval(Double(index + 1) * 7_200),
                                   transportMode: .plane, distanceMeters: 100_000, stepCount: nil)
            context.insert(move)
            move.dayTimeline = day
            move.startPlace = places[index]
            move.endPlace = places[index + 1]
            return move
        }
        let location = CLLocation(coordinate: places[0].coordinate, altitude: 0,
                                  horizontalAccuracy: 10, verticalAccuracy: 5, timestamp: start)
        let sample = LocationSample(location: location, source: .fileRouteImport,
                                    dedupeKey: "fix", deviceIdentifier: "device")
        context.insert(sample)
        sample.dayTimeline = day
        try context.save()

        let undo = UndoManager()
        undo.groupsByEvent = false
        func deleteAndUndo(_ delete: () throws -> Void) rethrows {
            undo.beginUndoGrouping()
            try delete()
            undo.endUndoGrouping()
            undo.undo()
        }
        func count<T: PersistentModel>(_: T.Type) throws -> Int { try context.fetchCount(FetchDescriptor<T>()) }

        try deleteAndUndo { try TimelineDeletion.delete(sample: sample, in: context, undoManager: undo) }
        XCTAssertEqual(try count(LocationSample.self), 1)
        try deleteAndUndo { try TimelineDeletion.delete(move: moves[1], in: context, undoManager: undo) }
        XCTAssertEqual(try count(MoveSegment.self), 2)
        try deleteAndUndo { try TimelineDeletion.delete(day: day, in: context, undoManager: undo) }
        XCTAssertEqual(try count(DayTimeline.self), 1)
        XCTAssertEqual(try count(VisitPlace.self), 3)

        let moveIDs = try context.fetch(FetchDescriptor<MoveSegment>()).map(\.id)
        let mergedID = try FlightMergeService(modelContext: context).merge(moveIDs: moveIDs)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MoveSegment>()).map(\.id), [mergedID])
        XCTAssertEqual(try count(VisitPlace.self), 2, "The stop between the legs is consumed")

        let restoredSample = try XCTUnwrap(context.fetch(FetchDescriptor<LocationSample>()).first)
        restoredSample.moveSegment = context.existingMove(id: mergedID)
        try context.save()
        try ImportedRouteDataManager(modelContext: context).remove(using: ImportedRouteDataFilter())
        XCTAssertEqual(try count(MoveSegment.self), 0)
        XCTAssertEqual(try count(VisitPlace.self), 0)
        XCTAssertEqual(try count(DayTimeline.self), 0)
    }

    @MainActor
    func testHistorySummaryIsRebuiltOnReturnOnlyAfterAChange() async throws {
        let container = try MovesTimelineStore.makeApplicationContainer(
            isStoredInMemoryOnly: true,
            cloudKitDatabase: ModelConfiguration.CloudKitDatabase.none
        )
        let store = ImportedRouteDataSummaryStore(modelContainer: container, settleDelay: .zero)
        store.startObserving()
        store.setProcessingEnabled(true)
        for _ in 0..<500 where store.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.isRefreshing)

        store.setProcessingEnabled(false)
        store.setProcessingEnabled(true)
        XCTAssertFalse(store.isRefreshing, "Nothing changed while away")

        store.setProcessingEnabled(false)
        NotificationCenter.default.post(name: .movesCloudKitImportObserved, object: nil)
        try await Task.sleep(for: .milliseconds(200))
        store.setProcessingEnabled(true)
        XCTAssertTrue(store.isRefreshing, "A synced change must be picked up")
        store.cancelRefresh()
    }

    func testSampleChangeNotificationCarriesTargetedDayKeys() {
        let notification = Notification(
            name: .movesLocationSamplesDidChange,
            object: nil,
            userInfo: ["dayKeys": ["2026-10-20", "2026-10-19"]]
        )

        XCTAssertEqual(
            TimelineNotificationCoalescer.affectedDayKeys(in: notification),
            Set(["2026-10-20", "2026-10-19"])
        )
        XCTAssertNil(TimelineNotificationCoalescer.affectedDayKeys(in: Notification(
            name: .movesLocationSamplesDidChange,
            object: nil
        )))
        XCTAssertNil(TimelineNotificationCoalescer.affectedDayKeys(in: Notification(
            name: .movesLocationSamplesDidChange,
            object: nil,
            userInfo: ["dayKeys": [String]()]
        )))
    }

    func testGlobalInvalidationMakesEveryDayEpochStale() {
        let first = TimelinePresentationEpochLedger.token(for: "2026-10-20")
        let second = TimelinePresentationEpochLedger.token(for: "2026-10-19")

        TimelinePresentationEpochLedger.invalidateAll()

        XCTAssertFalse(TimelinePresentationEpochLedger.isCurrent(first, for: "2026-10-20"))
        XCTAssertFalse(TimelinePresentationEpochLedger.isCurrent(second, for: "2026-10-19"))
    }
}

@MainActor
final class TimelineDayPresentationWorkerTests: XCTestCase {
    func testEndpointAndProvisionalNamesResolveLocallyWithoutInventingVisits() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_790_000_000))
        let home = KnownLocation(name: "Home", latitude: 52, longitude: 13, radiusMeters: 50)
        let work = KnownLocation(name: "Work", latitude: 52.01, longitude: 13, radiusMeters: 50)
        container.mainContext.insert(home)
        container.mainContext.insert(work)
        let move = MoveSegment(dedupeKey: "endpoint-labels", startDate: start.addingTimeInterval(60),
            endDate: start.addingTimeInterval(600), transportMode: .walking, distanceMeters: 1000, stepCount: nil)
        container.mainContext.insert(move)
        for (index, definition) in [home, work].enumerated() {
            let location = CLLocation(coordinate: definition.coordinate, altitude: 0, horizontalAccuracy: 5,
                verticalAccuracy: -1, timestamp: index == 0 ? move.startDate : move.endDate)
            let sample = LocationSample(location: location, source: .significantChange,
                dedupeKey: "endpoint-\(index)", deviceIdentifier: "")
            container.mainContext.insert(sample)
            sample.moveSegment = move
        }
        try container.mainContext.save()
        let snapshot = try await TimelineDayPresentationWorker(modelContainer: container)
            .snapshot(dayStart: start, includeRouteGeometry: false)
        let presented = try XCTUnwrap(snapshot.moves.first)
        XCTAssertEqual(presented.startEndpointTitle, "Home")
        XCTAssertEqual(presented.endEndpointTitle, "Work")
        XCTAssertNil(presented.startPlace)
        XCTAssertNil(presented.endPlace)
        let latest = try XCTUnwrap(snapshot.samples.max(by: { $0.timestamp < $1.timestamp }))
        let local = try await RegularPlaceQueryWorker(modelContainer: container).localName(for: latest)
        XCTAssertEqual(local, "Work")
        XCTAssertEqual(try container.mainContext.fetchCount(FetchDescriptor<VisitPlace>()), 0)
        let restored = try JSONDecoder().decode(TimelineMoveSnapshot.self, from: JSONEncoder().encode(presented))
        XCTAssertEqual(restored.startEndpointTitle, "Home")
        XCTAssertEqual(restored.endEndpointTitle, "Work")
    }

    func testSelectedDaySnapshotRetainsDeviceLocalMatchedGeometry() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let dayStart = Date(timeIntervalSince1970: 1_790_000_000)
        let move = MoveSegment(
            dedupeKey: "device-local-matched-route",
            startDate: dayStart.addingTimeInterval(60),
            endDate: dayStart.addingTimeInterval(600),
            transportMode: .walking,
            distanceMeters: 900,
            stepCount: nil
        )
        let matchedCoordinates = [
            CLLocationCoordinate2D(latitude: 52.5200, longitude: 13.4050),
            CLLocationCoordinate2D(latitude: 52.5250, longitude: 13.4200),
            CLLocationCoordinate2D(latitude: 52.5300, longitude: 13.4350)
        ]
        let signature = MoveRouteGeometry.cacheSignature(for: move, fallback: [])
        move.storeCachedRouteCoordinates(matchedCoordinates, signature: signature)
        container.mainContext.insert(move)
        try container.mainContext.save()

        let snapshot = try await TimelineDayPresentationWorker(modelContainer: container)
            .snapshot(dayStart: dayStart)
        let moveSnapshot = try XCTUnwrap(snapshot.moves.first)

        XCTAssertNil(moveSnapshot.manualRouteCoordinates)
        XCTAssertEqual(moveSnapshot.cachedRouteCoordinates?.map(\.latitude), matchedCoordinates.map(\.latitude))
        XCTAssertEqual(moveSnapshot.cachedRouteCoordinates?.map(\.longitude), matchedCoordinates.map(\.longitude))
        XCTAssertEqual(moveSnapshot.displayedRouteCoordinates, moveSnapshot.cachedRouteCoordinates)
    }

    func testSelectedDaySnapshotRetainsCompactImportedMoveGeometry() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let dayStart = Date(timeIntervalSince1970: 1_790_000_000)
        let move = MoveSegment(
            dedupeKey: "compact-imported-route",
            startDate: dayStart.addingTimeInterval(60),
            endDate: dayStart.addingTimeInterval(600),
            transportMode: .train,
            distanceMeters: 12_000,
            stepCount: nil
        )
        let importedLocations = [
            CLLocation(latitude: 52.5200, longitude: 13.4050),
            CLLocation(latitude: 52.5300, longitude: 13.4150),
            CLLocation(latitude: 52.5400, longitude: 13.4250)
        ]
        move.importedRouteData = ImportedRoutePayloadCodec.encode(importedLocations)
        container.mainContext.insert(move)
        try container.mainContext.save()

        let snapshot = try await TimelineDayPresentationWorker(modelContainer: container)
            .snapshot(dayStart: dayStart)
        let moveSnapshot = try XCTUnwrap(snapshot.moves.first)

        XCTAssertTrue(moveSnapshot.usesImportedRoute)
        XCTAssertNil(moveSnapshot.manualRouteCoordinates)
        XCTAssertEqual(moveSnapshot.rawRouteCoordinates.count, importedLocations.count)
        XCTAssertEqual(moveSnapshot.rawRouteCoordinates.map(\.latitude), importedLocations.map { $0.coordinate.latitude })
        XCTAssertEqual(moveSnapshot.rawRouteCoordinates.map(\.longitude), importedLocations.map { $0.coordinate.longitude })
        XCTAssertEqual(moveSnapshot.displayedRouteCoordinates, moveSnapshot.rawRouteCoordinates)
    }

    func testConcurrentSelectedDayConsumersShareOneSnapshotResult() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let dayStart = Date(timeIntervalSince1970: 1_790_000_000)
        let day = DayTimeline(dayStart: dayStart)
        let place = VisitPlace(
            arrivalDate: dayStart.addingTimeInterval(60),
            departureDate: dayStart.addingTimeInterval(600),
            latitude: 52.5,
            longitude: 13.4,
            horizontalAccuracy: 8
        )
        place.dayTimeline = day
        container.mainContext.insert(day)
        container.mainContext.insert(place)
        try container.mainContext.save()
        DayPresentationValueSourceCache.removeAll()
        defer { DayPresentationValueSourceCache.removeAll() }

        async let timelineSnapshot = DayPresentationValueSourceCache.snapshot(
            modelContainer: container,
            dayStart: dayStart,
            dayKey: day.dayKey,
            generation: 0
        )
        async let mapSnapshot = DayPresentationValueSourceCache.snapshot(
            modelContainer: container,
            dayStart: dayStart,
            dayKey: day.dayKey,
            generation: 0
        )
        let (timeline, map) = try await (timelineSnapshot, mapSnapshot)

        XCTAssertEqual(timeline.places.map(\.id), [place.id])
        XCTAssertEqual(map.places.map(\.id), [place.id])
        XCTAssertEqual(timeline.places, map.places)
    }

    func testBoundedSnapshotKeepsExactDenseDayCounts() async throws {
        let schema = Schema([DayTimeline.self, VisitPlace.self, KnownLocation.self, MoveSegment.self, LocationSample.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let dayStart = Date(timeIntervalSince1970: 1_790_000_000)
        let dayEnd = dayStart.addingTimeInterval(86_400)
        let context = container.mainContext

        for index in 0...(TimelinePresentationLimits.maxLoadedMoves) {
            let start = dayStart.addingTimeInterval(Double(index * 60))
            context.insert(MoveSegment(
                dedupeKey: "dense-move-\(index)",
                startDate: start,
                endDate: start.addingTimeInterval(30),
                transportMode: .walking,
                distanceMeters: 20,
                stepCount: nil
            ))
        }
        for index in 0...TimelinePresentationLimits.maxLoadedSamples {
            context.insert(LocationSample(
                location: CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: 52.5, longitude: 13.4),
                    altitude: 10,
                    horizontalAccuracy: 5,
                    verticalAccuracy: -1,
                    course: -1,
                    speed: 0,
                    timestamp: dayStart.addingTimeInterval(Double(index) * (dayEnd.timeIntervalSince(dayStart) / Double(TimelinePresentationLimits.maxLoadedSamples + 1)))
                ),
                source: .significantChange,
                dedupeKey: "dense-sample-\(index)"
            ))
        }
        try context.save()

        let snapshot = try await TimelineDayPresentationWorker(modelContainer: container)
            .snapshot(dayStart: dayStart)

        XCTAssertEqual(snapshot.totalMoveCount, TimelinePresentationLimits.maxLoadedMoves + 1)
        XCTAssertEqual(snapshot.moves.count, TimelinePresentationLimits.maxLoadedMoves)
        XCTAssertEqual(snapshot.totalSampleCount, TimelinePresentationLimits.maxLoadedSamples + 1)
        XCTAssertEqual(snapshot.samples.count, TimelinePresentationLimits.maxLoadedSamples)
    }
}

@MainActor
final class TimelineTimeZoneTests: XCTestCase {
    func testFlightWithoutStayIsNamedByItsAirports() throws {
        let move = MoveSegment(dedupeKey: "flight", startDate: .now.addingTimeInterval(-3600), endDate: .now,
                               transportMode: .plane, distanceMeters: 600_000, stepCount: nil)
        let samples = [(53.6330, 10.0029, -3600.0), (48.3541, 11.7987, 0.0)].map { latitude, longitude, offset in
            LocationSample(
                location: CLLocation(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                                     altitude: 0, horizontalAccuracy: 20, verticalAccuracy: -1,
                                     timestamp: .now.addingTimeInterval(offset)),
                source: .significantChange, dedupeKey: "\(latitude)", deviceIdentifier: "test")
        }
        let snapshot = TimelineMoveSnapshot(move, startPlace: nil, endPlace: nil,
                                            samples: samples.map(TimelineSampleSnapshot.init), flightSamples: samples,
                                            usesImportedRoute: false, usesHealthWorkoutRoute: false, usesRouteTracking: false)

        XCTAssertTrue(snapshot.startEndpointTitle.contains("Hamburg"), snapshot.startEndpointTitle)
        XCTAssertTrue(snapshot.endEndpointTitle.contains("Munich"), snapshot.endEndpointTitle)
    }

    func testFixedDisplayZoneUsesItsOwnCalendarDay() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let window = try XCTUnwrap(TimelineDisplayZone.window(dayKey: "2026-12-19", zone: zone))

        XCTAssertEqual(window.start, ISO8601DateFormatter().date(from: "2026-12-19T00:00:00Z"))
        XCTAssertEqual(window.duration, 24 * 60 * 60)
        XCTAssertNil(TimelineDisplayZone.window(dayKey: "2026-12-19", zone: nil))
    }

    private let munich = TimeZone(identifier: "Europe/Berlin")!
    private let sanDiego = TimeZone(identifier: "America/Los_Angeles")!
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private let sydney = TimeZone(identifier: "Australia/Sydney")!

    private func date(_ month: Int, _ day: Int, _ hour: Int, _ zone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    func testFlyingWestAndEastStretchesAndShrinksTheDate() throws {
        let fixes = [
            TimelineZoneFix(since: date(5, 30, 8, munich), zone: munich),
            TimelineZoneFix(since: date(6, 1, 15, sanDiego), zone: sanDiego),
            // Leaves San Diego June 10 at 15:00 and lands June 11 at 11:00.
            TimelineZoneFix(since: date(6, 11, 11, munich), zone: munich),
        ]
        func hours(_ key: String) throws -> Double {
            try XCTUnwrap(TimelineDayProjection.window(dayKey: key, fixes: fixes)).duration / 3600
        }
        XCTAssertEqual(try hours("2026-06-01"), 33)
        XCTAssertEqual(try hours("2026-06-05"), 24)
        XCTAssertEqual(try hours("2026-06-11"), 15)
        // Consecutive dates neither overlap nor leave a gap.
        for (first, second) in [("2026-05-31", "2026-06-01"), ("2026-06-01", "2026-06-02"), ("2026-06-10", "2026-06-11")] {
            XCTAssertEqual(TimelineDayProjection.window(dayKey: first, fixes: fixes)?.end,
                           TimelineDayProjection.window(dayKey: second, fixes: fixes)?.start)
        }
    }

    func testDateLineSkipsAndRepeatsDates() throws {
        let departure = date(6, 1, 22, sanDiego)
        let arrival = date(6, 3, 6, sydney)
        XCTAssertEqual(TimelineDayProjection.skippedDayKeys(departure: departure, from: sanDiego,
                                                            arrival: arrival, to: sydney), ["2026-06-02"])
        XCTAssertEqual(TimelineDayProjection.skippedDayKeys(departure: arrival, from: sydney,
                                                            arrival: arrival.addingTimeInterval(14 * 3600), to: sanDiego), [])
        // Tokyo June 1 19:00 to San Diego June 1 13:00: June 1 is one long day.
        let fixes = [
            TimelineZoneFix(since: date(5, 30, 8, tokyo), zone: tokyo),
            TimelineZoneFix(since: date(6, 1, 13, sanDiego), zone: sanDiego),
        ]
        let window = try XCTUnwrap(TimelineDayProjection.window(dayKey: "2026-06-01", fixes: fixes))
        XCTAssertEqual(window.start, date(6, 1, 0, tokyo))
        XCTAssertEqual(window.end, date(6, 2, 0, sanDiego))
    }

    func testRowsWithoutAZoneInheritFromNeighbors() {
        let zones = TimelineTimeZones.fill(
            [(nil, nil), (munich, nil), (nil, nil), (nil, sanDiego)], device: tokyo
        )
        XCTAssertEqual(zones.map(\.start), [munich, munich, sanDiego, sanDiego])
        XCTAssertEqual(zones.map(\.end), [munich, sanDiego, sanDiego, sanDiego])
    }

    func testPresentationIncludesRecordsOfAStretchedDayWithoutMovingThem() async throws {
        let container = try MovesTimelineStore.makeContainer(isStoredInMemoryOnly: true)
        let context = ModelContext(container)
        func insert(_ arrival: Date, _ zone: TimeZone) -> VisitPlace {
            let place = VisitPlace(arrivalDate: arrival, departureDate: arrival.addingTimeInterval(3600),
                                   latitude: 48, longitude: 11, horizontalAccuracy: 20)
            place.timeZoneIdentifier = zone.identifier
            context.insert(place)
            return place
        }
        _ = insert(date(6, 1, 8, munich), munich)
        // 23:00 in San Diego is already June 2 in Munich.
        let late = insert(date(6, 1, 23, sanDiego), sanDiego)
        try context.save()

        let snapshot = try await TimelineDayPresentationWorker(modelContainer: container)
            .snapshot(dayStart: date(6, 1, 0, munich), dayKey: "2026-06-01")

        XCTAssertTrue(snapshot.places.contains { $0.id == late.id })
        XCTAssertEqual(snapshot.window?.duration, 33 * 3600)
        XCTAssertEqual(snapshot.travel?.offsetChange, -9 * 3600)
        XCTAssertNil(late.dayTimeline)
    }

    func testOnlyUncertainAutomaticModesAreGuesses() {
        let move = MoveSegment(dedupeKey: "guess", startDate: date(6, 1, 8, munich), endDate: date(6, 1, 9, munich),
                               transportMode: .automotive, distanceMeters: 1_000, stepCount: nil)
        XCTAssertFalse(move.isTransportModeGuess, "History without stored confidence is not flagged")
        move.transportModeConfidenceRawValue = TransportModeConfidence.weak.rawValue
        XCTAssertTrue(move.isTransportModeGuess)
        move.setTransportMode(.automotive, provenance: .manual)
        XCTAssertFalse(move.isTransportModeGuess)
        XCTAssertNil(move.transportModeConfidenceRawValue)
    }
}
