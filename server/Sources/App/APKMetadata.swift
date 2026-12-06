import Foundation

/// Metadata extracted from an APK (docs/spec.md §6.1, docs/design/api/api.md).
struct APKMetadata: Sendable {
    let packageName: String
    let versionCode: Int
    let versionName: String?
    let label: String?
    /// ABI for split APKs (`native-code` from aapt2); nil for universal.
    let abi: String?
    /// All ABIs reported by aapt2 `native-code`. Empty when aapt2 was not
    /// used or the APK contains no native code.
    let nativeCode: [String]
    let iconPNG: Data?
}

/// APK metadata extraction.
///
/// Primary path: `aapt2 dump badging` (bundled in the container image;
/// availability and license were verified in the step 4 pre-check — the
/// Maven-published aapt2 binary is Apache-2.0 and runs on x86_64 Linux).
/// Fallback: a minimal binary-XML / resources.arsc parser that reads
/// package, versionCode and versionName (and string labels) without any
/// external tool, used when aapt2 is missing or fails.
enum APKMetadataExtractor {
    enum ExtractError: Error {
        case manifestNotFound
        case manifestInvalid
        case missingPackage
        case missingVersionCode
    }

    static let manifestCap = 10 * 1024 * 1024
    static let resourcesCap = 64 * 1024 * 1024
    static let iconCap = 30 * 1024 * 1024

    static func extract(from zipData: Data, aapt2Path: String?, tempDirectory: URL, logger: (@Sendable (String) -> Void)? = nil) async throws -> APKMetadata {
        let zip = try ZipArchive(data: zipData)
        return try await extract(from: zip, apkFileURL: nil, aapt2Path: aapt2Path, tempDirectory: tempDirectory, logger: logger)
    }

    /// - Parameter apkFileURL: the APK as a file on disk, when it already
    ///   exists as one (the upload path). aapt2 runs against it directly.
    ///
    /// aapt2 is tried first; the built-in parser is the fallback for when
    /// aapt2 is unavailable, fails, or returns incomplete badging. Parser
    /// and archive failures are reported as `ExtractError` so callers can
    /// answer 400 for a broken APK.
    static func extract(from zip: ZipArchive, apkFileURL: URL?, aapt2Path: String?, tempDirectory: URL, logger: (@Sendable (String) -> Void)? = nil) async throws -> APKMetadata {
        guard zip.firstEntry(matching: { $0 == "AndroidManifest.xml" }) != nil else {
            throw ExtractError.manifestNotFound
        }

        var badging: Badging?
        if let aapt2Path {
            if let apkFileURL {
                badging = try? await AAPT2.dumpBadging(fileURL: apkFileURL, aapt2Path: aapt2Path)
            } else if let data = zip.originalData {
                badging = try? await AAPT2.dumpBadging(apkData: data, aapt2Path: aapt2Path, tempDirectory: tempDirectory)
            }
            if badging == nil {
                logger?("aapt2 dump badging failed; using the built-in parser")
            }
        }
        if let badging, let packageName = badging.packageName, let versionCode = badging.versionCode {
            return APKMetadata(
                packageName: packageName,
                versionCode: versionCode,
                versionName: badging.versionName,
                label: badging.label,
                // A single native-code entry is a split APK for that ABI;
                // several mean the APK itself is universal (fat), which
                // is recorded as no specific ABI.
                abi: badging.nativeCode.count == 1 ? badging.nativeCode[0] : nil,
                nativeCode: badging.nativeCode,
                iconPNG: extractIcon(zip: zip, iconPath: badging.iconPath)
            )
        }

        // Fallback: the built-in binary-XML parser.
        let manifestEntry = zip.firstEntry(matching: { $0 == "AndroidManifest.xml" })!
        let manifestData: Data
        do {
            manifestData = try zip.read(manifestEntry, maxSize: manifestCap)
        } catch {
            throw ExtractError.manifestInvalid
        }
        let resourcesData = zip.firstEntry(matching: { $0 == "resources.arsc" })
            .flatMap { try? zip.read($0, maxSize: resourcesCap) }
        let parsed: ParsedManifest
        do {
            parsed = try BinaryManifestParser.parse(manifestData, resources: resourcesData)
        } catch {
            throw ExtractError.manifestInvalid
        }
        guard let packageName = parsed.packageName else {
            throw ExtractError.missingPackage
        }
        guard let versionCode = parsed.versionCode else {
            throw ExtractError.missingVersionCode
        }
        return APKMetadata(
            packageName: packageName,
            versionCode: versionCode,
            versionName: parsed.versionName,
            label: parsed.label,
            abi: nil,
            nativeCode: [],
            iconPNG: extractIcon(zip: zip, iconPath: parsed.iconPath)
        )
    }

    private static func extractIcon(zip: ZipArchive, iconPath: String?) -> Data? {
        guard let iconPath else { return nil }
        var candidate = iconPath
        if !candidate.hasSuffix(".png") {
            // Adaptive/vector icon XML: find a rasterized PNG by file
            // name. The comparison is by basename (without extension),
            // because the PNG may live in a different density directory
            // than the XML that references it.
            let stem = ((iconPath as NSString).lastPathComponent as NSString).deletingPathExtension
            let matches = zip.entries.filter { entry in
                entry.name.hasSuffix(".png")
                    && ((entry.name as NSString).lastPathComponent as NSString).deletingPathExtension == stem
            }
            guard let match = matches.max(by: { $0.uncompressedSize < $1.uncompressedSize }) else {
                return nil
            }
            candidate = match.name
        }
        guard let entry = zip.firstEntry(matching: { $0 == candidate }),
              let data = try? zip.read(entry, maxSize: iconCap)
        else { return nil }
        return data
    }
}

// MARK: - aapt2

struct Badging: Sendable {
    var packageName: String?
    var versionCode: Int?
    var versionName: String?
    var label: String?
    var iconPath: String?
    var nativeCode: [String] = []
}

enum AAPT2 {
    /// Finds an aapt2 executable: the configured path first, then the
    /// container location, then PATH.
    static func findExecutable(configuredPath: String?) -> String? {
        let fm = FileManager.default
        if let configuredPath, fm.isExecutableFile(atPath: configuredPath) {
            return configuredPath
        }
        if fm.isExecutableFile(atPath: "/usr/local/bin/aapt2") {
            return "/usr/local/bin/aapt2"
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/aapt2"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Collects pipe output from the readability handler's thread.
    private final class PipeCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        func append(_ chunk: Data) {
            lock.lock()
            buffer.append(chunk)
            lock.unlock()
        }
        var data: Data {
            lock.lock()
            defer { lock.unlock() }
            return buffer
        }
    }

    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// Runs `aapt2 dump badging` on APK bytes (written to a temp file).
    static func dumpBadging(apkData: Data, aapt2Path: String, tempDirectory: URL, timeout: TimeInterval = 30) async throws -> Badging {
        let apkURL = tempDirectory.appendingPathComponent("aapt2-\(UUID().uuidString).apk")
        try apkData.write(to: apkURL)
        defer { try? FileManager.default.removeItem(at: apkURL) }
        return try await dumpBadging(fileURL: apkURL, aapt2Path: aapt2Path, timeout: timeout)
    }

    /// Runs `aapt2 dump badging` on an APK file with a timeout, and parses
    /// the output.
    ///
    /// Stdout is drained as it arrives (reading only after exit deadlocks
    /// once the output exceeds the pipe buffer), and the wait happens on a
    /// dispatch queue so no Swift Concurrency thread is blocked polling.
    static func dumpBadging(fileURL: URL, aapt2Path: String, timeout: TimeInterval = 30) async throws -> Badging {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: aapt2Path)
        process.arguments = ["dump", "badging", fileURL.path]
        let stdout = Pipe()
        process.standardOutput = stdout
        // Stderr is not used. Sending it to an undrained pipe could fill
        // the pipe buffer with warnings and block aapt2 until timeout.
        process.standardError = FileHandle.nullDevice
        let collected = PipeCollector()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                collected.append(chunk)
            }
        }
        try process.run()
        let timedOut = TimeoutFlag()
        let killer = DispatchWorkItem {
            if process.isRunning {
                timedOut.set()
                process.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                process.waitUntilExit()
                continuation.resume()
            }
        }
        killer.cancel()
        stdout.fileHandleForReading.readabilityHandler = nil
        collected.append(stdout.fileHandleForReading.readDataToEndOfFile())
        if timedOut.isSet {
            throw ExtractTimeoutError()
        }
        guard process.terminationStatus == 0 else {
            throw BadgingFailedError(status: process.terminationStatus)
        }
        return parse(String(decoding: collected.data, as: UTF8.self))
    }

    struct ExtractTimeoutError: Error {}
    struct BadgingFailedError: Error { let status: Int32 }

    /// Parses `aapt2 dump badging` output (line-oriented `key:'value'` text).
    static func parse(_ output: String) -> Badging {
        var badging = Badging()
        var bestPNGDensity = -1
        var bestXMLDensity = -1
        var pngIcon: String?
        var xmlIcon: String?
        for line in output.split(separator: "\n") {
            let line = String(line)
            if line.hasPrefix("package:") {
                badging.packageName = quotedValue(in: line, key: "name=")
                badging.versionCode = quotedValue(in: line, key: "versionCode=").flatMap(Int.init)
                badging.versionName = quotedValue(in: line, key: "versionName=")
            } else if line.hasPrefix("application-label:") {
                badging.label = quotedValue(in: line, key: "application-label:")
            } else if line.hasPrefix("application-icon-") {
                // application-icon-160:'res/...' — keep the densest icon,
                // preferring a raster (PNG) icon over adaptive-icon XML:
                // the XML cannot be displayed as-is, the PNG can.
                let densityPart = line.dropFirst("application-icon-".count).prefix { $0 != ":" }
                let density = Int(densityPart) ?? 0
                if let path = quotedValue(in: line, key: ":") {
                    if path.hasSuffix(".png") {
                        if density >= bestPNGDensity { bestPNGDensity = density; pngIcon = path }
                    } else if density >= bestXMLDensity {
                        bestXMLDensity = density; xmlIcon = path
                    }
                    badging.iconPath = pngIcon ?? xmlIcon
                }
            } else if line.hasPrefix("application:") {
                if badging.label == nil {
                    badging.label = quotedValue(in: line, key: "label=")
                }
                if badging.iconPath == nil {
                    badging.iconPath = quotedValue(in: line, key: "icon=")
                }
            } else if line.hasPrefix("native-code:") {
                badging.nativeCode = line.dropFirst("native-code:".count)
                    .split(separator: "'")
                    .enumerated()
                    .filter { $0.offset % 2 == 1 }
                    .map { String($0.element) }
            }
        }
        return badging
    }

    /// Extracts the single-quoted value that follows `key` on a badging line.
    private static func quotedValue(in line: String, key: String) -> String? {
        guard let keyRange = line.range(of: key) else { return nil }
        let rest = line[keyRange.upperBound...]
        guard rest.first == "'" else { return nil }
        let value = rest.dropFirst().prefix { $0 != "'" }
        return String(value)
    }
}

// MARK: - Binary XML / resources.arsc fallback parser

struct ParsedManifest: Sendable {
    var packageName: String?
    var versionCode: Int?
    var versionName: String?
    var label: String?
    var iconPath: String?
    var iconResourceID: Int?
}

/// Minimal parser for the binary AndroidManifest.xml format. Reads the
/// string pool and the start-element chunks; attribute values are taken
/// from typed values (strings, integers, references). String references
/// into resources.arsc are resolved by `BinaryResources` when possible.
enum BinaryManifestParser {
    enum ParseError: Error {
        case invalid
    }

    private struct Attribute {
        let namespace: String?
        let name: String
        let rawValue: String?
        let dataType: Int
        let data: Int
    }

    static func parse(_ data: Data, resources: Data?) throws -> ParsedManifest {
        let bytes = [UInt8](data)
        guard bytes.count >= 8, ZipArchive.u16(bytes, 0) == 0x0003 else { throw ParseError.invalid }
        var strings: [String] = []
        var result = ParsedManifest()
        var offset = 8
        while offset + 8 <= bytes.count {
            let chunkType = ZipArchive.u16(bytes, offset)
            let chunkSize = ZipArchive.u32(bytes, offset + 4)
            guard chunkSize >= 8, offset + chunkSize <= bytes.count else { break }
            switch chunkType {
            case 0x0001: // string pool
                strings = try StringPool.parse(bytes, chunkOffset: offset)
            case 0x0102: // start element
                let element = try parseStartElement(bytes, chunkOffset: offset, strings: strings)
                if element.name == "manifest" {
                    for attr in element.attributes {
                        switch attr.name {
                        case "package" where attr.namespace == nil:
                            result.packageName = stringValue(attr, strings: strings)
                        case "versionCode" where isAndroidNamespace(attr, strings: strings):
                            if attr.dataType == 0x10 || attr.dataType == 0x11 {
                                result.versionCode = attr.data
                            }
                        case "versionName" where isAndroidNamespace(attr, strings: strings):
                            result.versionName = stringValue(attr, strings: strings)
                                ?? resources.flatMap { BinaryResources.resolveString(id: attr.data, in: $0) }
                        default:
                            break
                        }
                    }
                } else if element.name == "application" {
                    for attr in element.attributes where isAndroidNamespace(attr, strings: strings) {
                        if attr.name == "label" {
                            result.label = stringValue(attr, strings: strings)
                                ?? resources.flatMap { BinaryResources.resolveString(id: attr.data, in: $0) }
                        } else if attr.name == "icon", attr.dataType == 0x01 {
                            result.iconResourceID = attr.data
                        }
                    }
                }
            default:
                break
            }
            offset += chunkSize
        }
        if result.iconPath == nil, let iconID = result.iconResourceID, let resources {
            result.iconPath = BinaryResources.resolveString(id: iconID, in: resources)
        }
        return result
    }

    private static func isAndroidNamespace(_ attr: Attribute, strings: [String]) -> Bool {
        attr.namespace == "http://schemas.android.com/apk/res/android"
    }

    private static func stringValue(_ attr: Attribute, strings: [String]) -> String? {
        if let raw = attr.rawValue { return raw }
        if attr.dataType == 0x03, attr.data >= 0, attr.data < strings.count {
            return strings[attr.data]
        }
        return nil
    }

    private static func parseStartElement(_ bytes: [UInt8], chunkOffset: Int, strings: [String]) throws -> (name: String, attributes: [Attribute]) {
        // Chunk: header(8) + node(8: lineNumber, comment) + attrExt(20) + attributes(20 each).
        // attrExt: ns(4), name(4), attributeStart(2), attributeSize(2),
        // attributeCount(2), idIndex(2), classIndex(2), styleIndex(2).
        // attributeStart is measured from the start of attrExt (chunkOffset + 16).
        guard chunkOffset + 36 <= bytes.count else { throw ParseError.invalid }
        let nameIndex = ZipArchive.u32(bytes, chunkOffset + 20)
        let attributeStart = ZipArchive.u16(bytes, chunkOffset + 24)
        let attributeCount = ZipArchive.u16(bytes, chunkOffset + 28)
        guard nameIndex >= 0, nameIndex < strings.count else { throw ParseError.invalid }
        var attributes: [Attribute] = []
        let base = chunkOffset + 16 + attributeStart
        for i in 0..<attributeCount {
            let p = base + i * 20
            guard p + 20 <= bytes.count else { throw ParseError.invalid }
            let ns = ZipArchive.u32(bytes, p)
            let name = ZipArchive.u32(bytes, p + 4)
            let raw = ZipArchive.u32(bytes, p + 8)
            let dataType = Int(bytes[p + 15])
            let valueData = ZipArchive.u32(bytes, p + 16)
            guard name >= 0, name < strings.count else { continue }
            attributes.append(Attribute(
                namespace: ns >= 0 && ns < strings.count ? strings[ns] : nil,
                name: strings[name],
                rawValue: raw >= 0 && raw < strings.count ? strings[raw] : nil,
                dataType: dataType,
                data: valueData
            ))
        }
        return (strings[nameIndex], attributes)
    }
}

/// A string pool chunk (shared by AXML and resources.arsc).
enum StringPool {
    static func parse(_ bytes: [UInt8], chunkOffset: Int) -> [String] {
        guard chunkOffset + 28 <= bytes.count, ZipArchive.u16(bytes, chunkOffset) == 0x0001 else { return [] }
        let stringCount = ZipArchive.u32(bytes, chunkOffset + 8)
        let flags = ZipArchive.u32(bytes, chunkOffset + 16)
        let stringsStart = ZipArchive.u32(bytes, chunkOffset + 20)
        let isUTF8 = flags & 0x100 != 0
        // The count comes straight from the file: reserving capacity for
        // it unchecked would let a malformed pool claim gigabytes. Each
        // string needs a 4-byte offset entry, which bounds how many can
        // actually be present.
        let maxPossible = max(0, (bytes.count - (chunkOffset + 28)) / 4)
        let count = min(stringCount, maxPossible)
        var strings: [String] = []
        strings.reserveCapacity(count)
        for i in 0..<count {
            let offsetPos = chunkOffset + 28 + i * 4
            guard offsetPos + 4 <= bytes.count else { break }
            let stringOffset = chunkOffset + stringsStart + ZipArchive.u32(bytes, offsetPos)
            if isUTF8 {
                strings.append(readUTF8String(bytes, at: stringOffset))
            } else {
                strings.append(readUTF16String(bytes, at: stringOffset))
            }
        }
        return strings
    }

    private static func readUTF8String(_ bytes: [UInt8], at start: Int) -> String {
        var p = start
        // Two length fields (UTF-16 length, then UTF-8 byte length), each
        // 1 or 2 bytes with the high bit as a continuation flag.
        for _ in 0..<2 {
            guard p < bytes.count else { return "" }
            if bytes[p] & 0x80 != 0 { p += 2 } else { p += 1 }
        }
        // The two-byte length form can step past the end of the buffer;
        // the slice below is only safe once p is known to be inside.
        guard p <= bytes.count else { return "" }
        var end = p
        while end < bytes.count, bytes[end] != 0 { end += 1 }
        return String(decoding: bytes[p..<end], as: UTF8.self)
    }

    private static func readUTF16String(_ bytes: [UInt8], at start: Int) -> String {
        var p = start
        guard p + 2 <= bytes.count else { return "" }
        var length = ZipArchive.u16(bytes, p)
        p += 2
        if length & 0x8000 != 0 {
            guard p + 2 <= bytes.count else { return "" }
            length = (length & 0x7FFF) << 16 | ZipArchive.u16(bytes, p)
            p += 2
        }
        var units: [UInt16] = []
        for i in 0..<length {
            let pos = p + i * 2
            guard pos + 2 <= bytes.count else { break }
            units.append(UInt16(ZipArchive.u16(bytes, pos)))
        }
        return String(decoding: units, as: UTF16.self)
    }
}

/// Minimal resources.arsc reader: resolves a string resource ID to its
/// value through the global string pool (docs/design/api/api.md fallback).
enum BinaryResources {
    static func resolveString(id: Int, in data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12, ZipArchive.u16(bytes, 0) == 0x0002 else { return nil }
        let packageID = (id >> 24) & 0xFF
        let typeID = (id >> 16) & 0xFF
        let entryIndex = id & 0xFFFF

        var globalStrings: [String] = []
        var offset = ZipArchive.u16(bytes, 2) // headerSize of the table header
        let tableSize = ZipArchive.u32(bytes, 4)
        let end = min(bytes.count, tableSize)
        var packageOffset: Int?
        while offset + 8 <= end {
            let chunkType = ZipArchive.u16(bytes, offset)
            let chunkSize = ZipArchive.u32(bytes, offset + 4)
            guard chunkSize >= 8 else { break }
            switch chunkType {
            case 0x0001:
                if globalStrings.isEmpty { globalStrings = StringPool.parse(bytes, chunkOffset: offset) }
            case 0x0200:
                // The package ID is a u32 at offset + 8: all four bytes
                // must be inside the table before reading it.
                if offset + 12 <= end, ZipArchive.u32(bytes, offset + 8) == packageID {
                    packageOffset = offset
                }
            default:
                break
            }
            offset += chunkSize
        }
        guard let packageStart = packageOffset else { return nil }
        // The type-ID offset sits at a fixed position 284 bytes into the
        // package chunk; a truncated chunk must not read past the data.
        guard packageStart + 288 <= bytes.count else { return nil }
        let packageSize = ZipArchive.u32(bytes, packageStart + 4)
        let typeIdOffset = ZipArchive.u32(bytes, packageStart + 284)
        var p = packageStart + ZipArchive.u16(bytes, packageStart + 2)
        let packageEnd = min(end, packageStart + packageSize)
        while p + 9 <= packageEnd {
            let chunkType = ZipArchive.u16(bytes, p)
            let chunkSize = ZipArchive.u32(bytes, p + 4)
            guard chunkSize >= 8 else { break }
            guard p + chunkSize <= packageEnd else { break }
            if chunkType == 0x0201 {
                let chunkTypeID = Int(bytes[p + 8]) + typeIdOffset
                if chunkTypeID == typeID {
                    return readEntry(bytes, typeChunk: p, entryIndex: entryIndex, globalStrings: globalStrings)
                }
            }
            p += chunkSize
        }
        return nil
    }

    private static func readEntry(_ bytes: [UInt8], typeChunk: Int, entryIndex: Int, globalStrings: [String]) -> String? {
        // The caller only knows the chunk starts inside the package; the
        // fixed part of the type header read below spans 20 bytes, and a
        // truncated resources.arsc must fail here instead of reading
        // past the end of the data.
        guard typeChunk + 20 <= bytes.count else { return nil }
        let headerSize = ZipArchive.u16(bytes, typeChunk + 2)
        let entryCount = ZipArchive.u32(bytes, typeChunk + 12)
        let entriesStart = ZipArchive.u32(bytes, typeChunk + 16)
        guard entryIndex < entryCount else { return nil }
        let offsetPos = typeChunk + headerSize + entryIndex * 4
        guard offsetPos + 4 <= bytes.count else { return nil }
        let entryOffset = ZipArchive.u32(bytes, offsetPos)
        // A 0xFFFFFFFF offset ("no entry") lands far outside the data and
        // is rejected by the bounds check below. (An `entryOffset == -1`
        // comparison here was dead code: u32 reads are never negative.)
        let entryPos = typeChunk + entriesStart + entryOffset
        guard entryPos + 16 <= bytes.count else { return nil }
        let flags = ZipArchive.u16(bytes, entryPos + 2)
        if flags & 0x0001 != 0 { return nil } // complex (bag) values unsupported
        let valuePos = entryPos + 8
        let dataType = Int(bytes[valuePos + 3])
        let valueData = ZipArchive.u32(bytes, valuePos + 4)
        guard dataType == 0x03, valueData >= 0, valueData < globalStrings.count else { return nil }
        return globalStrings[valueData]
    }
}
