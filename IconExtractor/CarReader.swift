import Compression
import CoreGraphics
import Foundation
import UIKit

struct CarRenditionMetadata {
    let width: Int
    let height: Int
    let layout: UInt16
    let scaleFactor: Int
    let renditionName: String
    let assetNames: [String]
}

/// Pure-Swift reader for CoreUI compiled asset catalogs (`Assets.car`, BOMStore).
/// Parses BOM block/variable tables and B+ trees, maps rendition blocks to their
/// asset (facet) names via KEYFORMAT + FACETKEYS, and decodes image pixel data
/// using Apple's native Compression framework (LZFSE).
enum CarReader {
    private struct PointerBox {
        let base: UnsafeRawPointer
        let count: Int

        func u8(_ off: Int) -> UInt8 {
            guard off >= 0, off < count else { return 0 }
            return base.load(fromByteOffset: off, as: UInt8.self)
        }
        func le16(_ off: Int) -> UInt16 {
            UInt16(u8(off)) | (UInt16(u8(off + 1)) << 8)
        }
        func le32(_ off: Int) -> UInt32 {
            UInt32(le16(off)) | (UInt32(le16(off + 2)) << 16)
        }
        func be16(_ off: Int) -> UInt16 {
            (UInt16(u8(off)) << 8) | UInt16(u8(off + 1))
        }
        func be32(_ off: Int) -> UInt32 {
            (UInt32(be16(off)) << 16) | UInt32(be16(off + 2))
        }
        func data(_ off: Int, _ len: Int) -> Data {
            guard off >= 0, len > 0, off + len <= count else { return Data() }
            return Data(bytes: base.advanced(by: off), count: len)
        }
    }

    private static func fourCC(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func isAsciiTag(_ data: Data, _ s: String) -> Bool {
        let target = Array(s.utf8)
        guard data.count >= target.count, !target.isEmpty else { return false }
        let base = data.startIndex
        for i in 0..<target.count where data[base + i] != target[i] {
            return false
        }
        return true
    }

    /// Enumerates image rendition blocks in `Assets.car` and invokes `emit` with
    /// metadata first; pixels are decoded only when `shouldDecode` returns true.
    static func enumerateRenditions(
        in carData: Data,
        shouldDecode: (CarRenditionMetadata) -> Bool,
        emit: (CarRenditionMetadata, UIImage?) -> Void
    ) {
        guard carData.count >= 64 else { return }
        carData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let r = PointerBox(base: base, count: raw.count)

            guard r.data(0, 8) == Data("BOMStore".utf8) else { return }
            let indexOffset = Int(r.be32(16))
            let varsOffset = Int(r.be32(24))

            // Block pointer table (indices are 1-based block IDs; index 0 unused).
            let numPtrs = Int(r.be32(indexOffset))
            guard numPtrs > 0, numPtrs < 1_000_000, indexOffset + 4 + numPtrs * 8 <= r.count else { return }
            var blocks = [(off: Int, len: Int)](repeating: (0, 0), count: numPtrs + 1)
            for i in 0..<numPtrs {
                let entry = indexOffset + 4 + i * 8
                let addr = Int(r.be32(entry))
                let len = Int(r.be32(entry + 4))
                if addr > 0, len > 0, addr + len <= r.count {
                    blocks[i + 1] = (addr, len)
                }
            }

            // Named blocks (BOM variable table).
            var namedBlocks: [String: Int] = [:]
            let varCount = Int(r.be32(varsOffset))
            if varCount < 10_000 {
                var p = varsOffset + 4
                for _ in 0..<varCount {
                    guard p + 5 <= r.count else { break }
                    let blockIdx = Int(r.be32(p))
                    let nameLen = Int(r.u8(p + 4))
                    guard p + 5 + nameLen <= r.count else { break }
                    let name = String(decoding: r.data(p + 5, nameLen), as: UTF8.self)
                    namedBlocks[name] = blockIdx
                    p += 5 + nameLen
                }
            }

            func blockRange(_ idx: Int) -> (off: Int, len: Int)? {
                guard idx >= 1, idx < blocks.count else { return nil }
                let b = blocks[idx]
                guard b.len > 0 else { return nil }
                return b
            }

            // Walk B+ tree leaf nodes in order starting from the leftmost leaf.
            func walkTree(_ treeBlockIdx: Int, visit: (Data, Int) -> Void) {
                guard let t = blockRange(treeBlockIdx), t.len >= 20 else { return }
                guard r.data(t.off, 4) == Data("tree".utf8) else { return }
                var nodeIdx = Int(r.be32(t.off + 8))
                var depthGuard = 0
                while depthGuard < 128 {
                    depthGuard += 1
                    guard let n = blockRange(nodeIdx), n.len >= 12 else { return }
                    if r.be16(n.off) != 0 { break }
                    nodeIdx = Int(r.be32(n.off + 12))
                }

                var visited = Set<Int>()
                while visited.count < numPtrs, let n = blockRange(nodeIdx), n.len >= 12 {
                    if visited.contains(nodeIdx) { break }
                    visited.insert(nodeIdx)
                    let isLeaf = r.be16(n.off)
                    if isLeaf == 0 {
                        // Unexpected non-leaf in chain; stop safely.
                        break
                    }
                    let count = Int(r.be16(n.off + 2))
                    let forward = Int(r.be32(n.off + 4))
                    for j in 0..<count {
                        let e = n.off + 12 + j * 8
                        guard e + 8 <= n.off + n.len else { break }
                        let valIdx = Int(r.be32(e))
                        let keyIdx = Int(r.be32(e + 4))
                        if let kb = blockRange(keyIdx) {
                            visit(r.data(kb.off, kb.len), valIdx)
                        }
                    }
                    if forward == 0 { break }
                    nodeIdx = forward
                }
            }

            // KEYFORMAT: attribute IDs for each uint16 token position in rendition keys.
            var keyTokens: [UInt32] = []
            if let kfIdx = namedBlocks["KEYFORMAT"], let kf = blockRange(kfIdx), kf.len >= 12 {
                let maxTokens = Int(r.le32(kf.off + 8))
                if maxTokens > 0, maxTokens < 256, kf.len >= 12 + maxTokens * 4 {
                    for i in 0..<maxTokens {
                        keyTokens.append(r.le32(kf.off + 12 + i * 4))
                    }
                }
            }
            let identifierPos = keyTokens.firstIndex(of: 17)
            let keyTokenBytes = keyTokens.count * 2

            // FACETKEYS: facet (asset) name -> renditionkeytoken attributes (17 = Identifier).
            var facetsByIdentifier: [UInt16: [String]] = [:]
            if let fkIdx = namedBlocks["FACETKEYS"] {
                walkTree(fkIdx) { keyData, valueBlockIdx in
                    guard !keyData.isEmpty else { return }
                    let nameSlice = keyData.firstIndex(of: 0).map { keyData[..<$0] } ?? keyData[keyData.startIndex...]
                    let facetName = String(decoding: nameSlice, as: UTF8.self)
                    guard !facetName.isEmpty, let vb = blockRange(valueBlockIdx), vb.len >= 6 else { return }
                    let numAttrs = Int(r.le16(vb.off + 4))
                    guard numAttrs < 256, vb.len >= 6 + numAttrs * 4 else { return }
                    for k in 0..<numAttrs {
                        let attrName = r.le16(vb.off + 6 + k * 4)
                        let attrValue = r.le16(vb.off + 8 + k * 4)
                        if attrName == 17 {
                            facetsByIdentifier[attrValue, default: []].append(facetName)
                        }
                    }
                }
            }

            // Map rendition value block index -> facet names via RENDITIONS keys.
            var facetsForBlock: [Int: [String]] = [:]
            if let rendIdx = namedBlocks["RENDITIONS"] {
                walkTree(rendIdx) { keyData, valueBlockIdx in
                    guard let idPos = identifierPos, keyTokenBytes > 0 else { return }
                    let baseOffset = keyData.count - keyTokenBytes
                    guard baseOffset >= 0 else { return }
                    let baseIdx = keyData.startIndex
                    let off = baseIdx + baseOffset + idPos * 2
                    let idVal = UInt16(keyData[off]) | (UInt16(keyData[off + 1]) << 8)
                    facetsForBlock[valueBlockIdx] = facetsByIdentifier[idVal] ?? []
                }
            }

            // Collect all CSI rendition blocks (from RENDITIONS tree and block table).
            var renditionBlockIDs = Set<Int>(facetsForBlock.keys)
            for idx in 1..<blocks.count where blocks[idx].len >= 184 {
                let off = blocks[idx].off
                if r.le32(off) == fourCC("CTSI") {
                    renditionBlockIDs.insert(idx)
                }
            }

            for blockID in renditionBlockIDs.sorted() {
                guard let b = blockRange(blockID), b.len >= 184 else { continue }
                let off = b.off
                guard r.le32(off) == fourCC("CTSI") else { continue }

                let width = Int(r.le32(off + 12))
                let height = Int(r.le32(off + 16))
                let scale100 = Int(r.le32(off + 20))
                let pixelFormat = r.data(off + 24, 4)
                let layout = r.le16(off + 36)

                let nameBytes = r.data(off + 40, 128)
                let nameSlice = nameBytes.firstIndex(of: 0).map { nameBytes[..<$0] } ?? nameBytes[nameBytes.startIndex...]
                let renditionName = String(decoding: nameSlice, as: UTF8.self)

                let tvlLen = Int(r.le32(off + 168))
                let renditionLength = Int(r.le32(off + 180))
                let bodyOff = off + 184 + tvlLen
                let bodyAvail = (off + b.len) - bodyOff
                guard tvlLen >= 0, bodyAvail >= 12 else { continue }
                let bodyLen = renditionLength > 0 ? min(renditionLength, bodyAvail) : bodyAvail

                let meta = CarRenditionMetadata(
                    width: width,
                    height: height,
                    layout: layout,
                    scaleFactor: scale100,
                    renditionName: renditionName,
                    assetNames: facetsForBlock[blockID] ?? []
                )

                guard shouldDecode(meta) else { continue }
                let body = r.data(bodyOff, bodyLen)
                let image = decodeImage(
                    body: body,
                    width: width,
                    height: height,
                    pixelFormat: pixelFormat,
                    scaleFactor: scale100
                )
                emit(meta, image)
            }
        }
    }

    // MARK: - Pixel decoding

    private static func decodeImage(body: Data, width: Int, height: Int, pixelFormat: Data, scaleFactor: Int) -> UIImage? {
        guard width > 0, height > 0, body.count >= 12 else { return nil }
        let scale = scaleFactor > 0 ? CGFloat(scaleFactor) / 100.0 : 1.0

        // RAWD (bytes "DWAR"): raw PNG / JPEG / HEIF payload (optionally LZFSE-compressed).
        if isAsciiTag(body, "DWAR") || isAsciiTag(body, "RAWD") {
            let flags = readLE32(body, 4)
            let dlen = Int(readLE32(body, 8))
            guard dlen > 0, body.count >= 12 + min(dlen, body.count - 12) else { return nil }
            var payload = body.subdata(in: 12..<(12 + min(dlen, body.count - 12)))
            if flags != 0, let dec = decompressLZFSE(payload, hint: width * height * 4) {
                payload = dec
            }
            return UIImage(data: payload)
        }

        // MLEC / CELM (bytes "MLEC" or "CELM"): compressed pixel data.
        let isMLEC = isAsciiTag(body, "MLEC") || isAsciiTag(body, "CELM")
        guard isMLEC, body.count >= 16 else { return nil }

        let version = readLE32(body, 4)
        let compression = readLE32(body, 8)
        let field3 = Int(readLE32(body, 12))

        // 1. Modern chunked LZFSE (KCBC frames after 16-byte MLEC header).
        if body.count >= 36, isAsciiTag(body.subdata(in: 16..<20), "KCBC") {
            let rowBytes = width * 4
            guard let rgba = decodeKCBCFrames(body, width: width, height: height, rowBytes: rowBytes) else { return nil }
            return makeRGBAImage(rgba: rgba, width: width, height: height, scale: scale)
        }

        // 2. Palette-indexed image (palette-img, compression type 8).
        if compression == 8 {
            let compressedLen = (version == 0 && field3 > 0 && 16 + field3 <= body.count) ? field3 : (body.count - 16)
            let compressed = body.subdata(in: 16..<(16 + compressedLen))
            guard let raw = decompressLZFSE(compressed, hint: width * height + 65_536), raw.count >= 10 else { return nil }
            let rIdx = raw.startIndex
            let paletteCount = Int(raw[rIdx + 8]) | (Int(raw[rIdx + 9]) << 8)
            let paletteStart = 10
            let indicesStart = 10 + paletteCount * 4
            let pixelCount = width * height
            guard paletteCount > 0, raw.count >= indicesStart + pixelCount else { return nil }

            var rgba = [UInt8](repeating: 0, count: pixelCount * 4)
            for i in 0..<pixelCount {
                let idx = Int(raw[rIdx + indicesStart + i])
                guard idx < paletteCount else { return nil }
                let p = rIdx + paletteStart + idx * 4
                let o = i * 4
                // Palette entries are stored BGRA.
                rgba[o] = raw[p + 2]
                rgba[o + 1] = raw[p + 1]
                rgba[o + 2] = raw[p]
                rgba[o + 3] = raw[p + 3]
            }
            return makeRGBAImage(rgba: rgba, width: width, height: height, scale: scale)
        }

        // 3. Uncompressed or single-stream LZFSE raw pixel buffer.
        var rawPixels: Data?
        if compression == 0 {
            rawPixels = body.subdata(in: 16..<body.count)
        } else if compression == 4 {
            rawPixels = decompressLZFSE(body.subdata(in: 16..<body.count), hint: width * height * 4)
        }
        guard let pixels = rawPixels else { return nil }
        return convertRawPixels(pixels, width: width, height: height, pixelFormat: pixelFormat, scale: scale)
    }

    private static func decodeKCBCFrames(_ body: Data, width: Int, height: Int, rowBytes: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: rowBytes * height)
        let writtenRows = out.withUnsafeMutableBytes { outRaw -> Int in
            guard let outBase = outRaw.baseAddress else { return 0 }
            var p = 16
            var rowCursor = 0
            while p + 20 <= body.count, rowCursor < height {
                let tagSlice = body.subdata(in: p..<(p + 4))
                guard isAsciiTag(tagSlice, "KCBC") else { break }
                let rowCount = Int(readLE32(body, p + 12))
                let compressedSize = Int(readLE32(body, p + 16))
                guard rowCount > 0, compressedSize > 0, p + 20 + compressedSize <= body.count else { break }
                let frameData = body.subdata(in: (p + 20)..<(p + 20 + compressedSize))
                guard let decoded = decompressLZFSE(frameData, hint: rowCount * ((rowBytes + 31) & ~31)) else { break }

                let stride = decoded.count / rowCount
                guard stride >= rowBytes else { break }
                let rowsToCopy = min(rowCount, height - rowCursor)
                for r in 0..<rowsToCopy {
                    let srcStart = r * stride
                    let dstStart = (rowCursor + r) * rowBytes
                    decoded.withUnsafeBytes { srcRaw in
                        if let srcBase = srcRaw.baseAddress {
                            memcpy(outBase.advanced(by: dstStart), srcBase.advanced(by: srcStart), rowBytes)
                        }
                    }
                }
                rowCursor += rowsToCopy
                p += 20 + compressedSize
            }
            return rowCursor
        }
        return writtenRows >= height ? out : nil
    }

    private static func convertRawPixels(_ pixels: Data, width: Int, height: Int, pixelFormat: Data, scale: CGFloat) -> UIImage? {
        let pixelCount = width * height
        var rgba = [UInt8](repeating: 0, count: pixelCount * 4)

        if isAsciiTag(pixelFormat, "BGRA") {
            // Bytes B,G,R,A in memory.
            guard pixels.count >= pixelCount * 4 else { return nil }
            let pBase = pixels.startIndex
            for i in 0..<pixelCount {
                let s = pBase + i * 4
                let o = i * 4
                rgba[o] = pixels[s + 2]
                rgba[o + 1] = pixels[s + 1]
                rgba[o + 2] = pixels[s]
                rgba[o + 3] = pixels[s + 3]
            }
        } else if isAsciiTag(pixelFormat, "RGBA") {
            guard pixels.count >= pixelCount * 4 else { return nil }
            rgba.withUnsafeMutableBytes { dst in
                guard let dstBase = dst.baseAddress else { return }
                pixels.copyBytes(to: dstBase.assumingMemoryBound(to: UInt8.self), count: pixelCount * 4)
            }
        } else if isAsciiTag(pixelFormat, "ARGB") {
            guard pixels.count >= pixelCount * 4 else { return nil }
            let pBase = pixels.startIndex
            for i in 0..<pixelCount {
                let s = pBase + i * 4
                let o = i * 4
                rgba[o] = pixels[s + 1]
                rgba[o + 1] = pixels[s + 2]
                rgba[o + 2] = pixels[s + 3]
                rgba[o + 3] = pixels[s]
            }
        } else if isAsciiTag(pixelFormat, "ABGR") {
            guard pixels.count >= pixelCount * 4 else { return nil }
            let pBase = pixels.startIndex
            for i in 0..<pixelCount {
                let s = pBase + i * 4
                let o = i * 4
                rgba[o] = pixels[s + 3]
                rgba[o + 1] = pixels[s + 2]
                rgba[o + 2] = pixels[s + 1]
                rgba[o + 3] = pixels[s]
            }
        } else {
            return nil
        }
        return makeRGBAImage(rgba: rgba, width: width, height: height, scale: scale)
    }

    private static func makeRGBAImage(rgba: [UInt8], width: Int, height: Int, scale: CGFloat) -> UIImage? {
        let data = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let cg = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: info,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            renderingIntent: .defaultIntent
        ) else { return nil }
        return UIImage(cgImage: cg, scale: scale, orientation: .up)
    }

    private static func decompressLZFSE(_ input: Data, hint: Int) -> Data? {
        guard !input.isEmpty else { return nil }
        let scratchSize = max(compression_decode_scratch_buffer_size(COMPRESSION_LZFSE), 64 * 1024)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: scratchSize, alignment: 16)
        defer { scratch.deallocate() }

        var dstCapacity = max(hint, 65_536)
        while dstCapacity <= 512 * 1024 * 1024 {
            let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
            let written = input.withUnsafeBytes { srcRaw -> Int in
                guard let srcBase = srcRaw.baseAddress else { return 0 }
                return compression_decode_buffer(
                    dst,
                    dstCapacity,
                    srcBase.assumingMemoryBound(to: UInt8.self),
                    input.count,
                    scratch,
                    COMPRESSION_LZFSE
                )
            }
            if written > 0 {
                let result = Data(bytes: dst, count: written)
                dst.deallocate()
                return result
            }
            dst.deallocate()
            dstCapacity *= 2
        }
        return nil
    }

    private static func readLE32(_ data: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }
}
