// 编码 agent 通知浮层（macOS / AppKit）
// 由 notify-mac.js 首次运行时用 swiftc -O 编译，与 Windows 版卡片功能对齐：
// - 右下角浮层，圆角、渐变、阴影、主题自适应（亮/暗）
// - 事件配色与图标：Stop=绿勾 Prompt=黄问号 Notification=蓝 i
// - 左侧 3/4 点击回到宿主应用；右侧 1/4 或 ✕ 关闭
// - 底部进度条按 hold 时长消退，到点自动关闭
// 用法由 Node 入口拼参数调用，无需手动执行。

import Cocoa

struct Options {
    var title = "Claude Code"
    var subtitle = ""
    var message = ""
    var event = "Notification"
    var project = ""
    var bundleId = ""
    var hostPid: Int32 = 0
    var seconds: Double = 20
    var theme = "auto"
    var logPath = ""
}

func parseOptions() -> Options {
    var opt = Options()
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i + 1 < args.count {
        let key = args[i]
        let value = args[i + 1]
        switch key {
        case "--title": opt.title = value
        case "--subtitle": opt.subtitle = value
        case "--message": opt.message = value
        case "--event": opt.event = value
        case "--project": opt.project = value
        case "--bundle": opt.bundleId = value
        case "--hostpid": opt.hostPid = Int32(value) ?? 0
        case "--seconds": opt.seconds = max(1, Double(value) ?? 20)
        case "--theme": opt.theme = value
        case "--log": opt.logPath = value
        default: break
        }
        i += 2
    }
    return opt
}

func color(_ hex: String, alpha: CGFloat = 1) -> NSColor {
    var s = hex
    if s.hasPrefix("#") { s.removeFirst() }
    guard s.count == 6, let v = UInt32(s, radix: 16) else { return NSColor.white }
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255.0,
                   green: CGFloat((v >> 8) & 0xFF) / 255.0,
                   blue: CGFloat(v & 0xFF) / 255.0,
                   alpha: alpha)
}

struct Palette {
    let bgTop: NSColor
    let bgBottom: NSColor
    let border: NSColor
    let title: NSColor
    let meta: NSColor
    let body: NSColor
    let hint: NSColor
    let track: NSColor
    let closeHover: NSColor
    let x: NSColor
    let xHover: NSColor
    let accent: NSColor
}

func palette(for event: String, dark: Bool) -> Palette {
    let darkAccents = ["Stop": "#3FB950", "Prompt": "#E3B341", "Notification": "#58A6FF"]
    let lightAccents = ["Stop": "#1A7F37", "Prompt": "#9A6700", "Notification": "#0969DA"]
    let accent = color((dark ? darkAccents : lightAccents)[event] ?? "#58A6FF")
    if dark {
        return Palette(bgTop: color("#2B323B"), bgBottom: color("#181D23"),
                       border: color("#FFFFFF", alpha: 0.18),
                       title: color("#F0F6FC"), meta: color("#8B949E"),
                       body: color("#C9D1D9"), hint: color("#6E7681"),
                       track: color("#FFFFFF", alpha: 0.10),
                       closeHover: color("#FFFFFF", alpha: 0.08),
                       x: color("#7D8590"), xHover: color("#E6EDF3"),
                       accent: accent)
    }
    return Palette(bgTop: color("#FFFFFF"), bgBottom: color("#F2F3F5"),
                   border: color("#000000", alpha: 0.12),
                   title: color("#1F2328"), meta: color("#6E7781"),
                   body: color("#3D444D"), hint: color("#8C959F"),
                   track: color("#000000", alpha: 0.08),
                   closeHover: color("#000000", alpha: 0.06),
                   x: color("#8C959F"), xHover: color("#1F2328"),
                   accent: accent)
}

func glyph(for event: String) -> String {
    switch event {
    case "Stop": return "✓"
    case "Prompt": return "?"
    default: return "i"
    }
}

func logLine(_ path: String, _ text: String) {
    guard !path.isEmpty else { return }
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    let line = "\(formatter.string(from: Date())) \(text)\n"
    guard let data = line.data(using: .utf8) else { return }
    let url = URL(fileURLWithPath: path)
    if let handle = try? FileHandle(forWritingTo: url) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        try? data.write(to: url)
    }
}

// MARK: - 布局常量

let kPad: CGFloat = 16
let kCardWidth: CGFloat = 380
let kRadius: CGFloat = 14
let kTextWidth: CGFloat = 292
let kTitleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
let kMetaFont = NSFont.systemFont(ofSize: 11)
let kBodyFont = NSFont.systemFont(ofSize: 12)
let kHintFont = NSFont.systemFont(ofSize: 10)
let kBodyMaxHeight: CGFloat = 66

func textHeight(_ text: String, font: NSFont, width: CGFloat, maxHeight: CGFloat = 1000) -> CGFloat {
    if text.isEmpty { return 0 }
    let attrs: [NSAttributedString.Key: Any] = [.font: font]
    let rect = (text as NSString).boundingRect(
        with: NSSize(width: width, height: 1000),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: attrs)
    return min(ceil(rect.height), maxHeight)
}

final class CardView: NSView {
    let opt: Options
    let isDark: Bool
    let colors: Palette
    var progress: CGFloat = 1
    var closeHover = false
    var onFocus: (() -> Void)?
    var onClose: (() -> Void)?

    init(frame: NSRect, opt: Options, isDark: Bool) {
        self.opt = opt
        self.isDark = isDark
        self.colors = palette(for: opt.event, dark: isDark)
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var cardRect: NSRect {
        NSRect(x: kPad, y: kPad, width: kCardWidth, height: bounds.height - kPad * 2)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let inside = p.x >= cardRect.minX + kCardWidth * 0.75
        if inside != closeHover {
            closeHover = inside
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if closeHover {
            closeHover = false
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if p.x >= cardRect.minX + kCardWidth * 0.75 {
            onClose?()
        } else {
            onFocus?()
        }
    }

    @discardableResult
    func drawText(_ text: String, font: NSFont, color: NSColor, x: CGFloat, top: CGFloat,
                  width: CGFloat, maxHeight: CGFloat) -> CGFloat {
        if text.isEmpty { return 0 }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: color, .paragraphStyle: style
        ]
        let rect = (text as NSString).boundingRect(
            with: NSSize(width: width, height: 1000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs)
        let height = min(ceil(rect.height), maxHeight)
        (text as NSString).draw(
            with: NSRect(x: x, y: top - height, width: width, height: height),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs)
        return height
    }

    override func draw(_ dirtyRect: NSRect) {
        let card = NSBezierPath(roundedRect: cardRect, xRadius: kRadius, yRadius: kRadius)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.22)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -3)
        shadow.set()
        colors.bgBottom.setFill()
        card.fill()
        NSGraphicsContext.restoreGraphicsState()

        if let gradient = NSGradient(starting: colors.bgBottom, ending: colors.bgTop) {
            gradient.draw(in: card, angle: 90)
        }
        colors.border.setStroke()
        card.lineWidth = 1
        card.stroke()

        if closeHover {
            let zone = NSRect(x: cardRect.minX + kCardWidth * 0.75, y: cardRect.minY,
                              width: kCardWidth * 0.25, height: cardRect.height)
            colors.closeHover.setFill()
            NSBezierPath(roundedRect: zone, xRadius: kRadius, yRadius: kRadius).fill()
        }

        // 图标徽章
        let badge = NSRect(x: cardRect.minX + 14, y: cardRect.maxY - 13 - 30, width: 30, height: 30)
        let badgePath = NSBezierPath(roundedRect: badge, xRadius: 9, yRadius: 9)
        colors.accent.withAlphaComponent(isDark ? 0.20 : 0.14).setFill()
        badgePath.fill()
        let glyphText = glyph(for: opt.event) as NSString
        let glyphAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: colors.accent
        ]
        let glyphSize = glyphText.size(withAttributes: glyphAttrs)
        glyphText.draw(at: NSPoint(x: badge.midX - glyphSize.width / 2,
                                   y: badge.midY - glyphSize.height / 2),
                       withAttributes: glyphAttrs)

        // 文本
        let textX = cardRect.minX + 14 + 30 + 10
        var top = cardRect.maxY - 13
        let titleH = drawText(opt.title, font: kTitleFont, color: colors.title,
                              x: textX, top: top, width: kTextWidth, maxHeight: 18)
        top -= titleH + 3
        let metaH = drawText(opt.subtitle, font: kMetaFont, color: colors.meta,
                             x: textX, top: top, width: kTextWidth, maxHeight: 16)
        top -= metaH + 4
        if !opt.message.isEmpty {
            let bodyH = drawText(opt.message, font: kBodyFont, color: colors.body,
                                 x: textX, top: top, width: kTextWidth, maxHeight: kBodyMaxHeight)
            top -= bodyH + 4
        }
        drawText("点击回到应用 · 右侧 ✕ 关闭", font: kHintFont, color: colors.hint,
                 x: textX, top: top, width: kTextWidth + 20, maxHeight: 14)

        // ✕
        let xText = "✕" as NSString
        let xAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: closeHover ? colors.xHover : colors.x
        ]
        let xSize = xText.size(withAttributes: xAttrs)
        xText.draw(at: NSPoint(x: cardRect.maxX - 12 - xSize.width,
                               y: cardRect.maxY - 10 - xSize.height),
                   withAttributes: xAttrs)

        // 进度条
        let track = NSRect(x: cardRect.minX, y: cardRect.minY, width: kCardWidth, height: 2)
        colors.track.setFill()
        NSBezierPath(rect: track).fill()
        if progress > 0 {
            let fill = NSRect(x: cardRect.minX, y: cardRect.minY,
                              width: kCardWidth * progress, height: 2)
            colors.accent.setFill()
            NSBezierPath(rect: fill).fill()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let opt: Options
    var panel: NSPanel?
    var view: CardView?
    var timer: Timer?
    var remaining: Double
    var closing = false

    init(opt: Options) {
        self.opt = opt
        self.remaining = opt.seconds
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        var dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if opt.theme == "light" {
            dark = false
        } else if opt.theme == "dark" {
            dark = true
        }

        let titleH = textHeight(opt.title, font: kTitleFont, width: kTextWidth, maxHeight: 18)
        let metaH = textHeight(opt.subtitle, font: kMetaFont, width: kTextWidth, maxHeight: 16)
        let bodyH = opt.message.isEmpty ? 0
            : textHeight(opt.message, font: kBodyFont, width: kTextWidth, maxHeight: kBodyMaxHeight) + 4
        let hintH = textHeight("点击回到应用 · 右侧 ✕ 关闭", font: kHintFont,
                               width: kTextWidth + 20, maxHeight: 14)
        let cardHeight = 13 + titleH + 3 + metaH + 4 + bodyH + hintH + 10

        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let windowWidth = kCardWidth + kPad * 2
        let windowHeight = cardHeight + kPad * 2
        let originX = screen.maxX - 16 - kCardWidth - kPad
        let originY = screen.minY + 16 - kPad
        let rect = NSRect(x: originX, y: originY, width: windowWidth, height: windowHeight)

        let panel = NSPanel(contentRect: rect,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.isMovable = false

        let cardView = CardView(frame: NSRect(x: 0, y: 0, width: windowWidth, height: windowHeight),
                                opt: opt, isDark: dark)
        cardView.autoresizingMask = [.width, .height]
        cardView.onFocus = { [weak self] in self?.focusHost() }
        cardView.onClose = { [weak self] in self?.closeCard(log: "closed by x") }
        panel.contentView = cardView

        self.panel = panel
        self.view = cardView

        logLine(opt.logPath, "shown event=\(opt.event) hold=\(Int(opt.seconds))s theme=\(dark ? "dark" : "light")")

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            panel.animator().alphaValue = 1
        }

        let step = 0.05
        let timer = Timer(timeInterval: step, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.remaining -= step
            self.view?.progress = CGFloat(max(0, self.remaining / self.opt.seconds))
            self.view?.needsDisplay = true
            if self.remaining <= 0 {
                self.closeCard(log: nil)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func focusHost() {
        // 优先按 bundle 激活（主应用进程），其次按祖先 pid 兜底
        var target: NSRunningApplication?
        if !opt.bundleId.isEmpty {
            target = NSRunningApplication.runningApplications(withBundleIdentifier: opt.bundleId).first
        }
        if target == nil && opt.hostPid > 0 {
            target = NSRunningApplication(processIdentifier: pid_t(opt.hostPid))
        }
        guard let app = target else {
            logLine(opt.logPath, "focus: no host app")
            return
        }
        // macOS 14 起该方法标记弃用，但仍可用；保持在所有 SDK 上都能编译
        app.activate(options: [.activateIgnoringOtherApps])
        let name = app.localizedName ?? "?"
        logLine(opt.logPath, "focus pid=\(app.processIdentifier) name=\(name) ok=true project=\(opt.project)")
        // 与 Windows 版一致：点击左侧只回到应用，不关闭卡片
    }

    func closeCard(log text: String?) {
        if closing { return }
        closing = true
        if let text = text {
            logLine(opt.logPath, text)
        }
        timer?.invalidate()
        timer = nil
        guard let panel = panel else {
            NSApp.stop(nil)
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.16
            panel.animator().alphaValue = 0
        }, completionHandler: {
            panel.close()
            self.panel = nil
            NSApp.stop(nil)
        })
    }
}

@main
struct NotifyMain {
    // 保持强引用：NSApplication.delegate 是弱引用
    static var delegate: AppDelegate?

    static func main() {
        let options = parseOptions()
        let application = NSApplication.shared
        let appDelegate = AppDelegate(opt: options)
        delegate = appDelegate
        application.delegate = appDelegate
        application.run()
        exit(0)
    }
}