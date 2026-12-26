import Foundation

/// A SmartTag as the account's device list describes it.
public struct SmartTag: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    /// End-to-end encryption is on: its positions arrive encrypted with a PIN this app does not
    /// have, so it can be rung but not located.
    public let isEncrypted: Bool

    public init(id: String, name: String, isEncrypted: Bool) {
        self.id = id
        self.name = name
        self.isEncrypted = isEncrypted
    }
}

/// Where a SmartTag was, and when.
public struct TagPosition: Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    /// In metres; 0 when Samsung did not say.
    public let accuracy: Double
    public let time: Date
}

/// SmartTags through the SmartThings API, as the Samsung Find screen of the SmartThings app reads
/// them: the account's device list for the tags themselves, and the "Find" app installed on the
/// account, which answers for their positions and passes on a ring request.
///
/// Not Samsung's website, which on some accounts no longer lists the tags.
public actor SmartThingsClient {
    private static let appVersion = "1.8.21.28"
    private static let deviceModel = "Google Pixel 8 Pro"
    private static let userAgent = "Android/OneApp/\(appVersion)/Main (\(deviceModel); Android 14/14) SmartKit/4.423.1"
    private static let devicesURL = "https://client.smartthings.com/devices"
        + "?includeAllowedActions=true&includeMfuLocations=true&includeUserDevices=false"
        + "&excludeLocationDevices=false&includeGroups=true&includeHidden=true&exclusiveToHidden=false"
    private static let installedAppsURL = "https://api.smartthings.com/installedapps"
    private static let tagType = "x.com.st.d.tag"
    private static let findPlugin = "com.samsung.android.plugin.fme"
    /// The most positions Samsung hands out at once.
    static let historyLimit = 500
    private static let maxPages = 20
    /// Renewed this long before it runs out, so that no request starts with a dying token.
    private static let tokenMargin: TimeInterval = 10 * 60
    /// After Samsung refuses the grant, it is left alone this long: every refresh asks once per
    /// tag, and hammering a refusing sign-in is how an account gets locked.
    static let refusedPause: TimeInterval = 15 * 60

    private let account: SamsungAccount
    private let grant: SamsungAccount.Grant

    private var token: SamsungAccount.Token?
    private var minting: Task<SamsungAccount.Token, Error>?
    private var findAppID: String?
    private var refusal: (error: SamsungError, at: Date)?

    public init(grant: SamsungAccount.Grant) {
        self.init(grant: grant, account: SamsungAccount())
    }

    init(grant: SamsungAccount.Grant, account: SamsungAccount) {
        self.grant = grant
        self.account = account
    }

    // MARK: - What the app asks for

    /// The account's own tags and those shared with it; not everything else in the household.
    public func tags() async throws -> [SmartTag] {
        try await pages("SmartTag list", Self.devicesURL).compactMap { item in
            let metadata = item["bleD2D"]["metadata"]
            guard item["ocfDeviceType"].text == Self.tagType, let id = item["deviceId"].text, isMine(metadata) else {
                return nil
            }
            return SmartTag(id: id, name: item["label"].text ?? item["name"].text ?? "SmartTag",
                            isEncrypted: metadata["e2eEncryption"]["enabled"].isTrue)
        }
    }

    private func isMine(_ metadata: JSON) -> Bool {
        if metadata["onboardedBy"]["saGuid"].text == grant.userID { return true }
        let shareable = metadata["shareable"]
        return shareable["enabled"].isTrue
            && (shareable["members"].array ?? []).contains { $0["saGuid"].text == grant.userID }
    }

    /// The last known position, or nil when there is none that can be read.
    public func lastPosition(of tagID: String) async throws -> TagPosition? {
        let answer = try await execute("SmartTag location", "GET", "/trackers/geolocation", extra: ["stDids": tagID])
        return (answer["items"].array ?? [])
            .filter { $0["deviceId"].text == tagID }
            .flatMap(Self.positions)
            .max { $0.time < $1.time }
    }

    /// Positions recorded between the two times, oldest first. Samsung keeps about seven days.
    public func history(of tagID: String, from: Date, to: Date) async throws -> [TagPosition] {
        var found = [TagPosition]()
        var start = Self.milliseconds(from)
        for _ in 0 ..< Self.maxPages {
            let answer = try await execute(
                "SmartTag history", "GET", "/trackerapi",
                extraURI: "/trackers/\(tagID)/geolocations?order=asc&isSummary=false&startTime=\(start)"
                    + "&endTime=\(Self.milliseconds(to))&limit=\(Self.historyLimit)"
            )
            let page = Self.positions(answer)
            found += page
            // A full page may have more behind it
            guard Self.rawPositions(answer).count >= Self.historyLimit, let last = page.map(\.time).max(),
                  Self.milliseconds(last) >= start
            else { break }
            start = Self.milliseconds(last) + 1
        }
        return found
    }

    /// Asks for the tag to sound, or to stop. Accepted is all this says: the tag hears of it from
    /// a Galaxy phone or tablet near it, and with none around nothing sounds.
    public func ring(_ tagID: String, start: Bool) async throws {
        _ = try await execute(start ? "SmartTag ring" : "SmartTag ring stop", "PUT", "/trackerapi",
                              extraURI: "/trackers/\(tagID)/ring", body: ["command": start ? "start" : "stop"])
    }

    // MARK: - Reading positions

    /// The projects this is ported from disagree on the spelling, so both are read.
    private static func rawPositions(_ holder: JSON) -> [JSON] {
        holder["geolocations"].array ?? holder["geoLocations"].array ?? []
    }

    static func positions(_ holder: JSON) -> [TagPosition] {
        rawPositions(holder).compactMap { position in
            // An encrypted position is base64 where the number would be, and 0,0 is no place for a tag
            guard let latitude = position["latitude"].number, let longitude = position["longitude"].number,
                  let time = position["lastUpdateTime"].number, time > 0,
                  abs(latitude) <= 90, abs(longitude) <= 180, latitude != 0 || longitude != 0
            else { return nil }
            return TagPosition(latitude: latitude, longitude: longitude, accuracy: position["accuracy"].number ?? 0,
                               time: Date(timeIntervalSince1970: time / 1000))
        }
    }

    private static func milliseconds(_ date: Date) -> Int {
        Int((date.timeIntervalSince1970 * 1000).rounded())
    }

    // MARK: - Requests

    /// One call through the Find app installed on the account, returning the inner answer.
    private func execute(_ step: String, _ method: String, _ uri: String, extraURI: String? = nil,
                         extra: [String: String] = [:], body: [String: Any]? = nil) async throws -> JSON
    {
        let encodedBody = try body.map { try jsonData($0).base64EncodedString() } ?? ""
        let request: (String) -> [String: Any] = { [grant, account] accessToken in
            var parameters: [String: Any] = [
                "requester": grant.userID,
                "requesterToken": accessToken,
                "clientType": "aPlugin",
                "clientVersion": "1",
                "method": method,
                "uri": uri,
                "extraUri": extraURI.map { $0 as Any } ?? NSNull(),
                "encodedHeaders": "",
                "encodedBody": encodedBody,
            ]
            parameters.merge(extra) { _, new in new }
            return [
                "client": [
                    "displayMode": "LIGHT",
                    "language": Self.language,
                    "mobileDeviceId": grant.deviceID,
                    "os": "Android",
                    "samsungAccountId": grant.userID,
                    "supportedTemplates": (1 ... 7).map { "BASIC_V\($0)" },
                    "timeZoneOffset": Self.timeZoneOffset(TimeZone.current.secondsFromGMT(for: account.now())),
                    "version": Self.appVersion,
                ] as [String: Any],
                "parameters": parameters,
            ]
        }

        let url = try await Self.installedAppsURL + "/" + findApp() + "/execute"
        var answer = try await call(step, "POST", url, body: request)
        if answer["statusCode"].text == "401" {
            // The token also travels inside the request, and can be refused there while the
            // request itself is answered with 200
            _ = try await accessToken(renew: true)
            answer = try await call(step, "POST", url, body: request)
        }
        if let status = answer["statusCode"].text, status != "200" {
            // The app may have been reinstalled under another id: look it up again next time
            findAppID = nil
            throw SamsungError(.unexpected, [step + ": status " + status, answer["errorCode"].text]
                .compactMap { $0 }.joined(separator: " "))
        }
        // The answer itself, as an object or as the text of one
        if let text = answer["message"].text, let inner = JSON(object: Data(text.utf8)) { return inner }
        return answer["message"]
    }

    static func timeZoneOffset(_ seconds: Int) -> String {
        let minutes = abs(seconds) / 60
        return String(format: "UTC%@%02d:%02d", seconds < 0 ? "-" : "+", minutes / 60, minutes % 60)
    }

    private static var language: String {
        Locale.current.identifier(.bcp47)
    }

    private func findApp() async throws -> String {
        if let findAppID { return findAppID }
        let apps = try await pages("SmartThings apps", Self.installedAppsURL + "?allowed=true")
        guard let id = apps.first(where: { $0["ui"]["pluginId"].text == Self.findPlugin })?["installedAppId"].text else {
            throw SamsungError(.unexpected, "SmartThings Find is not set up on this Samsung account")
        }
        findAppID = id
        return id
    }

    /// Every item of a paged list. The next page is followed only on the same server.
    private func pages(_ step: String, _ first: String) async throws -> [JSON] {
        let server = first.components(separatedBy: "/").prefix(3).joined(separator: "/") + "/"
        var items = [JSON]()
        var seen = Set<String>()
        var next: String? = first
        while let url = next, seen.count < Self.maxPages, seen.insert(url).inserted {
            let page = try await call(step, "GET", url)
            items += page["items"].array ?? []
            next = page["_links"]["next"]["href"].text.flatMap { $0.hasPrefix(server) ? $0 : nil }
        }
        return items
    }

    /// One request; when the token is refused, once more with a new one.
    private func call(_ step: String, _ method: String, _ url: String,
                      body: ((String) -> [String: Any])? = nil) async throws -> JSON
    {
        var refusedWith = 0
        for attempt in 0 ..< 2 {
            let accessToken = try await accessToken(renew: attempt > 0)
            var request = HTTPRequest(method: method, url: url, headers: Self.headers(accessToken))
            if let body {
                request.headers["Content-Type"] = "application/json"
                request.body = try jsonData(body(accessToken))
            }
            let response = try await account.http.checked(request, step: step)
            if response.status == 401 || response.status == 403 {
                refusedWith = response.status
                continue
            }
            guard response.status == 200 else {
                throw SamsungError(.unexpected, "\(step): HTTP \(response.status)")
            }
            guard let json = JSON(object: response.body) else {
                throw SamsungError(.unexpected, "\(step): not JSON")
            }
            return json
        }
        // Not signInRefused: the account had just issued a new token, so the sign-in is fine
        throw SamsungError(.unexpected, "\(step): HTTP \(refusedWith)")
    }

    private static func headers(_ accessToken: String) -> [String: String] {
        [
            "Authorization": "Bearer \(accessToken)",
            "Accept": "application/vnd.smartthings+json;v=1",
            "Accept-Language": language,
            "User-Agent": userAgent,
            "X-St-Client-Appversion": appVersion,
            "X-St-Client-Devicemodel": deviceModel,
            "X-St-Client-Os": "Android 14",
            "X-St-Correlation": UUID().uuidString.lowercased(),
        ]
    }

    /// Tags are fetched side by side, and one token is enough for all of them: whoever comes while
    /// one is being minted waits for that one.
    private func accessToken(renew: Bool) async throws -> String {
        if let minting { return try await minting.value.accessToken }
        let now = account.now()
        if !renew, let token, token.expiresAt.timeIntervalSince(now) > Self.tokenMargin { return token.accessToken }
        if let refusal, now.timeIntervalSince(refusal.at) < Self.refusedPause { throw refusal.error }

        let task = Task { [account, grant] in try await account.mintToken(grant) }
        minting = task
        defer { minting = nil }
        do {
            let new = try await task.value
            token = new
            refusal = nil
            return new.accessToken
        } catch let error as SamsungError {
            if error.kind == .signInRefused { refusal = (error, now) }
            throw error
        }
    }
}
