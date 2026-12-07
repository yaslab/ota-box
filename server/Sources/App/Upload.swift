import Crypto
import Foundation
import Glibc
import HTTPTypes
import Hummingbird
import Logging
import NIOCore

// MARK: - Streaming multipart parser

struct MultipartPartInfo: Sendable {
    var name: String = ""
    var filename: String?
    var contentType: String?
}

/// A streaming `multipart/form-data` parser (docs/design/api/api.md).
/// The body is consumed chunk by chunk; part data is handed to the
/// handler as it arrives and never buffered whole in memory.
final class MultipartStreamParser {
    enum ParserError: Error {
        case malformed
        case headersTooLarge
    }

    var onPartStart: (MultipartPartInfo) throws -> Void = { _ in }
    var onPartData: (Data) throws -> Void = { _ in }
    var onPartEnd: () throws -> Void = {}

    private enum State {
        case preamble
        case headers
        case body
        case finished
    }

    private let firstBoundary: [UInt8]
    private let partBoundary: [UInt8] // "\r\n--" + boundary
    private var buffer: [UInt8] = []
    private var state: State = .preamble

    init(boundary: String) {
        firstBoundary = [UInt8]("--\(boundary)".utf8)
        partBoundary = [UInt8]("\r\n--\(boundary)".utf8)
    }

    func consume(_ chunk: ByteBuffer) throws {
        buffer.append(contentsOf: chunk.readableBytesView)
        try process()
    }

    func finish() throws {
        try process()
        guard state == .finished else { throw ParserError.malformed }
    }

    private func process() throws {
        while true {
            switch state {
            case .preamble:
                guard let index = find(firstBoundary, in: buffer) else {
                    // Keep a tail that could be the start of the boundary.
                    if buffer.count > firstBoundary.count {
                        buffer.removeFirst(buffer.count - firstBoundary.count + 1)
                    }
                    return
                }
                buffer.removeFirst(index + firstBoundary.count)
                if try consumeBoundarySuffix(toHeaders: true) == false {
                    return // need more bytes
                }
                if state == .finished { return }
            case .headers:
                guard let index = find([13, 10, 13, 10], in: buffer) else {
                    if buffer.count > 64 * 1024 { throw ParserError.headersTooLarge }
                    return
                }
                let headerBytes = Array(buffer[0..<index])
                buffer.removeFirst(index + 4)
                try onPartStart(parseHeaders(headerBytes))
                state = .body
            case .body:
                guard let index = find(partBoundary, in: buffer) else {
                    // Emit everything except a tail that could be a
                    // partial boundary plus its 2 decision bytes.
                    let keep = partBoundary.count + 2
                    if buffer.count > keep {
                        let emit = Array(buffer[0..<(buffer.count - keep)])
                        buffer.removeFirst(emit.count)
                        try onPartData(Data(emit))
                    }
                    return
                }
                if index > 0 {
                    try onPartData(Data(buffer[0..<index]))
                }
                buffer.removeFirst(index + partBoundary.count)
                try onPartEnd()
                if try consumeBoundarySuffix(toHeaders: false) == false {
                    return
                }
                if state == .finished { return }
            case .finished:
                return
            }
        }
    }

    /// After a boundary, the next bytes are either "--" (end of the body)
    /// or "\r\n" (another part follows). Returns false when more bytes
    /// are needed to decide.
    private func consumeBoundarySuffix(toHeaders: Bool) throws -> Bool {
        if buffer.count < 2 {
            if buffer.count == 1, buffer[0] != 13, buffer[0] != 45 {
                throw ParserError.malformed
            }
            return false
        }
        if buffer[0] == 45, buffer[1] == 45 { // "--"
            buffer.removeFirst(2)
            state = .finished
            return true
        }
        if buffer[0] == 13, buffer[1] == 10 { // "\r\n"
            buffer.removeFirst(2)
            state = .headers
            return true
        }
        throw ParserError.malformed
    }

    private func parseHeaders(_ bytes: [UInt8]) -> MultipartPartInfo {
        var info = MultipartPartInfo()
        let text = String(decoding: bytes, as: UTF8.self)
        for line in text.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            switch name {
            case "content-disposition":
                for parameter in value.split(separator: ";") {
                    let pair = parameter.split(separator: "=", maxSplits: 1)
                    guard pair.count == 2 else { continue }
                    let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
                    var val = pair[1].trimmingCharacters(in: .whitespaces)
                    if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 {
                        val = String(val.dropFirst().dropLast())
                    }
                    if key == "name" { info.name = val }
                    if key == "filename" { info.filename = val }
                }
            case "content-type":
                info.contentType = value
            default:
                break
            }
        }
        return info
    }

    private func find(_ needle: [UInt8], in haystack: [UInt8]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let first = needle[0]
        var i = 0
        while i <= haystack.count - needle.count {
            if haystack[i] == first {
                var matched = true
                for j in 1..<needle.count where haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
                if matched { return i }
            }
            i += 1
        }
        return nil
    }
}

// MARK: - Upload service

struct ReceivedUploadFile: Sendable {
    let partName: String
    let filename: String
    let tempPath: String
    let size: Int
    let sha256: String
}

/// Handles `POST /api/apps/{app_id}/releases` (docs/spec.md §6.1,
/// docs/design/api/api.md): streams the multipart body to a temp
/// directory on the builds filesystem, verifies sizes while writing,
/// extracts and validates metadata, then moves the files into place
/// (fsync + atomic rename) and registers the release in one transaction.
/// Who is uploading: CI with an app-scoped API token, or an admin
/// from the Web UI with a session (docs/spec.md §6.1, §7). The audit
/// actor and the release's uploaded_by_* columns follow this.
enum UploadActor: Sendable {
    case apiToken(APITokenRecord)
    case user(UserRecord)

    var auditActor: AuditActor {
        switch self {
        case .apiToken(let token): return .apiToken(token.id)
        case .user(let user): return .user(user.id)
        }
    }
    var uploadedByUserID: Int? {
        if case .user(let user) = self { return user.id }
        return nil
    }
    var uploadedByTokenID: Int? {
        if case .apiToken(let token) = self { return token.id }
        return nil
    }
}

struct UploadService: Sendable {
    /// Android ABIs accepted in split-APK part names (`file_<abi>`).
    /// These are the ABIs supported by the current Android NDK.
    private static let knownAndroidABIs: Set<String> = [
        "armeabi-v7a", "arm64-v8a", "x86", "x86_64",
    ]

    let context: AppContext
    let logger: Logger

    var buildsDir: String {
        context.config.buildsDir
    }

    func handleUpload(request: Request, app: AppRecord, actor: UploadActor, clientIP: String) async throws -> (ReleaseRecord, [ArtifactRecord]) {
        guard let contentType = request.headers[.contentType],
            let boundary = Self.boundary(fromContentType: contentType)
        else {
            throw HTTPError(.badRequest, message: "multipart/form-data で送信してください")
        }
        if let contentLength = request.headers[.contentLength].flatMap(Int.init),
            contentLength > context.config.uploadMaxTotalBytes + 1024 * 1024
        {
            throw HTTPError(.contentTooLarge, message: "リクエスト全体のサイズ上限を超えています")
        }

        let tempDir = (context.config.uploadTempDir as NSString).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(atPath: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tempDir) }

        let sink = UploadSink(config: context.config, tempDir: tempDir)
        let parser = MultipartStreamParser(boundary: boundary)
        parser.onPartStart = { info in try sink.partStarted(info) }
        parser.onPartData = { data in try sink.partData(data) }
        parser.onPartEnd = { try sink.partEnded() }
        do {
            for try await chunk in request.body {
                try parser.consume(chunk)
            }
            try parser.finish()
            try sink.finish()
        } catch is MultipartStreamParser.ParserError {
            throw HTTPError(.badRequest, message: "マルチパートの形式が正しくありません")
        }

        return try await register(
            app: app, actor: actor, clientIP: clientIP,
            files: sink.files, fields: sink.fields
        )
    }

    // MARK: Validation, extraction, registration

    private func register(
        app: AppRecord,
        actor: UploadActor,
        clientIP: String,
        files: [ReceivedUploadFile],
        fields: [String: String]
    ) async throws -> (ReleaseRecord, [ArtifactRecord]) {
        guard !files.isEmpty else {
            throw HTTPError(.badRequest, message: "ファイルが含まれていません")
        }
        let partNames = files.map(\.partName)
        guard Set(partNames).count == partNames.count else {
            throw HTTPError(.badRequest, message: "パート名が重複しています")
        }

        var version: String
        var buildNumber: String
        var pendingArtifacts: [(file: ReceivedUploadFile, artifact: NewArtifact)] = []
        var iconPNG: Data?

        // iOS/Android uploads are checked against the app's bundle ID; an
        // app without one would let any build through (docs/spec.md §6.1).
        // The app routes require it, but older rows may still lack it.
        let expectedBundleID = app.bundleID ?? ""
        if app.platform == "ios" || app.platform == "android",
            expectedBundleID.trimmingCharacters(in: .whitespaces).isEmpty
        {
            throw HTTPError(.badRequest, message: "アプリに bundle_id（パッケージ名）が登録されていません。先にアプリの設定で登録してください")
        }

        switch app.platform {
        case "ios":
            guard files.count == 1, files[0].partName == "file" else {
                throw HTTPError(.badRequest, message: "iOS のアップロードは file パート1つです")
            }
            let file = files[0]
            let zip = try openZip(file)
            let metadata: IPAMetadata
            do {
                metadata = try IPAMetadataExtractor.extract(from: zip)
            } catch let error as IPAMetadataExtractor.ExtractError {
                throw HTTPError(.badRequest, message: Self.describe(error))
            }
            if expectedBundleID != metadata.bundleID {
                throw HTTPError(.badRequest, message: "IPA の Bundle ID（\(metadata.bundleID)）がアプリの登録値（\(expectedBundleID)）と一致しません")
            }
            if metadata.profile.expiresAt <= Date() {
                throw HTTPError(.badRequest, message: "プロビジョニングプロファイルの有効期限が切れています")
            }
            version = metadata.version
            buildNumber = metadata.buildNumber
            iconPNG = metadata.iconPNG
            pendingArtifacts.append(
                (
                    file: file,
                    artifact: NewArtifact(
                        kind: "ios-ipa", abi: nil, fileName: file.filename, storagePath: "",
                        size: file.size, sha256: file.sha256, contentType: "application/octet-stream",
                        profileType: metadata.profile.type,
                        profileExpiresAt: Timestamp.format(metadata.profile.expiresAt),
                        signingCertExpiresAt: metadata.profile.signingCertExpiresAt.map(Timestamp.format),
                        provisionedDevices: metadata.profile.provisionedDevices
                    )
                ))
        case "android":
            if files.contains(where: { $0.partName == "file" }),
                files.contains(where: { $0.partName.hasPrefix("file_") })
            {
                throw HTTPError(.badRequest, message: "file と file_<abi> のパートは混在できません")
            }
            var extracted: [(file: ReceivedUploadFile, metadata: APKMetadata, partABI: String?)] = []
            for file in files {
                guard file.partName == "file" || file.partName.hasPrefix("file_") else {
                    throw HTTPError(.badRequest, message: "パート名が正しくありません: \(file.partName)")
                }
                let partABI: String?
                if file.partName == "file" {
                    partABI = nil
                } else {
                    let abi = String(file.partName.dropFirst("file_".count))
                    guard Self.knownAndroidABIs.contains(abi) else {
                        throw HTTPError(.badRequest, message: "パート名の ABI が正しくありません: \(file.partName)")
                    }
                    partABI = abi
                }
                let zip = try openZip(file)
                let metadata: APKMetadata
                do {
                    metadata = try await APKMetadataExtractor.extract(
                        from: zip,
                        apkFileURL: URL(fileURLWithPath: file.tempPath),
                        aapt2Path: AAPT2.findExecutable(configuredPath: context.config.aapt2Path),
                        logger: { message in logger.warning("APK extraction: \(message)") }
                    )
                } catch let error as APKMetadataExtractor.ExtractError {
                    throw HTTPError(.badRequest, message: Self.describe(error))
                }
                if expectedBundleID != metadata.packageName {
                    throw HTTPError(.badRequest, message: "APK のパッケージ名（\(metadata.packageName)）がアプリの登録値（\(expectedBundleID)）と一致しません")
                }
                if let partABI, !metadata.nativeCode.isEmpty,
                    !metadata.nativeCode.contains(partABI)
                {
                    throw HTTPError(
                        .badRequest,
                        message: "パート名の ABI（\(partABI)）が APK の native-code（\(metadata.nativeCode.joined(separator: ", "))）と一致しません"
                    )
                }
                extracted.append((file, metadata, partABI))
            }
            let first = extracted[0].metadata
            for item in extracted.dropFirst() {
                if item.metadata.versionCode != first.versionCode || item.metadata.versionName != first.versionName {
                    throw HTTPError(.badRequest, message: "複数の APK でバージョンが一致しません")
                }
            }
            version = first.versionName ?? String(first.versionCode)
            buildNumber = String(first.versionCode)
            iconPNG = extracted.first { $0.file.partName == "file" }?.metadata.iconPNG ?? extracted[0].metadata.iconPNG
            for item in extracted {
                let partABI: String? = item.partABI ?? item.metadata.abi
                pendingArtifacts.append(
                    (
                        file: item.file,
                        artifact: NewArtifact(
                            kind: "android-apk", abi: partABI, fileName: item.file.filename, storagePath: "",
                            size: item.file.size, sha256: item.file.sha256,
                            contentType: "application/vnd.android.package-archive",
                            profileType: nil, profileExpiresAt: nil, signingCertExpiresAt: nil,
                            provisionedDevices: []
                        )
                    ))
            }
        case "desktop":
            guard let v = fields["version"], !v.isEmpty, let b = fields["build_number"], !b.isEmpty else {
                throw HTTPError(.badRequest, message: "デスクトップでは version と build_number のフィールドが必須です")
            }
            version = v
            buildNumber = b
            let kinds = ["file_macos": "macos", "file_windows": "windows", "file_linux": "linux"]
            for file in files {
                guard let kind = kinds[file.partName] else {
                    throw HTTPError(.badRequest, message: "デスクトップのファイルパートは file_macos / file_windows / file_linux のいずれかです")
                }
                pendingArtifacts.append(
                    (
                        file: file,
                        artifact: NewArtifact(
                            kind: kind, abi: nil, fileName: file.filename, storagePath: "",
                            size: file.size, sha256: file.sha256, contentType: "application/octet-stream",
                            profileType: nil, profileExpiresAt: nil, signingCertExpiresAt: nil,
                            provisionedDevices: []
                        )
                    ))
            }
        default:
            throw HTTPError(.badRequest, message: "プラットフォームが正しくありません")
        }

        // Move the files into their final locations (fsync, then an atomic
        // rename on the same filesystem), then register in one transaction.
        let releaseDirName = UUID().uuidString
        let releaseDir = "\(app.id)/\(releaseDirName)"
        let absoluteReleaseDir = (buildsDir as NSString).appendingPathComponent(releaseDir)
        try FileManager.default.createDirectory(atPath: absoluteReleaseDir, withIntermediateDirectories: true)
        var movedPaths: [String] = []
        // Reserve icon.png for the extracted icon so an uploaded file
        // with that name cannot collide with it in the release directory.
        var usedNames: Set<String> = iconPNG == nil ? [] : ["icon.png"]
        var newArtifacts: [NewArtifact] = []
        do {
            for pending in pendingArtifacts {
                let file = pending.file
                var artifact = pending.artifact
                // The original name (without any path) is what downloads
                // are offered as; the storage name only has to be unique
                // inside the release directory (docs/design/data-model.md).
                let originalName = Self.sanitizedFilename(file.filename)
                let storageName = Self.uniqueStorageName(for: originalName, avoiding: usedNames)
                usedNames.insert(storageName)
                let destination = (absoluteReleaseDir as NSString).appendingPathComponent(storageName)
                try Self.fsyncFile(atPath: file.tempPath)
                try FileManager.default.moveItem(atPath: file.tempPath, toPath: destination)
                movedPaths.append(destination)
                artifact.fileName = originalName
                artifact.storagePath = "\(releaseDir)/\(storageName)"
                newArtifacts.append(artifact)
            }
            // The icon belongs to this release and lives next to its
            // artifacts. It is best-effort like the extraction itself:
            // if writing it fails, the release is registered without an
            // icon instead of failing the whole upload.
            var iconPath: String?
            if let iconPNG {
                let relativeIconPath = "\(releaseDir)/icon.png"
                let absoluteIconPath = (buildsDir as NSString).appendingPathComponent(relativeIconPath)
                do {
                    try iconPNG.write(to: URL(fileURLWithPath: absoluteIconPath), options: [.atomic])
                    try Self.fsyncFile(atPath: absoluteIconPath)
                    movedPaths.append(absoluteIconPath)
                    iconPath = relativeIconPath
                } catch {
                    try? FileManager.default.removeItem(atPath: absoluteIconPath)
                    logger.warning("Could not store the extracted icon: \(error)")
                }
            }
            Self.fsyncDirectory(atPath: absoluteReleaseDir)

            let (release, artifacts) = try await ReleaseRepository(db: context.db).create(
                appID: app.id,
                expectedPlatform: app.platform,
                version: version,
                buildNumber: buildNumber,
                releaseNotes: fields["release_notes"],
                uploadedByUserID: actor.uploadedByUserID,
                uploadedByTokenID: actor.uploadedByTokenID,
                iconPath: iconPath,
                artifacts: newArtifacts,
                auditRecord: (
                    actor: actor.auditActor,
                    action: "release.uploaded",
                    ipAddress: clientIP,
                    detailsJSON: AuditDetails.json(["version": version, "build_number": buildNumber])
                )
            )

            return (release, artifacts)
        } catch {
            for path in movedPaths {
                try? FileManager.default.removeItem(atPath: path)
            }
            try? FileManager.default.removeItem(atPath: absoluteReleaseDir)
            if let repositoryError = error as? ReleaseRepositoryError,
                repositoryError == .platformChanged
            {
                throw HTTPError(
                    .conflict,
                    message: "アップロード中にアプリのプラットフォームが変更されたため、リリースを登録できませんでした"
                )
            }
            throw error
        }
    }

    private func openZip(_ file: ReceivedUploadFile) throws -> ZipArchive {
        do {
            return try ZipArchive(fileURL: URL(fileURLWithPath: file.tempPath))
        } catch {
            throw HTTPError(.badRequest, message: "ZIP として読み取れませんでした: \(file.filename)")
        }
    }

    private static func describe(_ error: IPAMetadataExtractor.ExtractError) -> String {
        switch error {
        case .infoPlistNotFound: return "IPA の中に Info.plist が見つかりません"
        case .infoPlistInvalid: return "Info.plist を読み取れませんでした"
        case .missingField(let field): return "Info.plist に \(field) がありません"
        case .profileNotFound: return "embedded.mobileprovision が見つかりません"
        case .profileInvalid: return "プロビジョニングプロファイルを読み取れませんでした"
        case .unsupportedProfileType(let kind): return "配布できないプロファイルです（種別: \(kind)）。Ad Hoc または In-House のプロファイルを使ってください"
        case .archiveCorrupt: return "ZIP の読み取りに失敗しました"
        }
    }

    private static func describe(_ error: APKMetadataExtractor.ExtractError) -> String {
        switch error {
        case .manifestNotFound: return "APK の中に AndroidManifest.xml が見つかりません"
        case .manifestInvalid: return "AndroidManifest.xml を読み取れませんでした"
        case .missingPackage: return "AndroidManifest.xml にパッケージ名がありません"
        case .missingVersionCode: return "AndroidManifest.xml に versionCode がありません"
        }
    }

    static func boundary(fromContentType contentType: String) -> String? {
        guard contentType.lowercased().hasPrefix("multipart/form-data") else { return nil }
        for parameter in contentType.split(separator: ";") {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            if pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "boundary" {
                var value = pair[1].trimmingCharacters(in: .whitespaces)
                if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                    value = String(value.dropFirst().dropLast())
                }
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    static func sanitizedFilename(_ filename: String) -> String {
        let base = (filename as NSString).lastPathComponent
        if base.isEmpty || base == "." || base == ".." {
            return "file"
        }
        return base
    }

    /// `name`, or — when several parts share an original file name (per-ABI
    /// APKs are often all called app.apk) — the name with a numeric suffix
    /// before the extension (`app-2.apk`), so the moves cannot collide.
    static func uniqueStorageName(for name: String, avoiding used: Set<String>) -> String {
        guard used.contains(name) else { return name }
        let nsName = name as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension
        var counter = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)-\(counter)" : "\(stem)-\(counter).\(ext)"
            if !used.contains(candidate) { return candidate }
            counter += 1
        }
    }

    static func fsyncFile(atPath path: String) throws {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.synchronize()
    }

    static func fsyncDirectory(atPath path: String) {
        let fd = open(path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }
    }
}

/// Receives the parsed parts: file parts are written to the temp
/// directory while their SHA-256 and sizes are computed; text fields are
/// collected in memory (they are small and capped).
private final class UploadSink {
    let config: AppConfig
    let tempDir: String

    private(set) var files: [ReceivedUploadFile] = []
    private(set) var fields: [String: String] = [:]

    private var currentFile: FileHandle?
    private var currentPath: String?
    private var currentPartName: String = ""
    private var currentFilename: String?
    private var currentHasher: SHA256?
    private var currentSize = 0
    private var currentFieldData = Data()
    private var totalSize = 0
    private var totalFieldBytes = 0
    private var fileIndex = 0

    private static let maxFieldCount = 64
    private static let maxTotalFieldBytes = 4 * 1024 * 1024

    init(config: AppConfig, tempDir: String) {
        self.config = config
        self.tempDir = tempDir
    }

    func partStarted(_ info: MultipartPartInfo) throws {
        currentPartName = info.name
        currentFilename = info.filename
        currentSize = 0
        if info.filename != nil {
            let path = (tempDir as NSString).appendingPathComponent("part-\(fileIndex).bin")
            fileIndex += 1
            FileManager.default.createFile(atPath: path, contents: nil)
            currentFile = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            currentPath = path
            currentHasher = SHA256()
        } else {
            currentFieldData = Data()
        }
    }

    func partData(_ data: Data) throws {
        totalSize += data.count
        if totalSize > config.uploadMaxTotalBytes {
            throw HTTPError(.contentTooLarge, message: "リクエスト全体のサイズ上限を超えています")
        }
        if currentFile != nil {
            currentSize += data.count
            if currentSize > config.uploadMaxFileBytes {
                throw HTTPError(.contentTooLarge, message: "ファイルのサイズ上限を超えています")
            }
            currentHasher?.update(data: data)
            try currentFile?.write(contentsOf: data)
        } else {
            if currentFieldData.count + data.count > 1024 * 1024 {
                throw HTTPError(.badRequest, message: "フィールドが大きすぎます")
            }
            totalFieldBytes += data.count
            if totalFieldBytes > Self.maxTotalFieldBytes {
                throw HTTPError(.badRequest, message: "フィールドの合計サイズ上限を超えています")
            }
            currentFieldData.append(data)
        }
    }

    func partEnded() throws {
        if let handle = currentFile, let path = currentPath, let filename = currentFilename {
            try handle.close()
            let digest = currentHasher?.finalize().map { String(format: "%02x", $0) }.joined() ?? ""
            files.append(
                ReceivedUploadFile(
                    partName: currentPartName, filename: filename,
                    tempPath: path, size: currentSize, sha256: digest
                ))
        } else if currentFilename == nil {
            if fields[currentPartName] == nil, fields.count >= Self.maxFieldCount {
                throw HTTPError(.badRequest, message: "フィールドの数が上限を超えています")
            }
            fields[currentPartName] = String(decoding: currentFieldData, as: UTF8.self)
        }
        currentFile = nil
        currentPath = nil
        currentFilename = nil
        currentHasher = nil
        currentFieldData = Data()
    }

    func finish() throws {
        if currentFile != nil {
            throw MultipartStreamParser.ParserError.malformed
        }
    }
}
