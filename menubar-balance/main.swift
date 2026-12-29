import AppKit
import Foundation

struct Payload: Decodable {
    let title: String
    let status: String
    let segments: [TitleSegment]?
    let text: String
    let results: [ProviderResult]?
}

struct TitleSegment: Decodable {
    let text: String
    let level: String?
}

struct ProviderResult: Decodable {
    let name: String
    let display: String
    let adapter: String?
    let ok: Bool
    let error: String?
    let kindLabel: String?
    let plan: String?
    let windows: [QuotaWindow]?
    let balances: [Balance]?
    let extras: [String]?

    enum CodingKeys: String, CodingKey {
        case name, display, adapter, ok, error, plan, windows, balances, extras
        case kindLabel = "kind_label"
    }
}

struct QuotaSegment: Decodable {
    let label: String
    let ratio: Double
}

struct QuotaWindow: Decodable {
    let label: String
    let usedRatio: Double?
    let used: Double?
    let total: Double?
    let reset: ResetTime?
    let segments: [QuotaSegment]?

    enum CodingKeys: String, CodingKey {
        case label, used, total, reset, segments
        case usedRatio = "used_ratio"
    }
}

struct Balance: Decodable {
    let currency: String
    let total: String?
    let granted: String?
    let toppedUp: String?

    enum CodingKeys: String, CodingKey {
        case currency, total, granted
        case toppedUp = "topped_up"
    }
}

enum ResetTime: Decodable {
    case iso(String)
    case epoch(Double)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Double.self) {
            self = .epoch(value)
        } else if let value = try? container.decode(String.self) {
            self = .iso(value)
        } else {
            throw DecodingError.typeMismatch(ResetTime.self, DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "unsupported reset value"))
        }
    }

    var date: Date? {
        switch self {
        case .epoch(let value):
            return Date(timeIntervalSince1970: value > 1e11 ? value / 1000 : value)
        case .iso(let text):
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return date }
            return ISO8601DateFormatter().date(from: text)
        }
    }
}

let refreshInterval: TimeInterval = 60
// How long a stale snapshot stays on the menu bar while refreshes are failing.
let staleGrace: TimeInterval = 15 * 60
let pythonPath = "/usr/bin/python3"
let logPath = NSHomeDirectory() + "/Library/Logs/LLMBalance.log"
let menuWidth: CGFloat = 384

let resetFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "MM-dd HH:mm"
    return formatter
}()

func log(_ message: String) {
    let line = "\(Date()) \(message)\n"
    let data = line.data(using: .utf8) ?? Data()
    if let handle = FileHandle(forWritingAtPath: logPath) {
        handle.seekToEndOfFile()
        handle.write(data)
        handle.closeFile()
    } else {
        try? line.write(toFile: logPath, atomically: true, encoding: .utf8)
    }
}

func scriptPath() -> String {
    if let resources = Bundle.main.resourcePath {
        let bundled = resources + "/balance.py"
        if FileManager.default.fileExists(atPath: bundled) {
            return bundled
        }
    }
    return "balance.py"
}

func runScript() throws -> Payload {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: pythonPath)
    process.arguments = [scriptPath(), "--json"]
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    process.environment = ProcessInfo.processInfo.environment

    let watchdog = DispatchWorkItem {
        if process.isRunning {
            process.terminate()
        }
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + 90, execute: watchdog)

    try process.run()
    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    watchdog.cancel()

    guard process.terminationStatus == 0 else {
        let detail = String(data: errData, encoding: .utf8) ?? ""
        let message = detail.isEmpty ? "python3 退出码 \(process.terminationStatus)" : detail.trimmingCharacters(in: .whitespacesAndNewlines)
        throw NSError(domain: "LLMBalance", code: Int(process.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: message])
    }
    return try JSONDecoder().decode(Payload.self, from: outData)
}

// MARK: - Palette

enum Level {
    case ok, warn, crit, err

    init(status: String) {
        switch status {
        case "ok": self = .ok
        case "warn": self = .warn
        case "crit": self = .crit
        default: self = .err
        }
    }

    var rank: Int {
        switch self {
        case .ok: return 0
        case .warn: return 1
        case .err: return 2
        case .crit: return 3
        }
    }

    var base: NSColor {
        switch self {
        case .ok: return .systemGreen
        case .warn, .err: return .systemOrange
        case .crit: return .systemRed
        }
    }

    var ink: NSColor {
        switch self {
        case .ok: return deepened(.systemGreen, 0.30)
        case .warn, .err: return deepened(.systemOrange, 0.28)
        case .crit: return deepened(.systemRed, 0.12)
        }
    }

    var badge: String {
        switch self {
        case .ok: return "全部正常"
        case .warn: return "需要留意"
        case .crit: return "额度不足"
        case .err: return "部分异常"
        }
    }

    var symbol: String {
        switch self {
        case .ok: return "checkmark"
        case .warn, .crit: return "exclamationmark"
        case .err: return "xmark"
        }
    }
}

func deepened(_ base: NSColor, _ lightFraction: CGFloat) -> NSColor {
    NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return base
        }
        var result = base
        appearance.performAsCurrentDrawingAppearance {
            if let rgb = base.usingColorSpace(.sRGB),
               let mixed = rgb.blended(withFraction: lightFraction, of: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)) {
                result = mixed
            }
        }
        return result
    }
}

func translucent(_ base: NSColor, _ alpha: CGFloat) -> NSColor {
    NSColor(name: nil) { appearance in
        var result = base
        appearance.performAsCurrentDrawingAppearance {
            result = base.withAlphaComponent(alpha)
        }
        return result
    }
}

func dynamicColor(_ dark: NSColor, _ light: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
    }
}

func solid(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
    NSColor(calibratedRed: r, green: g, blue: b, alpha: 1)
}

let popupBackgroundColor = dynamicColor(solid(0.085, 0.085, 0.100), solid(0.95, 0.95, 0.965))
let cardFillColor = dynamicColor(solid(0.145, 0.145, 0.165), solid(1.0, 1.0, 1.0))
let cardStrokeColor = dynamicColor(solid(0.26, 0.26, 0.30), solid(0.84, 0.84, 0.87))
let pillFillColor = dynamicColor(solid(0.22, 0.22, 0.25), solid(0.90, 0.90, 0.93))
let trackFillColor = dynamicColor(solid(0.25, 0.25, 0.29), solid(0.86, 0.86, 0.89))
let secondaryInk = dynamicColor(solid(0.82, 0.82, 0.86), solid(0.25, 0.25, 0.29))
let tertiaryInk = dynamicColor(solid(0.62, 0.62, 0.68), solid(0.42, 0.42, 0.47))

func remainingLevel(_ ratio: Double) -> Level {
    let remaining = 1 - ratio
    if remaining < 0.10 { return .crit }
    if remaining < 0.30 { return .warn }
    return .ok
}

func balanceLevel(_ amount: Double) -> Level {
    if amount < 10 { return .crit }
    if amount < 100 { return .warn }
    return .ok
}

func providerLevel(_ result: ProviderResult) -> Level {
    guard result.ok else { return .err }
    var level = Level.ok
    func bump(_ next: Level) {
        if next.rank > level.rank { level = next }
    }
    for window in result.windows ?? [] {
        if let ratio = window.usedRatio { bump(remainingLevel(ratio)) }
    }
    for balance in result.balances ?? [] {
        if let total = balance.total.flatMap(Double.init) { bump(balanceLevel(total)) }
    }
    return level
}

// MARK: - Typography & drawing helpers

func sysFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.systemFont(ofSize: size, weight: weight)
}

func monoFont(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
}

func text(_ string: String, font: NSFont, color: NSColor) -> NSAttributedString {
    NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
}

func textWidth(_ string: NSAttributedString) -> CGFloat {
    ceil(string.size().width)
}

func drawText(_ string: NSAttributedString, x: CGFloat, centerY: CGFloat) {
    string.draw(at: NSPoint(x: x, y: centerY - string.size().height / 2))
}

func drawTextRight(_ string: NSAttributedString, right: CGFloat, centerY: CGFloat) {
    string.draw(at: NSPoint(x: right - textWidth(string), y: centerY - string.size().height / 2))
}

func symbolImage(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
}

func formatCount(_ value: Double) -> String {
    if value == value.rounded() && abs(value) < 1e12 {
        return String(format: "%.0f", value)
    }
    return String(format: "%.1f", value)
}

enum ErrorText {
    static func attributed(_ message: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        style.lineBreakMode = .byWordWrapping
        return NSAttributedString(string: message, attributes: [
            .font: sysFont(11.5, .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
    }

    static func height(_ message: String) -> CGFloat {
        let rect = attributed(message).boundingRect(
            with: NSSize(width: menuWidth - 40, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height)
    }
}

enum Metrics {
    static let cardGap: CGFloat = 3
    static let padTop: CGFloat = 10
    static let padBottom: CGFloat = 10
    static let headerH: CGFloat = 20
    static let windowGap: CGFloat = 8
    static let line1H: CGFloat = 16
    static let lineGap1: CGFloat = 4
    static let barH: CGFloat = 6
    static let lineGap2: CGFloat = 5
    static let metaH: CGFloat = 14
    static let windowBlock = windowGap + line1H + lineGap1 + barH + lineGap2 + metaH
    static let balanceGap: CGFloat = 8
    static let balanceH: CGFloat = 28
    static let extraGap: CGFloat = 8
    static let extraH: CGFloat = 20
    static let emptyH: CGFloat = 15
    static let errorGap: CGFloat = 8
}

// MARK: - Menu rows

enum RowKind {
    case masthead(status: String, failed: Bool)
    case provider(ProviderResult)
    case error(String)
    case loading
    case notice(String)
    case text(String)
    case footer(String)
}

enum LineText {
    static func attributed(_ line: String) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 2
        return NSAttributedString(string: line, attributes: [
            .font: monoFont(12, .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
    }

    static func height(_ line: String) -> CGFloat {
        let rect = attributed(line).boundingRect(
            with: NSSize(width: menuWidth - 40, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height)
    }
}

final class RowView: NSView {
    private let kind: RowKind
    private let spinner = NSProgressIndicator()
    var providerName: String?

    private var contentLeft: CGFloat { 20 }
    private var contentRight: CGFloat { bounds.width - 20 }
    private var contentWidth: CGFloat { contentRight - contentLeft }

    init(kind: RowKind) {
        self.kind = kind
        super.init(frame: NSRect(x: 0, y: 0, width: menuWidth, height: RowView.height(for: kind)))
        autoresizingMask = []
        if case .loading = kind {
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.isIndeterminate = true
            spinner.frame = NSRect(x: 19, y: 14, width: 16, height: 16)
            addSubview(spinner)
            spinner.startAnimation(nil)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        nextResponder?.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        nextResponder?.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        nextResponder?.mouseUp(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            paint()
        }
    }

    private static func height(for kind: RowKind) -> CGFloat {
        switch kind {
        case .masthead:
            return 38
        case .provider(let result):
            return providerHeight(result)
        case .error(let message):
            return Metrics.cardGap + Metrics.padTop + Metrics.headerH + Metrics.errorGap + ErrorText.height(message) + Metrics.padBottom + Metrics.cardGap
        case .loading:
            return 46
        case .notice:
            return 42
        case .text(let line):
            return LineText.height(line) + 8
        case .footer:
            return 28
        }
    }

    private static func providerHeight(_ result: ProviderResult) -> CGFloat {
        var body: CGFloat = 0
        if result.ok {
            let windows = result.windows ?? []
            let balances = result.balances ?? []
            let extras = result.extras ?? []
            body += CGFloat(windows.count) * Metrics.windowBlock
            body += CGFloat(balances.count) * (Metrics.balanceGap + Metrics.balanceH)
            body += CGFloat(extras.count) * (Metrics.extraGap + Metrics.extraH)
            if windows.isEmpty && balances.isEmpty && extras.isEmpty {
                body += Metrics.balanceGap + Metrics.emptyH
            }
        } else {
            body += Metrics.errorGap + ErrorText.height(result.error ?? "未知错误")
        }
        return Metrics.cardGap + Metrics.padTop + Metrics.headerH + body + Metrics.padBottom + Metrics.cardGap
    }

    private func paint() {
        switch kind {
        case .masthead(let status, let failed):
            paintMasthead(status: status, failed: failed)
        case .provider(let result):
            paintProvider(result)
        case .error(let message):
            paintError(message)
        case .loading:
            paintLoading()
        case .notice(let message):
            paintNotice(message)
        case .text(let line):
            paintText(line)
        case .footer(let stamp):
            paintFooter(stamp)
        }
    }

    private func paintMasthead(status: String, failed: Bool) {
        let level = failed ? Level.err : Level(status: status)
        let centerY: CGFloat = 19

        let markRect = NSRect(x: 14, y: 9, width: 20, height: 20)
        translucent(.controlAccentColor, 0.16).setFill()
        NSBezierPath(roundedRect: markRect, xRadius: 6, yRadius: 6).fill()
        if let image = symbolImage("chart.bar.fill", size: 10.5, weight: .semibold, color: .controlAccentColor) {
            let size = image.size
            image.draw(in: NSRect(x: markRect.midX - size.width / 2, y: markRect.midY - size.height / 2, width: size.width, height: size.height))
        }
        drawText(text("LLM Balance", font: sysFont(13.5, .semibold), color: .labelColor), x: 41, centerY: centerY)

        let caption = text(failed ? "查询失败" : level.badge, font: sysFont(11, .semibold), color: level.ink)
        let pillWidth = 19 + textWidth(caption) + 9
        let pillRect = NSRect(x: bounds.width - 14 - pillWidth, y: 9, width: pillWidth, height: 20)
        translucent(level.base, 0.16).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 10, yRadius: 10).fill()
        level.ink.setFill()
        NSBezierPath(ovalIn: NSRect(x: pillRect.minX + 8, y: centerY - 3, width: 6, height: 6)).fill()
        drawText(caption, x: pillRect.minX + 19, centerY: centerY)
    }

    private func paintCard(_ level: Level) {
        let rect = NSRect(x: Metrics.cardGap, y: Metrics.cardGap, width: bounds.width - Metrics.cardGap * 2, height: bounds.height - Metrics.cardGap * 2)
        let path = NSBezierPath(roundedRect: rect, xRadius: 11, yRadius: 11)
        let tinted = level != .ok
        if tinted {
            translucent(level.base, 0.16).setFill()
        } else {
            cardFillColor.setFill()
        }
        path.fill()
        if tinted {
            translucent(level.base, 0.50).setStroke()
        } else {
            cardStrokeColor.setStroke()
        }
        path.lineWidth = 1
        path.stroke()
    }

    private func paintHeader(icon: String, level: Level, name: String, tag: String, centerY: CGFloat) {
        let iconRect = NSRect(x: contentLeft, y: centerY - 9, width: 18, height: 18)
        translucent(level.base, 0.18).setFill()
        NSBezierPath(ovalIn: iconRect).fill()
        if let image = symbolImage(icon, size: 9.5, weight: .bold, color: level.ink) {
            let size = image.size
            image.draw(in: NSRect(x: iconRect.midX - size.width / 2, y: iconRect.midY - size.height / 2, width: size.width, height: size.height))
        }
        drawText(text(name, font: sysFont(13.5, .semibold), color: .labelColor), x: contentLeft + 26, centerY: centerY)

        guard !tag.isEmpty else { return }
        let tinted = level != .ok
        let caption = text(tag, font: sysFont(10.5, .medium), color: tinted ? level.ink : secondaryInk)
        let width = textWidth(caption) + 16
        let rect = NSRect(x: contentRight - width, y: centerY - 9, width: width, height: 18)
        if tinted {
            translucent(level.base, 0.20).setFill()
        } else {
            pillFillColor.setFill()
        }
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        drawText(caption, x: rect.minX + 8, centerY: centerY)
    }

    private func paintProvider(_ result: ProviderResult) {
        let level = providerLevel(result)
        paintCard(level)
        let headCenter = Metrics.cardGap + Metrics.padTop + Metrics.headerH / 2

        var tagParts: [String] = []
        if !result.ok {
            tagParts = ["查询失败"]
        } else {
            if let kind = result.kindLabel, !kind.isEmpty { tagParts.append(kind) }
            if let plan = result.plan, !plan.isEmpty { tagParts.append(plan) }
        }
        paintHeader(icon: level.symbol, level: level, name: result.display, tag: tagParts.joined(separator: " · "), centerY: headCenter)

        let windows = result.windows ?? []
        let balances = result.balances ?? []
        let extras = result.extras ?? []
        var y = Metrics.cardGap + Metrics.padTop + Metrics.headerH

        if !result.ok {
            let message = result.error ?? "未知错误"
            y += Metrics.errorGap
            ErrorText.attributed(message).draw(with: NSRect(x: contentLeft, y: y, width: contentWidth, height: ErrorText.height(message)),
                                              options: [.usesLineFragmentOrigin, .usesFontLeading])
            return
        }

        for window in windows {
            paintWindow(window, top: y)
            y += Metrics.windowBlock
        }
        for balance in balances {
            paintBalance(balance, top: y)
            y += Metrics.balanceGap + Metrics.balanceH
        }
        for extra in extras {
            paintExtra(extra, top: y)
            y += Metrics.extraGap + Metrics.extraH
        }
        if windows.isEmpty && balances.isEmpty && extras.isEmpty {
            y += Metrics.balanceGap
            drawText(text("接口未返回任何额度 / 余额字段", font: sysFont(11.5, .regular), color: tertiaryInk),
                     x: contentLeft, centerY: y + Metrics.emptyH / 2)
        }
    }

    private func segmentColor(_ state: Level, _ index: Int) -> NSColor {
        index == 0 ? state.ink : state.ink.withAlphaComponent(0.45)
    }

    // Two decimals below 10% so small monthly shares stay readable.
    private func formatPercent(_ ratio: Double) -> String {
        let clamped = min(max(ratio, 0), 1) * 100
        return clamped < 10 ? String(format: "%.2f%%", clamped) : String(format: "%.1f%%", clamped)
    }

    private func paintWindow(_ window: QuotaWindow, top: CGFloat) {
        let lineTop = top + Metrics.windowGap
        let lineCenter = lineTop + Metrics.line1H / 2
        drawText(text(window.label, font: sysFont(12, .medium), color: .labelColor), x: contentLeft, centerY: lineCenter)

        let state = window.usedRatio.map { remainingLevel($0) } ?? .ok
        let headline = NSMutableAttributedString()
        headline.append(text("剩余 ", font: sysFont(11, .regular), color: tertiaryInk))
        if let ratio = window.usedRatio {
            let remaining = max(0, 1 - ratio)
            headline.append(text(String(format: "%.1f%%", remaining * 100), font: monoFont(12.5, .semibold), color: state.ink))
        } else {
            headline.append(text("—", font: monoFont(12.5, .semibold), color: tertiaryInk))
        }
        drawTextRight(headline, right: contentRight, centerY: lineCenter)

        let barRect = NSRect(x: contentLeft, y: lineTop + Metrics.line1H + Metrics.lineGap1, width: contentWidth, height: Metrics.barH)
        let radius = Metrics.barH / 2
        trackFillColor.setFill()
        NSBezierPath(roundedRect: barRect, xRadius: radius, yRadius: radius).fill()
        // A stacked bar splits the used part into labelled shares: first share in the
        // state colour, later shares in a lighter tint of it, remainder stays the track.
        let segments = (window.segments ?? []).filter { $0.ratio > 0 }
        if !segments.isEmpty {
            let sum = segments.reduce(0) { $0 + $1.ratio }
            let totalWidth = min(contentWidth, max(Metrics.barH, contentWidth * CGFloat(min(max(sum, 0), 1))))
            var x = barRect.minX
            for (index, segment) in segments.enumerated() {
                let width = index == segments.count - 1
                    ? barRect.minX + totalWidth - x
                    : totalWidth * CGFloat(segment.ratio / sum)
                segmentColor(state, index).setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: barRect.minY, width: width, height: barRect.height), xRadius: radius, yRadius: radius).fill()
                x += width
            }
        } else if let ratio = window.usedRatio, ratio > 0 {
            let clamped = min(max(ratio, 0), 1)
            let width = min(contentWidth, max(Metrics.barH, contentWidth * CGFloat(clamped)))
            state.ink.setFill()
            NSBezierPath(roundedRect: NSRect(x: barRect.minX, y: barRect.minY, width: width, height: barRect.height), xRadius: radius, yRadius: radius).fill()
        }

        let metaCenter = barRect.maxY + Metrics.lineGap2 + Metrics.metaH / 2
        let meta = NSMutableAttributedString()
        if !segments.isEmpty {
            for (index, segment) in segments.enumerated() {
                if index > 0 {
                    meta.append(text("    ", font: sysFont(11, .regular), color: .labelColor))
                }
                meta.append(text("● ", font: sysFont(9, .regular), color: segmentColor(state, index)))
                meta.append(text(segment.label + " ", font: sysFont(11, .regular), color: secondaryInk))
                meta.append(text(formatPercent(segment.ratio), font: monoFont(11, .regular), color: .labelColor))
            }
        } else if let used = window.used, let total = window.total {
            meta.append(text("已用 ", font: sysFont(11, .regular), color: secondaryInk))
            meta.append(text("\(formatCount(used)) / \(formatCount(total))", font: monoFont(11, .regular), color: .labelColor))
        } else if let ratio = window.usedRatio {
            meta.append(text("已用 ", font: sysFont(11, .regular), color: secondaryInk))
            meta.append(text(formatPercent(ratio), font: monoFont(11, .regular), color: .labelColor))
        }
        if meta.length > 0 {
            drawText(meta, x: contentLeft, centerY: metaCenter)
        }
        if let date = window.reset?.date {
            let caption = text("重置 " + resetFormatter.string(from: date), font: monoFont(11, .regular), color: secondaryInk)
            drawTextRight(caption, right: contentRight, centerY: metaCenter)
        }
    }

    private func paintBalance(_ balance: Balance, top: CGFloat) {
        let centerY = top + Metrics.balanceGap + Metrics.balanceH / 2
        let value = balance.total.flatMap { Double($0) }
        let state = value.map { balanceLevel($0) } ?? .ok

        let currency = text(balance.currency, font: sysFont(10.5, .semibold), color: secondaryInk)
        let pillWidth = textWidth(currency) + 12
        let pillRect = NSRect(x: contentLeft, y: centerY - 8.5, width: pillWidth, height: 17)
        pillFillColor.setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 5, yRadius: 5).fill()
        drawText(currency, x: pillRect.minX + 6, centerY: centerY)

        let amountString = value.map { String(format: "%.2f", $0) } ?? (balance.total ?? "未知")
        let amount = text(amountString, font: monoFont(21, .semibold), color: value == nil ? tertiaryInk : state.ink)
        drawText(amount, x: pillRect.maxX + 7, centerY: centerY)

        let detail = NSMutableAttributedString()
        if let topped = balance.toppedUp {
            detail.append(text("充值 ", font: sysFont(11, .regular), color: tertiaryInk))
            detail.append(text(topped, font: monoFont(11, .regular), color: .labelColor))
        }
        if let granted = balance.granted {
            if detail.length > 0 {
                detail.append(text("  ·  ", font: sysFont(11, .regular), color: tertiaryInk))
            }
            detail.append(text("赠送 ", font: sysFont(11, .regular), color: tertiaryInk))
            detail.append(text(granted, font: monoFont(11, .regular), color: .labelColor))
        }
        if detail.length > 0 {
            drawTextRight(detail, right: contentRight, centerY: centerY)
        }
    }

    private func paintExtra(_ extra: String, top: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let caption = NSAttributedString(string: extra, attributes: [
            .font: monoFont(11, .regular),
            .foregroundColor: secondaryInk,
            .paragraphStyle: style,
        ])
        let lineHeight = ceil(caption.size().height)
        let width = min(textWidth(caption), contentWidth - 16) + 16
        let rect = NSRect(x: contentLeft, y: top + Metrics.extraGap, width: width, height: Metrics.extraH)
        pillFillColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        caption.draw(with: NSRect(x: rect.minX + 8, y: rect.minY + (Metrics.extraH - lineHeight) / 2, width: width - 16, height: lineHeight),
                     options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func paintError(_ message: String) {
        let level = Level.err
        paintCard(level)
        let headCenter = Metrics.cardGap + Metrics.padTop + Metrics.headerH / 2
        paintHeader(icon: level.symbol, level: level, name: "查询失败", tag: "", centerY: headCenter)
        let y = Metrics.cardGap + Metrics.padTop + Metrics.headerH + Metrics.errorGap
        ErrorText.attributed(message).draw(with: NSRect(x: contentLeft, y: y, width: contentWidth, height: ErrorText.height(message)),
                                          options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    private func paintLoading() {
        drawText(text("正在查询 …", font: sysFont(12.5, .medium), color: .labelColor), x: 42, centerY: 23)
    }

    private func paintNotice(_ message: String) {
        drawText(text(message, font: sysFont(12, .regular), color: secondaryInk), x: 20, centerY: 21)
    }

    private func paintText(_ line: String) {
        LineText.attributed(line).draw(with: NSRect(x: 20, y: 4, width: menuWidth - 40, height: LineText.height(line)),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    private func paintFooter(_ stamp: String) {
        let line = text("上次刷新 \(stamp) · 每 \(Int(refreshInterval)) 秒自动刷新", font: monoFont(11, .regular), color: tertiaryInk)
        drawText(line, x: 20, centerY: 15)
    }
}

// MARK: - App

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class HairlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.5).setFill()
        dirtyRect.fill()
    }
}

final class PopoverContainerView: NSView {
    var onShortcut: ((String) -> Void)?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            popupBackgroundColor.setFill()
            dirtyRect.fill()
        }
        super.draw(dirtyRect)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onShortcut?("escape")
            return
        }
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r": onShortcut?("refresh"); return
            case "c": onShortcut?("copy"); return
            case "q": onShortcut?("quit"); return
            default: break
            }
        }
        super.keyDown(with: event)
    }
}

final class DraggableStackView: NSView {
    private struct Item {
        let name: String?
        let view: RowView
        let height: CGFloat
    }

    private var items: [Item] = []
    private var visualOrder: [Int] = []
    private var activeIndex: Int = -1
    private var downIndex: Int = -1
    private var downPoint: NSPoint = .zero
    private var downOriginY: CGFloat = 0
    private(set) var isDragging = false
    var onReorder: (([String]) -> Void)?

    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setItems(_ rows: [(name: String?, view: RowView)]) {
        for sub in subviews { sub.removeFromSuperview() }
        items = rows.map { Item(name: $0.name, view: $0.view, height: $0.view.frame.height) }
        visualOrder = Array(items.indices)
        for item in items {
            addSubview(item.view)
        }
        let h = items.reduce(0) { $0 + $1.height }
        frame = NSRect(x: frame.origin.x, y: frame.origin.y, width: menuWidth, height: h)
        layoutVisual(animated: false, keepIndex: -1)
    }

    private func slotYs() -> [CGFloat] {
        var ys = [CGFloat](repeating: 0, count: items.count)
        var y: CGFloat = 0
        for idx in visualOrder {
            ys[idx] = y
            y += items[idx].height
        }
        return ys
    }

    private func layoutVisual(animated: Bool, keepIndex: Int) {
        let ys = slotYs()
        for i in items.indices where i != keepIndex {
            let target = NSPoint(x: 0, y: ys[i])
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    items[i].view.animator().setFrameOrigin(target)
                }
            } else {
                items[i].view.setFrameOrigin(target)
            }
        }
    }

    private func hitItem(at p: NSPoint) -> Int? {
        for idx in visualOrder.reversed() where items[idx].view.frame.contains(p) {
            return idx
        }
        return nil
    }

    private func autoScrollIfNeeded(_ p: NSPoint) {
        guard let sv = enclosingScrollView else { return }
        let clip = sv.contentView
        let visMinY = clip.bounds.minY
        let visH = clip.bounds.height
        let maxScroll = max(0, frame.height - visH)
        var target: CGFloat?
        if p.y < visMinY + 28 {
            target = max(0, visMinY - 14)
        } else if p.y > visMinY + visH - 28 {
            target = min(maxScroll, visMinY + 14)
        }
        if let ty = target, abs(ty - visMinY) > 0.5 {
            clip.scroll(to: NSPoint(x: 0, y: ty))
            sv.reflectScrolledClipView(clip)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !isDragging, let hit = hitItem(at: p), items[hit].name != nil {
            NSCursor.openHand.set()
        } else if !isDragging {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if !isDragging { NSCursor.arrow.set() }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        activeIndex = -1
        isDragging = false
        guard items.count >= 2, let hit = hitItem(at: p), items[hit].name != nil else {
            downIndex = -1
            return
        }
        downIndex = hit
        downPoint = p
        downOriginY = items[hit].view.frame.origin.y
    }

    override func mouseDragged(with event: NSEvent) {
        guard downIndex >= 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        if !isDragging {
            guard abs(p.y - downPoint.y) >= 4 else { return }
            isDragging = true
            activeIndex = downIndex
            let dv = items[activeIndex].view
            dv.alphaValue = 0.88
            addSubview(dv, positioned: .above, relativeTo: nil)
            NSCursor.closedHand.set()
        }
        autoScrollIfNeeded(p)
        let totalH = items.reduce(0) { $0 + $1.height }
        let maxY = max(0, totalH - items[activeIndex].height)
        let newY = min(max(downOriginY + (p.y - downPoint.y), -6), maxY + 6)
        items[activeIndex].view.setFrameOrigin(NSPoint(x: 0, y: newY))

        let others = visualOrder.filter { $0 != activeIndex }
        var cy: CGFloat = 0
        var centers: [CGFloat] = []
        for i in others {
            centers.append(cy + items[i].height / 2)
            cy += items[i].height
        }
        let draggedCenter = newY + items[activeIndex].height / 2
        var insertAt = others.count
        for (j, center) in centers.enumerated() where draggedCenter < center {
            insertAt = j
            break
        }
        var newOrder = others
        newOrder.insert(activeIndex, at: insertAt)
        if newOrder != visualOrder {
            visualOrder = newOrder
            layoutVisual(animated: true, keepIndex: activeIndex)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard downIndex >= 0 else { return }
        let wasDragging = isDragging
        let finishedActive = activeIndex
        if wasDragging, finishedActive >= 0 {
            items[finishedActive].view.alphaValue = 1.0
            layoutVisual(animated: false, keepIndex: -1)
        }
        downIndex = -1
        activeIndex = -1
        isDragging = false
        NSCursor.arrow.set()
        guard wasDragging, finishedActive >= 0 else { return }
        let names = visualOrder.compactMap { items[$0].name }
        if names.count == items.count {
            onReorder?(names)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var scrollView: NSScrollView!
    private var providerStack: DraggableStackView!
    private var copyButton: NSButton?
    private let worker = DispatchQueue(label: "local.llm-balance.refresh")
    private var timer: Timer?
    private var refreshing = false
    private var lastText = ""
    private var lastResults: [ProviderResult] = []
    private var lastStatus = "ok"
    private var lastError: String?
    private var lastRefresh: Date?
    private var lastTitleByName: [String: TitleSegment] = [:]
    private var providerOrder: [String] = []

    private let orderDefaultsKey = "providerOrder"

    func applicationDidFinishLaunching(_ notification: Notification) {
        providerOrder = UserDefaults.standard.stringArray(forKey: orderDefaultsKey) ?? []
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        setupPopover()
        setStatus([TitleSegment(text: "余额 …", level: "ok")])
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        log("launched")
        if CommandLine.arguments.contains("--show-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self = self, !self.popover.isShown else { return }
                self.openPopup()
            }
        }
    }

    private func setupPopover() {
        let container = PopoverContainerView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 200))

        let sv = NSScrollView(frame: container.bounds)
        sv.drawsBackground = false
        sv.borderType = .noBorder
        sv.hasVerticalScroller = true
        sv.autohidesScrollers = true
        sv.scrollerStyle = .overlay
        let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 200))
        sv.documentView = doc
        container.addSubview(sv)
        scrollView = sv

        let stack = DraggableStackView(frame: .zero)
        stack.onReorder = { [weak self] names in self?.applyDragOrder(names) }
        doc.addSubview(stack)
        providerStack = stack

        container.onShortcut = { [weak self] action in
            guard let self = self else { return }
            switch action {
            case "escape": self.closePopup()
            case "refresh": self.refreshNow()
            case "copy": self.copyAll()
            case "quit": self.quit()
            default: break
            }
        }

        let vc = NSViewController()
        vc.view = container
        let po = NSPopover()
        po.contentViewController = vc
        po.behavior = .transient
        po.animates = false
        po.delegate = self
        po.contentSize = NSSize(width: menuWidth, height: 200)
        popover = po
    }

    @objc private func statusItemClicked() {
        log("status item clicked")
        if popover != nil && popover.isShown {
            closePopup()
        } else {
            openPopup()
        }
    }

    private func openPopup() {
        rebuildMenu()
        guard let button = statusItem.button else {
            log("no status item button")
            return
        }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        if let container = popover.contentViewController?.view {
            container.window?.makeFirstResponder(container)
        }
        log("popup opened height=\(Int(popover.contentSize.height))")
        refresh()
    }

    private func closePopup() {
        guard popover != nil, popover.isShown else { return }
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        log("popup closed")
    }

    private func refresh() {
        guard !refreshing else { return }
        refreshing = true
        worker.async {
            do {
                let payload = try runScript()
                DispatchQueue.main.async { self.apply(payload) }
            } catch {
                let message = (error as NSError).userInfo[NSLocalizedDescriptionKey] as? String ?? error.localizedDescription
                DispatchQueue.main.async { self.applyError(message) }
            }
        }
    }

    private func sortByProviderOrder(_ results: [ProviderResult]) -> [ProviderResult] {
        var rank: [String: Int] = [:]
        for (i, name) in providerOrder.enumerated() where rank[name] == nil { rank[name] = i }
        return results.enumerated().sorted { a, b in
            let ra = rank[a.element.name] ?? Int.max
            let rb = rank[b.element.name] ?? Int.max
            if ra != rb { return ra < rb }
            return a.offset < b.offset
        }.map { $0.element }
    }

    private func cacheTitleSegments(results: [ProviderResult], segments: [TitleSegment]?) {
        guard let segments = segments else { return }
        let nonSep = segments.filter { ($0.level ?? "") != "sep" }
        guard nonSep.count == results.count else { return }
        for (i, r) in results.enumerated() { lastTitleByName[r.name] = nonSep[i] }
    }

    private func currentTitleSegments() -> [TitleSegment] {
        var out: [TitleSegment] = []
        for r in lastResults where lastTitleByName[r.name] != nil {
            if !out.isEmpty { out.append(TitleSegment(text: " · ", level: "sep")) }
            out.append(lastTitleByName[r.name]!)
        }
        if out.isEmpty {
            return [TitleSegment(text: "余额 …", level: "ok")]
        }
        return out
    }

    private func applyDragOrder(_ names: [String]) {
        let visible = Set(names)
        providerOrder = names + providerOrder.filter { !visible.contains($0) }
        UserDefaults.standard.set(providerOrder, forKey: orderDefaultsKey)
        lastResults = sortByProviderOrder(lastResults)
        log("reordered \(names.joined(separator: ","))")
        setStatus(currentTitleSegments())
        rebuildMenu()
    }

    private func apply(_ payload: Payload) {
        refreshing = false
        let results = payload.results ?? []
        cacheTitleSegments(results: results, segments: payload.segments)
        lastResults = sortByProviderOrder(results)
        lastText = payload.text
        let failures = results.filter { !$0.ok }
        if !failures.isEmpty {
            let details = failures.map { "\($0.display): \($0.error ?? "unknown")" }.joined(separator: "; ")
            // A transient failure right after a good snapshot keeps the last title; the
            // panel still shows the error so nothing is hidden.
            if lastError == nil, let lastRefresh = lastRefresh, Date().timeIntervalSince(lastRefresh) < staleGrace {
                rebuildMenu()
                log("degraded \(payload.title) — \(details)")
                return
            }
            lastStatus = payload.status
            lastRefresh = Date()
            let titleSegments = currentTitleSegments()
            show(titleSegments.count > 1 ? titleSegments : (payload.segments ?? [TitleSegment(text: payload.title, level: payload.status)]))
            log("failed \(payload.title) — \(details)")
            return
        }
        lastStatus = payload.status
        lastError = nil
        lastRefresh = Date()
        let titleSegments = currentTitleSegments()
        show(titleSegments)
        log("ok \(titleSegments.map { $0.text }.joined())")
    }

    private func applyError(_ message: String) {
        refreshing = false
        // A whole-script failure right after a good snapshot (network blip, watchdog kill)
        // keeps the last title and menu; only a persistent failure switches to "!".
        if lastError == nil, let lastRefresh = lastRefresh, Date().timeIntervalSince(lastRefresh) < staleGrace {
            log("degraded (script) \(message)")
            return
        }
        lastError = message
        lastStatus = "err"
        lastResults = []
        show([TitleSegment(text: "余额 !", level: "err")])
        log("error \(message)")
    }

    private func show(_ segments: [TitleSegment]?) {
        rebuildMenu()
        if let segments = segments { setStatus(segments) }
    }

    // Each segment carries its own level so one low provider does not tint the whole
    // title: "ok" and separators get no colour attribute and follow the menu bar.
    private func setStatus(_ segments: [TitleSegment]) {
        let title = NSMutableAttributedString()
        for segment in segments {
            var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.menuBarFont(ofSize: 0)]
            switch segment.level {
            case "crit":
                attributes[.foregroundColor] = NSColor.systemRed
            case "warn", "err":
                attributes[.foregroundColor] = NSColor.systemOrange
            default:
                break
            }
            title.append(NSAttributedString(string: segment.text, attributes: attributes))
        }
        statusItem.button?.attributedTitle = title
    }

    private func makeActionButton(_ title: String, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        b.font = sysFont(11)
        return b
    }

    private func rebuildMenu() {
        guard popover != nil, let doc = scrollView.documentView, let stack = providerStack else { return }
        if stack.isDragging { return }
        let savedScrollY = scrollView.contentView.bounds.origin.y
        for sub in doc.subviews where sub !== stack { sub.removeFromSuperview() }

        var y: CGFloat = 0
        let masthead = RowView(kind: .masthead(status: lastStatus, failed: lastError != nil))
        masthead.setFrameOrigin(NSPoint(x: 0, y: y))
        doc.addSubview(masthead)
        y += masthead.frame.height

        let line = HairlineView(frame: NSRect(x: 14, y: y, width: menuWidth - 28, height: 1))
        doc.addSubview(line)
        y += 1

        var rows: [(name: String?, view: RowView)] = []
        if let error = lastError {
            rows = [(nil, RowView(kind: .error(error)))]
        } else if lastText.isEmpty && lastResults.isEmpty {
            rows = [(nil, RowView(kind: lastRefresh == nil ? .loading : .notice("未找到已配置的提供商")))]
        } else if !lastResults.isEmpty {
            rows = lastResults.map { r in (r.name, RowView(kind: .provider(r))) }
        } else {
            for rawLine in lastText.split(separator: "\n", omittingEmptySubsequences: false) {
                let text = String(rawLine)
                guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                rows.append((nil, RowView(kind: .text(text))))
            }
        }
        stack.setItems(rows)
        stack.setFrameOrigin(NSPoint(x: 0, y: y))
        y += stack.frame.height

        let stamp = lastRefresh.map { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short) } ?? "—"
        let footer = RowView(kind: .footer(stamp))
        footer.setFrameOrigin(NSPoint(x: 0, y: y))
        doc.addSubview(footer)
        y += footer.frame.height + 2

        let barH: CGFloat = 26
        let quitBtn = makeActionButton("退出", action: #selector(quit))
        quitBtn.setFrameSize(NSSize(width: 46, height: 22))
        quitBtn.setFrameOrigin(NSPoint(x: menuWidth - 20 - quitBtn.frame.width, y: y + 2))
        let copyBtn = makeActionButton("复制", action: #selector(copyAll))
        copyBtn.setFrameSize(NSSize(width: 46, height: 22))
        copyBtn.setFrameOrigin(NSPoint(x: quitBtn.frame.minX - 6 - copyBtn.frame.width, y: y + 2))
        let refreshBtn = makeActionButton("立即刷新", action: #selector(refreshNow))
        refreshBtn.setFrameSize(NSSize(width: 62, height: 22))
        refreshBtn.setFrameOrigin(NSPoint(x: copyBtn.frame.minX - 6 - refreshBtn.frame.width, y: y + 2))
        for b in [quitBtn, copyBtn, refreshBtn] { doc.addSubview(b) }
        copyButton = copyBtn

        let hint = NSTextField(labelWithString: "拖动卡片调整顶栏顺序")
        hint.font = sysFont(11)
        hint.textColor = tertiaryInk
        hint.frame = NSRect(x: 20, y: y + 4, width: max(0, refreshBtn.frame.minX - 26), height: 18)
        hint.lineBreakMode = .byTruncatingTail
        doc.addSubview(hint)
        y += barH + 6

        doc.frame = NSRect(x: 0, y: 0, width: menuWidth, height: y)
        let maxH = max(240, (NSScreen.main?.visibleFrame.height ?? 900) - 40)
        let panelH = min(y, maxH)
        scrollView.frame = NSRect(x: 0, y: 0, width: menuWidth, height: panelH)
        popover.contentSize = NSSize(width: menuWidth, height: panelH)
        let maxScroll = max(0, y - panelH)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(maxScroll, savedScrollY)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    @objc private func refreshNow() {
        refresh()
    }

    @objc private func copyAll() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lastText, forType: .string)
        guard let btn = copyButton else { return }
        btn.title = "已复制"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak btn] in
            btn?.title = "复制"
        }
    }

    @objc private func quit() {
        timer?.invalidate()
        log("quit")
        NSApp.terminate(nil)
    }
}

if CommandLine.arguments.contains("--once") {
    do {
        let payload = try runScript()
        print(payload.title)
        print("status: \(payload.status)")
        print(payload.text)
    } catch {
        let message = (error as NSError).userInfo[NSLocalizedDescriptionKey] as? String ?? error.localizedDescription
        print("ERROR: \(message)")
        exit(1)
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
