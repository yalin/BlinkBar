import Foundation
import Security
import Testing

@testable import BlinkBarCore

/// A throwaway self-signed certificate made for this test. Its key is discarded.
private let certificate = Data(
    base64Encoded: """
        MIIDAzCCAeugAwIBAgIUTkcVU6rX0Olb6FCLUhhpzcTJlQwwDQYJKoZIhvcNAQELBQAwETEPMA0GA1UEAwwGKi5mYW
        tlMB4XDTI2MTIyODE0NDMzOFoXDTI3MDEyNzE0NDMzOFowETEPMA0GA1UEAwwGKi5mYWtlMIIBIjANBgkqhkiG9w0B
        AQEFAAOCAQ8AMIIBCgKCAQEA5KF44CkfTh+8a1tE0Po01OKcT6mWnaia+hd+HvcHkRPhcsNEFxGv1056b77GRhUUVA
        YRWuWJtPeIvZbXy5GamN3/sRO96oCGjxnt4+hdAMJsFu6QRb4O3kspP8YNhHouPSXksI0bvnQr3Vy0sDzi08B3M/dF
        SjO11YLQ/5tAae8KuZ8iMBZXZC15TD8YdAwfhru2gERipRFxruuSx2U5pteQdGsoMz97y6f4ApkFnvJ+1+t4Xw95sK
        9B3kEYttYAwS73LfS8DLzcRO2M46KGUHkZ6d93BPF5nXFCZ9mqT1lYCyy7H4RyoV6hd326vFsg6ZLhQMpTUYO530sH
        xSyakwIDAQABo1MwUTAdBgNVHQ4EFgQUXYUG2/ddVf+u6IUWMknD8SeEbsYwHwYDVR0jBBgwFoAUXYUG2/ddVf+u6I
        UWMknD8SeEbsYwDwYDVR0TAQH/BAUwAwEB/zANBgkqhkiG9w0BAQsFAAOCAQEAE4dDp6kbeW2BAMkBUIb0NUGZUiZ6
        dnQaeWxw1s/O1DKiooSyHm6RYB7yPTrGNpcBVpmUj6GOIotmfV7v3ctxMaJxavUZ2ndH3DxSaQhRVUEvvGoaird6zV
        hpReTCaXoXVELAd+9+W17jXPvFyj2vSMJP9xCjehlHjwly4ctZNgy/ePhLv4BIZCj9L6zUue4r9u2W1/El5bjsaRqN
        NGDk7C0I+zVI/k3ThjcQzwfVVvNOE5T1OyhRzN8QS6DpykraV2axDQ/JvD83n6mp9V8ezbh7MY4rWWZwjBBYYQUFr1
        D875CrYviJc0JQDxsq10zWqVFxJjZUKI0pPqEprkYCjQ==
        """,
    options: .ignoreUnknownCharacters
)!

/// From: openssl x509 -pubkey | openssl pkey -pubin -outform DER | shasum -a 256
private let keyHash = "e0fda4c2d1c95ddb7d9d164258a2be00f65e5284402f8b72fe021016706e61f0"

@Suite struct RelayTrustTests {
    private func trust() throws -> SecTrust {
        let certificate = try #require(SecCertificateCreateWithData(nil, certificate as CFData))
        var trust: SecTrust?
        SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust)
        return try #require(trust)
    }

    @Test func hashesTheKeyLikeOpenSSL() throws {
        let certificate = try #require(SecCertificateCreateWithData(nil, certificate as CFData))
        #expect(RelayTrust.keyHash(of: certificate) == keyHash)
    }

    @Test func acceptsOnlyThePinnedKey() throws {
        #expect(RelayTrust(pinnedKey: keyHash).accepts(try trust(), host: "192.0.2.1"))
        #expect(!RelayTrust.blink.accepts(try trust(), host: "192.0.2.1"))
    }

    @Test func newRelaysGetNoException() throws {
        let host = "a.prod.rms.blink.amazon.dev"
        #expect(!RelayTrust(pinnedKey: keyHash).accepts(try trust(), host: host))
    }
}
