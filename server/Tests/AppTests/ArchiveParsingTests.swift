import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Logging
import NIOCore
import XCTest

@testable import App

final class ArchiveParsingTests: XCTestCase {
    func testUniqueStorageName() {
        XCTAssertEqual(UploadService.uniqueStorageName(for: "app.apk", avoiding: []), "app.apk")
        XCTAssertEqual(UploadService.uniqueStorageName(for: "app.apk", avoiding: ["app.apk"]), "app-2.apk")
        // A suffixed name that is itself taken by another part is skipped.
        XCTAssertEqual(
            UploadService.uniqueStorageName(for: "app.apk", avoiding: ["app.apk", "app-2.apk"]),
            "app-3.apk"
        )
        XCTAssertEqual(UploadService.uniqueStorageName(for: "build", avoiding: ["build"]), "build-2")
    }

    func testMobileProvisionParsing() throws {
        let profile = try MobileProvisionParser.parse(Fixtures.mobileprovision)
        XCTAssertEqual(profile.type, "adhoc")
        XCTAssertEqual(Timestamp.format(profile.expiresAt), "2027-05-01T12:00:00Z")
        XCTAssertEqual(profile.provisionedDevices.count, 2)
        XCTAssertTrue(profile.provisionedDevices.contains("00008110-000A1B2C3D4E501E"))
        // The fixture plist has no DeveloperCertificates. The CMS signer
        // certificate must not be substituted for the developer's, so the
        // signing-certificate expiry stays nil.
        XCTAssertNil(profile.signingCertExpiresAt)
    }

    func testCgBIPNGConversion() throws {
        let converted = try XCTUnwrap(PNGConverter.convertCgBIToStandard(Fixtures.cgbiPNG))
        let chunks = pngChunks(converted)
        XCTAssertFalse(chunks.contains { $0.type == "CgBI" })
        let ihdr = try XCTUnwrap(chunks.first { $0.type == "IHDR" })
        XCTAssertEqual([UInt8](ihdr.data)[0..<4], [0, 0, 0, 4]) // width 4
        XCTAssertEqual([UInt8](ihdr.data)[4..<8], [0, 0, 0, 2]) // height 2
        // The IDAT is a zlib stream of stored blocks: strip the 2-byte
        // header and the 4-byte Adler-32 trailer to get the raw deflate
        // stream, then inflate and check un-premultiplied RGBA pixels.
        let idat = Data(chunks.filter { $0.type == "IDAT" }.flatMap { [UInt8]($0.data) })
        let raw = [UInt8](try Inflate.inflate(Data(idat.dropFirst(2).dropLast(4)), maxOutput: 1024))
        let stride = 1 + 4 * 4
        XCTAssertEqual(raw.count, stride * 2)
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            let base = y * stride + 1 + x * 4
            return [raw[base], raw[base + 1], raw[base + 2], raw[base + 3]]
        }
        XCTAssertEqual(pixel(0, 0), [255, 0, 0, 255])
        XCTAssertEqual(pixel(1, 0), [0, 255, 0, 128])
        XCTAssertEqual(pixel(2, 0), [0, 0, 255, 64])
        XCTAssertEqual(pixel(3, 0), [0, 0, 0, 0])
        XCTAssertEqual(pixel(0, 1), [100, 150, 200, 255])
        XCTAssertEqual(pixel(3, 1), [50, 60, 70, 200])
    }

    func testAPKFallbackParser() async throws {
        let metadata = try await withTemporaryFile(Fixtures.apk) { url in
            try await APKMetadataExtractor.extract(
                from: ZipArchive(fileURL: url), apkFileURL: url, aapt2Path: nil
            )
        }
        XCTAssertEqual(metadata.packageName, "com.example.androidapp")
        XCTAssertEqual(metadata.versionCode, 42)
        XCTAssertEqual(metadata.versionName, "1.2.3")
        XCTAssertNotNil(metadata.iconPNG)
    }

    func testAPKViaAapt2() async throws {
        let aapt2 = ProcessInfo.processInfo.environment["AAPT2_TEST_PATH"] ?? "/tmp/aapt2"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: aapt2), "aapt2 not available")
        let metadata = try await withTemporaryFile(Fixtures.apk) { url in
            try await APKMetadataExtractor.extract(
                from: ZipArchive(fileURL: url), apkFileURL: url, aapt2Path: aapt2
            )
        }
        XCTAssertEqual(metadata.packageName, "com.example.androidapp")
        XCTAssertEqual(metadata.versionCode, 42)
        XCTAssertEqual(metadata.versionName, "1.2.3")
    }

    func testAapt2StderrIsDiscarded() async throws {
        // A fake aapt2 that emits far more than a pipe buffer of stderr
        // before its badging output. If stderr were connected to an
        // undrained pipe, the process would block and hit the timeout.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ota-box-aapt2-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("aapt2")
        try Data(
            """
            #!/bin/sh
            head -c 200000 /dev/zero | tr '\\0' x >&2
            printf "package: name='com.example.androidapp' versionCode='42' versionName='1.2.3'\\n"
            """.utf8
        ).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path
        )

        let badging = try await AAPT2.dumpBadging(
            fileURL: directory.appendingPathComponent("app.apk"),
            aapt2Path: script.path,
            timeout: 5
        )
        XCTAssertEqual(badging.packageName, "com.example.androidapp")
        XCTAssertEqual(badging.versionCode, 42)
        XCTAssertEqual(badging.versionName, "1.2.3")
    }

    func testIPAExtraction() throws {
        let metadata = try withTemporaryFile(Fixtures.ipa()) { try IPAMetadataExtractor.extract(from: ZipArchive(fileURL: $0)) }
        XCTAssertEqual(metadata.bundleID, "com.example.testapp")
        XCTAssertEqual(metadata.version, "2.0")
        XCTAssertEqual(metadata.buildNumber, "77")
        XCTAssertEqual(metadata.profile.type, "adhoc")
        XCTAssertEqual(Timestamp.format(metadata.profile.expiresAt), "2027-05-01T12:00:00Z")
        XCTAssertEqual(metadata.profile.provisionedDevices.count, 2)
        let icon = try XCTUnwrap(metadata.iconPNG)
        XCTAssertFalse(pngChunks(icon).contains { $0.type == "CgBI" })
    }

    func testIPAWithoutProfileIsRejected() throws {
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.example.testapp",
            "CFBundleShortVersionString": "2.0",
            "CFBundleVersion": "77",
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        let ipa = TestZip.build([("Payload/TestApp.app/Info.plist", plist)])
        XCTAssertThrowsError(try withTemporaryFile(ipa) { try IPAMetadataExtractor.extract(from: ZipArchive(fileURL: $0)) }) { error in
            guard case IPAMetadataExtractor.ExtractError.profileNotFound = error else {
                return XCTFail("expected profileNotFound, got \(error)")
            }
        }
    }
    func testMalformedZip64ExtraThrows() {
        // A central entry whose sizes stay saturated (0xFFFFFFFF) because
        // its ZIP64 extra field ends early must throw, not crash or read
        // out of bounds.
        var data = Data()
        func a32(_ v: UInt32) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]) }
        func a16(_ v: UInt16) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        let name = [UInt8]("a.bin".utf8)
        a32(0x0403_4B50)
        a16(20)
        a16(0)
        a16(0)
        a16(0)
        a16(0)
        a32(0)
        a32(4)
        a32(4)
        a16(UInt16(name.count))
        a16(0)
        data.append(contentsOf: name)
        data.append(contentsOf: [1, 2, 3, 4])
        let centralOffset = data.count
        a32(0x0201_4B50)
        a16(20)
        a16(20)
        a16(0)
        a16(0)
        a16(0)
        a16(0)
        a32(0)
        a32(0xFFFF_FFFF)
        a32(0xFFFF_FFFF)
        a16(UInt16(name.count))
        a16(6)
        a16(0)
        a16(0)
        a16(0)
        a32(0)
        a32(0)
        data.append(contentsOf: name)
        a16(0x0001)
        a16(4)
        a16(0x002A) // ZIP64 field promises 4 bytes, carries 2
        let centralSize = data.count - centralOffset
        a32(0x0605_4B50)
        a16(0)
        a16(0)
        a16(1)
        a16(1)
        a32(UInt32(centralSize))
        a32(UInt32(centralOffset))
        a16(0)
        XCTAssertThrowsError(try withTemporaryFile(data) { try ZipArchive(fileURL: $0) })
    }

    func testZip64HugeLocalHeaderOffsetThrowsOnRead() throws {
        // A ZIP64 entry whose local header offset is Int.max passes the
        // central-directory checks (the value fits an Int) but must not
        // overflow when read() adds the local header length to it: the
        // read must throw a ZipError, not stop the process.
        var data = Data()
        func a32(_ v: UInt32) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]) }
        func a16(_ v: UInt16) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func a64(_ v: UInt64) { for i in 0..<8 { data.append(UInt8((v >> (8 * UInt64(i))) & 0xFF)) } }
        let name = [UInt8]("a.bin".utf8)
        let centralOffset = data.count
        a32(0x0201_4B50)
        a16(20)
        a16(20)
        a16(0)
        a16(0)
        a16(0)
        a16(0)
        a32(0)
        a32(4)
        a32(4) // crc, compressed, uncompressed (not saturated)
        a16(UInt16(name.count))
        a16(12)
        a16(0)
        a16(0)
        a16(0)
        a32(0)
        a32(0xFFFF_FFFF) // local header offset: saturated, value in ZIP64 extra
        data.append(contentsOf: name)
        a16(0x0001)
        a16(8)
        a64(UInt64(Int.max))
        let centralSize = data.count - centralOffset
        a32(0x0605_4B50)
        a16(0)
        a16(0)
        a16(1)
        a16(1)
        a32(UInt32(centralSize))
        a32(UInt32(centralOffset))
        a16(0)
        let zip = try withTemporaryFile(data) { try ZipArchive(fileURL: $0) }
        let entry = try XCTUnwrap(zip.entries.first)
        XCTAssertEqual(entry.localHeaderOffset, Int.max)
        XCTAssertThrowsError(try zip.read(entry, maxSize: 1 << 20)) { error in
            guard case ZipArchive.ZipError.corrupt = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testDeflateEntryWithZeroCompressedSizeThrowsOnRead() throws {
        // A deflate entry claiming a compressed size of zero hands an
        // empty input to the inflater. That must throw, not stop the
        // process on a nil base address.
        var data = Data()
        func a32(_ v: UInt32) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]) }
        func a16(_ v: UInt16) { data.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        let name = [UInt8]("a.bin".utf8)
        a32(0x0403_4B50)
        a16(20)
        a16(0)
        a16(8)
        a16(0)
        a16(0)
        a32(0)
        a32(0)
        a32(4)
        a16(UInt16(name.count))
        a16(0)
        data.append(contentsOf: name)
        let centralOffset = data.count
        a32(0x0201_4B50)
        a16(20)
        a16(20)
        a16(0)
        a16(8)
        a16(0)
        a16(0)
        a32(0)
        a32(0)
        a32(4)
        a16(UInt16(name.count))
        a16(0)
        a16(0)
        a16(0)
        a16(0)
        a32(0)
        a32(0)
        data.append(contentsOf: name)
        let centralSize = data.count - centralOffset
        a32(0x0605_4B50)
        a16(0)
        a16(0)
        a16(1)
        a16(1)
        a32(UInt32(centralSize))
        a32(UInt32(centralOffset))
        a16(0)
        let zip = try withTemporaryFile(data) { try ZipArchive(fileURL: $0) }
        let entry = try XCTUnwrap(zip.entries.first)
        XCTAssertEqual(entry.method, 8)
        XCTAssertEqual(entry.compressedSize, 0)
        XCTAssertThrowsError(try zip.read(entry, maxSize: 1 << 20)) { error in
            guard case Inflate.InflateError.invalidData = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testOversizedPNGDimensionsRejected() {
        func chunk(_ type: String, _ payload: [UInt8]) -> Data {
            var out = Data()
            let body = [UInt8](type.utf8) + payload
            let len = UInt32(payload.count)
            out.append(contentsOf: [UInt8((len >> 24) & 0xFF), UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
            out.append(contentsOf: body)
            let crc = TestZip.crc32(body)
            out.append(contentsOf: [UInt8((crc >> 24) & 0xFF), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)])
            return out
        }
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(chunk("CgBI", []))
        var ihdr: [UInt8] = []
        for v: UInt32 in [5000, 5000] {
            ihdr.append(contentsOf: [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
        }
        ihdr.append(contentsOf: [8, 6, 0, 0, 0])
        png.append(chunk("IHDR", ihdr))
        png.append(chunk("IDAT", [0x78, 0x9C, 0x63, 0x60, 0x00, 0x00, 0x00, 0x04, 0x00, 0x01]))
        png.append(chunk("IEND", []))
        XCTAssertNil(PNGConverter.convertCgBIToStandard(png))
    }

    func testStringPoolCountBombIsClamped() throws {
        let zip = try withTemporaryFile(Fixtures.apk) { try ZipArchive(fileURL: $0) }
        let manifestEntry = try XCTUnwrap(zip.entries.first { $0.name == "AndroidManifest.xml" })
        var manifest = [UInt8](try zip.read(manifestEntry, maxSize: 1 << 20))
        // The chunk right after the XML header is the string pool; make
        // its stringCount claim ~2 billion strings in a tiny file. The
        // parser must clamp the count to what the offset table could
        // actually hold instead of reserving gigabytes.
        let poolStart = 8
        XCTAssertEqual(Int(manifest[poolStart]) | Int(manifest[poolStart + 1]) << 8, 0x0001)
        manifest[poolStart + 8] = 0xFF
        manifest[poolStart + 9] = 0xFF
        manifest[poolStart + 10] = 0xFF
        manifest[poolStart + 11] = 0x7F
        let strings = StringPool.parse(manifest, chunkOffset: poolStart)
        XCTAssertLessThanOrEqual(strings.count, (manifest.count - (poolStart + 28)) / 4)
        // The full manifest parse also survives the doctored header.
        _ = try BinaryManifestParser.parse(Data(manifest), resources: nil)
    }

    func testTruncatedResourcesResolveToNil() {
        XCTAssertNil(BinaryResources.resolveString(id: 0x7F01_0000, in: Data([0x02, 0x00, 0x0C, 0x00])))
    }

    func testTruncatedTypeChunkHeaderResolvesToNil() {
        // A resources.arsc whose type chunk is cut off after 12 bytes:
        // the caller can see the chunk starts inside the package, but
        // the entry count and entries start sit at +12/+16, past the
        // end of the data. Resolution must return nil, not read out of
        // bounds.
        var bytes = [UInt8](repeating: 0, count: 312)
        func w16(_ off: Int, _ v: Int) {
            bytes[off] = UInt8(v & 0xFF)
            bytes[off + 1] = UInt8((v >> 8) & 0xFF)
        }
        func w32(_ off: Int, _ v: Int) {
            for i in 0..<4 { bytes[off + i] = UInt8((v >> (8 * i)) & 0xFF) }
        }
        // Resource table header (12 bytes), one package.
        w16(0, 0x0002)
        w16(2, 12)
        w32(4, bytes.count)
        w32(8, 1)
        // Package chunk at 12: header is 288 bytes, id 0x7F; the type-ID
        // offset at +284 stays 0.
        w16(12, 0x0200)
        w16(14, 288)
        w32(16, 300)
        w32(20, 0x7F)
        // Type chunk at 300, truncated after 12 bytes (the data ends at
        // 312). Its size claims exactly the remaining bytes so the scan
        // reaches the entry reader.
        w16(300, 0x0201)
        w16(302, 20)
        w32(304, 12)
        bytes[308] = 1 // type ID 0x01 (with the zero type-ID offset)
        XCTAssertNil(BinaryResources.resolveString(id: 0x7F01_0000, in: Data(bytes)))
    }

    func testProfileTypesAndPlainPlistFallback() throws {
        func profilePlist(
            devices: [String]?,
            getTaskAllow: Bool?,
            developerCertificates: [Data]? = nil
        ) -> Data {
            var dict: [String: Any] = [
                "Name": "Test",
                "ExpirationDate": Date(timeIntervalSince1970: 1_893_456_000), // 2030-01-01
                "ProvisionsAllDevices": false,
            ]
            if let devices { dict["ProvisionedDevices"] = devices }
            if let getTaskAllow { dict["Entitlements"] = ["get-task-allow": getTaskAllow] }
            if let developerCertificates { dict["DeveloperCertificates"] = developerCertificates }
            return try! PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        }
        let udid = "00008110-000A1B2C3D4E501E"
        // A plain plist (no CMS wrapper) parses via the fallback path.
        let adhoc = try MobileProvisionParser.parse(profilePlist(devices: [udid], getTaskAllow: nil))
        XCTAssertEqual(adhoc.type, "adhoc")
        // The signing-certificate expiry comes from the first
        // DeveloperCertificates entry in the plist. This certificate's
        // expiry differs from the CMS signer certificate in the fixture
        // above, so the expected date also shows that the CMS certificate
        // set is not being used as a fallback.
        let withDeveloperCertificate = try MobileProvisionParser.parse(
            profilePlist(
                devices: [udid],
                getTaskAllow: nil,
                developerCertificates: [Fixtures.developerCertificate]
            ))
        XCTAssertEqual(
            Timestamp.format(try XCTUnwrap(withDeveloperCertificate.signingCertExpiresAt)),
            "2031-01-14T06:57:33Z"
        )
        // BER-style bytes around the plist defeat DER parsing; the
        // plaintext span extraction must still find the plist.
        var berish = Data([0x30, 0x82, 0xFF, 0xFF, 0x30, 0x0A, 0x06, 0x08])
        berish.append(profilePlist(devices: [udid], getTaskAllow: nil))
        berish.append(Data([0x00, 0x00]))
        XCTAssertEqual(try MobileProvisionParser.parse(berish).type, "adhoc")
        // App Store and Development profiles cannot be distributed.
        XCTAssertThrowsError(try MobileProvisionParser.parse(profilePlist(devices: nil, getTaskAllow: nil))) { error in
            guard case MobileProvisionParser.ParseError.unsupportedType("appstore") = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertThrowsError(try MobileProvisionParser.parse(profilePlist(devices: [udid], getTaskAllow: true))) { error in
            guard case MobileProvisionParser.ParseError.unsupportedType("development") = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

}
