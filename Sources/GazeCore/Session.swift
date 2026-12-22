import Foundation
import simd

package enum Phase {
    case start, loading, replay, review, mouse, mouseFit, prepare, eyelids, train, fit, correct, validate, result, canvas, paused, failure
    package var active: Bool {
        switch self {
        case .start, .paused, .failure, .review, .replay: return false
        default: return true
        }
    }
    package var timed: Bool { [.prepare,.eyelids,.train,.correct,.validate].contains(self) }
}

// Called on the main thread. The UI acknowledges the first paint of each target.
// fitRequest hands a snapshot to a background worker, never waiting on the camera.
package final class Session {
    package let size: Point
    package private(set) var phase: Phase = .start
    package private(set) var targets = [Point]()
    package private(set) var index = 0, attempt = 0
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
    package private(set) var useTemplate = true
    package var personalizedBlink: Bool { useTemplate && posture?.eyelids.personalized == true }
    private var gate = SignalGate()
    package var holding: Bool { gate.pending && !gate.lost }

    package func marker(at now: Double) -> Point? {
        guard let frameTime, now-frameTime <= Config.maxAge else { return nil }
        if let prediction, now-prediction.0 <= Config.maxAge { return prediction.1 }
        return gate.display(at:now)
    }

    package func toggleTemplate() {
        useTemplate.toggle()
        explain(useTemplate ? "Персональный фильтр разрешён" : "Проверяем только раскрытие век",
                at:frameTime ?? 0)
    }
    package private(set) var blinkCount = 0
    package private(set) var progress = 0.0
    package private(set) var ready = false
    package private(set) var feedback = ""
    package private(set) var feedbackUntil = 0.0
    package private(set) var correctionNotice = ""
    package var canConfirm: Bool {
        guard phase.timed, start != nil, measuring == nil, !gate.pending else { return false }
        // Stability guides the user. Only valid camera data is required for a
        // manual label. Off-screen coordinates must never veto a confirmation.
        return ready || (progress >= 1 && [.prepare,.train,.correct].contains(phase))
    }

    private func explain(_ text: String, at now: Double) {
        feedback = text
        feedbackUntil = now+1.25
    }
    package private(set) var estimate = ""
    package private(set) var measuring: Double?
    private var pending = Window()
    private var preview: Preview?
    private var suspended: Phase?
    private var sets: [Mode:[Fixation]] = Dictionary(uniqueKeysWithValues:Mode.allCases.map { ($0,[Fixation]()) })
    private var groups = [[(Double,Point)]]()
    private var sampler = Sampler()
    var focusMap: FocusMap? { didSet { headMap = nil } }
    var headMap: HeadMap?
    private(set) var headSample: HeadSample?
    package var headEnabled: Bool { headMap != nil }
    package var collectingHead = false
    package func disableHead() { headMap = nil }
    package var focused: Bool { focusMap != nil }
    private var unadjusted: (Double,Point)?
    package var basePrediction: (Double,Point)? { prediction == nil ? nil : unadjusted }
    package var testingIcons = false
    package var drivingPointer = false
    package var canResumePointer: Bool { phase == .paused && suspended == .canvas && model != nil }
    private var missingSince: Double?

    package init(size: Point) { self.size = size }

    private func clearPrediction() {
        tracker = Tracker()
        headSample = nil
        prediction = nil
    }

    private func resetTarget() {
        start = nil
        gate = SignalGate()
        feedback = ""
        feedbackUntil = 0
        sampler = Sampler()
        clearPending()
        measuring = nil
        issue = ""
        clearPrediction()
    }

    private func clearPending() {
        pending = Window()
        ready = false
        progress = 0
    }

    private func move(_ step: Phase, _ positions: [Point] = []) {
        phase = step
        targets = positions
        index = 0
        resetTarget()
        missingSince = nil
    }

    package func show(at time: Double) {
        if start == nil && phase.timed { start = time }
    }

    package func loading() {
        frameTime = nil
        phase = .loading
        resetTarget()
        missingSince = nil
    }

    package func pause(preserveCanvas: Bool = false) {
        if phase != .loading {
            if phase == .mouse || phase == .mouseFit { suspended = .mouse }
            else if phase == .canvas && (mouseMetrics != nil || drivingPointer || preserveCanvas) { suspended = .canvas }
            else { suspended = [.eyelids,.train,.correct,.validate].contains(phase) ? phase : nil }
        }
        phase = .paused
        resetTarget()
        posture?.reset()
    }

    package func fail(_ reason: String) {
        message = reason
        move(.failure)
    }

    package private(set) var mouseMetrics: MouseMetrics?
    package func replaying() { move(.replay) }
    package func review() { move(.review) }
    package func startMouse() { move(.mouse) }
    package func fittingMouse() { move(.mouseFit) }

    func installMouseModel(_ newModel: Model, posture newPose: Posture) {
        focusMap = nil
        model = newModel
        posture = newPose
        delta = .zero
        report = nil
        frameTime = nil
        radius = newModel.radius(.zero)
        move(.canvas)
    }

    package func applyMouse(_ fit: MouseFit) {
        installMouseModel(fit.model,posture:fit.posture)
        mouseMetrics = fit.metrics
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
        focusMap = nil
        correctionNotice = ""
        groups = [[]]
        move(.correct, Config.fixations)
    }

    package func validate() {
        guard model != nil else { return }
        attempt += 1
        report = Report(size: size, radius: radius)
        move(.validate, Config.grid(test: true))
    }

    package func canvas() {
        if model != nil && report != nil { move(.canvas) }
    }

    private func reject(_ reason: Issue, now: Double) {
        let soft = reason == .blink || reason == .eyes || reason == .pupil
        if soft, let frameTime {
            let wasClosed = gate.closed
            gate.interrupt(reason,time:frameTime,last:prediction?.1)
            prediction = nil
            ready = false
            if !gate.lost { return }
            if gate.closed && !wasClosed { blinkCount += 1 }
        } else {
            gate = SignalGate()
        }
        clearPrediction()
        posture?.reset()
        clearPending()
        if phase == .validate && measuring != nil && reason != .blink {
            measuring = nil
            sampler = Sampler()
        }
        // Landmark loss can precede a blink candidate. Only show a closure
        // after the blink itself has lasted long enough.
        issue = (reason == .blink && !gate.closed ? Issue.eyes : reason).rawValue
        lastIssue = issue
        if phase == .canvas && (reason == .absent || reason == .stale || reason == .multiple) {
            if missingSince == nil { missingSince = now }
        }
    }

    // A very short gap preserves the filter and the in-progress fixation.
    // Longer gaps require a stable reopening before starting a fresh filter.
    private func resumeSignal(at time: Double) -> Bool {
        let brief = holding
        guard gate.accept(time:time) else { return false }
        if brief { tracker.resume(at:time) }
        issue = ""
        return true
    }

    private func sample(_ now: Double) {
        if phase == .validate, let measuring {
            sampler.tick(start: measuring-Config.settle, now: now, prediction: prediction)
        }
    }

    package func receive(_ value: Result<Observation, Issue>, time: Double, now: Double) {
        guard phase.active, time.isFinite, time > (frameTime ?? -.infinity), time <= now+0.005 else { return }
        sample(now)
        if let frameTime, time-frameTime > Config.maxAge { reject(.stale, now: now) }
        frameTime = time
        guard now-time <= Config.maxAge else { return reject(.stale, now: now) }
        if phase == .loading {
            if let step = suspended {
                suspended = nil
                phase = step
                resetTarget()
            } else { prepare() }
            return
        }
        guard phase.timed || phase == .canvas else { return }
        if phase.timed && time < (start ?? .infinity) { return }
        if phase == .eyelids {
            // Vision may lose contours entirely when both eyes close. In that
            // case no patch is learned and the geometry fallback remains active.
            if case .success(let f) = value, let posture,
               distance(f.middle,posture.reference) < 0.18*posture.spacing {
                pending.add(f,time:time,duration:0.25)
            } else { clearPending() }
            return
        }
        let frame: Observation
        switch value {
        case .failure(let reason): return reject(reason, now: now)
        case .success(let observation): frame = observation
        }
        let elapsed = time - (start ?? time)
        if phase == .prepare {
            guard model != nil || frame.openings.min() >= Config.minOpening else { return reject(.blink, now: now) }
            if model != nil, let reason = posture?.check(frame,useTemplate:useTemplate) { return reject(reason,now:now) }
            guard resumeSignal(at:time) else { return }
            pending.add(frame,time:time,duration:Config.neutralTime)
            if preview == nil && pending.frames.count >= 6 {
                preview = Preview(pending.frames.map { $0.1 })
            }
            showPrediction(frame, time:time)
            updateProgress(duration:Config.neutralTime, count:Config.minimumFrames)
            return
        }
        if let reason = posture?.check(frame,useTemplate:useTemplate) { return reject(reason, now: now) }
        if let missingSince, now-missingSince > 2, mouseMetrics == nil, !testingIcons, !drivingPointer {
            correct()
            return
        }
        missingSince = nil
        if phase == .train {
            guard resumeSignal(at:time) else { return }
            showPrediction(frame,time:time)
        } else {
            guard let raw = model?.raw(frame) else { return reject(.pupil, now:now) }
            guard resumeSignal(at:time) else { return }
            estimate = phase == .correct ? "До поправки" : "Оценка взгляда"
            filter(phase == .correct ? raw : raw+delta, time:time, frame:frame)
        }
        guard phase != .canvas, elapsed >= Config.settle, posture?.stable == true else { return }
        if phase == .validate {
            ready = prediction != nil && measuring == nil
            if measuring == nil { progress = ready ? 1 : 0 }
            return
        }
        pending.add(frame,time:time,duration:Config.collect)
        updateProgress(duration:Config.collect, count:10)
    }

    private func updateProgress(duration: Double, count: Int) {
        progress = pending.progress(duration:duration,count:count)
        ready = progress >= 1 && pending.stable
        if progress >= 1 && !ready { issue = "Сигнал нестабилен. Если смотрите на цель, нажмите Enter" }
    }

    private func showPrediction(_ frame: Observation, time: Double) {
        if let p = model?.raw(frame) {
            estimate = "Оценка взгляда"
            filter(p+delta,time:time)
        } else if let (uv, label) = preview?.predict(frame) {
            estimate = label
            filter(uv*size,time:time)
        } else {
            clearPrediction()
            estimate = "Собираем данные"
        }
    }

    private func filter(_ raw: Point, time: Double, frame: Observation? = nil) {
        headSample = nil
        if let p = tracker.update(raw,time:time,diagonal:length(size),moving:model?.moving == true,
                                  predictMotion:model?.predictMotion == true) {
            unadjusted = (time,p)
            let base = phase == .canvas ? (focusMap?.map(p) ?? p) : p
            if phase == .canvas, collectingHead || headMap != nil, let frame {
                headSample = HeadSample(frame,time:time,base:base)
            }
            prediction = (time,headSample.flatMap { headMap?.apply($0) } ?? base)
        } else { prediction = nil }
    }

    private func correctionPoints() -> [(Double,Point)] {
        pending.frames.compactMap { time, frame in model?.raw(frame).map { (time,$0) } }
    }

    // Only the explicit key event commits a label. A key pressed too early is
    // never queued, and a held key cannot commit the following target.
    package func confirm(at now: Double) {
        if phase == .eyelids, let start, now-start >= 0.35 {
            let recent = pending.frames.filter { now-$0.0 <= 0.42 }
            if let last = recent.last, now-last.0 <= Config.maxAge {
                posture?.eyelids.learn(recent.map { $0.1 })
            }
            beginTraining()
            return
        }
        guard phase.timed, start != nil, measuring == nil else { return }
        guard let frameTime, now-frameTime <= Config.maxAge else {
            explain("Enter не принят. Ждём новый кадр камеры",at:now)
            return
        }
        guard canConfirm else {
            let reason = issue.isEmpty ? "Дождитесь заполнения кольца и нажмите Enter" : issue
            explain(reason,at:now)
            return
        }
        switch phase {
        case .prepare:
            let neutral = pending.frames.map { $0.1 }
            if model != nil { correct(); return }
            guard let fresh = Posture(neutral) else {
                explain("Откройте глаза и снова нажмите Enter",at:now)
                return
            }
            posture = fresh
            preview = Preview(neutral)
            move(.eyelids,[Point(0.5,0.5)])
        case .train:
            var retained: [Mode:[Fixation]] = [:]
            for (mode, previous) in sets {
                if let fixation = pending.fixation(targets[index],mode:mode) {
                    retained[mode] = previous + [fixation]
                }
            }
            guard !retained.isEmpty else {
                clearPending()
                explain("Мало пригодных кадров. Посмотрите на цель и повторите Enter",at:now)
                return
            }
            posture?.eyelids.addOpen(pending.frames.map { $0.1 })
            sets = retained
            if index+1 == targets.count {
                move(.fit)
                fitRequest?(sets)
                sets.removeAll()
            } else {
                preview?.train(sets)
                index += 1
                resetTarget()
            }
        case .correct:
            let group = correctionPoints()
            let points = group.map { $0.1 }
            guard !points.isEmpty else {
                explain("Нет данных для поправки. Нажмите S для пропуска", at:now)
                return
            }
            let m = center(points)
            let noisy = quantile(points.map { distance($0,m) },0.9) > 0.04*length(size)
            if noisy || (index == 0 && distance(m,size/2) > 0.08*length(size)) {
                discardCorrection()
                return
            }
            groups[index] = group
            finishCorrection()
        case .validate:
            measuring = now
            ready = false
            progress = 0
            sampler = Sampler()
        default: break
        }
    }

    package func beginTraining() {
        guard phase == .eyelids else { return }
        sets = Dictionary(uniqueKeysWithValues:Mode.allCases.map { ($0,[Fixation]()) })
        move(.train, Config.grid(test:false))
    }

    package func skipCorrection() {
        guard phase == .correct else { return }
        apply(.zero)
    }

    private func discardCorrection() {
        correctionNotice = "Поправка ненадёжна. Сохранили прежнюю настройку"
        apply(delta)
    }

    private func finishCorrection() {
        if index+1 < targets.count {
            groups.append([])
            index += 1
            resetTarget()
            return
        }
        guard let offset = correction(groups, size:size) else {
            discardCorrection()
            return
        }
        apply(offset)
    }

    private func apply(_ offset: Point) {
        guard let model else { return }
        let changed = delta != offset
        delta = offset
        radius = model.radius(delta)
        groups.removeAll()
        if changed || report == nil { validate() }
        else { canvas() }
        if !correctionNotice.isEmpty {
            explain(correctionNotice,at:frameTime ?? 0)
            feedbackUntil += 1.5
        }
    }

    package func tick(_ now: Double) {
        guard phase.active else { return }
        sample(now)
        if let frameTime, now-frameTime > Config.maxAge, phase == .canvas || phase.timed {
            reject(.stale, now: now)
        }
        if phase == .validate, let measuring {
            progress = min(1,(now-measuring)/Config.collect)
            guard now-measuring >= Config.collect else { return }
            if sampler.points.count < 10 {
                resetTarget()
                issue = "Сигнал прервался. Повторите эту точку"
                return
            }
            report?.record(target: targets[index], points: sampler.points)
            if index+1 == targets.count { move(.result) }
            else { index += 1; resetTarget() }
        }
    }
}
