import Foundation
import Testing

@testable import LoupeCore
@testable import LoupeKit
@testable import LoupeMac

@Suite("Doctor reports something a caller can act on")
struct DiagnosticsTests {

    /// The whole point of the structure: a caller decides from `grant`, not by
    /// reading remedy prose written for someone at a terminal.
    @Test("missing grants are listed, satisfied ones are not")
    func missingGrantsAreExtracted() {
        let report = Diagnostics.Report(
            surfaces: [
                Diagnostics.Surface(
                    name: "Mac apps",
                    checks: [
                        Diagnostics.Check(
                            name: "Accessibility", ok: false, warningOnly: false,
                            remedy: "grant it", grant: .accessibility),
                        Diagnostics.Check(
                            name: "Screen Recording", ok: true, warningOnly: false,
                            remedy: nil, grant: .screenRecording),
                        Diagnostics.Check(
                            name: "screen is unlocked", ok: false, warningOnly: true,
                            remedy: "unlock", grant: nil)
                    ])
            ],
            lines: [], allGood: false, requested: nil)
        #expect(report.missingGrants == [.accessibility])
    }

    @Test("a warning does not make a surface unusable")
    func warningsDoNotFailASurface() {
        let surface = Diagnostics.Surface(
            name: "Mac apps",
            checks: [
                Diagnostics.Check(
                    name: "ok thing", ok: true, warningOnly: false, remedy: nil, grant: nil),
                Diagnostics.Check(
                    name: "screen is unlocked", ok: false, warningOnly: true, remedy: "unlock",
                    grant: nil)
            ])
        #expect(surface.ok)
    }

    /// Hard-won: Accessibility takes effect at once, Screen Recording is read at
    /// process start. Not knowing that reads as "the grant did not work".
    /// `--request` and `loupe_request_access` return this note. Over SSH it
    /// has to carry the LaunchAgent guidance; "grant this binary" and
    /// "restart this process" leave both checks failed.
    @Test(
        "an SSH request says what works",
        arguments: Diagnostics.Grant.allCases)
    func sshRequestNoteNamesTheWayIn(_ grant: Diagnostics.Grant) {
        let ssh = PrivacyAttribution.Client(name: "SSH login", path: "/usr/sbin/sshd", isSelf: false)
        let denied = Diagnostics.note(grant: grant, client: ssh, before: false, after: false)
        #expect(denied == ssh.sshGrantGuidance)
        #expect(denied.contains("LaunchAgent"))
        #expect(denied.contains("granted host app"))
        #expect(!denied.contains("restart this process"))
        #expect(!denied.contains("this binary and did not ask"))
        #expect(!denied.contains("/opt/homebrew/bin/loupe"))

        let terminal = PrivacyAttribution.Client(
            name: "Terminal", path: "/System/Applications/Utilities/Terminal.app", isSelf: false)
        let stillDenied = Diagnostics.note(grant: grant, client: terminal, before: false, after: false)
        #expect(stillDenied.contains("this binary"))
        #expect(stillDenied.contains(grant.settingsURL))
        if grant.appliesToRunningProcess {
            #expect(!stillDenied.contains("restart this process"))
        } else {
            #expect(stillDenied.contains("restart this process"))
        }
        #expect(Diagnostics.note(grant: grant, client: ssh, before: true, after: true)
            == "already granted; nothing to do.")
    }

    @Test("only accessibility reaches a process that is already running")
    func grantsDifferInWhenTheyApply() {
        #expect(Diagnostics.Grant.accessibility.appliesToRunningProcess)
        #expect(!Diagnostics.Grant.screenRecording.appliesToRunningProcess)
    }

    @Test("every grant names the pane that changes it")
    func everyGrantHasSomewhereToGo() {
        for grant in Diagnostics.Grant.allCases {
            #expect(grant.settingsURL.hasPrefix("x-apple.systempreferences:"))
        }
    }

    /// macOS 27 renamed the Accessibility row. The label is a function of the
    /// major version so this does not depend on the OS running the suite.
    /// Screen Recording's row keeps its name. Both remedies carry the deep link.
    @Test("the Accessibility row follows the OS; Screen Recording does not")
    func accessibilityPaneFollowsOSMajor() {
        #expect(Diagnostics.accessibilityPaneName(osMajor: 26) == "Accessibility")
        #expect(Diagnostics.accessibilityPaneName(osMajor: 27) == "Device Control and Data Access")
        #expect(Diagnostics.accessibilityPaneName(osMajor: 28) == "Device Control and Data Access")

        let client = PrivacyAttribution.Client(
            name: "Terminal", path: "/System/Applications/Utilities/Terminal.app", isSelf: false)
        let before = Diagnostics.accessibilityRemedy(client, osMajor: 26)
        #expect(before.contains("→ Accessibility →"))
        #expect(!before.contains("Device Control and Data Access"))
        #expect(before.contains(Diagnostics.Grant.accessibility.settingsURL))
        #expect(before.contains("Terminal (/System/Applications"))

        let renamed = Diagnostics.accessibilityRemedy(client, osMajor: 27)
        #expect(renamed.contains("→ Device Control and Data Access →"))
        #expect(renamed.contains(Diagnostics.Grant.accessibility.settingsURL))

        let recording = Diagnostics.screenRecordingRemedy(client)
        #expect(recording.contains("Screen & System Audio Recording"))
        #expect(!recording.contains("Device Control and Data Access"))
        #expect(recording.contains(Diagnostics.Grant.screenRecording.settingsURL))
        #expect(recording.contains("Terminal (/System/Applications"))
    }

    /// The MCP tool parses its argument as a raw value, so these names are API.
    @Test("grant names round-trip", arguments: Diagnostics.Grant.allCases)
    func grantNamesRoundTrip(_ grant: Diagnostics.Grant) {
        #expect(Diagnostics.Grant(rawValue: grant.rawValue) == grant)
    }

    /// The Codex review caught this: with `--request` the prose lines were
    /// printed before the JSON, so stdout would not parse. Everything the run
    /// produced has to be inside the one object.
    @Test("a requested grant travels inside the report, not beside it")
    func requestedGrantsRideAlongInJSON() throws {
        var report = Diagnostics.Report(surfaces: [], lines: [], allGood: true, requested: nil)
        report.requested = [
            Diagnostics.AccessResult(
                grant: .screenRecording, grantedBefore: false, grantedNow: false,
                settingsURL: Diagnostics.Grant.screenRecording.settingsURL, note: "asked.")
        ]
        let data = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(Diagnostics.Report.self, from: data)
        #expect(decoded.requested?.count == 1)
        #expect(decoded.requested?.first?.grant == .screenRecording)
        // The whole payload is one JSON value — nothing printed alongside it.
        #expect((try? JSONSerialization.jsonObject(with: data)) != nil)
    }

    /// Also from review: both APIs report authorization, never whether a dialog
    /// was drawn, so a `promptShown` field could only ever have been guessed —
    /// and the obvious guess is wrong exactly when a grant was already denied.
    @Test("an access result claims only what can be observed")
    func accessResultDoesNotClaimPromptVisibility() throws {
        let result = Diagnostics.AccessResult(
            grant: .accessibility, grantedBefore: false, grantedNow: false,
            settingsURL: Diagnostics.Grant.accessibility.settingsURL, note: "asked.")
        let json = try JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(result)) as? [String: Any]
        #expect(json?["promptShown"] == nil)
        #expect(json?["grantedNow"] as? Bool == false)
    }

    @Test("the report encodes for a caller that reads JSON")
    func reportEncodes() throws {
        let report = Diagnostics.Report(
            surfaces: [
                Diagnostics.Surface(
                    name: "Web",
                    checks: [
                        Diagnostics.Check(
                            name: "WebKit", ok: true, warningOnly: false, remedy: nil, grant: nil)
                    ])
            ],
            lines: ["Web", "✓ WebKit"], allGood: true, requested: nil)
        let decoded = try JSONDecoder().decode(
            Diagnostics.Report.self, from: try JSONEncoder().encode(report))
        #expect(decoded.allGood)
        #expect(decoded.surfaces.first?.checks.first?.name == "WebKit")
        #expect(decoded.lines.count == 2)
    }
}

@Suite("Grants are named after the app macOS charges them to")
struct PrivacyAttributionTests {

    /// Today's prompt: `loupe` run from Claude Code's shell was charged to
    /// Claude Code's own bundle, not to the loupe binary.
    @Test("a CLI under an app is attributed to the nearest app above it")
    func cliUnderAnAppIsChargedToThatApp() {
        let client = PrivacyAttribution.attribute(chain: [
            "/Volumes/SSD/SwiftPM/Loupe-test/out/Products/Release/loupe",
            "/bin/zsh",
            "/Users/me/Library/Application Support/Claude/claude-code/2.1.309/x/claude.app/Contents/MacOS/claude",
            "/Applications/Claude.app/Contents/MacOS/Claude"
        ])
        #expect(client.path.hasSuffix("/claude-code/2.1.309/x/claude.app"))
        #expect(!client.isSelf)
        #expect(client.settingsEntry.contains(client.path))
    }

    /// Over SSH the parent is sshd, not an app. The grant follows that login,
    /// and granting the loupe binary does not clear the checks.
    @Test(
        "an SSH ancestor is not charged to the loupe binary",
        arguments: ["/usr/sbin/sshd", "/usr/libexec/sshd-session"])
    func sshAncestorIsNotTheLoupeBinary(_ ssh: String) throws {
        let client = PrivacyAttribution.attribute(chain: [
            "/opt/homebrew/bin/loupe",
            "/bin/zsh",
            ssh
        ])
        #expect(client.path == ssh)
        #expect(client.path != "/opt/homebrew/bin/loupe")
        #expect(!client.isSelf)
        #expect(client.isSSHLogin)
        #expect(client.settingsEntry == "SSH login (\(ssh))")
        #expect(client.sshGrantGuidance?.contains("LaunchAgent") == true)
        #expect(client.sshGrantGuidance?.contains("granted host app") == true)
        let decoded = try JSONDecoder().decode(
            PrivacyAttribution.Client.self, from: try JSONEncoder().encode(client))
        #expect(decoded == client)

        let recording = Diagnostics.screenRecordingRemedy(client)
        let note = Diagnostics.screenRecordingNote(client)
        let access = Diagnostics.accessibilityRemedy(client, osMajor: 27)
        for text in [recording, note, access] {
            #expect(!text.contains("/opt/homebrew/bin/loupe"))
            #expect(!text.contains("loupe"))
            #expect(text.contains("The grant follows the SSH login"))
            #expect(text.contains("LaunchAgent"))
            #expect(text.contains("granted host app"))
        }
        #expect(recording.contains("Screen & System Audio Recording"))
        #expect(recording.contains(Diagnostics.Grant.screenRecording.settingsURL))
        #expect(!recording.contains("Device Control and Data Access"))
        #expect(access.contains("Device Control and Data Access"))
        #expect(access.contains(Diagnostics.Grant.accessibility.settingsURL))
        #expect(!access.contains("→ add "))

        let capture = WindowCapture.screenRecordingRemedy(for: client)
        #expect(capture.hasPrefix(client.sshGrantGuidance ?? ""))
        #expect(capture.contains("LaunchAgent"))
        #expect(capture.contains("granted host app"))
        #expect(!capture.contains("enable"))
        #expect(!capture.contains("/opt/homebrew/bin/loupe"))
        #expect(!capture.contains(ssh))
    }

    @Test("a capture under Terminal still names that app's Settings row")
    func captureRemedyNamesTheHostApp() {
        let terminal = PrivacyAttribution.Client(
            name: "Terminal", path: "/System/Applications/Utilities/Terminal.app", isSelf: false)
        let hosted = WindowCapture.screenRecordingRemedy(for: terminal)
        #expect(hosted.contains(
            "then enable Terminal (/System/Applications/Utilities/Terminal.app) and restart it."))
    }

    /// A gui-domain LaunchAgent has no app ancestor either, and no sshd. It
    /// stays the client the user granted.
    @Test("a LaunchAgent under launchd stays its own client")
    func launchAgentUnderLaunchdIsItsOwnClient() {
        let client = PrivacyAttribution.attribute(chain: [
            "/opt/homebrew/bin/loupe",
            "/sbin/launchd"
        ])
        #expect(client.isSelf)
        #expect(!client.isSSHLogin)
        #expect(client.path == "/opt/homebrew/bin/loupe")
        #expect(client.settingsEntry == "/opt/homebrew/bin/loupe")
    }

    /// The daemon MissionControl installs runs from /opt/homebrew/bin under
    /// launchd: no app above it, so the grant is its own.
    @Test("a launchd daemon with no app above it is its own client")
    func bareDaemonIsItsOwnClient() {
        let client = PrivacyAttribution.attribute(chain: ["/opt/homebrew/bin/missioncontrold"])
        #expect(client.isSelf)
        #expect(!client.isSSHLogin)
        #expect(client.path == "/opt/homebrew/bin/missioncontrold")
        #expect(client.name == "missioncontrold")
        #expect(client.settingsEntry == "/opt/homebrew/bin/missioncontrold")
    }

    @Test("a helper inside an app bundle belongs to that bundle")
    func helperInsideBundle() {
        let client = PrivacyAttribution.attribute(chain: [
            "/Applications/MissionControl.app/Contents/MacOS/missioncontrold",
            "/Applications/MissionControl.app/Contents/MacOS/MissionControl"
        ])
        #expect(client.path == "/Applications/MissionControl.app")
        #expect(client.isSelf)
    }

    /// VS Code's integrated terminal runs under `Code Helper.app` inside the
    /// main bundle's Frameworks; System Settings only lists Visual Studio Code.
    @Test("an Electron helper is charged to the main app, not the helper")
    func electronHelperBelongsToMainApp() {
        let client = PrivacyAttribution.attribute(chain: [
            "/usr/local/bin/loupe",
            "/bin/zsh",
            "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper",
            "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"
        ])
        #expect(client.path == "/Applications/Visual Studio Code.app")
        #expect(!client.isSelf)
    }

    @Test("helpers nested in a framework climb to the outer app; other nested apps do not")
    func nestedBundles() {
        #expect(PrivacyAttribution.appBundle(containing:
            "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework"
            + "/Versions/1/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper")
            == "/Applications/Google Chrome.app")
        #expect(PrivacyAttribution.appBundle(containing:
            "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator")
            == "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app")
    }

    @Test("the Screen Recording remedy and note name the client, not loupe")
    func remedyNamesTheClient() {
        let client = PrivacyAttribution.Client(
            name: "Terminal", path: "/System/Applications/Utilities/Terminal.app", isSelf: false)
        #expect(Diagnostics.screenRecordingRemedy(client).contains("Terminal (/System/Applications"))
        let note = Diagnostics.screenRecordingNote(client)
        #expect(note.contains("Terminal"))
        #expect(note.contains("does not block"))
    }

    /// A green check is one line. The note stays on the value for JSON, and
    /// comes back into the prose only when the check did not pass — a warning
    /// drawn as a cross included.
    @Test("a passing check is one line; a failure keeps its note and remedy")
    func passingCheckIsOneLine() throws {
        let check = Diagnostics.Check(
            name: "Screen Recording", ok: true, remedy: "grant it",
            grant: .screenRecording, note: "charged to Terminal")
        #expect(Diagnostics.render([
            Diagnostics.Surface(name: "Mac apps", checks: [check])
        ]) == ["Mac apps", "✓ Screen Recording"])
        let decoded = try JSONDecoder().decode(
            Diagnostics.Check.self, from: try JSONEncoder().encode(check))
        #expect(decoded.note == "charged to Terminal")

        let failing = Diagnostics.render([
            Diagnostics.Surface(
                name: "Mac apps",
                checks: [
                    Diagnostics.Check(
                        name: "Screen Recording", ok: false, warningOnly: true,
                        remedy: "grant it", grant: .screenRecording,
                        note: "charged to Terminal")
                ])
        ])
        #expect(failing == [
            "Mac apps", "✗ Screen Recording", "    → grant it", "    · charged to Terminal"
        ])
    }

    /// `LoupeHost` decodes a hosted doctor's JSON; an older host sends neither
    /// `attributedTo` nor `note`.
    @Test("a report from an older host still decodes")
    func olderReportDecodes() throws {
        let json = #"""
            {"surfaces":[{"name":"Mac","checks":[{"name":"x","ok":true,"warningOnly":false}]}],
             "lines":[],"allGood":true}
            """#
        let report = try JSONDecoder().decode(Diagnostics.Report.self, from: Data(json.utf8))
        #expect(report.attributedTo == nil)
        #expect(report.surfaces.first?.checks.first?.note == nil)
    }

    /// `attributedTo` is the client a host already wrote: name, path, isSelf.
    /// A Terminal path is not an SSH login, and the key is not required.
    @Test("a client written before SSH logins were distinguished still decodes")
    func olderClientDecodes() throws {
        let json = #"""
            {"surfaces":[],"lines":[],"allGood":true,
             "attributedTo":{"name":"Terminal","path":"/System/Applications/Utilities/Terminal.app","isSelf":false}}
            """#
        let report = try JSONDecoder().decode(Diagnostics.Report.self, from: Data(json.utf8))
        #expect(report.attributedTo?.name == "Terminal")
        #expect(report.attributedTo?.isSSHLogin == false)
        #expect(report.attributedTo?.isSelf == false)
    }
}
