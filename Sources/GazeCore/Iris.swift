import Foundation
import simd

// Look for the dark-to-light iris boundary inside the eyelids. A circular
// approximation is useful only close to frontal. Reject one-sided contours.
enum Iris {
    private static let rays = (0..<48).map { i -> Point in
        let a = Double(i)*Double.pi/24
        return Point(cos(a),sin(a))
    }

    static func refine(seed: Point, contour: [Point], gray: (Point) -> Double?) -> Point? {
        func inside(_ p: Point) -> Bool {
            var result = false
            for i in contour.indices {
                let a = contour[i], b = contour[(i+1)%contour.count]
                if (a.y > p.y) != (b.y > p.y),
                   p.x < (b.x-a.x)*(p.y-a.y)/(b.y-a.y)+a.x { result.toggle() }
            }
            return result
        }
        guard inside(seed) else { return nil }
        var edges = [Point]()
        for direction in rays {
            var best = 12.0, edge: Point?
            for j in 8...28 {
                let p = seed + direction*(Double(j)/100)
                let outer = p + direction*0.02
                guard inside(outer) else { break }
                guard let bright = gray(outer), let dark = gray(p-direction*0.02),
                      bright < 250, bright-dark > best else { continue }
                best = bright-dark
                edge = p
            }
            if let edge { edges.append(edge-seed) }
        }
        // Solve 2x*u + 2y*v + c = x² + y², trim reflections and refit.
        var center = Point.zero
        for _ in 0..<2 {
            guard edges.count >= 16, edges.filter({ $0.x < -0.07 }).count >= 5,
                  edges.filter({ $0.x > 0.07 }).count >= 5 else { return nil }
            var gram = simd_double3x3(diagonal:.zero), rhs = SIMD3<Double>.zero
            for p in edges {
                let row = SIMD3<Double>(2*p.x,2*p.y,1)
                gram += simd_double3x3(columns:(row*row.x,row*row.y,row))
                rhs += row*length_squared(p)
            }
            guard abs(gram.determinant) > 1e-8 else { return nil }
            let solution = gram.inverse*rhs
            center = Point(solution.x,solution.y)
            let radius = sqrt(solution.z+length_squared(center))
            guard (0.09...0.26).contains(radius), length(center) <= 0.06 else { return nil }
            edges = edges.filter { abs(distance($0,center)-radius) <= 0.025 }
        }
        return edges.count >= 16 && inside(seed+center) ? seed+center : nil
    }
}
