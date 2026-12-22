import Foundation
import simd

// Targets live outside Session. Neither the estimator nor the gaze filter
// receives the answer. Count only the fresh prediction at confirmation.
package struct IconTrial {
    private let targets: [Point]
    private let size: Point
    package private(set) var attempts = 0, hits = 0, missing = 0
    private var shown: Double?
    private var dwell = Dwell()
    private var errors = [Double]()
    package private(set) var fixationHits = 0, fixationMissing = 0
    package var medianPoints: Double? { errors.isEmpty ? nil : median(errors) }
    package var p90Points: Double? { errors.isEmpty ? nil : quantile(errors,0.9) }
    package func ready(at now: Double) -> Bool { dwell.point(at:now) != nil }
    package mutating func observe(_ prediction: (Double,Point)?, now: Double) {
        guard let start = shown else { return }
        if dwell.shown == nil { dwell.paint(nil,now:start) }
        dwell.paint(prediction,now:now)
    }

    package init(size: Point) {
        self.size = size
        var grid = [Point]()
        for x in 0..<10 {
            for y in 0..<10 {
                let p = Point(Double(x)+Double.random(in:0.2...0.8),Double(y)+Double.random(in:0.2...0.8))
                grid.append(16 + p/10*(size-32))
            }
        }
        targets = grid.shuffled()
    }

    package static func hit(_ p: Point, target: Point, size: Point) -> Bool {
        guard p.min() >= 0, (size-p).min() > 0 else { return false }
        let offset = p-target
        return abs(offset.x) <= 12 && abs(offset.y) <= 12
    }

    package var target: Point? { attempts < targets.count ? targets[attempts] : nil }
    package static let goalPercent = 95

    // Count missing predictions in the denominator. Never round a near miss up.
    package static func meetsGoal(hits: Int, attempts: Int, percent: Int = goalPercent) -> Bool {
        attempts > 0 && hits*100 >= attempts*percent
    }

    package var passed: Bool { attempts == 100 && Self.meetsGoal(hits:hits,attempts:attempts) }
    package mutating func paint(at now: Double) { if shown == nil { shown = now } }
    package mutating func confirm(_ prediction: (Double,Point)?, now: Double) {
        guard let target, let start = shown, now-start >= 0.30 else { return }
        if let (stamp,p) = prediction, stamp >= start, stamp <= now, now-stamp <= Config.maxAge {
            errors.append(distance(p,target))
            if Self.hit(p,target:target,size:size) { hits += 1 }
        } else { missing += 1 }
        // Compare both estimators on exactly the same confirmations. No
        // choosing whichever output happened to be closer to the target.
        observe(prediction,now:now)
        if let fixation = dwell.point(at:now) {
            if Self.hit(fixation,target:target,size:size) { fixationHits += 1 }
        } else { fixationMissing += 1 }
        dwell = Dwell()
        attempts += 1
        shown = nil
    }
}
