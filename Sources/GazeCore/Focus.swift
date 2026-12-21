import Foundation
import simd

// A display refresh can repeat the last camera frame. Only unique camera
// timestamps after presentation and settling contribute to a fixation.
private struct Dwell {
    var shown: Double?
    var frames = [(Double, Point)]()

    mutating func paint(_ sample: (Double, Point)?, now: Double) {
        guard let start = shown else { shown = now; return }
        frames.removeAll { now-$0.0 > 0.45 }
        guard let (stamp, p) = sample, stamp >= start+0.3, stamp <= now,
              now-stamp <= Config.maxAge, p.x.isFinite, p.y.isFinite else {
            frames.removeAll()
            return
        }
        if let last = frames.last {
            guard stamp > last.0 else { return }
            if stamp-last.0 > Config.maxAge { frames.removeAll() }
        }
        frames.append((stamp,p))
    }

    func point(at now: Double) -> Point? {
        guard frames.count >= 4, let last = frames.last, now-last.0 <= Config.maxAge,
              last.0-frames[0].0 >= 0.18 else { return nil }
        return center(frames.map { $0.1 })
    }
}

// Fit local offsets from 16 fixations. Bound the influence of a mislabeled
// point and shrink to the uncorrected estimate outside the sampled area.
package struct FocusMap {
    let size: Point
    let pairs: [(Point, Point)]

    func map(_ p: Point) -> Point {
        var offset = Point.zero, weight = 0.25
        for (observed, target) in pairs {
            let w = exp(-length_squared((p-observed)/size)/(2*0.21*0.21))
            let error = target-observed
            offset += error*w/max(1,length(error)/(0.12*length(size)))
            weight += w
        }
        return p+offset/weight
    }
}

package struct FocusTrial {
    private let size: Point
    private var dwell = Dwell()
    private var pairs = [(Point,Point)]()
    private let targets: [Point]
    package private(set) var result: (before: Double, after: Double, accepted: Bool)?
    package var target: Point? { pairs.count < targets.count ? targets[pairs.count] : nil }
    package var count: Int { pairs.count }

    package init(size: Point) {
        self.size = size
        targets = (Config.grid(test:false)+Config.grid(test:true)).map { $0*size }
    }

    package mutating func paint(_ sample: (Double, Point)?, now: Double) {
        dwell.paint(sample,now:now)
    }

    package func ready(at now: Double) -> Bool {
        guard let p = dwell.point(at:now) else { return false }
        let scatter = dwell.frames.map { distance($0.1,p) }
        return quantile(scatter,0.8) <= 0.045*length(size)
    }

    package mutating func confirm(in session: Session, now: Double) {
        guard let target, ready(at:now), let p = dwell.point(at:now) else { return }
        pairs.append((p,target))
        dwell = Dwell()
        guard pairs.count == targets.count else { return }
        let model = FocusMap(size:size,pairs:Array(pairs.prefix(16)))
        let check = pairs.suffix(9)
        let old = check.map { distance(session.focusMap?.map($0.0) ?? $0.0,$0.1) }
        let new = check.map { distance(model.map($0.0),$0.1) }
        let accept = median(old) > 0 && median(new) <= 0.95*median(old) && quantile(new,0.9) <= quantile(old,0.9)
        result = (median(old),median(new),accept)
        if accept { session.focusMap = model }
    }
}

// The candidate generator never sees the highlighted ID. The second stage
// commits to exactly one candidate, even if the answer is absent.
package struct ChoiceTrial {
    private let size: Point
    private let order: [Int]
    private var dwell = Dwell()
    package let icons: [Point]
    package let tiles: [Point]
    private var ranking = [Int]()
    package private(set) var page = 0, firstPageHits = 0
    package var candidates: [Int] { ranking.dropFirst(page*9).prefix(9).sorted() }
    package private(set) var attempts = 0, direct = 0, assisted = 0, missing = 0, excluded = 0
    package var target: Int? { attempts < order.count ? order[attempts] : nil }
    package var refining: Bool { !ranking.isEmpty }
    package var pages: Int { (ranking.count+8)/9 }

    package mutating func nextPage() {
        guard refining else { return }
        page = (page+1)%pages
        dwell = Dwell()
    }

    package init(size: Point) {
        self.size = size
        // Every position is possible on every trial, including repeats.
        order = (0..<100).map { _ in Int.random(in:0..<100) }
        func grid(_ n: Int) -> [Point] {
            let area = size-Point(32,112)
            return (0..<(n*n)).map { i in
                let cell = Point(Double(i%n)+0.5,Double(i/n)+0.5)
                return Point(16,60)+cell/Double(n)*area
            }
        }
        icons = grid(10)
        tiles = grid(3)
    }

    package mutating func paint(_ sample: (Double,Point)?, now: Double) {
        dwell.paint(sample,now:now)
    }

    package func ready(at now: Double) -> Bool {
        guard let start = dwell.shown, now-start >= 0.6 else { return false }
        return dwell.point(at:now) != nil
    }

    package static func nearest(_ p: Point, in points: [Point]) -> [Int] {
        let distances = points.map { distance_squared($0,p) }
        return points.indices.sorted { distances[$0] < distances[$1] }
    }

    package mutating func confirm(now: Double, skip: Bool = false) {
        guard let target, let shown = dwell.shown, now-shown >= 0.6 else { return }
        let gaze = dwell.point(at:now)
        dwell = Dwell()
        if let gaze, !skip {
            if !refining {
                if IconTrial.hit(gaze,target:icons[target],size:size) { direct += 1 }
                ranking = Self.nearest(gaze,in:icons)
                if !candidates.contains(target) { excluded += 1 }
                return
            }
            // Use rectangular tile boundaries, not the original target.
            let index = Self.nearest(gaze,in:tiles)[0]
            if gaze.min() >= 0, (size-gaze).min() > 0,
               candidates.indices.contains(index), candidates[index] == target {
                if page == 0 { firstPageHits += 1 }
                assisted += 1
            }
        } else if gaze == nil { missing += 1 }
        attempts += 1
        ranking.removeAll()
        page = 0
    }
}
