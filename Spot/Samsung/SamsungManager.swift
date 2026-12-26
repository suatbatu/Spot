//
//  SamsungManager.swift
//  Spot
//
//  SmartTags of the signed-in Samsung account, next to the Google trackers.
//

import AuthenticationServices
import LUI
import SamsungFind
import SwiftUI

/// One SmartTag and the locations known for it.
final class TrackedSmartTag: ObservableObject, Identifiable {
    let id: String

    @Published fileprivate(set) var tag: SmartTag
    /// Newest first, as `loadReportsFromDisk` returns them.
    @Published fileprivate(set) var refreshes: [RefreshWrapper]
    /// The last time Samsung was asked and answered, whether or not there was anything new.
    @Published fileprivate(set) var checkedAt: Date?
    /// Everything up to here is on disk.
    fileprivate var storedUntil: Date?

    fileprivate init(_ tag: SmartTag) {
        id = tag.id
        self.tag = tag
        refreshes = loadReportsFromDisk(for: Self.storageId(tag.id))
        storedUntil = refreshes.flatMap(\.reports).map(\.time).max()
    }

    var latest: LocationReportWrapper? {
        refreshes.first?.reports.first
    }

    fileprivate static func storageId(_ id: String) -> String {
        "samsung-" + id
    }
}

final class SamsungManager: SharedInstance {
    static var sharedInstance = SamsungManager()

    /// Samsung keeps about this much history
    static let historyLength: TimeInterval = 7 * 24 * 60 * 60

    @KeychainStorage(key: .samsungGrant, on: SamsungManager.self) private(set) var grant: SamsungAccount.Grant?
    @KeychainStorage(key: .samsungDeviceId, on: SamsungManager.self) private var deviceId: String?
    @SyncStorage(key: DeviceOnlyKeys.samsungTags, defaultValue: [], on: SamsungManager.self, ud: .standard) private var storedTags: [SmartTag]

    @Published private(set) var tags: [TrackedSmartTag] = []
    @Published private(set) var refreshing = false
    @Published private(set) var signingIn = false
    /// Why the last refresh did not work
    @Published private(set) var problem: String?

    private var client: SmartThingsClient?
    private var running: Task<Void, Never>?

    private init() {
        tags = storedTags.map { TrackedSmartTag($0) }
    }

    // MARK: - Account

    @MainActor func signIn(using session: WebAuthenticationSession) async {
        guard !signingIn else { return }
        signingIn = true
        defer { signingIn = false }

        let account = SamsungAccount()

        do {
            let (url, pending) = try await account.startSignIn(deviceID: deviceId)
            deviceId = pending.deviceID

            let callback = try await session.authenticate(using: url, callback: .customScheme(SamsungAccount.callbackScheme), additionalHeaderFields: [:])
            grant = try await account.completeSignIn(pending, callback: callback)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            return
        } catch {
            showAlert(title: "Samsung Sign-In Failed", message: Self.explanation(of: error))
            return
        }

        client = nil
        running = nil
        await refresh()
    }

    /// Forgets the account. Location history stays on the device, as it does for Google trackers.
    @MainActor func signOut() {
        grant = nil
        client = nil
        running = nil
        refreshing = false
        problem = nil
        storedTags = []
        withAnimation {
            tags = []
        }
    }

    // MARK: - Locations

    /// Reads the tags and their locations. Whoever asks during a refresh waits for that one.
    @MainActor func refresh() async {
        if let running {
            await running.value
            return
        }
        guard let client = currentClient() else { return }

        refreshing = true
        let task = Task { await load(from: client) }
        running = task
        await task.value

        // Signing out or into another account starts over
        if self.client === client {
            running = nil
            refreshing = false
        }
    }

    @MainActor private func currentClient() -> SmartThingsClient? {
        if let client { return client }
        guard let grant else { return nil }

        let new = SmartThingsClient(grant: grant)
        client = new
        return new
    }

    @MainActor private func load(from client: SmartThingsClient) async {
        do {
            let list = try await client.tags()
            guard self.client === client else { return }

            storedTags = list
            withAnimation {
                tags = list.map { tag in
                    guard let known = tags.first(where: { $0.id == tag.id }) else { return TrackedSmartTag(tag) }
                    known.tag = tag
                    return known
                }
            }

            var failure: Error?
            await withTaskGroup(of: Error?.self) { group in
                for tracked in tags where !tracked.tag.isEncrypted {
                    group.addTask { await self.loadLocations(of: tracked, from: client) }
                }
                for await error in group {
                    failure = failure ?? error
                }
            }
            guard self.client === client else { return }
            problem = failure.map(Self.explanation)
        } catch {
            guard self.client === client else { return }
            problem = Self.explanation(of: error)
        }
    }

    @MainActor private func loadLocations(of tracked: TrackedSmartTag, from client: SmartThingsClient) async -> Error? {
        let now = Date()
        let from = max(tracked.storedUntil?.addingTimeInterval(0.001) ?? .distantPast, now.addingTimeInterval(-Self.historyLength))

        async let last = client.lastPosition(of: tracked.id)
        async let recorded = client.history(of: tracked.id, from: from, to: now)

        // The last location is worth showing without the history. It is then not stored, so that the
        // gap before it is asked for again.
        var positions = [TagPosition]()
        var historyError: Error?
        do {
            positions = try await recorded
        } catch {
            historyError = error
        }
        do {
            let position = try await last
            if let position { positions.append(position) }
        } catch {
            return error
        }
        guard self.client === client else { return nil }

        tracked.checkedAt = now
        let known = tracked.latest?.time ?? .distantPast
        var seen = Set<Date>()
        let reports = positions
            .filter { $0.time > known && seen.insert($0.time).inserted }
            .sorted { $0.time > $1.time }
            .map { LocationReportWrapper(decryptedLocation: DecryptedLocation(latitude: $0.latitude, longitude: $0.longitude, altitude: 0), time: $0.time, accuracy: Float($0.accuracy), status: .crowdsourced, isOwnReport: false) }
        guard let newest = reports.first else { return historyError }

        let refresh = RefreshWrapper(time: now, contributorType: .AtAllAreas, reports: reports, hasNewReport: true)
        withAnimation {
            tracked.refreshes.insert(refresh, at: 0)
        }
        if historyError == nil {
            tracked.storedUntil = newest.time
            storeReportsOnDisk(requestDate: now, contributorType: .AtAllAreas, canonicDeviceId: TrackedSmartTag.storageId(tracked.id), decryptedRefresh: refresh)
        }
        return historyError
    }

    // MARK: - Sound

    /// Asks a tag to sound, or to stop. Success means that Samsung took the request.
    @MainActor func ring(_ tracked: TrackedSmartTag, start: Bool) async throws {
        try await currentClient()?.ring(tracked.id, start: start)
    }

    static func explanation(of error: Error) -> String {
        guard let error = error as? SamsungError else { return error.localizedDescription }
        return switch error.kind {
        case .signInRefused: "Samsung no longer accepts the saved sign-in. Sign out in Settings and sign in again."
        case .notThisSignIn: "The sign-in was not completed. Please try again."
        case .connection: "Couldn't reach Samsung. Check your internet connection."
        case .unexpected: "Samsung's service gave an unexpected answer (\(error.message))."
        }
    }
}
