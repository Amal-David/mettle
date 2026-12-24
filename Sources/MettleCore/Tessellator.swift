import Foundation

/// Scan-band tessellation supports holes, concavity, and self-intersections.
/// Crossing y-values subdivide bands so edge order cannot swap inside a trapezoid.
/// Geometry is prepared once per scene, not every animation frame.
public struct Tessellator {
    /// Curve flattening error the renderer allows, in scene units.
    public static let renderTolerance = 0.05
    public var maxEdges: Int
    public var maxVertices: Int
    public init(maxEdges: Int = 4096, maxVertices: Int = 1_000_000) {
        self.maxEdges = maxEdges; self.maxVertices = maxVertices
    }
    private struct Edge {
        let a: Point, b: Point
        var minY: Double { min(a.y,b.y) }
        var maxY: Double { max(a.y,b.y) }
        var direction: Int { b.y > a.y ? 1 : -1 }
        func x(_ y: Double) -> Double { a.x + (y-a.y)*(b.x-a.x)/(b.y-a.y) }
    }
    public func tessellate(_ contours: [[Point]], windingRule: String = "NONZERO") throws -> [Point] {
        guard ["NONZERO","EVENODD"].contains(windingRule) else { throw SceneError.invalid("Winding rule") }
        var edges: [Edge] = []
        var levels: [Double] = []
        for points in contours where points.count >= 3 {
            for i in points.indices {
                let a = points[i], b = points[(i+1)%points.count]
                guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { throw SceneError.invalid("Non-finite contour") }
                levels.append(a.y)
                if abs(a.y-b.y) > 1e-10 { edges.append(Edge(a:a,b:b)) }
            }
        }
        guard edges.count <= maxEdges else { throw SceneError.invalid("Path exceeds tessellation edge budget \(maxEdges)") }
        if edges.isEmpty { return [] }
        // Visit edges by ascending minY so only vertically overlapping pairs are tested.
        let byMinY = edges.indices.sorted { edges[$0].minY < edges[$1].minY }
        for p in byMinY.indices {
            let bottom = edges[byMinY[p]].maxY
            for q in (p+1)..<edges.count {
                // Source order decides which edge the crossing is computed along.
                let e = edges[min(byMinY[p],byMinY[q])], f = edges[max(byMinY[p],byMinY[q])]
                if edges[byMinY[q]].minY >= bottom { break }
                let u = e.b-e.a, v = f.b-f.a, den = u.cross(v)
                if abs(den) < 1e-12 { continue }
                let t = (f.a-e.a).cross(v)/den, s = (f.a-e.a).cross(u)/den
                if t > 1e-10 && t < 1-1e-10 && s > 1e-10 && s < 1-1e-10 {
                    levels.append(e.a.y+t*u.y)
                }
            }
        }
        levels.sort()
        var ys: [Double] = []
        for y in levels { if ys.last.map({abs(y-$0)>1e-9}) ?? true { ys.append(y) } }
        if ys.count < 2 { return [] }
        var vertices: [Point] = []
        // Indices of edges that may cross the current band, in source order.
        var open: [Int] = [], nextEdge = 0
        for k in 0..<(ys.count-1) {
            let y0 = ys[k], y1 = ys[k+1], ym = (y0+y1)/2
            open.removeAll { edges[$0].maxY <= ym }
            while nextEdge < byMinY.count, edges[byMinY[nextEdge]].minY < ym {
                let index = byMinY[nextEdge]; nextEdge += 1
                if edges[index].maxY > ym { open.insert(index, at: open.firstIndex { $0 > index } ?? open.count) }
            }
            let active = open.map { (edge: edges[$0], x: edges[$0].x(ym)) }.sorted {
                abs($0.x-$1.x) < 1e-12 ? $0.edge.direction < $1.edge.direction : $0.x < $1.x
            }
            if active.count < 2 { continue }
            var winding = 0
            for n in 0..<(active.count-1) {
                let left = active[n].edge, right = active[n+1].edge
                winding += left.direction
                let inside = windingRule == "EVENODD" ? abs(winding)%2 == 1 : winding != 0
                if !inside || active[n+1].x-active[n].x <= 1e-10 { continue }
                let a = Point(left.x(y0),y0), b = Point(right.x(y0),y0)
                let c = Point(right.x(y1),y1), d = Point(left.x(y1),y1)
                if abs((b-a).cross(c-a)) > 1e-12 { vertices += [a,b,c] }
                if abs((c-a).cross(d-a)) > 1e-12 { vertices += [a,c,d] }
                guard vertices.count <= maxVertices else { throw SceneError.invalid("Tessellation vertex budget exceeded") }
            }
        }
        return vertices
    }
    public func tessellate(paths: [VectorPath], tolerance: Double = 0.2) throws -> [Point] {
        var output: [Point] = []
        for path in paths {
            let contours = try PathParser(tolerance: tolerance).parse(path.data)
            output += try tessellate(contours,windingRule:path.windingRule)
            guard output.count <= maxVertices else { throw SceneError.invalid("Combined vertex budget exceeded") }
        }
        return output
    }
}
