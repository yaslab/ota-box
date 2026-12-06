import Foundation
import SwiftASN1
import X509

/// The information taken out of an `embedded.mobileprovision`
/// (docs/spec.md §5, docs/design/api/api.md).
struct ProvisioningProfile: Sendable {
    /// `adhoc` or `inhouse`.
    let type: String
    let expiresAt: Date
    /// UDIDs in the profile (Ad Hoc only; empty for In-House).
    let provisionedDevices: [String]
    /// Expiry (notAfter) of the first developer certificate.
    let signingCertExpiresAt: Date?
}

/// Parses `embedded.mobileprovision`, a CMS (PKCS#7) signed plist. The
/// signature is deliberately not verified: the values are used for display
/// and expiry notification only, never for a security decision.
///
/// The CMS structure is walked directly with SwiftASN1. swift-certificates
/// was evaluated first (step 4 spike): its CMS types are internal
/// (`@usableFromInline`) and the public `CMS` API only signs and verifies —
/// it does not expose the encapsulated content — so the profile's plist
/// cannot be reached through it. The certificates embedded in the plist
/// (and, as a fallback, in the CMS) are parsed with X509.
enum MobileProvisionParser {
    enum ParseError: Error {
        case notAProfile
        case missingExpirationDate
        /// The profile is a kind that cannot be distributed over the air
        /// ("appstore" or "development"); see `parse`.
        case unsupportedType(String)
    }

    static func parse(_ data: Data) throws -> ProvisioningProfile {
        let plistData = try extractPlistData(from: data)
        let object = try PropertyListSerialization.propertyList(from: plistData, format: nil)
        guard let plist = object as? [String: Any] else { throw ParseError.notAProfile }
        guard let expiration = plist["ExpirationDate"] as? Date else {
            throw ParseError.missingExpirationDate
        }
        let allDevices = plist["ProvisionsAllDevices"] as? Bool ?? false
        let devices = plist["ProvisionedDevices"] as? [String] ?? []
        // Only Ad Hoc and In-House (Enterprise) profiles can be installed
        // from a distribution page (docs/spec.md §5: do not distribute
        // builds that cannot be installed). Everything else is rejected:
        // an App Store profile has no provisioned devices and is not
        // enterprise, and a Development profile additionally carries the
        // get-task-allow entitlement.
        let type: String
        if allDevices {
            type = "inhouse"
        } else if devices.isEmpty {
            throw ParseError.unsupportedType("appstore")
        } else {
            let entitlements = plist["Entitlements"] as? [String: Any]
            if (entitlements?["get-task-allow"] as? Bool) == true {
                throw ParseError.unsupportedType("development")
            }
            type = "adhoc"
        }
        var certExpiry: Date?
        if let certificates = plist["DeveloperCertificates"] as? [Data], let first = certificates.first {
            certExpiry = (try? Certificate(derEncoded: [UInt8](first)))?.notValidAfter
        }
        if certExpiry == nil {
            certExpiry = firstCMSCertificateExpiry(in: data)
        }
        return ProvisioningProfile(
            type: type,
            expiresAt: expiration,
            provisionedDevices: allDevices ? [] : devices,
            signingCertExpiresAt: certExpiry
        )
    }

    /// Returns the plist wrapped in the CMS, or the data itself when it is
    /// already a plain plist.
    static func extractPlistData(from data: Data) throws -> Data {
        let prefix = String(decoding: data.prefix(6), as: UTF8.self)
        if prefix.hasPrefix("<?xml") || prefix.hasPrefix("bplist") {
            return data
        }
        if let extracted = try? extractFromCMS(data) {
            return extracted
        }
        // Fallback: some tooling produces profiles whose plist is visible
        // in the clear. Take the outermost <plist>...</plist> span.
        if let start = data.range(of: Data("<?xml".utf8)),
           let end = data.range(of: Data("</plist>".utf8), options: [], in: start.lowerBound..<data.endIndex) {
            return data[start.lowerBound..<end.upperBound]
        }
        throw ParseError.notAProfile
    }

    private static func extractFromCMS(_ data: Data) throws -> Data {
        let root = try DER.parse([UInt8](data))
        let contentInfo = try children(of: root)
        guard contentInfo.count == 2 else { throw ParseError.notAProfile }
        let contentType = try ASN1ObjectIdentifier(derEncoded: contentInfo[0])
        guard contentType == [1, 2, 840, 113549, 1, 7, 2] else { throw ParseError.notAProfile }
        let explicit = try children(of: contentInfo[1])
        guard explicit.count == 1 else { throw ParseError.notAProfile }
        let signedData = try children(of: explicit[0])
        // version, digestAlgorithms, encapsulatedContentInfo, ...
        guard signedData.count >= 3 else { throw ParseError.notAProfile }
        let encap = try children(of: signedData[2])
        guard encap.count == 2 else { throw ParseError.notAProfile }
        let eContentType = try ASN1ObjectIdentifier(derEncoded: encap[0])
        guard eContentType == [1, 2, 840, 113549, 1, 7, 1] else { throw ParseError.notAProfile }
        let wrapped = try children(of: encap[1])
        guard wrapped.count == 1, case .primitive(let bytes) = wrapped[0].content else {
            throw ParseError.notAProfile
        }
        return Data(bytes)
    }

    /// notAfter of the first certificate in the CMS certificate set, if any.
    private static func firstCMSCertificateExpiry(in data: Data) -> Date? {
        guard let root = try? DER.parse([UInt8](data)),
              let contentInfo = try? children(of: root), contentInfo.count == 2,
              let explicit = try? children(of: contentInfo[1]), explicit.count == 1,
              let signedData = try? children(of: explicit[0])
        else { return nil }
        for child in signedData.dropFirst(3) {
            guard child.identifier.tagClass == ASN1Identifier.TagClass.contextSpecific,
                  child.identifier.tagNumber == 0,
                  let certNodes = try? children(of: child),
                  let first = certNodes.first
            else { continue }
            var serializer = DER.Serializer()
            guard (try? serializer.serialize(first)) != nil,
                  let certificate = try? Certificate(derEncoded: serializer.serializedBytes)
            else { continue }
            return certificate.notValidAfter
        }
        return nil
    }

    private static func children(of node: ASN1Node) throws -> [ASN1Node] {
        guard case .constructed(let collection) = node.content else {
            throw ParseError.notAProfile
        }
        return Array(collection)
    }
}
