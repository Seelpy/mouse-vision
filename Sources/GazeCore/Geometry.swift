import CoreGraphics
import Foundation
import simd

package typealias Point = SIMD2<Double>

package enum Config {
    package static let version = "0.10.0"
    package static let settle = 0.45, collect = 0.70, maxAge = 0.15
    package static let neutralTime = 1.5, minimumFrames = 20
    package static let minWidth = 24.0, contrast = 8.0, minOpening = 0.10
    package static let blink = 0.53, maxShift = 0.22
    package static let hold = 0.120, recovery = 0.065
    package static let scale = 0.85...1.15, angles = [10.0, 8, 8]
    package static let fixations = [Point(0.5, 0.5), Point(0.2, 0.2), Point(0.8, 0.8)]
    package static let lambdas = [0.0001, 0.001, 0.01, 0.1, 1]
    package static func grid(test: Bool) -> [Point] {
        let axis = test ? [0.16, 0.5, 0.84] : [0.06, 0.35, 0.65, 0.94]
        var points = axis.flatMap { x in axis.map { Point(x, $0) } }
        if test { points[4] = Point(0.42, 0.57) }
        points.shuffle()
        if !test {
            let corners = points.filter { abs($0.x-0.5) > 0.4 && abs($0.y-0.5) > 0.4 }
            points = corners + points.filter { !corners.contains($0) }
        }
        for i in 1..<points.count {
            let previous = points[i-1]
            if let j = (i..<points.count).first(where: { distance(previous, points[$0]) >= 0.27 }) {
                points.swapAt(i, j)
            }
        }
        return points
    }
}

package func median(_ values: [Double]) -> Double {
    let v = values.sorted()
    return (v[(v.count-1)/2] + v[v.count/2]) / 2
}

package func center(_ points: [Point]) -> Point {
    Point(median(points.map { $0.x }), median(points.map { $0.y }))
}

package func quantile(_ values: [Double], _ p: Double) -> Double {
    values.sorted()[max(0, Int(ceil(Double(values.count) * p)) - 1)]
}

package func pixel(_ p: CGPoint, box: CGRect, frame: Point) -> Point {
    Point(box.minX + p.x * box.width, 1 - box.minY - p.y * box.height) * frame
}

package struct Eye {
    package let middle: Point
    package let opening: Double
    package let pupil: Point?
    package let iris: Point?
    package let image: [Double]

    package init(contour: [Point], pupils: [Point], roll: Double = 0, refineIris: Bool = false,
                 luminance: (Point) -> Double?) throws {
        // Vision uses a bottom-left origin, while pixel buffers point down.
        // On a tilted face min/max X can select the lids instead of canthi.
        // Keep the original axis near upright for compatibility with recordings.
        let axis = abs(roll) < .pi/6 ? Point(1,0) : Point(cos(roll),-sin(roll))
        guard contour.count >= 4, let a = contour.min(by: { dot($0,axis) < dot($1,axis) }),
              let b = contour.max(by: { dot($0,axis) < dot($1,axis) }) else { throw Issue.eyes }
        let w = distance(a, b)
        guard w >= Config.minWidth else { throw Issue.small }
        let x = (b-a)/w, y = Point(-x.y, x.x), c = (a+b)/2
        middle = c
        let heights = contour.map { dot($0-c, y)/w }
        opening = heights.max()! - heights.min()!
        if !pupils.isEmpty {
            let p = pupils.reduce(.zero, +) / Double(pupils.count)
            // Elliptical eye outline. Accept a point inside or near any contour edge.
            var inside = false, near = false
            for i in contour.indices {
                let l = contour[i], r = contour[(i+1) % contour.count]
                if (l.y > p.y) != (r.y > p.y), p.x < l.x + (r.x-l.x)*(p.y-l.y)/(r.y-l.y) {
                    inside.toggle()
                }
                let t = min(1, max(0, dot(p-l, r-l) / max(1e-9, length_squared(r-l))))
                if distance(l + t*(r-l), p) <= 0.08*w { near = true }
            }
            pupil = inside || near ? Point(dot(p-c, x), dot(p-c, y))/w : nil
        } else { pupil = nil }

        if refineIris, let seed = pupil {
            let outline = contour.map { Point(dot($0-c,x), dot($0-c,y))/w }
            iris = Iris.refine(seed:seed,contour:outline) { p in
                luminance(c + x*(w*p.x) + y*(w*p.y))
            }
        } else { iris = nil }
        var cells = [Double](repeating: 0, count: 60)
        for j in 0..<24 {
            let offset = w * 0.56 * ((Double(j)+0.5)/24 - 0.5)
            let row = c + y * offset
            for i in 0..<40 {
                let dx = w * 1.10 * ((Double(i)+0.5)/40 - 0.5)
                guard let value = luminance(row + x*dx) else { throw Issue.eyes }
                cells[(j/4)*10 + i/4] += value / 16
            }
        }
        let mean = cells.reduce(0,+)/60
        let std = sqrt(cells.reduce(0) { $0 + pow($1-mean, 2) }/60)
        guard std >= Config.contrast else { throw Issue.light }
        image = cells.map { ($0 - mean)/std }
    }
}

package enum Issue: String, Error, Codable {
    case absent = "Посмотрите на экран, лицо вне кадра"
    case multiple = "В кадре должно быть одно лицо"
    case small = "Подвиньтесь ближе к камере"
    case eyes = "Оба глаза должны быть видны"
    case light = "Добавьте света перед лицом"
    case blink = "Откройте глаза"
    case pose = "Вернитесь в исходное положение"
    case angle = "Посмотрите прямо на экран"
    case pupil = "Не видны зрачки"
    case stale = "Нет свежего кадра"
}

package enum Mode: String, CaseIterable, Codable {
    case geometry = "Геометрия"
    case image = "Изображение"
    case linear = "Линейная"
    case combined = "Совместная"
}

package struct Observation: Codable {
    package let middle: Point, spacing: Double, openings: Point
    package let angles: [Double?]
    let iris: Point?
    package let features: [Mode: [Double]]

    package init(_ left: Eye, _ right: Eye, yaw: Double?, pitch: Double?, roll: Double?) {
        if let a = left.iris, let b = right.iris { iris = (a+b)/2 } else { iris = nil }
        middle = (left.middle + right.middle)/2
        spacing = distance(left.middle, right.middle)
        openings = Point(left.opening, right.opening)
        let axis = left.middle.x < right.middle.x ? right.middle-left.middle : left.middle-right.middle
        angles = [yaw, pitch, roll ?? atan2(axis.y,axis.x)].map { $0.map { $0 * 180 / .pi } }
        var values: [Mode:[Double]] = [.image: left.image + right.image]
        if let l = left.pupil, let r = right.pupil {
            let g = (l+r)/2
            values[.linear] = [g.x,g.y]
            values[.combined] = [g.x,g.y] + left.image + right.image
            values[.geometry] = [g.x, g.y, g.x*g.x, g.x*g.y, g.y*g.y]
        }
        features = values
    }
}

package struct Posture {
    let reference: Point, spacing: Double, angles: [Double?]
    var eyelids: Eyelids
    var ready = 0
    private var ranges: [ClosedRange<Double>]?

    package init?(_ frames: [Observation], moving: Bool = false) {
        guard frames.count >= Config.minimumFrames else { return nil }
        eyelids = Eyelids(frames,moving:moving)
        reference = center(frames.map { $0.middle })
        spacing = median(frames.map { $0.spacing })
        guard eyelids.opening.min() >= Config.minOpening, spacing > 0 else { return nil }
        angles = (0..<3).map { index in
            let values = frames.compactMap { $0.angles[index] }
            return Double(values.count) >= 0.9*Double(frames.count) ? median(values) : nil
        }
        if moving {
            // Individual axes can span several head widths. Ignore isolated
            // extrema, then add a small margin around the observed range.
            let margins = [0.25*spacing,0.25*spacing,0.15*spacing] + Config.angles
            let rows = frames.map { $0.head }
            ranges = margins.indices.map { j in
                let v = rows.map { $0[j] }
                return (quantile(v,0.01)-margins[j])...(quantile(v,0.99)+margins[j])
            }
        }
    }

    package mutating func reset() { ready = 0; eyelids.reset() }

    package mutating func check(_ frame: Observation, useTemplate: Bool = true) -> Issue? {
        if let ranges {
            let row = frame.head
            for j in ranges.indices where !ranges[j].contains(row[j]) {
                reset()
                return j < 3 ? .pose : .angle
            }
        } else {
            guard distance(frame.middle, reference) <= Config.maxShift*spacing,
                  Config.scale.contains(frame.spacing/spacing) else { reset(); return .pose }
            for i in angles.indices {
                if let angle = angles[i] {
                    guard let value = frame.angles[i], abs(value-angle) <= Config.angles[i] else {
                        reset()
                        return .angle
                    }
                }
            }
        }
        if eyelids.suspect(frame, useTemplate:useTemplate) {
            return .blink
        }
        ready = min(3, ready+1)
        return nil
    }
    package var stable: Bool { ready >= 3 }
}
