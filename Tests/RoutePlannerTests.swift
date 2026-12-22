import XCTest
@testable import TrailRouting

/// Planned routes against the bundled trail network: the length asked for is
/// the length delivered, wherever the network has such a route.
final class RoutePlannerTests: XCTestCase {
    private static let metersPerMile = 1609.344
    private static let router: Router = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("WoodlandsTrailGuide/Resources/TrailGraph.json")
        let graph = try! JSONDecoder().decode(TrailGraph.self, from: Data(contentsOf: url))
        return Router(graph: graph)
    }()
    private var router: Router { Self.router }

    private let starts: [(name: String, lat: Double, lon: Double)] = [
        ("Creekside", 30.1560, -95.5480),
        ("Grogan's Mill", 30.1650, -95.4900),
        ("Town Center", 30.1620, -95.4600),
        ("Sterling Ridge", 30.1850, -95.5500),
        ("Alden Bridge", 30.2050, -95.5100),
        ("Cochran's Crossing", 30.1850, -95.5150),
        ("Panther Creek", 30.1720, -95.4950),
    ]

    /// Loops the network doesn't have within 15% of the target.
    private let noSuchLoop: Set<String> = [
        "Grogan's Mill 2.0", "Sterling Ridge 1.0", "Sterling Ridge 1.5", "Panther Creek 1.0",
    ]

    private func node(_ lat: Double, _ lon: Double) -> Int {
        router.nearestNode(to: .init(latitude: lat, longitude: lon))!
    }

    private func plan(_ start: Int, _ miles: Double, _ shape: PlannedRouteShape,
                      _ surface: SurfacePreference) -> Router.Route {
        let far = router.planFarNode(from: start, targetMeters: miles * Self.metersPerMile,
                                     shape: shape, surfacePreference: surface)!
        return shape == .loop
            ? router.loopRoute(from: start, viaFar: far, surfacePreference: surface)!
            : router.route(through: [start, far, start], surfacePreference: surface)!
    }

    private func asked(_ miles: Double, _ shape: PlannedRouteShape,
                       _ surface: SurfacePreference = .any) -> RoutePlan {
        RoutePlan(shape: shape, surfacePreference: surface,
                  targetMeters: miles * Self.metersPerMile, activity: .walk)
    }

    private func check(_ surface: SurfacePreference) {
        for (name, lat, lon) in starts {
            let start = node(lat, lon)
            var line = "PLAN \(surface.rawValue) \(name):"
            for miles in [1.0, 1.5, 2.0, 3.0, 5.0, 8.0] {
                let there = plan(start, miles, .outAndBack, surface).lengthMeters / Self.metersPerMile
                XCTAssertEqual(there, miles, accuracy: miles * 0.05, "\(name) \(miles) out and back")

                let route = plan(start, miles, .loop, surface)
                let loop = route.lengthMeters / Self.metersPerMile
                line += String(format: " %.1f->%.2f", miles, loop)
                XCTAssertEqual(route.nodes.first, start)
                XCTAssertEqual(route.nodes.last, start)
                let notes = asked(miles, .loop).notes(for: route)
                if noSuchLoop.contains("\(name) \(miles)") {
                    XCTAssertEqual(notes.count, 1, "\(name) \(miles) loop needs a note")
                } else {
                    XCTAssertEqual(loop, miles, accuracy: miles * 0.15, "\(name) \(miles) loop")
                    XCTAssertEqual(notes, [])
                }
            }
            print(line)
        }
    }

    func testAnySurface() { check(.any) }
    func testPavedPaths() { check(.paved) }
    func testNaturalTrails() { check(.natural) }

    func testIsolatedPathwaySaysItIsShort() {
        let start = node(30.2050, -95.4500) // College Park
        for shape in PlannedRouteShape.allCases {
            let route = plan(start, 5, shape, .any)
            XCTAssertLessThan(route.lengthMeters / Self.metersPerMile, 2.5)
            XCTAssertTrue(asked(5, shape).notes(for: route).first?.contains("shorter") ?? false)
        }
    }

    func testNaturalPlanSaysHowMuchIsPaved() {
        let route = plan(node(30.1650, -95.4900), 3, .outAndBack, .natural)
        XCTAssertLessThan(route.trailMeters, route.lengthMeters * 0.75)
        XCTAssertEqual(asked(3, .outAndBack, .natural).notes(for: route).count, 1)
    }

    func testInvalidInput() {
        XCTAssertNil(router.planFarNode(from: -1, targetMeters: 1000))
        XCTAssertNil(router.planFarNode(from: 0, targetMeters: 0))
    }
}
