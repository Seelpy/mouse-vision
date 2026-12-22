import AppKit
import ApplicationServices
import Carbon.HIToolbox
import GazeCore
import simd

// Hit-test the visible layer only. Do not fetch text, window titles, URLs or values of controls.
private enum NearbyControls {
    private static let roles: [String:Double] = [
        "AXButton":4, "AXCheckBox":4, "AXRadioButton":4, "AXPopUpButton":3,
        "AXMenuButton":3, "AXMenuItem":2, "AXMenuBarItem":2, "AXLink":1,
        "AXTextField":0, "AXComboBox":1, "AXTab":3, "AXDockItem":4,
        "AXDisclosureTriangle":2, "AXSwitch":4, "AXIncrementor":2
    ]
    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element,key as CFString,&value) == .success else { return nil }
        return value
    }
    private static func target(_ system: AXUIElement, _ p: Point) -> PointerTarget? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system,Float(p.x),Float(p.y),&hit) == .success,
              var item = hit else { return nil }
        for _ in 0..<4 {
            AXUIElementSetMessagingTimeout(item,0.025)
            guard let role = attribute(item,kAXRoleAttribute) as? String else { return nil }
            if let weight = roles[role] {
                guard (attribute(item,kAXEnabledAttribute) as? Bool) != false,
                      !["AXCloseButton","AXMinimizeButton","AXZoomButton","AXFullScreenButton"].contains(
                        attribute(item,kAXSubroleAttribute) as? String ?? ""),
                      let position = attribute(item,kAXPositionAttribute),
                      let size = attribute(item,kAXSizeAttribute),
                      CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
                else { return nil }
                var origin = CGPoint.zero, extent = CGSize.zero
                guard AXValueGetValue(position as! AXValue,.cgPoint,&origin),
                      AXValueGetValue(size as! AXValue,.cgSize,&extent),
                      (6...480).contains(extent.width), (6...110).contains(extent.height) else { return nil }
                let rect = CGRect(origin:origin,size:extent)
                return rect.contains(CGPoint(x:p.x,y:p.y)) ? PointerTarget(rect,priority:weight) : nil
            }
            guard !["AXWindow","AXApplication","AXWebArea","AXScrollArea"].contains(role),
                  let parent = attribute(item,kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            item = parent as! AXUIElement
        }
        return nil
    }
    static func scan(_ point: Point, screen: CGRect) -> [PointerTarget] {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system,0.025)
        let start = clockTime()
        var results = [PointerTarget]()
        let offsets: [Point] = [.zero,[20,0],[-20,0],[0,20],[0,-20],[20,20],
                                [-20,-20],[20,-20],[-20,20],[40,0],[-40,0],[0,40],[0,-40]]
        for offset in offsets {
            if clockTime()-start > 0.075 { break }
            let p = point+offset
            guard screen.contains(CGPoint(x:p.x,y:p.y)), let t = target(system,p),
                  !results.contains(t) else { continue }
            // Avoid pulling through floating windows or clipped scroll views.
            if t.rect.contains(CGPoint(x:point.x,y:point.y)) && offset != .zero { continue }
            let landing = Point(t.rect.midX,t.rect.midY)
            guard target(system,landing) == t else { continue }
            results.append(t)
        }
        return results
    }
}

// Carbon registers just these combinations. No global keyboard event monitor.
private final class Shortcuts {
    var press: (UInt32)->Void = { _ in }
    private var handler: EventHandlerRef?
    private var toggle, click: EventHotKeyRef?
    private var held = Set<UInt32>()
    private let signature: OSType = 0x4D56504C
    init() {
        var spec = [kEventHotKeyPressed,kEventHotKeyReleased].map {
            EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32($0))
        }
        InstallEventHandler(GetApplicationEventTarget(),{ _,event,context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let owner = Unmanaged<Shortcuts>.fromOpaque(context).takeUnretainedValue()
            var id = EventHotKeyID()
            guard GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),
                                    nil,MemoryLayout<EventHotKeyID>.size,nil,&id) == noErr,
                  id.signature == owner.signature else { return OSStatus(eventNotHandledErr) }
            if GetEventKind(event) == UInt32(kEventHotKeyReleased) { owner.held.remove(id.id) }
            else if owner.held.insert(id.id).inserted { owner.press(id.id) }
            return noErr
        },2,&spec,Unmanaged.passUnretained(self).toOpaque(),&handler)
    }
    private func register(_ key: Int,_ id: UInt32)->EventHotKeyRef? {
        var ref: EventHotKeyRef?
        guard handler != nil, RegisterEventHotKey(UInt32(key),UInt32(controlKey | optionKey),
                    EventHotKeyID(signature:signature,id:id),GetApplicationEventTarget(),0,&ref) == noErr
        else { return nil }
        return ref
    }
    func configure(ready: Bool, active: Bool) {
        if ready && toggle == nil { toggle = register(kVK_ANSI_G,1) }
        if active && click == nil { click = register(kVK_ANSI_J,2) }
        if !active, let click { UnregisterEventHotKey(click); self.click = nil; held.remove(2) }
        if !ready, let toggle { UnregisterEventHotKey(toggle); self.toggle = nil; held.remove(1) }
    }
    var canToggle: Bool { toggle != nil }
    var canClick: Bool { click != nil }
    deinit {
        configure(ready:false,active:false)
        if let handler { RemoveEventHandler(handler) }
    }
}

final class Desktop: NSObject, NSMenuDelegate {
    private let queue = DispatchQueue(label:"vision.controls",qos:.userInitiated)
    private let keys = Shortcuts()
    private let item = NSStatusBar.system.statusItem(withLength:NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let toggleItem = NSMenuItem(), magnetItem = NSMenuItem(), clickItem = NSMenuItem()
    private var output = PointerOutput()
    private var activity: NSObjectProtocol?
    private var targets = [PointerTarget]()
    private var busy = false, trackingMenu = false
    private var lastResult = -1.0, lastScan = -1.0, epoch = 0
    private var screen = CGRect.zero, origin = Point.zero
    private(set) var active = false
    private var enabled = true
    var toggle: ()->Void = {}
    var show: ()->Void = {}
    var lostPermission: ()->Void = {}
    var ready = false { didSet { if ready != oldValue { refresh() } } }
    var shortcut: Bool { keys.canToggle }
    override init() {
        super.init()
        keys.press = { [weak self] id in
            guard let self else { return }
            if id == 1 { self.switchMode() } else if id == 2 { self.click() }
        }
        menu.delegate = self
        menu.autoenablesItems = false
        toggleItem.target = self
        toggleItem.action = #selector(switchMode)
        menu.addItem(toggleItem)
        magnetItem.title = "Притягивать к кнопкам и ссылкам"
        magnetItem.target = self
        magnetItem.action = #selector(changeMagnet)
        menu.addItem(magnetItem)
        clickItem.isEnabled = false
        menu.addItem(clickItem)
        menu.addItem(.separator())
        menu.addItem(withTitle:"Открыть Mouse Vision",action:#selector(openWindow),keyEquivalent:"").target = self
        menu.addItem(withTitle:"Завершить Mouse Vision",action:#selector(NSApp.terminate(_:)),keyEquivalent:"").target = NSApp
        item.menu = menu
        refresh()
    }
    func menuWillOpen(_ menu: NSMenu) { trackingMenu = true; reset() }
    func menuDidClose(_ menu: NSMenu) { trackingMenu = false; output.pilot.yieldToHand(until:clockTime()+0.65) }
    @objc private func switchMode() {
        if active || ready { toggle() } else { show() }
    }
    @objc private func openWindow() { show() }
    @objc private func changeMagnet() {
        enabled.toggle()
        UserDefaults.standard.set(!enabled,forKey:"disableMagnet")
        reset()
        refresh()
    }
    private func refresh() {
        keys.configure(ready:ready || active,active:active)
        enabled = !UserDefaults.standard.bool(forKey:"disableMagnet")
        item.button?.image = NSImage(systemSymbolName:active ? "eye.fill" : "eye.slash",
                                    accessibilityDescription:active ? "Управление включено" : "Управление выключено")
        let title = active ? "Выключить курсор и камеру" : (ready ? "Включить курсор" : "Перейти к калибровке")
        toggleItem.title = title + (keys.canToggle ? "    ⌃⌥G" : "")
        item.button?.toolTip = "Mouse Vision · " + toggleItem.title
        magnetItem.state = enabled ? .on : .off
        clickItem.title = active ? (keys.canClick ? "Левый клик    ⌃⌥J" : "Клик трекпадом · ⌃⌥J занято") :
            (ready && !keys.canToggle ? "⌃⌥G занято · используйте меню" : "Автоматических кликов нет")
    }
    private func reset() {
        epoch += 1
        targets = []
        lastScan = -1
        output = PointerOutput()
    }
    func start(on screen: CGRect, origin: Point) {
        self.screen = screen
        self.origin = origin
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options:.userInitiatedAllowingIdleSystemSleep,
                                                             reason:"Управление курсором взглядом")
        }
        active = true
        reset()
        refresh()
        output.pilot.yieldToHand(until:clockTime()+0.5)
    }
    func stop() {
        active = false
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        reset()
        refresh()
    }
    func invalidateTargets() { reset(); output.pilot.yieldToHand(until:clockTime()+0.45) }
    private func scan(_ point: Point, at now: Double) {
        guard enabled, !busy, now-lastScan >= 0.10 else { return }
        busy = true
        lastScan = now
        let token = epoch, bounds = screen
        queue.async { [weak self] in
            let result = NearbyControls.scan(point,screen:bounds)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                guard self.active, self.epoch == token, clockTime()-now < 0.25 else { return }
                self.lastResult = now
                self.targets = result
            }
        }
    }
    private var at: Point? { CGEvent(source:nil).map { Point($0.location.x,$0.location.y) } }
    func tick(_ estimate: (Double,Point)?, now: Double) {
        guard active && !trackingMenu else { return }
        guard AXIsProcessTrusted() else { lostPermission(); return }
        guard let cursor = at else { output = PointerOutput(); return }
        var gaze: (Double,Point)?
        if let (stamp,p) = estimate, stamp <= now, now-stamp <= Config.maxAge {
            let q = origin+p
            if screen.contains(CGPoint(x:q.x,y:q.y)) {
                gaze = (stamp,q)
                scan(q,at:now)
            }
        }
        let pressed = NSEvent.pressedMouseButtons != 0
        output.update(gaze,now:now,cursor:cursor,pressed:pressed,screen:screen,
                      targets:enabled && now-lastResult < 0.26 ? targets : []) { $0.post(tap:.cghidEventTap) }
    }
    private func click() {
        let now = clockTime()
        guard active, !trackingMenu, AXIsProcessTrusted(), let p = at else { return }
        if output.click(now:now,cursor:p,pressed:NSEvent.pressedMouseButtons != 0,
                        send:{ $0.post(tap:.cghidEventTap) }) {
            reset()
            output.pilot.yieldToHand(until:now+0.6)
        }
    }
}

// Test the real event construction with a local sink instead of posting to the desktop.
struct PointerOutput {
    var pilot = PointerPilot()
    private var sent: Point?
    private var lastGood: Double?

    mutating func update(_ gaze: (Double,Point)?, now: Double, cursor: Point, pressed: Bool,
                         screen: CGRect, targets: [PointerTarget], send: (CGEvent)->Void) {
        lastGood = nil
        if let dest = pilot.step(gaze,now:now,cursor:cursor,pressed:pressed,screen:screen,targets:targets) {
            let pt = CGPoint(x:dest.x,y:dest.y)
            guard let move = CGEvent(mouseEventSource:nil,mouseType:.mouseMoved,mouseCursorPosition:pt,mouseButton:.left) else { return }
            send(move)
            sent = dest
        }
        if pilot.tracking, let gaze, !pressed {
            if sent == nil { sent = cursor }
            if let sent, distance(sent,cursor) <= 3 { lastGood = gaze.0 }
        } else { sent = nil }
    }

    mutating func click(now: Double, cursor p: Point, pressed: Bool, send: (CGEvent)->Void) -> Bool {
        guard pilot.tracking, let lastGood, now >= lastGood, now-lastGood <= Config.maxAge,
              !pressed, let sent, distance(p,sent) <= 3,
              let down = CGEvent(mouseEventSource:nil,mouseType:.leftMouseDown,
                                 mouseCursorPosition:CGPoint(x:p.x,y:p.y),mouseButton:.left),
              let up = CGEvent(mouseEventSource:nil,mouseType:.leftMouseUp,
                               mouseCursorPosition:CGPoint(x:p.x,y:p.y),mouseButton:.left) else { return false }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.mouseEventClickState,value:1)
        up.setIntegerValueField(.mouseEventClickState,value:1)
        send(down)
        send(up)
        self.lastGood = nil
        return true
    }
}
