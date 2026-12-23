import Compression
import Foundation

enum ZipReaderError: LocalizedError {
    case notAZip
    case multiDiskUnsupported
    case corruptArchive(String)
    case encryptedEntry(String)
    case unsupportedCompression(UInt16)
    case decompressionFailed(String)
    case unexpectedEndOfFile
    case entryTooLarge(String)
    case sizeMismatch(String)

    var errorDescription: String? {
        switch self {
        case .notAZip:
            return "The selected file is not a valid ZIP/IPA archive."
        case .multiDiskUnsupported:
            return "Multi-disk ZIP archives are not supported."
        case .corruptArchive(let detail):
            return "Corrupt archive: \(detail)"
        case .encryptedEntry(let path):
            return "Archive entry is encrypted: \(path)"
        case .unsupportedCompression(let method):
            return "Unsupported ZIP compression method: \(method)"
        case .decompressionFailed(let path):
            return "Failed to decompress \(path)"
        case .unexpectedEndOfFile:
            return "Unexpected end of archive data."
        case .entryTooLarge(let path):
            return "Archive entry is too large to load in memory: \(path)"
        case .sizeMismatch(let path):
            return "Extracted size mismatch for \(path)"
        }
    }
}

struct ZipEntry {
    let path: String
    let uncompressedSize: UInt64
    let compressedSize: UInt64
    let method: UInt16
    let flags: UInt16
    let localHeaderOffset: UInt64

    var isDirectory: Bool {
        path.hasSuffix("/")
    }
}

final class ZipReader {
    private let handle: FileHandle
    private let fileSize: UInt64
    let entries: [ZipEntry]

    init(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        self.handle = handle
        do {
            let size = try handle.seekToEnd()
            self.fileSize = size
            try handle.seek(toOffset: 0)

            // 1. Find End of Central Directory (EOCD)
            let tailLength = Int(min(size, 22 + 65_536))
            try handle.seek(toOffset: size - UInt64(tailLength))
            let tailData = try handle.read(upToCount: tailLength) ?? Data()
            let tail = Array(tailData)
            guard tail.count >= 22 else { throw ZipReaderError.notAZip }

            var eocdIndex: Int? = nil
            var i = tail.count - 22
            while i >= 0 {
                if u32(tail, i) == 0x06054B50 {
                    let commentLen = Int(u16(tail, i + 20))
                    if i + 22 + commentLen <= tail.count {
                        eocdIndex = i
                        break
                    }
                }
                i -= 1
            }
            guard let eocd = eocdIndex else { throw ZipReaderError.notAZip }

            let diskNumber = u16(tail, eocd + 4)
            let cdStartDisk = u16(tail, eocd + 6)
            guard diskNumber == 0, cdStartDisk == 0 else { throw ZipReaderError.multiDiskUnsupported }

            var entryCount = UInt64(u16(tail, eocd + 10))
            var cdSize = UInt64(u32(tail, eocd + 12))
            var cdOffset = UInt64(u32(tail, eocd + 16))

            // 2. ZIP64 EOCD when 32-bit fields are saturated
            if entryCount == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF {
                let eocdFileOffset = size - UInt64(tail.count) + UInt64(eocd)
                guard eocdFileOffset >= 20 else { throw ZipReaderError.corruptArchive("Missing ZIP64 locator") }
                let locator = try Self.readBytes(handle: handle, offset: eocdFileOffset - 20, count: 20)
                guard u32(locator, 0) == 0x07064B50 else {
                    throw ZipReaderError.corruptArchive("Invalid ZIP64 EOCD locator")
                }
                let zip64Offset = u64(locator, 8)
                let z64 = try Self.readBytes(handle: handle, offset: zip64Offset, count: 56)
                guard u32(z64, 0) == 0x06064B50 else {
                    throw ZipReaderError.corruptArchive("Invalid ZIP64 EOCD record")
                }
                entryCount = u64(z64, 32)
                cdSize = u64(z64, 40)
                cdOffset = u64(z64, 48)
            }

            guard cdOffset + cdSize <= size, cdSize < 1_000_000_000 else {
                throw ZipReaderError.corruptArchive("Central directory out of bounds")
            }
            let cdData = try Self.readBytes(handle: handle, offset: cdOffset, count: Int(cdSize))
            let bytes = Array(cdData)

            var parsed: [ZipEntry] = []
            parsed.reserveCapacity(min(Int(entryCount), 200_000))
            var cursor = 0

            while cursor + 46 <= bytes.count {
                if u32(bytes, cursor) != 0x02014B50 {
                    break
                }
                let flags = u16(bytes, cursor + 8)
                let method = u16(bytes, cursor + 10)
                var compressedSize = UInt64(u32(bytes, cursor + 20))
                var uncompressedSize = UInt64(u32(bytes, cursor + 24))
                let nameLen = Int(u16(bytes, cursor + 28))
                let extraLen = Int(u16(bytes, cursor + 30))
                let commentLen = Int(u16(bytes, cursor + 32))
                var localOffset = UInt64(u32(bytes, cursor + 42))

                let entryEnd = cursor + 46 + nameLen + extraLen + commentLen
                guard entryEnd <= bytes.count else {
                    throw ZipReaderError.corruptArchive("Truncated central directory entry")
                }

                let nameBytes = Array(bytes[(cursor + 46)..<(cursor + 46 + nameLen)])
                let path = String(decoding: nameBytes, as: UTF8.self)

                // ZIP64 extended information extra field (0x0001)
                let extraStart = cursor + 46 + nameLen
                let extraEnd = extraStart + extraLen
                var ex = extraStart
                while ex + 4 <= extraEnd {
                    let headerID = u16(bytes, ex)
                    let fieldSize = Int(u16(bytes, ex + 2))
                    let fieldStart = ex + 4
                    let fieldEnd = fieldStart + fieldSize
                    if fieldEnd > extraEnd { break }
                    if headerID == 0x0001 {
                        var p = fieldStart
                        if uncompressedSize == 0xFFFFFFFF && p + 8 <= fieldEnd {
                            uncompressedSize = u64(bytes, p)
                            p += 8
                        }
                        if compressedSize == 0xFFFFFFFF && p + 8 <= fieldEnd {
                            compressedSize = u64(bytes, p)
                            p += 8
                        }
                        if localOffset == 0xFFFFFFFF && p + 8 <= fieldEnd {
                            localOffset = u64(bytes, p)
                        }
                    }
                    ex = fieldEnd
                }

                parsed.append(
                    ZipEntry(
                        path: path,
                        uncompressedSize: uncompressedSize,
                        compressedSize: compressedSize,
                        method: method,
                        flags: flags,
                        localHeaderOffset: localOffset
                    )
                )
                cursor = entryEnd
            }

            self.entries = parsed
        } catch {
            try? handle.close()
            throw error
        }
    }

    deinit {
        try? handle.close()
    }

    func data(for entry: ZipEntry, maxBytes: UInt64 = 64 * 1024 * 1024) throws -> Data {
        guard entry.uncompressedSize <= maxBytes else {
            throw ZipReaderError.entryTooLarge(entry.path)
        }
        var result = Data()
        result.reserveCapacity(Int(entry.uncompressedSize))
        try stream(entry: entry) { chunk in
            result.append(chunk)
        }
        return result
    }

    func writeEntry(_ entry: ZipEntry, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        fm.createFile(atPath: destination.path, contents: nil)
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        try stream(entry: entry) { chunk in
            try out.write(contentsOf: chunk)
        }
    }

    private func stream(entry: ZipEntry, sink: (Data) throws -> Void) throws {
        if entry.flags & 0x1 != 0 {
            throw ZipReaderError.encryptedEntry(entry.path)
        }
        let local = try Self.readBytes(handle: handle, offset: entry.localHeaderOffset, count: 30)
        guard u32(local, 0) == 0x04034B50 else {
            throw ZipReaderError.corruptArchive("Bad local file header for \(entry.path)")
        }
        let localNameLen = UInt64(u16(local, 26))
        let localExtraLen = UInt64(u16(local, 28))
        let dataOffset = entry.localHeaderOffset + 30 + localNameLen + localExtraLen
        guard dataOffset + entry.compressedSize <= fileSize else {
            throw ZipReaderError.corruptArchive("Entry data out of bounds: \(entry.path)")
        }
        try handle.seek(toOffset: dataOffset)

        if entry.method == 0 {
            var remaining = entry.compressedSize
            var total: UInt64 = 0
            while remaining > 0 {
                let toRead = Int(min(remaining, 256 * 1024))
                let chunk = try handle.read(upToCount: toRead) ?? Data()
                if chunk.isEmpty { throw ZipReaderError.unexpectedEndOfFile }
                try sink(chunk)
                total += UInt64(chunk.count)
                remaining -= UInt64(chunk.count)
            }
            if total != entry.uncompressedSize { throw ZipReaderError.sizeMismatch(entry.path) }
            return
        }

        guard entry.method == 8 else {
            throw ZipReaderError.unsupportedCompression(entry.method)
        }

        let dstCapacity = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }

        let srcCapacity = 64 * 1024
        let srcBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: srcCapacity)
        defer { srcBuffer.deallocate() }

        var stream = compression_stream(
            dst_ptr: dstBuffer,
            dst_size: dstCapacity,
            src_ptr: UnsafePointer(srcBuffer),
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipReaderError.decompressionFailed(entry.path)
        }
        defer { compression_stream_destroy(&stream) }

        var remainingInput = entry.compressedSize
        var totalWritten: UInt64 = 0
        var flags: Int32 = 0
        var stalledIterations = 0

        stream.src_ptr = UnsafePointer(srcBuffer)
        stream.src_size = 0
        stream.dst_ptr = dstBuffer
        stream.dst_size = dstCapacity

        while true {
            if stream.src_size == 0 && remainingInput > 0 {
                let toRead = Int(min(remainingInput, UInt64(srcCapacity)))
                let chunk = try handle.read(upToCount: toRead) ?? Data()
                if chunk.isEmpty { throw ZipReaderError.unexpectedEndOfFile }
                chunk.copyBytes(to: srcBuffer, count: chunk.count)
                stream.src_ptr = UnsafePointer(srcBuffer)
                stream.src_size = chunk.count
                remainingInput -= UInt64(chunk.count)
                if remainingInput == 0 {
                    flags |= Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                }
            }

            let srcBefore = stream.src_size
            stream.dst_ptr = dstBuffer
            stream.dst_size = dstCapacity
            let status = compression_stream_process(&stream, flags)
            let produced = dstCapacity - stream.dst_size
            if produced > 0 {
                try sink(Data(bytes: dstBuffer, count: produced))
                totalWritten += UInt64(produced)
            }

            if status == COMPRESSION_STATUS_END {
                break
            } else if status == COMPRESSION_STATUS_ERROR {
                throw ZipReaderError.decompressionFailed(entry.path)
            } else {
                if produced == 0 && stream.src_size == srcBefore {
                    stalledIterations += 1
                    if stalledIterations > 4 {
                        throw ZipReaderError.decompressionFailed(entry.path)
                    }
                } else {
                    stalledIterations = 0
                }
            }
        }

        if totalWritten != entry.uncompressedSize {
            throw ZipReaderError.sizeMismatch(entry.path)
        }
    }

    private static func readBytes(handle: FileHandle, offset: UInt64, count: Int) throws -> [UInt8] {
        try handle.seek(toOffset: offset)
        var result = Data()
        result.reserveCapacity(count)
        var remaining = count
        while remaining > 0 {
            let chunk = try handle.read(upToCount: min(remaining, 4 * 1024 * 1024)) ?? Data()
            if chunk.isEmpty { throw ZipReaderError.unexpectedEndOfFile }
            result.append(chunk)
            remaining -= chunk.count
        }
        return Array(result)
    }
}

private func u16(_ b: [UInt8], _ i: Int) -> UInt16 {
    UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
}

private func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
    UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
}

private func u64(_ b: [UInt8], _ i: Int) -> UInt64 {
    UInt64(u32(b, i)) | (UInt64(u32(b, i + 4)) << 32)
}
