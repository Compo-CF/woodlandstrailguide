import Foundation
import CoreLocation

/// Surface preference for route generation — mirrors the existing
/// avoidUnpaved penalty (`.paved`) but also supports the opposite
/// (`.natural`), for the route planner's "path type" picker. `.any` is the
/// neutral weighting tap-to-route has always used.
enum SurfacePreference: String, CaseIterable, Codable, Identifiable {
    case any
    case paved
    case natural

    var id: String { rawValue }

    var label: String {
        switch self {
        case .any:     return "Any surface"
        case .paved:   return "Paved paths"
        case .natural: return "Natural trails"
        }
    }

    var systemImage: String {
        switch self {
        case .any:     return "circle.grid.2x2"
        case .paved:   return "road.lanes"
        case .natural: return "leaf"
        }
    }
}

/// Shape of a planner-generated route: a genuine loop (different path back,
/// when the network offers one) or an out-and-back retrace.
enum PlannedRouteShape: String, CaseIterable, Codable, Identifiable {
    case loop
    case outAndBack

    var id: String { rawValue }

    var label: String {
        switch self {
        case .loop:       return "Loop"
        case .outAndBack: return "Out & back"
        }
    }

    var blurb: String {
        switch self {
        case .loop:       return "Different path back, when one's available"
        case .outAndBack: return "Retrace the same path home"
        }
    }

    var systemImage: String {
        switch self {
        case .loop:       return "arrow.triangle.2.circlepath"
        case .outAndBack: return "arrow.left.and.right"
        }
    }
}

/// A distance/time target the route planner generated a route for. Threaded
/// through MapTabView's routing state so off-route reroutes and the
/// prefer-paved toggle keep recomputing consistently with the original
/// plan — see MapTabView.updateRoute(graph:).
struct RoutePlan: Hashable {
    let shape: PlannedRouteShape
    let surfacePreference: SurfacePreference
    /// The target the user picked, in meters — for display ("Planned ~3 mi
    /// loop"). The actual generated route.lengthMeters may differ slightly
    /// since it's constrained to the real pathway network.
    let targetMeters: Double
    /// Walk/jog/run chosen in the planner — applied to userData.travelMode
    /// on generate so ETA display and HealthKit logging match the intended
    /// activity, not whatever mode happened to be selected before.
    let activity: TravelMode

    /// What to tell the user when `route` isn't quite what they asked for:
    /// the pathway network has no route of that length here, or little of the
    /// chosen surface. Empty when the plan was met.
    func notes(for route: Router.Route) -> [String] {
        var out: [String] = []
        let ratio = route.lengthMeters / targetMeters
        if abs(ratio - 1) > 0.15 {
            let off = ratio > 1 ? "longer" : "shorter"
            out.append(shape == .loop
                ? "The closest loop from this start is \(off) than you asked for. Try Out & back, or start somewhere else."
                : "The closest route from this start is \(off) than you asked for. Try starting somewhere more central.")
        }
        let trail = String(format: "%.1f", route.trailMeters / 1609.344)
        let total = String(format: "%.1f", route.lengthMeters / 1609.344)
        let trailShare = route.lengthMeters > 0 ? route.trailMeters / route.lengthMeters : 0
        if surfacePreference == .natural, trailShare < 0.75 {
            out.append(trail == "0.0"
                ? "There is no natural trail close enough. This route is paved."
                : "\(trail) of \(total) mi is natural trail. The rest is paved.")
        } else if surfacePreference == .paved, trailShare > 0.1 {
            out.append("\(trail) of \(total) mi is natural trail, not paved.")
        }
        return out
    }
}

/// Where a planner-generated route should start from — the user's live
/// location, a geocoded address, or a point they tapped on the map.
enum RouteStartMode: String, CaseIterable, Identifiable {
    case currentLocation
    case address
    case tapOnMap

    var id: String { rawValue }

    var label: String {
        switch self {
        case .currentLocation: return "Current Location"
        case .address:         return "Address"
        case .tapOnMap:        return "Tap on Map"
        }
    }
}

/// Whether the planner's target is expressed as a distance or a duration.
/// Lives here rather than nested inside RoutePlannerSheet so RouteDraft
/// (a plain model) doesn't have to reach into a SwiftUI view's namespace.
enum RouteTargetKind: String, CaseIterable, Identifiable {
    case distance
    case time

    var id: String { rawValue }

    var label: String { self == .distance ? "Distance" : "Time" }
}

/// A snapshot of every RoutePlannerSheet selection, used to restore the
/// sheet's state when it's dismissed to let the user tap a starting point
/// on the map, then reopened once that tap lands. Plain data — no
/// behavior — so it's cheap to stash in MapTabView between the dismiss
/// and reopen.
struct RouteDraft {
    var targetKind: RouteTargetKind = .distance
    var selectedMiles: Double = 2
    var selectedMinutes: Double = 30
    var activity: TravelMode = .walk
    var surfacePreference: SurfacePreference = .any
    var shape: PlannedRouteShape = .loop
    var startMode: RouteStartMode = .currentLocation
    var addressText: String = ""
    var addressCoordinate: CLLocationCoordinate2D?
    var addressLabel: String?
    var tapCoordinate: CLLocationCoordinate2D?
}

/// Client-side shortest-path routing over the TrailGraph.
///
/// The Woodlands pathway network has ~1,500 segments and ~10K nodes — tiny
/// for a binary-heap Dijkstra. A query from any node to any other returns in
/// single-digit milliseconds, well under one map-tap latency.
///
/// Usage:
///     let r = Router(graph: graph)
///     guard let route = r.route(from: nodeA, to: nodeB) else { return }
///     // route.nodes / route.lengthMeters / route.namedSegments
struct Router {
    let graph: TrailGraph

    /// Cost multiplier on the disfavored surface kind.
    private static let surfacePenalty = 8.0

    struct Route {
        /// Ordered node indices from start to end.
        let nodes: [Int]
        /// Total route length in meters.
        let lengthMeters: Double
        /// How much of `lengthMeters` is natural-surface trail.
        var trailMeters: Double = 0
        /// Human-readable segments along the route: each is a (name, length)
        /// run of consecutive edges that share the same trail/pathway name.
        let namedSegments: [(name: String, lengthMeters: Double)]
        /// Unique named parks the route passes through, in first-encountered
        /// order. Sourced from each way's `parks` field (precomputed by
        /// link_trails_to_parks.py).
        let parks: [String]
        /// One instruction per named-segment leg: "Head out on Sawmill Path
        /// for 0.3 mi", "Turn right onto Cypress Trace for 0.1 mi", …
        /// "Arrive at destination." Anchored to nodes in `nodes`; consumed
        /// by MapTabView's navigation banner.
        let turnInstructions: [TurnInstruction]
    }

    struct TurnInstruction: Hashable {
        enum Kind: String, Hashable {
            case start
            case continueStraight
            case slightLeft
            case left
            case sharpLeft
            case slightRight
            case right
            case sharpRight
            case uTurn
            case arrive

            var icon: String {
                switch self {
                case .start:             return "figure.walk.circle.fill"
                case .continueStraight:  return "arrow.up"
                case .slightLeft:        return "arrow.up.left"
                case .left:              return "arrow.turn.up.left"
                case .sharpLeft:         return "arrow.down.left"
                case .slightRight:       return "arrow.up.right"
                case .right:             return "arrow.turn.up.right"
                case .sharpRight:        return "arrow.down.right"
                case .uTurn:             return "arrow.uturn.up"
                case .arrive:            return "mappin.and.ellipse"
                }
            }

            var verb: String {
                switch self {
                case .start:             return "Head out"
                case .continueStraight:  return "Continue"
                case .slightLeft:        return "Bear left"
                case .left:              return "Turn left"
                case .sharpLeft:         return "Sharp left"
                case .slightRight:       return "Bear right"
                case .right:             return "Turn right"
                case .sharpRight:        return "Sharp right"
                case .uTurn:             return "Make a U-turn"
                case .arrive:            return "Arrive"
                }
            }
        }

        let kind: Kind
        /// Name of the leg this instruction takes you onto. Nil for the arrive
        /// instruction (which has no street to be "on").
        let streetName: String?
        /// Length in meters of the leg this instruction describes. For an
        /// `arrive` instruction this is 0.
        let legMeters: Double
        /// Cumulative meters from the route start to where this instruction
        /// fires. Used to find the "current" instruction given the user's
        /// projected progress.
        let cumulativeMeters: Double
        /// Index into Route.nodes where this instruction is anchored.
        let nodeIndex: Int
    }

    /// Picks the turnaround node for a planned route from `start` whose
    /// WHOLE length, there and back, comes out near `targetMeters`. Pass the
    /// result to `loopRoute` or `route(through: [start, far, start])`.
    ///
    /// Out-and-back: the return is the same path, so the turnaround sits at
    /// half the target. Loop: the way home avoids the way out and is usually
    /// longer, by an amount that depends on the local network. Aiming at half
    /// the target therefore overshoots (about 50% in practice), so candidate
    /// turnarounds at several distances and directions are each routed home
    /// and the best complete loop wins.
    ///
    /// Distances are always real meters. `surfacePreference` steers the paths
    /// and breaks ties; its penalty is never mistaken for distance.
    func planFarNode(from start: Int, targetMeters: Double,
                     shape: PlannedRouteShape = .loop,
                     surfacePreference: SurfacePreference = .any) -> Int? {
        let n = graph.nodes.count
        guard start >= 0, start < n, targetMeters > 0 else { return nil }
        let weight = Router.weight(for: surfacePreference, ways: graph.ways)

        // Shortest-path tree by weighted cost, carrying the real distance.
        let maxOut = targetMeters * 0.55
        var cost = [Double](repeating: .infinity, count: n)
        var real = [Double](repeating: .infinity, count: n)
        var prev = [Int](repeating: -1, count: n)
        var reached: [Int] = []
        cost[start] = 0
        real[start] = 0
        var heap = MinHeap<HeapEntry>()
        heap.push(HeapEntry(node: start, dist: 0))
        while let cur = heap.pop() {
            if cur.dist > cost[cur.node] { continue }
            if cur.node != start { reached.append(cur.node) }
            if real[cur.node] > maxOut { continue }
            for edge in graph.adj[cur.node] {
                let nd = cur.dist + edge.lengthMeters * weight(edge.wayIndex)
                if nd < cost[edge.neighbor] {
                    cost[edge.neighbor] = nd
                    real[edge.neighbor] = real[cur.node] + edge.lengthMeters
                    prev[edge.neighbor] = cur.node
                    heap.push(HeapEntry(node: edge.neighbor, dist: nd))
                }
            }
        }

        // Share of an outbound path on the disfavored surface, 0...1.
        func offSurface(_ i: Int) -> Double {
            real[i] <= 0 ? 0 : (cost[i] / real[i] - 1) / (Router.surfacePenalty - 1)
        }

        // Best plain turnaround.
        var best = -1
        var bestScore = Double.infinity
        for i in reached {
            let score = Router.planScore(meters: 2 * real[i], target: targetMeters,
                                         retracedShare: 0, offSurface: offSurface(i))
            if score < bestScore {
                bestScore = score
                best = i
            }
        }
        guard best >= 0 else { return nil }
        if shape == .outAndBack { return best }

        // Loops: route each candidate turnaround home and keep the best.
        var bestLoopScore = Double.infinity
        var bestLoop = best
        let candidates = spreadTurnarounds(from: start, reached: reached, real: real,
                                           target: targetMeters) + [best]
        for far in candidates {
            var path: [Int] = []
            var at = far
            while at != -1 {
                path.append(at)
                at = prev[at]
            }
            let used = Router.edgeKeys(path: path)
            guard let home = _pathFrom(far, to: start, weight: weight, discourage: used) else { continue }
            var retraced = 0.0
            var off = real[far] * offSurface(far)
            for i in home.edgeWays.indices {
                let meters = edgeMeters(home.path[i], home.path[i + 1])
                if used.contains(EdgeKey(home.path[i], home.path[i + 1])) { retraced += meters }
                if weight(home.edgeWays[i]) > 1 { off += meters }
            }
            let total = real[far] + home.lengthMeters
            let score = Router.planScore(meters: total, target: targetMeters,
                                         retracedShare: 2 * retraced / total,
                                         offSurface: off / total)
            if score < bestLoopScore {
                bestLoopScore = score
                bestLoop = far
            }
            if bestLoopScore < 0.08 { break } // As close as anyone would notice.
        }
        return bestLoop
    }

    /// Loop turnaround candidates: in each compass sector around `start`, the
    /// reached node nearest each of several fractions of `target`.
    private func spreadTurnarounds(from start: Int, reached: [Int],
                                   real: [Double], target: Double) -> [Int] {
        let fractions = [0.45, 0.40, 0.35, 0.30, 0.25, 0.50, 0.20, 0.15]
        let sectors = 8
        var slots = [Int](repeating: -1, count: fractions.count * sectors)
        var slotMiss = [Double](repeating: target * 0.03, count: slots.count)
        let origin = graph.nodes[start]
        let lonScale = cos(origin.latitude * .pi / 180)
        for i in reached {
            let node = graph.nodes[i]
            let angle = atan2(node.latitude - origin.latitude,
                              (node.longitude - origin.longitude) * lonScale)
            let sector = Int((angle + .pi) / (2 * .pi) * Double(sectors)) % sectors
            for f in fractions.indices {
                let miss = abs(real[i] - fractions[f] * target)
                let slot = f * sectors + sector
                if miss < slotMiss[slot] {
                    slotMiss[slot] = miss
                    slots[slot] = i
                }
            }
        }
        return slots.filter { $0 >= 0 }
    }

    /// Lower is better. Distance comes first: past 10% off target the penalty
    /// climbs steeply. Within that, prefer less retracing and more of the
    /// chosen surface.
    private static func planScore(meters: Double, target: Double,
                                  retracedShare: Double, offSurface: Double) -> Double {
        let miss = abs(meters - target) / target
        return miss + 10 * max(0, miss - 0.10) + 0.5 * retracedShare + 0.5 * offSurface
    }

    private func edgeMeters(_ a: Int, _ b: Int) -> Double {
        graph.adj[a].first { $0.neighbor == b }?.lengthMeters ?? 0
    }

    private func trailMeters(edgeWays: [Int], path: [Int]) -> Double {
        edgeWays.indices.reduce(0) { sum, i in
            graph.ways[edgeWays[i]].kind == "trail" ? sum + edgeMeters(path[i], path[i + 1]) : sum
        }
    }

    /// Which ways a route travels along.
    ///
    /// `Route` records the nodes it passes through, not the ways, because
    /// nothing in navigation needed them. Coverage does: handed to
    /// `CoverageGrid.match(preferring:)` it resolves the parallel-path cases
    /// the ambiguity rule would otherwise refuse to record — if you are
    /// following a route, the pathway you are on is almost certainly one of
    /// its own.
    ///
    /// Computed once per route rather than per GPS fix; a long route is a
    /// thousand nodes and this runs the adjacency lookup for each.
    func wayIndices(along route: Route) -> Set<Int> {
        var out: Set<Int> = []
        for (a, b) in zip(route.nodes, route.nodes.dropFirst()) {
            guard graph.adj.indices.contains(a) else { continue }
            for edge in graph.adj[a] where edge.neighbor == b {
                out.insert(edge.wayIndex)
                break
            }
        }
        return out
    }

    /// Find the nearest node in the graph to an arbitrary point. Linear scan —
    /// fine at the current graph size; swap in a k-d tree if the graph grows.
    func nearestNode(to coord: CLLocationCoordinate2D) -> Int? {
        guard !graph.nodes.isEmpty else { return nil }
        var bestIdx = 0
        var bestDist = Double.infinity
        for (i, n) in graph.nodes.enumerated() {
            let dLat = n.latitude - coord.latitude
            let dLon = n.longitude - coord.longitude
            // Squared planar distance is fine for "find the closest" — we
            // don't need true geodesic distance for this ranking, just a
            // monotonic proxy that's cheap to compute.
            let d = dLat * dLat + dLon * dLon
            if d < bestDist {
                bestDist = d
                bestIdx = i
            }
        }
        return bestIdx
    }

    /// Dijkstra from `start` to `end`, minimizing total meters traversed.
    /// Returns nil if no path exists.
    func route(from start: Int, to end: Int, avoidUnpaved: Bool = false) -> Route? {
        route(through: [start, end], avoidUnpaved: avoidUnpaved)
    }

    /// Route through an ordered sequence of stops — [start, waypoint₁,
    /// waypoint₂, …, end]. Each adjacent pair is computed with an
    /// independent Dijkstra run and stitched together. Turn instructions,
    /// named segments, and park listings are rebuilt over the combined
    /// path so the summary reads as one continuous route.
    ///
    /// Callers can also use this to produce loops (same start and end with
    /// a distant waypoint in between).
    ///
    /// `avoidUnpaved` heavily penalizes (not excludes) natural-surface trail
    /// edges — `graph.ways[wayIndex].kind == "trail"` — so the router still
    /// always finds a route (falling back to unpaved if that's the only
    /// connection) but strongly prefers the paved pathway network when a
    /// paved alternative exists. For strollers/wheelchairs/anyone who wants
    /// to stay off natural surface.
    func route(through stops: [Int], avoidUnpaved: Bool = false) -> Route? {
        route(through: stops, surfacePreference: avoidUnpaved ? .paved : .any)
    }

    /// Same idea as `route(through:avoidUnpaved:)` but with the fuller
    /// 3-way surface preference the route planner offers — adds `.natural`
    /// (prefer natural-surface trails), which `avoidUnpaved` has no
    /// equivalent for since it only ever penalizes toward paved.
    func route(through stops: [Int], surfacePreference: SurfacePreference) -> Route? {
        guard stops.count >= 2 else {
            if stops.count == 1 {
                return Route(nodes: [stops[0]], lengthMeters: 0,
                             namedSegments: [], parks: [], turnInstructions: [])
            }
            return nil
        }
        let weight = Router.weight(for: surfacePreference, ways: graph.ways)
        var combinedPath: [Int] = []
        var combinedEdgeWays: [Int] = []
        var totalMeters = 0.0
        for i in 0..<(stops.count - 1) {
            guard let segment = _pathFrom(stops[i], to: stops[i + 1], weight: weight) else {
                return nil
            }
            if combinedPath.isEmpty {
                combinedPath = segment.path
            } else if let last = combinedPath.last, last == segment.path.first {
                // Adjacent segments share the seam node; drop the duplicate.
                combinedPath.append(contentsOf: segment.path.dropFirst())
            } else {
                combinedPath.append(contentsOf: segment.path)
            }
            combinedEdgeWays.append(contentsOf: segment.edgeWays)
            totalMeters += segment.lengthMeters
        }
        return Route(
            nodes: combinedPath,
            lengthMeters: totalMeters,
            trailMeters: trailMeters(edgeWays: combinedEdgeWays, path: combinedPath),
            namedSegments: collapseSegments(edgeWays: combinedEdgeWays, path: combinedPath),
            parks: uniqueParks(edgeWays: combinedEdgeWays),
            turnInstructions: buildTurnInstructions(edgeWays: combinedEdgeWays, path: combinedPath)
        )
    }

    /// Builds a genuine loop from `start` out to `far` and back. Unlike
    /// `route(through: [start, far, start])` — which runs the same weighted
    /// Dijkstra in both directions and will almost always retrace the exact
    /// same edges, an out-and-back wearing a loop's name — this discourages
    /// the return leg from reusing the outbound leg's edges, so it prefers a
    /// different way home whenever the network offers one. Degrades
    /// gracefully to a retrace on a dead-end trail where no alternative
    /// connection exists: the discourage penalty makes reuse expensive, not
    /// impossible, so a route is still always returned.
    func loopRoute(from start: Int, viaFar far: Int, surfacePreference: SurfacePreference = .any) -> Route? {
        let weight = Router.weight(for: surfacePreference, ways: graph.ways)
        guard let outbound = _pathFrom(start, to: far, weight: weight) else { return nil }
        let usedEdges = Router.edgeKeys(path: outbound.path)
        guard let inbound = _pathFrom(far, to: start, weight: weight, discourage: usedEdges) else { return nil }

        var combinedPath = outbound.path
        if let last = combinedPath.last, last == inbound.path.first {
            combinedPath.append(contentsOf: inbound.path.dropFirst())
        } else {
            combinedPath.append(contentsOf: inbound.path)
        }
        let combinedEdgeWays = outbound.edgeWays + inbound.edgeWays
        let totalMeters = outbound.lengthMeters + inbound.lengthMeters

        return Route(
            nodes: combinedPath,
            lengthMeters: totalMeters,
            trailMeters: trailMeters(edgeWays: combinedEdgeWays, path: combinedPath),
            namedSegments: collapseSegments(edgeWays: combinedEdgeWays, path: combinedPath),
            parks: uniqueParks(edgeWays: combinedEdgeWays),
            turnInstructions: buildTurnInstructions(edgeWays: combinedEdgeWays, path: combinedPath)
        )
    }

    /// Undirected edge identity (min/max node pair) — used by loopRoute to
    /// discourage the return leg from retracing the outbound leg's edges.
    private struct EdgeKey: Hashable {
        let a: Int
        let b: Int
        init(_ x: Int, _ y: Int) {
            a = min(x, y)
            b = max(x, y)
        }
    }

    /// The set of undirected edges crossed by a node path, keyed so a
    /// second pass can discourage — not forbid — reusing them.
    private static func edgeKeys(path: [Int]) -> Set<EdgeKey> {
        guard path.count >= 2 else { return [] }
        var keys = Set<EdgeKey>(minimumCapacity: path.count - 1)
        for i in 0..<(path.count - 1) {
            keys.insert(EdgeKey(path[i], path[i + 1]))
        }
        return keys
    }

    /// Builds a per-wayIndex cost multiplier for the given surface
    /// preference. `.any` is neutral (every edge costs its real length).
    /// `.paved`/`.natural` penalize (never exclude) the disfavored kind 8x,
    /// so the router still always finds a route — it just strongly prefers
    /// the matching surface when an alternative exists.
    private static func weight(for preference: SurfacePreference, ways: [TrailGraph.Way]) -> (Int) -> Double {
        switch preference {
        case .any:
            return { _ in 1.0 }
        case .paved:
            return { wayIndex in ways[wayIndex].kind == "trail" ? surfacePenalty : 1.0 }
        case .natural:
            return { wayIndex in ways[wayIndex].kind == "trail" ? 1.0 : surfacePenalty }
        }
    }

    /// The raw Dijkstra + reconstruction primitive shared by route(from:to:)
    /// and route(through:). Returns nil on unreachable, empty edges for a
    /// zero-length trip (start == end).
    ///
    /// `weight` scales an edge's real length for the purpose of picking a
    /// path ONLY — it's a per-wayIndex cost multiplier (e.g. penalize
    /// unpaved trail edges). The returned `lengthMeters` is always the true
    /// physical distance along the chosen path, recomputed separately from
    /// the real edge lengths, so a caller weighting toward paved surfaces
    /// still gets an honest mileage figure, not an inflated weighted cost.
    /// `discourage` heavily up-weights specific undirected edges (identified
    /// by node pair, not wayIndex — a single way can be crossed at more than
    /// one point) without excluding them. Used only by loopRoute, to steer
    /// the return leg away from the outbound leg's exact path.
    private func _pathFrom(_ start: Int, to end: Int, weight: (Int) -> Double = { _ in 1.0 },
                            discourage: Set<EdgeKey> = [])
        -> (path: [Int], edgeWays: [Int], lengthMeters: Double)? {
        let n = graph.nodes.count
        guard start >= 0, start < n, end >= 0, end < n else { return nil }
        if start == end {
            return (path: [start], edgeWays: [], lengthMeters: 0)
        }

        var dist = [Double](repeating: .infinity, count: n)
        var prev = [Int](repeating: -1, count: n)
        var prevEdgeWay = [Int](repeating: -1, count: n)
        dist[start] = 0

        var heap = MinHeap<HeapEntry>()
        heap.push(HeapEntry(node: start, dist: 0))

        while let cur = heap.pop() {
            if cur.dist > dist[cur.node] { continue }
            if cur.node == end { break }
            for edge in graph.adj[cur.node] {
                var cost = edge.lengthMeters * weight(edge.wayIndex)
                if !discourage.isEmpty, discourage.contains(EdgeKey(cur.node, edge.neighbor)) {
                    cost *= 6.0
                }
                let nd = cur.dist + cost
                if nd < dist[edge.neighbor] {
                    dist[edge.neighbor] = nd
                    prev[edge.neighbor] = cur.node
                    prevEdgeWay[edge.neighbor] = edge.wayIndex
                    heap.push(HeapEntry(node: edge.neighbor, dist: nd))
                }
            }
        }
        guard dist[end].isFinite else { return nil }

        var path: [Int] = []
        var edgeWays: [Int] = []
        var cur = end
        while cur != -1 {
            path.append(cur)
            if prevEdgeWay[cur] != -1 { edgeWays.append(prevEdgeWay[cur]) }
            cur = prev[cur]
        }
        path.reverse()
        edgeWays.reverse()

        var realMeters = 0.0
        for i in 0..<(path.count - 1) {
            realMeters += graph.adj[path[i]].first { $0.neighbor == path[i + 1] }?.lengthMeters ?? 0
        }
        return (path: path, edgeWays: edgeWays, lengthMeters: realMeters)
    }

    /// Walk the path edge by edge, group consecutive edges by name, emit one
    /// TurnInstruction per leg. Bearing comparison at each name boundary
    /// decides whether the boundary is a turn or just a name change on a
    /// straight pathway.
    private func buildTurnInstructions(edgeWays: [Int], path: [Int]) -> [TurnInstruction] {
        guard !edgeWays.isEmpty, path.count >= 2 else {
            if let last = path.last {
                return [TurnInstruction(kind: .arrive, streetName: nil,
                                        legMeters: 0, cumulativeMeters: 0, nodeIndex: last)]
            }
            return []
        }

        // Pre-compute each edge: length, label, bearing (deg from north).
        struct EdgeInfo { let len: Double; let name: String; let bearing: Double }
        var edges: [EdgeInfo] = []
        edges.reserveCapacity(edgeWays.count)
        for (i, wayIdx) in edgeWays.enumerated() {
            let way = graph.ways[wayIdx]
            let label = way.name ?? (way.park ?? "unnamed pathway")
            let len = graph.adj[path[i]].first { $0.neighbor == path[i + 1] }?.lengthMeters ?? 0
            let b = Router.bearing(from: graph.nodes[path[i]], to: graph.nodes[path[i + 1]])
            edges.append(EdgeInfo(len: len, name: label, bearing: b))
        }

        var out: [TurnInstruction] = []
        var cursor = 0
        var cumulative = 0.0
        while cursor < edges.count {
            // Extend the leg while consecutive edges share the name.
            var end = cursor
            while end + 1 < edges.count && edges[end + 1].name == edges[cursor].name {
                end += 1
            }
            let legLen = (cursor...end).reduce(0.0) { $0 + edges[$1].len }
            let kind: TurnInstruction.Kind
            if cursor == 0 {
                kind = .start
            } else {
                kind = Router.classifyTurn(
                    bearingIn: edges[cursor - 1].bearing,
                    bearingOut: edges[cursor].bearing
                )
            }
            out.append(TurnInstruction(
                kind: kind,
                streetName: edges[cursor].name,
                legMeters: legLen,
                cumulativeMeters: cumulative,
                nodeIndex: path[cursor]
            ))
            cumulative += legLen
            cursor = end + 1
        }
        // Final arrive instruction at the destination node.
        out.append(TurnInstruction(
            kind: .arrive, streetName: nil,
            legMeters: 0, cumulativeMeters: cumulative, nodeIndex: path.last!
        ))
        return out
    }

    /// Initial bearing (degrees, 0=N, 90=E) from point a to point b.
    /// Standard great-circle formula; accurate enough for trail-scale jumps.
    private static func bearing(from a: TrailGraph.Coord, to b: TrailGraph.Coord) -> Double {
        let lat1 = a.latitude * .pi / 180
        let lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let deg = atan2(y, x) * 180 / .pi
        return (deg + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Map a bearing change at an intersection to a TurnInstruction.Kind.
    /// Thresholds tuned for residential pathway intersections (mostly 90°
    /// crossings with the occasional bend).
    private static func classifyTurn(bearingIn: Double, bearingOut: Double) -> TurnInstruction.Kind {
        var delta = bearingOut - bearingIn
        while delta > 180  { delta -= 360 }
        while delta < -180 { delta += 360 }
        let magnitude = abs(delta)
        if magnitude < 25       { return .continueStraight }
        if magnitude > 160      { return .uTurn }
        if delta < 0 {
            if magnitude < 50   { return .slightLeft }
            if magnitude < 130  { return .left }
            return .sharpLeft
        } else {
            if magnitude < 50   { return .slightRight }
            if magnitude < 130  { return .right }
            return .sharpRight
        }
    }

    // MARK: - Live navigation progress

    /// Where the user is along a given route. Projects userLocation onto the
    /// route polyline (segment-by-segment, equirectangular meters) and keeps
    /// the closest hit. Used by MapTabView to drive the navigation banner.
    func progress(along route: Route, at userLocation: CLLocation) -> RouteProgress {
        guard route.nodes.count >= 2 else {
            return RouteProgress(
                distanceAlongRoute: 0, distanceFromRoute: 0,
                remainingMeters: 0,
                currentInstructionIndex: 0,
                upcomingInstruction: route.turnInstructions.first,
                distanceToNext: 0,
                isArrived: true
            )
        }

        // Cumulative meters to each node along the route.
        var cum: [Double] = [0]
        cum.reserveCapacity(route.nodes.count)
        for i in 1..<route.nodes.count {
            let a = graph.nodes[route.nodes[i - 1]]
            let b = graph.nodes[route.nodes[i]]
            let segLen = CLLocation(latitude: a.latitude, longitude: a.longitude)
                .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
            cum.append(cum[i - 1] + segLen)
        }

        // Find the segment whose projected distance to the user is smallest.
        var best: (idx: Int, t: Double, perp: Double) = (0, 0, .infinity)
        for i in 0..<(route.nodes.count - 1) {
            let a = graph.nodes[route.nodes[i]]
            let b = graph.nodes[route.nodes[i + 1]]
            let (perp, t) = Router.projectionDistance(
                lat: userLocation.coordinate.latitude,
                lon: userLocation.coordinate.longitude,
                aLat: a.latitude, aLon: a.longitude,
                bLat: b.latitude, bLon: b.longitude
            )
            if perp < best.perp {
                best = (i, t, perp)
            }
        }

        let segLen = cum[best.idx + 1] - cum[best.idx]
        let alongRoute = cum[best.idx] + best.t * segLen
        let remaining = max(0, route.lengthMeters - alongRoute)
        let isArrived = remaining < 15

        // Current = last instruction whose cumulative meters <= alongRoute.
        var currentIdx = 0
        for (i, inst) in route.turnInstructions.enumerated() {
            if inst.cumulativeMeters <= alongRoute {
                currentIdx = i
            } else {
                break
            }
        }
        let upcoming: TurnInstruction?
        let distanceToNext: Double
        if currentIdx + 1 < route.turnInstructions.count {
            let next = route.turnInstructions[currentIdx + 1]
            upcoming = next
            distanceToNext = max(0, next.cumulativeMeters - alongRoute)
        } else {
            upcoming = route.turnInstructions.last
            distanceToNext = 0
        }

        return RouteProgress(
            distanceAlongRoute: alongRoute,
            distanceFromRoute: best.perp,
            remainingMeters: remaining,
            currentInstructionIndex: currentIdx,
            upcomingInstruction: upcoming,
            distanceToNext: distanceToNext,
            isArrived: isArrived
        )
    }

    /// Equirectangular projection of point P onto segment A→B at the
    /// midpoint latitude. Returns (perpendicular distance m, t in [0,1]).
    ///
    /// Internal rather than private so `CoverageGrid` can match GPS fixes to
    /// the network using the same maths the navigator uses to track progress
    /// along a route. Two copies of this would drift apart.
    static func projectionDistance(
        lat: Double, lon: Double,
        aLat: Double, aLon: Double,
        bLat: Double, bLon: Double
    ) -> (Double, Double) {
        let midLat = (aLat + bLat) / 2
        let mPerLon = 111_319.0 * cos(midLat * .pi / 180)
        let mPerLat = 111_319.0
        let ax = aLon * mPerLon; let ay = aLat * mPerLat
        let bx = bLon * mPerLon; let by = bLat * mPerLat
        let px = lon * mPerLon;  let py = lat * mPerLat
        let dx = bx - ax; let dy = by - ay
        let seg2 = dx * dx + dy * dy
        if seg2 < 1e-6 {
            return (sqrt((px - ax) * (px - ax) + (py - ay) * (py - ay)), 0)
        }
        var t = ((px - ax) * dx + (py - ay) * dy) / seg2
        t = max(0, min(1, t))
        let cx = ax + t * dx
        let cy = ay + t * dy
        return (sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy)), t)
    }

    // MARK: - Named segments + parks

    /// Distinct parks the route passes through, ordered by first appearance
    /// along the route — so "Bear Branch Park, Shadowbend Park" reads
    /// chronologically.
    private func uniqueParks(edgeWays: [Int]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for wi in edgeWays {
            guard let parks = graph.ways[wi].parks else { continue }
            for p in parks where !seen.contains(p) {
                seen.insert(p)
                out.append(p)
            }
        }
        return out
    }

    /// Walk the edges in order and group consecutive edges that belong to ways
    /// sharing the same display name. Unnamed connectors collapse into
    /// "unnamed pathway" runs.
    private func collapseSegments(edgeWays: [Int], path: [Int]) -> [(name: String, lengthMeters: Double)] {
        var out: [(name: String, lengthMeters: Double)] = []
        var currentName: String? = nil
        var currentLen: Double = 0
        for (i, wayIdx) in edgeWays.enumerated() {
            let way = graph.ways[wayIdx]
            let label = way.name ?? (way.park ?? "unnamed pathway")
            // Edge length: lookup from adjacency between path[i] and path[i+1]
            let edgeLen = graph.adj[path[i]].first { $0.neighbor == path[i + 1] }?.lengthMeters ?? 0
            if label != currentName {
                if let n = currentName, currentLen > 0 {
                    out.append((name: n, lengthMeters: currentLen))
                }
                currentName = label
                currentLen = edgeLen
            } else {
                currentLen += edgeLen
            }
        }
        if let n = currentName, currentLen > 0 {
            out.append((name: n, lengthMeters: currentLen))
        }
        return out
    }
}

// MARK: - Navigation progress

/// Live state of the user's walk against a given route. Updated whenever
/// LocationManager emits a new fix.
struct RouteProgress {
    /// Meters from the route's start to the user's projected position.
    let distanceAlongRoute: Double
    /// Perpendicular meters from the user to the closest segment of the route.
    /// Surfaced subtly in the nav banner so the user knows when they've drifted.
    let distanceFromRoute: Double
    /// Route total − distanceAlongRoute.
    let remainingMeters: Double
    /// Which TurnInstruction is currently "in effect" (the leg the user is on).
    let currentInstructionIndex: Int
    /// The next instruction the user should follow — a turn, or the arrive.
    /// Nil only if the route has zero instructions (shouldn't happen).
    let upcomingInstruction: Router.TurnInstruction?
    /// Meters from the user to where `upcomingInstruction` fires.
    let distanceToNext: Double
    /// True when the user is within 15 m of the destination.
    let isArrived: Bool
}

// MARK: - MinHeap

private struct HeapEntry: Comparable {
    let node: Int
    let dist: Double
    static func < (a: HeapEntry, b: HeapEntry) -> Bool { a.dist < b.dist }
    static func == (a: HeapEntry, b: HeapEntry) -> Bool { a.dist == b.dist && a.node == b.node }
}

private struct MinHeap<T: Comparable> {
    private var storage: [T] = []
    var isEmpty: Bool { storage.isEmpty }

    mutating func push(_ value: T) {
        storage.append(value)
        siftUp(storage.count - 1)
    }

    mutating func pop() -> T? {
        guard !storage.isEmpty else { return nil }
        storage.swapAt(0, storage.count - 1)
        let v = storage.removeLast()
        if !storage.isEmpty { siftDown(0) }
        return v
    }

    private mutating func siftUp(_ i0: Int) {
        var i = i0
        while i > 0 {
            let parent = (i - 1) / 2
            if storage[i] < storage[parent] {
                storage.swapAt(i, parent)
                i = parent
            } else { break }
        }
    }

    private mutating func siftDown(_ i0: Int) {
        var i = i0
        let count = storage.count
        while true {
            let l = 2 * i + 1
            let r = 2 * i + 2
            var smallest = i
            if l < count && storage[l] < storage[smallest] { smallest = l }
            if r < count && storage[r] < storage[smallest] { smallest = r }
            if smallest == i { break }
            storage.swapAt(i, smallest)
            i = smallest
        }
    }
}
