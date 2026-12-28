import ArgumentParser
import LoupeKit
import Testing

@testable import LoupeMCP
@testable import loupe

@Suite("Shorthand action options")
struct ActionFlagsTests {
    private func steps(_ arguments: [String]) throws -> [String] {
        try ActionFlags.parse(arguments).actions().map(\.step)
    }

    @Test(arguments: ["100,100", "screen:100,100", "px:300,300", "n:0.5,0.5"])
    func clickTakesTheFormsOfTheStep(_ value: String) throws {
        let expected = [try UIAction.parse(step: "click:\(value)").step]
        #expect(try steps(["--click", value]) == expected)
        #expect(try ActionRequest(click: value).actions().map(\.step) == expected)
    }

    @Test func scrollAndSetTakeTheFormsOfTheStep() throws {
        #expect(try steps(["--scroll", "0,-400"]) == ["scroll:0.0,-400.0"])
        #expect(try steps(["--scroll", "0,300@sidebar"]) == ["scroll:0.0,300.0@sidebar"])
        #expect(try steps(["--set", "Query=a=b"]) == ["set:Query=a=b"])
    }

    /// The valid `--press` beside each one must not survive on its own.
    @Test(arguments: [
        ("--click", "bogus", "screen:x,y"), ("--click", "foo:1,2", "n:x,y"), ("--click", "1,x,2", "px:x,y"),
        ("--click", "1,2,", "x,y"), ("--click", "nan,1", "x,y"), ("--click", "n:2,0.5", "between 0 and 1"),
        ("--scroll", "bogus", "dx,dy"), ("--scroll", "1", "dx,dy"), ("--set", "bogus", "field=value")
    ])
    func malformedValueFailsTheWholeCommand(_ option: String, _ value: String, _ form: String) throws {
        for arguments in [[option, value], [option, value, "--press", "Save"]] {
            let flags = try ActionFlags.parse(arguments)
            let error = #expect(throws: LoupeError.self, "\(arguments)") { try flags.actions() }
            let message = try #require(error?.localizedDescription)
            #expect(message.contains(value) && message.contains(form), "\(message)")
        }
    }

    @Test func malformedToolArgumentsFailTheCall() {
        #expect(throws: LoupeError.self) { try ActionRequest(press: "Save", scroll: "bogus").actions() }
        #expect(throws: LoupeError.self) { try ActionRequest(press: "Save", setValue: "bogus").actions() }
    }

    @Test func helpListsTheClickForms() {
        let help = LoupeCommand.helpMessage(for: loupe.Act.self, columns: 1000)
        #expect(help.contains("Click at a point: x,y (window points), screen:x,y"))
        #expect(help.contains("px:x,y (window pixels) or n:x,y"))
    }
}
