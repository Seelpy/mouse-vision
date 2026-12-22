import Foundation
import simd

package struct Tracker {
    private var window: [Point] = [], history: [(Double, Point)] = []
    private var velocity = Point.zero
    private var last = -Double.infinity
    package private(set) var direction = "нет данных"
    package init() {}

    // Exclude the interrupted interval from smoothing. Otherwise a single
    // missing frame can amplify the first displacement after a short gap.
    mutating func resume(at time: Double) {
        guard last.isFinite, last < time else { return }
        velocity = .zero
        last = max(last,time-1.0/30)
    }

    package mutating func update(_ point: Point, time: Double, diagonal d: Double, moving: Bool = false, predictMotion: Bool = false) -> Point? {
        guard time.isFinite, time > last else { return nil }
        guard point.x.isFinite && point.y.isFinite else { self = Tracker(); return nil }
        let dt = time - last
        if dt > Config.maxAge { self = Tracker() }
        last = time
        window.append(point)
        if window.count < 3 { return nil }
        // A two-frame excursion cannot move the median of a full window.
        if window.count > 5 { window.removeFirst() }
        // The five-frame median costs two frames of latency, especially
        // visible on 15 Hz recordings. Follow ordinary pursuit immediately,
        // but require corroboration for a large discontinuous jump.
        var p = center(window)
        if moving, let (_,q) = history.last {
            let v = point-q
            let previous = window[window.count-2]-q
            let unconfirmed = length(v) > 0.13*d && dot(v,previous) < 0.4*length_squared(v)
            p = unconfirmed ? q : point
        }
        var result = p
        if predictMotion, moving, let (_, q) = history.last {
            // Causal one-step prediction for smooth pursuit. Bound extrapolation
            // and stop at a rejected spike instead of carrying the old speed.
            let step = velocity*dt
            let estimate = q+step/max(1,length(step)/(0.075*d))
            let offset = p-estimate
            let speed = min(1,length(offset)/(0.09*d))
            let alpha = 1-exp(-2*Double.pi*dt*(1+4*speed*speed))
            if distance(p,q) <= d*0.005 {
                result = q
                velocity = .zero
            } else {
                result = estimate+alpha*offset
                let mix = 1-pow(0.6,dt*15)
                velocity = velocity*(1-mix) + (result-q)*(mix/dt)
            }
        } else if let (_, q) = history.last {
            let offset = p-q
            let separation = length(offset)/d
            // Keep a small still region around the last published location.
            // Accelerate for consistent motion, without differentiating noisy pixels.
            let spread = median(window.map { distance($0,p) }) / d
            let deadband = moving ? 0.005 : min(0.005, max(0.0015,0.15*spread))
            if separation <= deadband {
                result = q
            } else {
                let ramp = min(1,max(0,(separation-max(0.012,spread*1.35))/0.072))
                let pursuit = min(1,max(0,(separation-0.012)/0.07))
                let cutoff = moving ? 1 + 10*pursuit*pursuit : 0.60 + 10*ramp*ramp
                let alpha = 1 - exp(-2*Double.pi*cutoff*dt)
                result = q + alpha*offset
            }
        }
        history.removeAll { time - $0.0 > 0.17 }
        direction = "нет данных"
        if let item = history.min(by: { abs(time-$0.0-0.12) < abs(time-$1.0-0.12) }),
           time-item.0 >= 0.07 {
            let v = result-item.1
            let i = (Int(round(atan2(v.y,v.x)*4 / .pi))+8)%8
            direction = length(v) < 0.02*d ? "стабильно" : ["→","↘","↓","↙","←","↖","↑","↗"][i]
        }
        history.append((time,result))
        return result
    }
}

package struct Report {
    package let size: Point, radius: Double
    package private(set) var hits = 0, available = 0, covered = 0
    package private(set) var errors: [Double] = [], jitters: [Double] = []
    package var diagonal: Double { length(size) }
    package var complete: Bool { errors.count == 9 }
    package var passed: Bool {
        complete && hits >= 7 && Double(available)/126 >= 0.85 &&
        median(errors) <= 0.08*diagonal && errors.max()! <= 0.2*diagonal &&
        radius <= 0.15*diagonal && median(jitters) <= 0.03*diagonal
    }
    package init(size: Point, radius: Double) {
        self.size = size
        self.radius = radius
    }
    package mutating func record(target: Point, points: [Point]) {
        available += points.count
        guard points.count >= 10 else { return }
        let p = center(points), uv = p/size
        let error = distance(p, target*size)
        errors.append(error)
        jitters.append(quantile(points.map { distance(p,$0) }, 0.9))
        if error <= radius { covered += 1 }
        if floor(uv.x*3) == floor(target.x*3), floor(uv.y*3) == floor(target.y*3) { hits += 1 }
    }
}

// Fill the validation grid from predictions available at each sample deadline.
// Consume elapsed deadlines before replacing a prediction with a newer one.
package struct Sampler {
    private var next = 0
    package private(set) var points = [Point]()
    package init() {}
    package mutating func tick(start: Double, now: Double, prediction: (Double, Point)?) {
        while next < 14 {
            let t = start + 0.475 + Double(next)*0.05
            guard now >= t else { return }
            if let (stamp,point) = prediction, stamp <= t, t-stamp <= Config.maxAge {
                points.append(point)
            }
            next += 1
        }
    }
}
