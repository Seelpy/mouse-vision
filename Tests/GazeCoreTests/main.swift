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

let full = Point(1920,1080)
for rect in [CGRect(x:0.31,y:0.15,width:0.24,height:0.44),
             CGRect(x:0,y:0.8,width:0.21,height:0.2),
             CGRect(x:0.7,y:0,width:0.30,height:0.43)] {
    let crop = FaceCrop(face:rect,frame:full)!
    let eye = CGPoint(x:0.24,y:0.63)
    let original = pixel(eye,box:rect,frame:full)
    let recovered = pixel(eye,box:crop.global(crop.localFace),frame:full)
    check(distance(original,recovered) < 1e-8 && crop.rect.width < full.x &&
          CGRect(x:0,y:0,width:full.x,height:full.y).contains(crop.rect),
          "face crop preserves landmark with clipped padding")
}
check(FaceCrop(face:.zero,frame:full) == nil,"reject empty face crop")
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

func observation(_ t: Point, opening: Double = 6, shift: Double = 0, pupils: Bool = true, shut: Bool = false, wink: Bool = false, weak: Bool = false) -> Observation {
    func eye(_ x: Double) -> Eye {
        let c = Point(x+shift,120)
        let bounds = [Point(-20,0),Point(0,-opening),Point(20,0),Point(0,opening)].map { c+$0 }
        let pupil = c+(t-Point(0.5,0.5))*Point(8,5)
        return try! Eye(contour:bounds,pupils:pupils ? [pupil] : []) { p in
            if weak {
                let h = p.x > c.x ? 1.0 : -1.0, v = p.y > c.y ? 1.0 : -1.0
                return 128 + 60*(0.35*h + 0.75*v + 0.56*h*v)
            }
            if shut || (wink && x == 80) { return p.y > c.y ? 190 : 35 }
            return p.x > c.x ? 180 : 40
        }
    }
    return Observation(eye(80),eye(200),yaw:0,pitch:0,roll:0)
}

func syntheticJitter() -> Double {
    var tracker = Tracker()
    var samples = [Point]()
    let screen = Point(2048,1254), target = screen/2
    for i in 0..<330 {
        let t = Double(i)
        let noise = Point(58*sin(t*0.71) + 32*sin(t*1.55), 44*cos(t*0.95)+22*cos(t*0.38))
        if let p = tracker.update(target+noise,time:t/30,diagonal:length(screen)), i >= 30 {
            samples.append(p)
        }
    }
    let focus = center(samples)
    return quantile(samples.map { distance($0,focus) },0.9)
}
let noiseScore = syntheticJitter()
print("Stationary trace P90: \(noiseScore) pt")
check(noiseScore < 18,"fixed-input jitter near 12.5 pt (0.2 baseline 36.98)")
var still = Tracker()
for i in 0..<12 {
    let v = still.update(i == 7 || i == 8 ? b : a,time:Double(i)/30,diagonal:d)
    if i == 8 { check(v == a,"two-frame blink spike rejected") }
}
var gentle = Tracker()
for i in 0..<43 {
    let p = gentle.update(i < 12 ? a : a+Point(30,0),time:Double(i)/30,diagonal:d)
    if i == 42 { check(distance(p!,a+Point(30,0)) < 5,"small sustained shifts still move marker") }
}
let alternate = training.map { fixture($0,[$0.x,$0.y] + Array(repeating:0.0,count:120)) }
check(Ridge(alternate,mode:.combined,lambda:0.01) == nil,"reject flat image block")
let mixed = training.map { t in
    fixture(t,[t.x,0.0] + (0..<120).map { $0%2 == 0 ? t.y : 0 })
}
let joint = Model.select([.combined:mixed,.linear:training.map { fixture($0,[$0.x,0]) }],size:size)
check(joint?.mode == .combined && joint!.radius(.zero) <= 13,"combined model recovers complementary axes")

let normal = observation(Point(0.5,0.5))
var pose = Posture(Array(repeating:normal,count:24))!
check(pose.check(observation(.zero,opening:1)) == .blink,"blink")
for _ in 0..<2 { _ = pose.check(normal) }
check(!pose.stable,"recovery waits")
_ = pose.check(normal)
check(pose.stable,"pose readiness takes three usable frames")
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
for _ in 0..<180 { feed(.success(normal)) }
check(session.phase == .prepare && session.ready, "neutral does not auto-advance")
session.confirm(at:now+0.01)
check(session.phase == .eyelids, "collect personal eyelid sample")
let closed = observation(Point(0.95,0.1),shut:true)
for _ in 0..<30 { feed(.success(closed)) }
session.confirm(at:now+0.01)
check(session.personalizedBlink,"learn closed image even with false open contours")
let first = session.target!
check(session.phase == .train && session.targets.prefix(4).allSatisfy {
    abs($0.x-0.5) > 0.4 && abs($0.y-0.5) > 0.4
}, "bootstrap uses four corners")
for _ in 0..<210 { feed(.success(normal)) }
check(session.index == 0 && session.ready, "steady off-target gaze never auto-advances")
check(distance(session.prediction!.1,size/2) < 1 && distance(session.prediction!.1,first*size) > 0.2*d,
      "live preview independent from current target")
let beforeGap = session.marker(at:now+0.01)
feed(.success(closed))
session.confirm(at:now+0.01)
check(!session.canConfirm && session.index == 0 && session.progress == 1 &&
      session.marker(at:now+0.01) == beforeGap && session.prediction == nil,
      "brief interruption retains calibration progress without admitting samples")
feed(.success(normal))
check(session.ready && session.canConfirm,"short interruption resumes immediately")
feed(.failure(.absent))
session.confirm(at:now+0.01)
check(session.index == 0 && !session.ready && session.prediction == nil && session.progress == 0,"signal loss clears pending confirmation")
for _ in 0..<400 { feed(.failure(.absent)) }
check(session.phase == .train && session.index == 0,"timeout no longer aborts calibration")
for _ in 0..<45 { feed(.success(observation(first))) }
check(session.ready && session.index == 0,"early confirmation is not queued")
session.confirm(at:now+0.2)
check(session.index == 0, "cannot confirm stale data")
feed(.success(observation(first)))
session.confirm(at:now+0.01)
session.confirm(at:now+0.01)
check(session.index == 1 && !session.ready,"double confirmation ignored")
let second = session.target
session.pause()
session.loading()
feed(.success(normal))
check(session.phase == .train && session.index == 1 && session.target == second,"resume same target and keep confirmations")
let movingA = observation(Point(0.06,0.06)), movingB = observation(Point(0.94,0.94))
for i in 0..<42 { feed(.success(i%2 == 0 ? movingA : movingB)) }
check(!session.ready && session.canConfirm && !session.issue.isEmpty,
      "unstable signal warns but allows a deliberate Enter when data is sufficient")
var previewSeen = false, correctionSeen = false, validationSeen = false
var cache: [Point:Observation] = [:]
for _ in 0..<1800 {
    if session.phase == .result || session.phase == .failure { break }
    let p = session.target ?? Point(0.5,0.5)
    if cache[p] == nil { cache[p] = observation(p) }
    feed(.success(cache[p]!))
    if session.ready {
        if session.phase == .train && session.index >= 4 && session.prediction != nil &&
            session.estimate == "Предварительная модель" { previewSeen = true }
        if session.phase == .correct && session.prediction != nil { correctionSeen = true }
        if session.phase == .validate && session.prediction != nil { validationSeen = true }
        session.confirm(at:now+0.01)
    }
}
check(session.phase == .result && session.report?.passed == true, "full simulated calibration and validation: \(session.phase) \(session.message)")
check(previewSeen && correctionSeen && validationSeen, "live marker across all target phases")
session.canvas()
for _ in 0..<5 { feed(.success(normal)) }
check(session.prediction != nil,"canvas tracking")
let frozen = session.marker(at:now+0.01)!
let baselineCount = session.blinkCount
var flickers = 0
for i in 0..<120 {
    feed(.success(i%2 == 0 ? closed : normal))
    if session.marker(at:now+0.01) != frozen || !session.issue.isEmpty { flickers += 1 }
}
check(flickers == 0 && session.blinkCount == baselineCount, "120 alternating frames without flicker or false events")
for _ in 0..<3 { feed(.success(closed)) }
check(session.prediction == nil && session.marker(at:now+0.01) == frozen && session.holding,
      "three uncertain frames hold one position")
feed(.success(normal))
check(session.prediction != nil && session.marker(at:now+0.01) == frozen && !session.holding,
      "resume without filter restart")
feed(.failure(.eyes))
check(session.marker(at:now+0.01) == frozen && session.prediction == nil, "isolated landmark failure parked")
feed(.success(normal))
for _ in 0..<30 { feed(.success(observation(Point(0.5,0.5),opening:3.74))) }
check(session.prediction != nil && session.blinkCount == baselineCount,"sustained partially open gaze remains visible")
for _ in 0..<6 { feed(.success(normal)) }
session.toggleTemplate()
check(!session.personalizedBlink && session.phase == .canvas,"disable template without losing session")
for _ in 0..<12 { feed(.success(closed)) }
check(session.blinkCount == baselineCount && session.prediction != nil,"geometry fallback ignores template")
session.toggleTemplate()
check(session.personalizedBlink,"template restored without retraining")
for _ in 0..<10 { feed(.success(normal)) }
let initialCount = session.blinkCount
var leaked = 0
for _ in 0..<60 {
    feed(.success(closed))
    if session.prediction != nil { leaked += 1 }
}
check(leaked == 0,"no leaking predictions on any closed frame")
check(session.marker(at:now) == nil,"marker hidden on sustained closure")
for _ in 0..<4 {
    feed(.success(normal))
    feed(.success(closed))
}
check(session.marker(at:now) == nil && session.blinkCount == initialCount+1,
      "unstable reopening stays hidden and counted once")
check(session.prediction == nil && session.issue == Issue.blink.rawValue && session.blinkCount == initialCount+1,
      "eyes held shut for two seconds never generate new points")
for _ in 0..<4 { feed(.success(normal)) }
check(session.prediction == nil,"no premature marker during reopening")
feed(.success(normal))
check(session.prediction != nil, "reopen without old samples")
feed(.success(observation(.zero,wink:true)))
check(session.prediction == nil, "one closed eye with misleading geometry")
for _ in 0..<6 { feed(.success(normal)) }
feed(.success(observation(.zero,opening:4.7)))
check(session.prediction == nil, "fast closing edge gated before full closure")
for _ in 0..<6 { feed(.success(normal)) }
feed(.failure(.multiple))
check(session.prediction == nil && session.marker(at:now) == nil,"hide for second face")
for _ in 0..<5 { feed(.success(normal)) }
session.tick(now+0.16)
check(session.prediction == nil,"watchdog hides stale marker")
let stamp = session.frameTime
session.receive(.success(normal),time:now-1,now:now)
check(session.frameTime == stamp,"ignore delayed callback")
session.pause()
session.loading()
for _ in 0..<55 { feed(.success(normal)) }
session.confirm(at:now+0.01)
check(session.phase == .correct,"resume enters correction")
session.skipCorrection()
check(session.phase == .canvas || session.phase == .validate, "skip noisy correction")
for skip in [true,false] {
    let candidate = Session(size:size)
    candidate.prepare()
    candidate.show(at:0)
    for i in 1...58 {
        let t = Double(i)/30
        candidate.receive(.success(normal),time:t,now:t)
    }
    candidate.confirm(at:2)
    candidate.show(at:2)
    if skip { candidate.beginTraining() }
    else {
        for i in 1...20 {
            let t = 2+Double(i)/30
            candidate.receive(.success(normal),time:t,now:t)
        }
        candidate.confirm(at:2.7)
    }
    check(!candidate.personalizedBlink && candidate.phase == .train,
          skip ? "skip optional blink setup" : "reject indistinguishable closed template")
}
// End-to-end regression: a user can label a fixation even when the preview
// is outside. No off-screen estimate is reinterpreted as a successful hit.
let edgeSession = Session(size:size)
var edgeClock = 0.0
func showEdge(_ frame: Observation, count: Int) {
    for _ in 0..<count {
        edgeClock += 1/30
        edgeSession.show(at:edgeClock)
        edgeSession.receive(.success(frame),time:edgeClock,now:edgeClock)
        edgeSession.tick(edgeClock)
    }
}
edgeSession.prepare()
showEdge(normal,count:55)
edgeSession.confirm(at:edgeClock)
edgeSession.beginTraining()
let beyond = observation(Point(1.18,0.5))
showEdge(beyond,count:5)
edgeSession.confirm(at:edgeClock)
check(!edgeSession.feedback.isEmpty && edgeSession.index == 0,"early Enter explains wait")
showEdge(beyond,count:51)
check(edgeSession.prediction!.1.x < 0 && edgeSession.canConfirm,"out-of-bounds preview is confirmable")
edgeSession.confirm(at:edgeClock)
check(edgeSession.index == 1 && edgeSession.phase == .train,"Enter advances with preview outside")
for i in 0..<55 { showEdge(i%2 == 0 ? movingA : movingB,count:1) }
edgeSession.confirm(at:edgeClock)
check(edgeSession.index == 2,"noisy confirmation advances with usable samples")
showEdge(normal,count:55)
showEdge(closed,count:1)
edgeSession.receive(.failure(.absent),time:edgeClock+0.01,now:edgeClock+0.01)
edgeSession.confirm(at:edgeClock+0.01)
check(edgeSession.index == 2 && !edgeSession.canConfirm,"cannot submit absent face")
session.correct()
let priorDelta = session.delta
for _ in 0..<55 { feed(.success(beyond)) }
check(session.prediction!.1.x > size.x && session.canConfirm,"off-screen center correction accepts Enter")
session.confirm(at:now+0.01)
check(session.phase == .canvas && session.delta == priorDelta && !session.correctionNotice.isEmpty,
      "reject excessive correction without trapping user")
session.validate()
for _ in 0..<50 { feed(.success(beyond)) }
session.confirm(at:now+0.01)
for _ in 0..<23 { feed(.success(beyond)) }
check(session.index == 1 && session.report?.hits == 0 && session.report?.errors.count == 1,
      "out-of-bounds validation advances as a miss")
for fps in [15,30,60] {
    let trial = Session(size:size)
    trial.prepare()
    trial.show(at:0)
    var t = 0.0
    for _ in 0..<(fps*2) {
        t += 1.0/Double(fps)
        trial.receive(.success(normal),time:t,now:t)
    }
    let old = trial.marker(at:t)!
    let start = t + 1.0/Double(fps)
    let narrow = observation(.zero,opening:1)
    var correct = true
    for _ in 0..<fps {
        t += 1.0/Double(fps)
        trial.receive(.success(narrow),time:t,now:t)
        if t-start < Config.hold && trial.marker(at:t) != old { correct = false }
        if t-start >= Config.hold && trial.marker(at:t) != nil { correct = false }
    }
    check(correct && trial.blinkCount == 1,"time-based closure at \(fps) FPS")
}
// A downwards fixation must be usable both before and after a blink.
let lookingDown = observation(Point(0.5,0.84),opening:3.6)
let narrowOpen = observation(Point(0.5,0.84),opening:2.9)
let tightlyShut = observation(Point(0.5,0.5),opening:1,shut:true)
for learn in [false,true] {
    let trial = Session(size:size)
    var t = 0.0
    func send(_ value: Result<Observation, Issue>, _ count: Int) {
        for _ in 0..<count {
            t += 1.0/30
            trial.show(at:t)
            trial.receive(value,time:t,now:t)
        }
    }
    trial.prepare()
    send(.success(normal),55)
    trial.confirm(at:t)
    if learn {
        send(.success(tightlyShut),25)
        trial.confirm(at:t)
    } else { trial.beginTraining() }
    send(.success(lookingDown),45)
    check(trial.canConfirm,"downward gaze accepted before blink")
    send(.success(tightlyShut),12)
    check(!trial.canConfirm && trial.issue == Issue.blink.rawValue && trial.marker(at:t) == nil,
          "confirmed closure blocks Enter and hides marker")
    send(.success(lookingDown),45)
    check(trial.canConfirm && trial.issue.isEmpty && trial.blinkCount == 1,
          "same 60% opening accepted after blink, personalized=\(learn)")
    if learn {
        send(.success(observation(.zero,weak:true)),15)
        check(trial.canConfirm && trial.blinkCount == 1,"weak binocular matches alone do not imply closure")
        send(.success(narrowOpen),45)
        check(trial.canConfirm && trial.blinkCount == 1,"personal threshold keeps narrow open gaze")
        send(.success(tightlyShut),15)
        check(trial.blinkCount == 2 && !trial.canConfirm,"personal threshold still rejects shut eyes")
        send(.success(narrowOpen),45)
        check(trial.canConfirm,"narrow open gaze recovers after blink")
    }
    trial.confirm(at:t)
    check(trial.index == 1,"Enter advances after reopening")
    send(.failure(.eyes),8)
    send(.success(tightlyShut),1)
    check(trial.issue != Issue.blink.rawValue,"one suspect frame after lost landmarks is not a blink")
    let prior = trial.blinkCount
    for _ in 0..<12 {
        send(.success(normal),1)
        send(.success(tightlyShut),1)
    }
    check(trial.blinkCount == prior && trial.issue != Issue.blink.rawValue,
          "interleaved open frames interrupt blink confirmation during recovery")
}
var path = CursorPath()
path.move(size*0.25,time:1,down:true,size:size)
path.move(size*0.75,time:1.04,down:false,size:size)
check(path.position(at:0.99) == nil && distance(path.position(at:1.02)!,size/2/size) < 0.0001,
      "cursor aligned at capture, excluding frames before press")
path.move(Point(-1,15),time:1.1,down:false,size:size)
path.move(size/2,time:1.2,down:false,size:size)
check(!path.active && path.position(at:1.2) == nil,"leaving window requires a fresh press")
path.move(size/2,time:1.3,down:true,size:size)
path.end()
check(!path.active && path.stroke == 2,"button release stops capture")

var dragRows = [MouseSample]()
for i in 0..<900 {
    let time = Double(i)/15
    let pos = Point(0.5+0.45*sin(time*1.17),0.5+0.45*sin(time*0.72))
    let value: Result<Observation,Issue> = i%130 == 0 ? .failure(.eyes) : .success(observation(pos))
    dragRows.append(MouseSample(time:time,stroke:1,cursor:pos,value:value))
}
let encoded = try PropertyListEncoder().encode(dragRows)
let replayed = try PropertyListDecoder().decode([MouseSample].self,from:encoded)
let mouseFit = MouseCalibration.fit(replayed,size:size)!
check(mouseFit.metrics.signal > 0.9 && mouseFit.metrics.medianError < 0.12,"mouse recording round trip, fit and held-out tracking")
let altered = replayed.map { r in MouseSample(time:r.time,stroke:1,cursor:r.time >= 48 ? 1-r.cursor : r.cursor,value:r.value) }
let changed = MouseCalibration.fit(altered,size:size)!
check(changed.metrics.regressed(from:mouseFit.metrics),"regression detected on independently changed test labels")
let runA = Session(size:size), runB = Session(size:size)
runA.applyMouse(mouseFit)
runB.applyMouse(changed)
check(runA.phase == .canvas && runA.model!.raw(normal) == runB.model!.raw(normal) &&
      runA.model!.raw(movingA) == runB.model!.raw(movingA),"test labels do not affect fit")
runA.pause()
runA.loading()
runA.receive(.success(normal),time:1,now:1)
check(runA.phase == .canvas,"mouse model resumes without targets")
check(MouseCalibration.fit(Array(replayed.prefix(150)),size:size) == nil,"reject short recording")
let parkedRows = replayed.map { MouseSample(time:$0.time,stroke:1,cursor:Point(0.5,0.5),value:$0.value) }
check(MouseCalibration.fit(parkedRows,size:size) == nil,"no training from stationary pointer")
// Multiple head positions, a posture-dependent pupil bias, and a few
// intentional mislabels. The old fixed-pose gate rejects both extremes.
var sweeping = [MouseSample]()
for (i,r) in replayed.enumerated() {
    let sign = (i/45)%2 == 0 ? 1.0 : -1.0
    let look = r.cursor+Point(0.18*sign,0)
    let o = observation(look,shift:sign*100)
    let label = i%113 == 0 && i < 700 ? 1-r.cursor : r.cursor
    sweeping.append(MouseSample(time:r.time,stroke:1,cursor:label,value:.success(o)))
}
let sweepFit = MouseCalibration.fit(sweeping,size:size)!
check(sweepFit.metrics.signal > 0.94 && sweepFit.metrics.medianError < 0.055,
      "multiple head positions and isolated mislabeled frames")
let restored = Session(size:size)
restored.replaying()
check(!restored.phase.active,"replay requires no camera")
restored.review()
restored.applyMouse(sweepFit)
for sign in [-1.0,1.0] {
    let o = observation(Point(0.5+0.18*sign,0.5),shift:sign*100)
    check(distance(restored.model!.raw(o)!,size/2) < d*0.035,"learned pupil compensation for head translation")
}
restored.receive(.success(observation(.zero,shift:400)),time:1,now:1)
check(restored.issue == Issue.pose.rawValue,"reject unseen extreme pose")
for i in 1...10 { restored.receive(.success(tightlyShut),time:1+Double(i)/15,now:1+Double(i)/15) }
check(restored.prediction == nil && restored.blinkCount == 1,"moving calibration still blocks sustained closure")
var pursuit = Tracker()
for i in 0..<12 {
    let p = pursuit.update(i == 8 ? b : a,time:Double(i)/15,diagonal:d,moving:true)
    if i == 8 { check(p == a,"mouse tracker rejects an isolated jump") }
}
check(IconTrial.hit(size/2+Point(12,-12),target:size/2,size:size) &&
      !IconTrial.hit(size/2+Point(0,12.01),target:size/2,size:size),
      "24 pt target is a square with 12 pt half-width")
check(IconTrial.meetsGoal(hits:389,attempts:409) && !IconTrial.meetsGoal(hits:388,attempts:409),
      "95 percent requires at least 389 hits out of 409")
check(!IconTrial.meetsGoal(hits:0,attempts:0) && !IconTrial.meetsGoal(hits:95,attempts:100,percent:99),
      "empty recording fails and explicit 99 percent remains strict")
for missed in [1,5,6] {
    var trial = IconTrial(size:size)
    trial.confirm((0,size/2),now:0)
    check(trial.attempts == 0,"no confirmation before paint")
    for i in 0..<100 {
        let start = Double(i)
        trial.paint(at:start)
        let target = trial.target!
        trial.confirm((start+0.1,target),now:start+0.1)
        if trial.attempts != i { fatalError("early confirmation") }
        let sample: (Double,Point)? = i == 0 ? nil : (start+0.5,i < missed ? target+Point(13,0) : target)
        trial.confirm(sample,now:start+0.51)
        trial.confirm(sample,now:start+0.52)
    }
    check(trial.hits == 100-missed && trial.missing == 1 && trial.passed == (missed <= 5)
          && trial.attempts == 100 && trial.target == nil,"icon goal includes missing attempts, misses=\(missed)")
}
var staleTrial = IconTrial(size:size)
staleTrial.paint(at:1)
staleTrial.confirm((1.1,staleTrial.target!),now:1.6)
check(staleTrial.missing == 1 && staleTrial.hits == 0,"ignore stale coordinates even at target")
func fixation(_ trial: inout ChoiceTrial, gaze: Point, start: Double) {
    trial.paint(nil,now:start)
    for i in 0...6 {
        let t = start+0.35+0.05*Double(i)
        trial.paint((t,gaze),now:t)
    }
    trial.confirm(now:start+0.66)
}
var choice = ChoiceTrial(size:size)
choice.confirm(now:0)
check(choice.attempts == 0,"no implicit selection before presentation")
for i in 0..<100 {
    let time = Double(i)*2
    let goal = choice.target!
    let p = choice.icons[goal]
    if i == 0 {
        choice.paint(nil,now:time)
        for j in 1...8 { choice.paint((time+0.55,p),now:time+0.55+Double(j)*0.01) }
        choice.confirm(now:time+0.66)
        check(choice.missing == 1 && choice.attempts == 1,"repeated refresh is not a fixation")
        continue
    }
    let off = p.x < size.x/2 ? 20.0 : -20.0
    fixation(&choice,gaze:p+Point(off,0),start:time)
    guard let j = choice.candidates.firstIndex(of:goal) else { fatalError("near icon excluded") }
    choice.confirm(now:time+0.68)
    precondition(choice.refining)
    fixation(&choice,gaze:choice.tiles[j],start:time+1)
}
check(choice.assisted == 99 && choice.direct == 0 && choice.attempts == 100 && choice.target == nil,
      "assisted selection is scored separately from the 24 pt square")
var absent = ChoiceTrial(size:size)
let other = absent.icons[99-absent.target!]
let far = absent.icons[absent.target!].x < size.x/2 ? Point(size.x-1,other.y) : Point(1,other.y)
fixation(&absent,gaze:far,start:0)
check(!absent.candidates.contains(absent.target!) && absent.excluded == 1,"no answer injection")
fixation(&absent,gaze:absent.tiles[0],start:1)
check(absent.assisted == 0 && absent.attempts == 1,"excluded target counts as a miss")
var wrong = ChoiceTrial(size:size)
fixation(&wrong,gaze:wrong.icons[wrong.target!],start:0)
let wrongIndex = wrong.candidates.firstIndex { $0 != wrong.target! }!
fixation(&wrong,gaze:wrong.tiles[wrongIndex],start:1)
check(wrong.direct == 1 && wrong.assisted == 0,"wrong second choice never gets credit")
var skipped = ChoiceTrial(size:size)
skipped.paint(nil,now:0)
skipped.confirm(now:0.7,skip:true)
check(skipped.attempts == 1 && skipped.assisted == 0,"skipping cannot raise the score")

for drift in [true,false] {
    var focus = FocusTrial(size:size)
    let session = Session(size:size)
    for i in 0..<25 {
        let t = Double(i)
        let bias = i < 16 || drift ? Point(80,40) : .zero
        let gaze = focus.target!+bias
        focus.paint(nil,now:t)
        for j in 0...6 {
            let time = t+0.35+Double(j)*0.05
            focus.paint((time,gaze),now:time)
        }
        focus.confirm(in:session,now:t+0.66)
        if i < 24 { precondition(!session.focused) }
    }
    check(focus.target == nil && focus.result?.accepted == drift && session.focused == drift,
          "install only when separate targets improve, consistent bias: \(drift)")
}
var interrupted = FocusTrial(size:size)
interrupted.paint(nil,now:0)
for i in 1...10 {
    let t = 0.3+Double(i)*0.04
    interrupted.paint((t,size/2),now:t)
}
check(interrupted.ready(at:0.71) && !interrupted.ready(at:1),"stale calibration sample expires")
interrupted.paint(nil,now:0.72)
check(!interrupted.ready(at:0.72),"blink clears the fixation")
var paged = ChoiceTrial(size:size)
let corner = paged.icons[paged.target!].x < size.x/2 ? Point(size.x-1,10) : Point(1,10)
fixation(&paged,gaze:corner,start:0)
let allPages = (0..<paged.pages).flatMap { _ -> [Int] in
    defer { paged.nextPage() }
    return paged.candidates
}
check(allPages.sorted() == Array(0..<100) && paged.page == 0,"all targets reachable, no duplicates")
while !paged.candidates.contains(paged.target!) { paged.nextPage() }
paged.confirm(now:1)
check(paged.attempts == 0,"page change requires new observations")
let tile = paged.tiles[paged.candidates.firstIndex(of:paged.target!)!]
fixation(&paged,gaze:tile,start:2)
check(paged.assisted == 1 && paged.firstPageHits == 0 && paged.excluded == 1,
      "later page is not credited to the first nine")
var lastPage = ChoiceTrial(size:size)
fixation(&lastPage,gaze:size/2,start:0)
for _ in 1..<lastPage.pages { lastPage.nextPage() }
fixation(&lastPage,gaze:lastPage.tiles[8],start:1)
check(lastPage.attempts == 1 && lastPage.assisted == 0,"empty tile counts as a miss")
// A nearly vertical eye still has a 40 px width along the facial axis.
for angle in [-95.0,-81.0,0.0,83.0,98.0] {
    let roll = angle * Double.pi/180
    let along = Point(cos(roll),-sin(roll))
    let down = Point(-along.y,along.x)
    let c = Point(80,80)
    let eye = try Eye(contour:[c-20*along,c-6*down,c+20*along,c+6*down],
                      pupils:[c+3*along],roll:roll) { p in
        dot(p-c,along) > 0 ? 190 : 35
    }
    check(abs(eye.opening-0.3) < 0.00001 && distance(eye.pupil!,Point(0.075,0)) < 0.00001,
          "rotated eyelid aperture and pupil coordinates, degrees=\(angle)")
}
var fixationTrial = IconTrial(size:size)
fixationTrial.paint(at:0)
let square = fixationTrial.target!
for i in 0...6 {
    let time = 0.31+Double(i)*0.05
    fixationTrial.observe((time,square),now:time)
}
check(fixationTrial.ready(at:0.62),"separate stationary estimate has enough unique frames")
fixationTrial.confirm((0.65,square+Point(40,0)),now:0.66)
check(fixationTrial.hits == 0 && fixationTrial.fixationHits == 1 &&
      abs(fixationTrial.medianPoints!-40) < 0.001,"never substitute a fixation for a missed direct point")
fixationTrial.paint(at:1)
fixationTrial.confirm((1.36,fixationTrial.target!),now:1.37)
check(fixationTrial.hits == 1 && fixationTrial.fixationMissing == 1,
      "new target cannot reuse the previous fixation")
var motion = Tracker()
for i in 0..<12 {
    let p = motion.update(i == 8 ? b : a,time:Double(i)/15,diagonal:d,moving:true,predictMotion:true)
    if i == 8 { check(p == a,"prediction cannot drift during a rejected spike") }
}
check(motion.update(a,time:5,diagonal:d,moving:true,predictMotion:true) == nil,
      "fresh warm-up after a gap clears velocity")
// Synthetic control test. The virtual viewer lags by 3 frames at 15 Hz.
// The lens controller receives only the noisy view coordinate, never the ID.
func exerciseLens(delay: Int, bias: Point) -> (Int,Int) {
    var successes = 0, visible = 0
    for i in 0..<100 {
        let target = Point(Double(i%10)+0.5,Double(i/10)+0.5)*size/10
        var lens = PrecisionLens(size:size)
        var trail = [Point]()
        lens.update(nil,now:0)
        var lost = false
        for frame in 1...90 {
            let time = Double(frame)/15
            let expected = lens.screen(target)
            if expected.min() < 0 || (size-expected).min() <= 0 { lost = true; break }
            trail.append(expected)
            let noise = Point(sin(Double(i+frame)*1.3)*36,cos(Double(i-frame)*0.7)*24)
            let position = trail[max(0,trail.count-delay-1)]+noise+bias
            lens.update((time,position),now:time)
        }
        if !lost, let estimate = lens.selection(now:6) {
            visible += 1
            if IconTrial.hit(estimate.1,target:target,size:size) { successes += 1 }
        }
    }
    return (successes,visible)
}
let lensRun = exerciseLens(delay:3,bias:Point(80,-45))
print("SIMULATION ONLY   200 ms delay, bounded noise and fixed bias   hits/visible",lensRun)
check(lensRun.0 >= 90,"closed-loop lens converges under bounded input error")
var lensNoSignal = PrecisionLens(size:size)
for i in 0...120 {
    let t = Double(i)/20
    lensNoSignal.update((t,size/2),now:t)
}
check(lensNoSignal.scale == 40 && lensNoSignal.selection(now:6)?.1 == size/2,"centered gaze zooms without drift")
lensNoSignal.update(nil,now:6.01)
check(lensNoSignal.selection(now:6.02) == nil,"loss of signal blocks lens confirmation")
var lensTest = LensTrial(size:size)
lensTest.paint(nil,now:1)
lensTest.confirm(now:1.55)
check(lensTest.attempts == 0,"no implicit success before zoom completion")
lensTest.resetZoom()
lensTest.confirm(now:1.65,skip:true)
check(lensTest.attempts == 1 && lensTest.missing == 1 && lensTest.resets == 1,
      "explicit skip counts as a miss, reset stays on the same target")
if CommandLine.arguments.contains("--network") {
    // Force the large-recording path, including training on the first 60%.
    let rows = (0..<1800).map { i -> MouseSample in
        let r = replayed[i%replayed.count]
        return MouseSample(time:Double(i)/15,stroke:1,cursor:r.cursor,value:r.value)
    }
    let differentTest = rows.enumerated().map { i,r in
        MouseSample(time:r.time,stroke:1,cursor:i >= 1440 ? 1-r.cursor : r.cursor,value:r.value)
    }
    let first = MouseCalibration.fit(rows,size:size)!
    let second = MouseCalibration.fit(differentTest,size:size)!
    let a = Session(size:size), b = Session(size:size)
    a.applyMouse(first)
    b.applyMouse(second)
    check(first.label == second.label && a.model!.raw(movingA) == b.model!.raw(movingA)
          && second.metrics.medianError > first.metrics.medianError,
          "changing evaluation labels does not change model selection or weights")
}
// H follows the same Session and tracker as the live canvas.
func headTests() {
    let optics = HeadOptics(frame:[320,240],camera:[720,-32],intrinsics:nil,pointsPerMM:5)
    let known = HeadOptics(frame:[320,240],camera:[720,-32],
        intrinsics:simd_float3x3(columns:([300,0,0],[0,310,0],[160,120,1])),pointsPerMM:5)
    check(optics.estimatedFocal && !known.estimatedFocal,"camera intrinsics or documented fallback")
    let irisContour = [Point(-20,0),Point(0,-12),Point(20,0),Point(0,12)]
    let seed = Point(0.7,0)
    let roundEye = try! Eye(contour:irisContour,pupils:[seed],refineIris:true) { length($0) < 6 ? 40 : 180 }
    let flatEye = try! Eye(contour:irisContour,pupils:[seed],refineIris:true) { $0.x > 0 ? 180 : 40 }
    check(roundEye.iris.map { length($0) < 0.015 } == true && flatEye.iris == nil,
          "iris refinement needs a circular boundary on both sides")
    func frame(_ pos: Point, _ m: Int, _ sign: Double) -> Observation {
        let scale = m == 4 ? 1 + sign*0.08 : 1
        let dx = m == 5 ? sign*14 : 0, dy = m == 6 ? sign*11 : 0
        func eye(_ x: Double) -> Eye {
            let c = Point(140+scale*x+dx,120+dy)
            let contour = [Point(-20,0),Point(0,-6),Point(20,0),Point(0,6)].map { c+$0 }
            return try! Eye(contour:contour,pupils:[c+(pos-0.5)*Point(8,5)]) { $0.x > c.x ? 180 : 40 }
        }
        let rad = sign*5*Double.pi/180
        return Observation(eye(-60),eye(60),yaw:m == 1 ? rad : 0,
                           pitch:m == 2 ? rad : 0,roll:m == 3 ? rad : 0)
    }
    let session = Session(size:size)
    session.applyMouse(mouseFit)
    session.collectingHead = true
    var trial = HeadTrial(size:size,optics:optics)
    var t = 0.0
    func hold(_ f: Observation, count: Int = 33) {
        trial.paint(session,now:t)
        for _ in 0..<count {
            t += 1/30
            session.receive(.success(f),time:t,now:t)
            trial.paint(session,now:t)
        }
    }
    hold(normal)
    check(trial.ready && trial.motion == 0,"H no automatic neutral confirmation")
    trial.confirm(in:session,now:t+0.20)
    check(trial.motion == 0,"H stale Enter never commits")
    hold(normal)
    trial.confirm(in:session,now:t)
    hold(normal)
    trial.confirm(in:session,now:t)
    check(trial.motion == 1 && !trial.ready,"H still head cannot confirm a turn")
    hold(frame([0.5,0.5],1,1))
    check(trial.ready,"H detected yaw")
    t += 1/30
    session.receive(.failure(.blink),time:t,now:t)
    trial.confirm(in:session,now:t)
    check(trial.motion == 1 && !trial.ready,"H parked marker cannot earn progress")
    for _ in 1...6 { trial.skip(in:session) }
    for _ in 1..<9 {
        hold(normal)
        trial.confirm(in:session,now:t)
        for _ in 1...6 { trial.skip(in:session) }
    }
    check(!trial.failure.isEmpty && !session.headEnabled,"H skips cannot fabricate coverage")

    func run(_ invert: Bool) -> HeadResult {
        trial = HeadTrial(size:size,optics:optics)
        for i in 0..<84 {
            guard let target = trial.target else { fatalError("unexpected end at \(i) \(trial.failure)") }
            let m = trial.motion
            if i == 64 {
                trial.skip(in:session)
                check(trial.index == 9 && trial.motion == 1,"H validation cannot be skipped")
            }
            let sign = trial.index%2 == 0 ? 1.0 : -1.0
            let bias = Point(52 + (m == 1 ? sign*32 : 0),-35 + (m == 2 ? sign*26 : 0))
            let point = (target + (invert && trial.checking ? -bias : bias))/size
            hold(frame(point,m,sign))
            precondition(trial.ready,"step \(i) not ready \(trial.hint) \(session.issue)")
            trial.confirm(in:session,now:t)
        }
        return trial.result!
    }
    let bad = run(true)
    check(!bad.accepted && !session.headEnabled,"H reject reversed residuals on hidden targets")
    let good = run(false)
    print("SYNTHETIC H",good.before,good.after,good.before90,good.after90)
    check(good.count == 21 && good.byMotion.count == 7 && good.accepted && session.headEnabled,
          "H learns a pose-dependent synthetic bias, 9 train and 3 unseen targets")
    let failed = run(true)
    check(!failed.accepted && session.headEnabled,"H failed recalibration keeps existing profile")
    session.disableHead()
    check(!session.headEnabled,"H can be disabled")
}
headTests()

func pointerTests() {
    let area = CGRect(x:0,y:0,width:1280,height:800)
    let target = PointerTarget(CGRect(x:100,y:100,width:24,height:24))
    let next = PointerTarget(CGRect(x:138,y:100,width:24,height:24))
    var pilot = PointerPilot()
    var mouse = Point(600,400)
    var t = 0.0
    @discardableResult func sample(_ p: Point?, _ items: [PointerTarget], n: Int = 1, pressed: Bool = false) -> Int {
        var count = 0
        for _ in 0..<n {
            t += 0.04
            if let q = pilot.step(p.map { (t,$0) },now:t,cursor:mouse,pressed:pressed,screen:area,targets:items) {
                mouse = q
                count += 1
            }
        }
        return count
    }
    let near = Point(82,115)
    check(sample(near,[target],n:2)==0,"pointer starts only after fresh observations")
    _ = pilot.step((t,near),now:t,cursor:mouse,pressed:false,screen:area,targets:[target])
    check(!pilot.tracking,"redraw cannot count as new observation")
    sample(near,[target],n:3)
    check(!pilot.snapped,"no snap during a glance")
    sample(near,[target],n:6)
    check(pilot.snapped && mouse == Point(112,112),"invisible hit area lands inside 24pt button")
    sample(Point(129,112),[target,next],n:8)
    check(pilot.snapped && mouse == Point(112,112),"boundary noise keeps previous button")
    sample(Point(150,112),[target,next],n:12)
    check(pilot.snapped && mouse == Point(150,112),"a deliberate look can switch adjacent buttons")
    sample(Point(150,112),[])
    check(!pilot.snapped,"vanished button releases lock")
    sample(Point(131,112),[target,next],n:15)
    check(!pilot.snapped,"equidistant targets do not attract")
    sample(Point(82,115),[target],n:10)
    let stationary = mouse
    check(sample(nil,[target],n:3)==0 && !pilot.snapped && mouse==stationary,"blink freezes cursor and clears target")
    check(sample(Point(-4,60),[],n:6)==0 && sample(Point(.nan,40),[])==0,"reject offscreen and nonfinite gaze")
    check(pilot.step((t-0.18,near),now:t,cursor:mouse,pressed:false,screen:area,targets:[]) == nil,"stale frame never moves cursor")
    sample(near,[target],n:10)
    mouse = Point(730,400)
    check(sample(near,[target],n:25)==0 && !pilot.tracking,"manual input takes over immediately")
    check(sample(near,[target],n:15)>0,"resume after hand idle interval")
    check(sample(near,[target],n:40,pressed:true)==0 && !pilot.snapped,"never steer a drag")
    let full = CGRect(x:-1400,y:-30,width:1280,height:800)
    for i in 1...8 {
        let now = t+2+Double(i)/30
        if let dest = pilot.step((now,Point(-450,200)),now:now,cursor:mouse,pressed:false,screen:full,targets:[]) {
            mouse = dest
        }
    }
    check(full.contains(CGPoint(x:mouse.x,y:mouse.y)),"global coordinates support offset built-in display")
}
pointerTests()

print("\(tests) checks passed")
