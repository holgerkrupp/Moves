import CoreLocation
import XCTest
@testable import Moves

final class ImportedTransportModeInferenceTests: XCTestCase {
    private func flightFixes(_ points: [(km: Double, minutes: Double, speed: Double)]) -> [CLLocation] {
        points.map {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 45 + $0.km / 111.32, longitude: 10), altitude: 0,
                       horizontalAccuracy: 20, verticalAccuracy: -1, course: -1, speed: $0.speed,
                       timestamp: Date(timeIntervalSince1970: 1_790_000_000 + $0.minutes * 60))
        }
    }

    func testFlightNeedsLongDistanceOrAnAircraftsSpeed() {
        XCTAssertTrue(AutomaticPlaneResolver.isFlight(flightFixes([(0, 0, -1), (1_010, 900, -1)])))
        XCTAssertFalse(AutomaticPlaneResolver.isFlight(flightFixes([(0, 0, -1), (990, 900, -1)])))
        XCTAssertTrue(AutomaticPlaneResolver.isFlight(flightFixes([(0, 0, 0), (600, 75, 0)])), "Landed 75 minutes later")
        XCTAssertFalse(AutomaticPlaneResolver.isFlight(flightFixes([(0, 0, 0), (600, 130, 0)])), "Possible by train")
    }

    func testRecordedFlightSpeedCountsOnlyWhenItLasts() {
        let cruise = (0...10).map { (km: Double($0) * 12, minutes: Double($0), speed: 200.0) }
        XCTAssertTrue(AutomaticPlaneResolver.isFlight(flightFixes(cruise)))
        let highSpeedTrain = (0...30).map { (km: Double($0) * 5, minutes: Double($0), speed: 83.0) }
        XCTAssertFalse(AutomaticPlaneResolver.isFlight(flightFixes(highSpeedTrain)))
        XCTAssertFalse(AutomaticPlaneResolver.isFlight(flightFixes([(0, 0, 1), (1, 1, 150), (2, 2, 1)])), "One wrong reading")
        XCTAssertFalse(AutomaticPlaneResolver.isFlight(flightFixes([(0, 0, 90), (2.2, 0.33, 92)])), "A short hop is no flight")
    }

    func testAntimeridianPolylineContainsBoundaryIntersections() {
        let segments = RouteCoordinateOps.mapPolylineSegments([
            CLLocationCoordinate2D(latitude: 10, longitude: 170),
            CLLocationCoordinate2D(latitude: 12, longitude: -170)
        ])

        XCTAssertEqual(segments.count, 2)
        guard let firstBoundary = segments[0].last,
              let secondBoundary = segments[1].first else {
            XCTFail("Expected antimeridian boundary points")
            return
        }
        XCTAssertEqual(firstBoundary.longitude, 180, accuracy: 0.0001)
        XCTAssertEqual(secondBoundary.longitude, -180, accuracy: 0.0001)
        XCTAssertEqual(firstBoundary.latitude, secondBoundary.latitude, accuracy: 0.0001)
    }

    func testInfersPlaneFromCruiseAltitude() {
        let route = makeRoute(
            coordinates: [(48.35, 11.79), (49.5, 8.6), (50.04, 8.56)],
            altitudes: [500, 10_000, 200],
            interval: 30 * 60
        )

        XCTAssertEqual(ImportedTransportModeInference.infer(from: route), .plane)
    }

    func testInfersPlaneWithoutAltitudeFromSustainedFlightSpeed() {
        let route = makeRoute(
            coordinates: [(48.35, 11.79), (51.0, 5.0), (52.31, 4.76)],
            altitudes: [0, 0, 0],
            interval: 35 * 60
        )

        XCTAssertEqual(ImportedTransportModeInference.infer(from: route), .plane)
    }

    func testInfersWalkingFromSlowDetailedTrack() {
        let route = makeRoute(
            coordinates: [
                (52.5200, 13.4050), (52.5225, 13.4075), (52.5250, 13.4100),
                (52.5275, 13.4125), (52.5300, 13.4150),
            ],
            altitudes: [35, 35, 36, 36, 35],
            interval: 4 * 60
        )

        XCTAssertEqual(ImportedTransportModeInference.infer(from: route), .walking)
    }

    func testLeavesAmbiguousSparseRouteUnknown() {
        let route = makeRoute(
            coordinates: [(52.5200, 13.4050), (52.5300, 13.4150)],
            altitudes: [0, 0],
            interval: 20 * 60
        )

        XCTAssertNil(ImportedTransportModeInference.infer(from: route))
    }

    private func makeRoute(
        coordinates: [(Double, Double)],
        altitudes: [Double],
        interval: TimeInterval
    ) -> [CLLocation] {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        return zip(coordinates, altitudes).enumerated().map { index, value in
            CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: value.0.0, longitude: value.0.1),
                altitude: value.1,
                horizontalAccuracy: 5,
                verticalAccuracy: value.1 == 0 ? -1 : 5,
                course: -1,
                speed: -1,
                timestamp: start.addingTimeInterval(Double(index) * interval)
            )
        }
    }
}
