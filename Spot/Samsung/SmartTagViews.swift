//
//  SmartTagViews.swift
//  Spot
//

import AuthenticationServices
import LUI
import SamsungFind
import SwiftUI

/// The SmartTags in the tracker list, or the way to sign in.
struct SmartTagSection: View {
    @ObservedObject var samsung = SamsungManager.sharedInstance

    var body: some View {
        CustomSection(header: "Samsung SmartTags", footer: samsung.problem ?? "") {
            if samsung.grant == nil {
                SamsungSignInButton()
            } else if samsung.tags.isEmpty {
                CustomPickerLabel(selection: samsung.refreshing ? "Loading" : "None Found", backgroundColor: .indigo, description: "SmartTags", imageName: "tag.fill", isLink: false)
            } else {
                ForEach(samsung.tags) { tracked in
                    SmartTagListEntryView(tracked: tracked)
                }
            }
        }
    }
}

/// The Samsung account in the settings.
struct SamsungAccountSection: View {
    @ObservedObject var samsung = SamsungManager.sharedInstance

    var body: some View {
        CustomSection(header: "Samsung Account", footer: "Shows the SmartTags of this account next to your other trackers. You sign in on Samsung's own page. Signing out will not delete location history.") {
            if let grant = samsung.grant {
                SettingsLabel(imageName: "person.fill", text: grant.loginID)

                LUIButton {
                    samsung.signOut()
                } label: {
                    NavigationLinkLabel(imageName: "xmark", text: "Sign Out", backgroundColor: .red)
                }
            } else {
                SamsungSignInButton()
            }
        }
    }
}

struct SamsungSignInButton: View {
    @ObservedObject var samsung = SamsungManager.sharedInstance
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    var body: some View {
        LUIButton {
            Task {
                await samsung.signIn(using: webAuthenticationSession)
            }
        } label: {
            NavigationLinkLabel(imageName: "tag.fill", text: "Sign In With Samsung", backgroundColor: .indigo, isLoading: samsung.signingIn)
        }
        .disabled(samsung.signingIn)
    }
}

struct SmartTagListEntryView: View {
    @ObservedObject var tracked: TrackedSmartTag
    @ObservedObject private var clock = Clock.sharedInstance

    var body: some View {
        LUILink(destination: SmartTagDetailView(tracked: tracked)) {
            CustomPickerLabel(selection: lastSeen, backgroundColor: .indigo, description: tracked.tag.name, imageName: "tag.fill")
        }
    }

    private var lastSeen: String {
        if tracked.tag.isEncrypted { return "Encrypted" }
        guard let latest = tracked.latest else { return "No Location" }
        return relativeDateOrStaticString(pastTime(date: latest.time), currentDate: clock.currentDate)
    }
}

struct SmartTagDetailView: View {
    @ObservedObject var tracked: TrackedSmartTag

    @State private var detailMapShown = false
    @State private var playsSound = false
    @State private var soundRequested = false
    /// Tells the end of one sound request from that of a later one
    @State private var soundRequestCount = 0

    var body: some View {
        NavigationSubView(header: tracked.tag.name, refreshAction: { await SamsungManager.sharedInstance.refresh() }) {
            if tracked.tag.isEncrypted {
                CustomSection {
                    LUIText("End-to-end encryption is turned on for this tag, so its location can only be seen in Samsung's own apps. You can still request a sound.")
                        .padding(.vertical)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                DetailMapView(detailMapShown: $detailMapShown, refreshes: recentRefreshes, needsOwnerKey: false)
            }

            CustomSection(header: "General", footer: "A sound request reaches the tag through a Samsung Galaxy phone or tablet near it. With none around, the tag stays silent.") {
                if !tracked.tag.isEncrypted {
                    SmartTagUpdateRow(tracked: tracked)
                }

                LUIButton {
                    toggleSound()
                } label: {
                    NavigationLinkLabel(imageName: "waveform", text: playsSound ? "Stop Sound Request" : "Request Sound", backgroundColor: .red, isLoading: soundRequested)
                }
                .disabled(soundRequested)
            }

            if let latest = tracked.latest {
                CustomSection(header: "Location Reports", footer: "The location is the last one Samsung's network reported. Updating cannot make the tag report a new one.") {
                    SmartTagReportRow(report: latest, description: "Last Location")

                    LUILink(destination: SmartTagHistoryView(tracked: tracked, reports: recentReports)) {
                        CustomPickerLabel(selection: recentReports.count.description, backgroundColor: .blue, description: "Last 7 Days", imageName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    }
                }
            }
        }
    }

    /// Those of the last days, and always the last one: a tag may have been silent for longer.
    private var recentRefreshes: [RefreshWrapper] {
        let start = Date().addingTimeInterval(-SamsungManager.historyLength)
        let recent = tracked.refreshes.dropFirst().prefix { $0.time > start }
        return Array(tracked.refreshes.prefix(1)) + recent
    }

    private var recentReports: [LocationReportWrapper] {
        let start = Date().addingTimeInterval(-SamsungManager.historyLength)
        return recentRefreshes.flatMap(\.reports).filter { $0.time > start }
    }

    private func toggleSound() {
        let start = !playsSound
        withAnimation {
            soundRequested = true
        }

        Task {
            do {
                try await SamsungManager.sharedInstance.ring(tracked, start: start)
                playsSound = start
                soundRequestCount += 1
                doubleVibration()

                let request = soundRequestCount
                runAfter(seconds: 2 * 60) {
                    if soundRequestCount == request { playsSound = false }
                }
            } catch {
                showAlert(title: "Sound Request Failed", message: SamsungManager.explanation(of: error))
            }

            withAnimation {
                soundRequested = false
            }
        }
    }
}

/// When Samsung was last asked; a tap asks again.
private struct SmartTagUpdateRow: View {
    @ObservedObject var tracked: TrackedSmartTag
    @ObservedObject private var samsung = SamsungManager.sharedInstance
    @ObservedObject private var clock = Clock.sharedInstance

    var body: some View {
        LUIButton {
            Task {
                await samsung.refresh()
            }
        } label: {
            HStack {
                let checkedAt = tracked.checkedAt ?? tracked.refreshes.first?.time
                let selection = checkedAt.map { timeToRelativeTime(date: pastTime(date: $0), currentDate: clock.currentDate) } ?? "Never"

                CustomPickerLabel(selection: selection, backgroundColor: .blue, description: "Last Update", imageName: "clock.fill", isLink: false)

                ZStack {
                    if samsung.refreshing {
                        LoadingIndicator()
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.mainColor)
                    }
                }
                .opacity(0.7)
                .frame(width: 18)
            }
        }
    }
}

private struct SmartTagReportRow: View {
    let report: LocationReportWrapper
    var description: String?
    @ObservedObject private var clock = Clock.sharedInstance

    var body: some View {
        LUILink(destination: DetailLocationView(report: report, isSmartTag: true)) {
            let time = relativeDateOrStaticString(pastTime(date: report.time), currentDate: clock.currentDate)

            if let description {
                CustomPickerLabel(selection: time, backgroundColor: .green, description: description, imageName: "mappin.and.ellipse")
            } else {
                NavigationLinkLabel(imageName: "mappin.and.ellipse", text: time, backgroundColor: .green)
            }
        }
    }
}

private struct SmartTagHistoryView: View {
    let tracked: TrackedSmartTag
    let reports: [LocationReportWrapper]
    private let shown = 200

    var body: some View {
        NavigationSubView(header: "History") {
            LazyVStack {
                CustomSection(header: reports.count > shown ? "Newest \(shown) of \(reports.count)" : "Last 7 Days") {
                    if reports.isEmpty {
                        SettingsLabel(imageName: "info", text: "No Reports Found", backgroundColor: .red)
                    } else {
                        ForEach(reports.prefix(shown)) { report in
                            SmartTagReportRow(report: report)
                        }
                    }
                }
            }
        }
    }
}
