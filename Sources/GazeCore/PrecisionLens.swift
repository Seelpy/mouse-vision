import Foundation
import simd

// The controller accepts a screen size and timestamped gaze samples only.
// It cannot read a target, cursor position or the contents of the canvas.
package struct PrecisionLens {
    private let size: Point
    package private(set) var center: Point
    package private(set) var scale = 1.0
    private var start: Double?
    private var last: Double?
    private var activeTime = 0.0, settled = 0.0
    private var recent = [(Double,Point)]()

    package init(size: Point) {
        self.size = size
        center = size/2
    }

    // Keep a linear central area, then smoothly compress the periphery.
    // Even when the current estimate overshoots, the user can see the
    // direction of the original point and steer back without a reset.
    package func screen(_ world: Point) -> Point {
        let v = (world-center)/size
        func project(_ x: Double) -> Double {
            let d = abs(x)*scale
            let curved = d <= 0.25 ? d : 0.25+0.24*(1-exp(-(d-0.25)/0.24))
            let blend = min(1,scale-1)
            let linear = min(0.495,max(-0.495,x))
            return linear*(1-blend) + (x < 0 ? -curved : curved)*blend
        }
        return size/2 + Point(project(v.x),project(v.y))*size
    }

    package mutating func update(_ sample: (Double,Point)?, now: Double) {
        guard let start else { self.start = now; return }
        guard let (stamp,p) = sample, stamp >= start+0.35, stamp <= now,
              now-stamp <= Config.maxAge, p.x.isFinite, p.y.isFinite else {
            recent.removeAll()
            settled = 0
            last = nil
            return
        }
        if let last, stamp <= last { return }
        let dt = stamp-(last ?? stamp)
        last = stamp
        if dt > Config.maxAge { recent.removeAll(); settled = 0 }
        recent.removeAll { stamp-$0.0 > 0.16 }
        recent.append((stamp,p))
        guard recent.count >= 3, dt > 0, dt <= Config.maxAge else { return }
        let points = recent.map { $0.1 }
        let gaze = Point(median(points.map { $0.x }),median(points.map { $0.y }))
        let v = (gaze-size/2)/size
        let step = Point(max(-0.38,min(0.38,v.x)),max(-0.38,min(0.38,v.y)))
        let desired = center+step*size/scale*(1-exp(-1.6*dt))
        center = Point(min(size.x-0.01,max(0,desired.x)),min(size.y-0.01,max(0,desired.y)))
        if abs(v).max() < 0.35 { activeTime += dt }
        scale = activeTime >= 4.2 ? 40 : exp(log(40)*activeTime/4.2)
        settled = scale >= 40 && abs(v).max() < 0.18 ? settled+dt : 0
    }

    package func selection(now: Double) -> (Double,Point)? {
        guard let last, recent.count >= 3, now >= last, now-last <= Config.maxAge, settled >= 0.4 else { return nil }
        return (last,center)
    }
}

package struct LensTrial {
    private var trial: IconTrial
    private let size: Point
    package private(set) var lens: PrecisionLens
    package private(set) var resets = 0
    package var target: Point? { trial.target }
    package var attempts: Int { trial.attempts }
    package var hits: Int { trial.hits }
    package var missing: Int { trial.missing }

    package init(size: Point) {
        self.size = size
        trial = IconTrial(size:size)
        lens = PrecisionLens(size:size)
    }

    package mutating func paint(_ sample: (Double,Point)?, now: Double) {
        trial.paint(at:now)
        lens.update(sample,now:now)
    }

    package mutating func resetZoom() {
        guard target != nil else { return }
        lens = PrecisionLens(size:size)
        resets += 1
    }

    package mutating func confirm(now: Double, skip: Bool = false) {
        let selection = lens.selection(now:now)
        guard skip || selection != nil else { return }
        let previous = attempts
        trial.confirm(skip ? nil : selection,now:now)
        if previous != attempts { lens = PrecisionLens(size:size) }
    }
}

// Optional CLI-only stress test. The virtual viewer pursues the dot with
// a delay plus a contiguous sequence of measured signed errors. The model
// does not predict actual user behaviour. The offsets are correlated, and
// rows are reused across trials. Never include these in MouseMetrics.
extension PrecisionLens {
    static func stressTest(size: Point, noise: [Point?]) {
        guard noise.count >= 150 else { return }
        for (delay, multiplier) in [(2,1.0),(3,1.0),(5,1.0),(5,2.0)] {
            var seconds = [Double]()
            var hits = 0, lost = 0, unavailable = 0
            for i in 0..<100 {
                let target = Point(Double(i%10)+0.5,Double(i/10)+0.5)*size/10
                let startIndex = (i*37)%100*(noise.count-150)/99
                var lens = PrecisionLens(size:size), history = [Point]()
                lens.update(nil,now:0)
                var confirmed: Point?
                for frame in 0..<150 {
                    let t = Double(frame+1)/15
                    let p = lens.screen(target)
                    guard p.min() >= 0, (size-p).min() > 0 else { break }
                    history.append(p)
                    let intended = history[max(0,frame-delay)]
                    let gaze = noise[startIndex+frame].map { (t,intended+$0*multiplier) }
                    lens.update(gaze,now:t)
                    if let selection = lens.selection(now:t) {
                        seconds.append(t)
                        confirmed = selection.1
                        break
                    }
                }
                if let confirmed {
                    if IconTrial.hit(confirmed,target:target,size:size) { hits += 1 }
                } else if history.count < 150 { lost += 1 }
                else { unavailable += 1 }
            }
            let time = seconds.isEmpty ? "—" : String(format:"%.2f с",median(seconds))
            print("СИМУЛЯЦИЯ лупы до 10 с · задержка",Int(round(Double(delay)*1000/15)),
                  "мс · ошибка ×",multiplier,"· медиана времени до подтверждения",time,"· попадания",
                  hits,"из 100 · цель ушла из поля зрения",lost,"· нет подтверждения",unavailable)
        }
    }
}
