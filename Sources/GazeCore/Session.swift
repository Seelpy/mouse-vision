import Foundation
import simd

package enum Phase {
    case start, loading, prepare, train, fit, correct, validate, result, canvas, paused, failure
    package var active: Bool {
        switch self {
        case .start, .paused, .failure: return false
        default: return true
        }
    }
    package var timed: Bool { [.prepare,.train,.correct,.validate].contains(self) }
}

// Called on the main thread. The UI acknowledges the first paint of each target.
// fitRequest hands a snapshot to a background worker, never waiting on the camera.
package final class Session {
    package let size: Point
    package private(set) var phase: Phase = .start
    package private(set) var targets = [Point]()
    package private(set) var index = 0, attempt = 0, retries = 0
    package private(set) var start: Double?
    package private(set) var model: Model?
    package private(set) var report: Report?
    package private(set) var delta = Point.zero, radius = 12.0
    package private(set) var prediction: (Double,Point)?
    package private(set) var tracker = Tracker()
    package private(set) var issue = "", lastIssue = "", message = ""
    package private(set) var frameTime: Double?
    package var fitRequest: (([Mode:[Fixation]]) -> Void)?
    package var target: Point? { phase.timed ? targets[index] : nil }
    private var posture: Posture?
    private var neutral: [Observation] = []
    private var sets: [Mode:[Fixation]] = [.geometry: [], .image: []]
    private var samples: [Mode:[(Double,[Double])]] = [:]
    private var groups = [[(Double,Point)]]()
    private var sampler = Sampler()
    private var missingSince: Double?
    private var repeatCheck = false

    package init(size: Point) { self.size = size }

    private func clearPrediction() {
        tracker = Tracker()
        prediction = nil
    }

    private func resetTarget() {
        start = nil
        sampler = Sampler()
        samples.removeAll()
        neutral.removeAll()
    }

    private func move(_ step: Phase, _ positions: [Point] = []) {
        phase = step
        targets = positions
        index = 0
        retries = 0
        resetTarget()
        clearPrediction()
        missingSince = nil
        issue = ""
    }

    package func show(at time: Double) {
        if start == nil && phase.timed { start = time }
    }

    package func loading() {
        frameTime = nil
        move(.loading)
    }

    package func pause() {
        if phase == .validate { repeatCheck = true }
        move(.paused)
    }

    package func fail(_ reason: String) {
        message = reason
        move(.failure)
    }

    package func prepare() { move(.prepare, [Point(0.5,0.5)]) }

    package func trained(_ result: Model?) {
        guard phase == .fit else { return }
        guard let result else { return fail("Не удалось различить положения глаз. Повторите при ровном освещении.") }
        model = result
        correct()
    }

    package func correct() {
        guard model != nil else { return }
        groups = [[]]
        move(.correct, Config.fixations)
    }

    package func validate() {
        guard model != nil else { return }
        attempt += 1
        repeatCheck = false
        report = Report(size: size, radius: radius)
        move(.validate, Config.grid(test: true))
    }

    package func canvas() {
        if model != nil && report != nil { move(.canvas) }
    }

    private func reject(_ reason: Issue, now: Double) {
        clearPrediction()
        posture?.reset()
        issue = reason.rawValue
        lastIssue = issue
        if phase == .canvas && (reason == .absent || reason == .stale || reason == .multiple) {
            if missingSince == nil { missingSince = now }
        }
    }

    private func sample(_ now: Double) {
        if phase == .validate, let start {
            sampler.tick(start: start, now: now, prediction: prediction)
        }
    }

    package func receive(_ value: Result<Observation, Issue>, time: Double, now: Double) {
        guard phase.active, time.isFinite, time > (frameTime ?? -.infinity), time <= now+0.005 else { return }
        sample(now)
        if let frameTime, time-frameTime > Config.maxAge { reject(.stale, now: now) }
        frameTime = time
        guard now-time <= Config.maxAge else { return reject(.stale, now: now) }
        if phase == .loading { prepare(); return }
        guard phase.timed || phase == .canvas else { return }
        if phase.timed && time < (start ?? .infinity) { return }
        let frame: Observation
        switch value {
        case .failure(let reason): return reject(reason, now: now)
        case .success(let observation): frame = observation
        }
        let elapsed = time - (start ?? time)
        if phase == .prepare {
            issue = ""
            neutral.append(frame)
            if elapsed >= Config.neutralTime, let fresh = Posture(neutral) {
                if model != nil {
                    // Preserve the original pose envelope used by the fitted model.
                    guard var original = posture, original.check(frame) == nil else {
                        issue = Issue.pose.rawValue
                        return
                    }
                    correct()
                } else {
                    posture = fresh
                    sets = [.geometry: [], .image: []]
                    move(.train, Config.grid(test: false))
                }
            }
            return
        }
        if let reason = posture?.check(frame) { return reject(reason, now: now) }
        if let missingSince, now-missingSince > 2 {
            correct()
            return
        }
        missingSince = nil
        issue = ""
        if phase == .train {
            guard elapsed >= Config.settle, posture?.stable == true else { return }
            for mode in Array(sets.keys) {
                guard let row = frame.features[mode] else { continue }
                if let last = samples[mode]?.last, time-last.0 > 0.2 { samples[mode] = [] }
                samples[mode,default: []].append((time,row))
            }
            if elapsed >= Config.settle+Config.collect { finishTrainingTarget(final: false) }
            return
        }
        guard let raw = model?.raw(frame) else { return reject(.pupil, now: now) }
        if phase == .correct {
            if elapsed >= Config.settle && elapsed < Config.settle+Config.collect && posture?.stable == true {
                groups[index].append((time,raw))
            }
        } else if let p = tracker.update(raw+delta, time: time, diagonal: length(size)),
                  posture?.stable == true {
            prediction = (time,p)
        }
    }

    private func finishTrainingTarget(final: Bool) {
        var retained: [Mode:[Fixation]] = [:]
        for (mode, previous) in sets {
            if let fixation = Fixation(targets[index], samples: samples[mode] ?? []) {
                retained[mode] = previous + [fixation]
            }
        }
        if retained.isEmpty {
            if !final { return }
            if retries >= 2 { return fail(lastIssue.isEmpty ? "Не хватает устойчивых кадров. Посмотрите точно в центр мишени." : lastIssue) }
            retries += 1
            resetTarget()
            return
        }
        sets = retained
        if index+1 == targets.count {
            move(.fit)
            fitRequest?(sets)
            sets.removeAll()
        } else {
            index += 1
            retries = 0
            resetTarget()
        }
    }

    private func finishCorrection() {
        if index+1 < targets.count {
            groups.append([])
            index += 1
            resetTarget()
            return
        }
        guard let offset = correction(groups, size: size), let model else {
            if retries == 1 { return fail("Не удалось уточнить центр. Проверьте освещение и повторите калибровку.") }
            correct()
            retries = 1
            return
        }
        let changed = delta != offset
        delta = offset
        radius = model.radius(delta)
        groups.removeAll()
        if changed || report == nil || repeatCheck { validate() }
        else { canvas() }
    }

    package func tick(_ now: Double) {
        guard phase.active else { return }
        sample(now)
        if let frameTime, now-frameTime > Config.maxAge, phase == .canvas || phase.timed {
            reject(.stale, now: now)
        }
        guard let start else { return }
        let elapsed = now-start
        switch phase {
        case .prepare where elapsed >= Config.neutralLimit:
            fail(issue.isEmpty ? "Посмотрите прямо, держите глаза открытыми и добавьте света." : issue)
        case .train where elapsed >= Config.settle+1.6:
            finishTrainingTarget(final: true)
        case .correct where elapsed >= Config.settle+Config.collect:
            finishCorrection()
        case .validate where elapsed >= Config.settle+Config.collect:
            report?.record(target: targets[index], points: sampler.points)
            if index+1 == targets.count { move(.result) }
            else { index += 1; resetTarget() }
        default: break
        }
    }
}
