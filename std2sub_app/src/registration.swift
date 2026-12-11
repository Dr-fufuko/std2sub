// 自动识别 T1 文件夹里已有的配准（FLIRT 矩阵 + FNIRT 形变场），以及检查用户指定的配准文件。
//
// FNIRT 的 --cout 系数文件头里记录了：
//   sform        = 配准时 --aff 用的 FLIRT 仿射矩阵   → 可以精确找到与之配对的 .mat
//   qform 平移   = 参考图像（模板）的维度
//   intent_p1-3  = 参考图像的体素大小                → 可以确认参考空间与所选模板一致
// FNIRT 日志（--logout）里有 --in / --ref / --aff / --cout，可以确认是哪个 T1 → 哪个模板。

import Foundation
import simd

struct DetectedReg: Equatable {
    let mat: URL
    let warp: URL
    let evidence: Msg
    let fromLog: Bool
}

/// FSL 形变场的 intent_code：2006 位移场，2007 三次样条系数，2008 DCT 系数，2009 二次样条系数
private let fnirtIntents: Set<Int> = [2006, 2007, 2008, 2009]

private func warpReferenceGrid(_ h: NiftiHeader) -> (dims: [Int], vox: [Double])? {
    switch h.intent {
    case 2007, 2008, 2009:
        return ([h.qoffset.x, h.qoffset.y, h.qoffset.z].map { Int($0.rounded()) }, h.intentP.map { abs($0) })
    case 2006:
        return (h.dims, h.pixdim)
    default:
        return nil
    }
}

private func sameGrid(_ g: (dims: [Int], vox: [Double]), _ h: NiftiHeader) -> Bool {
    g.dims == h.dims && zip(g.vox, h.pixdim).allSatisfy { abs($0 - $1) < 1e-3 }
}

private func gridText(_ dims: [Int], _ vox: [Double]) -> String {
    dims.map(String.init).joined(separator: "×") + ", " + vox.map { String(format: "%g", $0) }.joined(separator: "×") + " mm"
}

func readFlirtMat(_ url: URL) -> simd_double4x4? {
    guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size < 4096,
          let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    let nums = s.split(whereSeparator: { $0 == " " || $0 == "\t" || $0.isNewline }).compactMap { Double($0) }
    guard nums.count == 16 else { return nil }
    let r = (0..<4).map { SIMD4(nums[4 * $0], nums[4 * $0 + 1], nums[4 * $0 + 2], nums[4 * $0 + 3]) }
    guard abs(r[3].x) < 1e-6, abs(r[3].y) < 1e-6, abs(r[3].z) < 1e-6, abs(r[3].w - 1) < 1e-6 else { return nil }
    return simd_double4x4(rows: r)
}

private func matsClose(_ a: simd_double4x4, _ b: simd_double4x4) -> Bool {
    for c in 0..<4 { for r in 0..<4 where abs(a[c][r] - b[c][r]) > 2e-3 { return false } }
    return true
}

/// FLIRT 矩阵作用于 FSL 坐标（体素 × 体素大小）。检查：缩放合理，且 T1 图像中心映射后落在模板视野内。
private func matPlausible(_ m: simd_double4x4, t1: NiftiHeader, ref: NiftiHeader) -> Bool {
    let lin = simd_double3x3(columns: (m.columns.0.xyz, m.columns.1.xyz, m.columns.2.xyz))
    let det = lin.determinant
    guard det > 0.2, det < 5 else { return false }
    let c = SIMD3((0..<3).map { Double(t1.dims[$0] - 1) / 2 * t1.pixdim[$0] })
    let p = (m * SIMD4(c, 1)).xyz
    for a in 0..<3 {
        let extent = Double(ref.dims[a] - 1) * ref.pixdim[a]
        if p[a] < -40 || p[a] > extent + 40 { return false }
    }
    return true
}

private struct FnirtLog {
    let file: String
    let inBase: String, refBase: String, affName: String, coutBase: String
}

private func parseFnirtLogs(in dir: URL, files: [String]) -> [FnirtLog] {
    var out: [FnirtLog] = []
    func base(_ p: String) -> String { stripNii((p as NSString).lastPathComponent) }
    for f in files.sorted() where f.lowercased().hasSuffix(".log") {
        let url = dir.appendingPathComponent(f)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size < 500_000,
              let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
        var opts: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("--") {
            let parts = line.dropFirst(2).split(separator: "=", maxSplits: 1)
            if parts.count == 2 { opts[String(parts[0])] = parts[1].trimmingCharacters(in: .whitespaces) }
        }
        guard let i = opts["in"], let r = opts["ref"], let c = opts["cout"] else { continue }
        out.append(FnirtLog(file: f, inBase: base(i), refBase: base(r),
                            affName: opts["aff"].map { ($0 as NSString).lastPathComponent } ?? "", coutBase: base(c)))
    }
    return out
}

/// 在 T1 所在文件夹里寻找可用于“这个 T1 → 这个模板”的配准
func scanFolderForRegistration(t1: URL, template: URL) -> [DetectedReg] {
    let fm = FileManager.default
    let dir = t1.deletingLastPathComponent()
    guard let files = try? fm.contentsOfDirectory(atPath: dir.path),
          let t1h = try? readNiftiHeader(t1), let tplh = try? readNiftiHeader(template) else { return [] }
    let t1Base = stripNii(t1.lastPathComponent), tplBase = stripNii(template.lastPathComponent)
    let logs = parseFnirtLogs(in: dir, files: files)

    // 文件夹里所有 FLIRT 矩阵
    let mats: [(url: URL, m: simd_double4x4)] = files.sorted().filter { $0.lowercased().hasSuffix(".mat") }.compactMap {
        let u = dir.appendingPathComponent($0)
        return readFlirtMat(u).map { (u, $0) }
    }

    var found: [DetectedReg] = []
    for f in files.sorted() {
        let lower = f.lowercased()
        guard lower.hasSuffix(".nii") || lower.hasSuffix(".nii.gz"), f != t1.lastPathComponent else { continue }
        let url = dir.appendingPathComponent(f)
        guard let h = try? readNiftiHeader(url), fnirtIntents.contains(h.intent),
              let grid = warpReferenceGrid(h), sameGrid(grid, tplh) else { continue }
        let wBase = stripNii(f)

        if let log = logs.first(where: { $0.coutBase == wBase }) {
            // 有日志：必须正是这个 T1 → 这个模板
            guard log.inBase == t1Base, log.refBase == tplBase, !log.affName.isEmpty else { continue }
            let mat = dir.appendingPathComponent(log.affName)
            guard let m = readFlirtMat(mat), matPlausible(m, t1: t1h, ref: tplh) else { continue }
            if h.intent != 2006 && !matsClose(m, h.sform) { continue }
            found.append(DetectedReg(mat: mat, warp: url, evidence: Msg(
                "FNIRT 日志 \(log.file) 记录它正是 \(t1Base) → \(tplBase) 的配准",
                "the FNIRT log \(log.file) records it as \(t1Base) → \(tplBase)"), fromLog: true))
        } else {
            // 没有日志：用形变场头文件里记录的仿射矩阵找配对的 .mat（位移场没有这个信息，跳过）
            guard h.intent != 2006,
                  let pair = mats.first(where: { matsClose($0.m, h.sform) }),
                  matPlausible(pair.m, t1: t1h, ref: tplh) else { continue }
            found.append(DetectedReg(mat: pair.url, warp: url, evidence: Msg(
                "形变场头文件中记录的仿射矩阵与 \(pair.url.lastPathComponent) 完全一致，参考空间与所选模板一致（\(gridText(tplh.dims, tplh.pixdim))）",
                "the affine stored in the warp header equals \(pair.url.lastPathComponent), and its reference space matches the template (\(gridText(tplh.dims, tplh.pixdim)))"),
                fromLog: false))
        }
    }
    return found
}

/// 检查用户手动指定的配准文件，返回需要提醒的问题（空 = 没发现问题）
func checkRegistrationFiles(mat: URL, warp: URL, t1: URL?, template: URL?) -> [Msg] {
    var issues: [Msg] = []
    let m = readFlirtMat(mat)
    if m == nil {
        issues.append(Msg("「仿射矩阵」不是 FLIRT 的 4×4 矩阵文件。", "The affine matrix is not a FLIRT 4×4 matrix file."))
    }
    guard let wh = try? readNiftiHeader(warp) else {
        issues.append(Msg("「形变场」无法读取（应为 .nii / .nii.gz）。", "The warp field cannot be read (expected .nii / .nii.gz)."))
        return issues
    }
    guard fnirtIntents.contains(wh.intent), let grid = warpReferenceGrid(wh) else {
        issues.append(Msg("「形变场」看起来不是 FNIRT 输出的形变场（应为 fnirt --cout 的文件）。",
                          "The warp field does not look like an FNIRT warp (expected the fnirt --cout file)."))
        return issues
    }
    let t1h = t1.flatMap { try? readNiftiHeader($0) }
    let tplh = template.flatMap { try? readNiftiHeader($0) }
    if let tplh, !sameGrid(grid, tplh) {
        if let t1h, sameGrid(grid, t1h) {
            issues.append(Msg("这个形变场的参考空间是 T1 本身，看起来是反向形变场（例如 invwarp 的结果，MNI→T1）。请改用 fnirt --cout 输出的原始形变场（T1→MNI）。",
                              "This warp's reference space is the T1 itself, so it looks like an inverse warp (e.g. from invwarp, MNI→T1). Use the original fnirt --cout warp (T1→MNI) instead."))
        } else {
            issues.append(Msg("形变场的参考空间（\(gridText(grid.dims, grid.vox))）与所选模板（\(gridText(tplh.dims, tplh.pixdim))）不一致。",
                              "The warp's reference space (\(gridText(grid.dims, grid.vox))) differs from the selected template (\(gridText(tplh.dims, tplh.pixdim)))."))
        }
    }
    if let m {
        if wh.intent != 2006 && !matsClose(m, wh.sform) {
            issues.append(Msg("仿射矩阵与形变场里记录的矩阵不一致，它们可能不是同一次配准的结果。",
                              "The affine matrix differs from the one stored in the warp; they may not come from the same registration."))
        }
        if let t1h, let tplh, !matPlausible(m, t1: t1h, ref: tplh) {
            issues.append(Msg("仿射矩阵与这个 T1 的图像几何不匹配，可能是别的图像的配准。",
                              "The affine matrix does not fit this T1's geometry; it may belong to another image."))
        }
    }
    return issues
}
