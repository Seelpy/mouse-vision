import AppKit
import GazeCore
import simd

private let blue = NSColor(srgbRed: 36/255, green: 114/255, blue: 232/255, alpha: 1)
private let ink = NSColor(srgbRed: 0.065, green: 0.13, blue: 0.235, alpha: 1)
private let slate = NSColor(srgbRed: 0.32, green: 0.39, blue: 0.49, alpha: 1)
private let pale = NSColor(srgbRed: 0.944, green: 0.964, blue: 0.991, alpha: 1)

private final class ActionButton: NSButton {
    var primary = true
    var callback: (() -> Void)?
    @objc func performAction() { callback?() }
    override func draw(_ dirtyRect: NSRect) {
        (primary ? blue : pale).withAlphaComponent(isHighlighted ? 0.72 : 1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
        let attributes: [NSAttributedString.Key:Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: primary ? NSColor.white : ink
        ]
        let size = title.size(withAttributes: attributes)
        title.draw(at: NSPoint(x: (bounds.width-size.width)/2, y: (bounds.height-size.height)/2),
                   withAttributes: attributes)
    }
}

final class Canvas: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    var key: (UInt16) -> Void = { _ in }
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { super.keyDown(with: event) }
        else if !event.isARepeat { key(event.keyCode) }
    }
    var pointerAction: () -> Void = {}
    var pointerShortcut = false
    private var pointerButton: CGRect { CGRect(x:bounds.maxX-234,y:18,width:216,height:40) }
    override func mouseDown(with event: NSEvent) {
        if session.phase == .canvas && !session.testingIcons &&
            pointerButton.contains(convert(event.locationInWindow,from:nil)) {
            pointerAction()
        } else { super.mouseDown(with:event) }
    }
    var headOptics: HeadOptics?
    private var showHeadPreview = false
    var headTrial: HeadTrial? { didSet {
        session.collectingHead = headTrial?.target != nil
        updateTestMode()
    } }
    var lensTrial: LensTrial? { didSet { updateTestMode() } }
    var icons: IconTrial? { didSet { updateTestMode() } }
    var focus: FocusTrial? { didSet { updateTestMode() } }
    var choice: ChoiceTrial? { didSet { updateTestMode() } }

    private func updateTestMode() {
        session.testingIcons = headTrial != nil || lensTrial != nil || icons != nil || focus != nil || choice != nil
    }

    func closeTests() {
        headTrial = nil
        lensTrial = nil
        icons = nil
        focus = nil
        choice = nil
    }

    func testKey(_ code: UInt16, now: Double) -> Bool {
        guard code != 49 else { return false }
        let active = headTrial?.target != nil || lensTrial?.target != nil || icons?.target != nil || choice?.target != nil || focus?.target != nil
        if !session.testingIcons && code == 51 && session.headEnabled {
            session.disableHead()
            needsDisplay = true
            return true
        }
        if !active && [4,34,40,6,35].contains(code) {
            closeTests()
            if code == 4, let optics = headOptics {
                showHeadPreview = false
                headTrial = HeadTrial(size:session.size,optics:optics)
            }
            if code == 35 { lensTrial = LensTrial(size:session.size) }
            if code == 34 { icons = IconTrial(size:session.size) }
            if code == 40 { focus = FocusTrial(size:session.size) }
            if code == 6 { choice = ChoiceTrial(size:session.size) }
        } else if session.testingIcons {
            switch code {
            case 53: closeTests()
            case 36,76:
                headTrial?.confirm(in:session,now:now)
                if headTrial?.target == nil { session.collectingHead = false }
                lensTrial?.paint(session.prediction,now:now)
                lensTrial?.confirm(now:now)
                icons?.confirm(session.prediction,now:now)
                focus?.paint(session.basePrediction,now:now)
                focus?.confirm(in:session,now:now)
                choice?.paint(session.prediction,now:now)
                choice?.confirm(now:now)
            case 48:
                choice?.nextPage()
                lensTrial?.resetZoom()
            case 9 where headTrial?.target != nil && headTrial?.checking == false:
                showHeadPreview.toggle()
            case 51 where headTrial != nil && session.headEnabled:
                session.disableHead()
                closeTests()
            case 1:
                headTrial?.skip(in:session)
                if headTrial?.target == nil { session.collectingHead = false }
                choice?.confirm(now:now,skip:true)
                lensTrial?.confirm(now:now,skip:true)
            default: break
            }
        } else { return false }
        needsDisplay = true
        return true
    }

    private func drawHead(_ trial: HeadTrial, _ now: Double) {
        if let point = trial.target {
            trial.paint(session,now:now)
            let label = trial.checking ? "ПРОВЕРКА   \(trial.index-8) ИЗ 3" : "НАСТРОЙКА   \(trial.index+1) ИЗ 9"
            let top = point.y >= mid
            let y = top ? 20.0 : bounds.height-132
            text("\(label)     /     ШАГ   \(trial.motion+1) ИЗ 7",y,13,blue,.bold)
            text(trial.instruction,y+24,22,ink,.semibold)
            let color: NSColor = trial.ready ? .systemGreen : blue
            text(trial.hint.isEmpty ? "Не отводите взгляд от точки" : trial.hint,
                 y+58,16,trial.ready ? color : slate,.medium)
            let skip = !trial.checking && trial.motion > 0 ? "S  Пропустить движение      " : ""
            let preview = trial.checking ? "" : "V  Прогноз      "
            text("\(preview)\(skip)Esc  Выйти      ·      Без записи фото",y+87,13,slate)
            if !trial.checking, showHeadPreview, let gaze = session.prediction?.1 {
                dot(gaze,7,.clear,.systemOrange)
            }
            dot(point,28,color.withAlphaComponent(0.10))
            dot(point,20,.white,color.withAlphaComponent(0.3))
            if trial.progress > 0 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter:NSPoint(x:point.x,y:point.y),radius:20,startAngle:-90,
                              endAngle:-90+360*trial.progress,clockwise:false)
                arc.lineWidth = 3
                arc.lineCapStyle = .round
                color.setStroke()
                arc.stroke()
            }
            dot(point,5,color)
            return
        }
        guard let r = trial.result else {
            text("Поправка не рассчитана",mid-77,28,ink,.bold)
            text(trial.failure,mid-22,17,slate)
            text("H   Заново      Esc   На полотно",mid+38,16,blue,.semibold)
            return
        }
        text("ДВИЖЕНИЕ ГОЛОВЫ   /   3 НОВЫЕ МИШЕНИ, 21 ФИКСАЦИЯ",mid-220,13,blue,.bold)
        text(r.accepted ? "Поправка применена" : "Оставили прежнюю модель",mid-191,28,ink,.bold)
        text(String(format:"Медиана   %.1f → %.1f pt       P90   %.1f → %.1f pt",r.before,r.after,r.before90,r.after90),
             mid-144,18,ink,.medium)
        let jitter = String(format:"Дрожание   %.1f → %.1f pt",r.jitterBefore,r.jitterAfter)
        text("24 × 24 pt     \(r.hitsBefore) → \(r.hitsAfter) из \(r.count)      ·      \(jitter)",mid-112,15,slate)
        for (i,pair) in r.byMotion.enumerated() {
            let y = mid-76+Double(i)*27
            let name = HeadTrial.names[i]
            text(name,y,15,ink,.medium,x:bounds.midX-115,width:210)
            text(String(format:"%.1f  →  %.1f pt",pair.0,pair.1),y,15,pair.1 <= pair.0 ? blue : slate,
                 .medium,x:bounds.midX+100,width:220)
        }
        text("Медиана лучше на 5%, P90 и попадания не хуже, рост дрожания до 2 pt.",mid+124,14,slate)
        text("I   Проверить на 100 целях     H   Повторить     Esc   На полотно",mid+162,15,blue,.semibold)
        if session.headEnabled { text("Delete   Отключить поправку головы",mid+192,14,slate) }
    }

    private func drawFocus(_ now: Double) {
        guard let trial = focus else { return }
        if let p = trial.target {
            focus?.paint(session.basePrediction,now:now)
            let ready = focus?.ready(at:now) == true
            let y = p.y < mid ? bounds.height-79 : 22.0
            let title = trial.count < 16 ? "Настройка   \(trial.count+1) из 16" : "Проверка   \(trial.count-15) из 9"
            text(title,y,16,blue,.bold)
            let guide = ready ? "Нажмите Enter" : (session.issue.isEmpty ? "Удерживайте взгляд в центре" : session.issue)
            text("\(guide)    ·    Esc   Отмена    ·    Без записи фото",y+26,15,slate)
            let color = ready ? NSColor.systemGreen : blue
            dot(p,22,color.withAlphaComponent(0.13),color)
            dot(p,5,color)
            if let gaze = session.prediction?.1 {
                dot(gaze,6,.clear,.systemOrange)
            }
        } else if let result = trial.result {
            text("ПРОВЕРКА НА 9 НОВЫХ ТОЧКАХ",mid-111,14,blue,.bold)
            text(result.accepted ? "Поправка применена" : "Оставили прежнюю модель",mid-71,30,ink,.bold)
            text(String(format:"Медианная ошибка   %.0f → %.0f pt",result.before,result.after),mid-19,19,ink,.medium)
            text("Для применения нужна меньшая ошибка минимум на 5% без роста максимума.",mid+22,15,slate)
            text("Z   Выбор с уточнением      I   Прямое попадание      Esc   На полотно",mid+76,15,blue,.semibold)
        }
    }

    private func drawChoice(_ now: Double) {
        guard let trial = choice else { return }
        guard let target = trial.target else {
            text("ВЫБОР ИЗ 100 ИКОНОК   /   100 ПОПЫТОК",mid-139,14,blue,.bold)
            text("С уточнением   \(trial.assisted) из 100",mid-96,30,ink,.bold)
            text("Прямое попадание 24 × 24 pt     \(trial.direct) из 100",mid-41,19,ink,.medium)
            text("Выбрано на первой странице   \(trial.firstPageHits) из 100",mid+2,16,slate)
            text("Вне девятки   \(trial.excluded)     ·     Без сигнала   \(trial.missing)",mid+29,16,slate)
            text("Z   Повторить      K   Настроить      Esc   На полотно",mid+83,16,blue,.semibold)
            return
        }
        choice?.paint(session.prediction,now:now)
        let ready = choice?.ready(at:now) == true
        let guide = ready ? "Enter   Подтвердить" : "Ждите сигнала   ·   Enter без сигнала — промах"
        let action = trial.refining ? "Посмотрите на синюю плитку" : "Посмотрите на синий квадрат"
        text("\(trial.attempts+1) / 100     ·     \(action)     ·     \(guide)",19,15,ready ? blue : slate,.semibold)
        if trial.refining {
            let width = (bounds.width-32)/3-14, height = (bounds.height-112)/3-14
            for (i,id) in trial.candidates.enumerated() {
                let p = trial.tiles[i]
                let box = NSRect(x:p.x-width/2,y:p.y-height/2,width:width,height:height)
                (id == target ? blue : pale).setFill()
                NSBezierPath(roundedRect:box,xRadius:18,yRadius:18).fill()
                text("\(id+1)",p.y-22,36,id == target ? .white : slate,.bold,x:p.x,width:width)
            }
        } else {
            for (i,p) in trial.icons.enumerated() {
                (i == target ? blue : pale).setFill()
                NSBezierPath(roundedRect:NSRect(x:p.x-12,y:p.y-12,width:24,height:24),xRadius:5,yRadius:5).fill()
                text("\(i+1)",p.y-7,11,i == target ? .white : slate,.semibold,x:p.x,width:24)
            }
        }
        let page = trial.refining ? "Tab   Следующие  ·  \(trial.page+1) / \(trial.pages)     ·     " : ""
        text(page+"S   Пропустить с промахом     ·     Esc   Завершить тест",bounds.height-36,14,slate)
    }

    private func drawLens(_ now: Double) {
        guard let trial = lensTrial else { return }
        guard let target = trial.target else {
            text("ВЫБОР С ЛУПОЙ   /   24 × 24 PT",mid-106,14,blue,.bold)
            text("С увеличением   \(trial.hits) из 100",mid-65,30,ink,.bold)
            text("Сбросов масштаба   \(trial.resets)     ·     Пропусков   \(trial.missing)",mid-8,16,slate)
            text("P   Повторить      I   Без увеличения      Esc   На полотно",mid+56,16,blue,.semibold)
            return
        }
        lensTrial?.paint(session.prediction,now:now)
        guard let lens = lensTrial?.lens else { return }
        let p = lens.screen(target)
        let low = lens.screen(target-12), high = lens.screen(target+12)
        let rect = NSRect(x:low.x,y:low.y,width:high.x-low.x,height:high.y-low.y)
        let middle = session.size/2
        let ready = lens.selection(now:now) != nil
        let box = NSBezierPath(roundedRect:rect,xRadius:4,yRadius:4)
        blue.withAlphaComponent(0.14).setFill()
        box.fill()
        blue.setStroke()
        box.lineWidth = 2
        box.stroke()
        dot(p,5,blue)
        let cross = NSBezierPath()
        for axis in [Point(1,0),Point(0,1)] {
            for sign in [-1.0,1.0] {
                let a = middle+axis*sign*6, b = middle+axis*sign*19
                cross.move(to:NSPoint(x:a.x,y:a.y))
                cross.line(to:NSPoint(x:b.x,y:b.y))
            }
        }
        NSColor.systemOrange.setStroke()
        cross.lineWidth = 3
        cross.stroke()
        dot(middle,2,.systemOrange)
        let guide = session.prediction == nil ? "Ждём сигнал" : "Смотрите на синюю точку"
        let title = ready ? "Enter   Подтвердить центр прицела" : guide
        let top = p.y < mid ? bounds.height-77 : 18.0
        text(String(format:"ЛУПА   %d / 100     ·     ×%.1f     ·     %@",trial.attempts+1,lens.scale,title),
             top,16,ink,.semibold)
        text("Tab   Сбросить увеличение     ·     S   Пропустить с промахом     ·     Esc   Выйти",top+27,14,slate)
    }

    private func drawIcons(_ now: Double) {
        guard let trial = icons else { return }
        if let target = trial.target {
            let y = target.y < mid ? bounds.height-78 : 24.0
            text("Иконка \(trial.attempts+1) из 100    ·    24 × 24 pt",y,15,blue,.semibold)
            icons?.paint(at:now)
            icons?.observe(session.prediction,now:now)
            let ready = icons?.ready(at:now) == true
            let guide = ready ? "Нажмите Enter" : "Удерживайте взгляд в центре квадрата"
            text(guide+"    ·    Esc   Вернуться",y+26,15,ready ? blue : slate)
            blue.setFill()
            NSRect(x:target.x-12,y:target.y-12,width:24,height:24).fill()
            dot(target,2,.white)
        } else {
            text("ВЫБОР ИКОНКИ   /   24 × 24 PT",mid-112,14,blue,.bold)
            text("\(trial.hits) попаданий из 100",mid-65,32,ink,.bold)
            text(trial.passed ? "Цель \(IconTrial.goalPercent)% достигнута в этом сеансе" : "Цель \(IconTrial.goalPercent)% пока не достигнута",
                 mid-10,18,ink,.medium)
            text("Без сигнала   \(trial.missing)    ·    Промахи с сигналом   \(100-trial.hits-trial.missing)",mid+31,16,slate)
            if let median = trial.medianPoints, let p90 = trial.p90Points {
                text(String(format:"Медиана   %.0f pt     ·     P90   %.0f pt",median,p90),mid+60,16,slate)
            }
            text("По фиксации   \(trial.fixationHits) из 100     ·     Недостаточно кадров   \(trial.fixationMissing)",
                 mid+97,16,ink,.medium)
            text("I   Повторить      Esc   Вернуться на полотно",mid+147,15,blue,.semibold)
        }
    }

    var reviewFit: MouseFit?
    var reviewFolder: URL?
    var reviewVision = false
    var recording: MouseRecording?
    private func pointer(_ event: NSEvent, down: Bool) {
        guard session.phase == .mouse, let recording, recording.warning.isEmpty else { return }
        let p = convert(event.locationInWindow,from:nil)
        // NSEvent.timestamp and CMClock's host clock are both uptime-based.
        recording.path.move(Point(p.x,p.y),time:event.timestamp,down:down,size:session.size)
        if recording.path.active { recording.note = "" }
        needsDisplay = true
    }
    override func rightMouseDown(with event: NSEvent) { pointer(event,down:true) }
    override func rightMouseDragged(with event: NSEvent) { pointer(event,down:false) }
    override func rightMouseUp(with event: NSEvent) { recording?.path.end(); needsDisplay = true }

    private func drawMouse() {
        guard let recording else { return }
        let active = recording.path.active
        let stats = recording.progress
        let seconds = Int(stats.duration)
        let ready = seconds >= 20 && stats.cells.count >= 7
        let green = NSColor(srgbRed:0.03,green:0.52,blue:0.33,alpha:1)
        let box = CGRect(x:bounds.midX-338,y:18,width:676,height:82)
        pale.setFill()
        NSBezierPath(roundedRect:box,xRadius:15,yRadius:15).fill()
        let timer = String(format:"%02d:%02d",seconds/60,seconds%60)
        let state = active ? "Запись" : (recording.saved > 0 ? "На паузе" : "Калибровка мышью")
        text("\(state)    ·    \(timer)    ·    \(stats.cells.count) из 9 зон    ·    \(recording.saved) кадров",
             34,16,active ? blue : ink,.semibold,x:bounds.midX-32,width:592)
        for i in 0..<9 {
            let frame = CGRect(x:box.maxX-67+CGFloat(i%3)*15,y:box.minY+20+CGFloat(i/3)*15,width:12,height:12)
            (stats.cells.contains(i) ? green : NSColor.white).setFill()
            NSBezierPath(roundedRect:frame,xRadius:3,yRadius:3).fill()
        }
        let line = active ? "Следите за курсором. Чтобы прерваться, отпустите правую кнопку" :
            (ready ? "Enter   Применить калибровку     ·     Для точности запишите 2–3 минуты" :
            "Удерживайте правую кнопку и медленно ведите курсор по экрану")
        text(line,62,14,slate,.medium,x:bounds.midX-32,width:588)
        if !active {
            text("Смотрите на курсор",mid-61,30,ink,.bold)
            text("Пройдите весь экран несколько раз в разных направлениях.",mid-10,17,slate)
            text("Повторяйте проходы по краям и центру. Минимум 20 секунд и 7 зон.",mid+20,15,slate)
            text("Вырезки лица и путь курсора сохраняются на этом Mac только при зажатой кнопке.",
                 mid+61,14,slate)
        }
        var notice = recording.warning.isEmpty ? recording.note : recording.warning
        if notice.isEmpty && active { notice = recording.signalWarning }
        if notice.isEmpty && !active { notice = "Enter   Применить     ·     F   Папка записей     ·     Esc   Выйти" }
        if !notice.isEmpty { text(notice,bounds.height-48,15,ink,.medium) }
    }

    var session = Session(size: .zero)
    var showPreview = true
    var diagnostic = false, hint = "", performance = ""
    var painted: (Double,Double) -> Void = { _,_ in }
    private var buttons = [ActionButton]()
    private var mid: Double { bounds.midY }

    func actions(_ items: [(String, () -> Void)]) {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = items.enumerated().map { index, item in
            let b = ActionButton()
            b.primary = index == 0
            b.title = item.0
            b.callback = item.1
            b.target = b
            b.action = #selector(ActionButton.performAction)
            b.isBordered = false
            b.focusRingType = .exterior
            addSubview(b)
            return b
        }
        needsLayout = true
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let width: Double = buttons.count == 3 ? 218 : 238
        let span = (width+12)*Double(buttons.count)-12
        let y = mid + (session.phase == .result ? 137 : session.phase == .start ? 88 : 62)
        for (i,b) in buttons.enumerated() {
            b.frame = NSRect(x: bounds.midX-span/2+Double(i)*(width+12), y: y, width: width, height: 48)
        }
    }

    private func text(_ value: String, _ y: Double, _ size: Double, _ color: NSColor = ink,
                      _ weight: NSFont.Weight = .regular, x: Double? = nil, width: Double? = nil) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let w = width ?? bounds.width-36
        value.draw(in: CGRect(x: (x ?? bounds.midX)-w/2, y: y, width: w, height: 2.8*size),
                   withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight),
                                    .foregroundColor: color, .paragraphStyle: style])
    }

    private func dot(_ p: Point, _ r: Double, _ fill: NSColor, _ stroke: NSColor? = nil) {
        let path = NSBezierPath(ovalIn: NSRect(x: p.x-r, y: p.y-r, width: r*2, height: r*2))
        fill.setFill()
        path.fill()
        if let stroke {
            stroke.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    private func emblem(y: Double) {
        let p = Point(bounds.midX,y)
        dot(p, 40, pale)
        dot(p, 26, blue.withAlphaComponent(0.10), blue.withAlphaComponent(0.5))
        dot(p, 11, blue)
        dot(p+Point(3,-3), 3, .white)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        let now = clockTime()
        switch session.phase {
        case .start:
            emblem(y: mid-139)
            text("Mouse Vision", mid-78, 40, ink, .bold)
            text("Узнайте, куда направлен ваш взгляд", mid-21, 21, ink, .medium)
            text("Ведите курсор правой кнопкой мыши и следите за ним глазами.", mid+19, 16, slate)
            text("Можно также пройти калибровку по неподвижным мишеням.", mid+44, 16, slate)
            text("На полотне нажмите G для управления курсором или H для настройки движений головы.", mid+161, 13, slate)
            text("В режиме мыши вырезки лица и путь курсора сохраняются локально при зажатой правой кнопке.",
                 mid+185,13,slate)
        case .replay:
            text(reviewVision ? "Распознаём глаза на сохранённых кадрах…" : "Обучаем модель по последней записи…",
                 mid-38,25,ink,.semibold)
            text("Камера выключена     ·     Esc  Отменить",mid+18,15,slate)
        case .review:
            guard let fit = reviewFit else { return }
            let stats = fit.metrics
            text(reviewVision ? "VISION   /   ПОВТОРНАЯ ПРОВЕРКА" : "ПОСЛЕДНЯЯ ЗАПИСЬ   /   ПРОВЕРКА",
                 mid-165,13,blue,.bold)
            text(fit.label+"   ·   Результат проверки",mid-132,26,ink,.bold)
            pale.setFill()
            NSBezierPath(roundedRect:NSRect(x:bounds.midX-336,y:mid-73,width:672,height:66),
                         xRadius:14,yRadius:14).fill()
            text(stats.summary,mid-52,18,ink,.semibold)
            text(stats.icons,mid+11,16,ink,.semibold)
            text("G  Управлять курсором    ·    H  Голова    ·    K  Настройка    ·    I  Тест",mid+165,14,blue,.semibold)
            text("«Открыть полотно» включит камеру и применит модель без повторной записи.",mid+134,14,slate)
        case .mouse: drawMouse()
        case .mouseFit:
            text("Проверяем точность на последних 20% записи…",mid-20,25,ink,.semibold)
        case .eyelids:
            text("Настройка моргания",mid-111,30,ink,.bold)
            text("Закройте глаза на секунду",mid-48,22,ink,.medium)
            text("Не открывая глаз, нажмите Enter. Затем откройте глаза.",mid-7,17,slate)
            text("Приложение сравнит вид открытых и закрытых глаз.",mid+36,15,slate)
            text("S   Пропустить и использовать только раскрытие век",mid+91,14,blue,.semibold)
            session.show(at:clockTime())
        case .prepare,.train,.correct,.validate:
            drawTarget(now)
        case .result:
            drawReport()
        case .canvas:
            if let headTrial { drawHead(headTrial,now) }
            else if lensTrial != nil { drawLens(now) }
            else if focus != nil { drawFocus(now) }
            else if choice != nil { drawChoice(now) }
            else if icons != nil { drawIcons(now) }
            else { drawGaze(now) }
        default:
            emblem(y: mid-98)
            let titles: [Phase:String] = [.loading:"Подключаем камеру", .fit:"Подбираем модель",
                                            .paused:"Пауза", .failure:"Сеанс остановлен"]
            text(titles[session.phase] ?? "", mid-34, 30, ink, .bold)
            text(hint, mid+12, 16, slate)
        }
    }

    private func drawTarget(_ now: Double) {
        guard let target = session.target else { return }
        let p = target*session.size
        let labels: [Phase:String] = [.prepare:"Настройка посадки", .train:"Калибровка",
                                       .correct:"Поправка по центру", .validate:"Проверка точности"]
        let side = p.y < bounds.midY ? bounds.height-99 : 20.0
        let counter = session.targets.count == 1 ? "" : "    ·    \(session.index+1) из \(session.targets.count)"
        let amber = NSColor(srgbRed:0.94, green:0.37, blue:0.035, alpha:1)
        let green = NSColor(srgbRed:0.03, green:0.52, blue:0.33, alpha:1)
        let tracking = session.marker(at:now)
        let outside = tracking.map { $0.min() < 0 || (session.size-$0).min() <= 0 } ?? false

        let badge = NSRect(x:bounds.midX-346, y:side-7, width:692, height:90)
        pale.setFill()
        NSBezierPath(roundedRect:badge,xRadius:16,yRadius:16).fill()
        text((labels[session.phase] ?? "") + counter,side+1,14,slate,.semibold)
        var prompt = "Смотрите на синюю точку, пока кольцо не станет зелёным"
        let measuring = session.measuring != nil
        if session.ready {
            prompt = session.phase == .validate ? "Нажмите Enter и ещё немного удерживайте взгляд" :
                "Нажмите Enter, если смотрите на синюю точку"
        }
        if measuring { prompt = "Измеряем точность. Удерживайте взгляд" }
        if !session.issue.isEmpty { prompt = session.issue }
        if session.holding { prompt = "Удерживайте взгляд на синей точке" }
        if session.ready && outside { prompt = "Смотрите на синюю точку и нажмите Enter. Прогноз может быть за краем" }
        if now < session.feedbackUntil && !session.canConfirm && !measuring && session.issue.isEmpty {
            prompt = session.feedback
        }
        if session.issue == Issue.blink.rawValue && session.personalizedBlink {
            prompt = "Если глаза открыты, нажмите B для проверки только по векам"
        }
        text(prompt,side+25,16,session.ready ? green : ink,.semibold)
        var caption = tracking == nil ? "Ждём сигнал" : session.estimate
        if outside { caption = "Прогноз за краем" }
        if session.phase == .validate && !session.correctionNotice.isEmpty {
            caption = "Без новой поправки"
        }
        let extra = session.phase == .correct ? "     S  Пропустить поправку" : ""
        let legend = showPreview ? "Оранжевый круг — взгляд    ·    \(caption)     V  Скрыть" : "V  Показать оценку взгляда"
        let mode = session.personalizedBlink ? "Учтён образец век" : "По раскрытию век"
        let note = session.phase == .train && session.index == 0 ? "     ·    " + mode : ""
        text(legend+extra+note,side+52,13,slate,.medium)

        dot(p, 14, .white, blue.withAlphaComponent(0.32))
        if session.progress > 0 {
            let path = NSBezierPath()
            path.appendArc(withCenter: CGPoint(x:p.x,y:p.y), radius: 14, startAngle: -90,
                           endAngle: -90+360*session.progress, clockwise: false)
            path.lineWidth = 3
            (session.ready ? green : blue).setStroke()
            path.stroke()
        }
        if showPreview, let gaze = tracking {
            if outside {
                // A directional chevron is purely visual. Keep the unbounded
                // point in the model, the error metrics and the training data.
                let middle = session.size/2
                let v = gaze-middle
                let tip = middle + v / (abs(v / (middle-Point(12,12)))).max()
                let axis = normalize(v)
                let wing = Point(-axis.y,axis.x)*6
                let base = tip-axis*10
                let arrow = NSBezierPath()
                arrow.move(to:NSPoint(x:(base+wing).x,y:(base+wing).y))
                arrow.line(to:NSPoint(x:tip.x,y:tip.y))
                arrow.line(to:NSPoint(x:(base-wing).x,y:(base-wing).y))
                arrow.lineWidth = 3
                arrow.lineCapStyle = .round
                amber.setStroke()
                arrow.stroke()
            } else {
                dot(gaze, 9, amber.withAlphaComponent(0.13), amber)
                dot(gaze, 7.5, .clear, amber.withAlphaComponent(0.65))
            }
        }
        dot(p, 3.5, blue)
        session.show(at: clockTime())
    }

    private func drawReport() {
        guard let report = session.report else { return }
        let title = !report.complete ? "Недостаточно данных" :
            report.passed ? "Крупные зоны распознаны" : "Точность ниже цели"
        text("ПРОВЕРКА   /   ПОПЫТКА \(session.attempt)", mid-193, 13, blue, .bold)
        text(title, mid-161, 32, ink, .bold)
        let box = CGRect(x: bounds.midX-348, y: mid-96, width: 696, height: 105)
        pale.setFill()
        NSBezierPath(roundedRect: box, xRadius: 18, yRadius: 18).fill()
        func metric(_ v: Double) -> String { String(format:"%.0f pt · %.1f%%",v,100*v/report.diagonal) }
        let values = ["\(report.hits) / 9", report.errors.isEmpty ? "—" : metric(median(report.errors)),
                      metric(report.radius), String(format:"%.0f%%",Double(report.available)*100/126)]
        for (i,name) in ["Зоны","Ошибка","Радиус","Сигнал"].enumerated() {
            let x = box.minX+87+174*Double(i)
            text(name, mid-74, 14, slate, .medium, x:x, width:174)
            text(values[i], mid-48, 20, ink, .bold, x:x, width:174)
        }
        let jitter = report.jitters.isEmpty ? "—" : metric(median(report.jitters))
        let maximum = report.errors.max().map(metric) ?? "—"
        text("Максимум  \(maximum)      Дрожание  \(jitter)      В круге  \(report.covered) из 9",mid+28,14,slate)
        text("Оценено \(report.errors.count) из 9 мишеней. Проценты ошибки и радиуса указаны от диагонали.",mid+52,14,slate)
        text(report.passed ? "На полотне нажмите H для настройки движений головы или D для диагностики." :
             "Можно повторить проверку или пройти калибровку заново.",mid+92,16,ink,.medium)
    }

    private func drawGaze(_ now: Double) {
        let button = pointerButton
        blue.setFill()
        NSBezierPath(roundedRect:button,xRadius:11,yRadius:11).fill()
        text("Включить курсор   ·   G",button.minY+10,15,.white,.semibold,x:button.midX,width:button.width)
        let stop = pointerShortcut ? "⌃⌥G  Вкл / выкл" : "Меню с глазом  Вкл / выкл"
        text(stop+"     ⌃⌥J  Клик",button.maxY+8,12,slate,.medium,x:button.midX,width:button.width+24)
        var status = session.issue
        if status.isEmpty && now < session.feedbackUntil { status = session.feedback }
        if let p = session.marker(at:now) {
            if p.min() >= 0 && (session.size-p).min() > 0 {
                dot(p, session.radius, blue.withAlphaComponent(0.14), blue.withAlphaComponent(0.55))
                dot(p, 3, blue)
            } else { status = "Оценка за краем" }
            if let time = session.prediction?.0 { painted(time,now) }
        }
        if !status.isEmpty { text(status, bounds.height-48, 15, slate, .medium) }
        if diagnostic, let model = session.model {
            let offset = String(format: "Δ  %+.0f, %+.0f pt", session.delta.x, session.delta.y)
            let detector = session.personalizedBlink ? "Персональный" : "По векам"
            let state = session.holding ? "Удержание" : (session.prediction == nil ? "Ждём сигнал" : "Слежение")
            var lines = [
                "\(state)    ·    120 мс    ·    B   Фильтр век",
                "Фильтр морганий   \(detector)   ·   \(session.blinkCount) эп.",
                "\(model.label)     \(offset)",
                performance, "Движение   \(session.tracker.direction)",
                "Последний отказ   " + (session.lastIssue.isEmpty ? "—" : session.lastIssue),
                "C  Поправка     R  Калибровка     D  Скрыть",
                "Пробел  Пауза     Esc  Завершить сеанс"
            ]
            if let metrics = session.mouseMetrics {
                lines.append(metrics.summary)
                lines.append(metrics.icons)
            }
            lines.append(session.headEnabled ? "H   Голова     Delete  Отключить поправку" : "H   Настроить движения головы")
            if let optics = headOptics {
                lines.append(optics.estimatedFocal ? "Камера   Расчётный угол обзора 65°" : "Камера   Параметры из кадра")
            }
            lines.append(session.focused ? "K   Поправка активна до конца сеанса" : "K   Настроить по неподвижным целям")
            lines.append("P   Лупа     Z   Выбор из 100 иконок")
            lines.append("I   Тест на 100 иконках 24 × 24 pt")
            lines.append("M  Калибровка мышью     F  Папка записей")
            ink.withAlphaComponent(0.94).setFill()
            NSBezierPath(roundedRect: CGRect(x:18,y:18,width:428,height:28+CGFloat(lines.count)*25),xRadius:16,yRadius:16).fill()
            for (i,line) in lines.enumerated() {
                text(line, 34+Double(i)*25, 14, .white, .medium, x:232,width:418)
            }
        }
    }
}
