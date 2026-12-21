import Foundation
import simd

// The two 10×6 patches are normalized independently by Eye. Match each eye
// separately, so closing one eye can also invalidate a binocular prediction.
struct Eyelids {
    private struct Template {
        let closed: [Double]
        var open: [[Double]]
        let separation: Double

        static func rms(_ a: [Double], _ b: [Double]) -> Double {
            sqrt(zip(a,b).reduce(0.0) { $0 + pow($1.0-$1.1,2) }/Double(a.count))
        }

        static func prototype(_ rows: [[Double]]) -> [Double] {
            rows[0].indices.map { i in median(rows.map { $0[i] }) }
        }

        init?(open: [[Double]], shut: [[Double]]) {
            guard open.count >= 10, shut.count >= 5 else { return nil }
            let a = Self.prototype(open), b = Self.prototype(shut)
            let gap = Self.rms(a,b)
            let noise = max(quantile(open.map { Self.rms($0,a) },0.8),
                            quantile(shut.map { Self.rms($0,b) },0.8))
            guard gap > max(0.30,1.8*noise) else { return nil }
            self.open = [a]
            closed = b
            separation = gap
        }

        func matches(_ row: [Double], recovering: Bool) -> Bool {
            let shut = Self.rms(row,closed)
            guard shut < separation * (recovering ? 0.97 : 0.83) else { return false }
            let visible = open.map { Self.rms(row,$0) }.min()!
            return shut < visible * (recovering ? 1.06 : 0.86)
        }
    }

    private var templates: [Template?] = [nil,nil]
    private var openRows: [[Double]]
    private var previous: Point?
    private var latched = false
    private var consecutive = 0
    var personalized: Bool { templates.contains { $0 != nil } }

    init(_ frames: [Observation]) {
        openRows = frames.compactMap { $0.features[.image] }
    }

    private func patch(_ row: [Double], _ i: Int) -> [Double] {
        Array(row[(60*i)..<(60*i+60)])
    }

    mutating func learn(_ frames: [Observation]) {
        let closed = frames.compactMap { $0.features[.image] }
        for i in 0..<2 {
            let a = openRows.map { patch($0,i) }, b = closed.map { patch($0,i) }
            templates[i] = Template(open:a,shut:b)
        }
        openRows.removeAll()
        latched = true
        reset()
    }

    mutating func addOpen(_ frames: [Observation]) {
        guard personalized else { return }
        let rows = frames.compactMap { $0.features[.image] }
        guard !rows.isEmpty else { return }
        for i in 0..<2 where templates[i] != nil {
            let reference = Template.prototype(rows.map { patch($0,i) })
            templates[i]?.open.append(reference)
        }
    }

    mutating func reset() { previous = nil; consecutive = 0 }

    mutating func blocks(_ frame: Observation, relative: Point) -> Bool {
        let abrupt = previous.map { ($0-relative).max() > 0.19 && relative.min() < 0.86 } ?? false
        previous = relative
        var shut = relative.min() < Config.blink || abrupt
        if let row = frame.features[.image] {
            for i in 0..<2 where templates[i] != nil {
                if templates[i]!.matches(patch(row,i),recovering:latched) { shut = true }
            }
        }
        if shut || (latched && relative.min() < Config.reopen) {
            latched = true
            consecutive = 0
            return true
        }
        if latched {
            consecutive += 1
            if consecutive < 3 { return true }
            latched = false
        }
        return false
    }
}
