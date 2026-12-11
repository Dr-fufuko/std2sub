// 生成 AppIcon.iconset 里的各尺寸 PNG：用法 make_icon <iconset 目录>
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // 圆角底板 + 渐变
    let inset = s * 0.09
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(starting: NSColor(calibratedRed: 0.10, green: 0.42, blue: 0.80, alpha: 1),
               ending: NSColor(calibratedRed: 0.36, green: 0.20, blue: 0.70, alpha: 1))!
        .draw(in: path, angle: -60)

    // 大脑符号
    let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.42, weight: .regular)
        .applying(.init(paletteColors: [.white]))
    if let sym = NSImage(systemSymbolName: "brain.head.profile", accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) {
        let sz = sym.size
        sym.draw(in: NSRect(x: (s - sz.width) / 2, y: (s - sz.height) / 2 + s * 0.04, width: sz.width, height: sz.height))
    }

    // 定位十字：落在大脑上
    let c = NSPoint(x: s * 0.545, y: s * 0.640)
    let r = s * 0.062
    func crosshair(_ color: NSColor, _ extra: CGFloat) {
        color.setStroke()
        let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        ring.lineWidth = max(1, s * 0.020 + extra)
        ring.stroke()
        let cross = NSBezierPath()
        cross.lineWidth = max(1, s * 0.014 + extra)
        cross.lineCapStyle = .round
        cross.move(to: NSPoint(x: c.x - r * 1.75, y: c.y)); cross.line(to: NSPoint(x: c.x + r * 1.75, y: c.y))
        cross.move(to: NSPoint(x: c.x, y: c.y - r * 1.75)); cross.line(to: NSPoint(x: c.x, y: c.y + r * 1.75))
        cross.stroke()
    }
    crosshair(NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.45, alpha: 0.55), s * 0.018)   // 深色描边，保证在白线上也清楚
    crosshair(NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.25, alpha: 1), 0)
    let dot = NSBezierPath(ovalIn: NSRect(x: c.x - r * 0.28, y: c.y - r * 0.28, width: r * 0.56, height: r * 0.56))
    NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.25, alpha: 1).setFill()
    dot.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: outDir.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: outDir.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
