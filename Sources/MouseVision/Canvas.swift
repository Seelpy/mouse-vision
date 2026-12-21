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
            text("Смотрите на синюю точку. Оранжевое кольцо показывает оценку взгляда.", mid+19, 16, slate)
            text("Когда кольцо вокруг цели станет зелёным, нажмите Enter. Повторите для каждой точки.", mid+44, 16, slate)
            text("Камера нужна для отслеживания глаз. Видео остаётся на Mac.", mid+161, 13, slate)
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
            drawGaze(now)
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
        text(prompt,side+25,16,session.ready ? green : ink,.semibold)
        var caption = tracking == nil ? "Ждём сигнал" : session.estimate
        if outside { caption = "Прогноз за краем" }
        if session.phase == .validate && !session.correctionNotice.isEmpty {
            caption = "Без новой поправки"
        }
        let extra = session.phase == .correct ? "     S  Пропустить поправку" : ""
        if session.issue == Issue.blink.rawValue && session.personalizedBlink {
            prompt = "Если глаза открыты, нажмите B для проверки только по векам"
        }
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
        text(report.passed ? "На полотне нажмите D для диагностики и C для коррекции." :
             "Можно повторить проверку или пройти калибровку заново.",mid+92,16,ink,.medium)
    }

    private func drawGaze(_ now: Double) {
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
            let lines = [
                "\(state)    ·    120 мс    ·    B   Фильтр век",
                "Фильтр морганий   \(detector)   ·   \(session.blinkCount) эп.",
                "\(model.mode.rawValue)    λ \(model.lambda)     \(offset)",
                performance, "Движение   \(session.tracker.direction)",
                "Последний отказ   " + (session.lastIssue.isEmpty ? "—" : session.lastIssue),
                "C  Поправка     R  Калибровка     D  Скрыть",
                "Пробел  Пауза     Esc  Завершить сеанс"
            ]
            ink.withAlphaComponent(0.94).setFill()
            NSBezierPath(roundedRect: CGRect(x:18,y:18,width:428,height:228),xRadius:16,yRadius:16).fill()
            for (i,line) in lines.enumerated() {
                text(line, 34+Double(i)*25, 14, .white, .medium, x:232,width:418)
            }
        }
    }
}
