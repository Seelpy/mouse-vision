import Foundation
import simd

extension Observation {
    // Relative pupil location. When Vision has no pupil, approximate the
    // direction from the centroid of dark pixels in the two normalized patches.
    func signal(_ mode: Mode) -> Point? {
        guard let row = features[mode] else { return nil }
        if mode == .geometry { return Point(row[0], row[1]) }
        var sum = Point.zero, weight = 0.0
        for (i,v) in row.enumerated() {
            let w = max(0,-v)
            let x = (Double(i % 10)+0.5)/10 - 0.5
            let y = (Double(i % 60 / 10)+0.5)/6 - 0.5
            sum += w * Point(x*1.1,y*0.56)
            weight += w
        }
        return weight > 0 ? sum / weight : nil
    }
}

// This predictor never receives the current target. Early estimates use a
// neutral eye reference and a rough gain for an unmirrored laptop camera.
// After four corner observations a provisional regression replaces that gain.
struct Preview {
    let baseline: [Mode:Point]
    var fits = [Mode:Ridge]()
    init(_ neutral: [Observation]) {
        var references = [Mode:Point]()
        for mode in [Mode.geometry, .image] {
            let points = neutral.compactMap { $0.signal(mode) }
            if points.count >= 5 { references[mode] = center(points) }
        }
        baseline = references
    }

    mutating func train(_ sets: [Mode:[Fixation]]) {
        fits.removeAll()
        for (mode,rows) in sets where rows.count >= 4 {
            fits[mode] = Ridge(rows, mode:mode, lambda:0.01)
        }
    }

    func predict(_ frame: Observation) -> (Point, String)? {
        for mode in [Mode.geometry, .image] {
            if let row = frame.features[mode], let uv = fits[mode]?.predict(row) {
                return (uv, "Предварительная модель")
            }
        }
        for mode in [Mode.geometry, .image] {
            if let base = baseline[mode], let signal = frame.signal(mode) {
                let gain = mode == .geometry ? Point(-4.5,7) : Point(-6,10)
                return (Point(0.5,0.5) + (signal-base)*gain, "Грубая оценка")
            }
        }
        return nil
    }
}

// No wall-clock timeout. Keep at most a short, contiguous window of usable
// measurements. A dropout invalidates only the pending confirmation.
struct Window {
    var frames: [(Double,Observation)] = []

    mutating func add(_ frame: Observation, time: Double, duration: Double) {
        frames.append((time,frame))
        frames.removeAll { time-$0.0 > duration + 0.50 }
    }

    func progress(duration: Double, count: Int) -> Double {
        guard let first = frames.first, let last = frames.last else { return 0 }
        return min(1, (last.0-first.0)/duration, Double(frames.count)/Double(count))
    }

    var stable: Bool {
        let recent = frames.suffix(12)
        for mode in [Mode.geometry, .image] {
            let points = recent.compactMap { $0.1.signal(mode) }
            if points.count < 8 { continue }
            let m = center(points)
            let spread = quantile(points.map { distance($0,m) }, 0.8)
            let drift = distance(center(Array(points.prefix(4))),center(Array(points.suffix(4))))
            return spread <= 0.035 && drift <= 0.045
        }
        return false
    }

    func fixation(_ target: Point, mode: Mode) -> Fixation? {
        let series: [(Double,[Double])] = frames.compactMap { time, frame in
            frame.features[mode].map { (time,$0) }
        }
        return Fixation(target,samples:series)
    }
}
