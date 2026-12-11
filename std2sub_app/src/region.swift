// 把 atlas 中的一整个脑区从 MNI 空间转换到被试 T1 空间。
//
// 做法（与 applywarp 最近邻插值的“拉取”原理相同）：
//   1. 取脑区外接框（外扩 2 个体素）内所有 atlas 体素中心，用 std2imgcoord 一次性算出它们在 T1 中的位置
//      （std2imgcoord 正向求值很快，约 10 万点/秒）；
//   2. 每个 atlas 体素格（8 个角点）在 T1 中是一个变形的六面体。对落在其中的每个 T1 体素中心，
//      用牛顿法反解三线性插值，得到它在 MNI 中的位置；
//   3. 该位置最近的 atlas 体素属于这个脑区，就把这个 T1 体素记入 mask。
// FNIRT 形变场的样条节点间距为 10 mm，1 mm 采样下三线性近似误差可忽略。

import Foundation
import simd

/// atlas 里的一个脑区，带上计算所需的 atlas 数据
struct RegionSpec {
    let atlasID: String
    let atlasTitle: String
    let label: Int
    let name: String
    let labels: [UInt16]
    let dims: SIMD3<Int>
    let affine: simd_double4x4
    var key: String { "\(atlasID):\(label)" }
}

/// 二值 mask（某个空间的体素网格）
struct MaskVolume {
    let nx: Int, ny: Int, nz: Int
    let data: [UInt8]
    let affine: simd_double4x4
    let inverse: simd_double4x4
    let count: Int
    let voxelVolume: Double          // mm³
    let centroid: SIMD3<Double>      // 世界坐标 (mm)

    var volume: Double { Double(count) * voxelVolume }
    var centroidVoxel: SIMD3<Double> { (inverse * SIMD4(centroid, 1)).xyz }

    init(nx: Int, ny: Int, nz: Int, data: [UInt8], affine: simd_double4x4) {
        self.nx = nx; self.ny = ny; self.nz = nz; self.data = data
        self.affine = affine; self.inverse = affine.inverse
        let c0 = affine.columns.0.xyz, c1 = affine.columns.1.xyz, c2 = affine.columns.2.xyz
        voxelVolume = abs(simd_dot(c0, simd_cross(c1, c2)))
        var n = 0
        var sum = SIMD3<Double>(0, 0, 0)
        for k in 0..<nz { for j in 0..<ny { for i in 0..<nx where data[i + nx * (j + ny * k)] != 0 {
            n += 1; sum += SIMD3(Double(i), Double(j), Double(k))
        } } }
        count = n
        centroid = n > 0 ? (affine * SIMD4(sum / Double(n), 1)).xyz : SIMD3(0, 0, 0)
    }

    @inline(__always)
    func contains(voxel v: SIMD3<Double>) -> Bool {
        let i = Int(v.x.rounded()), j = Int(v.y.rounded()), k = Int(v.z.rounded())
        guard i >= 0, j >= 0, k >= 0, i < nx, j < ny, k < nz else { return false }
        return data[i + nx * (j + ny * k)] != 0
    }

    /// 某个 atlas 脑区在 atlas 自身网格上的 mask（用于 MNI 视图显示）
    static func fromAtlas(_ r: RegionSpec) -> MaskVolume {
        let lab = UInt16(clamping: r.label)
        return MaskVolume(nx: r.dims.x, ny: r.dims.y, nz: r.dims.z, data: r.labels.map { $0 == lab ? 1 : 0 }, affine: r.affine)
    }
}

/// 脑区外接框内的 atlas 体素中心（世界坐标），作为 std2imgcoord 的输入
struct RegionSampling {
    let lo: SIMD3<Int>
    let n: SIMD3<Int>
    let text: String
    var pointCount: Int { n.x * n.y * n.z }
}

func regionSampling(_ r: RegionSpec, margin: Int = 2) -> RegionSampling? {
    let lab = UInt16(clamping: r.label)
    let nx = r.dims.x, ny = r.dims.y, nz = r.dims.z
    var lo = SIMD3<Int>(Int.max, Int.max, Int.max), hi = SIMD3<Int>(-1, -1, -1)
    for k in 0..<nz { for j in 0..<ny { for i in 0..<nx where r.labels[i + nx * (j + ny * k)] == lab {
        lo = SIMD3(min(lo.x, i), min(lo.y, j), min(lo.z, k))
        hi = SIMD3(max(hi.x, i), max(hi.y, j), max(hi.z, k))
    } } }
    guard hi.x >= 0 else { return nil }
    lo = SIMD3(max(0, lo.x - margin), max(0, lo.y - margin), max(0, lo.z - margin))
    hi = SIMD3(min(nx - 1, hi.x + margin), min(ny - 1, hi.y + margin), min(nz - 1, hi.z + margin))
    let n = hi &- lo &+ 1
    var s = ""
    s.reserveCapacity(n.x * n.y * n.z * 16)
    func num(_ v: Double) -> String {
        let rv = v.rounded()
        return abs(v - rv) < 1e-9 ? String(Int(rv)) : String(format: "%.4f", v)
    }
    for k in 0..<n.z { for j in 0..<n.y { for i in 0..<n.x {
        let w = (r.affine * SIMD4(Double(lo.x + i), Double(lo.y + j), Double(lo.z + k), 1)).xyz
        s += num(w.x); s += " "; s += num(w.y); s += " "; s += num(w.z); s += "\n"
    } } }
    return RegionSampling(lo: lo, n: n, text: s)
}

/// 解析 std2imgcoord -vox 的输出（每行 3 个数）
func parseVoxelList(_ text: String, expected: Int) -> [SIMD3<Double>]? {
    var out: [SIMD3<Double>] = []
    out.reserveCapacity(expected)
    for line in text.split(whereSeparator: \.isNewline) {
        let p = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard p.count == 3, let a = Double(p[0]), let b = Double(p[1]), let c = Double(p[2]) else { continue }
        out.append(SIMD3(a, b, c))
    }
    return out.count == expected ? out : nil
}

/// 由采样点在 T1 中的位置，拉取出 T1 网格上的脑区 mask
func pullRegionMask(_ r: RegionSpec, sampling sp: RegionSampling, t1Positions P: [SIMD3<Double>],
                    t1Dims: SIMD3<Int>, t1Affine: simd_double4x4) -> MaskVolume {
    let lab = UInt16(clamping: r.label)
    let ax = r.dims.x, ay = r.dims.y, az = r.dims.z
    let tx = t1Dims.x, ty = t1Dims.y, tz = t1Dims.z
    var mask = [UInt8](repeating: 0, count: tx * ty * tz)
    let n = sp.n
    @inline(__always) func pidx(_ i: Int, _ j: Int, _ k: Int) -> Int { i + n.x * (j + n.y * k) }
    @inline(__always) func atlasLabel(_ i: Int, _ j: Int, _ k: Int) -> UInt16 {
        guard i >= 0, j >= 0, k >= 0, i < ax, j < ay, k < az else { return 0 }
        return r.labels[i + ax * (j + ay * k)]
    }

    var corner = [SIMD3<Double>](repeating: .zero, count: 8)
    for c in 0..<max(0, n.z - 1) { for b in 0..<max(0, n.y - 1) { for a in 0..<max(0, n.x - 1) {
        // 只处理至少有一个角点属于该脑区的格子
        var any = false
        for d in 0..<8 where !any {
            any = atlasLabel(sp.lo.x + a + (d & 1), sp.lo.y + b + ((d >> 1) & 1), sp.lo.z + c + ((d >> 2) & 1)) == lab
        }
        guard any else { continue }
        var mn = SIMD3<Double>(repeating: .infinity), mx = SIMD3<Double>(repeating: -.infinity)
        for d in 0..<8 {
            let p = P[pidx(a + (d & 1), b + ((d >> 1) & 1), c + ((d >> 2) & 1))]
            corner[d] = p
            mn = simd_min(mn, p); mx = simd_max(mx, p)
        }
        let i0 = max(0, Int(ceil(mn.x))), i1 = min(tx - 1, Int(floor(mx.x)))
        let j0 = max(0, Int(ceil(mn.y))), j1 = min(ty - 1, Int(floor(mx.y)))
        let k0 = max(0, Int(ceil(mn.z))), k1 = min(tz - 1, Int(floor(mx.z)))
        if i0 > i1 || j0 > j1 || k0 > k1 { continue }
        for k in k0...k1 { for j in j0...j1 { for i in i0...i1 {
            let ti = i + tx * (j + ty * k)
            if mask[ti] != 0 { continue }
            let q = SIMD3(Double(i), Double(j), Double(k))
            // 牛顿法反解三线性插值 F(u) = q
            var u = SIMD3<Double>(0.5, 0.5, 0.5)
            var ok = false
            for _ in 0..<8 {
                var f = SIMD3<Double>.zero, du = f, dv = f, dw = f
                for d in 0..<8 {
                    let bx = d & 1, by = (d >> 1) & 1, bz = (d >> 2) & 1
                    let wx = bx == 1 ? u.x : 1 - u.x, wy = by == 1 ? u.y : 1 - u.y, wz = bz == 1 ? u.z : 1 - u.z
                    let sx: Double = bx == 1 ? 1 : -1, sy: Double = by == 1 ? 1 : -1, sz: Double = bz == 1 ? 1 : -1
                    let p = corner[d]
                    f += p * (wx * wy * wz)
                    du += p * (sx * wy * wz)
                    dv += p * (wx * sy * wz)
                    dw += p * (wx * wy * sz)
                }
                let e = f - q
                if simd_length(e) < 1e-4 { ok = true; break }
                let J = simd_double3x3(columns: (du, dv, dw))
                guard abs(J.determinant) > 1e-12 else { break }
                u -= J.inverse * e
                if simd_length(u) > 10 { break }
            }
            guard ok, u.min() >= -1e-6, u.max() <= 1 + 1e-6 else { continue }
            let m = SIMD3<Double>(Double(sp.lo.x + a), Double(sp.lo.y + b), Double(sp.lo.z + c)) + u
            if atlasLabel(Int(m.x.rounded()), Int(m.y.rounded()), Int(m.z.rounded())) == lab { mask[ti] = 1 }
        } } }
    } } }
    return MaskVolume(nx: tx, ny: ty, nz: tz, data: mask, affine: t1Affine)
}

/// 以 T1 的头信息为模板，把 mask 存成 uint8 的 .nii.gz（与 T1 同一网格，可直接在 FSLeyes 中叠加）
func writeMaskNifti(_ m: MaskVolume, like t1: URL, to out: URL) throws {
    let raw = [UInt8](try Data(contentsOf: t1))
    let gz = raw.count > 2 && raw[0] == 0x1f && raw[1] == 0x8b
    var h = Array((gz ? try gunzipPrefix(raw, count: 348) : raw).prefix(348))
    guard h.count >= 348 else { throw RunError.message("T1 header too short") }
    let le = UInt32(h[0]) | UInt32(h[1]) << 8 | UInt32(h[2]) << 16 | UInt32(h[3]) << 24
    let swap: Bool
    if le == 348 { swap = false } else if le.byteSwapped == 348 { swap = true } else {
        throw RunError.message(tr("只支持 NIfTI-1 格式的 T1 来保存脑区 mask。", "Saving region masks needs a NIfTI-1 T1 image."))
    }
    func put16(_ o: Int, _ v: Int16) {
        let u = swap ? UInt16(bitPattern: v).byteSwapped : UInt16(bitPattern: v)
        h[o] = UInt8(u & 0xff); h[o + 1] = UInt8(u >> 8)
    }
    func put32(_ o: Int, _ u0: UInt32) {
        let u = swap ? u0.byteSwapped : u0
        for b in 0..<4 { h[o + b] = UInt8((u >> (8 * UInt32(b))) & 0xff) }
    }
    func putF(_ o: Int, _ v: Float) { put32(o, v.bitPattern) }
    put16(40, 3)
    for o in stride(from: 48, through: 54, by: 2) { put16(o, 1) }
    put16(68, 0)          // intent_code
    put16(70, 2)          // datatype = uint8
    put16(72, 8)          // bitpix
    putF(108, 352)        // vox_offset
    putF(112, 1); putF(116, 0)      // scl_slope / scl_inter
    putF(124, 1); putF(128, 0)      // cal_max / cal_min
    let desc = Array("std2sub region mask".utf8)
    for b in 0..<80 { h[148 + b] = b < desc.count ? desc[b] : 0 }
    h[344] = 0x6e; h[345] = 0x2b; h[346] = 0x31; h[347] = 0   // "n+1"
    var bytes = Data(h)
    bytes.append(contentsOf: [0, 0, 0, 0])
    bytes.append(contentsOf: m.data)

    let plain = out.deletingPathExtension()       // xxx.nii
    try bytes.write(to: plain)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
    p.arguments = ["-f", "-n", plain.path]
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { throw RunError.message("gzip failed") }
}

// MARK: - 界面使用的脑区数据

/// 用户选中的一个 atlas 脑区
struct RegionChoice: Hashable, Identifiable {
    let atlasID: String
    let label: Int
    let name: String
    var id: String { "\(atlasID):\(label)" }
}

/// 一个脑区的转换结果
struct RegionResult: Identifiable {
    let choice: RegionChoice
    let atlasTitle: String
    let mniCount: Int
    let mniVolume: Double
    let mniCentroid: SIMD3<Double>
    let nl: MaskVolume
    let lin: MaskVolume
    let nlFile: URL?
    let linFile: URL?
    let dice: Double              // 非线性与线性结果的重叠
    var id: String { choice.id }
}

/// 脑区的代表点：质心在脑区内就用质心，否则用离质心最近的脑区体素（C 形脑区的质心可能落在外面）
func representativePoint(_ m: MaskVolume) -> SIMD3<Double>? {
    guard m.count > 0 else { return nil }
    let cv = m.centroidVoxel
    if m.contains(voxel: cv) { return m.centroid }
    var best = Double.infinity
    var bi = SIMD3<Double>(0, 0, 0)
    for k in 0..<m.nz { for j in 0..<m.ny { for i in 0..<m.nx where m.data[i + m.nx * (j + m.ny * k)] != 0 {
        let v = SIMD3(Double(i), Double(j), Double(k))
        let d = simd_length_squared(v - cv)
        if d < best { best = d; bi = v }
    } } }
    return (m.affine * SIMD4(bi, 1)).xyz
}

func maskDice(_ a: MaskVolume, _ b: MaskVolume) -> Double {
    guard a.data.count == b.data.count, a.count + b.count > 0 else { return 0 }
    var both = 0
    a.data.withUnsafeBufferPointer { pa in b.data.withUnsafeBufferPointer { pb in
        for i in 0..<pa.count where pa[i] != 0 && pb[i] != 0 { both += 1 }
    } }
    return 2 * Double(both) / Double(a.count + b.count)
}

func safeFileComponent(_ s: String) -> String {
    let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
    let mapped = String(s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    return String(mapped.prefix(60))
}

func fmtVolume(_ mm3: Double) -> String {
    let f = NumberFormatter()
    f.numberStyle = .decimal
    f.maximumFractionDigits = 0
    return (f.string(from: NSNumber(value: mm3)) ?? String(format: "%.0f", mm3)) + " mm³"
}
