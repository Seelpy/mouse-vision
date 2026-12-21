import AVFoundation
import Vision
import GazeCore

func clockTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

struct Frame {
    let time: Double
    let size: Point
    let value: Result<Observation, Issue>
}

private func extractEyes(_ buffer: CVPixelBuffer, size: Point) throws -> Observation {
    let request = VNDetectFaceLandmarksRequest()
    try VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up).perform([request])
    guard let faces = request.results, let face = faces.first else { throw Issue.absent }
    guard faces.count == 1 else { throw Issue.multiple }
    guard let marks = face.landmarks else { throw Issue.eyes }
    func points(_ region: VNFaceLandmarkRegion2D?) -> [Point] {
        (region?.normalizedPoints ?? []).map { pixel($0, box: face.boundingBox, frame: size) }
    }
    guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw Issue.stale }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self)
    else { throw Issue.stale }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    func luminance(_ p: Point) -> Double? {
        guard p.x >= 0, p.y >= 0, p.x < size.x-1, p.y < size.y-1 else { return nil }
        let x = Int(p.x), y = Int(p.y), index = y*stride + 4*x
        let dx = p.x-Double(x), dy = p.y-Double(y)
        func gray(_ i: Int) -> Double {
            0.299*Double(bytes[i+2]) + 0.587*Double(bytes[i+1]) + 0.114*Double(bytes[i])
        }
        let top = (1-dx)*gray(index) + dx*gray(index+4)
        let bottom = (1-dx)*gray(index+stride) + dx*gray(index+stride+4)
        return (1-dy)*top + dy*bottom
    }
    let left = try Eye(contour: points(marks.leftEye), pupils: points(marks.leftPupil), luminance: luminance)
    let right = try Eye(contour: points(marks.rightEye), pupils: points(marks.rightPupil), luminance: luminance)
    return Observation(left, right, yaw: face.yaw?.doubleValue, pitch: face.pitch?.doubleValue,
                       roll: face.roll?.doubleValue)
}

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "vision.video", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var sink: ((Frame) -> Void)?
    private var error: ((String) -> Void)?
    private var observers: [NSObjectProtocol] = []

    func stop() { queue.async { self.teardown() } }

    private func teardown() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        sink = nil
        error = nil
        session?.stopRunning()
        session = nil
    }

    func start(onFrame: @escaping (Frame) -> Void, failed: @escaping (String) -> Void) {
        queue.async {
            self.teardown()
            self.error = failed
            self.sink = onFrame
            let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera],
                                                           mediaType: .video, position: .unspecified).devices
            guard let device = devices.first(where: { !$0.isContinuityCamera && $0.isConnected })
            else { return self.fail("Откройте крышку MacBook. Встроенная камера не найдена.") }
            guard !device.isInUseByAnotherApplication,
                  let input = try? AVCaptureDeviceInput(device: device)
            else { return self.fail("Камера недоступна. Закройте другие приложения с видео.") }
            let session = AVCaptureSession()
            self.session = session
            guard session.canAddInput(input) else { return self.fail("Не удалось подключить камеру.") }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.alwaysDiscardsLateVideoFrames = true
            guard session.canAddOutput(output) else { return self.fail("Видеопоток недоступен.") }
            session.addOutput(output)
            for preset: AVCaptureSession.Preset in [.hd1920x1080, .hd1280x720, .high] {
                if session.canSetSessionPreset(preset) { session.sessionPreset = preset; break }
            }
            if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            if device.activeFormat.videoSupportedFrameRateRanges.contains(where: {
                $0.minFrameRate <= 30 && $0.maxFrameRate >= 30
            }), (try? device.lockForConfiguration()) != nil {
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
                device.unlockForConfiguration()
            }
            output.setSampleBufferDelegate(self, queue: self.queue)
            for name in [Notification.Name.AVCaptureSessionRuntimeError, .AVCaptureSessionWasInterrupted] {
                let observer = NotificationCenter.default.addObserver(forName: name, object: session, queue: nil) {
                    [weak self, weak session] _ in
                    guard let self, let session else { return }
                    self.queue.async {
                        if self.session === session { self.fail("Камера прервала передачу видео. Повторите запуск.") }
                    }
                }
                self.observers.append(observer)
            }
            session.startRunning()
            if !session.isRunning { self.fail("Не удалось запустить встроенную камеру.") }
        }
    }

    private func fail(_ message: String) {
        if let callback = error { DispatchQueue.main.async { callback(message) } }
        teardown()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let session, session.outputs.contains(output), let sink,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        let size = Point(Double(CVPixelBufferGetWidth(buffer)), Double(CVPixelBufferGetHeight(buffer)))
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let host = CMClockGetHostTimeClock()
        let time = CMSyncConvertTime(pts, from: session.synchronizationClock ?? host, to: host).seconds
        let result: Result<Observation,Issue>
        do { result = .success(try extractEyes(buffer, size: size)) }
        catch { result = .failure(error as? Issue ?? .eyes) }
        let frame = Frame(time: time, size: size, value: result)
        DispatchQueue.main.async { sink(frame) }
    }
}
