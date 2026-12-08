import CryptoKit
import Foundation

/// Private Mac-mini/HA-dev broker wire. Nothing here opens a connection or
/// grants authority to an app, a transport proof, or a staged release.
enum DJConnectMacCanaryWire {
    static let marker = "DJConnectProtectedMacCanary"
    static let scope = "macmini-ha-dev-v1"
    static let group = "group.dev.djconnect"
    static let brokerID = "dev.djconnect.mac.runtime-broker"
    static let bodyLimit = 12_288
    enum Failure: Error, Equatable { case invalid, closed, lost }

    /// Signed into the eligible app *before* the static release catalog is
    /// issued. No future workflow run, expiry or key belongs in this pin.
    struct Pin: Codable, Equatable, Sendable {
        let version: Int
        let scope: String
        let installationSHA256: String
        let brokerCertificateSHA1: String
        let brokerCDHash: String

        var valid: Bool {
            version == 1 && scope == DJConnectMacCanaryWire.scope &&
                DJConnectMacCanaryWire.hex(installationSHA256, count: 64) &&
                DJConnectMacCanaryWire.hex(brokerCertificateSHA1, count: 40) &&
                DJConnectMacCanaryWire.hex(brokerCDHash, count: 40)
        }

        var serviceName: String { DJConnectMacCanaryWire.group + ".mac-push-witness-v1" }

        func permits(installation: String) -> Bool {
            valid && DJConnectMacCanaryWire.digest(Data(installation.utf8)) == installationSHA256
        }
    }

    struct Discovery: Codable, Equatable, Sendable {
        let version: Int
        let scope: String
        let installationSHA256: String
        let probeNonce: String

        var valid: Bool {
            version == 1 && scope == DJConnectMacCanaryWire.scope &&
                DJConnectMacCanaryWire.hex(installationSHA256, count: 64) &&
                DJConnectMacCanaryWire.base64(probeNonce, size: 32...32)
        }
    }

    struct Offer: Codable, Equatable, Sendable {
        let version: Int
        let probeNonce: String
        let readyScope: Scope

        func matches(_ sent: Discovery, pin: Pin, installation: String, now: Int64) -> Bool {
            version == 1 && probeNonce == sent.probeNonce && pin.permits(installation: installation) &&
                readyScope.pin == pin && readyScope.permits(installation: installation, now: now)
        }
    }

    struct Scope: Codable, Equatable, Sendable {
        let version: Int
        let scope: String
        let approvalID: String
        let installationSHA256: String
        let operationID: String
        let runID: String
        let runAttempt: String
        let brokerCertificateSHA1: String
        let brokerCDHash: String
        let expiresAtMS: Int64

        var valid: Bool {
            version == 1 && scope == DJConnectMacCanaryWire.scope &&
                [approvalID, operationID].allSatisfy(DJConnectMacCanaryWire.validID) &&
                [runID, runAttempt].allSatisfy({ DJConnectMacCanaryWire.matches($0, "[1-9][0-9]{0,15}") }) &&
                DJConnectMacCanaryWire.hex(installationSHA256, count: 64) &&
                DJConnectMacCanaryWire.hex(brokerCertificateSHA1, count: 40) &&
                DJConnectMacCanaryWire.hex(brokerCDHash, count: 40) && expiresAtMS > 0 &&
                expiresAtMS <= 9_007_199_254_740_991
        }

        var pin: Pin { .init(version: version, scope: scope, installationSHA256: installationSHA256,
                             brokerCertificateSHA1: brokerCertificateSHA1, brokerCDHash: brokerCDHash) }

        func permits(installation: String, now: Int64) -> Bool {
            valid && now > 0 && expiresAtMS > now && expiresAtMS - now <= 600_000 &&
                DJConnectMacCanaryWire.digest(Data(installation.utf8)) == installationSHA256
        }
    }

    enum Phase: String, Codable, Sendable { case preReady = "pre_ready", admitOriginal = "admit_original", sealKey = "seal_key" }
    enum Status: String, Codable, Sendable {
        case ready
        case originalAdmitted = "original_admitted"
        case witnessRecorded = "witness_recorded"
    }

    struct Request: Codable, Equatable, Sendable {
        let version: Int
        let phase: Phase
        let approvalID: String
        let operationID: String
        let probeNonce: String
        let originalB64: String?
        let transcriptSHA256: String?
        let keyID: String?

        var valid: Bool {
            guard version == 1, DJConnectMacCanaryWire.validID(approvalID), DJConnectMacCanaryWire.validID(operationID),
                  DJConnectMacCanaryWire.base64(probeNonce, size: 32...32) else { return false }
            switch phase {
            case .preReady: return originalB64 == nil && transcriptSHA256 == nil && keyID == nil
            case .admitOriginal:
                return originalB64.map { DJConnectMacCanaryWire.base64($0, size: 1...4_096) } == true &&
                    transcriptSHA256.map { DJConnectMacCanaryWire.hex($0, count: 64) } == true && keyID == nil
            case .sealKey:
                return originalB64 == nil && transcriptSHA256.map { DJConnectMacCanaryWire.hex($0, count: 64) } == true &&
                    keyID.map { DJConnectMacCanaryWire.base64($0, size: 32...32) } == true
            }
        }
    }

    struct Ack: Codable, Equatable, Sendable {
        let version: Int
        let status: Status
        let approvalID: String
        let operationID: String
        let probeNonce: String
        let transcriptSHA256: String?
        let expiresAtMS: Int64

        func matches(_ sent: Request, status expected: Status, now: Int64, maxExpiry: Int64) -> Bool {
            version == 1 && status == expected && approvalID == sent.approvalID && operationID == sent.operationID &&
                probeNonce == sent.probeNonce && transcriptSHA256 == sent.transcriptSHA256 &&
                expiresAtMS > now && expiresAtMS <= maxExpiry
        }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= bodyLimit else { throw Failure.invalid }
        return bytes
    }

    static func decode<T: Codable>(_ type: T.Type, _ bytes: Data) throws -> T {
        guard !bytes.isEmpty, bytes.count <= bodyLimit else { throw Failure.invalid }
        let value = try JSONDecoder().decode(type, from: bytes)
        // Reject unknown/duplicated/normalized keys and noncanonical numbers.
        guard try encode(value) == bytes else { throw Failure.invalid }
        return value
    }

    static func digest(_ value: Data) -> String {
        SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined()
    }

    static func validID(_ value: String) -> Bool { matches(value, "[A-Za-z0-9_-]{1,128}") }

    static func hex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func base64(_ value: String, size: ClosedRange<Int>) -> Bool {
        guard value.utf8.count <= 4 * (size.upperBound + 2) / 3,
              let data = Data(base64Encoded: value), size.contains(data.count) else { return false }
        return data.base64EncodedString() == value
    }

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }
}
