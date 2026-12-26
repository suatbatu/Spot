@testable import SamsungFind
import XCTest

/// Listing, locating and ringing SmartTags. All ids and positions are made up.
final class SmartThingsClientTests: XCTestCase {
    private static let devices = "https://client.smartthings.com/devices"
    private static let apps = "https://api.smartthings.com/installedapps"
    private static let execute = apps + "/app-1/execute"

    private let samsung = FakeSamsung()
    private lazy var client = SmartThingsClient(grant: SamsungAccountTests.grant, account: samsung.account)

    override func setUp() {
        samsung.answer(Self.apps, ["items": [
            ["installedAppId": "tv", "ui": ["pluginId": "other"]],
            ["installedAppId": "app-1", "ui": ["pluginId": "com.samsung.android.plugin.fme"]],
        ]])
    }

    private func tag(_ id: String, owner: String, sharedWith: [String] = [], encrypted: Bool = false) -> [String: Any] {
        [
            "deviceId": id, "label": "Name of \(id)", "ocfDeviceType": "x.com.st.d.tag",
            "bleD2D": ["metadata": [
                "onboardedBy": ["saGuid": owner],
                "shareable": ["enabled": !sharedWith.isEmpty, "members": sharedWith.map { ["saGuid": $0] }] as [String: Any],
                "e2eEncryption": ["enabled": encrypted],
            ] as [String: Any]],
        ]
    }

    private func position(_ latitude: Any, _ longitude: Any, at milliseconds: Int) -> [String: Any] {
        ["latitude": latitude, "longitude": longitude, "accuracy": "12.5", "lastUpdateTime": milliseconds]
    }

    private func located(_ id: String, _ positions: [[String: Any]]) -> [String: Any] {
        ["statusCode": 200, "message": ["items": [
            ["deviceId": "someone-elses", "geolocations": [position("1", "1", at: 1_800_000_000_000)]],
            ["deviceId": id, "geolocations": positions],
        ] as [[String: Any]]]]
    }

    func testListsTheAccountsOwnTagsAndThoseSharedWithIt() async throws {
        samsung.answer(Self.devices) { [self] request in
            if request.url.contains("page=2") { return (200, ["items": [tag("t4", owner: "me", encrypted: true)]]) }
            return (200, [
                "items": [tag("t1", owner: "me"), tag("t2", owner: "other"), tag("t3", owner: "other", sharedWith: ["me"]),
                          ["deviceId": "tv", "ocfDeviceType": "oic.d.tv"], NSNull()] as [Any],
                "_links": ["next": ["href": Self.devices + "?page=2"]],
            ] as [String: Any])
        }

        let tags = try await client.tags()

        XCTAssertEqual(tags.map(\.id), ["t1", "t3", "t4"])
        XCTAssertEqual(tags.first?.name, "Name of t1")
        XCTAssertEqual(tags.map(\.isEncrypted), [false, false, true])
        XCTAssertEqual(samsung.requests.last?.headers["Authorization"], "Bearer st-token")
    }

    func testTheTokenIsNotSentToAnotherServerForTheNextPage() async throws {
        samsung.answer(Self.devices, [
            "items": [tag("t1", owner: "me")],
            "_links": ["next": ["href": "https://client.smartthings.com.evil.example/devices"]],
        ] as [String: Any])
        let tags = try await client.tags()
        XCTAssertEqual(tags.count, 1)
        XCTAssertEqual(samsung.requests.last?.address, Self.devices)
    }

    func testTheNewestPositionOfTheTagAskedForIsTheLastOne() async throws {
        samsung.answer(Self.execute, located("t1", [
            position("41.01", "28.97", at: 1000), position("41.02", "28.98", at: 3000), position("41.03", "28.99", at: 2000),
        ]))

        let last = try await client.lastPosition(of: "t1")

        XCTAssertEqual(last, TagPosition(latitude: 41.02, longitude: 28.98, accuracy: 12.5, time: Date(timeIntervalSince1970: 3)))
        let asked = try XCTUnwrap(samsung.requests.last).parameters
        XCTAssertEqual(asked["method"] as? String, "GET")
        XCTAssertEqual(asked["uri"] as? String, "/trackers/geolocation")
        XCTAssertEqual(asked["stDids"] as? String, "t1")
        XCTAssertEqual(asked["requesterToken"] as? String, "st-token")
        XCTAssertTrue(asked["extraUri"] is NSNull)
    }

    func testWhatCannotBeDrawnIsNoPosition() async throws {
        let unusable = [position("ZW5jcnlwdGVk", "ZW5jcnlwdGVk", at: 1000), position("", "", at: 1000), position("0", "0", at: 1000),
                        position("91", "0", at: 1000), position("nan", "1", at: 1000), position("41", "28", at: 0)]
        for answer in [located("t1", unusable), ["statusCode": 200, "message": ["items": [Any]()]],
                       ["statusCode": 200, "message": NSNull()]]
        {
            samsung.answer(Self.execute, answer)
            let last = try await client.lastPosition(of: "t1")
            XCTAssertNil(last)
        }
    }

    func testReadsHistoryBetweenTheTwoTimes() async throws {
        // As text here, and with the other spelling: both are read
        let inner = try JSONSerialization.data(withJSONObject: ["geoLocations": [position(41.0, 28.9, at: 5000), position(41.1, 28.9, at: 6000)]])
        samsung.answer(Self.execute, ["statusCode": 200, "message": String(decoding: inner, as: UTF8.self)] as [String: Any])

        let history = try await client.history(of: "t1", from: Date(timeIntervalSince1970: 4), to: Date(timeIntervalSince1970: 9))

        XCTAssertEqual(history.map(\.latitude), [41.0, 41.1])
        let asked = try XCTUnwrap(samsung.requests.last).parameters
        XCTAssertEqual(asked["uri"] as? String, "/trackerapi")
        XCTAssertEqual(asked["extraUri"] as? String,
                       "/trackers/t1/geolocations?order=asc&isSummary=false&startTime=4000&endTime=9000&limit=500")
    }

    func testAFullPageOfHistoryIsFollowedByTheNext() async throws {
        samsung.answer(Self.execute) { [self] request in
            let second = (request.parameters["extraUri"] as? String)?.contains("startTime=501&") == true
            let times = second ? [900] : Array(1 ... 500)
            return (200, ["statusCode": 200, "message": ["geolocations": times.map { position("41", "28", at: $0) }]] as [String: Any])
        }
        let history = try await client.history(of: "t1", from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 9))
        XCTAssertEqual(history.count, 501)
        XCTAssertEqual(samsung.requests(to: Self.execute).count, 2)
    }

    func testRingsAndStops() async throws {
        samsung.answer(Self.execute, ["statusCode": 200, "message": ""] as [String: Any])
        for (start, command) in [(true, "start"), (false, "stop")] {
            try await client.ring("t1", start: start)
            let asked = try XCTUnwrap(samsung.requests.last).parameters
            XCTAssertEqual(asked["method"] as? String, "PUT")
            XCTAssertEqual(asked["extraUri"] as? String, "/trackers/t1/ring")
            XCTAssertEqual(Data(base64Encoded: asked["encodedBody"] as? String ?? ""), Data("{\"command\":\"\(command)\"}".utf8))
        }
    }

    func testAnInnerRefusalIsAnError() async {
        samsung.answer(Self.execute, ["statusCode": 404, "errorCode": "NotFound"] as [String: Any])
        do {
            try await client.ring("t1", start: true)
            XCTFail("No error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "SmartTag ring: status 404 NotFound")
        }
    }

    func testOneTokenServesUntilItIsAboutToRunOut() async throws {
        samsung.answer(Self.execute, located("t1", []))
        // Side by side, as the app asks
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 4 {
                group.addTask { [client] in _ = try? await client.lastPosition(of: "t1") }
            }
        }
        XCTAssertEqual(samsung.requests(to: Self.execute).count, 4)
        XCTAssertEqual(samsung.requests(to: FakeSamsung.authorize).count, 1)

        samsung.now += 86400 - 5 * 60
        _ = try await client.lastPosition(of: "t1")
        XCTAssertEqual(samsung.requests(to: FakeSamsung.authorize).count, 2)
    }

    func testARefusedTokenIsReplacedOnceInsideAndOutside() async throws {
        for (refusal, minted) in [((401, "" as Any), 2), ((200, ["statusCode": 401] as Any), 3)] {
            var refused = false
            samsung.answer(Self.execute) { [self] _ in
                defer { refused = true }
                return refused ? (200, located("t1", [position("41", "28", at: 1000)])) : refusal
            }
            let last = try await client.lastPosition(of: "t1")
            XCTAssertEqual(last?.latitude, 41)
            XCTAssertEqual(samsung.requests(to: FakeSamsung.authorize).count, minted)
        }
    }

    func testARefusedSignInIsLeftAloneForAWhile() async throws {
        samsung.answer(FakeSamsung.authorize, status: 401, "")
        for _ in 0 ..< 5 {
            do {
                _ = try await client.lastPosition(of: "t1")
                XCTFail("No error")
            } catch {
                XCTAssertEqual((error as? SamsungError)?.kind, .signInRefused)
            }
        }
        XCTAssertEqual(samsung.requests(to: FakeSamsung.authorize).count, 1)

        samsung.answer(FakeSamsung.authorize, ["code": "st-code"])
        samsung.answer(Self.execute, located("t1", []))
        samsung.now += SmartThingsClient.refusedPause
        let last = try await client.lastPosition(of: "t1")
        XCTAssertNil(last)
    }

    func testAnAccountWithoutTheFindAppIsSaidSo() async {
        samsung.answer(Self.apps, ["items": [Any]()])
        do {
            _ = try await client.lastPosition(of: "t1")
            XCTFail("No error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "SmartThings Find is not set up on this Samsung account")
        }
    }

    func testTheTimeZoneIsWrittenAsSamsungDoes() {
        XCTAssertEqual(SmartThingsClient.timeZoneOffset(3 * 3600), "UTC+03:00")
        XCTAssertEqual(SmartThingsClient.timeZoneOffset(-(3 * 3600 + 30 * 60)), "UTC-03:30")
        XCTAssertEqual(SmartThingsClient.timeZoneOffset(0), "UTC+00:00")
    }
}
