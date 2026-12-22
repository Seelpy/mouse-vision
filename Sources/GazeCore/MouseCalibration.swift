import Foundation
import simd

// Times are host-clock seconds. A drag leaving the canvas ends the stroke.
// Use the position at camera exposure time, not when Vision finishes.
package struct CursorPath {
    private var points: [(Double,Point)] = []
    package private(set) var stroke = 0
    package var active: Bool { !points.isEmpty }
    package init() {}
    package mutating func end() { points.removeAll(keepingCapacity:true) }
    package mutating func move(_ point: Point, time: Double, down: Bool, size: Point) {
        if down { end(); stroke += 1 }
        guard point.min() >= 0, (size-point).min() > 0 else { end(); return }
        guard down || active, time >= (points.last?.0 ?? -.infinity) else { return }
        points.append((time,point/size))
        if points.count > 256 { points.removeFirst(128) }
    }
    package func position(at time: Double) -> Point? {
        guard let i = points.lastIndex(where: { $0.0 <= time }) else { return nil }
        let (start,a) = points[i]
        guard i+1 < points.count else { return a }
        let (end,b) = points[i+1]
        if end-start > 0.1 { return a }
        return a + (b-a)*((time-start)/(end-start))
    }
}

package struct MouseSample: Codable {
    package let time: Double, stroke: Int, cursor: Point
    package let observation: Observation?
    package let issue: Issue?
    package init(time: Double, stroke: Int, cursor: Point, value: Result<Observation,Issue>) {
        self.time = time
        self.stroke = stroke
        self.cursor = cursor
        switch value {
        case .success(let o): observation = o; issue = nil
        case .failure(let e): observation = nil; issue = e
        }
    }
    package var value: Result<Observation,Issue> {
        if let observation { return .success(observation) }
        return .failure(issue ?? .eyes)
    }
    var cell: Int { Int(cursor.x*3) + 3*Int(cursor.y*3) }
    func gap(from previous: MouseSample) -> Double {
        let dt = time-previous.time
        return stroke == previous.stroke && dt > 0 && dt < 0.25 ? dt : 0
    }
}

package struct MouseProgress {
    package private(set) var duration = 0.0
    package private(set) var cells = Set<Int>()
    private var previous: MouseSample?
    private var counts = [Int:Int]()
    package init() {}
    package mutating func add(_ sample: MouseSample) {
        if let previous { duration += sample.gap(from:previous) }
        previous = sample
        guard sample.observation != nil else { return }
        counts[sample.cell,default:0] += 1
        if counts[sample.cell]! >= 6 { cells.insert(sample.cell) }
    }
}

package struct MouseMetrics: Codable {
    package let count: Int, predicted: Int, medianError: Double, p90: Double
    // Optional for pre-0.6 baseline files. Missing predictions count as misses.
    package let iconHits: Int?
    // Approximate intent by assigning the moving cursor to its nearest
    // cell. This is coverage only, never a successful icon selection.
    package let nearestCell: Int?, topNine: Int?
    package var meetsGoal: Bool { IconTrial.meetsGoal(hits:iconHits ?? 0,attempts:count) }
    package var icons: String { iconSummary(percent:IconTrial.goalPercent) }
    package func iconSummary(percent: Int) -> String {
        guard let hits = iconHits, count > 0 else { return "Нет замера 24 × 24 pt" }
        return String(format:"24 × 24 pt    %d из %d   ·   %.2f%%    /    цель %d%%",hits,count,100*Double(hits)/Double(count),percent)
    }
    func improves(on base: MouseMetrics) -> Bool {
        count == base.count && predicted >= base.predicted && predicted >= 100 &&
        (iconHits ?? 0) >= (base.iconHits ?? 0) && medianError < base.medianError && p90 <= base.p90
    }
    package var signal: Double { Double(predicted)/Double(count) }
    package var summary: String {
        String(format:"Ошибка %.1f%%   ·   P90 %.1f%%   ·   Сигнал %.0f%%",medianError*100,p90*100,signal*100)
    }
    package func regressed(from prior: Self) -> Bool {
        if let old = prior.iconHits, (iconHits ?? 0) < old { return true }
        return count != prior.count || medianError > prior.medianError+0.01 ||
            p90 > prior.p90+0.02 || signal < prior.signal-0.05
    }
}

package struct MouseFit {
    let model: Model, posture: Posture
    package let metrics: MouseMetrics
    package let lag: Double
    package var canvas: Point { model.size }
    package var mode: Mode { model.mode }
    package var label: String { model.label }
}

package enum MouseCalibration {
    // Split by active capture time, preserving chronological order. Ignore
    // pauses and never align across a mouse-up or a split boundary.
    package static func fit(_ rows: [MouseSample], size: Point, neural: Bool = true, stress: Bool = false) -> MouseFit? {
        guard rows.count >= 100, size.min() > 0 else { return nil }
        var progress = MouseProgress()
        var clock = [Double]()
        for row in rows {
            guard row.cursor.min() >= 0, row.cursor.max() < 1, row.time.isFinite,
                  row.cursor.x.isFinite, row.cursor.y.isFinite else { return nil }
            progress.add(row)
            clock.append(progress.duration)
        }
        guard progress.duration >= 20, progress.cells.count >= 7,
              let a = clock.firstIndex(where:{ $0 >= progress.duration*0.6 }),
              let b = clock.firstIndex(where:{ $0 >= progress.duration*0.8 }) else { return nil }
        let train = Array(rows[..<a]), tune = Array(rows[a..<b]), test = Array(rows[b...])
        let neutral = train.compactMap { $0.observation }.filter { $0.openings.min() >= Config.minOpening }
        guard let posture = Posture(neutral,moving:true) else { return nil }
        func usable(_ block: [MouseSample], lag: Double) -> [(Point,Observation)] {
            var accepted = [(Point,Observation)](), pose = posture
            var start = 0, j = 0
            for i in block.indices {
                let r = block[i]
                if i == 0 || r.gap(from:block[i-1]) == 0 { start = i; j = i; pose.reset() }
                guard let o = r.observation, pose.check(o) == nil,
                      r.time-block[start].time >= 0.24 else { continue }
                let t = r.time-lag
                while j < i && block[j+1].time <= t { j += 1 }
                let left = block[j]
                var target = left.cursor
                if j < i {
                    let right = block[j+1]
                    let span = right.time-left.time
                    if span > 0.18 { continue }
                    target += (right.cursor-target)*((t-left.time)/span)
                }
                // A fast sweep or jump is an unreliable label.
                if distance(r.cursor,block[i-1].cursor) > 1.5*(r.time-block[i-1].time) { continue }
                accepted.append((target,o))
            }
            return accepted
        }
        var best: (Double,Model,Double)?
        for lag in [0.0,0.08,0.16] {
            let fitRows = usable(train,lag:lag), validation = usable(tune,lag:lag)
            guard validation.count >= 15 else { continue }
            let tiles = Set(fitRows.map { Int($0.0.x*8)+8*Int($0.0.y*6) })
            let zones = Set(fitRows.map { Int($0.0.x*3)+3*Int($0.0.y*3) })
            guard tiles.count >= 10, zones.count >= 6 else { continue }
            for mode in [Mode.linear,.image,.combined] {
                for lambda in [0.01,0.05,0.15,0.5] {
                    if Task.isCancelled { return nil }
                    guard let fit = Ridge(moving:fitRows,mode:mode,lambda:lambda,size:size) else { continue }
                    let errors: [Point] = validation.compactMap { target,o in
                        guard let row = o.movingRow(mode), let p = fit.predict(row) else { return nil }
                        return (p-target)*size
                    }
                    guard errors.count*5 >= validation.count*4 else { continue }
                    let distances = errors.map { length($0) }
                    let missing = 1-Double(errors.count)/Double(validation.count)
                    let score = median(distances) + 0.25*quantile(distances,0.9) + missing*length(size)
                    if score < (best?.0 ?? .infinity) {
                        best = (score,Model(mode:mode,lambda:lambda,fit:fit,size:size,residuals:errors.map { [$0] },moving:true),lag)
                    }
                }
            }
        }
        guard let (_,chosen,lag) = best else { return nil }
        // Refit on development frames only. The final block is never used
        // for feature normalization, pose limits, model selection or refit.
        let development = usable(train,lag:lag) + usable(tune,lag:lag)
        guard let final = Ridge(moving:development,mode:chosen.mode,lambda:chosen.lambda,size:size),
              let calibrated = Posture(neutral + tune.compactMap { $0.observation }.filter {
                  $0.openings.min() >= Config.minOpening
              }, moving:true) else { return nil }
        var model = Model(mode:chosen.mode,lambda:chosen.lambda,fit:final,size:size,
                          residuals:chosen.residuals,moving:true)
        // A conservative blend limits the network's influence on new head
        // poses. Accept it only if it improves the actual tracking pipeline
        // on the middle block. Never compare alternatives on the test block.
        if neural, train.count >= 1000, lag == 0 {
            func samples(_ rows: [MouseSample]) -> [(Point,Observation)] {
                rows.compactMap { row in
                    guard let o = row.observation, o.openings.max() > 0.08,
                          o.openings.min() > 0.05 else { return nil }
                    return (row.cursor,o)
                }
            }
            if let net = PersonalNetwork(samples(train),size:size) {
                var candidate = chosen
                candidate.network = net
                candidate.predictMotion = true
                if let original = score(chosen,posture:posture,test:tune),
                   let alternative = score(candidate,posture:posture,test:tune),
                   alternative.improves(on:original),
                   let refit = PersonalNetwork(samples(train+tune),size:size) {
                    let errors: [[Point]] = tune.compactMap { row in
                        guard let frame = row.observation, let p = candidate.raw(frame) else { return nil }
                        return [p-row.cursor*size]
                    }
                    model = Model(mode:chosen.mode,lambda:chosen.lambda,fit:final,size:size,
                                  residuals:errors,moving:true,network:refit,predictMotion:true)
                }
            }
        }
        guard !Task.isCancelled, let stats = score(model,posture:calibrated,test:test,stress:stress) else { return nil }
        return MouseFit(model:model,posture:calibrated,metrics:stats,lag:model.network == nil ? lag : 0)
    }

    // Score the actual displayed estimate against the current pointer,
    // including tracking delay. Never give the held-out cursor to Session.
    private static func score(_ model: Model, posture calibrated: Posture, test: [MouseSample], stress: Bool = false) -> MouseMetrics? {
        let size = model.size
        let session = Session(size:size)
        let icons = ChoiceTrial(size:size).icons
        var nearest = 0, included = 0
        var noise = [Point?]()
        var errors = [Double](), hits = 0
        for i in test.indices {
            let row = test[i]
            if i == 0 || row.gap(from:test[i-1]) == 0 {
                session.installMouseModel(model,posture:calibrated)
            }
            session.receive(row.value,time:row.time,now:row.time)
            session.tick(row.time)
            if stress { noise.append(session.prediction.map { $0.1-row.cursor*size }) }
            if let p = session.prediction?.1 {
                let ranked = ChoiceTrial.nearest(p,in:icons)
                let reference = ChoiceTrial.nearest(row.cursor*size,in:icons)[0]
                if ranked.first == reference { nearest += 1 }
                if ranked.prefix(9).contains(reference) { included += 1 }
                errors.append(distance(p,row.cursor*size)/length(size))
                if IconTrial.hit(p,target:row.cursor*size,size:size) { hits += 1 }
            }
        }
        if stress { PrecisionLens.stressTest(size:size,noise:noise) }
        guard errors.count >= 10 else { return nil }
        let stats = MouseMetrics(count:test.count,predicted:errors.count,
                                 medianError:median(errors),p90:quantile(errors,0.9),iconHits:hits,
                                 nearestCell:nearest,topNine:included)
        return stats
    }
}
