import Foundation

// Gate measurements before updating the gaze filter. The parked marker is
// presentation-only and must never be treated as a fresh camera observation.
struct SignalGate {
    private var since: Double?
    private var badFrames = 0
    private var blinkSince: Double?
    private var blinkFrames = 0
    private var reopening: Double?
    private var goodFrames = 0
    private var parked: Point?
    private(set) var closed = false
    private(set) var lost = false
    var pending: Bool { since != nil }

    mutating func interrupt(_ reason: Issue, time: Double, last: Point?) {
        if since == nil {
            since = time
            parked = last
        }
        reopening = nil
        goodFrames = 0
        badFrames += 1
        if reason == .blink {
            if blinkSince == nil { blinkSince = time }
            blinkFrames += 1
        } else {
            blinkSince = nil
            blinkFrames = 0
        }
        if badFrames >= 3, let since, time-since >= Config.hold { lost = true }
        if blinkFrames >= 3, let blinkSince, time-blinkSince >= Config.hold { closed = true }
    }

    mutating func accept(time: Double) -> Bool {
        guard pending else { return true }
        if lost {
            // A valid frame breaks a run of blink candidates even while
            // we wait for enough frames to start publishing again.
            blinkSince = nil
            blinkFrames = 0
            if reopening == nil { reopening = time }
            goodFrames += 1
            guard goodFrames >= 3, time-reopening! >= Config.recovery else { return false }
        }
        self = SignalGate()
        return true
    }

    func display(at now: Double) -> Point? {
        guard let since, !lost, now-since < Config.hold else { return nil }
        return parked
    }
}
