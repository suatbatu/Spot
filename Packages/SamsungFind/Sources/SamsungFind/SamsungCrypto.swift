import CommonCrypto
import CryptoKit
import Foundation
import Security

/// The encryption of Samsung's sign-in. Every algorithm here is Samsung's protocol, ECB included,
/// not a choice made by this package.
enum SamsungCrypto {
    enum Failure: Error {
        case failed
    }

    static func randomBytes(_ count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Failure.failed }
        return bytes
    }

    static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// PBKDF2 with HMAC-SHA256, 16 bytes.
    static func derivedKey(password: String, salt: Data, iterations: Int) throws -> Data {
        var key = Data(count: 16)
        let status = key.withUnsafeMutableBytes { out in
            salt.withUnsafeBytes { salt in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count,
                    salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                    out.bindMemory(to: UInt8.self).baseAddress, 16
                )
            }
        }
        guard status == kCCSuccess else { throw Failure.failed }
        return key
    }

    /// AES with PKCS#7 padding: CBC with an `iv`, ECB without one.
    static func aes(_ operation: Int, _ input: Data, key: Data, iv: Data? = nil) throws -> Data {
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let capacity = output.count
        var written = 0
        let options = CCOptions(kCCOptionPKCS7Padding | (iv == nil ? kCCOptionECBMode : 0))
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { input in
                key.withUnsafeBytes { key in
                    (iv ?? Data(count: kCCBlockSizeAES128)).withUnsafeBytes { iv in
                        CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), options,
                                key.baseAddress, key.count, iv.baseAddress,
                                input.baseAddress, input.count, out.baseAddress, capacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.failed }
        return output.prefix(written)
    }

    /// One field of the sign-in callback: hex of AES-ECB, under the first 16 bytes of `key`.
    static func decryptCallbackValue(_ hex: String?, key: String) throws -> String {
        guard let hex, let input = Data(hex: hex), !input.isEmpty else { throw Failure.failed }
        var keyBytes = Data(key.utf8.prefix(16))
        keyBytes.append(Data(count: 16 - keyBytes.count))
        guard let text = try String(data: aes(kCCDecrypt, input, key: keyBytes), encoding: .utf8) else {
            throw Failure.failed
        }
        return text
    }

    /// RSA with PKCS#1 v1.5 padding, for a public key as Samsung sends it (X.509, in base64).
    static func rsaEncrypt(_ data: Data, publicKey base64: String) throws -> Data {
        guard let x509 = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let pkcs1 = rsaKeyInside(x509)
        else { throw Failure.failed }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, nil),
              let encrypted = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, data as CFData, nil)
        else { throw Failure.failed }
        return encrypted as Data
    }

    /// The PKCS#1 key, which is what `SecKey` takes, out of its X.509 wrapping:
    /// `SEQUENCE { SEQUENCE { algorithm }, BIT STRING { 0, key } }`.
    static func rsaKeyInside(_ x509: Data) -> Data? {
        guard let outer = derContent(Array(x509), tag: 0x30, at: 0),
              let algorithm = derContent(outer.content, tag: 0x30, at: 0),
              let key = derContent(outer.content, tag: 0x03, at: algorithm.next),
              key.content.first == 0
        else { return nil }
        return Data(key.content.dropFirst())
    }

    private static func derContent(_ bytes: [UInt8], tag: UInt8, at start: Int) -> (content: [UInt8], next: Int)? {
        guard start + 2 <= bytes.count, bytes[start] == tag else { return nil }
        var length = Int(bytes[start + 1])
        var from = start + 2
        if length > 0x80 {
            let count = length - 0x80
            guard count <= 4, from + count <= bytes.count else { return nil }
            length = bytes[from ..< from + count].reduce(0) { $0 << 8 | Int($1) }
            from += count
        }
        guard length >= 0, from + length <= bytes.count else { return nil }
        return (Array(bytes[from ..< from + length]), from + length)
    }
}

extension Data {
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[index ... index + 1], as: UTF8.self), radix: 16) else {
                return nil
            }
            bytes.append(byte)
        }
        self.init(bytes)
    }

    var hexText: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
