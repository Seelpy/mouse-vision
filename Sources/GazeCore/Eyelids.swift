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

        // A single weak image match is common when looking down. Require
        // narrowing of the same eye to corroborate a weak match.
        func match(_ row: [Double]) -> Int {
            let shut = Self.rms(row,closed)
            guard shut < separation * 0.73 else { return 0 }
            let visible = open.map { Self.rms(row,$0) }.min()!
            if shut < 0.48*separation && shut < 0.55*visible { return 2 }
            return shut < visible * 0.77 ? 1 : 0
        }
    }

    private var templates: [Template?] = [nil,nil]
    private var openRows: [[Double]]
    let opening: Point
    private var threshold = Point(repeating:Config.blink)
    private var previous: Point?
    var personalized: Bool { templates.contains { $0 != nil } }

    init(_ frames: [Observation], moving: Bool = false) {
        opening = Point(quantile(frames.map { $0.openings.x },0.75),
                        quantile(frames.map { $0.openings.y },0.75))
        if moving {
            // Looking down changes aperture. Use a conservative lower bound
            // from the training sweep, not the widest neutral gaze alone.
            for i in 0..<2 {
                let low = quantile(frames.map { $0.openings[i] },0.08)
                threshold[i] = min(Config.blink,max(0.40,0.80*low/opening[i]))
            }
            openRows = []
        } else { openRows = frames.compactMap { $0.features[.image] } }
    }

    private func patch(_ row: [Double], _ i: Int) -> [Double] {
        Array(row[(60*i)..<(60*i+60)])
    }

    mutating func learn(_ frames: [Observation]) {
        let closed = frames.compactMap { $0.features[.image] }
        for i in 0..<2 {
            let a = openRows.map { patch($0,i) }, b = closed.map { patch($0,i) }
            templates[i] = Template(open:a,shut:b)
            // Calibrate each aperture only with a distinct closed sample.
            // If Vision still reports open contours, keep the default cutoff.
            if templates[i] != nil {
                let shut = quantile(frames.map { $0.openings[i] },0.8)/opening[i]
                threshold[i] = min(Config.blink, max(0.40, shut + 0.30*(1-shut)))
            }
        }
        openRows.removeAll()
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

    mutating func reset() { previous = nil }

    // SignalGate already requires consecutive reliable frames to resume.
    // The same gaze must pass the same test before and after a blink.
    mutating func suspect(_ frame: Observation, useTemplate: Bool) -> Bool {
        let relative = frame.openings/opening
        let abrupt = previous.map { ($0-relative).max() > 0.20 && relative.min() < 0.81 } ?? false
        previous = relative
        let ratio = relative/threshold
        if ratio.max() < 1 || ratio.min() < 0.75 { return true }
        if useTemplate, let row = frame.features[.image] {
            for i in 0..<2 {
                guard let template = templates[i] else { continue }
                let match = template.match(patch(row,i))
                if match == 2 || (match == 1 && relative[i] < threshold[i]+0.12) { return true }
            }
        }
        return abrupt
    }
}
