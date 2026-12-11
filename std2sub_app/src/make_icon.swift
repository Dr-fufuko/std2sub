// 生成 AppIcon.iconset 里的各尺寸 PNG：用法 make_icon <iconset 目录>
// 图案：左上是放在规则网格"模板切片"上的标准头像（青色细线，MNI），
// 右下是倾斜、形状不同的个体头像（白色），背景网格在个体一侧被形变（FNIRT），
// 虚线箭头把标准脑上的坐标（青色准星）带到个体脑上（黄色准星）：std → sub。
// F：左上规则网格里的"标准脑"（MNI）→ 弯箭头 → 右下形变网格里的"个体脑"，两个脑上的准星指同一位置
// G：网格从左边的规则（标准空间）逐渐形变到右边包住头部（个体空间），准星落在脑上
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(calibratedRed: r, green: g, blue: b, alpha: a) }
func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage {
    let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [color]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
}
func smooth(_ t: CGFloat) -> CGFloat { let x = min(1, max(0, t)); return x * x * (3 - 2 * x) }
func shadow(_ s: CGFloat, _ a: CGFloat = 0.35) {
    let sh = NSShadow(); sh.shadowColor = NSColor.black.withAlphaComponent(a)
    sh.shadowOffset = NSSize(width: 0, height: -s * 0.010); sh.shadowBlurRadius = s * 0.025; sh.set()
}
// 黄色准星（深色描边），r 为圆环半径
func crosshair(_ c: NSPoint, _ r: CGFloat, _ s: CGFloat, color: NSColor = rgb(1.0, 0.82, 0.25), lw: CGFloat) {
    func shape() -> NSBezierPath {
        let p = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        let e = r * 1.75, g = r * 0.45
        for (dx, dy) in [(1.0, 0.0), (-1.0, 0.0), (0.0, 1.0), (0.0, -1.0)] {
            p.move(to: NSPoint(x: c.x + CGFloat(dx) * g, y: c.y + CGFloat(dy) * g))
            p.line(to: NSPoint(x: c.x + CGFloat(dx) * e, y: c.y + CGFloat(dy) * e))
        }
        p.lineCapStyle = .round; return p
    }
    let o = shape(); o.lineWidth = lw + max(1, s * 0.016 * min(1, lw / (s * 0.018) + 0.2)); rgb(0.08, 0.10, 0.30, 0.65).setStroke(); o.stroke()
    let p = shape(); p.lineWidth = lw; color.setStroke(); p.stroke()
    let d = max(1, lw * 0.75)
    color.setFill(); NSBezierPath(ovalIn: NSRect(x: c.x - d, y: c.y - d, width: 2 * d, height: 2 * d)).fill()
}
// 网格：warp 给出每个点的位置
func drawGrid(_ rect: NSRect, n: Int, lw: CGFloat, color: NSColor, warp: (NSPoint) -> NSPoint) {
    let g = NSBezierPath(); g.lineWidth = lw
    for i in 0...n {
        let t = CGFloat(i) / CGFloat(n)
        for vertical in [true, false] {
            for j in 0...80 {
                let u = CGFloat(j) / 80
                let q = vertical ? NSPoint(x: rect.minX + t * rect.width, y: rect.minY + u * rect.height)
                                 : NSPoint(x: rect.minX + u * rect.width, y: rect.minY + t * rect.height)
                let p = warp(q)
                if j == 0 { g.move(to: p) } else { g.line(to: p) }
            }
        }
    }
    color.setStroke(); g.stroke()
}
func bulge(_ p: NSPoint, c: NSPoint, R: CGFloat, k: CGFloat) -> NSPoint {
    let dx = p.x - c.x, dy = p.y - c.y, d = sqrt(dx * dx + dy * dy) / R
    let f = 1 + k * exp(-d * d * 1.5)
    return NSPoint(x: c.x + dx * f, y: c.y + dy * f)
}


func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(colors: [rgb(0.17, 0.22, 0.56), rgb(0.09, 0.11, 0.33), rgb(0.05, 0.06, 0.19)])!.draw(in: path, angle: -70)
    let big = s >= 100
    let gridLW = max(0.6, s * 0.0055)
    let cyan = rgb(0.45, 0.82, 1.0)
    // 小尺寸（<100px）线条加粗一档，保证 Dock / Finder 里看得清
    let stdW: NSFont.Weight = big ? .ultraLight : .regular
    let subW: NSFont.Weight = big ? .thin : .medium
    let lineK: CGFloat = big ? 0.72 : 1.0

    // 两个头像的位置与形状
    let stdC = NSPoint(x: s * 0.355, y: s * 0.640)
    let subC = NSPoint(x: s * 0.590, y: s * 0.455)
    let ang: CGFloat = -8, sx: CGFloat = 0.94, sy: CGFloat = 1.00   // 个体：倾斜、比例略不同
    let subSize: CGFloat = 0.39
    let rel = NSPoint(x: 0.64, y: 0.70)                             // 准星在头像里的相对位置（脑区）

    // 背景网格：左上规则（标准空间），右下按个体头像形变
    NSGraphicsContext.saveGraphicsState(); path.addClip()
    drawGrid(rect, n: 9, lw: gridLW, color: rgb(0.50, 0.80, 1.0, 0.20)) { q in
        let w = smooth(((q.x - rect.minX) - (q.y - rect.minY)) / rect.width * 1.4 + 0.45)
        let b = bulge(q, c: subC, R: s * 0.33, k: 0.30)
        let wave = sin((q.x / s) * 10 + (q.y / s) * 5) * s * 0.016
        return NSPoint(x: q.x + (b.x - q.x) * w, y: q.y + (b.y - q.y + wave) * w)
    }
    NSGraphicsContext.restoreGraphicsState()

    let ghost = symbol("brain.head.profile", size: s * 0.34, weight: stdW, color: cyan)
    let gR = NSRect(x: stdC.x - ghost.size.width / 2, y: stdC.y - ghost.size.height / 2, width: ghost.size.width, height: ghost.size.height)
    do {
        // 标准模板卡片：规则网格的浅色方块，像一张 MNI 切片
        let card = NSRect(x: stdC.x - s * 0.180, y: stdC.y - s * 0.190, width: s * 0.345, height: s * 0.375)
        let cp = NSBezierPath(roundedRect: card, xRadius: s * 0.045, yRadius: s * 0.045)
        NSGraphicsContext.saveGraphicsState(); path.addClip(); shadow(s, 0.30)
        rgb(0.20, 0.30, 0.62, 0.92).setFill(); cp.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGraphicsContext.saveGraphicsState(); cp.addClip()
        drawGrid(card, n: 6, lw: gridLW, color: rgb(0.55, 0.85, 1.0, 0.35)) { $0 }
        NSGraphicsContext.restoreGraphicsState()
        cyan.withAlphaComponent(0.55).setStroke(); cp.lineWidth = max(1, s * 0.006); cp.stroke()
    }
    ghost.draw(in: gR, from: .zero, operation: .sourceOver, fraction: 1.0)

    // 个体头像：白色、粗线、倾斜变形
    let sub = symbol("brain.head.profile", size: s * subSize, weight: subW, color: .white)
    NSGraphicsContext.saveGraphicsState(); shadow(s)
    let t = NSAffineTransform()
    t.translateX(by: subC.x, yBy: subC.y); t.rotate(byDegrees: ang); t.scaleX(by: sx, yBy: sy); t.concat()
    sub.draw(in: NSRect(x: -sub.size.width / 2, y: -sub.size.height / 2, width: sub.size.width, height: sub.size.height))
    NSGraphicsContext.restoreGraphicsState()

    // 对应点
    let pStd = NSPoint(x: gR.minX + rel.x * gR.width, y: gR.minY + rel.y * gR.height)
    let lx = (rel.x - 0.5) * sub.size.width * sx, ly = (rel.y - 0.5) * sub.size.height * sy
    let a = ang * .pi / 180
    let pSub = NSPoint(x: subC.x + lx * cos(a) - ly * sin(a), y: subC.y + lx * sin(a) + ly * cos(a))

    // 虚线弧箭头 std → sub（大尺寸才画）
    if big {
        let from = NSPoint(x: pStd.x + s * 0.035, y: pStd.y + s * 0.030)
        let to = NSPoint(x: pSub.x + s * 0.015, y: pSub.y + s * 0.065)
        let c1 = NSPoint(x: from.x + s * 0.10, y: from.y + s * 0.10), c2 = NSPoint(x: to.x + s * 0.02, y: to.y + s * 0.12)
        let arc = NSBezierPath(); arc.move(to: from); arc.curve(to: to, controlPoint1: c1, controlPoint2: c2)
        arc.lineWidth = max(1, s * 0.012 * lineK); arc.lineCapStyle = .round
        arc.setLineDash([s * 0.020, s * 0.018], count: 2, phase: 0)
        rgb(1.0, 0.82, 0.25, 0.95).setStroke(); arc.stroke()
        let dir = atan2(to.y - c2.y, to.x - c2.x), h = s * 0.034
        let hd = NSBezierPath()
        hd.move(to: NSPoint(x: to.x - h * cos(dir - 0.5), y: to.y - h * sin(dir - 0.5)))
        hd.line(to: to)
        hd.line(to: NSPoint(x: to.x - h * cos(dir + 0.5), y: to.y - h * sin(dir + 0.5)))
        hd.lineWidth = max(1, s * 0.013 * lineK); hd.lineCapStyle = .round; hd.lineJoinStyle = .round; hd.stroke()
    }
    // 标准点：青色小准星；个体点：黄色准星
    crosshair(pStd, s * 0.024, s, color: cyan, lw: max(1, s * 0.011 * lineK))
    crosshair(pSub, s * 0.044, s, lw: max(1, s * 0.018 * lineK))
    rgb(1, 1, 1, 0.12).setStroke(); path.lineWidth = max(1, s * 0.006); path.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: outDir.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: outDir.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
