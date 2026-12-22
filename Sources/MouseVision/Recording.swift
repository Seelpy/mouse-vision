import Foundation
import CoreImage
import ImageIO
import GazeCore

enum RecordingError: String, LocalizedError {
    case space = "Мало места. Запись остановлена"
    case limit = "Достигнут лимит записи 400 МБ"
    case write = "Не удалось сохранить кадр"
    case invalid = "Запись повреждена или у неё другая версия"
    case sparse = "Нужно больше данных. Медленно пройдите по всем зонам ещё раз"
    var errorDescription: String? { rawValue }
}

// One atomic, versioned record per exposure. A truncated run can be read
// without a footer. The full camera frame never goes to disk.
struct RecordedFrame: Codable {
    let schema: Int
    let version: String
    let canvas: Point
    let sample: MouseSample
    let face: FaceInfo?
    let jpeg: Data?

    func replay(vision: Bool) throws -> MouseSample {
        guard schema == 1, (face == nil) == (jpeg == nil),
              canvas.min() > 0, canvas.x.isFinite, canvas.y.isFinite else { throw RecordingError.invalid }
        if vision, let jpeg, let face {
            let value: Result<Observation,Issue>
            do { value = .success(try FacePatch.replay(info:face,jpeg:jpeg)) }
            catch let reason as Issue { value = .failure(reason) }
            return MouseSample(time:sample.time,stroke:sample.stroke,cursor:sample.cursor,value:value)
        }
        if vision && sample.observation != nil {
            return MouseSample(time:sample.time,stroke:sample.stroke,cursor:sample.cursor,value:.failure(.eyes))
        }
        if let o = sample.observation {
            guard o.angles.count == 3, o.features[.image]?.count == 120,
                  o.features.allSatisfy({ mode,values in
                      let counts: [Mode:Int] = [.geometry:5,.linear:2,.image:120,.combined:122]
                      return values.count == counts[mode] && values.allSatisfy { $0.isFinite }
                  }) else { throw RecordingError.invalid }
        }
        return sample
    }
}

final class MouseRecording {
    static var root: URL {
        FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appendingPathComponent("Mouse Vision/Recordings",isDirectory:true)
    }
    static func latest(in directory: URL = root) -> URL? {
        let manager = FileManager.default
        let paths = (try? manager.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,
                                                      options:.skipsHiddenFiles)) ?? []
        return paths.sorted { $0.lastPathComponent > $1.lastPathComponent }.first {
            manager.fileExists(atPath:$0.appendingPathComponent("00000000.mvframe").path)
        }
    }
    let folder: URL
    let size: Point
    var path = CursorPath()
    private(set) var progress = MouseProgress()
    private(set) var saved = 0
    private(set) var warning = ""
    var note = ""
    private var missing = 0
    private(set) var signalWarning = ""
    private let queue = DispatchQueue(label:"vision.record",qos:.userInitiated)
    private let slots = DispatchSemaphore(value:3)
    private var first: Double?
    private var last = -Double.infinity
    // Access only on queue.
    private var bytes = 0, written = 0
    private var stopped = false

    init(size: Point, root: URL = MouseRecording.root) {
        self.size = size
        folder = root.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)",isDirectory:true)
    }

    func capture(_ frame: Frame) {
        guard warning.isEmpty, frame.time.isFinite, frame.time-last >= 1.0/15-0.001,
              let cursor = path.position(at:frame.time), slots.wait(timeout:.now()) == .success else { return }
        if first == nil { first = frame.time }
        last = frame.time
        let sample = MouseSample(time:frame.time-first!,stroke:path.stroke,cursor:cursor,value:frame.value)
        let patch = frame.patch.flatMap { candidate -> FacePatch? in
            guard let crop = FaceCrop(face:candidate.info.box,frame:candidate.info.size),
                  crop.rect.width < frame.size.x || crop.rect.height < frame.size.y else { return nil }
            return candidate
        }
        queue.async {
            defer { self.slots.signal() }
            guard !self.stopped else { return }
            do {
                try autoreleasepool { try self.append(sample,patch:patch) }
                DispatchQueue.main.async {
                    self.saved += 1
                    self.progress.add(sample)
                    self.missing = sample.observation == nil ? self.missing+1 : 0
                    self.signalWarning = self.missing >= 8 ? (sample.issue?.rawValue ?? "") : ""
                }
            } catch {
                self.stopped = true
                fputs("Mouse Vision recording: \(error)\n",stderr)
                let message = (error as? RecordingError ?? .write).rawValue
                DispatchQueue.main.async { self.warning = message; self.path.end() }
            }
        }
    }

    private func append(_ sample: MouseSample, patch: FacePatch?) throws {
        if written == 0 {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,
                                                   attributes:[.posixPermissions:0o700])
            var url = folder, flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try url.setResourceValues(flags)
        }
        if written % 15 == 0 {
            let space = try folder.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
            if let space, space < 536870912 { throw RecordingError.space }
        }
        var jpeg: Data?
        if let patch {
            let data = NSMutableData()
            guard let cg = patch.croppedImage() else {
                throw RecordingError.write
            }
            guard let dest = CGImageDestinationCreateWithData(data,"public.jpeg" as CFString,1,nil)
                else { throw RecordingError.write }
            CGImageDestinationAddImage(dest,cg,[kCGImageDestinationLossyCompressionQuality:0.9] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw RecordingError.write }
            jpeg = data as Data
        }
        let record = RecordedFrame(schema:1,version:Config.version,canvas:size,sample:sample,face:patch?.info,jpeg:jpeg)
        let data = try PropertyListEncoder().encode(record)
        guard bytes+data.count <= 400_000_000 else { throw RecordingError.limit }
        let file = folder.appendingPathComponent(String(format:"%08d.mvframe",written))
        try data.write(to:file,options:.atomic)
        written += 1
        bytes += data.count
    }

    func finish(_ complete: @escaping (Result<MouseFit,Error>)->Void) {
        path.end()
        queue.async {
            let result = Result {
                let fit = try Self.fit(folder:self.folder,vision:false)
                try Self.writeBaseline(fit,folder:self.folder,vision:false)
                return fit
            }
            DispatchQueue.main.async { complete(result) }
        }
    }

    static func fit(folder: URL, vision: Bool, neural: Bool = true, stress: Bool = false) throws -> MouseFit {
        let files = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
            .filter { $0.pathExtension == "mvframe" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var rows = [MouseSample](), size: Point?
        var images = 0
        for file in files {
            try Task.checkCancellation()
            try autoreleasepool {
                let record = try PropertyListDecoder().decode(RecordedFrame.self,from:Data(contentsOf:file))
                if size == nil { size = record.canvas }
                guard record.canvas == size, record.sample.time > (rows.last?.time ?? -.infinity)
                    else { throw RecordingError.invalid }
                if record.jpeg != nil { images += 1 }

                rows.append(try record.replay(vision:vision))
            }
        }
        guard !vision || images > 0, let size, let fit = MouseCalibration.fit(rows,size:size,neural:neural,stress:stress)
            else { throw RecordingError.sparse }
        return fit
    }

    static func baseline(_ folder: URL, vision: Bool) -> URL {
        folder.appendingPathComponent(vision ? "vision-baseline.json" : "baseline.json")
    }

    static func writeBaseline(_ fit: MouseFit, folder: URL, vision: Bool) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        try encoder.encode(fit.metrics).write(to:baseline(folder,vision:vision),options:.atomic)
    }

    static func runReplay(_ args: [String]) throws -> Int32 {
        guard let i = args.firstIndex(of:"--replay"), i+1 < args.count else { throw RecordingError.invalid }
        let folder = URL(fileURLWithPath:args[i+1],isDirectory:true)
        let vision = args.contains("--vision")
        let result = try fit(folder:folder,vision:vision,neural:!args.contains("--ridge"),
                             stress:args.contains("--lens-stress"))
        print(result.metrics.summary,"·",result.label,"·",Int(result.lag*1000),"мс")
        print("Прогнозов",result.metrics.predicted,"из",result.metrics.count)
        // Preserve the stricter contract for existing scripts.
        let strict = args.contains("--require-99")
        let percent = strict ? 99 : IconTrial.goalPercent
        print(result.metrics.iconSummary(percent:percent))
        if let nearest = result.metrics.nearestCell, let top = result.metrics.topNine {
            print("Сетка 10 × 10   ·   Ячейка курсора первая",nearest,"из",result.metrics.count,
                  "·   В девятке",top,"из",result.metrics.count,"·   Второй шаг не оценён")
        }
        if strict || args.contains("--require-95") {
            return IconTrial.meetsGoal(hits:result.metrics.iconHits ?? 0,
                                       attempts:result.metrics.count,percent:percent) ? 0 : 3
        }
        if args.contains("--evaluate") { return 0 }
        let file = baseline(folder,vision:vision)
        if args.contains("--baseline") {
            guard !FileManager.default.fileExists(atPath:file.path) else {
                print("Эталон уже существует. Сохраните его отдельно перед заменой.")
                return 2
            }
            try writeBaseline(result,folder:folder,vision:vision)
            print("Эталон сохранён",file.path)
            return 0
        }
        guard FileManager.default.fileExists(atPath:file.path) else {
            print("Нет эталона для сравнения. Добавьте --baseline для первого прогона.")
            return 2
        }
        let prior = try JSONDecoder().decode(MouseMetrics.self,from:Data(contentsOf:file))
        print("Эталон",prior.summary)
        return result.metrics.regressed(from:prior) ? 1 : 0
    }
}
