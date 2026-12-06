import CInflate
import Foundation

/// Raw DEFLATE decompression (RFC 1951) via puff, zlib's reference
/// implementation. Used for ZIP entries and CgBI PNG data, where the
/// expected output size is known up front.
enum Inflate {
    enum InflateError: Error {
        case invalidData
        case outputTooLarge
    }

    /// Inflates `data`, which must produce at most `maxOutput` bytes.
    /// Throws when the stream is invalid or longer than the cap.
    static func inflate(_ data: Data, maxOutput: Int) throws -> Data {
        guard !data.isEmpty else { throw InflateError.invalidData }
        // Start with a guess (4x the input, at least 1KB) and grow up to the cap.
        var capacity = max(1024, min(maxOutput, data.count * 4))
        while true {
            var output = Data(count: capacity)
            var destLen = UInt(capacity)
            var sourceLen = UInt(data.count)
            let result: Int32 = output.withUnsafeMutableBytes { destPtr in
                data.withUnsafeBytes { sourcePtr in
                    puff(
                        destPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        &destLen,
                        sourcePtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        &sourceLen
                    )
                }
            }
            switch result {
            case 0:
                output.count = Int(destLen)
                return output
            case 2:
                // Output buffer was too small.
                if capacity >= maxOutput {
                    throw InflateError.outputTooLarge
                }
                capacity = min(maxOutput, capacity * 2)
            default:
                throw InflateError.invalidData
            }
        }
    }
}

/// CRC-32 (IEEE) as used by ZIP and PNG.
enum CRC32 {
    private static let table: [UInt32] = (0...255).map { value -> UInt32 in
        var crc = UInt32(value)
        for _ in 0..<8 {
            crc = crc & 1 != 0 ? 0xEDB88320 ^ (crc >> 1) : crc >> 1
        }
        return crc
    }

    static func compute(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }
}

/// Encodes data as a zlib stream (RFC 1950) made of stored (uncompressed)
/// DEFLATE blocks. Used when re-encoding PNG image data after the CgBI
/// conversion: the output is larger than a compressed stream but always
/// valid, and icon-sized inputs make the difference irrelevant.
enum ZlibStoredEncoder {
    static func encode(_ data: Data) -> Data {
        var out = Data()
        out.append(contentsOf: [0x78, 0x01]) // zlib header: deflate, fastest/no preset dict
        var offset = 0
        let bytes = [UInt8](data)
        repeat {
            let chunk = min(65535, bytes.count - offset)
            let isFinal: UInt8 = offset + chunk == bytes.count ? 1 : 0
            out.append(isFinal)
            out.append(UInt8(chunk & 0xFF))
            out.append(UInt8((chunk >> 8) & 0xFF))
            let complement = ~UInt16(chunk)
            out.append(UInt8(complement & 0xFF))
            out.append(UInt8((complement >> 8) & 0xFF))
            out.append(contentsOf: bytes[offset..<(offset + chunk)])
            offset += chunk
        } while offset < bytes.count
        var adler = Adler32.compute(data)
        for _ in 0..<4 {
            out.append(UInt8((adler >> 24) & 0xFF))
            adler <<= 8
        }
        return out
    }
}

enum Adler32 {
    static func compute(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }
}

/// Random access to archive bytes: in-memory data, or a file read through
/// a handle so a multi-GB IPA never has to be loaded whole.
protocol ZipByteSource: Sendable {
    var count: Int { get }
    func bytes(in range: Range<Int>) throws -> Data
}

struct DataZipSource: ZipByteSource {
    let data: Data
    var count: Int { data.count }
    func bytes(in range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= data.count else {
            throw ZipArchive.ZipError.corrupt
        }
        return data.subdata(in: range)
    }

    /// The archive bytes themselves (the aapt2 runner needs the APK as a file).
    var originalData: Data { data }
}

final class FileZipSource: ZipByteSource, @unchecked Sendable {
    private let handle: FileHandle
    let count: Int

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        count = (attributes[.size] as? Int) ?? 0
    }

    func bytes(in range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= count else {
            throw ZipArchive.ZipError.corrupt
        }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        var result = Data()
        var remaining = range.count
        while remaining > 0 {
            let chunk = try handle.read(upToCount: min(remaining, 1 << 20)) ?? Data()
            if chunk.isEmpty { throw ZipArchive.ZipError.corrupt }
            result.append(chunk)
            remaining -= chunk.count
        }
        return result
    }

    func close() {
        try? handle.close()
    }
}

/// A minimal read-only ZIP archive reader. Only the central directory is
/// parsed and only the entries asked for are read out; nothing is ever
/// extracted to disk (docs/design/api/api.md). Per-entry output size caps
/// guard against zip bombs.
struct ZipArchive {
    struct Entry: Sendable {
        let name: String
        let method: Int
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    enum ZipError: Error {
        case notAZip
        case corrupt
        case unsupportedMethod(Int)
        case encrypted
        case entryTooLarge(name: String, size: Int)
    }

    /// Upper bound for the central directory read (128 MiB). The directory
    /// is parsed from memory, so an archive claiming a larger one is
    /// rejected instead of being read.
    static let maxDirectorySize = 128 * 1024 * 1024

    private let source: any ZipByteSource
    let entries: [Entry]

    init(data: Data) throws {
        let source = DataZipSource(data: data)
        self.source = source
        self.entries = try Self.parseCentralDirectory(source: source)
    }

    init(fileURL: URL) throws {
        let source = try FileZipSource(url: fileURL)
        self.source = source
        self.entries = try Self.parseCentralDirectory(source: source)
    }

    /// The archive bytes, when the source is in-memory data (used to hand
    /// an APK to aapt2, which needs a file; the caller writes it out).
    var originalData: Data? {
        (source as? DataZipSource)?.originalData
    }

    func entryNames() -> [String] {
        entries.map(\.name)
    }

    func firstEntry(matching predicate: (String) -> Bool) -> Entry? {
        entries.first { predicate($0.name) }
    }

    /// Reads and decompresses one entry. Throws `entryTooLarge` when the
    /// entry's uncompressed size exceeds `maxSize`.
    func read(_ entry: Entry, maxSize: Int) throws -> Data {
        guard entry.uncompressedSize <= maxSize else {
            throw ZipError.entryTooLarge(name: entry.name, size: entry.uncompressedSize)
        }
        // The compressed form of a capped entry cannot legitimately be
        // much larger than the cap itself (stored entries are ~equal).
        guard entry.compressedSize <= maxSize * 2 + 1024 * 1024 else {
            throw ZipError.corrupt
        }
        // The offset comes from the archive and can be as large as
        // Int.max (ZIP64): check it against the source size before any
        // arithmetic, so a malformed entry throws instead of trapping
        // on overflow.
        guard entry.localHeaderOffset <= source.count - 30 else {
            throw ZipError.corrupt
        }
        let header = try source.bytes(in: entry.localHeaderOffset..<(entry.localHeaderOffset + 30))
        let headerBytes = [UInt8](header)
        guard headerBytes.count == 30, Self.u32(headerBytes, 0) == 0x0403_4B50 else {
            throw ZipError.corrupt
        }
        let flags = Self.u16(headerBytes, 6)
        if flags & 0x1 != 0 { throw ZipError.encrypted }
        let nameLength = Self.u16(headerBytes, 26)
        let extraLength = Self.u16(headerBytes, 28)
        let dataStart = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard entry.compressedSize <= source.count - dataStart else {
            throw ZipError.corrupt
        }
        let compressed = try source.bytes(in: dataStart..<(dataStart + entry.compressedSize))
        switch entry.method {
        case 0:
            return compressed
        case 8:
            let inflated = try Inflate.inflate(compressed, maxOutput: max(entry.uncompressedSize, 1))
            guard inflated.count == entry.uncompressedSize else { throw ZipError.corrupt }
            return inflated
        default:
            throw ZipError.unsupportedMethod(entry.method)
        }
    }

    // MARK: - Central directory parsing

    private static func parseCentralDirectory(source: any ZipByteSource) throws -> [Entry] {
        let total = source.count
        guard total >= 22 else { throw ZipError.notAZip }
        // End of central directory record: in the last 64KB + 22 bytes.
        let tailStart = max(0, total - 22 - 65536)
        let tail = [UInt8](try source.bytes(in: tailStart..<total))
        var eocd: Int?
        var i = tail.count - 22
        while i >= 0 {
            if u32(tail, i) == 0x0605_4B50 {
                eocd = i
                break
            }
            i -= 1
        }
        guard let eocdRelative = eocd else { throw ZipError.notAZip }
        var totalEntries = u16(tail, eocdRelative + 10)
        var directoryOffset = u32(tail, eocdRelative + 16)
        var directorySize = u32(tail, eocdRelative + 12)
        if totalEntries == 0xFFFF || directoryOffset == 0xFFFF_FFFF {
            // ZIP64: the locator sits just before the EOCD. All values
            // are handled as UInt64 until they are known to fit: a bare
            // Int(u64) conversion traps on values above Int.max, and a
            // malformed archive must never crash the process.
            let locatorRelative = eocdRelative - 20
            guard locatorRelative >= 0, u32(tail, locatorRelative) == 0x0706_4B50 else {
                throw ZipError.corrupt
            }
            let zip64OffsetRaw = u64(tail, locatorRelative + 8)
            guard zip64OffsetRaw <= UInt64(max(0, total - 56)) else { throw ZipError.corrupt }
            let zip64Offset = Int(zip64OffsetRaw)
            let zip64 = [UInt8](try source.bytes(in: zip64Offset..<(zip64Offset + 56)))
            guard zip64.count == 56, u32(zip64, 0) == 0x0606_4B50 else { throw ZipError.corrupt }
            let directorySize64 = u64(zip64, 40)
            let totalEntries64 = u64(zip64, 32)
            let directoryOffset64 = u64(zip64, 48)
            guard directoryOffset64 <= UInt64(total),
                  directorySize64 <= UInt64(total) - directoryOffset64,
                  totalEntries64 <= UInt64(Int.max)
            else { throw ZipError.corrupt }
            directorySize = Int(directorySize64)
            totalEntries = Int(totalEntries64)
            directoryOffset = Int(directoryOffset64)
        }
        // The central directory is read into memory whole, so its size is
        // capped (a real app archive's directory is orders of magnitude
        // smaller), and it must fit inside the archive — checked without
        // ever adding the two attacker-controlled numbers together.
        guard directorySize <= maxDirectorySize,
              directoryOffset <= total - directorySize,
              totalEntries <= directorySize / 46 + 1
        else { throw ZipError.corrupt }
        let directory = [UInt8](try source.bytes(in: directoryOffset..<(directoryOffset + directorySize)))
        var entries: [Entry] = []
        var offset = 0
        for _ in 0..<totalEntries {
            guard offset + 46 <= directory.count, u32(directory, offset) == 0x0201_4B50 else {
                throw ZipError.corrupt
            }
            let method = u16(directory, offset + 10)
            var compressedSize = u32(directory, offset + 20)
            var uncompressedSize = u32(directory, offset + 24)
            let nameLength = u16(directory, offset + 28)
            let extraLength = u16(directory, offset + 30)
            let commentLength = u16(directory, offset + 32)
            var localOffset = u32(directory, offset + 42)
            let nameStart = offset + 46
            guard nameStart + nameLength <= directory.count else { throw ZipError.corrupt }
            let name = String(decoding: directory[nameStart..<(nameStart + nameLength)], as: UTF8.self)
            // ZIP64 extra field (0x0001): values appear in a fixed order for
            // the fields that are saturated in the fixed part. Every read
            // stays inside the field's own bounds: the field size is
            // attacker-controlled, so a field too short for the values it
            // must carry — or a value that does not fit an Int — makes the
            // archive corrupt, never a trap.
            var extraPos = nameStart + nameLength
            let extraEnd = extraPos + extraLength
            guard extraEnd <= directory.count else { throw ZipError.corrupt }
            var needUncompressed = uncompressedSize == 0xFFFF_FFFF
            var needCompressed = compressedSize == 0xFFFF_FFFF
            var needOffset = localOffset == 0xFFFF_FFFF
            while extraPos + 4 <= extraEnd {
                let fieldID = u16(directory, extraPos)
                let fieldSize = u16(directory, extraPos + 2)
                let fieldEnd = min(extraPos + 4 + fieldSize, extraEnd)
                var p = extraPos + 4
                if fieldID == 0x0001 {
                    func readZIP64Value() throws -> Int {
                        guard p + 8 <= fieldEnd else { throw ZipError.corrupt }
                        let raw = u64(directory, p)
                        guard raw <= UInt64(Int.max) else { throw ZipError.corrupt }
                        p += 8
                        return Int(raw)
                    }
                    if needUncompressed { uncompressedSize = try readZIP64Value(); needUncompressed = false }
                    if needCompressed { compressedSize = try readZIP64Value(); needCompressed = false }
                    if needOffset { localOffset = try readZIP64Value(); needOffset = false }
                }
                extraPos += 4 + fieldSize
            }
            // A saturated fixed field without a ZIP64 value is malformed.
            guard !needUncompressed, !needCompressed, !needOffset else { throw ZipError.corrupt }
            entries.append(Entry(
                name: name,
                method: method,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localOffset
            ))
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return entries
    }

    // MARK: - Little-endian readers

    static func u16(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
    }

    static func u32(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
    }

    static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[offset + i]) << (8 * i)
        }
        return value
    }
}
