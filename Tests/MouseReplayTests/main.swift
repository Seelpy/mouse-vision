import AppKit
import CoreImage
import GazeCore
import simd

// Exercise the real asynchronous recorder, codec and CLI with generated
// observations and a solid colour crop. Never access a camera or a user run.
let size = Point(1280,800)
let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
let recording = MouseRecording(size:size,root:root)
defer { try? FileManager.default.removeItem(at:root) }
func tickUntil(_ predicate: () -> Bool) {
    let deadline = Date().addingTimeInterval(30)
    while !predicate() && Date() < deadline {
        RunLoop.main.run(until:Date().addingTimeInterval(0.002))
        precondition(recording.warning.isEmpty,recording.warning)
    }
    precondition(predicate(),"writer timeout")
}
func eyes(_ target: Point) -> Observation {
    func eye(_ x: Double) -> Eye {
        let c = Point(x,80)
        let points = [Point(-20,0),Point(0,-6),Point(20,0),Point(0,6)].map { c+$0 }
        return try! Eye(contour:points,pupils:[c+(target-0.5)*Point(8,5)]) { $0.x > c.x ? 180 : 40 }
    }
    return Observation(eye(80),eye(200),yaw:0,pitch:0,roll:0)
}
let info = FaceInfo(box:CGRect(x:0.25,y:0.25,width:0.5,height:0.5),size:Point(320,200),
                    revision:1,roll:0,yaw:0,pitch:0)
let crop = FaceCrop(face:info.box,frame:info.size)!
var pixels: CVPixelBuffer?
precondition(CVPixelBufferCreate(nil,320,200,kCVPixelFormatType_32BGRA,nil,&pixels) == kCVReturnSuccess)
let buffer = pixels!
CVPixelBufferLockBaseAddress(buffer,[])
memset(CVPixelBufferGetBaseAddress(buffer),255,CVPixelBufferGetDataSize(buffer))
CVPixelBufferUnlockBaseAddress(buffer,[])
let patch = FacePatch(info:info,buffer:buffer,image:CIImage(cvPixelBuffer:buffer).cropped(to:crop.rect))
let outside = Frame(time:1,size:info.size,value:.failure(.eyes),patch:patch)
recording.capture(outside)
precondition(!FileManager.default.fileExists(atPath:root.path))
var canvas: Canvas?
if CommandLine.arguments.contains("--ui") {
    _ = NSApplication.shared
    let view = Canvas(frame:NSRect(x:0,y:0,width:size.x,height:size.y))
    view.session = Session(size:size)
    view.session.startMouse()
    view.recording = recording
    canvas = view
}
func pointer(_ type: NSEvent.EventType, _ time: Double, _ point: Point) {
    if let canvas {
        let location = NSPoint(x:point.x,y:size.y-point.y)
        let event = NSEvent.mouseEvent(with:type,location:location,modifierFlags:[],timestamp:time,
                                        windowNumber:0,context:nil,eventNumber:1,clickCount:1,pressure:1)!
        switch type {
        case .rightMouseDown: canvas.rightMouseDown(with:event)
        case .rightMouseUp: canvas.rightMouseUp(with:event)
        default: canvas.rightMouseDragged(with:event)
        }
    } else if type == .rightMouseUp { recording.path.end() }
    else { recording.path.move(point,time:time,down:type == .rightMouseDown,size:size) }
}
for i in 0..<480 {
    let time = Double(i)/15+10
    let target = Point(0.5+0.45*sin(time*1.17),0.5+0.45*sin(time*0.72))
    pointer(i == 0 ? .rightMouseDown : .rightMouseDragged,time,target*size)
    precondition(distance(recording.path.position(at:time)!,target) < 0.00001)
    let value: Result<Observation,Issue> = i == 20 ? .failure(.eyes) : .success(eyes(target))
    recording.capture(Frame(time:time,size:info.size,value:value,patch:patch))
    tickUntil { recording.saved == i+1 }
}
pointer(.rightMouseUp,43,size/2)
recording.capture(Frame(time:44,size:info.size,value:.success(eyes(.zero)),patch:patch))
var finished: Result<MouseFit,Error>?
recording.finish { finished = $0 }
tickUntil { finished != nil }
let fit = try finished!.get()
let latest = MouseRecording.latest(in:root)!
precondition(latest.resolvingSymlinksInPath().path == recording.folder.resolvingSymlinksInPath().path, "\(latest.path) vs \(recording.folder.path)")
let restoredFit = try MouseRecording.fit(folder:latest,vision:false)
precondition(restoredFit.metrics.medianError == fit.metrics.medianError)
precondition(recording.saved == 480 && fit.metrics.signal > 0.85)
let file = recording.folder.appendingPathComponent("00000020.mvframe")
let failed = try PropertyListDecoder().decode(RecordedFrame.self,from:Data(contentsOf:file))
precondition(failed.sample.issue == .eyes && CIImage(data:failed.jpeg!)!.extent.size == crop.rect.size)
let args = ["MouseVision","--replay",recording.folder.path]
let status = try MouseRecording.runReplay(args)
precondition(status == 0)
let goal = try MouseRecording.runReplay(args + ["--require-95"])
precondition(fit.metrics.icons.contains("цель 95%"))
precondition(goal == 3 && !fit.metrics.meetsGoal)
let session = canvas?.session ?? Session(size:size)
session.applyMouse(fit)
for i in 1...8 {
    session.receive(.success(eyes(Point(0.5,0.5))),time:Double(i)/30,now:Double(i)/30)
}
precondition(session.phase == .canvas && distance(session.prediction!.1,size/2) < 50)
if let canvas {
    precondition(canvas.testKey(40,now:1) && session.testingIcons)
    for i in 0..<25 {
        let start = Double(i)+1
        let p = canvas.focus!.target!
        canvas.focus?.paint(nil,now:start)
        for j in 1...25 {
            let time = start+Double(j)/30
            session.receive(.success(eyes((p+Point(36,16))/size)),time:time,now:time)
            canvas.focus?.paint(session.basePrediction,now:time)
        }
        precondition(canvas.testKey(36,now:start+0.84) && canvas.focus!.count == i+1)
    }
    precondition(canvas.focus?.result != nil && session.focused)
    precondition(canvas.testKey(6,now:27) && canvas.focus == nil)
    for step in 0...1 {
        let start = Double(step)+27
        let trial = canvas.choice!
        let id = trial.target!
        let p = step == 0 ? trial.icons[id] : trial.tiles[trial.candidates.firstIndex(of:id)!]
        canvas.choice?.paint(nil,now:start)
        for j in 1...25 {
            let time = start+Double(j)/30
            session.receive(.success(eyes((p+Point(36,16))/size)),time:time,now:time)
            canvas.choice?.paint(session.prediction,now:time)
        }
        precondition(canvas.testKey(36,now:start+0.84))
    }
    precondition(canvas.choice!.attempts == 1 && canvas.choice!.assisted == 1)
    precondition(canvas.testKey(53,now:30) && !session.testingIcons)
    precondition(canvas.testKey(35,now:31) && canvas.lensTrial != nil)
    canvas.lensTrial?.paint(nil,now:31)
    for i in 1...240 {
        let t = 31+Double(i)/30
        let trial = canvas.lensTrial!
        let point = trial.lens.screen(trial.target!)
        session.receive(.success(eyes((point+Point(36,16))/size)),time:t,now:t)
        canvas.lensTrial?.paint(session.prediction,now:t)
    }
    precondition(canvas.testKey(36,now:39.01))
    precondition(canvas.lensTrial?.hits == 1 && canvas.lensTrial?.attempts == 1)
    precondition(canvas.testKey(53,now:40) && !session.testingIcons)
    precondition(recording.saved == 480)
    print("PASS  P → synthetic gaze → zoom → manual confirmation → Esc")
    print("PASS  K → 25 stationary targets → Z → two confirmations → Esc, recorder inactive")
}
let baseline = MouseRecording.baseline(recording.folder,vision:false)
try Data(#"{"count":1,"predicted":1,"medianError":0,"p90":0}"#.utf8).write(to:baseline)
let regression = try MouseRecording.runReplay(args)
precondition(regression == 1)
print("PASS  press → capture → release → 480 local records → fit → canvas → replay and regression exit codes")
