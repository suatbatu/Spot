import CommonCrypto
import Foundation

/// Samsung Account sign-in, and the SmartThings token it can mint.
///
/// Samsung has no public API for this. The person signs in on Samsung's own page, in the system's
/// sign-in browser, so the password never passes through the app. Samsung hands the result to an
/// `ms-app://` address meant for its Windows app, which `ASWebAuthenticationSession` catches.
/// Exchanging it gives a long-lived grant, and the grant mints a SmartThings token whenever one
/// is needed.
public struct SamsungAccount: Sendable {
    /// The scheme of the address a sign-in ends at.
    public static let callbackScheme = "ms-app"

    static let entryPointURL = "https://account.samsung.com/accounts/ANDROIDSDK/getEntryPoint"
    static let redirectURI = "ms-app://s-1-15-2-4027708247-2189610-1983755848-2937435718-"
        + "1578786913-2158692839-1974417358"
    static let authClientID = "yfrtglt53o"
    static let smartThingsClientID = "6iado3s6jc"
    static let smartThingsScope = "iot.client"
    /// A sign-in link has to be completed within this time.
    static let pendingMaxAge: TimeInterval = 15 * 60

    /// The secrets of a sign-in link, kept until its callback arrives.
    public struct Pending: Sendable {
        let state: String
        let codeVerifier: String
        /// Worth keeping: with it, Samsung sees the next sign-in as this same device.
        public let deviceID: String
        let createdAt: Date
    }

    /// The long-lived authorization of one account. As good as its password: keep it in Keychain.
    public struct Grant: Codable, Equatable, Sendable {
        let authServer: String
        let userAuthToken: String
        let userID: String
        /// The e-mail address or phone number the account signs in with.
        public let loginID: String
        let deviceID: String
    }

    struct Token {
        let accessToken: String
        let expiresAt: Date
    }

    let http: any SamsungHTTP
    let now: @Sendable () -> Date

    public init() {
        self.init(http: URLSessionHTTP(), now: { Date() })
    }

    init(http: any SamsungHTTP, now: @escaping @Sendable () -> Date) {
        self.http = http
        self.now = now
    }

    // MARK: - Signing in

    /// Makes a sign-in link, to be opened in a browser.
    public func startSignIn(locale: Locale = .current, deviceID: String? = nil) async throws -> (url: URL, pending: Pending) {
        let step = "getEntryPoint"
        let entry = try await json(step, HTTPRequest(url: Self.entryPointURL))
        guard let iterations = entry["chkDoNum"].number, (1 ... 100_000).contains(iterations),
              let publicKey = entry["pkiPublicKey"].text,
              let signInURI = entry["signInURI"].text, signInURI.hasPrefix("https://")
        else { throw SamsungError(.unexpected, "\(step): unexpected response") }

        do {
            let pending = try Pending(
                state: SamsungCrypto.base64URL(SamsungCrypto.randomBytes(15)),
                codeVerifier: SamsungCrypto.base64URL(SamsungCrypto.randomBytes(32)),
                deviceID: deviceID ?? SamsungCrypto.randomBytes(16).hexText,
                createdAt: now()
            )
            let svcParam = try Self.encryptedParameters(
                Self.signInParameters(pending, country: locale.region?.identifier.lowercased() ?? "us"),
                checkNumber: Int(iterations), publicKey: publicKey
            )
            let query = formEncoded([("locale", locale.identifier(.bcp47)), ("svcParam", svcParam), ("mode", "C")])
            guard let url = URL(string: signInURI + "?" + query) else { throw SamsungCrypto.Failure.failed }
            return (url, pending)
        } catch {
            throw SamsungError(.unexpected, "\(step): could not make a sign-in link")
        }
    }

    private static func signInParameters(_ pending: Pending, country: String) -> [String: Any] {
        [
            "clientId": authClientID,
            "code_challenge": codeChallenge(pending.codeVerifier),
            "code_challenge_method": "S256",
            "competitorDeviceYNFlag": "Y",
            "countryCode": country,
            "deviceInfo": "Google|com.android.chrome",
            "deviceModelID": "Pixel 8 Pro",
            "deviceName": "Google Pixel 8 Pro",
            "deviceOSVersion": "35",
            "devicePhysicalAddressText": "ANID:\(pending.deviceID)",
            "deviceType": "APP",
            "deviceUniqueID": pending.deviceID,
            "redirect_uri": redirectURI,
            "replaceableClientConnectYN": "N",
            "replaceableClientId": "",
            "replaceableDevicePhysicalAddressText": "",
            "responseEncryptionType": "1",
            "responseEncryptionYNFlag": "Y",
            "scope": "",
            "state": pending.state,
            "svcIptLgnID": "",
            "iosYNFlag": "Y",
        ]
    }

    /// AES for the parameters, RSA for the AES key.
    private static func encryptedParameters(_ parameters: [String: Any], checkNumber: Int, publicKey: String) throws -> String {
        let password = SamsungCrypto.sha256(Data(String(checkNumber).utf8)).base64EncodedString()
        let key = try SamsungCrypto.derivedKey(
            password: password, salt: SamsungCrypto.randomBytes(16), iterations: checkNumber
        )
        let iv = try SamsungCrypto.randomBytes(16)
        let envelope: [String: Any] = try [
            "chkDoNum": String(checkNumber),
            "svcEncParam": SamsungCrypto.aes(kCCEncrypt, jsonData(parameters), key: key, iv: iv).base64EncodedString(),
            "svcEncKY": SamsungCrypto.rsaEncrypt(Data(key.base64EncodedString().utf8), publicKey: publicKey)
                .base64EncodedString(),
            "svcEncIV": iv.hexText,
        ]
        return try jsonData(envelope).base64EncodedString()
    }

    /// Exchanges the address Samsung redirected to for a grant.
    public func completeSignIn(_ pending: Pending, callback: URL) async throws -> Grant {
        let age = now().timeIntervalSince(pending.createdAt)
        guard age > -60, age <= Self.pendingMaxAge else {
            throw SamsungError(.notThisSignIn, "The sign-in link has expired")
        }
        let answer = try Self.callbackFields(callback.absoluteString)
        let authServer, code, loginID: String
        do {
            let responseKey = try SamsungCrypto.decryptCallbackValue(answer["state"], key: pending.state)
            authServer = try SamsungCrypto.decryptCallbackValue(answer["auth_server_url"], key: responseKey)
            code = try SamsungCrypto.decryptCallbackValue(answer["code"], key: responseKey)
            loginID = try SamsungCrypto.decryptCallbackValue(answer["retValue"], key: responseKey)
        } catch {
            throw SamsungError(.notThisSignIn, "The answer does not belong to this sign-in")
        }
        let server = try Self.trustedAuthServer(authServer)

        let step = "Samsung sign-in"
        let data = try await post(step, server + "/auth/oauth2/authenticate", [
            ("grant_type", "authorization_code"),
            ("serviceType", "M"),
            ("client_id", Self.authClientID),
            ("code", code),
            ("code_verifier", pending.codeVerifier),
            ("username", loginID),
            ("physical_address_text", pending.deviceID),
        ])
        guard let token = data["userauth_token"].text ?? data["userAuthToken"].text,
              let userID = data["userId"].text ?? data["user_id"].text
        else { throw SamsungError(.unexpected, "\(step): no account token in the response") }
        return Grant(authServer: server, userAuthToken: token, userID: userID, loginID: loginID, deviceID: pending.deviceID)
    }

    private static func callbackFields(_ callback: String) throws -> [String: String] {
        let separators = CharacterSet(charactersIn: "/?#&")
        guard callback.lowercased().hasPrefix(redirectURI) else {
            throw SamsungError(.notThisSignIn, "Not a Samsung sign-in answer")
        }
        let rest = callback.dropFirst(redirectURI.count)
        guard rest.unicodeScalars.first.map(separators.contains) ?? true else {
            throw SamsungError(.notThisSignIn, "Not a Samsung sign-in answer")
        }
        var fields = [String: String]()
        for part in String(rest).components(separatedBy: separators) {
            guard let equals = part.firstIndex(of: "="), equals != part.startIndex else { continue }
            fields[String(part[..<equals])] = String(part[part.index(after: equals)...]).removingPercentEncoding
        }
        return fields
    }

    /// The authentication server Samsung named, as an https address, refusing anything that is not
    /// Samsung's: the grant is sent there. European accounts get a bare host
    /// (`eu-auth2.samsungosp.com`).
    static func trustedAuthServer(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = URLComponents(string: text.contains("://") ? text : "https://" + text)
        let host = address?.host?.lowercased() ?? ""
        let isSamsungs = ["account.samsung.com", "samsungosp.com"].contains { host == $0 || host.hasSuffix("." + $0) }
        guard let address, address.scheme?.lowercased() == "https", isSamsungs,
              address.user == nil, address.password == nil,
              address.port == nil || address.port == 443,
              address.path.isEmpty || address.path == "/", address.query == nil, address.fragment == nil
        else { throw SamsungError(.unexpected, "Not a Samsung server: \(host)") }
        return "https://" + host
    }

    // MARK: - The SmartThings token

    func mintToken(_ grant: Grant) async throws -> Token {
        let server = try Self.trustedAuthServer(grant.authServer)
        let verifier: String
        do {
            verifier = try SamsungCrypto.base64URL(SamsungCrypto.randomBytes(32))
        } catch {
            throw SamsungError(.unexpected, "No random numbers")
        }
        var query = [
            ("response_type", "code"),
            ("client_id", Self.smartThingsClientID),
            ("scope", Self.smartThingsScope),
            ("code_challenge", Self.codeChallenge(verifier)),
            ("code_challenge_method", "S256"),
            ("userauth_token", grant.userAuthToken),
            ("serviceType", "M"),
            ("childAccountSupported", "Y"),
            ("physical_address_text", grant.deviceID),
            ("login_id", grant.loginID),
        ]
        let step = "SmartThings authorization"
        let authorize = server + "/auth/oauth2/v2/authorize?"
        var data = try await json(step, HTTPRequest(url: authorize + formEncoded(query)))
        if data["code"].text == nil, data["privacyAccepted"].text == "N" {
            query.removeLast()
            data = try await json(step, HTTPRequest(url: authorize + formEncoded(query)))
        }
        guard let code = data["code"].text else {
            throw SamsungError(.signInRefused, "\(step): Samsung did not issue a code")
        }

        let token = try await post("SmartThings token", server + "/auth/oauth2/token", [
            ("grant_type", "authorization_code"),
            ("client_id", Self.smartThingsClientID),
            ("code", code),
            ("code_verifier", verifier),
            ("physical_address_text", grant.deviceID),
        ])
        guard let access = token["access_token"].text else {
            throw SamsungError(.unexpected, "SmartThings token: none in the response")
        }
        let lifetime = token["access_token_expires_in"].number ?? token["expires_in"].number ?? 3600
        return Token(accessToken: access, expiresAt: now().addingTimeInterval(lifetime))
    }

    private static func codeChallenge(_ verifier: String) -> String {
        SamsungCrypto.base64URL(SamsungCrypto.sha256(Data(verifier.utf8)))
    }

    // MARK: - Requests

    private func post(_ step: String, _ url: String, _ form: [(String, String)]) async throws -> JSON {
        try await json(step, HTTPRequest(
            method: "POST", url: url, headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: Data(formEncoded(form).utf8)
        ))
    }

    private func json(_ step: String, _ request: HTTPRequest) async throws -> JSON {
        let response = try await http.checked(request, step: step)
        switch response.status {
        case 200:
            break
        case 400, 401, 403:
            throw SamsungError(.signInRefused, "\(step): HTTP \(response.status)")
        default:
            throw SamsungError(.unexpected, "\(step): HTTP \(response.status)")
        }
        guard let json = JSON(object: response.body) else {
            throw SamsungError(.unexpected, "\(step): not JSON")
        }
        return json
    }
}

extension SamsungHTTP {
    /// A response of any status but a busy server's, which is a connection problem like no answer.
    func checked(_ request: HTTPRequest, step: String) async throws -> HTTPResponse {
        let response: HTTPResponse
        do {
            response = try await send(request)
        } catch let error as URLError {
            // By its number alone: the error itself holds the address, and with it a token
            throw SamsungError(.connection, "\(step): network error \(error.code.rawValue)")
        } catch {
            throw SamsungError(.connection, "\(step): no answer")
        }
        if response.status == 429 || response.status >= 500 {
            throw SamsungError(.connection, "\(step): HTTP \(response.status)")
        }
        return response
    }
}
