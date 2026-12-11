// 三视图（冠状 / 矢状 / 轴位）浏览器、atlas 查询与叠加显示。
// 所有切面都在世界坐标（RAS, mm）中重采样，因此斜切的 T1 也能正确显示；
// 采用神经学显示习惯：屏幕右侧 = 被试右侧（R），矢状面前方（A）在左。

import SwiftUI
import AppKit
import simd

// MARK: - Atlas

struct LabelAtlas: Identifiable {
    let id: String
    let title: String
    let nx: Int, ny: Int, nz: Int
    let data: [UInt16]
    let affine: simd_double4x4
    let inverse: simd_double4x4
    let names: [Int: String]
    let colors: [SIMD3<Float>]   // 下标 = 标签值

    static func load(id: String, title: String, dir: URL) throws -> LabelAtlas {
        let vol = try loadNifti(dir.appendingPathComponent("\(id).nii.gz"))
        let data = vol.data.map { UInt16(clamping: Int($0.rounded())) }
        var names: [Int: String] = [:]
        let txt = try String(contentsOf: dir.appendingPathComponent("\(id).txt"), encoding: .utf8)
        for line in txt.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 1)
            if parts.count == 2, let v = Int(parts[0]) { names[v] = String(parts[1]) }
        }
        let maxLabel = Int(data.max() ?? 0)
        let colors = (0...maxLabel).map { v -> SIMD3<Float> in
            let c = NSColor(calibratedHue: CGFloat((Double(v) * 0.618033988749895).truncatingRemainder(dividingBy: 1)),
                            saturation: 0.55 + 0.35 * CGFloat((v * 7) % 5) / 4, brightness: 0.95, alpha: 1)
            return SIMD3(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
        }
        return LabelAtlas(id: id, title: title, nx: vol.nx, ny: vol.ny, nz: vol.nz, data: data,
                          affine: vol.affine, inverse: vol.inverse, names: names, colors: colors)
    }

    @inline(__always)
    func label(voxel v: SIMD3<Double>) -> Int {
        let i = Int(v.x.rounded()), j = Int(v.y.rounded()), k = Int(v.z.rounded())
        guard i >= 0, j >= 0, k >= 0, i < nx, j < ny, k < nz else { return 0 }
        return Int(data[i + nx * (j + ny * k)])
    }

    func label(atWorld w: SIMD3<Double>) -> Int { label(voxel: (inverse * SIMD4(w, 1)).xyz) }

    /// 所在位置没有标签时，在 radius mm 内找最近的脑区
    func nearest(atWorld w: SIMD3<Double>, radius: Double = 6) -> (label: Int, distance: Double)? {
        let c = (inverse * SIMD4(w, 1)).xyz
        let vs = SIMD3(simd_length(affine.columns.0.xyz), simd_length(affine.columns.1.xyz), simd_length(affine.columns.2.xyz))
        let ri = Int(ceil(radius / vs.x)), rj = Int(ceil(radius / vs.y)), rk = Int(ceil(radius / vs.z))
        let ci = Int(c.x.rounded()), cj = Int(c.y.rounded()), ck = Int(c.z.rounded())
        var best: (Int, Double)?
        for k in (ck - rk)...(ck + rk) { for j in (cj - rj)...(cj + rj) { for i in (ci - ri)...(ci + ri) {
            guard i >= 0, j >= 0, k >= 0, i < nx, j < ny, k < nz else { continue }
            let lab = Int(data[i + nx * (j + ny * k)])
            if lab == 0 { continue }
            let d = simd_length((affine * SIMD4(Double(i), Double(j), Double(k), 1)).xyz - w)
            if d <= radius, best == nil || d < best!.1 { best = (lab, d) }
        } } }
        return best
    }

    func describe(atWorld w: SIMD3<Double>) -> (text: String, inside: Bool) {
        let lab = label(atWorld: w)
        if lab > 0 { return (names[lab] ?? "#\(lab)", true) }
        if let (n, d) = nearest(atWorld: w) {
            let nm = names[n] ?? "#\(n)", dd = String(format: "%.1f", d)
            return (tr("未标记（最近：\(nm)，\(dd) mm）", "Unlabeled (nearest: \(nm), \(dd) mm)"), false)
        }
        return (tr("未标记（6 mm 内无脑区）", "Unlabeled (no region within 6 mm)"), false)
    }
}

// MARK: - 切面几何

enum Plane: Int, CaseIterable {
    case coronal, sagittal, axial

    var hAxis: Int { self == .sagittal ? 1 : 0 }
    var vAxis: Int { self == .axial ? 1 : 2 }
    var normal: Int { switch self { case .sagittal: return 0; case .coronal: return 1; case .axial: return 2 } }
    var hFlip: Bool { self == .sagittal }          // 矢状面：前方在左
    var title: String {
        switch self {
        case .coronal: return tr("冠状", "Cor")
        case .sagittal: return tr("矢状", "Sag")
        case .axial: return tr("轴位", "Axi")
        }
    }
    var leftLabel: String { switch self { case .sagittal: return "A"; default: return "L" } }
    var rightLabel: String { switch self { case .sagittal: return "P"; default: return "R" } }
    var topLabel: String { self == .axial ? "A" : "S" }
    var bottomLabel: String { self == .axial ? "P" : "I" }
    var axisName: String { ["x", "y", "z"][normal] }
}

struct Grid {
    let lo: SIMD3<Double>
    let hi: SIMD3<Double>
    let step: Double
    let n: SIMD3<Int>

    init(volume: Volume) {
        let b = volume.worldBounds
        let step = min(max(volume.voxelSize.min(), 0.5), 2.0)
        let n = SIMD3<Int>(Int(ceil((b.hi.x - b.lo.x) / step)), Int(ceil((b.hi.y - b.lo.y) / step)), Int(ceil((b.hi.z - b.lo.z) / step)))
        self.lo = b.lo
        self.step = step
        self.n = n
        self.hi = b.lo + SIMD3<Double>(Double(n.x), Double(n.y), Double(n.z)) * step
    }

    init(lo: SIMD3<Double>, step: Double, n: SIMD3<Int>) {
        self.lo = lo; self.step = step; self.n = n
        self.hi = lo + SIMD3<Double>(Double(n.x), Double(n.y), Double(n.z)) * step
    }

    /// 以 center 为中心放大 factor 倍（视野不超出原始范围）
    func zoomed(_ factor: Double, center: SIMD3<Double>) -> Grid {
        guard factor > 1.001 else { return self }
        var newLo = lo
        var newN = n
        for a in 0..<3 {
            let full = hi[a] - lo[a]
            let ext = full / factor
            var start = center[a] - ext / 2
            start = min(max(start, lo[a]), hi[a] - ext)
            newLo[a] = start
            newN[a] = max(1, Int(ceil(ext / step)))
        }
        return Grid(lo: newLo, step: step, n: newN)
    }

    func size(_ p: Plane) -> (w: Int, h: Int) { (n[p.hAxis], n[p.vAxis]) }

    /// 世界坐标 → 切面上的归一化位置 (0...1，左上角为原点)
    func uv(_ w: SIMD3<Double>, _ p: Plane) -> CGPoint {
        let h = p.hAxis, v = p.vAxis
        let u = p.hFlip ? (hi[h] - w[h]) / (hi[h] - lo[h]) : (w[h] - lo[h]) / (hi[h] - lo[h])
        return CGPoint(x: u, y: (hi[v] - w[v]) / (hi[v] - lo[v]))
    }

    /// 切面上的归一化位置 → 世界坐标（法向坐标沿用 base）
    func world(_ uv: CGPoint, _ p: Plane, base: SIMD3<Double>) -> SIMD3<Double> {
        var w = base
        let h = p.hAxis, v = p.vAxis
        let u = min(max(Double(uv.x), 0), 1), t = min(max(Double(uv.y), 0), 1)
        w[h] = p.hFlip ? hi[h] - u * (hi[h] - lo[h]) : lo[h] + u * (hi[h] - lo[h])
        w[v] = hi[v] - t * (hi[v] - lo[v])
        return w
    }

    func mmToUnit(_ mm: Double, _ p: Plane) -> Double { mm / (hi[p.hAxis] - lo[p.hAxis]) }
}

func renderSlice(_ vol: Volume, grid g: Grid, plane p: Plane, cursor: SIMD3<Double>,
                 overlay: LabelAtlas?, alpha: Float, mask: MaskVolume? = nil,
                 maskColor: SIMD3<Float> = SIMD3(1.0, 0.78, 0.15)) -> CGImage? {
    let (w, h) = g.size(p)
    guard w > 0, h > 0 else { return nil }
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let ha = p.hAxis, va = p.vAxis
    var dh = SIMD3<Double>(0, 0, 0); dh[ha] = p.hFlip ? -g.step : g.step
    var dv = SIMD3<Double>(0, 0, 0); dv[va] = -g.step
    var origin = cursor
    origin[ha] = p.hFlip ? g.hi[ha] - 0.5 * g.step : g.lo[ha] + 0.5 * g.step
    origin[va] = g.hi[va] - 0.5 * g.step

    let m = vol.inverse
    let lin = simd_double3x3(columns: (m.columns.0.xyz, m.columns.1.xyz, m.columns.2.xyz))
    let vh = lin * dh, vv = lin * dv
    let v0 = (m * SIMD4(origin, 1)).xyz
    let scale = 255 / (vol.hi - vol.lo), lo = vol.lo

    var ov0 = SIMD3<Double>(0, 0, 0), ovh = ov0, ovv = ov0
    if let a = overlay {
        let am = a.inverse
        let alin = simd_double3x3(columns: (am.columns.0.xyz, am.columns.1.xyz, am.columns.2.xyz))
        ov0 = (am * SIMD4(origin, 1)).xyz; ovh = alin * dh; ovv = alin * dv
    }
    var mv0 = SIMD3<Double>(0, 0, 0), mvh = mv0, mvv = mv0
    var inside = [Bool]()
    if let mk = mask {
        let mm = mk.inverse
        let mlin = simd_double3x3(columns: (mm.columns.0.xyz, mm.columns.1.xyz, mm.columns.2.xyz))
        mv0 = (mm * SIMD4(origin, 1)).xyz; mvh = mlin * dh; mvv = mlin * dv
        inside = [Bool](repeating: false, count: w * h)
    }

    px.withUnsafeMutableBufferPointer { buf in
        for j in 0..<h {
            var v = v0 + vv * Double(j)
            var ov = ov0 + ovv * Double(j)
            var mv = mv0 + mvv * Double(j)
            for i in 0..<w {
                let o = (j * w + i) * 4
                var r: Float = 0, gch: Float = 0, b: Float = 0
                if let val = vol.sample(v) {
                    let gray = min(max((val - lo) * scale, 0), 255)
                    r = gray; gch = gray; b = gray
                }
                if let a = overlay {
                    let lab = a.label(voxel: ov)
                    if lab > 0 && lab < a.colors.count {
                        let c = a.colors[lab] * 255
                        r = r * (1 - alpha) + c.x * alpha
                        gch = gch * (1 - alpha) + c.y * alpha
                        b = b * (1 - alpha) + c.z * alpha
                    }
                }
                buf[o] = UInt8(r); buf[o + 1] = UInt8(gch); buf[o + 2] = UInt8(b); buf[o + 3] = 255
                v += vh
                ov += ovh
                if let mk = mask {
                    if mk.contains(voxel: mv) { inside[j * w + i] = true }
                    mv += mvh
                }
            }
        }
        // 脑区：半透明填充 + 实线轮廓
        if mask != nil {
            let c = maskColor * 255
            for j in 0..<h { for i in 0..<w where inside[j * w + i] {
                let edge = i == 0 || j == 0 || i == w - 1 || j == h - 1 ||
                    !inside[j * w + i - 1] || !inside[j * w + i + 1] || !inside[(j - 1) * w + i] || !inside[(j + 1) * w + i]
                let a: Float = edge ? 0.95 : 0.38
                let o = (j * w + i) * 4
                buf[o] = UInt8(Float(buf[o]) * (1 - a) + c.x * a)
                buf[o + 1] = UInt8(Float(buf[o + 1]) * (1 - a) + c.y * a)
                buf[o + 2] = UInt8(Float(buf[o + 2]) * (1 - a) + c.z * a)
            } }
        }
    }
    guard let provider = CGDataProvider(data: Data(px) as CFData) else { return nil }
    return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
}

// MARK: - 一个空间（MNI 或 T1）的显示状态

final class SpaceModel: ObservableObject {
    @Published private(set) var volume: Volume?
    @Published private(set) var grid: Grid?
    @Published private(set) var images: [Plane: CGImage] = [:]
    @Published private(set) var status = ""
    @Published private(set) var loadedURL: URL?
    @Published var cursor = SIMD3<Double>(0, 0, 0) { didSet { if cursor != oldValue { rerender() } } }
    @Published var overlay: LabelAtlas? { didSet { if overlay?.id != oldValue?.id { rerender() } } }
    @Published var mask: MaskVolume? { didSet { rerender() } }   // 高亮显示的脑区
    @Published var zoom: Double = 1 { didSet { if zoom != oldValue && !anchoredZoom { recenter() } } }
    var overlayAlpha: Float = 0.45
    private var fullGrid: Grid?
    private var viewCenter = SIMD3<Double>(0, 0, 0)
    private var anchoredZoom = false

    static let maxZoom = 6.0
    static let zoomLevels: [Double] = [1, 1.5, 2, 3, 4, 6]
    func zoomIn() { zoom = SpaceModel.zoomLevels.first { $0 > zoom + 0.01 } ?? zoom }
    func zoomOut() { zoom = SpaceModel.zoomLevels.last { $0 < zoom - 0.01 } ?? zoom }

    /// 滚轮 / 捏合缩放：鼠标下的那一点在屏幕上保持不动
    func zoom(by factor: Double, anchor uv: CGPoint, plane p: Plane) {
        guard let full = fullGrid, let g = grid else { return }
        let newZoom = min(max(zoom * factor, 1), SpaceModel.maxZoom)
        guard abs(newZoom - zoom) > 1e-4 else { return }
        let w = g.world(uv, p, base: cursor)
        var c = (g.lo + g.hi) / 2
        for a in [p.hAxis, p.vAxis] {
            let ext = (full.hi[a] - full.lo[a]) / newZoom
            // zoomed() 会把视野取整到整数个体素；按取整后的实际宽度定位，鼠标下的点才不会逐步漂移
            let shown = Double(max(1, Int(ceil(ext / full.step)))) * full.step
            let frac = (w[a] - g.lo[a]) / (g.hi[a] - g.lo[a])
            c[a] = w[a] - frac * shown + ext / 2
        }
        viewCenter = c
        anchoredZoom = true
        zoom = newZoom
        anchoredZoom = false
        grid = full.zoomed(zoom, center: viewCenter)
        rerender()
    }

    /// 视野中心移到光标处（放大时使用）
    func recenter() {
        viewCenter = cursor
        if let f = fullGrid { grid = f.zoomed(zoom, center: viewCenter) }
        rerender()
    }

    private var loadToken = 0

    func load(_ url: URL?) {
        guard url != loadedURL else { return }
        loadToken += 1
        let token = loadToken
        loadedURL = url
        guard let url else { volume = nil; grid = nil; fullGrid = nil; images = [:]; status = ""; return }
        status = tr("正在读取 ", "Loading ") + url.lastPathComponent + "…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try loadNifti(url) }
            DispatchQueue.main.async {
                guard token == self.loadToken else { return }
                switch result {
                case let .success(v):
                    self.volume = v
                    self.fullGrid = Grid(volume: v)
                    self.viewCenter = self.cursor
                    self.grid = self.fullGrid?.zoomed(self.zoom, center: self.cursor)
                    self.status = ""
                    self.rerender()
                case let .failure(e):
                    self.volume = nil; self.grid = nil; self.fullGrid = nil; self.images = [:]
                    self.status = tr("无法显示：", "Cannot display: ") + e.localizedDescription
                }
            }
        }
    }

    func rerender() {
        guard let v = volume, let g = grid else { return }
        var out: [Plane: CGImage] = [:]
        for p in Plane.allCases {
            if let img = renderSlice(v, grid: g, plane: p, cursor: cursor, overlay: overlay, alpha: overlayAlpha, mask: mask) { out[p] = img }
        }
        images = out
    }

    func voxel(of w: SIMD3<Double>) -> SIMD3<Double>? { volume?.toVoxel(w) }
}

struct Marker: Identifiable {
    let id: String
    let world: SIMD3<Double>
    let color: Color
    var radius: Double = 3   // mm
}

// MARK: - 视图

struct SlicePanel: View {
    @ObservedObject var space: SpaceModel
    let plane: Plane
    let markers: [Marker]
    var onUserMove: ((SIMD3<Double>) -> Void)? = nil   // 用户点击 / 拖动结束时
    var zoomPartners: [SpaceModel] = []                  // 同时显示布局下一起缩放的另一个空间

    private func fitRect(_ size: CGSize, _ img: CGImage) -> CGRect {
        let iw = CGFloat(img.width), ih = CGFloat(img.height)
        let s = min(size.width / iw, size.height / ih)
        return CGRect(x: (size.width - iw * s) / 2, y: (size.height - ih * s) / 2, width: iw * s, height: ih * s)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color.black
                if let img = space.images[plane], let g = space.grid {
                    let rect = fitRect(geo.size, img)
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                    Canvas { ctx, _ in
                        // 十字线
                        let c = g.uv(space.cursor, plane)
                        let cx = rect.minX + c.x * rect.width, cy = rect.minY + c.y * rect.height
                        var cross = Path()
                        cross.move(to: CGPoint(x: cx, y: rect.minY)); cross.addLine(to: CGPoint(x: cx, y: rect.maxY))
                        cross.move(to: CGPoint(x: rect.minX, y: cy)); cross.addLine(to: CGPoint(x: rect.maxX, y: cy))
                        ctx.stroke(cross, with: .color(Color(red: 0.2, green: 1, blue: 0.3).opacity(0.75)), lineWidth: 1)
                        // 小球：与当前切面相交的截面圆
                        for m in markers {
                            let d = abs(m.world[plane.normal] - space.cursor[plane.normal])
                            guard d < m.radius else { continue }
                            let rmm = sqrt(m.radius * m.radius - d * d)
                            let rpx = max(2.5, g.mmToUnit(rmm, plane) * rect.width)
                            let p = g.uv(m.world, plane)
                            let center = CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
                            let circle = Path(ellipseIn: CGRect(x: center.x - rpx, y: center.y - rpx, width: 2 * rpx, height: 2 * rpx))
                            ctx.fill(circle, with: .color(m.color.opacity(0.85)))
                            ctx.stroke(circle, with: .color(.white.opacity(0.9)), lineWidth: 1)
                        }
                    }
                    orientationLabels(rect)
                    Text("\(plane.title)  \(plane.axisName) = \(String(format: "%.1f", space.cursor[plane.normal]))")
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(.white.opacity(0.85))
                        .padding(5)
                }
                if !space.status.isEmpty {
                    Text(space.status).foregroundColor(.white.opacity(0.8)).font(.callout)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(ScrollZoomCatcher { factor, p in
                guard let img = space.images[plane] else { return }
                let rect = fitRect(geo.size, img)
                let uv = CGPoint(x: min(max((p.x - rect.minX) / rect.width, 0), 1),
                                 y: min(max((p.y - rect.minY) / rect.height, 0), 1))
                space.zoom(by: Double(factor), anchor: uv, plane: plane)
                for o in zoomPartners where o !== space { o.zoom = space.zoom }
            })
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard let img = space.images[plane], let g = space.grid else { return }
                let rect = fitRect(geo.size, img)
                let uv = CGPoint(x: (value.location.x - rect.minX) / rect.width, y: (value.location.y - rect.minY) / rect.height)
                space.cursor = g.world(uv, plane, base: space.cursor)
            }.onEnded { _ in onUserMove?(space.cursor) })
        }
        .clipped()
    }

    private func orientationLabels(_ rect: CGRect) -> some View {
        let style = Font.system(size: 12, weight: .bold)
        let color = Color.orange.opacity(0.9)
        return ZStack {
            Text(plane.leftLabel).font(style).foregroundColor(color).position(x: rect.minX + 9, y: rect.midY)
            Text(plane.rightLabel).font(style).foregroundColor(color).position(x: rect.maxX - 9, y: rect.midY)
            Text(plane.topLabel).font(style).foregroundColor(color).position(x: rect.midX, y: rect.minY + 9)
            Text(plane.bottomLabel).font(style).foregroundColor(color).position(x: rect.midX, y: rect.maxY - 9)
        }
    }
}

/// 鼠标在切面内时：滚轮或触控板双指捏合 → 缩放。
/// 用窗口内的事件监听实现，不拦截点击和拖动（拖动仍用来移动光标）。
struct ScrollZoomCatcher: NSViewRepresentable {
    var onZoom: (CGFloat, CGPoint) -> Void   // 缩放倍数，鼠标位置（视图坐标，左上角为原点）

    func makeNSView(context: Context) -> CatcherView { let v = CatcherView(); v.onZoom = onZoom; return v }
    func updateNSView(_ v: CatcherView, context: Context) { v.onZoom = onZoom }

    final class CatcherView: NSView {
        var onZoom: ((CGFloat, CGPoint) -> Void)?
        private var monitor: Any?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] e in
                guard let self, let w = self.window, !self.isHiddenOrHasHiddenAncestor else { return e }
                // 事件属于别的窗口时不处理；没有窗口信息的事件按鼠标当前位置判断
                if let ew = e.window, ew !== w { return e }
                let inWindow = e.window != nil ? e.locationInWindow : w.convertPoint(fromScreen: NSEvent.mouseLocation)
                let p = self.convert(inWindow, from: nil)
                guard self.bounds.contains(p) else { return e }
                let factor: CGFloat
                if e.type == .magnify {
                    factor = 1 + e.magnification
                } else {
                    // 触控板松手后的惯性滚动不再缩放
                    if !e.momentumPhase.isEmpty { return nil }
                    // 统一成"往上 / 往前推 = 放大"，与"自然滚动"设置无关
                    let dy = e.isDirectionInvertedFromDevice ? -e.scrollingDeltaY : e.scrollingDeltaY
                    if dy == 0 { return nil }
                    factor = exp(dy * (e.hasPreciseScrollingDeltas ? 0.003 : 0.12))   // 触控板 / 鼠标滚轮每格约 1.13 倍
                }
                self.onZoom?(factor, p)
                return nil
            }
        }

        deinit { if let m = monitor { NSEvent.removeMonitor(m) } }
    }
}

struct OrthoView<Info: View>: View {
    @ObservedObject var space: SpaceModel
    let markers: [Marker]
    @ViewBuilder let info: () -> Info

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                SlicePanel(space: space, plane: .coronal, markers: markers)
                SlicePanel(space: space, plane: .sagittal, markers: markers)
            }
            HStack(spacing: 4) {
                SlicePanel(space: space, plane: .axial, markers: markers)
                ScrollView { info().padding(10).frame(maxWidth: .infinity, alignment: .leading) }
                    .background(Color(nsColor: .controlBackgroundColor))
            }
        }
    }
}

func fmt3(_ v: SIMD3<Double>, _ digits: Int = 1) -> String {
    "(" + [v.x, v.y, v.z].map { String(format: "%.\(digits)f", $0) }.joined(separator: ", ") + ")"
}
