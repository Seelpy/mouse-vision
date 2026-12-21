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
            text("Сядьте в 50–70 см от экрана лицом к свету. Следите за точкой, не двигая головой.", mid+19, 16, slate)
            text("Калибровка и проверка займут около 35 секунд. Нажимать на точки не нужно.", mid+44, 16, slate)
            text("Камера нужна для отслеживания глаз. Видео остаётся на Mac.", mid+161, 13, slate)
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
        let elapsed = now - (session.start ?? now)
        let total = session.phase == .prepare ? Config.neutralTime : Config.settle+Config.collect
        let progress = min(1, max(0,elapsed/total))
        let labels: [Phase:String] = [.prepare:"Смотрите в центр круга", .train:"Калибровка",
                                       .correct:"Уточнение центра", .validate:"Проверка точности"]
        let side = p.y < bounds.midY ? bounds.height-67 : 27.0
        let counter = session.targets.count == 1 ? "" : "    ·    \(session.index+1) из \(session.targets.count)"
        let retry = session.retries == 0 ? "" : "    ·    повтор"
        text((labels[session.phase] ?? "") + counter + retry, side, 15, slate, .semibold)
        if !session.issue.isEmpty && elapsed > 0.28 {
            text(session.issue, side+22, 14, .systemOrange, .medium)
        } else if session.phase == .correct && session.index == 0 {
            text("Смотрите в центр круга", side+22, 14, slate)
        }
        dot(p, 13, pale, blue.withAlphaComponent(0.24))
        let path = NSBezierPath()
        path.appendArc(withCenter: CGPoint(x:p.x,y:p.y), radius: 13, startAngle: -90,
                       endAngle: -90+360*progress, clockwise: false)
        path.lineWidth = 2.3
        blue.setStroke()
        path.stroke()
        dot(p, 3, ink)
        session.show(at: clockTime())
    }

    private func drawReport() {
        guard let report = session.report else { return }
        let title = !report.complete ? "Недостаточно данных" :
            report.passed ? "Калибровка пройдена" : "Точность ниже цели"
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
        if let (time,p) = session.prediction, now-time <= Config.maxAge {
            if p.min() >= 0 && (session.size-p).min() > 0 {
                dot(p, session.radius, blue.withAlphaComponent(0.14), blue.withAlphaComponent(0.55))
                dot(p, 3, blue)
            } else { status = "Оценка за краем" }
            painted(time,now)
        }
        if !status.isEmpty { text(status, bounds.height-48, 15, slate, .medium) }
        if diagnostic, let model = session.model {
            let offset = String(format: "Δ  %+.0f, %+.0f pt", session.delta.x, session.delta.y)
            let lines = [
                "\(model.mode.rawValue)    λ \(model.lambda)     \(offset)",
                performance, "Движение   \(session.tracker.direction)",
                "Последний отказ   " + (session.lastIssue.isEmpty ? "—" : session.lastIssue),
                "C  Поправка     R  Калибровка     D  Скрыть",
                "Пробел  Пауза     Esc  Завершить сеанс"
            ]
            ink.withAlphaComponent(0.94).setFill()
            NSBezierPath(roundedRect: CGRect(x:18,y:18,width:428,height:178),xRadius:16,yRadius:16).fill()
            for (i,line) in lines.enumerated() {
                text(line, 34+Double(i)*25, 14, .white, .medium, x:232,width:418)
            }
        }
    }
}
