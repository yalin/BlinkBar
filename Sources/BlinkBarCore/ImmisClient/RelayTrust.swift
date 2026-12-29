import CryptoKit
import Foundation
import Security

/// Decides whether a relay's certificate is acceptable.
///
/// Standard validation comes first. Blink's older relays use one self-signed
/// certificate that can never pass it, so exactly that public key is accepted
/// as well. This exception applies to the relay connection only.
struct RelayTrust: Sendable {
    /// SHA-256 of the public key (SPKI), published by roomglance (MIT).
    static let blink = RelayTrust(
        pinnedKey: "661394beadc70ca404e45a3a74a26a3adedd557869e9d10467e154b9ecd5c456"
    )

    let pinnedKey: String

    func accepts(_ trust: SecTrust, host: String) -> Bool {
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
        if SecTrustEvaluateWithError(trust, nil) { return true }
        // Blink's newer relays have ordinary certificates: no exception there.
        if host.hasSuffix(".amazon.dev") { return false }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
            let leaf = chain.first
        else { return false }
        return Self.keyHash(of: leaf) == pinnedKey
    }

    /// Hashes the RSA key in its standard SPKI encoding, as `openssl` does.
    static func keyHash(of certificate: SecCertificate) -> String? {
        guard let key = SecCertificateCopyKey(certificate),
            let attributes = SecKeyCopyAttributes(key) as? [CFString: Any],
            attributes[kSecAttrKeyType] as? String == kSecAttrKeyTypeRSA as String,
            let pkcs1 = SecKeyCopyExternalRepresentation(key, nil) as Data?
        else { return nil }
        let rsaEncryption = Data([
            0x30, 0x0D, 0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00,
        ])
        let spki = der(tag: 0x30, rsaEncryption + der(tag: 0x03, Data([0x00]) + pkcs1))
        return SHA256.hash(data: spki).map { String(format: "%02x", $0) }.joined()
    }

    private static func der(tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 {
            length.append(UInt8(content.count))
        } else {
            var value = content.count
            while value > 0 {
                length.insert(UInt8(value & 0xFF), at: 0)
                value >>= 8
            }
            length.insert(0x80 | UInt8(length.count), at: 0)
        }
        return Data([tag]) + length + content
    }
}
