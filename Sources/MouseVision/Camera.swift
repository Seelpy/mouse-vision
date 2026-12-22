import AVFoundation
import Vision
import CoreImage
import GazeCore

func clockTime() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

struct Frame {
    let time: Double
    let size: Point
    let value: Result<Observation, Issue>
    let patch: FacePatch?
    var intrinsics: simd_float3x3? = nil
}

struct FaceInfo: Codable {
    let box: CGRect
    let size: Point
    let revision: Int
    let roll: Double?, yaw: Double?, pitch: Double?
}

struct FacePatch {
    let info: FaceInfo
    let buffer: CVPixelBuffer
    let image: CIImage
    static let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

    // Copy only the crop. CVPixelBuffer rows start at the top; Vision's
    // rectangle starts at the bottom. No graphics device is needed to encode.
    func croppedImage() -> CGImage? {
        guard let crop = FaceCrop(face:info.box,frame:info.size),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer,.readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
        let width = Int(crop.rect.width), height = Int(crop.rect.height)
        let x = Int(crop.rect.minX), y = Int(info.size.y-crop.rect.maxY)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard x >= 0, y >= 0, x+width <= CVPixelBufferGetWidth(buffer),
              y+height <= CVPixelBufferGetHeight(buffer), let src = CVPixelBufferGetBaseAddress(buffer),
              let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:4*width,
                                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:Self.bitmapInfo),
              let dst = ctx.data else { return nil }
        for i in 0..<height {
            memcpy(dst.advanced(by:i*4*width),src.advanced(by:(y+i)*stride+4*x),width*4)
        }
        return ctx.makeImage()
    }

    static func replay(info: FaceInfo, jpeg: Data) throws -> Observation {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData,nil),
              let cg = CGImageSourceCreateImageAtIndex(src,0,nil),
              let crop = FaceCrop(face:info.box,frame:info.size),
              crop.rect.width == CGFloat(cg.width), crop.rect.height == CGFloat(cg.height)
            else { throw RecordingError.invalid }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil,cg.width,cg.height,kCVPixelFormatType_32BGRA,nil,&pixelBuffer) == kCVReturnSuccess,
              let buffer = pixelBuffer, CVPixelBufferLockBaseAddress(buffer,[]) == kCVReturnSuccess else { throw Issue.stale }
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer,[]) }
            guard let ctx = CGContext(data:CVPixelBufferGetBaseAddress(buffer),width:cg.width,height:cg.height,
                                      bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(buffer),
                                      space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:bitmapInfo) else { throw Issue.stale }
            ctx.draw(cg,in:CGRect(origin:.zero,size:crop.rect.size))
        }
        let patch = FacePatch(info:info,buffer:buffer,image:CIImage(cvPixelBuffer:buffer))
        return try patch.measure(buffer,crop:crop,origin:Point(crop.rect.minX,info.size.y-crop.rect.maxY))
    }

    func measure(_ buffer: CVPixelBuffer, crop: FaceCrop, origin: Point) throws -> Observation {
        try extractLandmarks(buffer, size:info.size, patch:self, crop:crop, origin:origin)
    }
}

private func extractEyes(_ buffer: CVPixelBuffer, size: Point, patch: inout FacePatch?, refineIris: Bool) throws -> Observation {
    let source = CIImage(cvPixelBuffer:buffer)
    let factor = min(1.0,640.0/size.x)
    let overview = source.transformed(by:CGAffineTransform(scaleX:factor,y:factor))
    let search = VNDetectFaceRectanglesRequest()
    try VNImageRequestHandler(ciImage:overview,orientation:.up).perform([search])
    guard let faces = search.results, let found = faces.first else { throw Issue.absent }
    guard faces.count == 1 else { throw Issue.multiple }
    guard let crop = FaceCrop(face:found.boundingBox,frame:size) else { throw Issue.small }
    let roi = source.cropped(to:crop.rect).transformed(by:
        CGAffineTransform(translationX:-crop.rect.minX,y:-crop.rect.minY))
    let info = FaceInfo(box:found.boundingBox,size:size,revision:found.requestRevision,
                        roll:found.roll?.doubleValue,yaw:found.yaw?.doubleValue,pitch:found.pitch?.doubleValue)
    let facePatch = FacePatch(info:info,buffer:buffer,image:roi)
    patch = facePatch
    return try extractLandmarks(buffer,size:size,patch:facePatch,crop:crop,origin:.zero,refineIris:refineIris)
}

private func extractLandmarks(_ buffer: CVPixelBuffer, size: Point, patch: FacePatch,
                              crop: FaceCrop, origin: Point, refineIris: Bool = false) throws -> Observation {
    let info = patch.info
    let request = VNDetectFaceLandmarksRequest()
    request.inputFaceObservations = [
        VNFaceObservation(requestRevision:info.revision,boundingBox:crop.localFace,
                          roll:info.roll.map(NSNumber.init(value:)),yaw:info.yaw.map(NSNumber.init(value:)),
                          pitch:info.pitch.map(NSNumber.init(value:)))
    ]
    try VNImageRequestHandler(ciImage:patch.image,orientation:.up).perform([request])
    guard let face = request.results?.first, let marks = face.landmarks else { throw Issue.eyes }
    let fullBox = crop.global(face.boundingBox)
    func points(_ region: VNFaceLandmarkRegion2D?) -> [Point] {
        (region?.normalizedPoints ?? []).map { pixel($0, box: fullBox, frame: size) }
    }
    guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw Issue.stale }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self)
    else { throw Issue.stale }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    let local = Point(Double(CVPixelBufferGetWidth(buffer)),Double(CVPixelBufferGetHeight(buffer)))
    func luminance(_ global: Point) -> Double? {
        let p = global-origin
        guard p.x >= 0, p.y >= 0, p.x < local.x-1, p.y < local.y-1 else { return nil }
        let x = Int(p.x), y = Int(p.y), index = y*stride + 4*x
        let dx = p.x-Double(x), dy = p.y-Double(y)
        func gray(_ i: Int) -> Double {
            0.299*Double(bytes[i+2]) + 0.587*Double(bytes[i+1]) + 0.114*Double(bytes[i])
        }
        let top = (1-dx)*gray(index) + dx*gray(index+4)
        let bottom = (1-dx)*gray(index+stride) + dx*gray(index+stride+4)
        return (1-dy)*top + dy*bottom
    }
    let roll = face.roll?.doubleValue ?? info.roll ?? 0
    let left = try Eye(contour: points(marks.leftEye), pupils: points(marks.leftPupil), roll:roll, refineIris:refineIris, luminance: luminance)
    let right = try Eye(contour: points(marks.rightEye), pupils: points(marks.rightPupil), roll:roll, refineIris:refineIris, luminance: luminance)
    return Observation(left, right, yaw: face.yaw?.doubleValue, pitch: face.pitch?.doubleValue,
                       roll: face.roll?.doubleValue)
}

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "vision.video", qos: .userInitiated)
    private var refineIris = false
    func enableIris(_ enabled: Bool) { queue.async { self.refineIris = enabled } }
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
        var patch: FacePatch?
        do { result = .success(try extractEyes(buffer, size:size, patch:&patch,refineIris:refineIris)) }
        catch { result = .failure(error as? Issue ?? .eyes) }
        var frame = Frame(time: time, size: size, value: result, patch:patch)
        if let data = CMGetAttachment(sample,key:kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                      attachmentModeOut:nil) as? Data,
           data.count == MemoryLayout<simd_float3x3>.size {
            frame.intrinsics = data.withUnsafeBytes { $0.loadUnaligned(as:simd_float3x3.self) }
        }
        DispatchQueue.main.async { sink(frame) }
    }
}
