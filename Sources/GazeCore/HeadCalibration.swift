import Foundation
import simd

// Camera and screen share an approximate plane. X follows the canvas to the
// right, Y down, +Z toward the viewer. Units are logical screen points.
package struct HeadOptics {
    let frame: Point
    let camera: Point
    let focal: Point
    let principal: Point
    package let estimatedFocal: Bool
    let eyeSpan: Double

    package init(frame: Point, camera: Point, intrinsics: simd_float3x3?, pointsPerMM: Double) {
        self.frame = frame
        self.camera = camera
        if let k = intrinsics, k[0,0] > 0, k[1,1] > 0, k[0,0].isFinite, k[1,1].isFinite,
           (0...frame.x).contains(Double(k[2,0])), (0...frame.y).contains(Double(k[2,1])) {
            focal = Point(Double(k[0,0]),Double(k[1,1]))
            principal = Point(Double(k[2,0]),Double(k[2,1]))
            estimatedFocal = false
        } else {
            // macOS cameras often supply no calibration metadata.
            focal = Point(repeating:frame.x/(2*tan(65 * Double.pi / 360)))
            principal = frame/2
            estimatedFocal = true
        }
        eyeSpan = 63 * ((1...20).contains(pointsPerMM) ? pointsPerMM : 5)
    }

    func pose(_ sample: HeadSample) -> EyePose {
        let a = sample.angles * (.pi / 180)
        // The camera is unmirrored. Correct projected eye span for yaw.
        let scale = eyeSpan * max(0.5,cos(a.x)) / sample.spacing
        let depth = focal.x*scale
        let xy = camera + (sample.middle - principal) * Point(-depth,depth) / focal
        let yaw = simd_quatd(angle:a.x,axis:[0,1,0])
        let pitch = simd_quatd(angle:a.y,axis:[1,0,0])
        let roll = simd_quatd(angle:a.z,axis:[0,0,1])
        return EyePose(origin:[xy.x,xy.y,depth], orientation:roll*yaw*pitch)
    }
}

typealias Vector3 = SIMD3<Double>
struct EyePose {
    let origin: Vector3
    let orientation: simd_quatd

    func localSlope(_ point: Point) -> Point? {
        let ray = orientation.inverse.act(Vector3(point.x,point.y,0)-origin)
        guard -ray.z > 0.25*length(ray) else { return nil }
        return Point(ray.x,ray.y) / -ray.z
    }

    func intersection(_ slope: Point) -> Point? {
        let ray = orientation.act(Vector3(slope.x,slope.y,-1))
        guard -ray.z > 0.25*length(ray) else { return nil }
        let p = origin + ray * (-origin.z / ray.z)
        return Point(p.x,p.y)
    }
}

// One timestamped estimate. No target, cursor, or image is visible to inference.
struct HeadSample {
    let time: Double
    var middle: Point
    var spacing: Double
    var angles: Vector3
    let eye: Point
    let pupil: Point?
    let base: Point

    init?(_ frame: Observation, time: Double, base: Point) {
        guard frame.spacing > 0, frame.angles.count == 3,
              let yaw = frame.angles[0], let pitch = frame.angles[1], let roll = frame.angles[2],
              [yaw,pitch,roll].allSatisfy({ $0.isFinite && abs($0) < 55 }),
              let eye = frame.signal(.image) else { return nil }
        self.time = time
        self.base = base
        self.eye = eye
        let pupil = frame.signal(.geometry)
        if let iris = frame.iris, let pupil { self.pupil = (pupil+iris)/2 }
        else { self.pupil = pupil }
        self.middle = frame.middle
        self.spacing = frame.spacing
        self.angles = Vector3(yaw,pitch,roll)
    }

    static func reference(_ frames: [HeadSample]) -> HeadSample {
        var result = frames[frames.count/2]
        result.middle = center(frames.map { $0.middle })
        result.spacing = median(frames.map { $0.spacing })
        for i in 0..<3 { result.angles[i] = median(frames.map { $0.angles[i] }) }
        return result
    }

    func relative(to other: HeadSample) -> [Double] {
        let d = angles-other.angles
        let shift = (middle-other.middle)/other.spacing
        return [d.x,d.y,d.z,spacing/other.spacing-1,shift.x,shift.y]
    }
}

private struct HeadFixation {
    let target: Point
    let frames: [HeadSample]
    let motion: Int
    var middle: HeadSample { HeadSample.reference(frames) }
}

// Learn angular residuals on top of the original filtered gaze. The inverse
// rotation and projection cancel for a zero residual. The fit must earn any
// change on unseen targets, including the cost of using noisy pose estimates.
struct HeadMap {
    let optics: HeadOptics
    let size: Point
    private let fit: Ridge
    private let usePupil: Bool
    private let bounds: [ClosedRange<Double>]
    private let reference: HeadSample

    private static func features(_ f: HeadSample, _ pose: EyePose, pupil: Bool) -> [Double]? {
        guard let local = pose.localSlope(f.base) else { return nil }
        let o = pose.origin
        let head = [o.x/o.z,o.y/o.z,o.z,f.angles.x,f.angles.y,f.angles.z]
        var row = head + [f.eye.x,f.eye.y,local.x,local.y]
        if pupil {
            guard let p = f.pupil else { return nil }
            row += [p.x,p.y]
        }
        // The same change of pose may have different effects near an edge.
        row += head.map { $0 * local.x }
        row += head.map { $0 * local.y }
        return row
    }

    fileprivate init?(_ training: [HeadFixation], optics: HeadOptics, size: Point) {
        guard let ref = training.first?.middle else { return nil }
        let usePupil = training.allSatisfy { $0.frames.allSatisfy { $0.pupil != nil } }
        var rows = [(Point,[Double])]()
        for fixation in training {
            var labels = [Point](), vectors = [[Double]]()
            for f in fixation.frames {
                let pose = optics.pose(f)
                guard let target = pose.localSlope(fixation.target),
                      let initial = pose.localSlope(f.base),
                      let row = Self.features(f,pose,pupil:usePupil) else { return nil }
                labels.append(target-initial)
                vectors.append(row)
            }
            // One vote per pose, independent of how long Enter took.
            let feature = vectors[0].indices.map { j in median(vectors.map { $0[j] }) }
            rows.append((center(labels),feature))
        }
        let depth = median(training.map { optics.pose($0.middle).origin.z })
        guard let fit = Ridge(weighted:rows,lambda:0.15,size:Point(repeating:depth)) else { return nil }
        self.fit = fit
        self.size = size
        self.optics = optics
        self.usePupil = usePupil
        self.reference = ref
        let changes = training.map { $0.middle.relative(to:ref) }
        let margin = [2,2,2,0.04,0.06,0.06]
        self.bounds = margin.indices.map { i in
            let values = changes.map { $0[i] }
            return (values.min()!-margin[i])...(values.max()!+margin[i])
        }
    }

    func apply(_ f: HeadSample) -> Point {
        let delta = f.relative(to:reference)
        guard bounds.indices.allSatisfy({ bounds[$0].contains(delta[$0]) }) else { return f.base }
        let pose = optics.pose(f)
        guard let local = pose.localSlope(f.base),
              let row = Self.features(f,pose,pupil:usePupil),
              let offset = fit.predict(row),
              let p = pose.intersection(local+offset), p.x.isFinite, p.y.isFinite else { return f.base }
        let shift = p-f.base
        return f.base + shift/max(1,length(shift)/(0.08*length(size)))
    }
}

package struct HeadResult {
    package let before, after, before90, after90: Double
    package let jitterBefore, jitterAfter: Double
    package let hitsBefore, hitsAfter, count: Int
    package let accepted: Bool
    package let byMotion: [(Double,Double)]
}

package final class HeadTrial {
    // Each zone has a neutral pose plus six independent motion prompts.
    private static let zones: [Point] = [
        [0.50,0.50],[0.20,0.20],[0.80,0.80],[0.80,0.20],[0.20,0.80],
        [0.50,0.20],[0.50,0.80],[0.20,0.50],[0.80,0.50],
        [0.33,0.34],[0.67,0.43],[0.43,0.68]
    ]
    package static let names = ["Прямо","Поворот","Кивок","Наклон","Расстояние","Сдвиг по X","Сдвиг по Y"]
    private static let directions = [
        "Сядьте прямо и смотрите в центр точки",
        "Слегка поверните лицо влево или вправо",
        "Слегка поднимите или опустите подбородок",
        "Наклоните голову к одному плечу",
        "Подайтесь чуть ближе к камере или от неё",
        "Сместите голову вбок, сохраняя лицо прямо",
        "Сместите голову вверх или вниз без кивка"
    ]
    private static let minimum = [3.0,2.4,3.0,0.05,0.08,0.06]
    private let optics: HeadOptics
    private let size: Point
    private var shown: Double?
    private var samples = [HeadSample]()
    private var neutral: HeadSample?
    private var training = [HeadFixation]()
    private var holdout = [HeadFixation]()
    private var candidate: HeadMap?
    package private(set) var index = 0
    package private(set) var motion = 0
    package private(set) var result: HeadResult?
    package private(set) var failure = ""
    package private(set) var progress = 0.0
    package private(set) var hint = ""
    package var instruction: String { Self.directions[motion] }
    package var checking: Bool { index >= 9 }
    package var target: Point? { index < Self.zones.count && failure.isEmpty ? Self.zones[index]*size : nil }
    package var ready: Bool { progress >= 1 && samples.count >= 5 }

    package init(size: Point, optics: HeadOptics) {
        self.size = size
        self.optics = optics
    }

    private func clear() {
        samples.removeAll()
        progress = 0
    }

    // One observation per exposure. Do not earn progress from repeated draws,
    // a parked marker, a neutral head throughout the trial or an old target.
    package func paint(_ session: Session, now: Double) {
        guard target != nil else { return }
        guard let shown else { self.shown = now; return }
        guard let f = session.headSample, let stamp = session.prediction?.0,
              stamp == f.time, stamp <= now, now-stamp <= Config.maxAge else {
            clear()
            hint = session.issue.isEmpty ? "Ждём свежий кадр лица и углы головы" : session.issue
            return
        }
        guard f.time >= shown+0.3 else { return }
        if let last = samples.last {
            guard f.time > last.time else { return }
            if f.time-last.time > Config.maxAge { clear() }
        }
        samples.append(f)
        samples.removeAll { f.time-$0.time > 0.42 }
        let first = samples[0]
        if motion > 0, let neutral {
            let axis = motion-1
            let values = samples.map { $0.relative(to:neutral)[axis] }
            let shift = median(values)
            let ratio = abs(shift)/Self.minimum[axis]
            // A single outlier or alternating jitter cannot earn a pose.
            let aligned = values.filter { $0*shift > 0 && abs($0) >= 0.8*Self.minimum[axis] }
            guard ratio >= 1, aligned.count*10 >= samples.count*7 else {
                progress = 0
                hint = "Движение   \(Int(min(1,ratio)*100))%   ·   Смотрите на ту же точку"
                return
            }
        }
        let changes = samples.map { $0.relative(to:first) }
        let steady = Self.minimum.indices.allSatisfy { i in
            let axis = changes.map { $0[i] }
            let mid = median(axis)
            let spread = quantile(axis.map { abs($0-mid) },0.8)
            let drift = abs(median(Array(axis.prefix(3)))-median(Array(axis.suffix(3))))
            return spread <= Self.minimum[i]*0.8 && drift <= Self.minimum[i]
        }
        progress = min(1,(f.time-first.time)/0.28,Double(samples.count)/5)
        if !steady { progress = min(0.90,progress) }
        hint = ready ? "Нажмите Enter" : "Замрите на мгновение, удерживая взгляд"
    }

    package func confirm(in session: Session, now: Double) {
        guard let target else { return }
        paint(session,now:now)
        guard ready, let last = samples.last, now-last.time <= Config.maxAge else { return }
        let item = HeadFixation(target:target,frames:samples,motion:motion)
        if motion == 0 { neutral = item.middle }
        if checking { holdout.append(item) } else { training.append(item) }
        advance(in:session)
    }

    package func skip(in session: Session) {
        guard target != nil, motion > 0, !checking else { return }
        advance(in:session)
    }

    private func advance(in session: Session) {
        clear()
        shown = nil
        hint = ""
        motion += 1
        guard motion == Self.names.count else { return }
        motion = 0
        neutral = nil
        index += 1
        if index == 9 {
            guard (1...6).allSatisfy({ axis in training.filter { $0.motion == axis }.count >= 5 }),
                  let fit = HeadMap(training,optics:optics,size:size) else {
                failure = "Нужно по пять пригодных фиксаций для каждого движения."
                return
            }
            candidate = fit
        } else if index == Self.zones.count, let candidate {
            let evaluated = evaluate(candidate,previous:session.headMap)
            result = evaluated
            if evaluated.accepted { session.headMap = candidate }
        }
    }

    private func evaluate(_ model: HeadMap, previous: HeadMap?) -> HeadResult {
        var before = [Double](), after = [Double]()
        var hitsBefore = 0, hitsAfter = 0
        var scatterA = [Double](), scatterB = [Double]()
        for item in holdout {
            let original = item.frames.map { previous?.apply($0) ?? $0.base }
            let corrected = item.frames.map { model.apply($0) }
            let a = center(original), b = center(corrected)
            scatterA.append(quantile(original.map { distance($0,a) },0.90))
            scatterB.append(quantile(corrected.map { distance($0,b) },0.90))
            before.append(distance(a,item.target))
            after.append(distance(b,item.target))
            if IconTrial.hit(a,target:item.target,size:size) { hitsBefore += 1 }
            if IconTrial.hit(b,target:item.target,size:size) { hitsAfter += 1 }
        }
        let perAxis = Self.names.indices.map { axis -> (Double,Double) in
            let i = holdout.indices.filter { holdout[$0].motion == axis }
            return (median(i.map { before[$0] }),median(i.map { after[$0] }))
        }
        let a = median(before), b = median(after)
        let a90 = quantile(before,0.90), b90 = quantile(after,0.90)
        let ja = median(scatterA), jb = median(scatterB)
        let accept = before.count == 21 && a > 0 && b <= a*0.95 && b90 <= a90 &&
            hitsAfter >= hitsBefore && jb <= ja+2
        return HeadResult(before:a,after:b,before90:a90,after90:b90,jitterBefore:ja,jitterAfter:jb,
                          hitsBefore:hitsBefore,hitsAfter:hitsAfter,count:before.count,accepted:accept,byMotion:perAxis)
    }
}
