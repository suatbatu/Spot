import CommonCrypto
import Foundation
import Security
@testable import SamsungFind

/// Samsung's side of the protocol, in memory: canned answers by address, a record of what was
/// asked, and the encryption done from the other end.
final class FakeSamsung: SamsungHTTP, @unchecked Sendable {
    typealias Answer = (HTTPRequest) throws -> (Int, Any)

    static let auth = "https://eu-auth2.samsungosp.com"
    static let start = Date(timeIntervalSince1970: 1_800_000_000)
    static let authorize = auth + "/auth/oauth2/v2/authorize"
    static let authenticate = auth + "/auth/oauth2/authenticate"

    let privateKey: SecKey
    private let lock = NSLock()
    private var answers = [String: Answer]()
    private var asked = [HTTPRequest]()
    private var time = start

    var now: Date {
        get { lock.withLock { time } }
        set { lock.withLock { time = newValue } }
    }

    var requests: [HTTPRequest] {
        lock.withLock { asked }
    }

    var account: SamsungAccount {
        SamsungAccount(http: self, now: { self.now })
    }

    init() {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
        privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, nil)!
        let pkcs1 = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(privateKey)!, nil)! as Data
        answer(SamsungAccount.entryPointURL, [
            "chkDoNum": 3,
            "pkiPublicKey": Self.x509(pkcs1).base64EncodedString(),
            "signInURI": "https://account.samsung.com/accounts/ANDROIDSDK/signInGate",
        ] as [String: Any])
        answer(Self.authorize, ["code": "st-code"])
        answer(Self.auth + "/auth/oauth2/token", ["access_token": "st-token", "access_token_expires_in": "86400"])
    }

    func answer(_ address: String, status: Int = 200, _ body: Any) {
        answer(address) { _ in (status, body) }
    }

    func answer(_ address: String, _ answer: @escaping Answer) {
        lock.withLock { answers[address] = answer }
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let answer = lock.withLock {
            asked.append(request)
            return answers[request.address]
        }
        guard let answer else { return HTTPResponse(status: 404, body: Data("{}".utf8)) }
        let (status, body) = try answer(request)
        if let text = body as? String { return HTTPResponse(status: status, body: Data(text.utf8)) }
        return try HTTPResponse(status: status, body: JSONSerialization.data(withJSONObject: body))
    }

    func requests(to address: String) -> [HTTPRequest] {
        requests.filter { $0.address == address }
    }

    // MARK: - The encryption, from Samsung's end

    /// Opens the sign-in address as Samsung's page does, with the private key.
    func openParameters(_ url: URL) throws -> [String: Any] {
        let encoded = HTTPRequest(url: url.absoluteString).query["svcParam"]!
        let envelope = try JSONSerialization.jsonObject(with: Data(base64Encoded: encoded)!) as! [String: String]
        let wrapped = SecKeyCreateDecryptedData(
            privateKey, .rsaEncryptionPKCS1, Data(base64Encoded: envelope["svcEncKY"]!)! as CFData, nil
        )! as Data
        let key = Data(base64Encoded: wrapped)!
        let plain = try SamsungCrypto.aes(kCCDecrypt, Data(base64Encoded: envelope["svcEncParam"]!)!,
                                          key: key, iv: Data(hex: envelope["svcEncIV"]!)!)
        return try JSONSerialization.jsonObject(with: plain) as! [String: Any]
    }

    /// The address Samsung sends the browser to at the end of a sign-in.
    static func callback(state: String, authServer: String) throws -> URL {
        let key = "answer-key-0123456789"
        return try URL(string: SamsungAccount.redirectURI + "?state=" + ecb(key, state)
            + "&auth_server_url=" + ecb(authServer, key)
            + "&code=" + ecb("code-1", key)
            + "&retValue=" + ecb("me@example.com", key))!
    }

    private static func ecb(_ value: String, _ key: String) throws -> String {
        try SamsungCrypto.aes(kCCEncrypt, Data(value.utf8), key: Data(key.utf8.prefix(16))).hexText.uppercased()
    }

    /// Wraps a PKCS#1 key the way Samsung sends it.
    static func x509(_ pkcs1: Data) -> Data {
        func der(_ tag: UInt8, _ content: Data) -> Data {
            let size = content.count
            let length: [UInt8] = size < 0x80 ? [UInt8(size)]
                : size < 0x100 ? [0x81, UInt8(size)] : [0x82, UInt8(size >> 8), UInt8(size & 0xFF)]
            return Data([tag] + length) + content
        }
        let rsa = Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00])
        return der(0x30, der(0x30, rsa) + der(0x03, Data([0]) + pkcs1))
    }
}

extension HTTPRequest {
    var address: String {
        url.components(separatedBy: "?")[0]
    }

    var query: [String: String] {
        Self.fields(String(url.drop { $0 != "?" }.dropFirst()))
    }

    var form: [String: String] {
        Self.fields(String(decoding: body ?? Data(), as: UTF8.self))
    }

    /// What an execute call asked the Find app to do.
    var parameters: [String: Any] {
        let whole = try? JSONSerialization.jsonObject(with: body ?? Data()) as? [String: Any]
        return whole?["parameters"] as? [String: Any] ?? [:]
    }

    private static func fields(_ encoded: String) -> [String: String] {
        var fields = [String: String]()
        for part in encoded.split(separator: "&") {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            fields[String(pair[0])] = String(pair[1]).removingPercentEncoding
        }
        return fields
    }
}
