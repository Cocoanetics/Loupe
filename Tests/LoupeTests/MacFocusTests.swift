import LoupeCore
import Testing

@testable import LoupeMac

/// How `focus` moves keyboard focus between an app's windows, without a
/// running app.
@Suite @MainActor struct MacFocusTests {
    /// The windows of a background app as measured on macOS 27.2: each one
    /// keeps the field it would edit, and keys go to the main window's.
    private final class Windows {
        var main = "main"
        var editing = ["main": "search"]
        var writes = 0

        func edits(_ field: String) -> Bool { editing[main] == field }
    }

    /// The case of a Settings form: the window it was opened from has focus.
    @Test func theFieldsWindowIsMadeMainFirst() async throws {
        let app = Windows()
        let already = try await MacDriver.moveFocus(
            to: "secret", makeWindowMain: { app.main = "settings" }, hasFocus: { app.edits("secret") },
            write: { app.editing["settings"] = "secret" })
        #expect(!already)
        #expect(app.edits("secret"))
    }

    /// Writing again would select its text, so the typing would replace it.
    @Test func aFieldItsWindowIsAlreadyEditingIsNotWrittenAgain() async throws {
        let app = Windows()
        app.editing["settings"] = "secret"
        let already = try await MacDriver.moveFocus(
            to: "secret", makeWindowMain: { app.main = "settings" }, hasFocus: { app.edits("secret") },
            write: { app.writes += 1 })
        #expect(already)
        #expect(app.writes == 0)
    }

    /// A panel does not become main, and the field accepts the write all the
    /// same. Reporting focus here would send the typing to the search field.
    @Test func anAcceptedWriteThatMovesNothingFails() async {
        let app = Windows()
        do {
            _ = try await MacDriver.moveFocus(
                to: "secret", makeWindowMain: {}, hasFocus: { app.edits("secret") },
                write: { app.editing["panel"] = "secret" })
            Issue.record("focus was reported while another window had it")
        } catch {
            #expect(error.localizedDescription.contains("keyboard focus did not move to it"))
            #expect(error.localizedDescription.contains("loupe window raise"))
        }
        #expect(app.edits("search"))
    }
}
