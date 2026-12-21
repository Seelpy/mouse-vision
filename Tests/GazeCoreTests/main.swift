import Foundation
import CoreGraphics
import simd
import GazeCore

private var tests = 0
func check(_ value: Bool, _ label: String) {
    guard value else { print("FAIL  \(label)"); exit(1) }
    tests += 1
    print("PASS  \(label)")
}

let size = Point(1440,900), d = length(size)
let training = Config.grid(test:false), validation = Config.grid(test:true)
check(Set(training).count == 16 && Set(validation).count == 9 &&
      Set(training + Config.fixations).isDisjoint(with: validation), "independent targets")
let px = pixel(CGPoint(x:0.25,y:0.75), box:CGRect(x:0.2,y:0.1,width:0.4,height:0.4), frame:Point(1000,800))
check(distance(px,Point(300,480)) < 1e-8, "bottom-left to top-left")
check((size*2*Point(0.5,0.5))/2 == size/2,"Retina logical units")

func fixture(_ target: Point, _ row: [Double]) -> Fixation {
    Fixation(target,samples:(0..<14).map { (Double($0)*0.05,row) })!
}
let constant = training.map { fixture($0,[3,3]) }
check(Ridge(constant,mode:.geometry,lambda:0.01) == nil && Ridge([],mode:.image,lambda:1) == nil,"reject singular features")
let linear = training.map { fixture($0,[$0.x,$0.y]) }
let fit = Ridge(linear,mode:.geometry,lambda:0.0001)!
check(validation.allSatisfy { t in
    length((fit.predict([t.x,t.y])!-t)*size) < 0.01*d
}, "linear ridge regression")
let pixels = training.map { p in fixture(p,(0..<120).map { $0%2 == 0 ? p.x : p.y }) }
let selected = Model.select([.image:pixels],size:size)
check(selected?.mode == .image && selected!.radius(.zero) == 12, "image-only selection and radius floor")
check(Model.select([.geometry:Array(linear.dropLast())],size:size) == nil, "incomplete training")
let offset = Point(35,-20)
let groups = Config.fixations.map { p in (0..<14).map { (Double($0)*0.05,p*size+offset) } }
check(correction(groups,size:size) == -offset && correction(groups,size:size) == -offset,"repeatable correction")
var misaligned = groups
misaligned[0] = misaligned[0].map { ($0.0,$0.1-2*offset) }
check(correction(misaligned,size:size) == .zero, "reject worsening edges")
misaligned[0] = []
check(correction(misaligned,size:size) == nil, "missing center")
var tracker = Tracker()
let a = size*Point(0.2,0.5), b = size*Point(0.8,0.5)
for i in 0..<12 {
    let v = tracker.update(i == 6 ? b : a,time:Double(i)/30,diagonal:d)
    if i == 7 { check(v == a, "single outlier") }
}
var last = a
for i in 12...19 { last = tracker.update(b,time:Double(i)/30,diagonal:d)! }
check(distance(last,b) < 0.1*distance(a,b), "step reaches 90 percent within 250 ms")
check(tracker.update(a,time:0.3,diagonal:d) == nil, "drop old frames")
check(tracker.update(a,time:1.5,diagonal:d) == nil, "reset after a gap")
var sampler = Sampler()
sampler.tick(start:0,now:1.2,prediction:(0.25,b))
check(sampler.points.isEmpty,"no retroactive samples")
var report = Report(size:size,radius:12)
for t in validation { report.record(target:t,points:Array(repeating:t*size,count:14)) }
check(report.passed && report.available == 126, "perfect independent validation")
var incomplete = Report(size:size,radius:12)
incomplete.record(target: Point(0.16,0.16),points:Array(repeating: Point(-2,100),count:14))
check(incomplete.hits == 0 && !incomplete.passed,"outside predictions are misses")

func observation(_ t: Point, opening: Double = 6, shift: Double = 0, pupils: Bool = true) -> Observation {
    func eye(_ x: Double) -> Eye {
        let c = Point(x+shift,120)
        let bounds = [Point(-20,0),Point(0,-opening),Point(20,0),Point(0,opening)].map { c+$0 }
        let pupil = c+(t-Point(0.5,0.5))*Point(8,5)
        return try! Eye(contour:bounds,pupils:pupils ? [pupil] : []) { p in
            p.x > c.x ? 180 : 40
        }
    }
    return Observation(eye(80),eye(200),yaw:0,pitch:0,roll:0)
}

let normal = observation(Point(0.5,0.5))
var pose = Posture(Array(repeating:normal,count:24))!
check(pose.check(observation(.zero,opening:1)) == .blink,"blink")
for _ in 0..<2 { _ = pose.check(normal) }
check(!pose.stable,"recovery waits")
_ = pose.check(normal)
check(pose.stable,"three good frames")
check(pose.check(observation(.zero,shift:55)) == .pose,"head displacement")
check(observation(.zero,pupils:false).features[.geometry] == nil,"pupil unavailable")
let session = Session(size:size)
session.fitRequest = { sets in session.trained(Model.select(sets,size:size)) }
session.loading()
var now = 0.0
func feed(_ frame: Result<Observation, Issue>) {
    now += 1/30
    session.show(at:now)
    session.receive(frame,time:now,now:now+0.01)
    session.tick(now+0.01)
}
var cache: [Point:Observation] = [:]
for _ in 0..<1800 {
    if session.phase == .result || session.phase == .failure { break }
    let p = session.target ?? Point(0.5,0.5)
    if cache[p] == nil { cache[p] = observation(p) }
    feed(.success(cache[p]!))
}
check(session.phase == .result && session.report?.passed == true, "full simulated calibration and validation: \(session.phase) \(session.message)")
session.canvas()
for _ in 0..<5 { feed(.success(normal)) }
check(session.prediction != nil,"canvas tracking")
feed(.failure(.multiple))
check(session.prediction == nil,"hide for second face")
for _ in 0..<5 { feed(.success(normal)) }
session.tick(now+0.16)
check(session.prediction == nil,"watchdog hides stale marker")
let stamp = session.frameTime
session.receive(.success(normal),time:now-1,now:now)
check(session.frameTime == stamp,"ignore delayed callback")
session.pause()
session.loading()
for _ in 0..<55 { feed(.success(normal)) }
check(session.phase == .correct,"resume enters correction")
print("\(tests) checks passed")
