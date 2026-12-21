import Accelerate
import Foundation
import simd

private func representative(_ rows: [[Double]]) -> [Double] {
    rows[0].indices.map { i in median(rows.map { $0[i] }) }
}

package struct Fixation {
    let target: Point
    let frames: [[Double]]
    let row: [Double]

    // Mouse calibration gives many correlated frames near the same point.
    // Pool within a small tile so lingering does not dominate the fit.
    init?(moving: [(Point,Observation)], mode: Mode) {
        let samples: [(Point,[Double])] = moving.compactMap { p, o in
            o.features[mode].map { (p,$0) }
        }
        guard samples.count >= 3 else { return nil }
        target = center(samples.map { $0.0 })
        frames = samples.map { $0.1 }
        row = representative(frames)
    }

    package init?(_ target: Point, samples: [(Double, [Double])]) {
        guard samples.count >= 10, samples.last!.0 - samples[0].0 >= 0.45,
              let count = samples.first?.1.count, count > 0,
              samples.allSatisfy({ $0.1.count == count && $0.1.allSatisfy { $0.isFinite } }) else { return nil }
        let rows = samples.map { $0.1 }
        let m = representative(rows)
        let radii = rows.map { row in
            sqrt(zip(row,m).reduce(0.0) { $0 + pow($1.0 - $1.1, 2) })
        }
        let mid = median(radii)
        let mad = median(radii.map { abs($0 - mid) })
        let limit = mid + (mad == 0 ? 0.0001 : 3 * 1.4826 * mad)
        let kept = zip(rows,radii).compactMap { $0.1 <= limit ? $0.0 : nil }
        guard kept.count >= 8 else { return nil }
        self.target = target
        frames = kept
        row = representative(kept)
    }
}

package struct Ridge {
    let origin: [Double], multipliers: [Double], bias: Point, weights: [Point]

    package init?(_ data: [Fixation], mode: Mode, lambda: Double) {
        let n = data.count, count = Double(n)
        guard n >= 2, lambda > 0, let p = data.first?.row.count,
              data.allSatisfy({ $0.row.count == p }) else { return nil }
        let columns = 0..<p
        let means = columns.map { j in data.reduce(0) { $0 + $1.row[j] } / count }
        var scale = [Double](repeating: 1, count: p)
        if mode == .geometry || mode == .linear || mode == .combined {
            for j in columns where mode != .combined || j < 2 {
                let std = sqrt(data.reduce(0) { $0 + pow($1.row[j]-means[j], 2) }/count)
                scale[j] = std < 0.00001 ? 0 : 1/std
            }
        }
        if mode == .combined {
            // Give the two pupil coordinates and the image block comparable
            // energy. Estimate the scaling only on this fold's training rows.
            guard p == 122 else { return nil }
            var imageEnergy = 0.0
            for sample in data {
                for j in 2..<p { imageEnergy += pow(sample.row[j]-means[j],2) }
            }
            guard imageEnergy > 1e-8 else { return nil }
            let factor = sqrt(2*count/imageEnergy)
            for j in 2..<p { scale[j] = factor }
        }
        var sum = 0.0
        for sample in data {
            for j in columns { sum += pow((sample.row[j]-means[j])*scale[j], 2) }
        }
        let rms = sqrt(sum/count)
        guard rms.isFinite, rms >= 0.000001 else { return nil }
        scale = scale.map { $0/rms }
        let z = data.map { s in columns.map { (s.row[$0]-means[$0])*scale[$0] } }
        let mean = data.reduce(Point.zero) { $0 + $1.target }/count
        // Symmetric Gram matrix and two column-major right hand sides for LAPACK.
        var k = [Double](repeating: 0, count: n*n)
        var a = data.map { $0.target.x-mean.x } + data.map { $0.target.y-mean.y }
        for i in data.indices {
            for j in i..<n {
                k[i+j*n] = columns.reduce(0.0) { $0 + z[i][$1]*z[j][$1] }
            }
            k[i+i*n] += lambda*count
        }
        var uplo: Int8 = 85, dimension = Int32(n), rhs: Int32 = 2, ld = dimension, ldb = dimension, status: Int32 = 0
        dposv_(&uplo, &dimension, &rhs, &k, &ld, &a, &ldb, &status)
        guard status == 0, a.allSatisfy({ $0.isFinite }) else { return nil }
        weights = columns.map { j in
            data.indices.reduce(Point.zero) { $0 + z[$1][j]*Point(a[$1],a[n+$1]) }
        }
        origin = means
        multipliers = scale
        bias = mean
    }

    package func predict(_ row: [Double]) -> Point? {
        guard row.count == origin.count else { return nil }
        var result = bias
        for j in row.indices { result += weights[j] * ((row[j]-origin[j])*multipliers[j]) }
        return result.x.isFinite && result.y.isFinite ? result : nil
    }
}

package struct Model {
    package let mode: Mode, lambda: Double, fit: Ridge, size: Point
    let residuals: [[Point]]

    private func errors(_ delta: Point) -> [Double] {
        residuals.map { values in median(values.map { length($0 + delta) }) }
    }

    package func radius(_ delta: Point) -> Double { max(12, quantile(errors(delta), 0.8)) }

    package func raw(_ observation: Observation) -> Point? {
        guard let row = observation.features[mode], let value = fit.predict(row) else { return nil }
        return value * size
    }

    package static func select(_ sets: [Mode: [Fixation]], size: Point) -> Model? {
        var best = [Mode: (model: Model, error: Double)]()
        for (mode, all) in sets where all.count == 16 {
            candidate: for lambda in Config.lambdas {
                if Task.isCancelled { return nil }
                var errors = [[Point]]()
                for i in all.indices {
                    var train = all
                    let held = train.remove(at: i)
                    guard let fit = Ridge(train, mode: mode, lambda: lambda) else { continue candidate }
                    let e = held.frames.compactMap { fit.predict($0) }.map { ($0 - held.target)*size }
                    guard e.count == held.frames.count else { continue candidate }
                    errors.append(e)
                }
                guard let fit = Ridge(all, mode: mode, lambda: lambda) else { continue }
                let model = Model(mode: mode, lambda: lambda, fit: fit, size: size, residuals: errors)
                // Penalize both systematic fixation error and unstable frames.
                let score = errors.reduce(0.0) { total, frames in
                    let fixation = center(frames)
                    let spread = quantile(frames.map { distance($0,fixation) },0.90)
                    return total + length(fixation) + 0.25*spread
                } / 16
                if score.isFinite && score <= (best[mode]?.error ?? .infinity) {
                    best[mode] = (model,score)
                }
            }
        }
        guard let minimum = best.values.map({ $0.error }).min() else { return nil }
        for mode in [Mode.linear, .geometry, .image, .combined] {
            if let candidate = best[mode], candidate.error <= minimum*1.03 { return candidate.model }
        }
        return nil
    }
}

// Input is always the uncorrected prediction. A rejected offset resets to zero.
// nil means insufficient or unstable measurements, requiring another pass.
package func correction(_ groups: [[(Double,Point)]], size: Point) -> Point? {
    guard groups.count == 3 else { return nil }
    let d = length(size)
    var errors = [Point]()
    for (group, target) in zip(groups, Config.fixations) {
        guard group.count >= 10, group.last!.0-group[0].0 >= 0.45 else { return nil }
        let points = group.map { $0.1 }
        let p = center(points)
        guard quantile(points.map { distance(p,$0) }, 0.9) <= 0.04*d else { return nil }
        errors.append(p-target*size)
    }
    let delta = -errors[0]
    guard length(delta) <= 0.08*d else { return nil }
    let increases = errors.dropFirst().map { length($0 + delta) - length($0) }
    return increases.reduce(0,+) < 0 && increases.max()! <= 0.01*d ? delta : .zero
}
