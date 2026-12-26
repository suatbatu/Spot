@testable import SamsungFind
import XCTest

/// The sign-in, with `FakeSamsung` undoing the encryption from the other end.
final class SamsungAccountTests: XCTestCase {
    private let samsung = FakeSamsung()

    static let grant = SamsungAccount.Grant(authServer: FakeSamsung.auth, userAuthToken: "master", userID: "me",
                                            loginID: "me@example.com", deviceID: "device-1")

    private func kind(of call: () async throws -> some Any) async -> SamsungError.Kind? {
        do {
            _ = try await call()
            return nil
        } catch {
            return (error as? SamsungError)?.kind
        }
    }

    func testSamsungCanReadTheSignInLink() async throws {
        let (url, pending) = try await samsung.account.startSignIn(locale: Locale(identifier: "tr_TR"))

        XCTAssertTrue(url.absoluteString.hasPrefix("https://account.samsung.com/accounts/ANDROIDSDK/signInGate?locale=tr"))
        XCTAssertTrue(url.absoluteString.hasSuffix("&mode=C"))
        let asked = try samsung.openParameters(url)
        XCTAssertEqual(asked["clientId"] as? String, "yfrtglt53o")
        XCTAssertEqual(asked["redirect_uri"] as? String, SamsungAccount.redirectURI)
        XCTAssertEqual(asked["countryCode"] as? String, "tr")
        XCTAssertEqual(asked["state"] as? String, pending.state)
        XCTAssertEqual(pending.state.count, 20)
        XCTAssertEqual(pending.codeVerifier.count, 43)
        XCTAssertEqual(asked["devicePhysicalAddressText"] as? String, "ANID:" + pending.deviceID)
        XCTAssertEqual(asked["code_challenge"] as? String,
                       SamsungCrypto.base64URL(SamsungCrypto.sha256(Data(pending.codeVerifier.utf8))))
        XCTAssertEqual(asked.count, 22)
    }

    func testALaterSignInIsTheSameDevice() async throws {
        let pending = try await samsung.account.startSignIn(deviceID: "known").pending
        XCTAssertEqual(pending.deviceID, "known")
    }

    func testTheAnswerBecomesAGrant() async throws {
        let pending = try await samsung.account.startSignIn().pending
        samsung.answer(FakeSamsung.authenticate, ["userauth_token": "master", "userId": "me"])

        // European accounts are named by a bare host
        let grant = try await samsung.account.completeSignIn(
            pending, callback: FakeSamsung.callback(state: pending.state, authServer: "eu-auth2.samsungosp.com")
        )

        let form = try XCTUnwrap(samsung.requests.last).form
        XCTAssertEqual(form["code"], "code-1")
        XCTAssertEqual(form["code_verifier"], pending.codeVerifier)
        XCTAssertEqual(form["username"], "me@example.com")
        XCTAssertEqual(grant.loginID, "me@example.com")
        let stored = try JSONDecoder().decode(SamsungAccount.Grant.self, from: JSONEncoder().encode(grant))
        XCTAssertEqual(stored, SamsungAccount.Grant(authServer: FakeSamsung.auth, userAuthToken: "master", userID: "me",
                                                    loginID: "me@example.com", deviceID: pending.deviceID))
    }

    func testAnAnswerToAnotherSignInIsRefusedWithoutAskingSamsung() async throws {
        let account = samsung.account
        let pending = try await account.startSignIn().pending
        let before = samsung.requests.count
        let answers = try [
            FakeSamsung.callback(state: "another-state-000000", authServer: FakeSamsung.auth),
            XCTUnwrap(URL(string: SamsungAccount.redirectURI)),
            XCTUnwrap(URL(string: SamsungAccount.redirectURI + "?state=zz&code=1")),
            XCTUnwrap(URL(string: SamsungAccount.redirectURI + "0?state=00&code=1")),
            XCTUnwrap(URL(string: "https://example.com/?code=1")),
        ]
        for answer in answers {
            let kind = await kind { try await account.completeSignIn(pending, callback: answer) }
            XCTAssertEqual(kind, .notThisSignIn, answer.absoluteString)
        }
        XCTAssertEqual(samsung.requests.count, before)
    }

    func testALinkLeftLyingIsNoLongerGood() async throws {
        let account = samsung.account
        let pending = try await account.startSignIn().pending
        let answer = try FakeSamsung.callback(state: pending.state, authServer: FakeSamsung.auth)
        samsung.now += SamsungAccount.pendingMaxAge + 1
        let kind = await kind { try await account.completeSignIn(pending, callback: answer) }
        XCTAssertEqual(kind, .notThisSignIn)
    }

    func testTheGrantIsOnlyEverSentToSamsung() throws {
        XCTAssertEqual(try SamsungAccount.trustedAuthServer("https://account.samsung.com/"), "https://account.samsung.com")
        XCTAssertEqual(try SamsungAccount.trustedAuthServer("us-auth2.samsungosp.com"), "https://us-auth2.samsungosp.com")
        for other in ["", "http://account.samsung.com", "samsungosp.com.evil.example", "evilsamsungosp.com",
                      "https://me@account.samsung.com", "https://account.samsung.com:8443",
                      "https://account.samsung.com/path", "https://account.samsung.com?x=1", "not a host"]
        {
            XCTAssertThrowsError(try SamsungAccount.trustedAuthServer(other), other)
        }
    }

    func testTheGrantMintsAToken() async throws {
        let token = try await samsung.account.mintToken(Self.grant)

        XCTAssertEqual(token.accessToken, "st-token")
        XCTAssertEqual(token.expiresAt, FakeSamsung.start + 86400)
        let asked = try XCTUnwrap(samsung.requests(to: FakeSamsung.authorize).first).query
        XCTAssertEqual(asked["userauth_token"], "master")
        XCTAssertEqual(asked["client_id"], "6iado3s6jc")
        XCTAssertEqual(asked["login_id"], "me@example.com")
        let exchanged = try XCTUnwrap(samsung.requests.last).form
        XCTAssertEqual(exchanged["code"], "st-code")
        XCTAssertEqual(asked["code_challenge"],
                       try SamsungCrypto.base64URL(SamsungCrypto.sha256(Data(XCTUnwrap(exchanged["code_verifier"]).utf8))))
    }

    func testAnAccountThatHasNotAcceptedThePolicyIsAskedWithoutItsName() async throws {
        samsung.answer(FakeSamsung.authorize) { request in
            request.query["login_id"] != nil ? (200, ["code": NSNull(), "privacyAccepted": "N"] as [String: Any])
                : (200, ["code": "second"])
        }
        _ = try await samsung.account.mintToken(Self.grant)
        XCTAssertEqual(samsung.requests(to: FakeSamsung.authorize).count, 2)
        XCTAssertEqual(samsung.requests.last?.form["code"], "second")
    }

    func testARefusalAndABusyServerAreToldApart() async {
        for (status, body, expected) in [(401, "", SamsungError.Kind.signInRefused), (503, "", .connection), (200, "<html>", .unexpected)] {
            samsung.answer(FakeSamsung.authorize, status: status, body)
            let kind = await kind { try await samsung.account.mintToken(Self.grant) }
            XCTAssertEqual(kind, expected)
        }
    }

    func testAnErrorNeverRepeatsTheAddressWithItsToken() async {
        samsung.answer(FakeSamsung.authorize) { request in
            throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: request.url])
        }
        do {
            _ = try await samsung.account.mintToken(Self.grant)
            XCTFail("No error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "SmartThings authorization: network error -1001")
        }
    }

    /// RFC 7914 section 11 gives these for PBKDF2-HMAC-SHA256, of which the first 16 bytes are used.
    func testTheKeyDerivationIsPBKDF2() throws {
        XCTAssertEqual(try SamsungCrypto.derivedKey(password: "passwd", salt: Data("salt".utf8), iterations: 1).hexText,
                       "55ac046e56e3089fec1691c22544b605")
        XCTAssertEqual(try SamsungCrypto.derivedKey(password: "Password", salt: Data("NaCl".utf8), iterations: 80000).hexText,
                       "4ddcd8f60b98be21830cee5ef22701f9")
    }
}
