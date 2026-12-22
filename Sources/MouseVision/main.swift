import AppKit
import AVFoundation
import GazeCore

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let camera = Camera()
    private lazy var desktop = Desktop()
    private var screenFrame: NSRect?
    private var requestingAccess = false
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
        window.title = "Mouse Vision  ·  \(Config.version)"
        window.contentMinSize = NSSize(width:800,height:500)
        window.backgroundColor = .white
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.setFrame(rect, display: true)
        window.delegate = self
        view.key = { [weak self] in self?.key($0) }
        view.painted = { [weak self] in self?.paint($0,$1) }
        view.wantsLayer = true
        desktop.toggle = { [weak self] in self?.toggleDesktop() }
        desktop.show = { [weak self] in self?.showWindow() }
        desktop.lostPermission = { [weak self] in self?.showWindow() }
        view.pointerAction = { [weak self] in self?.toggleDesktop() }
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
            workspace.addObserver(self,selector:#selector(pause),name:event,object:nil)
        }
        workspace.addObserver(self,selector:#selector(appChanged),name:NSWorkspace.didActivateApplicationNotification,object:nil)
        reset()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(pause),
                                                          name: NSWorkspace.willSleepNotification, object: nil)
        timer = Timer.scheduledTimer(withTimeInterval: 1/60.0, repeats: true) { [weak self] _ in self?.tick() }
    }

    @objc private func appChanged() {
        if desktop.active { desktop.invalidateTargets() }
    }

    private func showWindow() {
        if desktop.active { pause() }
        NSApp.unhide(nil)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }

    private func toggleDesktop() {
        if desktop.active { pause(); return }
        guard !requestingAccess, (session.phase == .canvas && !session.testingIcons) || session.canResumePointer,
              let screen, let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return }
        guard AXIsProcessTrusted() else {
            requestingAccess = true
            showWindow()
            let alert = NSAlert()
            alert.messageText = "Разрешите управление курсором"
            alert.informativeText = "В настройках macOS откройте «Конфиденциальность и безопасность» → «Универсальный доступ». Включите Mouse Vision, затем снова включите курсор. Разрешение нужно для перемещения мыши, клика и поиска кнопок. Автоматических кликов нет."
            alert.addButton(withTitle:"Открыть настройки")
            alert.addButton(withTitle:"Отмена")
            if alert.runModal() == .alertFirstButtonReturn {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key:true] as CFDictionary)
                if session.phase == .canvas { pause() }
                NSWorkspace.shared.open(URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            requestingAccess = false
            return
        }
        guard screenFrame == screen.frame else { invalidateGeometry(); showWindow(); return }
        let rect = window.convertToScreen(view.convert(view.bounds,to:nil))
        let bounds = CGDisplayBounds(id.uint32Value)
        let origin = Point(bounds.minX+rect.minX-screen.frame.minX,bounds.minY+screen.frame.maxY-rect.maxY)
        session.drivingPointer = true
        desktop.start(on:bounds,origin:origin)
        if session.phase == .paused { begin(resume:true) }
        guard desktop.active else { return }
        window.orderOut(nil)
        if NSApp.isActive { NSApp.deactivate() }
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if screenFrame != nil && screenFrame != screen?.frame { invalidateGeometry() }
    }

    private func stop() {
        desktop.stop()
        session.drivingPointer = false
        view.closeTests()
        view.recording?.path.end()
        generation += 1
        training?.cancel()
        training = nil
        camera.stop()
        paints.removeAll()
    }

    private func reset() {
        stop()
        format = nil
        screenFrame = nil
        view.headOptics = nil
        openSettings = false
        view.reviewFolder = nil
        view.reviewFit = nil
        view.diagnostic = false
        view.recording = nil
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

    private func reviewLatest(vision: Bool) {
        guard session.phase == .start || session.phase == .review else { return }
        let folder = view.reviewFolder ?? MouseRecording.latest()
        guard let folder else {
            session.fail("Нет локальных записей. Сначала пройдите калибровку мышью.")
            update()
            return
        }
        view.reviewFolder = folder
        view.reviewVision = vision
        view.reviewFit = nil
        session.replaying()
        update()
        let token = generation
        training = Task.detached(priority:.userInitiated) { [weak self] in
            let result = Result { try MouseRecording.fit(folder:folder,vision:vision) }
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, self.session.phase == .replay else { return }
                switch result {
                case .success(let fit):
                    self.view.reviewFit = fit
                    self.session.review()
                case .failure(let error):
                    self.session.fail(error.localizedDescription)
                }
                self.update()
            }
        }
    }

    private func useRecording() {
        guard session.phase == .review, let fit = view.reviewFit else { return }
        guard size == fit.canvas else {
            session.fail("Для этой записи нужен исходный размер окна. Разверните окно и повторите.")
            update()
            return
        }
        begin(resume:true)
    }

    private func startMouse() {
        if session.phase == .start {
            begin(mouse:true)
        } else if session.phase == .canvas {
            view.recording = MouseRecording(size:size)
            session.startMouse()
            update()
        }
    }

    private func finishMouse() {
        guard let recording = view.recording, session.phase == .mouse else { return }
        recording.path.end()
        guard recording.progress.duration >= 20, recording.progress.cells.count >= 7 else {
            recording.note = "Соберите хотя бы 20 секунд и 7 зон, затем нажмите Enter"
            return
        }
        session.fittingMouse()
        update()
        let token = generation
        recording.finish { [weak self] result in
            guard let self, self.generation == token, self.session.phase == .mouseFit else { return }
            switch result {
            case .success(let fit):
                self.session.applyMouse(fit)
                self.view.recording = nil
                self.view.diagnostic = true
            case .failure(let error):
                self.session.startMouse()
                recording.note = error.localizedDescription
            }
            self.update()
        }
    }

    private func begin(resume: Bool = false, mouse: Bool = false) {
        if !resume { reset() }
        if mouse { view.recording = MouseRecording(size:size) }
        guard let screen, screen == window.screen || (desktop.active && screenFrame == screen.frame) else {
            session.fail("Перенесите окно на встроенный дисплей MacBook.")
            update()
            return
        }
        screenFrame = screen.frame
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
        camera.enableIris(session.headEnabled)
        camera.start(onFrame: { [weak self] frame in
            guard let self, token == self.generation else { return }
            if let format = self.format, format != frame.size {
                self.session.fail("Изменился формат камеры. Начните калибровку заново.")
            } else {
                if self.format == nil, let screen = self.screen,
                   let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    let displayWidth = CGDisplayScreenSize(CGDirectDisplayID(number.uint32Value)).width
                    let camera = self.window.convertPoint(fromScreen:NSPoint(x:screen.frame.midX,y:screen.frame.maxY))
                    let local = self.view.convert(camera,from:nil)
                    self.view.headOptics = HeadOptics(frame:frame.size,camera:Point(local.x,local.y),
                        intrinsics:frame.intrinsics,pointsPerMM:screen.frame.width/displayWidth)
                }
                self.format = frame.size
                if self.session.phase == .mouse {
                    if NSEvent.pressedMouseButtons & 2 == 0 { self.view.recording?.path.end() }
                    self.view.recording?.capture(frame)
                } else {
                    self.session.receive(frame.value,time:frame.time,now:clockTime())
                    if self.session.phase == .prepare, let fit = self.view.reviewFit {
                        self.session.applyMouse(fit)
                        self.view.reviewFit = nil
                        self.view.diagnostic = true
                    } else if self.view.recording != nil && self.session.phase == .prepare {
                        self.session.startMouse()
                    }
                }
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
        if desktop.active {
            if session.phase == .canvas { desktop.tick(session.prediction,now:now) }
            else if session.phase != .loading { pause() }
        } else if session.phase.timed || session.phase == .canvas || session.phase == .mouse { view.needsDisplay = true }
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
        desktop.ready = (session.phase == .canvas && !session.testingIcons) || session.canResumePointer
        view.pointerShortcut = desktop.shortcut
        window.title = "Mouse Vision  ·  \(Config.version)"
        requested = 0
        let retryMouse = session.phase == .failure && view.recording != nil
        let retry = { [unowned self] in self.begin(mouse:retryMouse) }
        let cancel = { [unowned self] in self.reset() }
        switch session.phase {
        case .start: view.actions([("Калибровка мышью  ·  M",{ [unowned self] in self.startMouse() }),
                                  ("По мишеням  ·  Enter",retry),
                                  ("Последняя запись  ·  L",{ [unowned self] in self.reviewLatest(vision:false) })])
        case .replay:
            view.actions([])
            window.title += view.reviewVision ? "  ·  Обработка в Vision" : "  ·  Загрузка записи"
        case .review:
            if let fit = view.reviewFit { window.title += "  ·  " + fit.label + "  ·  " + fit.metrics.summary + "   ·   " + fit.metrics.icons }
            view.actions([("Открыть полотно",{ [unowned self] in self.useRecording() }),
                          (view.reviewVision ? "По признакам" : "Проверить Vision",{ [unowned self] in
                              self.reviewLatest(vision:!self.view.reviewVision)
                          }),("На главную",cancel)])
        case .mouse,.mouseFit: view.actions([])
        case .paused:
            view.hint = session.canResumePointer ? "Камера выключена. G — включить курсор, пробел — вернуться на полотно." :
                "Камера выключена. После продолжения снова посмотрите на мишень."
            if view.recording != nil { view.hint = "Камера выключена. Уже записанные кадры сохранены." }
            view.actions([("Продолжить",{ [unowned self] in self.begin(resume:true) }),("Завершить",cancel)])
        case .failure:
            let hidden = desktop.active || !window.isVisible
            stop()
            if hidden { showWindow() }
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
        session.pause(preserveCanvas:requestingAccess)
        stop()
        update()
    }

    private func key(_ code: UInt16) {
        defer { camera.enableIris(session.phase == .canvas && (session.headEnabled || session.collectingHead)) }
        if session.phase == .canvas && view.testKey(code,now:clockTime()) {
            desktop.ready = !session.testingIcons
            view.pointerShortcut = desktop.shortcut
            return
        }
        switch code {
        case 36, 76:
            if session.phase == .start { begin() }
            else if session.phase == .review { useRecording() }
            else if session.phase == .mouse { finishMouse() }
            else { session.confirm(at:clockTime()); update() }
        case 5: toggleDesktop()
        case 37 where session.phase == .start: reviewLatest(vision:false)
        case 46: startMouse()
        case 3 where session.phase == .canvas || session.phase == .mouse || session.phase == .start:
            if FileManager.default.fileExists(atPath:MouseRecording.root.path) {
                NSWorkspace.shared.open(MouseRecording.root)
            }
        case 11 where session.phase == .canvas || session.phase.timed:
            session.toggleTemplate()
        case 9 where session.phase.timed: view.showPreview.toggle()
        case 1 where session.phase == .eyelids: session.beginTraining(); update()
        case 1 where session.phase == .correct: session.skipCorrection(); update()
        case 53: reset()
        case 49 where session.phase.active || session.phase == .paused: session.phase == .paused ? begin(resume:true) : pause()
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
        guard !desktop.active && !requestingAccess else { return }
        // A system permission sheet may take focus before the camera has started.
        if session.phase != .loading || requested > 0 { pause() }
    }
    func windowWillClose(_ notification: Notification) { stop(); NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) { timer?.invalidate(); stop() }
}

if CommandLine.arguments.contains("--replay") {
    do { exit(try MouseRecording.runReplay(CommandLine.arguments)) }
    catch { print(error.localizedDescription); exit(2) }
}
let application = NSApplication.shared
application.setActivationPolicy(.regular)
let delegate = App()
application.delegate = delegate
application.run()
