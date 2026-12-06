import Foundation

/// Metadata extracted from an IPA (docs/spec.md §6.1, docs/design/api/api.md).
struct IPAMetadata: Sendable {
    let bundleID: String
    let version: String
    let buildNumber: String
    let displayName: String?
    let minimumOSVersion: String?
    /// Standard PNG (CgBI already converted), if an icon was found.
    let iconPNG: Data?
    let profile: ProvisioningProfile
}

/// Extracts metadata from IPA bytes held in memory. Uploaded builds are
/// far too large for this; the upload path extracts from the file on disk
/// through the same functions, with the archive read from a mapped file.
enum IPAMetadataExtractor {
    enum ExtractError: Error {
        case infoPlistNotFound
        case infoPlistInvalid
        case missingField(String)
        case profileNotFound
        /// The profile exists but cannot be parsed (broken CMS/plist).
        case profileInvalid
        /// The profile is an App Store or Development profile, which
        /// cannot be installed from a distribution page.
        case unsupportedProfileType(String)
        /// An archive entry could not be read (corrupt ZIP).
        case archiveCorrupt
    }

    // Per-entry uncompressed size caps (docs/design/api/api.md).
    static let infoPlistCap = 5 * 1024 * 1024
    static let profileCap = 10 * 1024 * 1024
    static let iconCap = 30 * 1024 * 1024

    static func extract(from zipData: Data) throws -> IPAMetadata {
        let zip = try ZipArchive(data: zipData)
        return try extract(from: zip)
    }

    static func extract(from zip: ZipArchive) throws -> IPAMetadata {
        guard let infoEntry = zip.firstEntry(matching: { name in
            name.hasPrefix("Payload/") && name.hasSuffix(".app/Info.plist")
                && name.dropFirst("Payload/".count).dropLast(".app/Info.plist".count).contains("/") == false
        }) else {
            throw ExtractError.infoPlistNotFound
        }
        let appPrefix = String(infoEntry.name.dropLast("Info.plist".count)) // Payload/<name>.app/
        let infoData: Data
        do {
            infoData = try zip.read(infoEntry, maxSize: infoPlistCap)
        } catch {
            throw ExtractError.archiveCorrupt
        }
        let object = try? PropertyListSerialization.propertyList(from: infoData, format: nil)
        guard let info = object as? [String: Any] else { throw ExtractError.infoPlistInvalid }
        guard let bundleID = info["CFBundleIdentifier"] as? String, !bundleID.isEmpty else {
            throw ExtractError.missingField("CFBundleIdentifier")
        }
        guard let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty else {
            throw ExtractError.missingField("CFBundleShortVersionString")
        }
        guard let build = info["CFBundleVersion"] as? String, !build.isEmpty else {
            throw ExtractError.missingField("CFBundleVersion")
        }

        guard let profileEntry = zip.firstEntry(matching: { $0 == appPrefix + "embedded.mobileprovision" }) else {
            throw ExtractError.profileNotFound
        }
        let profileData: Data
        do {
            profileData = try zip.read(profileEntry, maxSize: profileCap)
        } catch {
            throw ExtractError.archiveCorrupt
        }
        // Every parser failure — the parser's own ParseError as well as
        // the errors PropertyListSerialization throws — becomes an
        // ExtractError here, so the upload path can answer 400 for a
        // broken profile instead of 500.
        let profile: ProvisioningProfile
        do {
            profile = try MobileProvisionParser.parse(profileData)
        } catch let error as MobileProvisionParser.ParseError {
            switch error {
            case .unsupportedType(let kind):
                throw ExtractError.unsupportedProfileType(kind)
            default:
                throw ExtractError.profileInvalid
            }
        } catch {
            throw ExtractError.profileInvalid
        }

        return IPAMetadata(
            bundleID: bundleID,
            version: version,
            buildNumber: build,
            displayName: (info["CFBundleDisplayName"] as? String) ?? (info["CFBundleName"] as? String),
            minimumOSVersion: info["MinimumOSVersion"] as? String,
            iconPNG: extractIcon(zip: zip, info: info, appPrefix: appPrefix),
            profile: profile
        )
    }

    /// Picks the largest PNG among the icon files named in Info.plist
    /// (with @2x/@3x scale variants) directly under the .app directory,
    /// and converts CgBI back to a standard PNG. Assets.car is not parsed;
    /// when no PNG is listed or found, the app has no extracted icon.
    private static func extractIcon(zip: ZipArchive, info: [String: Any], appPrefix: String) -> Data? {
        var baseNames: [String] = []
        func collectIconNames(from dict: [String: Any]) {
            if let primary = dict["CFBundlePrimaryIcon"] as? [String: Any],
               let files = primary["CFBundleIconFiles"] as? [String] {
                baseNames.append(contentsOf: files)
            }
            if let files = dict["CFBundleIconFiles"] as? [String] {
                baseNames.append(contentsOf: files)
            }
        }
        if let icons = info["CFBundleIcons"] as? [String: Any] { collectIconNames(from: icons) }
        if let iconsIpad = info["CFBundleIcons~ipad"] as? [String: Any] { collectIconNames(from: iconsIpad) }
        if let files = info["CFBundleIconFiles"] as? [String] { baseNames.append(contentsOf: files) }
        guard !baseNames.isEmpty else { return nil }

        var candidates = Set<String>()
        for base in baseNames {
            let stem = base.hasSuffix(".png") ? String(base.dropLast(4)) : base
            for suffix in ["", "@2x", "@3x"] {
                candidates.insert(appPrefix + stem + suffix + ".png")
            }
        }
        let matches = zip.entries.filter { candidates.contains($0.name) }
        guard let largest = matches.max(by: { $0.uncompressedSize < $1.uncompressedSize }),
              let iconData = try? zip.read(largest, maxSize: iconCap)
        else { return nil }
        return PNGConverter.convertCgBIToStandard(iconData)
    }
}
