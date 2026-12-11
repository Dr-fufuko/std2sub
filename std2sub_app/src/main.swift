// std2sub — MNI 标准空间坐标 → 被试个体空间 (RAS mm + 体素) 坐标转换
// 原作者: Dr.fufuko。图形界面版本，内置 FSL flirt / fnirt / std2imgcoord / img2stdcoord。
//
// 流程与原 std2sub.py 一致:
//   1. flirt   被试 T1 → MNI 模板，得到仿射矩阵 (12 DOF)
//   2. fnirt   以该矩阵为初值做非线性配准，得到 T1→MNI 形变场 (--cout)
//   3. std2imgcoord  把 MNI 坐标分别用矩阵 / 形变场反算回被试空间 (-mm 与 -vox)

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import simd

// MARK: - 模型

struct CoordInput {
    var name: String
    var r: Double
    var a: Double
    var s: Double
}

struct CoordResult: Identifiable {
    let id = UUID()
    let input: CoordInput
    let linRAS: [Double]
    let linVox: [Double]
    let nlRAS: [Double]
    let nlVox: [Double]
}

enum TemplateChoice: String, CaseIterable, Identifiable {
    case withSkull, brain, custom
    var id: String { rawValue }
}

enum RunError: LocalizedError {
    case cancelled
    case failed(String, Int32, String)
    case parse(String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return tr("已取消。", "Cancelled.")
        case let .failed(tool, code, tail):
            return tr("\(tool) 运行失败（退出码 \(code)）。", "\(tool) failed (exit code \(code)).") + "\n\(tail)"
        case let .parse(s): return s
        case let .message(s): return s
        }
    }
}

enum Bundled {
    static var resources: URL { Bundle.main.resourceURL! }
    /// 运行时使用的 FSL 目录。下载得到的 App 带有隔离标记（quarantine），用户放行 App 后，
    /// 包内的 flirt / fnirt 仍会被 macOS 直接终止，所以先去掉它们的隔离标记；
    /// 若 App 位于只读位置（直接在 DMG 里运行，或被 macOS 随机转移），就复制一份到“应用程序支持”目录再用。
    static let fslRoot: URL = prepareFSL()

    private static let quarantine = "com.apple.quarantine"

    private static func prepareFSL() -> URL {
        let fm = FileManager.default
        let bundled = resources.appendingPathComponent("fsl")
        if !isQuarantined(bundled) || stripQuarantine(bundled) { return bundled }
        let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("std2sub", isDirectory: true)
            .appendingPathComponent("fsl-\(version)", isDirectory: true) else { return bundled }
        let ready = fm.fileExists(atPath: support.appendingPathComponent("bin/flirt").path)
            && !isQuarantined(support) && sameFiles(bundled, support)
        if !ready {
            try? fm.removeItem(at: support)
            do {
                try fm.createDirectory(at: support.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: bundled, to: support)
            } catch { return bundled }
            guard stripQuarantine(support) else { return bundled }
        }
        return support
    }

    private static func files(_ dir: URL) -> [String] {
        (FileManager.default.subpaths(atPath: dir.path) ?? []).sorted()
    }

    private static func isQuarantined(_ dir: URL) -> Bool {
        files(dir).contains { getxattr(dir.appendingPathComponent($0).path, quarantine, nil, 0, 0, XATTR_NOFOLLOW) >= 0 }
    }

    /// 去掉目录下所有文件的隔离标记；只读位置上会失败，返回 false
    private static func stripQuarantine(_ dir: URL) -> Bool {
        for f in [""] + files(dir) {
            let path = f.isEmpty ? dir.path : dir.appendingPathComponent(f).path
            if removexattr(path, quarantine, XATTR_NOFOLLOW) != 0 && errno != ENOATTR { return false }
        }
        return !isQuarantined(dir)
    }

    /// 复制件与包内文件的名称和大小一致（App 更新后会重新复制）
    private static func sameFiles(_ a: URL, _ b: URL) -> Bool {
        let fa = files(a), fb = files(b)
        guard fa == fb else { return false }
        let fm = FileManager.default
        return fa.allSatisfy {
            let sa = (try? fm.attributesOfItem(atPath: a.appendingPathComponent($0).path)[.size]) as? NSNumber
            let sb = (try? fm.attributesOfItem(atPath: b.appendingPathComponent($0).path)[.size]) as? NSNumber
            return sa == sb
        }
    }

    static func tool(_ name: String) -> URL { fslRoot.appendingPathComponent("bin").appendingPathComponent(name) }
    static func template(_ name: String) -> URL { resources.appendingPathComponent("templates").appendingPathComponent(name) }
}

/// 同时保存中英文的提示，切换语言时立即显示对应版本
struct Msg: Equatable {
    var zh: String
    var en: String
    init(_ zh: String, _ en: String) { self.zh = zh; self.en = en }
    static let empty = Msg("", "")
    var text: String { tr(zh, en) }
    var isEmpty: Bool { zh.isEmpty }
}

func stripNii(_ filename: String) -> String {
    for ext in [".nii.gz", ".nii", ".hdr", ".img"] where filename.lowercased().hasSuffix(ext) {
        return String(filename.dropLast(ext.count))
    }
    return filename
}

func fmt(_ v: Double, _ digits: Int = 4) -> String {
    String(format: "%.\(digits)f", v)
}

func fmtList(_ v: [Double], _ digits: Int = 4) -> String {
    "[" + v.map { fmt($0, digits) }.joined(separator: ", ") + "]"
}

// MARK: - 子进程

final class Runner {
    private let lock = NSLock()
    private var current: Process?
    private var cancelled = false

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    func cancel() {
        lock.lock()
        cancelled = true
        current?.terminate()
        lock.unlock()
    }

    /// 同步运行（应在后台线程调用）。capture=true 时返回 stdout，否则 stdout 也写入日志。
    @discardableResult
    func run(_ toolName: String, _ args: [String], stdin: String? = nil, capture: Bool = false,
             log: @escaping (String) -> Void) throws -> String {
        let p = Process()
        p.executableURL = Bundled.tool(toolName)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["FSLDIR"] = Bundled.fslRoot.path
        env["FSLOUTPUTTYPE"] = "NIFTI_GZ"
        p.environment = env

        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        let inPipe: Pipe? = stdin == nil ? nil : Pipe()
        if let inPipe { p.standardInput = inPipe } else { p.standardInput = FileHandle.nullDevice }

        let errLock = NSLock()
        var errData = Data()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            errLock.lock(); errData.append(d); errLock.unlock()
            log(String(decoding: d, as: UTF8.self))
        }
        if !capture {
            outPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                guard !d.isEmpty else { return }
                log(String(decoding: d, as: UTF8.self))
            }
        }

        lock.lock()
        if cancelled { lock.unlock(); throw RunError.cancelled }
        current = p
        lock.unlock()

        log("$ \(toolName) " + args.map { $0.contains(" ") ? "\"\($0)\"" : $0 }.joined(separator: " ") + "\n")
        do { try p.run() } catch {
            lock.lock(); current = nil; lock.unlock()
            throw RunError.message(tr("无法启动 \(toolName)：", "Cannot start \(toolName): ") + error.localizedDescription)
        }

        if let inPipe, let stdin {
            // 在后台写入：输入很大时（脑区采样点），边写边读才不会因管道塞满而卡住
            let data = Data(stdin.utf8)
            DispatchQueue.global(qos: .userInitiated).async {
                inPipe.fileHandleForWriting.write(data)
                try? inPipe.fileHandleForWriting.close()
            }
        }

        var outData = Data()
        if capture { outData = outPipe.fileHandleForReading.readDataToEndOfFile() }
        p.waitUntilExit()
        errPipe.fileHandleForReading.readabilityHandler = nil
        outPipe.fileHandleForReading.readabilityHandler = nil

        lock.lock(); current = nil; let wasCancelled = cancelled; lock.unlock()
        if wasCancelled { throw RunError.cancelled }
        if p.terminationStatus != 0 {
            errLock.lock()
            let tail = String(decoding: errData.suffix(1500), as: UTF8.self)
            errLock.unlock()
            throw RunError.failed(toolName, p.terminationStatus, tail)
        }
        return String(decoding: outData, as: UTF8.self)
    }
}

// MARK: - 计算流程

struct Job {
    let t1: URL
    let template: URL
    let coords: [CoordInput]
    let forceRecompute: Bool
    var customMat: URL? = nil      // 使用已有的配准文件时
    var customWarp: URL? = nil
    var regions: [RegionSpec] = []  // 要整块转换的 atlas 脑区
}

struct JobOutput {
    let results: [CoordResult]
    var regions: [RegionResult] = []
    var regionDir: URL? = nil
    let txt: URL
    let csv: URL
    let mat: URL
    let warp: URL
}

func parseCoords(_ text: String, lenient: Bool = false) throws -> [CoordInput] {
    var out: [CoordInput] = []
    for (i, rawLine) in text.components(separatedBy: .newlines).enumerated() {
        var line = rawLine
        if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
        for ch in [",", "，", ";", "；", "\t", "[", "]", "(", ")", "（", "）"] {
            line = line.replacingOccurrences(of: ch, with: " ")
        }
        let tokens = line.split(separator: " ").map(String.init)
        if tokens.isEmpty { continue }
        guard tokens.count >= 3,
              let r = Double(tokens[tokens.count - 3]),
              let a = Double(tokens[tokens.count - 2]),
              let s = Double(tokens[tokens.count - 1]) else {
            if lenient { continue }
            throw RunError.parse(tr("第 \(i + 1) 行无法识别：\"\(rawLine)\"\n格式应为 “R A S” 或 “名称 R A S”。",
                                     "Cannot read line \(i + 1): \"\(rawLine)\"\nExpected \"R A S\" or \"name R A S\"."))
        }
        let nameTokens = tokens.dropLast(3)
        let name = nameTokens.isEmpty ? "P\(out.count + 1)" : nameTokens.joined(separator: " ")
        out.append(CoordInput(name: name, r: r, a: a, s: s))
    }
    if out.isEmpty && !lenient { throw RunError.parse(tr("请至少输入一个 MNI 坐标。", "Please enter at least one MNI coordinate.")) }
    return out
}

func parseTriples(_ text: String, expected: Int, what: String) throws -> [[Double]] {
    let rows = text.split(whereSeparator: \.isNewline).compactMap { line -> [Double]? in
        let nums = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Double($0) }
        return nums.count == 3 ? nums : nil
    }
    guard rows.count == expected else {
        throw RunError.parse(tr("\(what) 输出无法解析（期望 \(expected) 行，得到 \(rows.count) 行）：", "Cannot parse \(what) output (expected \(expected) lines, got \(rows.count)):") + "\n\(text)")
    }
    return rows
}

func runJob(_ job: Job, runner: Runner, status: @escaping (Msg) -> Void, log: @escaping (String) -> Void) throws -> JobOutput {
    let fm = FileManager.default
    let dir = job.t1.deletingLastPathComponent()
    let base = stripNii(job.t1.lastPathComponent)
    let tb = stripNii(job.template.lastPathComponent)
    let prefix = "\(base)_to_\(tb)"
    var mat = dir.appendingPathComponent("\(prefix).mat")
    var warp = dir.appendingPathComponent("\(prefix)_warp.nii.gz")
    let linImg = dir.appendingPathComponent("\(prefix)_linear.nii.gz")
    let nlImg = dir.appendingPathComponent("\(prefix)_nonlinear.nii.gz")
    let fnirtLog = dir.appendingPathComponent("\(prefix)_fnirt.log")

    guard fm.isWritableFile(atPath: dir.path) else {
        throw RunError.message(tr("没有写入权限：\(dir.path)\n请把 T1 图像复制到可写的文件夹再试。",
                                  "No write permission: \(dir.path)\nCopy the T1 image to a writable folder and try again."))
    }

    if let cm = job.customMat, let cw = job.customWarp {
        // 使用用户指定的配准文件，不做配准
        for f in [cm, cw] where !fm.fileExists(atPath: f.path) {
            throw RunError.message(tr("找不到配准文件：", "Registration file not found: ") + f.path)
        }
        mat = cm
        warp = cw
        log(tr("• 使用指定的仿射矩阵：", "• Using the selected affine matrix: ") + cm.path + "\n")
        log(tr("• 使用指定的形变场：", "• Using the selected warp field: ") + cw.path + "\n")
    } else {
        let needLinear = job.forceRecompute || !fm.fileExists(atPath: mat.path)
        let needWarp = needLinear || !fm.fileExists(atPath: warp.path)

        if needLinear {
            status(Msg("步骤 1/3：FLIRT 线性配准（约 1–3 分钟）", "Step 1/3: FLIRT linear registration (about 1–3 min)"))
            try runner.run("flirt", ["-in", job.t1.path, "-ref", job.template.path,
                                     "-omat", mat.path, "-out", linImg.path], log: log)
            log(tr("✓ 仿射矩阵已保存：", "✓ Affine matrix saved: ") + mat.lastPathComponent + "\n")
        } else {
            log(tr("• 使用已有仿射矩阵：", "• Reusing affine matrix: ") + mat.lastPathComponent + "\n")
        }

        if needWarp {
            status(Msg("步骤 2/3：FNIRT 非线性配准（通常 5–20 分钟，请耐心等待）", "Step 2/3: FNIRT nonlinear registration (usually 5–20 min)"))
            try runner.run("fnirt", ["--in=\(job.t1.path)", "--ref=\(job.template.path)", "--aff=\(mat.path)",
                                     "--cout=\(warp.path)", "--iout=\(nlImg.path)", "--logout=\(fnirtLog.path)"],
                           log: log)
            log(tr("✓ 形变场已保存：", "✓ Warp field saved: ") + warp.lastPathComponent + "\n")
        } else {
            log(tr("• 使用已有形变场：", "• Reusing warp field: ") + warp.lastPathComponent + "\n")
        }
    }

    status(Msg("步骤 3/3：计算个体空间坐标", "Step 3/3: computing subject-space coordinates"))
    let input = job.coords.map { "\($0.r) \($0.a) \($0.s)" }.joined(separator: "\n") + "\n"
    let common = ["-img", job.t1.path, "-std", job.template.path]
    let n = job.coords.count
    var results: [CoordResult] = []
    if n > 0 {
    let linRAS = try parseTriples(runner.run("std2imgcoord", common + ["-xfm", mat.path, "-mm", "-"], stdin: input, capture: true, log: log), expected: n, what: "std2imgcoord (linear, mm)")
    let linVox = try parseTriples(runner.run("std2imgcoord", common + ["-xfm", mat.path, "-vox", "-"], stdin: input, capture: true, log: log), expected: n, what: "std2imgcoord (linear, vox)")
    let nlRAS = try parseTriples(runner.run("std2imgcoord", common + ["-warp", warp.path, "-mm", "-"], stdin: input, capture: true, log: log), expected: n, what: "std2imgcoord (nonlinear, mm)")
    let nlVox = try parseTriples(runner.run("std2imgcoord", common + ["-warp", warp.path, "-vox", "-"], stdin: input, capture: true, log: log), expected: n, what: "std2imgcoord (nonlinear, vox)")

    results = (0..<n).map {
        CoordResult(input: job.coords[$0], linRAS: linRAS[$0], linVox: linVox[$0], nlRAS: nlRAS[$0], nlVox: nlVox[$0])
    }
    }

    // 脑区：整块转换到 T1
    var regionResults: [RegionResult] = []
    var regionDir: URL? = nil
    if !job.regions.isEmpty {
        let hdr = try readNiftiHeader(job.t1)
        let t1Dims = SIMD3(hdr.dims[0], hdr.dims[1], hdr.dims[2])
        let rd = dir.appendingPathComponent("\(base)_std2sub_regions")
        try? fm.createDirectory(at: rd, withIntermediateDirectories: true)
        regionDir = rd
        for (idx, r) in job.regions.enumerated() {
            status(Msg("步骤 3/3：转换脑区 \(idx + 1)/\(job.regions.count)（\(r.name)）", "Step 3/3: converting region \(idx + 1)/\(job.regions.count) (\(r.name))"))
            guard let sp = regionSampling(r) else {
                log(tr("! 脑区 \(r.name) 在 atlas 中为空，已跳过\n", "! Region \(r.name) is empty in the atlas; skipped\n"))
                continue
            }
            log(tr("• 脑区 \(r.name)（\(r.atlasTitle)）：\(sp.pointCount) 个采样点\n", "• Region \(r.name) (\(r.atlasTitle)): \(sp.pointCount) sample points\n"))
            let nlOut = try runner.run("std2imgcoord", common + ["-warp", warp.path, "-vox", "-"], stdin: sp.text, capture: true, log: log)
            let linOut = try runner.run("std2imgcoord", common + ["-xfm", mat.path, "-vox", "-"], stdin: sp.text, capture: true, log: log)
            guard let nlP = parseVoxelList(nlOut, expected: sp.pointCount),
                  let linP = parseVoxelList(linOut, expected: sp.pointCount) else {
                throw RunError.parse(tr("std2imgcoord 的脑区输出无法解析（\(r.name)）。", "Cannot parse std2imgcoord output for region \(r.name)."))
            }
            if runner.isCancelled { throw RunError.cancelled }
            let nlM = pullRegionMask(r, sampling: sp, t1Positions: nlP, t1Dims: t1Dims, t1Affine: hdr.affine)
            let linM = pullRegionMask(r, sampling: sp, t1Positions: linP, t1Dims: t1Dims, t1Affine: hdr.affine)
            let stem = "\(r.atlasID)_\(r.label)_\(safeFileComponent(r.name))"
            var nlF: URL? = rd.appendingPathComponent("\(stem)_nonlinear.nii.gz")
            var linF: URL? = rd.appendingPathComponent("\(stem)_linear.nii.gz")
            do {
                try writeMaskNifti(nlM, like: job.t1, to: nlF!)
                try writeMaskNifti(linM, like: job.t1, to: linF!)
            } catch {
                log(tr("! 脑区 mask 保存失败：", "! Could not save the region mask: ") + error.localizedDescription + "\n")
                nlF = nil; linF = nil
            }
            let mni = MaskVolume.fromAtlas(r)
            let choice = RegionChoice(atlasID: r.atlasID, label: r.label, name: r.name)
            regionResults.append(RegionResult(choice: choice, atlasTitle: r.atlasTitle, mniCount: mni.count, mniVolume: mni.volume,
                                              mniCentroid: mni.centroid, nl: nlM, lin: linM, nlFile: nlF, linFile: linF,
                                              dice: maskDice(nlM, linM)))
            log("✓ \(r.name): FNIRT \(fmtVolume(nlM.volume)), FLIRT \(fmtVolume(linM.volume)) (MNI \(fmtVolume(mni.volume)))\n")
        }
    }

    // 写结果
    let stamp: String = {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; return f.string(from: Date())
    }()
    let txt = dir.appendingPathComponent("\(base)_std2sub_\(stamp).txt")
    let csv = dir.appendingPathComponent("\(base)_std2sub_\(stamp).csv")

    var t = "std2sub results\n"
    t += "Date: \(DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .medium))\n"
    t += "Subject image: \(job.t1.path)\n"
    t += "Reference template: \(job.template.path)\n"
    t += "Affine matrix (FLIRT): \(mat.path)\n"
    t += "Warp field (FNIRT): \(warp.path)\n"
    t += "RAS = world coordinates in mm (subject space); Voxel = (i, j, k) voxel indices, 0-based.\n"
    for r in results {
        t += "\n==== \(r.input.name) ====\n"
        t += "Standard Space Coordinates (Input):\n[\(r.input.r), \(r.input.a), \(r.input.s)]\n\n"
        t += "Linear Transformation Result (RAS):\n\(fmtList(r.linRAS))\n\n"
        t += "Linear Transformed Coordinates (voxel):\n\(fmtList(r.linVox))\n\n"
        t += "Nonlinear Transformation Result (RAS):\n\(fmtList(r.nlRAS))\n\n"
        t += "Nonlinear Transformed Coordinates (voxel):\n\(fmtList(r.nlVox))\n"
    }
    for r in regionResults {
        t += "\n==== Region: \(r.choice.name) (\(r.atlasTitle), label \(r.choice.label)) ====\n"
        t += "MNI: \(r.mniCount) voxels, \(fmt(r.mniVolume, 0)) mm3, centroid \(fmtList([r.mniCentroid.x, r.mniCentroid.y, r.mniCentroid.z], 2))\n"
        for (label, m, f) in [("Nonlinear (FNIRT)", r.nl, r.nlFile), ("Linear (FLIRT)", r.lin, r.linFile)] {
            let cv = m.centroidVoxel
            t += "\(label): \(m.count) voxels, \(fmt(m.volume, 1)) mm3\n"
            t += "  centroid RAS \(fmtList([m.centroid.x, m.centroid.y, m.centroid.z]))  voxel \(fmtList([cv.x, cv.y, cv.z], 2))\n"
            if let f { t += "  mask: \(f.path)\n" }
        }
    }
    try t.write(to: txt, atomically: true, encoding: .utf8)

    func csvField(_ s: String) -> String {
        s.contains(",") || s.contains("\"") ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
    }
    var c = "name,mni_R,mni_A,mni_S,linear_R,linear_A,linear_S,linear_i,linear_j,linear_k,nonlinear_R,nonlinear_A,nonlinear_S,nonlinear_i,nonlinear_j,nonlinear_k\n"
    for r in results {
        let nums = [r.input.r, r.input.a, r.input.s] + r.linRAS + r.linVox + r.nlRAS + r.nlVox
        c += ([csvField(r.input.name)] + nums.map { fmt($0) }).joined(separator: ",") + "\n"
    }
    // 加 BOM，Excel 打开中文不乱码
    if !regionResults.isEmpty {
        c += "\nregion,atlas,label,mni_voxels,mni_volume_mm3,mni_cR,mni_cA,mni_cS,nonlinear_voxels,nonlinear_volume_mm3,nonlinear_cR,nonlinear_cA,nonlinear_cS,linear_voxels,linear_volume_mm3,linear_cR,linear_cA,linear_cS,nonlinear_mask,linear_mask\n"
        for r in regionResults {
            var f = [csvField(r.choice.name), csvField(r.atlasTitle), String(r.choice.label), String(r.mniCount), fmt(r.mniVolume, 0)]
            f += [r.mniCentroid.x, r.mniCentroid.y, r.mniCentroid.z].map { fmt($0, 2) }
            f += [String(r.nl.count), fmt(r.nl.volume, 1)] + [r.nl.centroid.x, r.nl.centroid.y, r.nl.centroid.z].map { fmt($0) }
            f += [String(r.lin.count), fmt(r.lin.volume, 1)] + [r.lin.centroid.x, r.lin.centroid.y, r.lin.centroid.z].map { fmt($0) }
            f += [csvField(r.nlFile?.path ?? ""), csvField(r.linFile?.path ?? "")]
            c += f.joined(separator: ",") + "\n"
        }
    }
    try (Data([0xEF, 0xBB, 0xBF]) + Data(c.utf8)).write(to: csv)

    log(tr("✓ 结果已保存：", "✓ Results saved: ") + "\(txt.lastPathComponent) / \(csv.lastPathComponent)\n")
    return JobOutput(results: results, regions: regionResults, regionDir: regionDir, txt: txt, csv: csv, mat: mat, warp: warp)
}

// MARK: - ViewModel

enum ViewerTab: String { case mni, t1 }
enum T1Target: String { case nonlinear, linear }
enum RegMode: String { case auto, existing }
enum ViewerLayout: String { case single, compare }

final class ViewModel: ObservableObject {
    @Published var t1Path = "" {
        didSet {
            guard t1Path != oldValue else { return }
            t1Space.load(t1Path.isEmpty ? nil : URL(fileURLWithPath: t1Path))
            if !running { results = []; regionResults = []; lastOutput = nil; status = .empty }
            refreshDetection()
        }
    }
    @Published var template: TemplateChoice = .brain { didSet { reloadTemplate(); refreshDetection() } }
    @Published var customTemplatePath = "" { didSet { reloadTemplate(); refreshDetection() } }
    @Published var coordText = "" {
        didSet {
            let old = points.count
            points = (try? parseCoords(coordText, lenient: true)) ?? []
            if points.count > old { focusRegion = nil; selectedPoint = points.count - 1 }
            else if selectedPoint >= points.count { selectedPoint = max(0, points.count - 1) }
            else { focusSelected() }
        }
    }
    @Published var forceRecompute = false
    @Published var regMode: RegMode = .auto { didSet { if regMode == .existing { autofillManual() } } }
    @Published var customMatPath = "" { didSet { validateManual() } }
    @Published var customWarpPath = "" { didSet { validateManual() } }
    @Published private(set) var autofilledFrom: DetectedReg?   // 手动模式下自动填入的配准（用户改选后清空）
    @Published private(set) var detected: [DetectedReg] = []      // 文件夹中识别到的配准
    @Published private(set) var scanning = false
    @Published private(set) var manualIssues: [Msg] = []         // 手动指定的配准文件的问题

    @Published var running = false
    @Published var status = Msg.empty
    @Published var elapsed = 0
    @Published var log = ""
    @Published var showLog = false
    @Published var results: [CoordResult] = [] { didSet { focusSelected() } }
    @Published var lastOutput: JobOutput?

    // 浏览器
    @Published private(set) var points: [CoordInput] = []
    @Published var selectedPoint = 0 { didSet { focusSelected() } }
    @Published var viewerTab: ViewerTab = .mni
    @Published var layout: ViewerLayout = ViewerLayout(rawValue: UserDefaults.standard.string(forKey: "layout") ?? "") ?? .compare {
        didSet { UserDefaults.standard.set(layout.rawValue, forKey: "layout") }
    }
    @Published var t1Target: T1Target = .nonlinear { didSet { focusSelected() } }
    // 脑区
    @Published var regions: [RegionChoice] = []
    @Published var focusRegion: String? { didSet { updateRegionMasks(); focusRegionCursor() } }   // 右侧正在显示的脑区
    @Published var regionResults: [RegionResult] = [] { didSet { updateRegionMasks(); if focusRegion != nil { focusRegionCursor() } } }
    private var mniMaskCache: [String: MaskVolume] = [:]
    @Published var linkCursors = true
    @Published private(set) var linkStatus = ""
    @Published var overlayID = "none" { didSet { mniSpace.overlay = atlases.first { $0.id == overlayID } } }
    @Published private(set) var atlases: [LabelAtlas] = []
    @Published private(set) var atlasFailed: [String] = []
    @Published private(set) var atlasesLoaded = false
    let mniSpace = SpaceModel()
    let t1Space = SpaceModel()

    private var runner: Runner?
    private var timer: Timer?
    private var stepStart = Date()
    private var linkToken = 0
    private var scanToken = 0

    static var shared: ViewModel?

    static let atlasList: [(id: String, zh: String, en: String)] = [
        ("aal", "AAL", "AAL"),
        ("ho_cort", "Harvard-Oxford 皮层", "Harvard-Oxford cortical"),
        ("ho_sub", "Harvard-Oxford 皮层下", "Harvard-Oxford subcortical"),
        ("schaefer400", "Schaefer 400（7 网络）", "Schaefer 400 (7 networks)"),
    ]

    func atlasTitle(_ id: String) -> String {
        guard let e = ViewModel.atlasList.first(where: { $0.id == id }) else { return id }
        return tr(e.zh, e.en)
    }

    init() {
        reloadTemplate()
        let dir = Bundled.resources.appendingPathComponent("atlases")
        DispatchQueue.global(qos: .userInitiated).async {
            var loaded: [LabelAtlas] = []
            var failed: [String] = []
            for e in ViewModel.atlasList {
                do { loaded.append(try LabelAtlas.load(id: e.id, title: e.en, dir: dir)) } catch { failed.append(e.id) }
            }
            DispatchQueue.main.async {
                self.atlases = loaded
                self.atlasFailed = failed
                self.atlasesLoaded = true
                self.mniSpace.overlay = loaded.first { $0.id == self.overlayID }
            }
        }
    }

    var templateURL: URL? {
        switch template {
        case .withSkull: return Bundled.template("MNI152_T1_1mm.nii.gz")
        case .brain: return Bundled.template("MNI152_T1_1mm_brain.nii.gz")
        case .custom: return customTemplatePath.isEmpty ? nil : URL(fileURLWithPath: customTemplatePath)
        }
    }

    func reloadTemplate() { if let u = templateURL { mniSpace.load(u) } }

    var canRun: Bool {
        guard !t1Path.isEmpty, templateURL != nil, !running, !points.isEmpty || !regions.isEmpty, unparsedLineCount == 0 else { return false }
        return regMode == .auto || (!customMatPath.isEmpty && !customWarpPath.isEmpty)
    }

    /// 本程序按 “<T1>_to_<模板>” 命名保存的配准文件
    var ownRegistrationURLs: (mat: URL, warp: URL)? {
        guard !t1Path.isEmpty, let tpl = templateURL else { return nil }
        let t1 = URL(fileURLWithPath: t1Path)
        let prefix = "\(stripNii(t1.lastPathComponent))_to_\(stripNii(tpl.lastPathComponent))"
        let dir = t1.deletingLastPathComponent()
        return (dir.appendingPathComponent("\(prefix).mat"), dir.appendingPathComponent("\(prefix)_warp.nii.gz"))
    }

    var existingRegistration: Bool {
        guard let r = ownRegistrationURLs else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: r.mat.path) && fm.fileExists(atPath: r.warp.path)
    }

    /// 当前可用的配准（用于联动光标）
    var registration: (mat: URL, warp: URL)? {
        let fm = FileManager.default
        if regMode == .existing {
            guard !customMatPath.isEmpty, !customWarpPath.isEmpty,
                  fm.fileExists(atPath: customMatPath), fm.fileExists(atPath: customWarpPath) else { return nil }
            return (URL(fileURLWithPath: customMatPath), URL(fileURLWithPath: customWarpPath))
        }
        if existingRegistration { return ownRegistrationURLs }
        if let d = autoDetected { return (d.mat, d.warp) }
        return nil
    }

    /// 自动模式下直接使用的配准：只找到一组时用它；找到多组时，只有一组有日志佐证才用
    var autoDetected: DetectedReg? {
        if detected.count == 1 { return detected[0] }
        let logged = detected.filter(\.fromLog)
        return logged.count == 1 ? logged[0] : nil
    }

    /// 文件夹中可用于当前 T1 + 模板的全部配准（本程序保存的排在最前）
    var candidates: [DetectedReg] {
        var list = detected
        if existingRegistration, let own = ownRegistrationURLs {
            list.removeAll { $0.warp.standardizedFileURL == own.warp.standardizedFileURL }
            list.insert(DetectedReg(mat: own.mat, warp: own.warp, evidence: Msg(
                "本程序之前为这个 T1 + 模板保存的配准", "saved earlier by this app for this T1 + template"), fromLog: true), at: 0)
        }
        return list
    }

    /// 能确定用哪一组时（本程序保存的，或唯一识别到的）
    var bestCandidate: DetectedReg? {
        if existingRegistration { return candidates.first }
        return autoDetected
    }

    /// 切换到「使用已有的配准文件」时，自动填入识别到的配准（用户自己选过文件则不覆盖）
    func autofillManual() {
        guard regMode == .existing else { return }
        let userPicked = autofilledFrom == nil && (!customMatPath.isEmpty || !customWarpPath.isEmpty)
        if userPicked { return }
        if let b = bestCandidate { apply(b) } else if autofilledFrom != nil {
            customMatPath = ""; customWarpPath = ""; autofilledFrom = nil
        }
    }

    func apply(_ d: DetectedReg) {
        customMatPath = d.mat.path
        customWarpPath = d.warp.path
        autofilledFrom = d
    }

    /// 后台扫描 T1 文件夹，识别已有的配准（见 registration.swift）
    func refreshDetection() {
        scanToken += 1
        let token = scanToken
        validateManual()
        guard !t1Path.isEmpty, let tpl = templateURL else { detected = []; scanning = false; autofillManual(); return }
        let t1 = URL(fileURLWithPath: t1Path)
        scanning = true
        DispatchQueue.global(qos: .userInitiated).async {
            let found = scanFolderForRegistration(t1: t1, template: tpl)
            DispatchQueue.main.async {
                guard token == self.scanToken else { return }
                self.detected = found
                self.scanning = false
                self.autofillManual()
            }
        }
    }

    func validateManual() {
        guard !customMatPath.isEmpty, !customWarpPath.isEmpty else { manualIssues = []; return }
        let m = URL(fileURLWithPath: customMatPath), w = URL(fileURLWithPath: customWarpPath)
        let t1 = t1Path.isEmpty ? nil : URL(fileURLWithPath: t1Path)
        let tpl = templateURL
        DispatchQueue.global(qos: .userInitiated).async {
            let issues = checkRegistrationFiles(mat: m, warp: w, t1: t1, template: tpl)
            DispatchQueue.main.async {
                if m.path == self.customMatPath && w.path == self.customWarpPath { self.manualIssues = issues }
            }
        }
    }

    // MARK: 浏览器状态

    var selectedInput: CoordInput? { points.indices.contains(selectedPoint) ? points[selectedPoint] : nil }

    /// 与当前选中的点对应的转换结果（名称和坐标都一致）
    var selectedResult: CoordResult? {
        guard let p = selectedInput else { return nil }
        return results.first { $0.input.name == p.name && $0.input.r == p.r && $0.input.a == p.a && $0.input.s == p.s }
    }

    func focusSelected() {
        linkToken += 1   // 取消尚未返回的联动计算
        linkStatus = ""
        if focusRegion != nil { updateRegionMasks(); focusRegionCursor(); return }
        if let p = selectedInput {
            mniSpace.cursor = SIMD3(p.r, p.a, p.s)
            if mniSpace.zoom > 1 { mniSpace.recenter() }
        }
        if let r = selectedResult {
            let v = t1Target == .nonlinear ? r.nlRAS : r.linRAS
            t1Space.cursor = SIMD3(v[0], v[1], v[2])
            if t1Space.zoom > 1 { t1Space.recenter() }
        }
    }

    /// 坐标框中无法识别的行数（空行和注释不算）
    var unparsedLineCount: Int {
        let lines = coordText.components(separatedBy: .newlines).filter { line in
            var l = line
            if let h = l.firstIndex(of: "#") { l = String(l[..<h]) }
            return !l.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return max(0, lines.count - points.count)
    }

    /// 点击结果卡片：在右侧显示这个点
    func select(_ r: CoordResult) {
        if let i = points.firstIndex(where: { $0.name == r.input.name && $0.r == r.input.r && $0.a == r.input.a && $0.s == r.input.s }) {
            selectedPoint = i
            focusSelected()
        }
    }

    // MARK: 脑区

    func regionSpec(_ c: RegionChoice) -> RegionSpec? {
        guard let a = atlases.first(where: { $0.id == c.atlasID }) else { return nil }
        return RegionSpec(atlasID: c.atlasID, atlasTitle: atlasTitle(c.atlasID), label: c.label, name: c.name,
                          labels: a.data, dims: SIMD3(a.nx, a.ny, a.nz), affine: a.affine)
    }

    func mniMask(_ c: RegionChoice) -> MaskVolume? {
        if let m = mniMaskCache[c.id] { return m }
        guard let s = regionSpec(c) else { return nil }
        let m = MaskVolume.fromAtlas(s)
        mniMaskCache[c.id] = m
        return m
    }

    var focusedRegion: RegionChoice? { regions.first { $0.id == focusRegion } }
    var focusedRegionResult: RegionResult? { regionResults.first { $0.id == focusRegion } }

    func updateRegionMasks() {
        mniSpace.mask = focusedRegion.flatMap { mniMask($0) }
        if let r = focusedRegionResult { t1Space.mask = t1Target == .nonlinear ? r.nl : r.lin } else { t1Space.mask = nil }
    }

    func focusRegionCursor() {
        linkToken += 1
        linkStatus = ""
        if let c = focusedRegion, let m = mniMask(c), let p = representativePoint(m) {
            mniSpace.cursor = p
            if mniSpace.zoom > 1 { mniSpace.recenter() }
        }
        if let r = focusedRegionResult, let p = representativePoint(t1Target == .nonlinear ? r.nl : r.lin) {
            t1Space.cursor = p
            if t1Space.zoom > 1 { t1Space.recenter() }
        }
    }

    func addRegion(_ c: RegionChoice) {
        if !regions.contains(c) { regions.append(c) }
        focusRegion = c.id
    }

    func removeRegion(_ c: RegionChoice) {
        regions.removeAll { $0 == c }
        if focusRegion == c.id { focusRegion = nil; focusSelected() }
    }

    /// MNI 光标处各 atlas 的脑区（用于“一键加入”）
    var regionsAtCursor: [RegionChoice] {
        atlases.compactMap { a in
            let lab = a.label(atWorld: mniSpace.cursor)
            guard lab > 0 else { return nil }
            return RegionChoice(atlasID: a.id, label: lab, name: a.names[lab] ?? "#\(lab)")
        }
    }

    /// 右上角选择器：点（"p:序号"）或脑区（"r:atlas:标签"）
    var viewerSelection: String {
        get { focusRegion.map { "r:" + $0 } ?? "p:\(selectedPoint)" }
        set {
            if newValue.hasPrefix("r:") { focusRegion = String(newValue.dropFirst(2)) }
            else if let i = Int(newValue.dropFirst(2)) { focusRegion = nil; selectedPoint = i }
        }
    }

    var mniMarkers: [Marker] {
        guard focusRegion == nil, let p = selectedInput else { return [] }
        return [Marker(id: "mni", world: SIMD3(p.r, p.a, p.s), color: .red)]
    }

    var t1Markers: [Marker] {
        guard focusRegion == nil, let r = selectedResult else { return [] }
        return [
            Marker(id: "flirt", world: SIMD3(r.linRAS[0], r.linRAS[1], r.linRAS[2]), color: Theme.linear, radius: 2.5),
            Marker(id: "fnirt", world: SIMD3(r.nlRAS[0], r.nlRAS[1], r.nlRAS[2]), color: Theme.nonlinear),
        ]
    }

    // MARK: 联动光标（对照布局）

    var canLink: Bool { registration != nil && templateURL != nil && !t1Path.isEmpty }

    func userMovedMNI(_ w: SIMD3<Double>) { link(fromMNI: true, w) }
    func userMovedT1(_ w: SIMD3<Double>) { link(fromMNI: false, w) }

    private func link(fromMNI: Bool, _ w: SIMD3<Double>) {
        guard layout == .compare, linkCursors, let reg = registration, let tpl = templateURL, !t1Path.isEmpty else { return }
        linkToken += 1
        let token = linkToken
        let tool = fromMNI ? "std2imgcoord" : "img2stdcoord"
        var args = ["-img", t1Path, "-std", tpl.path]
        args += t1Target == .nonlinear ? ["-warp", reg.warp.path] : ["-xfm", reg.mat.path]
        args += ["-mm", "-"]
        linkStatus = tr("正在计算对应位置…", "Mapping…")
        DispatchQueue.global(qos: .userInitiated).async {
            let out = try? Runner().run(tool, args, stdin: "\(w.x) \(w.y) \(w.z)\n", capture: true, log: { _ in })
            let v = out.flatMap { try? parseTriples($0, expected: 1, what: tool).first }
            DispatchQueue.main.async {
                guard token == self.linkToken else { return }
                guard let v else { self.linkStatus = tr("对应位置计算失败", "Mapping failed"); return }
                let target = fromMNI ? self.t1Space : self.mniSpace
                target.cursor = SIMD3(v[0], v[1], v[2])
                if target.zoom > 1 { target.recenter() }
                self.linkStatus = ""
            }
        }
    }

    // MARK: 文件选择 / 运行

    func pickFile(title: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if !t1Path.isEmpty { panel.directoryURL = URL(fileURLWithPath: t1Path).deletingLastPathComponent() }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    func pickT1() { if let p = pickFile(title: tr("选择被试 T1 图像 (.nii / .nii.gz)", "Choose the subject T1 image (.nii / .nii.gz)")) { t1Path = p } }
    func pickTemplate() { if let p = pickFile(title: tr("选择参考模板 (.nii / .nii.gz)", "Choose the reference template (.nii / .nii.gz)")) { customTemplatePath = p } }
    func pickMat() { if let p = pickFile(title: tr("选择 FLIRT 仿射矩阵 (.mat)", "Choose the FLIRT affine matrix (.mat)")) { autofilledFrom = nil; customMatPath = p } }
    func pickWarp() { if let p = pickFile(title: tr("选择 FNIRT 形变场 (--cout)", "Choose the FNIRT warp field (--cout)")) { autofilledFrom = nil; customWarpPath = p } }

    func appendLog(_ s: String) {
        DispatchQueue.main.async {
            self.log += s
            if self.log.count > 200_000 { self.log = String(self.log.suffix(150_000)) }
        }
    }

    func setStatus(_ s: Msg) {
        DispatchQueue.main.async {
            self.status = s
            self.stepStart = Date()
            self.elapsed = 0
        }
    }

    func start() {
        guard let tpl = templateURL else { return }
        let t1 = URL(fileURLWithPath: t1Path)
        let fm = FileManager.default
        guard fm.fileExists(atPath: t1.path) else { alert(tr("找不到 T1 文件", "T1 file not found"), t1.path); return }
        guard fm.fileExists(atPath: tpl.path) else { alert(tr("找不到模板文件", "Template file not found"), tpl.path); return }
        let coords: [CoordInput]
        if regions.isEmpty {
            do { coords = try parseCoords(coordText) } catch { alert(tr("坐标格式有误", "Invalid coordinates"), error.localizedDescription); return }
        } else {
            coords = (try? parseCoords(coordText, lenient: true)) ?? []
        }

        var job = Job(t1: t1, template: tpl, coords: coords, forceRecompute: forceRecompute)
        job.regions = regions.compactMap { regionSpec($0) }
        if regMode == .existing {
            let m = URL(fileURLWithPath: customMatPath), w = URL(fileURLWithPath: customWarpPath)
            for f in [m, w] where !fm.fileExists(atPath: f.path) {
                alert(tr("找不到配准文件", "Registration file not found"), f.path); return
            }
            job.customMat = m
            job.customWarp = w
        } else if !forceRecompute && !existingRegistration, let d = autoDetected {
            job.customMat = d.mat
            job.customWarp = d.warp
        }
        let runner = Runner()
        self.runner = runner
        running = true
        results = []
        regionResults = []
        lastOutput = nil
        log = ""
        setStatus(Msg("准备中…", "Preparing…"))
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.elapsed = Int(Date().timeIntervalSince(self.stepStart))
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try runJob(job, runner: runner, status: self.setStatus, log: self.appendLog) }
            DispatchQueue.main.async {
                self.timer?.invalidate()
                self.timer = nil
                self.running = false
                self.runner = nil
                switch result {
                case let .success(out):
                    self.results = out.results
                    self.regionResults = out.regions
                    self.lastOutput = out
                    if self.focusRegion == nil && out.results.isEmpty, let first = out.regions.first { self.focusRegion = first.id }
                    self.status = Msg("完成", "Done")
                    if self.layout == .single { self.viewerTab = .t1 }
                    self.refreshDetection()
                case let .failure(err):
                    if case RunError.cancelled = err {
                        self.status = Msg("已取消", "Cancelled")
                    } else {
                        self.status = Msg("出错", "Error")
                        self.showLog = true
                        self.alert(tr("运行出错", "Run failed"), err.localizedDescription)
                    }
                }
            }
        }
    }

    func cancel() { runner?.cancel() }

    func revealOutput() {
        guard let out = lastOutput else { return }
        NSWorkspace.shared.activateFileViewerSelecting([out.txt, out.csv] + (out.regionDir.map { [$0] } ?? []))
    }

    func copyResults() {
        guard let out = lastOutput, let s = try? String(contentsOf: out.txt, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    func alert(_ title: String, _ msg: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = msg
        a.alertStyle = .warning
        a.runModal()
    }
}

// MARK: - 样式

enum Theme {
    static let input = Color.accentColor                                  // 输入：强调色
    static let nonlinear = Color(red: 0.92, green: 0.26, blue: 0.24)      // FNIRT 结果（与红色小球一致）
    static let linear = Color(red: 0.10, green: 0.66, blue: 0.82)         // FLIRT 结果（与青色小球一致）
    static let ok = Color(red: 0.20, green: 0.70, blue: 0.35)
    static let warn = Color.orange
    static let region = Color(red: 1.0, green: 0.74, blue: 0.10)          // 脑区（与切面上的琥珀色轮廓一致）
    static let regionText = Color(red: 0.80, green: 0.50, blue: 0.0)
    static let card = Color(nsColor: .controlBackgroundColor)
    static let border = Color.primary.opacity(0.09)
}

/// 左侧的步骤卡片：编号徽章（完成后变成绿色对勾）+ 标题 + 右侧状态
struct StepCard<Content: View, Trailing: View>: View {
    let number: Int
    let title: String
    var done: Bool = false
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(done ? Theme.ok : Theme.input)
                    if done {
                        Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)).foregroundColor(.white)
                    } else {
                        Text("\(number)").font(.system(size: 11, weight: .bold)).foregroundColor(.white)
                    }
                }
                .frame(width: 20, height: 20)
                Text(title).font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                trailing()
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.border))
    }
}

extension StepCard where Trailing == EmptyView {
    init(number: Int, title: String, done: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.init(number: number, title: title, done: done, trailing: { EmptyView() }, content: content)
    }
}

/// 小标签
struct Pill: View {
    let text: String
    var color: Color = Theme.input
    var icon: String? = nil
    var body: some View {
        HStack(spacing: 3) {
            if let icon { Image(systemName: icon).font(.system(size: 9, weight: .bold)) }
            Text(text).font(.system(size: 11, weight: .medium))
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .foregroundColor(color)
        .background(Capsule().fill(color.opacity(0.13)))
    }
}

/// 一组坐标结果（RAS + 体素）。primary = 高亮显示的主要结果
struct CoordBlock: View {
    let title: String
    let color: Color
    let ras: [Double]
    let vox: [Double]
    var primary: Bool = false

    private func join(_ v: [Double], _ d: Int) -> String { v.map { String(format: "%.\(d)f", $0) }.joined(separator: ",  ") }

    var body: some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: primary ? 4 : 3)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 8, height: 8)
                    Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(primary ? color : .secondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ras.map { String(format: "%.4f", $0) }.joined(separator: " "), forType: .string)
                    } label: { Image(systemName: "doc.on.doc").font(.system(size: 10)) }
                    .buttonStyle(.borderless)
                    .help(tr("复制 RAS 坐标", "Copy the RAS coordinates"))
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("RAS").font(.system(size: 10, weight: .medium)).foregroundColor(.secondary).frame(width: 34, alignment: .leading)
                    Text(join(ras, 2))
                        .font(.system(size: primary ? 15 : 12, weight: primary ? .semibold : .regular, design: .monospaced))
                        .foregroundColor(.primary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(tr("体素", "Voxel")).font(.system(size: 10, weight: .medium)).foregroundColor(.secondary).frame(width: 34, alignment: .leading)
                    Text(join(vox, 1)).font(.system(size: primary ? 12 : 11, design: .monospaced)).foregroundColor(.secondary)
                }
            }
            .padding(.leading, 9).padding(.vertical, 7).padding(.trailing, 8)
        }
        .background(RoundedRectangle(cornerRadius: 7).fill(primary ? color.opacity(0.09) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(primary ? color.opacity(0.30) : Theme.border))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .textSelection(.enabled)
    }
}

/// 一个脑区在某种变换下的结果：体积 + 质心
struct RegionBlock: View {
    let title: String
    let color: Color
    let mask: MaskVolume
    var primary: Bool = false

    var body: some View {
        let c = mask.centroid, v = mask.centroidVoxel
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: primary ? 4 : 3)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(color).frame(width: 8, height: 8)
                    Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(primary ? color : .secondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString([c.x, c.y, c.z].map { String(format: "%.4f", $0) }.joined(separator: " "), forType: .string)
                    } label: { Image(systemName: "doc.on.doc").font(.system(size: 10)) }
                    .buttonStyle(.borderless)
                    .help(tr("复制质心 RAS 坐标", "Copy the centroid RAS coordinates"))
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(tr("体积", "Volume")).font(.system(size: 10, weight: .medium)).foregroundColor(.secondary).lineLimit(1).fixedSize().frame(minWidth: L10n.shared.lang == .zh ? 24 : 46, alignment: .leading)
                    Text(fmtVolume(mask.volume))
                        .font(.system(size: primary ? 15 : 12, weight: primary ? .semibold : .regular, design: .monospaced))
                    Text(tr("（\(mask.count) 体素）", "(\(mask.count) voxels)")).font(.caption).foregroundColor(.secondary)
                }
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(tr("质心", "Centroid")).font(.system(size: 10, weight: .medium)).foregroundColor(.secondary).lineLimit(1).fixedSize().frame(minWidth: L10n.shared.lang == .zh ? 24 : 46, alignment: .leading)
                    Text([c.x, c.y, c.z].map { String(format: "%.2f", $0) }.joined(separator: ",  "))
                        .font(.system(size: primary ? 12 : 11, design: .monospaced))
                    Text(tr("体素 ", "vox ") + [v.x, v.y, v.z].map { String(format: "%.0f", $0) }.joined(separator: ", "))
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                }
            }
            .padding(.leading, 9).padding(.vertical, 7).padding(.trailing, 8)
        }
        .background(RoundedRectangle(cornerRadius: 7).fill(primary ? color.opacity(0.09) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(primary ? color.opacity(0.30) : Theme.border))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .textSelection(.enabled)
    }
}

/// 从 atlas 中选择脑区
struct RegionPicker: View {
    @ObservedObject var vm: ViewModel
    @State private var atlasID = "aal"
    @State private var query = ""

    private var filtered: [RegionChoice] {
        guard let a = vm.atlases.first(where: { $0.id == atlasID }) else { return [] }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return a.names.keys.sorted().compactMap { k in
            let n = a.names[k] ?? ""
            guard q.isEmpty || n.lowercased().contains(q) || String(k) == q else { return nil }
            return RegionChoice(atlasID: a.id, label: k, name: n)
        }
    }

    private func row(_ c: RegionChoice, showAtlas: Bool) -> some View {
        let added = vm.regions.contains(c)
        return Button { vm.addRegion(c) } label: {
            HStack(spacing: 6) {
                Image(systemName: added ? "checkmark.circle.fill" : "plus.circle")
                    .foregroundColor(added ? Theme.ok : Theme.input)
                Text(c.name).lineLimit(1)
                if showAtlas { Text(vm.atlasTitle(c.atlasID)).font(.caption).foregroundColor(.secondary).lineLimit(1) }
                Spacer()
                if !showAtlas { Text("\(c.label)").font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("从 atlas 选择脑区", "Pick a region from an atlas")).font(.headline)
            let here = vm.regionsAtCursor
            if !here.isEmpty {
                Text(tr("MNI 光标处的脑区：", "Regions at the MNI cursor:")).font(.caption).foregroundColor(.secondary)
                ForEach(here) { row($0, showAtlas: true) }
                Divider()
            }
            Picker("", selection: $atlasID) {
                ForEach(ViewModel.atlasList, id: \.id) { Text(tr($0.zh, $0.en)).tag($0.id) }
            }
            .labelsHidden()
            TextField(tr("搜索脑区名称或编号…", "Search by name or label…"), text: $query)
                .textFieldStyle(.roundedBorder)
            List(filtered) { row($0, showAtlas: false) }
                .frame(height: 260)
            Text(tr("点击即加入，可连续选择多个。", "Click to add; you can add several."))
                .font(.caption).foregroundColor(.secondary)
        }
        .padding(12)
        .frame(width: 380)
    }
}

/// T1 文件信息（图像读入后显示尺寸）
struct T1FileSummary: View {
    let path: String
    @ObservedObject var space: SpaceModel

    var body: some View {
        let url = URL(fileURLWithPath: path)
        VStack(alignment: .leading, spacing: 2) {
            Text(url.lastPathComponent).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            Text(url.deletingLastPathComponent().path).font(.caption).foregroundColor(.secondary)
                .lineLimit(1).truncationMode(.head)
            if let v = space.volume {
                let vs = v.voxelSize
                Text("\(v.nx) × \(v.ny) × \(v.nz)  ·  " + String(format: "%.2g × %.2g × %.2g mm", vs.x, vs.y, vs.z))
                    .font(.caption2).foregroundColor(.secondary)
            } else if !space.status.isEmpty {
                Text(space.status).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
        }
        .help(path)
    }
}

// MARK: - 界面

struct ContentView: View {
    @StateObject private var vm: ViewModel = {
        let v = ViewModel()
        ViewModel.shared = v
        return v
    }()
    @ObservedObject private var l10n = L10n.shared
    @State private var dropTargeted = false
    @State private var showRegionPicker = false

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    t1Box
                    templateBox
                    regBox
                    coordBox
                    controls
                    if !vm.results.isEmpty || !vm.regionResults.isEmpty { resultsBox }
                    logBox
                }
                .padding(16)
            }
            .frame(width: 450)
            .background(Color(nsColor: .windowBackgroundColor))
            Divider()
            viewerPane.padding(10)
        }
        .id(l10n.lang)   // 切换语言时整体刷新
        .frame(minWidth: 1340, minHeight: 830)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                Text("std2sub").font(.system(size: 22, weight: .bold))
                Text(tr("MNI 标准空间坐标 → 被试个体空间坐标", "MNI coordinates → subject native space"))
                    .font(.system(size: 12)).foregroundColor(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer()
            Picker("", selection: $l10n.lang) {
                Text("中文").tag(Lang.zh)
                Text("English").tag(Lang.en)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.bottom, 2)
    }

    // 1 T1
    private var t1Box: some View {
        StepCard(number: 1, title: tr("被试 T1 图像", "Subject T1 image"), done: !vm.t1Path.isEmpty) {
            if vm.t1Path.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "square.and.arrow.down.on.square").font(.system(size: 24)).foregroundColor(Theme.input)
                    Text(tr("把 .nii / .nii.gz 文件拖到这里", "Drop a .nii / .nii.gz file here")).font(.callout)
                    Button(tr("选择文件…", "Choose file…")) { vm.pickT1() }.disabled(vm.running)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.input.opacity(dropTargeted ? 0.12 : 0.04)))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .foregroundColor(dropTargeted ? Theme.input : Theme.input.opacity(0.45)))
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "brain.head.profile").font(.system(size: 18)).foregroundColor(Theme.input)
                        .frame(width: 36, height: 36).background(Circle().fill(Theme.input.opacity(0.13)))
                    T1FileSummary(path: vm.t1Path, space: vm.t1Space)
                    Spacer(minLength: 4)
                    Button(tr("更换…", "Change…")) { vm.pickT1() }.disabled(vm.running)
                }
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.input.opacity(dropTargeted ? 0.14 : 0.06)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.input.opacity(dropTargeted ? 0.9 : 0.3), lineWidth: dropTargeted ? 2 : 1))
            }
            Text(tr("中间文件和结果都保存在 T1 所在的文件夹。", "Intermediate files and results are saved next to the T1."))
                .font(.caption).foregroundColor(.secondary)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            guard let p = providers.first, !vm.running else { return false }
            _ = p.loadObject(ofClass: URL.self) { url, _ in
                if let url { DispatchQueue.main.async { vm.t1Path = url.path } }
            }
            return true
        }
    }

    // 2 模板
    private var templateBox: some View {
        StepCard(number: 2, title: tr("MNI 参考模板", "MNI reference template"), done: vm.templateURL != nil) {
            Picker("", selection: $vm.template) {
                Text(tr("MNI152_T1_1mm_brain（T1 已去颅骨时用）", "MNI152_T1_1mm_brain (for skull-stripped T1)")).tag(TemplateChoice.brain)
                Text(tr("MNI152_T1_1mm（T1 含颅骨时用）", "MNI152_T1_1mm (for T1 with skull)")).tag(TemplateChoice.withSkull)
                Text(tr("自定义模板…", "Custom template…")).tag(TemplateChoice.custom)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .disabled(vm.running)
            if vm.template == .custom {
                HStack {
                    Text(vm.customTemplatePath.isEmpty ? tr("未选择", "Not selected") : vm.customTemplatePath)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundColor(vm.customTemplatePath.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(tr("选择…", "Choose…")) { vm.pickTemplate() }.disabled(vm.running)
                }
            }
        }
    }

    // 3 配准
    private var regReady: Bool {
        if vm.regMode == .existing { return !vm.customMatPath.isEmpty && !vm.customWarpPath.isEmpty && vm.manualIssues.isEmpty }
        return !vm.forceRecompute && (vm.existingRegistration || vm.autoDetected != nil)
    }

    @ViewBuilder private var regPill: some View {
        if vm.t1Path.isEmpty {
            EmptyView()
        } else if vm.scanning {
            Pill(text: tr("检查中…", "Checking…"), color: .secondary)
        } else if vm.regMode == .existing {
            if vm.customMatPath.isEmpty || vm.customWarpPath.isEmpty {
                Pill(text: tr("待选择", "Choose files"), color: Theme.warn, icon: "exclamationmark")
            } else if vm.manualIssues.isEmpty {
                Pill(text: tr("检查通过", "Checked"), color: Theme.ok, icon: "checkmark")
            } else {
                Pill(text: tr("有 \(vm.manualIssues.count) 个问题", "\(vm.manualIssues.count) issue(s)"), color: Theme.warn, icon: "exclamationmark")
            }
        } else if regReady {
            Pill(text: tr("复用已有配准", "Reusing"), color: Theme.ok, icon: "checkmark")
        } else {
            Pill(text: tr("需计算 · 约 10–25 分钟", "Compute · ~10–25 min"), color: Theme.warn, icon: "clock")
        }
    }

    private var autoStatus: String {
        if vm.t1Path.isEmpty { return tr("会先在 T1 所在文件夹里寻找已有的配准；找不到才计算，结果保存在 T1 文件夹，下次自动复用。",
                                         "Existing registrations next to the T1 are looked for first; otherwise one is computed, saved next to the T1 and reused next time.") }
        if vm.forceRecompute {
            return tr("将重新进行 FLIRT + FNIRT 配准（通常 10–25 分钟），并保存为新的配准文件。",
                      "FLIRT + FNIRT will be rerun (usually 10–25 min) and saved as new registration files.")
        }
        if vm.existingRegistration {
            return tr("已找到本程序之前保存的配准，将直接复用（几秒内完成）。", "A registration saved earlier by this app was found and will be reused (takes seconds).")
        }
        if vm.scanning { return tr("正在检查文件夹中已有的配准…", "Checking the folder for existing registrations…") }
        if vm.autoDetected == nil && !vm.detected.isEmpty {
            let list = vm.detected.map { "• \($0.mat.lastPathComponent) + \($0.warp.lastPathComponent)" }.joined(separator: "\n")
            return tr("文件夹中有多组可能的配准，无法确定用哪一组：\n\(list)\n请选「使用已有的配准文件」手动指定，或直接计算新的配准。",
                      "Several possible registrations are in the folder and it is unclear which one to use:\n\(list)\nPick one under “Use existing files”, or compute a new one.")
        }
        if vm.autoDetected == nil {
            return tr("文件夹中没有可用的配准，将进行 FLIRT + FNIRT 配准（通常 10–25 分钟），结果保存在 T1 文件夹，下次自动复用。",
                      "No usable registration in the folder; FLIRT + FNIRT will be run (usually 10–25 min), saved next to the T1 and reused next time.")
        }
        return ""
    }

    private func noteBox(_ color: Color, icon: String, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundColor(color).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) { content() }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(color.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(color.opacity(0.25)))
    }

    private var regBox: some View {
        StepCard(number: 3, title: tr("配准（T1 → MNI）", "Registration (T1 → MNI)"), done: !vm.t1Path.isEmpty && regReady, trailing: { regPill }) {
            Picker("", selection: $vm.regMode) {
                Text(tr("自动：首次计算，之后自动复用", "Automatic: compute once, then reuse")).tag(RegMode.auto)
                Text(tr("使用已有的配准文件（.mat + 形变场）", "Use existing files (.mat + warp field)")).tag(RegMode.existing)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .disabled(vm.running)

            if vm.regMode == .auto {
                Toggle(tr("重新计算配准（忽略已保存的结果）", "Recompute (ignore the saved registration)"), isOn: $vm.forceRecompute)
                    .disabled(vm.running)
                if let d = vm.autoDetected, !vm.existingRegistration, !vm.forceRecompute, !vm.scanning {
                    noteBox(Theme.ok, icon: "checkmark.seal.fill") {
                        Text(tr("识别到文件夹中已有的配准，将直接使用", "Found an existing registration in the folder; it will be used"))
                            .font(.caption).bold()
                        Text("\(d.mat.lastPathComponent)  +  \(d.warp.lastPathComponent)")
                            .font(.system(size: 11, design: .monospaced)).lineLimit(2).truncationMode(.middle)
                        Text(tr("依据：", "Why: ") + d.evidence.text)
                            .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                } else if !autoStatus.isEmpty {
                    if vm.existingRegistration && !vm.forceRecompute {
                        noteBox(Theme.ok, icon: "checkmark.seal.fill") { Text(autoStatus).font(.caption).fixedSize(horizontal: false, vertical: true) }
                    } else {
                        Text(autoStatus).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else {
                if vm.scanning {
                    Text(tr("正在检查文件夹中已有的配准…", "Checking the folder for existing registrations…")).font(.caption).foregroundColor(.secondary)
                } else if vm.candidates.isEmpty {
                    Text(tr("T1 文件夹中没有识别到「这个 T1 → 所选模板」的配准，请用下面的「选择…」手动指定。",
                            "No registration for this T1 → the selected template was found next to the T1; choose the files below."))
                        .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Menu {
                        ForEach(Array(vm.candidates.enumerated()), id: \.offset) { _, c in
                            Button("\(c.mat.lastPathComponent)  +  \(c.warp.lastPathComponent)") { vm.apply(c) }
                        }
                    } label: {
                        Label(tr("文件夹中识别到的配准（\(vm.candidates.count) 组）", "Registrations found in the folder (\(vm.candidates.count))"),
                              systemImage: "sparkle.magnifyingglass")
                    }
                    .fixedSize()
                    .disabled(vm.running)
                    if let a = vm.autofilledFrom {
                        Text(tr("已自动填入，依据：", "Filled in automatically. Why: ") + a.evidence.text)
                            .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if vm.customMatPath.isEmpty && vm.customWarpPath.isEmpty {
                        Text(tr("找到多组可能的配准，请从上面的菜单中选一组。", "Several possible registrations were found; pick one from the menu above."))
                            .font(.caption).foregroundColor(Theme.warn).fixedSize(horizontal: false, vertical: true)
                    }
                }
                fileRow(tr("仿射矩阵", "Affine matrix"), "flirt -omat (.mat)", vm.customMatPath) { vm.pickMat() }
                fileRow(tr("形变场", "Warp field"), "fnirt --cout (.nii.gz)", vm.customWarpPath) { vm.pickWarp() }
                if !vm.manualIssues.isEmpty {
                    noteBox(Theme.warn, icon: "exclamationmark.triangle.fill") {
                        ForEach(Array(vm.manualIssues.enumerated()), id: \.offset) { _, m in
                            Text(m.text).font(.caption).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else if !vm.customMatPath.isEmpty && !vm.customWarpPath.isEmpty {
                    noteBox(Theme.ok, icon: "checkmark.seal.fill") {
                        Text(tr("检查通过：矩阵与形变场配对，参考空间与模板一致。", "Check passed: the matrix and warp belong together and the reference space matches the template."))
                            .font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text(tr("必须是这个 T1 配准到上面所选模板得到的：flirt 的 -omat 矩阵和 fnirt 的 --cout 形变场（T1→MNI 方向，不要用 invwarp 反转过的）。",
                        "Both must come from registering this T1 to the template selected above: the flirt -omat matrix and the fnirt --cout warp (T1→MNI direction, not an invwarp-inverted field)."))
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func fileRow(_ title: String, _ hint: String, _ path: String, pick: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title + "  ").font(.system(size: 12, weight: .medium)) + Text(hint).font(.caption).foregroundColor(.secondary)
            HStack {
                Image(systemName: path.isEmpty ? "doc" : "doc.fill").foregroundColor(path.isEmpty ? .secondary : Theme.input)
                Text(path.isEmpty ? tr("未选择", "Not selected") : (path as NSString).lastPathComponent)
                    .font(.system(size: 12, weight: path.isEmpty ? .regular : .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundColor(path.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(path)
                Button(tr("选择…", "Choose…"), action: pick).disabled(vm.running)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(path.isEmpty ? Color.clear : Theme.input.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(path.isEmpty ? Theme.border : Theme.input.opacity(0.3)))
        }
    }

    // 4 坐标
    @ViewBuilder private var coordPill: some View {
        HStack(spacing: 4) {
            if !vm.points.isEmpty {
                Pill(text: tr("\(vm.points.count) 个点", "\(vm.points.count) point(s)"), icon: "mappin.and.ellipse")
            }
            if !vm.regions.isEmpty {
                Pill(text: tr("\(vm.regions.count) 个脑区", "\(vm.regions.count) region(s)"), color: Theme.regionText, icon: "square.dashed.inset.filled")
            }
        }
    }

    private var coordBox: some View {
        StepCard(number: 4, title: tr("MNI 坐标 / 脑区", "MNI coordinates / regions"), done: !vm.points.isEmpty || !vm.regions.isEmpty, trailing: { coordPill }) {
            Text(tr("坐标（mm，R A S）", "Coordinates (mm, R A S)")).font(.system(size: 12, weight: .medium))
            TextEditor(text: $vm.coordText)
                .font(.system(size: 13, design: .monospaced))
                .padding(4)
                .frame(height: 104)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(alignment: .topLeading) {
                    if vm.coordText.isEmpty {
                        Text("AntHipp  -24 -12 -30\nPosHipp  -26 -32 -6\n-46 44 38")
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.secondary.opacity(0.55))
                            .padding(.leading, 9).padding(.top, 5)
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.input.opacity(vm.coordText.isEmpty ? 0.35 : 0.7), lineWidth: 1.5))
                .disabled(vm.running)
            if vm.unparsedLineCount > 0 {
                Label(tr("有 \(vm.unparsedLineCount) 行无法识别，请修改或删除后再转换（格式：R A S 或 名称 R A S）",
                         "\(vm.unparsedLineCount) line(s) cannot be read; fix or delete them before converting (format: R A S or name R A S)"),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundColor(Theme.warn)
            }
            Text(tr("每行一个点：“R A S” 或 “名称 R A S”；空格、逗号、Tab 分隔均可；# 后为注释。输入后右侧会实时显示该点和脑区归属。",
                    "One point per line: \"R A S\" or \"name R A S\", separated by spaces, commas or tabs; # starts a comment. Each point is shown on the right with its atlas regions as you type."))
                .font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider().padding(.vertical, 2)
            HStack {
                Text(tr("脑区（整块转换）", "Regions (whole-region conversion)")).font(.system(size: 12, weight: .medium))
                Spacer()
                Button { showRegionPicker = true } label: {
                    Label(tr("添加 atlas 脑区…", "Add atlas region…"), systemImage: "plus")
                }
                .popover(isPresented: $showRegionPicker, arrowEdge: .trailing) { RegionPicker(vm: vm) }
                .disabled(vm.running || !vm.atlasesLoaded)
            }
            if !vm.regions.isEmpty {
                VStack(spacing: 4) {
                    ForEach(vm.regions) { c in
                        let on = vm.focusRegion == c.id
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 2).fill(Theme.region).frame(width: 10, height: 10)
                            Text(c.name).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            Text(vm.atlasTitle(c.atlasID)).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            Spacer(minLength: 4)
                            Button { vm.focusRegion = c.id } label: { Image(systemName: on ? "eye.fill" : "eye") }
                                .buttonStyle(.borderless).foregroundColor(on ? Theme.regionText : .secondary)
                                .help(tr("在右侧显示这个脑区", "Show this region on the right"))
                            Button { vm.removeRegion(c) } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).foregroundColor(.secondary)
                                .disabled(vm.running)
                                .help(tr("移除", "Remove"))
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.region.opacity(on ? 0.20 : 0.09)))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.region.opacity(on ? 0.8 : 0.3), lineWidth: on ? 1.5 : 1))
                        .contentShape(Rectangle())
                        .onTapGesture { vm.focusRegion = c.id }
                    }
                }
            }
            Text(tr("选中的脑区会整块转换到被试空间：显示在 T1 上，保存为与 T1 同网格的 mask（.nii.gz），并给出体积和质心坐标。",
                    "Selected regions are converted as a whole: shown on the T1, saved as masks on the T1 grid (.nii.gz), with volume and centroid."))
                .font(.caption).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var runLabel: String {
        if vm.regMode == .existing { return tr("开始转换（使用指定的配准）", "Convert (selected registration)") }
        if !vm.forceRecompute && (vm.existingRegistration || vm.autoDetected != nil) { return tr("开始转换（复用已有配准）", "Convert (reuse registration)") }
        return tr("开始转换", "Convert")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if vm.running {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(vm.status.text).font(.system(size: 12, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Text("\(vm.elapsed / 60):\(String(format: "%02d", vm.elapsed % 60))")
                            .font(.system(size: 12, design: .monospaced)).foregroundColor(.secondary)
                        Button(tr("取消", "Cancel")) { vm.cancel() }
                    }
                    ProgressView().progressViewStyle(.linear)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Theme.input.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.input.opacity(0.3)))
            } else {
                Button {
                    vm.start()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill")
                        Text(runLabel).fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!vm.canRun)
                if !vm.status.isEmpty {
                    HStack(spacing: 5) {
                        let ok = vm.status.zh.hasPrefix("完成")
                        Image(systemName: ok ? "checkmark.circle.fill" : "info.circle").foregroundColor(ok ? Theme.ok : .secondary)
                        Text(vm.status.text).font(.caption).foregroundColor(ok ? Theme.ok : .secondary)
                    }
                }
            }
        }
    }

    // 结果
    private var resultsBox: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "scope").font(.system(size: 14, weight: .semibold)).foregroundColor(Theme.nonlinear)
                Text(tr("转换结果（被试空间）", "Results (subject space)")).font(.system(size: 14, weight: .bold))
                Spacer()
                Button { vm.copyResults() } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help(tr("复制全部结果文本", "Copy all results"))
                Button { vm.revealOutput() } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help(tr("在 Finder 中显示结果文件", "Show the result files in Finder"))
            }
            ForEach(vm.results) { r in resultCard(r) }
            ForEach(vm.regionResults) { r in regionCard(r) }
            if let out = vm.lastOutput {
                Text(tr("已保存：", "Saved: ") + out.txt.lastPathComponent + " / .csv").font(.caption).foregroundColor(.secondary)
            }
            Text(tr("体素坐标从 0 开始（与 FSLeyes 一致；MATLAB/SPM 需各加 1）。", "Voxel indices are 0-based (as in FSLeyes; add 1 for MATLAB/SPM)."))
                .font(.caption2).foregroundColor(.secondary)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.nonlinear.opacity(0.35), lineWidth: 1.5))
    }

    private func resultCard(_ r: CoordResult) -> some View {
        let isSelected = vm.selectedResult?.id == r.id
        let aal = vm.atlases.first { $0.id == "aal" }?.describe(atWorld: SIMD3(r.input.r, r.input.a, r.input.s))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(r.input.name).font(.system(size: 13, weight: .bold))
                Pill(text: "MNI  \(fmt(r.input.r, 1)), \(fmt(r.input.a, 1)), \(fmt(r.input.s, 1))")
                Spacer()
                if isSelected { Image(systemName: "eye.fill").font(.system(size: 11)).foregroundColor(Theme.input).help(tr("正在右侧显示", "Shown on the right")) }
            }
            if let aal {
                Text("AAL：" + aal.text).font(.caption).foregroundColor(aal.inside ? .secondary : Theme.warn).lineLimit(1)
            }
            CoordBlock(title: tr("非线性 FNIRT", "Nonlinear (FNIRT)"), color: Theme.nonlinear, ras: r.nlRAS, vox: r.nlVox, primary: true)
            CoordBlock(title: tr("线性 FLIRT", "Linear (FLIRT)"), color: Theme.linear, ras: r.linRAS, vox: r.linVox)
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? Theme.input.opacity(0.05) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(isSelected ? Theme.input.opacity(0.55) : Theme.border, lineWidth: isSelected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { vm.select(r) }
    }

    private func regionCard(_ r: RegionResult) -> some View {
        let isSelected = vm.focusRegion == r.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 2).fill(Theme.region).frame(width: 10, height: 10)
                Text(r.choice.name).font(.system(size: 13, weight: .bold)).lineLimit(1).truncationMode(.middle)
                Pill(text: r.atlasTitle, color: Theme.regionText)
                Spacer()
                if isSelected { Image(systemName: "eye.fill").font(.system(size: 11)).foregroundColor(Theme.regionText).help(tr("正在右侧显示", "Shown on the right")) }
            }
            Text(tr("MNI 中的体积 ", "Volume in MNI ") + fmtVolume(r.mniVolume) + "  ·  " + tr("质心 ", "centroid ") +
                 [r.mniCentroid.x, r.mniCentroid.y, r.mniCentroid.z].map { String(format: "%.1f", $0) }.joined(separator: ", "))
                .font(.caption).foregroundColor(.secondary)
            RegionBlock(title: tr("非线性 FNIRT", "Nonlinear (FNIRT)"), color: Theme.nonlinear, mask: r.nl, primary: true)
            RegionBlock(title: tr("线性 FLIRT", "Linear (FLIRT)"), color: Theme.linear, mask: r.lin)
            if let f = r.nlFile {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([f] + (r.linFile.map { [$0] } ?? []))
                } label: {
                    Label(tr("在 Finder 中显示 T1 空间的 mask", "Show the T1-space masks in Finder"), systemImage: "folder")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(isSelected ? Theme.region.opacity(0.07) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(isSelected ? Theme.region.opacity(0.8) : Theme.border, lineWidth: isSelected ? 1.5 : 1))
        .contentShape(Rectangle())
        .onTapGesture { vm.focusRegion = r.id }
    }

    private var logBox: some View {
        DisclosureGroup(isExpanded: $vm.showLog) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(vm.log.isEmpty ? tr("（暂无）", "(empty)") : vm.log)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(height: 160)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .onChange(of: vm.log) { _ in proxy.scrollTo("bottom") }
            }
        } label: {
            Label(tr("运行日志", "Log"), systemImage: "terminal").font(.system(size: 12, weight: .medium)).foregroundColor(.secondary)
        }
    }

    // MARK: 右侧浏览器

    private var viewerPane: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Picker("", selection: $vm.layout) {
                    Text(tr("同时显示 MNI + T1", "MNI + T1 together")).tag(ViewerLayout.compare)
                    Text(tr("单独展示 MNI / T1", "MNI / T1 separately")).tag(ViewerLayout.single)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(tr("同时显示：MNI 和 T1 上下排列，直接对比转换前后的位置；单独展示：一次只显示 MNI 或 T1，图像更大",
                         "Together: MNI and T1 stacked, to compare positions before and after conversion. Separately: one at a time, larger images"))
                if vm.layout == .single {
                    Divider().frame(height: 18)
                    Picker("", selection: $vm.viewerTab) {
                        Text("MNI").tag(ViewerTab.mni)
                        Text(tr("被试 T1", "Subject T1")).tag(ViewerTab.t1)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    ZoomControl(space: vm.viewerTab == .mni ? vm.mniSpace : vm.t1Space)
                }
                Spacer()
                Text(tr("显示：", "Show:")).foregroundColor(.secondary).fixedSize()
                Picker("", selection: $vm.viewerSelection) {
                    ForEach(Array(vm.points.enumerated()), id: \.offset) { i, p in
                        Text("\(i + 1). \(p.name)").tag("p:\(i)")
                    }
                    if !vm.regions.isEmpty {
                        Divider()
                        ForEach(vm.regions) { c in Text("◼ \(c.name)").tag("r:" + c.id) }
                    }
                }
                .labelsHidden()
                .frame(width: 155)
                .disabled(vm.points.isEmpty && vm.regions.isEmpty)
                Button { vm.focusSelected() } label: { Image(systemName: "scope") }
                    .help(tr("十字线回到该点 / 脑区", "Move the crosshair back to this point / region"))
                    .disabled(vm.points.isEmpty && vm.regions.isEmpty)
            }
            if vm.layout == .compare {
                ComparisonView(vm: vm, mni: vm.mniSpace, t1: vm.t1Space)
            } else if vm.viewerTab == .mni {
                OrthoView(space: vm.mniSpace, markers: vm.mniMarkers) { MNIInfoView(vm: vm, space: vm.mniSpace) }
            } else if vm.t1Path.isEmpty {
                placeholder(tr("请先在左侧选择被试 T1 图像。", "Choose a subject T1 image on the left first."))
            } else {
                OrthoView(space: vm.t1Space, markers: vm.t1Markers) { T1InfoView(vm: vm, space: vm.t1Space) }
            }
        }
    }

    private func placeholder(_ s: String) -> some View {
        Text(s).foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor))
    }
}

/// 同时显示：上排 MNI，下排 T1；在任一侧点击，另一侧跳到对应位置
struct ComparisonView: View {
    @ObservedObject var vm: ViewModel
    @ObservedObject var mni: SpaceModel
    @ObservedObject var t1: SpaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(tr("MNI 标准脑", "MNI template")).font(.headline)
                legendDot(.red, tr("输入的点", "input point"))
                Spacer()
                ZoomControl(space: mni)
                Text("MNI " + fmt3(mni.cursor)).font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
            }
            HStack(spacing: 4) {
                ForEach(Plane.allCases, id: \.self) { p in
                    SlicePanel(space: mni, plane: p, markers: vm.mniMarkers, onUserMove: vm.userMovedMNI)
                }
            }
            HStack(spacing: 8) {
                Text(tr("被试 T1", "Subject T1")).font(.headline)
                legendDot(Theme.nonlinear, "FNIRT")
                legendDot(Theme.linear, "FLIRT")
                Spacer()
                ZoomControl(space: t1).disabled(vm.t1Path.isEmpty)
                Toggle(tr("联动光标", "Link cursors"), isOn: $vm.linkCursors)
                    .toggleStyle(.checkbox)
                    .disabled(!vm.canLink)
                Text(linkHint).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
            if vm.t1Path.isEmpty {
                Text(tr("请先在左侧选择被试 T1 图像。", "Choose a subject T1 image on the left first."))
                    .foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .controlBackgroundColor))
            } else {
                HStack(spacing: 4) {
                    ForEach(Plane.allCases, id: \.self) { p in
                        SlicePanel(space: t1, plane: p, markers: vm.t1Markers, onUserMove: vm.userMovedT1)
                    }
                }
            }
            HStack(alignment: .top, spacing: 4) {
                ScrollView { MNIInfoView(vm: vm, space: mni).padding(8).frame(maxWidth: .infinity, alignment: .leading) }
                    .background(Color(nsColor: .controlBackgroundColor))
                ScrollView { T1InfoView(vm: vm, space: t1).padding(8).frame(maxWidth: .infinity, alignment: .leading) }
                    .background(Color(nsColor: .controlBackgroundColor))
            }
            .frame(height: 215)
        }
    }

    private var linkHint: String {
        if !vm.canLink { return tr("完成配准后可联动", "available after registration") }
        if !vm.linkStatus.isEmpty { return vm.linkStatus }
        if !vm.linkCursors { return "" }
        return tr("点击任一侧，另一侧跳到对应位置（\(vm.t1Target == .nonlinear ? "FNIRT" : "FLIRT")）",
                  "click either side; the other follows (\(vm.t1Target == .nonlinear ? "FNIRT" : "FLIRT"))")
    }

    private func legendDot(_ c: Color, _ s: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(c).frame(width: 8, height: 8)
            Text(s).font(.caption).foregroundColor(.secondary)
        }
    }
}

struct ZoomControl: View {
    @ObservedObject var space: SpaceModel

    var body: some View {
        HStack(spacing: 4) {
            Button { space.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(space.zoom <= 1.001).help(tr("缩小", "Zoom out"))
            Text(zoomText)
                .monospacedDigit().frame(width: 36)
                .help(tr("在图像上滚动滚轮或双指捏合，也可以缩放", "You can also scroll or pinch over an image to zoom"))
            Button { space.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .disabled(space.zoom >= SpaceModel.maxZoom - 0.001)
                .help(tr("以光标为中心放大（也可在图像上滚动滚轮）", "Zoom in around the cursor (or scroll over an image)"))
        }
    }

    private var zoomText: String {
        let z = space.zoom
        if z < 1.001 { return "1×" }
        return String(format: abs(z - z.rounded()) < 0.05 ? "%.0f×" : "%.1f×", z)
    }
}

struct MNIInfoView: View {
    @ObservedObject var vm: ViewModel
    @ObservedObject var space: SpaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let c = vm.focusedRegion {
                // 输入脑区：高亮
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2).fill(Theme.region).frame(width: 10, height: 10)
                        Text(tr("输入脑区", "Input region")).font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.regionText)
                        Text(vm.atlasTitle(c.atlasID)).font(.caption).foregroundColor(.secondary)
                    }
                    Text(c.name).font(.system(size: 15, weight: .bold)).fixedSize(horizontal: false, vertical: true)
                    if let m = vm.mniMask(c) {
                        Text(fmtVolume(m.volume) + "  ·  " + tr("质心 MNI ", "centroid MNI ") +
                             [m.centroid.x, m.centroid.y, m.centroid.z].map { String(format: "%.1f", $0) }.joined(separator: ", "))
                            .font(.system(size: 12, design: .monospaced)).foregroundColor(.secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.region.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.region.opacity(0.45)))
            } else if let p = vm.selectedInput {
                // 输入点：高亮
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.red).frame(width: 9, height: 9)
                        Text(tr("输入点", "Input point")).font(.system(size: 11, weight: .semibold)).foregroundColor(Theme.input)
                        Text(p.name).font(.system(size: 13, weight: .bold))
                    }
                    Text("MNI  " + [p.r, p.a, p.s].map { fmt($0, 1) }.joined(separator: ",  "))
                        .font(.system(size: 15, weight: .semibold, design: .monospaced))
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7).fill(Theme.input.opacity(0.09)))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Theme.input.opacity(0.3)))
                if simd_length(space.cursor - SIMD3(p.r, p.a, p.s)) > 0.01 {
                    Label(tr("光标已离开输入点，点上方 ⌖ 可返回。", "The cursor has left the input point; click ⌖ above to go back."),
                          systemImage: "arrow.uturn.backward.circle")
                        .font(.caption).foregroundColor(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(tr("在左侧输入 MNI 坐标后，这里会显示该点的脑区归属。", "Enter MNI coordinates on the left to see the atlas regions here."))
                    .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text(tr("光标", "Cursor")).font(.caption).foregroundColor(.secondary)
                Text("MNI " + fmt3(space.cursor)).font(.system(size: 12, design: .monospaced))
            }
            Text(tr("光标处的脑区", "Regions at the cursor")).font(.system(size: 12, weight: .semibold)).padding(.top, 2)
            if !vm.atlasesLoaded {
                Text(tr("正在加载 atlas…", "Loading atlases…")).foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                ForEach(vm.atlases) { a in
                    let d = a.describe(atWorld: space.cursor)
                    HStack(alignment: .top, spacing: 7) {
                        RoundedRectangle(cornerRadius: 1.5).fill(d.inside ? Theme.ok : Theme.warn.opacity(0.7)).frame(width: 3)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(vm.atlasTitle(a.id)).font(.caption2).foregroundColor(.secondary)
                            Text(d.text).font(.system(size: 12, weight: d.inside ? .semibold : .regular))
                                .foregroundColor(d.inside ? .primary : Theme.warn)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            if !vm.atlasFailed.isEmpty {
                Text(tr("无法加载：", "Failed to load: ") + vm.atlasFailed.map(vm.atlasTitle).joined(separator: ", "))
                    .font(.caption).foregroundColor(.red)
            }
            Divider()
            Picker(tr("叠加 atlas：", "Atlas overlay:"), selection: $vm.overlayID) {
                Text(tr("无", "None")).tag("none")
                ForEach(vm.atlases) { Text(vm.atlasTitle($0.id)).tag($0.id) }
            }
            Text(tr("在切面上点击或拖动可移动光标。", "Click or drag on a slice to move the cursor."))
                .font(.caption).foregroundColor(.secondary)
        }
        .textSelection(.enabled)
    }
}

struct T1InfoView: View {
    @ObservedObject var vm: ViewModel
    @ObservedObject var space: SpaceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let rr = vm.focusedRegionResult {
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2).fill(Theme.region).frame(width: 10, height: 10)
                    Text(rr.choice.name).font(.system(size: 13, weight: .bold)).lineLimit(1).truncationMode(.middle)
                    Pill(text: rr.atlasTitle, color: Theme.regionText)
                }
                RegionBlock(title: tr("非线性 FNIRT", "Nonlinear (FNIRT)"), color: Theme.nonlinear, mask: rr.nl, primary: true)
                RegionBlock(title: tr("线性 FLIRT", "Linear (FLIRT)"), color: Theme.linear, mask: rr.lin)
                Text(tr("两种方法的重叠（Dice）", "Overlap of the two methods (Dice) ") + String(format: " %.2f", rr.dice))
                    .font(.caption).foregroundColor(.secondary)
            } else if vm.focusedRegion != nil {
                Text(vm.running ? tr("正在转换，完成后这个脑区会显示在 T1 上。", "Converting… the region will appear on the T1 when done.")
                                : tr("点「开始转换」后，这个脑区会整块显示在 T1 上。", "Click Convert to show this region on the T1."))
                    .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let r = vm.selectedResult {
                HStack(spacing: 6) {
                    Text(r.input.name).font(.system(size: 13, weight: .bold))
                    Pill(text: "MNI  \(fmt(r.input.r, 1)), \(fmt(r.input.a, 1)), \(fmt(r.input.s, 1))")
                }
                CoordBlock(title: tr("非线性 FNIRT", "Nonlinear (FNIRT)"), color: Theme.nonlinear, ras: r.nlRAS, vox: r.nlVox, primary: true)
                CoordBlock(title: tr("线性 FLIRT", "Linear (FLIRT)"), color: Theme.linear, ras: r.linRAS, vox: r.linVox)
                let diff = simd_length(SIMD3(r.nlRAS[0] - r.linRAS[0], r.nlRAS[1] - r.linRAS[1], r.nlRAS[2] - r.linRAS[2]))
                Text(tr("两种方法相差 ", "The two methods differ by ") + String(format: "%.1f mm", diff))
                    .font(.caption).foregroundColor(.secondary)
            } else if vm.selectedInput != nil && !vm.results.isEmpty {
                Text(tr("这个点还没有转换结果（坐标在转换后有改动），请重新点「开始转换」。",
                        "This point has no result yet (coordinates changed after the last run); click Convert again."))
                    .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(vm.running ? tr("正在转换，完成后转换得到的点会显示在 T1 上。", "Converting… the converted points will appear on the T1 when done.")
                                : tr("完成转换后，转换得到的点会显示在 T1 上。", "After conversion, the converted points are shown on the T1."))
                    .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Picker(tr("T1 十字线使用：", "T1 crosshair uses:"), selection: $vm.t1Target) {
                Text(tr("非线性", "Nonlinear")).tag(T1Target.nonlinear)
                Text(tr("线性", "Linear")).tag(T1Target.linear)
            }
            .pickerStyle(.segmented)
            Divider()
            HStack {
                Text(tr("光标", "Cursor")).font(.caption).foregroundColor(.secondary)
                Text("RAS " + fmt3(space.cursor)).font(.system(size: 12, design: .monospaced))
            }
            if let v = space.voxel(of: space.cursor) {
                HStack {
                    Text(tr("体素", "Voxel")).font(.caption).foregroundColor(.secondary)
                    Text(fmt3(v)).font(.system(size: 12, design: .monospaced))
                }
            }
            Text(tr("在切面上点击或拖动可移动光标。", "Click or drag on a slice to move the cursor."))
                .font(.caption).foregroundColor(.secondary)
        }
        .textSelection(.enabled)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if FORCE_DARK   // 仅用于测试深色模式，正式版不编译
        NSApp.appearance = NSAppearance(named: .darkAqua)
        #endif
        DispatchQueue.global(qos: .utility).async { _ = Bundled.fslRoot }   // 提前准备好 FSL（见 Bundled.fslRoot）
    }
    func applicationWillTerminate(_ notification: Notification) { ViewModel.shared?.cancel() }

    /// 把 .nii/.nii.gz 拖到程序图标上（或“打开方式”）时，直接填入 T1
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        func apply(_ tries: Int) {
            if let vm = ViewModel.shared {
                if !vm.running { vm.t1Path = url.path }
            } else if tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { apply(tries - 1) }
            }
        }
        apply(25)
    }
}

@main
struct Std2SubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var l10n = L10n.shared

    var body: some Scene {
        WindowGroup("std2sub") {
            ContentView()
        }
        .handlesExternalEvents(matching: [])
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appInfo) {
                Button(tr("关于 std2sub", "About std2sub")) {
                    let credits = NSAttributedString(string: tr(
                        "MNI 标准空间坐标 → 被试个体空间坐标\n作者：Dr.fufuko\n\n内置 FSL 6.0 的 flirt / fnirt / std2imgcoord / img2stdcoord（FMRIB, University of Oxford），仅限非商业用途，详见 LICENCE.FSL。",
                        "MNI coordinates → subject native space\nAuthor: Dr.fufuko\n\nBundles flirt / fnirt / std2imgcoord / img2stdcoord from FSL 6.0 (FMRIB, University of Oxford), for non-commercial use only; see LICENCE.FSL."))
                    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
                }
            }
        }
    }
}
