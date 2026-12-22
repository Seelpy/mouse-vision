import Accelerate
import Foundation
import simd

// A small CPU model trained from scratch on the current recording. No weights
// or calibration frames are sent to a service or embedded in the bundle.
struct PersonalNetwork {
    private let mean: [Float], scale: [Float], members: [[Layer]]
    private static let width = 128

    // Reproducible shuffling, initialisation and dropout across replay runs.
    private struct Generator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return state
        }

        mutating func uniform() -> Float { Float(next() >> 40)/16777216 }
    }

    private struct Layer {
        let inputs: Int, outputs: Int
        var weights: [Float]

        init(_ inputs: Int, _ outputs: Int, rng: inout Generator) {
            self.inputs = inputs
            self.outputs = outputs
            let scale = 1/sqrt(Float(inputs))
            weights = (0..<((inputs+1)*outputs)).map { _ in (2*rng.uniform()-1)*scale }
        }

        // Last row of weights is the bias. Samples are rows.
        func forward(_ x: [Float]) -> [Float] {
            let count = x.count/inputs
            var y = [Float](repeating:0,count:count*outputs)
            let n = Int32(outputs), m = Int32(count), k = Int32(inputs)
            cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasNoTrans,m,n,k,1,x,k,weights,n,0,&y,n)
            for i in 0..<count {
                for j in 0..<outputs { y[i*outputs+j] += weights[inputs*outputs+j] }
            }
            return y
        }

        func backward(_ x: [Float], _ dy: [Float], gradient: inout [Float], first: Bool) -> [Float] {
            let count = x.count/inputs
            let n = Int32(outputs), m = Int32(count), k = Int32(inputs)
            cblas_sgemm(CblasRowMajor,CblasTrans,CblasNoTrans,k,n,m,1,x,k,dy,n,0,&gradient,n)
            for j in 0..<outputs {
                var sum: Float = 0
                for i in 0..<count { sum += dy[i*outputs+j] }
                gradient[inputs*outputs+j] = sum
            }
            if first { return [] }
            var dx = [Float](repeating:0,count:x.count)
            cblas_sgemm(CblasRowMajor,CblasNoTrans,CblasTrans,m,k,n,1,dy,n,weights,n,0,&dx,k)
            return dx
        }
    }

    private struct Adam {
        var first: [Float], second: [Float], gradient: [Float]
        var beta1: Float = 1, beta2: Float = 1

        init(_ layer: Layer) {
            gradient = Array(repeating:0,count:layer.weights.count)
            first = gradient
            second = gradient
        }

        mutating func update(_ layer: inout Layer) {
            beta1 *= 0.9
            beta2 *= 0.999
            let rate = Float(0.003)/(1-beta1)
            let varianceScale = 1/(1-beta2)
            for j in gradient.indices {
                let g = gradient[j]
                first[j] = 0.9*first[j]+0.1*g
                second[j] = 0.999*second[j]+0.001*g*g
                layer.weights[j] *= 1-0.003*0.025
                layer.weights[j] -= rate*first[j]/(sqrt(second[j]*varianceScale)+1e-8)
            }
        }
    }

    private static func train(_ x: [[Float]], _ y: [Point], size: Point,
                              seed: UInt64) -> [Layer]? {
        var rng = Generator(state:seed)
        var layers = [Layer(width,64,rng:&rng), Layer(64,32,rng:&rng), Layer(32,2,rng:&rng)]
        var optimizer = layers.map(Adam.init)
        var order = Array(x.indices)
        let axis = size/length(size)
        for _ in 0..<60 {
            if Task.isCancelled { return nil }
            for i in stride(from:order.count-1,through:1,by:-1) {
                order.swapAt(i,Int(rng.next()%UInt64(i+1)))
            }
            for start in stride(from:0,to:order.count,by:128) {
                let batch = order[start..<min(start+128,order.count)]
                var inputs = [[Float]](), derivatives = [[Float]]()
                var value = batch.flatMap { x[$0] }
                for i in layers.indices {
                    inputs.append(value)
                    value = layers[i].forward(value)
                    if i == 2 { break }
                    var slope = value
                    for j in value.indices {
                        let u = value[j], sigmoid = 1/(1+exp(-u))
                        let mask: Float = rng.uniform() < 0.15 ? 0 : 1/0.85
                        slope[j] = mask*sigmoid*(1+u*(1-sigmoid))
                        value[j] = mask*u*sigmoid
                    }
                    derivatives.append(slope)
                }
                // Smooth L1 on screen distances limits the effect of
                // accidental glances without deleting hard examples.
                for (i,index) in batch.enumerated() {
                    for j in 0..<2 {
                        let error = (Double(value[i*2+j])+0.5-y[index][j])*axis[j]
                        value[i*2+j] = Float(max(-1,min(1,error/0.04))*axis[j]/Double(2*batch.count))
                    }
                }
                for i in layers.indices.reversed() {
                    if i < 2 {
                        for j in value.indices { value[j] *= derivatives[i][j] }
                    }
                    value = layers[i].backward(inputs[i],value,gradient:&optimizer[i].gradient,first:i == 0)
                    optimizer[i].update(&layers[i])
                }
            }
        }
        guard layers.allSatisfy({ $0.weights.allSatisfy { $0.isFinite } }) else { return nil }
        return layers
    }

    init?(_ samples: [(Point,Observation)], size: Point) {
        let rows = samples.compactMap { $0.1.movingRow(.image) }
        guard samples.count >= 256, rows.count == samples.count,
              rows.allSatisfy({ $0.count == Self.width && $0.allSatisfy { $0.isFinite } }) else { return nil }
        let count = Double(rows.count)
        var mu = [Double](repeating:0,count:Self.width), sd = mu
        for row in rows {
            for j in row.indices { mu[j] += row[j]/count }
        }
        for row in rows {
            for j in row.indices { sd[j] += pow(row[j]-mu[j],2)/count }
        }
        sd = sd.map { $0 < 1e-8 ? 0 : 1/sqrt($0) }
        let x = rows.map { row in row.indices.map { Float((row[$0]-mu[$0])*sd[$0]) } }
        let labels = samples.map { $0.0 }
        var nets = [[Layer]]()
        for i in 1...4 {
            guard let net = Self.train(x,labels,size:size,seed:UInt64(i) &* 0x9E3779B97F4A7C15) else { return nil }
            nets.append(net)
        }
        mean = mu.map(Float.init)
        scale = sd.map(Float.init)
        members = nets
    }

    func predict(_ o: Observation) -> Point? {
        guard let row = o.movingRow(.image), row.count == Self.width else { return nil }
        let x = row.indices.map { (Float(row[$0])-mean[$0])*scale[$0] }
        var p = Point.zero
        for layers in members {
            var value = x
            for i in layers.indices {
                value = layers[i].forward(value)
                if i < 2 { for j in value.indices { value[j] /= 1+exp(-value[j]) } }
            }
            p += Point(Double(value[0]),Double(value[1]))
        }
        return p.x.isFinite && p.y.isFinite ? p/Double(members.count)+0.5 : nil
    }
}
