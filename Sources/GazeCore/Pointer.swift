import Foundation
import simd

// Coordinates are global Quartz points. Targets never change the underlying UI.
package struct PointerTarget: Equatable {
    package let rect: CGRect
    package let priority: Double
    package init(_ rect: CGRect, priority: Double = 0) {
        self.rect = rect
        self.priority = priority
    }
    var center: Point { Point(rect.midX,rect.midY) }
    func gap(_ p: Point) -> Double {
        length(Point(max(0,abs(p.x-rect.midX)-rect.width/2),
                     max(0,abs(p.y-rect.midY)-rect.height/2)))
    }
    func landing(_ p: Point) -> Point {
        // Leave text insertion points and wide controls close to the gaze.
        Point(rect.width <= 100 ? rect.midX : min(rect.maxX-12,max(rect.minX+12,p.x)),
              rect.height <= 64 ? rect.midY : min(rect.maxY-12,max(rect.minY+12,p.y)))
    }
}

package struct PointerPilot {
    private var samples = [(Double,Point)]()
    private var last: Point?
    private var lock: PointerTarget?
    private var candidate: PointerTarget?
    private var since = 0.0
    private var expected: Point?
    private var deferUntil = 0.0
    private var lastExposure = -Double.infinity
    package var snapped: Bool { lock != nil }
    package var tracking: Bool { samples.count >= 3 }
    package init() {}

    private mutating func clear() {
        samples.removeAll()
        last = nil
        candidate = nil
        lock = nil
    }

    package mutating func yieldToHand(until: Double) {
        deferUntil = until
        clear()
    }

    // Only the most recent *fresh* frame may move the pointer. Parked markers
    // and repeated draws cannot contribute to a fixation.
    package mutating func step(_ gaze: (Double,Point)?, now: Double, cursor: Point,
                               pressed: Bool, screen: CGRect, targets: [PointerTarget]) -> Point? {
        let moved = expected.map { distance(cursor,$0) > 3 } ?? false
        expected = cursor
        if moved || pressed { yieldToHand(until:now+1.25) }
        guard now >= deferUntil, let (t,p) = gaze, t <= now, now-t <= Config.maxAge,
              p.x.isFinite, p.y.isFinite, screen.contains(CGPoint(x:p.x,y:p.y)) else {
            clear()
            return nil
        }
        guard t > lastExposure else { return nil }
        lastExposure = t
        if let latest = samples.last {
            if t-latest.0 > Config.maxAge { clear() }
        }
        samples.append((t,p))
        samples.removeAll { t-$0.0 > 0.19 }
        guard samples.count >= 3 else { return nil }
        let middle = center(samples.suffix(5).map { $0.1 })
        let scatter = median(samples.map { distance($0.1,middle) })
        let stable = scatter <= 40 && distance(p,middle) < 70
        let live = targets.filter {
            $0.rect.width >= 6 && $0.rect.height >= 6 &&
            screen.contains(CGPoint(x:$0.rect.midX,y:$0.rect.midY))
        }
        if let current = lock, !live.contains(current) || current.gap(middle) > 62 {
            lock = nil
        }
        if !stable { candidate = nil }
        if stable {
            // A stable look grows the invisible hit area. A tie between two
            // neighbours stays free, so a toolbar doesn't pull to one side.
            let margin = 44 - min(26,0.65*scatter)
            var ranked = [(PointerTarget,Double)]()
            for item in live {
                let gap = item.gap(middle)
                guard gap <= margin else { continue }
                let score = gap + min(12,distance(middle,item.center)*0.16) - item.priority - (item == lock ? 8 : 0)
                ranked.append((item,score))
            }
            ranked.sort { $0.1 < $1.1 }
            let winner = ranked.first.flatMap { best -> PointerTarget? in
                guard ranked.count < 2 || ranked[1].1-best.1 >= 6 else { return nil }
                return best.0
            }
            let next = winner == lock ? nil : winner
            if next != candidate { candidate = next; since = t }
            if let next, t-since >= 0.12 { lock = next; candidate = nil }
        }
        let target = lock?.landing(middle) ?? middle
        let previous = last ?? cursor
        let d = distance(previous,target)
        let out: Point
        if lock != nil { out = target }
        else if d < 10 { out = previous }
        else { out = previous+(target-previous)*(d > 100 ? 0.80 : 0.40) }
        let result = Point(max(screen.minX,min(screen.maxX-1,out.x)),
                           max(screen.minY,min(screen.maxY-1,out.y)))
        last = result
        guard distance(result,cursor) > 0.8 else { return nil }
        expected = result
        return result
    }
}
