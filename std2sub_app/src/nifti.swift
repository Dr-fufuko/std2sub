// 最小的 NIfTI-1 读取器（.nii / .nii.gz），只取第一个 volume。
// 仿射矩阵选择与 nibabel / FSL 一致：sform_code > 0 用 sform，否则 qform，都没有则用 pixdim。

import Foundation
import Compression
import simd

enum NiftiError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}

struct Volume {
    let nx: Int, ny: Int, nz: Int
    let data: [Float]
    let affine: simd_double4x4     // 体素 (i,j,k,1) → 世界坐标 (mm)
    let inverse: simd_double4x4
    let lo: Float, hi: Float       // 显示窗宽

    var voxelSize: SIMD3<Double> {
        SIMD3(simd_length(affine.columns.0.xyz), simd_length(affine.columns.1.xyz), simd_length(affine.columns.2.xyz))
    }

    func toVoxel(_ w: SIMD3<Double>) -> SIMD3<Double> { (inverse * SIMD4(w, 1)).xyz }
    func toWorld(_ v: SIMD3<Double>) -> SIMD3<Double> { (affine * SIMD4(v, 1)).xyz }

    /// 体素中心在 [-0.5, n-0.5] 内视为在图像内
    @inline(__always)
    func sample(_ v: SIMD3<Double>) -> Float? {
        let x = v.x, y = v.y, z = v.z
        if x < -0.5 || y < -0.5 || z < -0.5 || x > Double(nx) - 0.5 || y > Double(ny) - 0.5 || z > Double(nz) - 0.5 { return nil }
        let cx = min(max(x, 0), Double(nx - 1)), cy = min(max(y, 0), Double(ny - 1)), cz = min(max(z, 0), Double(nz - 1))
        let i0 = Int(cx), j0 = Int(cy), k0 = Int(cz)
        let i1 = min(i0 + 1, nx - 1), j1 = min(j0 + 1, ny - 1), k1 = min(k0 + 1, nz - 1)
        let fx = Float(cx - Double(i0)), fy = Float(cy - Double(j0)), fz = Float(cz - Double(k0))
        let sxy = nx * ny
        @inline(__always) func at(_ i: Int, _ j: Int, _ k: Int) -> Float { data[i + nx * j + sxy * k] }
        let c00 = at(i0, j0, k0) * (1 - fx) + at(i1, j0, k0) * fx
        let c10 = at(i0, j1, k0) * (1 - fx) + at(i1, j1, k0) * fx
        let c01 = at(i0, j0, k1) * (1 - fx) + at(i1, j0, k1) * fx
        let c11 = at(i0, j1, k1) * (1 - fx) + at(i1, j1, k1) * fx
        let c0 = c00 * (1 - fy) + c10 * fy
        let c1 = c01 * (1 - fy) + c11 * fy
        return c0 * (1 - fz) + c1 * fz
    }

    /// 图像在世界坐标中的外包盒
    var worldBounds: (lo: SIMD3<Double>, hi: SIMD3<Double>) {
        var lo = SIMD3<Double>(repeating: .infinity), hi = SIMD3<Double>(repeating: -.infinity)
        for i in [-0.5, Double(nx) - 0.5] { for j in [-0.5, Double(ny) - 0.5] { for k in [-0.5, Double(nz) - 0.5] {
            let w = toWorld(SIMD3(i, j, k))
            lo = simd_min(lo, w); hi = simd_max(hi, w)
        } } }
        return (lo, hi)
    }
}

extension SIMD4 where Scalar == Double {
    var xyz: SIMD3<Double> { SIMD3(x, y, z) }
}

// MARK: - gzip

func gunzip(_ bytes: [UInt8]) throws -> [UInt8] {
    guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
        throw NiftiError.message(tr("不是有效的 gzip 文件", "Not a valid gzip file"))
    }
    let flg = bytes[3]
    var pos = 10
    if flg & 4 != 0 { pos += 2 + (Int(bytes[pos]) | Int(bytes[pos + 1]) << 8) }
    if flg & 8 != 0 { while pos < bytes.count && bytes[pos] != 0 { pos += 1 }; pos += 1 }
    if flg & 16 != 0 { while pos < bytes.count && bytes[pos] != 0 { pos += 1 }; pos += 1 }
    if flg & 2 != 0 { pos += 2 }
    let n = bytes.count
    let isize = Int(UInt32(bytes[n - 4]) | UInt32(bytes[n - 3]) << 8 | UInt32(bytes[n - 2]) << 16 | UInt32(bytes[n - 1]) << 24)

    let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    defer { stream.deallocate() }
    guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
        throw NiftiError.message(tr("无法初始化解压", "Cannot initialise decompression"))
    }
    defer { compression_stream_destroy(stream) }

    var out = [UInt8]()
    out.reserveCapacity(max(isize, bytes.count * 3))
    let chunk = 1 << 20
    let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
    defer { dst.deallocate() }

    try bytes.withUnsafeBufferPointer { sp in
        stream.pointee.src_ptr = sp.baseAddress! + pos
        stream.pointee.src_size = sp.count - pos
        var status: compression_status
        repeat {
            stream.pointee.dst_ptr = dst
            stream.pointee.dst_size = chunk
            status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            if status == COMPRESSION_STATUS_ERROR { throw NiftiError.message(tr("gzip 解压失败", "gzip decompression failed")) }
            out.append(contentsOf: UnsafeBufferPointer(start: dst, count: chunk - stream.pointee.dst_size))
        } while status == COMPRESSION_STATUS_OK
    }
    return out
}

// MARK: - NIfTI

/// NIfTI-1 头文件中本程序用到的字段
struct NiftiHeader {
    let swap: Bool
    let dims: [Int]            // dim[1...3]
    let pixdim: [Double]       // |pixdim[1...3]|
    let qfacNegative: Bool
    let datatype: Int
    let voxOffset: Int
    let slope: Double
    let inter: Double
    let intent: Int
    let intentP: [Double]      // intent_p1...p3
    let qformCode: Int
    let sformCode: Int
    let qoffset: SIMD3<Double>
    let sform: simd_double4x4  // srow_x/y/z 原样
    let affine: simd_double4x4 // 实际使用的体素→世界矩阵（与 nibabel / FSL 一致）
}

func parseNiftiHeader(_ bytes: [UInt8]) throws -> NiftiHeader {
    guard bytes.count >= 352 else { throw NiftiError.message(tr("文件太小，不是 NIfTI 图像", "File too small to be a NIfTI image")) }

    let le = Int32(bitPattern: UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24)
    let swap: Bool
    if le == 348 { swap = false } else if le.byteSwapped == 348 { swap = true }
    else if le == 540 || le.byteSwapped == 540 { throw NiftiError.message(tr("暂不支持 NIfTI-2 格式", "NIfTI-2 is not supported yet")) }
    else { throw NiftiError.message(tr("不是 NIfTI-1 图像（.nii / .nii.gz）", "Not a NIfTI-1 image (.nii / .nii.gz)")) }

    func u16(_ o: Int) -> UInt16 { let v = UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8; return swap ? v.byteSwapped : v }
    func u32(_ o: Int) -> UInt32 {
        let v = UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24
        return swap ? v.byteSwapped : v
    }
    func i16(_ o: Int) -> Int { Int(Int16(bitPattern: u16(o))) }
    func f32(_ o: Int) -> Double { Double(Float(bitPattern: u32(o))) }

    let dims = [max(i16(42), 1), max(i16(44), 1), max(i16(46), 1)]
    let pixdim = (0..<4).map { f32(76 + 4 * $0) }
    var slope = f32(112), inter = f32(116)
    if slope == 0 || !slope.isFinite { slope = 1; inter = 0 }
    if !inter.isFinite { inter = 0 }
    let qformCode = i16(252), sformCode = i16(254)
    let rows = (0..<3).map { r in SIMD4((0..<4).map { f32(280 + 16 * r + 4 * $0) }) }
    let sform = simd_double4x4(rows: [rows[0], rows[1], rows[2], SIMD4(0, 0, 0, 1)])
    let qoffset = SIMD3(f32(268), f32(272), f32(276))

    var affine = matrix_identity_double4x4
    if sformCode > 0 {
        affine = sform
    } else if qformCode > 0 {
        let b = f32(256), c = f32(260), d = f32(264)
        let a = sqrt(max(0, 1 - (b * b + c * c + d * d)))
        let qfac: Double = pixdim[0] < 0 ? -1 : 1
        let dx = pixdim[1], dy = pixdim[2], dz = pixdim[3] * qfac
        let r = simd_double3x3(rows: [
            SIMD3(a * a + b * b - c * c - d * d, 2 * (b * c - a * d), 2 * (b * d + a * c)),
            SIMD3(2 * (b * c + a * d), a * a + c * c - b * b - d * d, 2 * (c * d - a * b)),
            SIMD3(2 * (b * d - a * c), 2 * (c * d + a * b), a * a + d * d - c * c - b * b),
        ])
        affine = simd_double4x4(columns: (SIMD4(r.columns.0 * dx, 0), SIMD4(r.columns.1 * dy, 0), SIMD4(r.columns.2 * dz, 0),
                                          SIMD4(qoffset, 1)))
    } else {
        affine = simd_double4x4(diagonal: SIMD4(pixdim[1] == 0 ? 1 : pixdim[1], pixdim[2] == 0 ? 1 : pixdim[2],
                                                 pixdim[3] == 0 ? 1 : pixdim[3], 1))
    }

    return NiftiHeader(swap: swap, dims: dims, pixdim: pixdim[1...3].map { abs($0) }, qfacNegative: pixdim[0] < 0,
                       datatype: i16(70), voxOffset: Int(f32(108)), slope: slope, inter: inter,
                       intent: i16(68), intentP: [f32(56), f32(60), f32(64)],
                       qformCode: qformCode, sformCode: sformCode, qoffset: qoffset, sform: sform, affine: affine)
}

/// 只读头文件（.nii.gz 只解压开头一小段），用于快速检查大量文件
func readNiftiHeader(_ url: URL) throws -> NiftiHeader {
    let fh = try FileHandle(forReadingFrom: url)
    defer { try? fh.close() }
    let head = [UInt8](fh.readData(ofLength: 1 << 18))
    if head.count >= 2 && head[0] == 0x1f && head[1] == 0x8b {
        return try parseNiftiHeader(try gunzipPrefix(head, count: 352))
    }
    return try parseNiftiHeader(head)
}

/// 解压 gzip 数据的开头 count 个字节（输入可以是不完整的 gzip 文件）
func gunzipPrefix(_ bytes: [UInt8], count need: Int) throws -> [UInt8] {
    guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
        throw NiftiError.message(tr("不是有效的 gzip 文件", "Not a valid gzip file"))
    }
    let flg = bytes[3]
    var pos = 10
    if flg & 4 != 0 { pos += 2 + (Int(bytes[pos]) | Int(bytes[pos + 1]) << 8) }
    if flg & 8 != 0 { while pos < bytes.count && bytes[pos] != 0 { pos += 1 }; pos += 1 }
    if flg & 16 != 0 { while pos < bytes.count && bytes[pos] != 0 { pos += 1 }; pos += 1 }
    if flg & 2 != 0 { pos += 2 }
    guard pos < bytes.count else { throw NiftiError.message(tr("gzip 解压失败", "gzip decompression failed")) }

    let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    defer { stream.deallocate() }
    guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
        throw NiftiError.message(tr("无法初始化解压", "Cannot initialise decompression"))
    }
    defer { compression_stream_destroy(stream) }

    var out = [UInt8]()
    let chunk = 1 << 16
    let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
    defer { dst.deallocate() }
    try bytes.withUnsafeBufferPointer { sp in
        stream.pointee.src_ptr = sp.baseAddress! + pos
        stream.pointee.src_size = sp.count - pos
        while out.count < need {
            stream.pointee.dst_ptr = dst
            stream.pointee.dst_size = chunk
            let status = compression_stream_process(stream, 0)
            if status == COMPRESSION_STATUS_ERROR { throw NiftiError.message(tr("gzip 解压失败", "gzip decompression failed")) }
            let produced = chunk - stream.pointee.dst_size
            out.append(contentsOf: UnsafeBufferPointer(start: dst, count: produced))
            if status == COMPRESSION_STATUS_END || produced == 0 { break }
        }
    }
    return out
}

func loadNifti(_ url: URL) throws -> Volume {
    let raw = [UInt8](try Data(contentsOf: url))
    let bytes = (raw.count >= 2 && raw[0] == 0x1f && raw[1] == 0x8b) ? try gunzip(raw) : raw
    let h = try parseNiftiHeader(bytes)
    let swap = h.swap
    func u16(_ o: Int) -> UInt16 { let v = UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8; return swap ? v.byteSwapped : v }
    func u32(_ o: Int) -> UInt32 {
        let v = UInt32(bytes[o]) | UInt32(bytes[o + 1]) << 8 | UInt32(bytes[o + 2]) << 16 | UInt32(bytes[o + 3]) << 24
        return swap ? v.byteSwapped : v
    }
    let nx = h.dims[0], ny = h.dims[1], nz = h.dims[2]
    let datatype = h.datatype, voxOffset = h.voxOffset, slope = h.slope, inter = h.inter, affine = h.affine

    let n = nx * ny * nz
    let bpv: Int
    switch datatype {
    case 2, 256: bpv = 1
    case 4, 512: bpv = 2
    case 8, 16, 768: bpv = 4
    case 64: bpv = 8
    default: throw NiftiError.message(tr("不支持的数据类型（datatype=\(datatype)）", "Unsupported datatype (\(datatype))"))
    }
    let start = max(voxOffset, 352)
    guard bytes.count >= start + n * bpv else { throw NiftiError.message(tr("图像数据不完整", "Image data is truncated")) }

    var data = [Float](repeating: 0, count: n)
    let s = Float(slope), t = Float(inter)
    data.withUnsafeMutableBufferPointer { out in
        for idx in 0..<n {
            let o = start + idx * bpv
            let v: Float
            switch datatype {
            case 2: v = Float(bytes[o])
            case 256: v = Float(Int8(bitPattern: bytes[o]))
            case 4: v = Float(Int16(bitPattern: u16(o)))
            case 512: v = Float(u16(o))
            case 8: v = Float(Int32(bitPattern: u32(o)))
            case 768: v = Float(u32(o))
            case 16: v = Float(bitPattern: u32(o))
            default: // 64
                var raw = UInt64(0)
                for k in 0..<8 { raw |= UInt64(bytes[o + k]) << (8 * UInt64(k)) }
                if swap { raw = raw.byteSwapped }
                v = Float(Double(bitPattern: raw))
            }
            out[idx] = v.isFinite ? v * s + t : 0
        }
    }

    // 显示窗宽：非零体素的 0.5% / 99.5% 分位
    let stride = max(1, n / 300_000)
    var samples = [Float]()
    samples.reserveCapacity(n / stride + 1)
    var minV = Float.infinity
    for i in Swift.stride(from: 0, to: n, by: stride) {
        let v = data[i]
        minV = min(minV, v)
        if v != 0 { samples.append(v) }
    }
    samples.sort()
    var lo: Float = 0, hi: Float = 1
    if !samples.isEmpty {
        lo = minV >= 0 ? 0 : samples[Int(Double(samples.count - 1) * 0.005)]
        hi = samples[Int(Double(samples.count - 1) * 0.995)]
        if hi <= lo { hi = lo + 1 }
    }
    return Volume(nx: nx, ny: ny, nz: nz, data: data, affine: affine, inverse: affine.inverse, lo: lo, hi: hi)
}
