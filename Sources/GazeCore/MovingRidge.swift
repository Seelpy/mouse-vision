import Foundation
import Accelerate
import simd

extension Observation {
    var head: [Double] { [middle.x,middle.y,spacing] + angles.map { $0 ?? 0 } }

    func movingRow(_ mode: Mode) -> [Double]? {
        guard let row = features[mode] else { return nil }
        return row + head + [openings.x,openings.y]
    }
}

// Fixed targets use the small dual solve. For a moving cursor, retain each
// observation and solve in feature space so cost is linear in recording time.
extension Ridge {
    init?(moving data: [(Point,Observation)], mode: Mode, lambda: Double, size: Point) {
        let samples: [(Point,[Double])] = data.compactMap { p,o in o.movingRow(mode).map { (p,$0) } }
        let count = samples.count
        guard count >= 40, count*5 >= data.count*4 else { return nil }
        self.init(weighted:samples,lambda:lambda,size:size)
    }

    init?(weighted samples: [(Point,[Double])], lambda: Double, size: Point) {
        let count = samples.count
        guard count > 0, let cols = samples.first?.1.count, cols > 0,
              samples.allSatisfy({ $0.1.count == cols && $0.1.allSatisfy { $0.isFinite } }) else { return nil }
        let n = Double(count), stride = cols+1
        var means = [Double](repeating:0,count:cols)
        var scales = means
        for (_,v) in samples {
            for j in v.indices { means[j] += v[j]/n }
        }
        for (_,v) in samples {
            for j in v.indices { let d = v[j]-means[j]; scales[j] += d*d/n }
        }
        scales = scales.map { $0 < 1e-8 ? 0 : 1/sqrt($0) }
        guard scales.contains(where:{ $0 > 0 }) else { return nil }
        var x = [Double](repeating:1,count:count*stride)
        for (i,s) in samples.enumerated() {
            for j in 0..<cols { x[i*stride+j] = (s.1[j]-means[j])*scales[j] }
        }
        var importance = [Double](repeating:1,count:count)
        var beta = [Double](repeating:0,count:2*stride)
        let diagonal = length(size)
        for pass in 0...2 {
            if Task.isCancelled { return nil }
            var weighted = x
            var rhs = [Double](repeating:0,count:2*stride)
            for i in 0..<count {
                let t = samples[i].0
                for j in 0..<stride {
                    let k = i*stride+j
                    weighted[k] *= importance[i]
                    rhs[j] += weighted[k]*t.x
                    rhs[j+stride] += weighted[k]*t.y
                }
            }
            var gram = [Double](repeating:0,count:stride*stride)
            let m = Int32(stride)
            cblas_dgemm(CblasColMajor,CblasNoTrans,CblasTrans,m,m,Int32(count),1,x,m,weighted,m,0,&gram,m)
            for j in 0..<cols { gram[j*stride+j] += lambda*n }
            var upper: Int8 = 85, dimension = m, nrhs: Int32 = 2, ld = m, ldb = m, status: Int32 = 0
            dposv_(&upper,&dimension,&nrhs,&gram,&ld,&rhs,&ldb,&status)
            guard status == 0, rhs.allSatisfy({ $0.isFinite }) else { return nil }
            beta = rhs
            if pass == 2 { break }
            // Huber weights reduce the influence of a missed fixation without
            // assuming which frames are wrong or removing a fixed percentage.
            for i in 0..<count {
                var estimate = Point.zero
                for j in 0..<stride { estimate += Point(beta[j],beta[stride+j])*x[i*stride+j] }
                let residual = length((estimate-samples[i].0)*size)/diagonal
                importance[i] = min(1,0.08/max(1e-8,residual))
            }
        }
        origin = means
        multipliers = scales
        weights = (0..<cols).map { Point(beta[$0],beta[stride+$0]) }
        bias = Point(beta[cols],beta[stride+cols])
    }
}
