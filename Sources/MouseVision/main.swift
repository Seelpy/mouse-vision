import AppKit
import AVFoundation
import GazeCore

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let camera = Camera()
    private let view = Canvas()
    private var window: NSWindow!
    private var session: Session { view.session }
    private var timer: Timer?
    private var generation = 0
    private var training: Task<Void,Never>?
    private var requested = 0.0, format: Point?
    private var displayed: Phase?
    private var openSettings = false
    private var paints: [(Double,Double)] = []
    private var liveStart = 0.0
    private var size: Point { Point(view.bounds.width, view.bounds.height) }
    private var screen: NSScreen? {
        NSScreen.screens.first {
            guard let number = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu(), appItem = NSMenuItem(), submenu = NSMenu()
        submenu.addItem(withTitle: "Завершить Mouse Vision", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = submenu
        menu.addItem(appItem)
        NSApp.mainMenu = menu
        let style: NSWindow.StyleMask = [.titled,.closable,.miniaturizable,.resizable]
        let rect = (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:960,height:600)
        window = NSWindow(contentRect: NSWindow.contentRect(forFrameRect: rect, styleMask: style),
                          styleMask: style, backing: .buffered, defer: false)
        window.title = "Mouse Vision  ·  0.4"
        window.contentMinSize = NSSize(width:800,height:500)
        window.backgroundColor = .white
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrame(rect, display: true)
        window.delegate = self
        view.key = { [weak self] in self?.key($0) }
        view.painted = { [weak self] in self?.paint($0,$1) }
        view.wantsLayer = true
        reset()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(pause),
                                                          name: NSWorkspace.willSleepNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 1/60.0, repeats: true) { [weak self] _ in self?.tick() }
    }

    private func stop() {
        generation += 1
        training?.cancel()
        training = nil
        camera.stop()
        paints.removeAll()
    }

    private func reset() {
        stop()
        format = nil
        openSettings = false
        view.diagnostic = false
        view.session = Session(size: size)
        view.session.fitRequest = { [weak self] data in self?.fit(data) }
        displayed = nil
        update()
    }

    private func fit(_ sets: [Mode:[Fixation]]) {
        let token = generation, dimensions = size
        training = Task.detached(priority: .userInitiated) { [weak self] in
            let model = Model.select(sets,size: dimensions)
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.session.trained(model)
                self.update()
            }
        }
    }

    private func begin(resume: Bool = false) {
        if !resume { reset() }
        guard let screen, screen == window.screen else {
            session.fail("Перенесите окно на встроенный дисплей MacBook.")
            update()
            return
        }
        session.loading()
        update()
        let token = generation
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: connect(token)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [weak self] in
                    guard let self, token == self.generation else { return }
                    if granted { self.connect(token) } else { self.denied() }
                }
            }
        default: denied()
        }
    }

    private func denied() {
        openSettings = true
        session.fail("Разрешите Mouse Vision доступ к камере в настройках конфиденциальности macOS.")
        update()
    }

    private func connect(_ token: Int) {
        requested = clockTime()
        camera.start(onFrame: { [weak self] frame in
            guard let self, token == self.generation else { return }
            if let format = self.format, format != frame.size {
                self.session.fail("Изменился формат камеры. Начните калибровку заново.")
            } else {
                self.format = frame.size
                self.session.receive(frame.value, time:frame.time, now:clockTime())
            }
            self.update()
        }, failed: { [weak self] reason in
            guard let self, token == self.generation else { return }
            self.session.fail(reason)
            self.update()
        })
    }

    private func tick() {
        guard session.phase.active else { return }
        let now = clockTime()
        if session.phase == .loading, requested > 0, now-requested > 8 {
            session.fail("Нет ответа от камеры. Закройте другие программы с видео и повторите.")
        } else { session.tick(now) }
        update()
        if session.phase.timed || session.phase == .canvas { view.needsDisplay = true }
    }

    private func paint(_ stamp: Double, _ now: Double) {
        guard stamp != paints.last?.0 else { return }
        paints.append((stamp,1000*max(0,now-stamp)))
        paints.removeAll { now-$0.0 > 30 }
        let seconds = min(30,max(1,now-liveStart))
        let p95 = quantile(paints.map { $0.1 },0.95)
        let resolution = format.map { "\(Int($0.x))×\(Int($0.y))" } ?? ""
        view.performance = String(format: "%.1f Гц    P95 %.0f мс    за %.0f с    ", Double(paints.count)/seconds,p95,seconds)+resolution
    }

    private func update() {
        guard session.phase != displayed else { return }
        displayed = session.phase
        requested = 0
        let retry = { [unowned self] in self.begin() }
        let cancel = { [unowned self] in self.reset() }
        switch session.phase {
        case .start: view.actions([("Начать",retry)])
        case .paused:
            view.hint = "Камера выключена. После продолжения снова посмотрите на мишень."
            view.actions([("Продолжить",{ [unowned self] in self.begin(resume:true) }),("Завершить",cancel)])
        case .failure:
            stop()
            view.hint = session.message
            if openSettings {
                view.actions([("Настройки камеры",{
                    NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
                }),("Повторить",retry)])
            } else { view.actions([("Повторить",retry),("На главную",cancel)]) }
        case .result:
            let passed = session.report?.passed == true
            view.actions([(passed ? "Открыть полотно" : "Диагностический режим", { [unowned self] in
                self.view.diagnostic = !passed
                self.session.canvas()
                self.update()
            }),("Повторить проверку",{ [unowned self] in self.session.validate(); self.update() }),
            ("Новая калибровка",retry)])
        case .canvas:
            paints.removeAll()
            liveStart = clockTime()
            view.performance = "Собираем измерения…"
            view.actions([])
        default:
            view.hint = session.phase == .loading ? "Разрешите доступ к камере, если macOS попросит." :
                "Сравниваем точность на 16 мишенях."
            view.actions([])
        }
    }

    @objc private func pause() {
        guard session.phase.active else { return }
        stop()
        session.pause()
        update()
    }

    private func key(_ code: UInt16) {
        switch code {
        case 36, 76:
            if session.phase == .start { begin() }
            else { session.confirm(at:clockTime()); update() }
        case 11 where session.phase == .canvas || session.phase.timed:
            session.toggleTemplate()
        case 9 where session.phase.timed: view.showPreview.toggle()
        case 1 where session.phase == .eyelids: session.beginTraining(); update()
        case 1 where session.phase == .correct: session.skipCorrection(); update()
        case 53: reset()
        case 49: session.phase == .paused ? begin(resume:true) : pause()
        case 15 where session.phase != .start: begin()
        case 8 where session.phase == .canvas: session.correct(); update()
        case 2 where session.phase == .canvas: view.diagnostic.toggle()
        default: break
        }
    }

    private func invalidateGeometry() {
        if session.phase != .start && session.phase != .failure {
            reset()
            session.fail("Положение полотна изменилось. Нужна новая калибровка.")
            update()
        }
    }
    func windowWillStartLiveResize(_ notification: Notification) { invalidateGeometry() }
    func windowDidResize(_ notification: Notification) { invalidateGeometry() }
    func windowDidMove(_ notification: Notification) { invalidateGeometry() }
    func windowDidChangeScreen(_ notification: Notification) { invalidateGeometry() }
    func windowWillMiniaturize(_ notification: Notification) { pause() }
    func applicationDidResignActive(_ notification: Notification) {
        // A system permission sheet may take focus before the camera has started.
        if session.phase != .loading || requested > 0 { pause() }
    }
    func windowWillClose(_ notification: Notification) { stop(); NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { timer?.invalidate(); stop() }
}

let application = NSApplication.shared
application.setActivationPolicy(.regular)
let delegate = App()
application.delegate = delegate
application.run()
