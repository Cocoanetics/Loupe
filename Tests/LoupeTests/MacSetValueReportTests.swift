import LoupeCore
import Testing

@testable import LoupeMac

/// What `setValue` may claim from a read-back, without a running app.
@Suite struct MacSetValueReportTests {
    private func report(_ value: String, before: String = "", readBack: String, secure: Bool = false) throws -> String {
        try MacDriver.valueReport(value, on: "field", before: before, readBack: readBack, secure: secure)
    }

    private func masks(_ count: Int) -> String { String(repeating: MacDriver.secureMask, count: count) }

    /// macOS masks each UTF-16 unit, so an emoji shows as more than one.
    @Test(arguments: [("dummy-1", 7), ("\u{E4}\u{1F44D}\u{1F3FD}x", 6), ("", 0)])
    func aSecureFieldIsCheckedForLengthOnly(_ value: String, _ count: Int) throws {
        let message = try report(value, readBack: masks(count), secure: true)
        #expect(message.contains("the length, not the text"))
        #expect(!message.contains("reformatted"))
        #expect(value.isEmpty || !message.contains(value))
    }

    /// The masks do not move for a value of the same length, which does not
    /// make it a rejected write.
    @Test func aSameLengthSecureWriteIsNotCalledRejected() {
        #expect(throws: Never.self) {
            try report("dummy-2", before: masks(7), readBack: masks(7), secure: true)
        }
    }

    @Test(arguments: [0, 3])
    func aSecureFieldShowingAnotherLengthFails(_ count: Int) {
        do {
            _ = try report("dummy-1", readBack: masks(count), secure: true)
            Issue.record("\(count) masks were accepted for seven characters")
        } catch {
            #expect(error.localizedDescription.contains("focus:<element>"))
        }
    }

    @Test func aPlainFieldIsCheckedForMovement() throws {
        #expect(try report("5", readBack: "5").contains("not proof the app committed it"))
        #expect(try report("5", readBack: "$5.00").contains("reformatted"))
        #expect(throws: LoupeError.self) { try report("5", before: "4", readBack: "4") }
        #expect(throws: Never.self) { try report("4", before: "4", readBack: "4") }
    }
}
