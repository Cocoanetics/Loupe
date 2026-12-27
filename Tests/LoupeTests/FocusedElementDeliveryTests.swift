import Foundation
import Testing

struct FocusedElementDeliveryTests {
    private let window: [String: Any] = ["id": "e/0", "rawRole": "window", "identifier": "form",
        "frame": ["x": 0.0, "y": 0.0, "width": 400.0, "height": 800.0]]

    @Test func keyboardScrollKeepsIdentityWithoutReusingOldPoint() throws {
        let reference = try #require(DescribedElement(["id": "e/0/0", "rawRole": "textField",
            "identifier": "title", "label": "Title", "x": 200.0, "y": 650.0, "owningWindow": window]))
        var field: [String: Any] = ["id": "e/0/0", "rawRole": "textField", "identifier": "title",
            "label": "Title", "focused": true,
            "frame": ["x": 20.0, "y": 200.0, "width": 360.0, "height": 40.0]]
        func tree(_ field: [String: Any], owner: [String: Any]) -> [String: Any] {
            var owner = owner
            owner["children"] = [field]
            return ["id": "e", "children": [owner]]
        }
        #expect(reference.currentPath(in: tree(field, owner: window)) == nil)
        #expect(reference.currentPath(in: tree(field, owner: window), afterFocus: true) == "e/0/0")
        field["focused"] = false
        #expect(reference.currentPath(in: tree(field, owner: window), afterFocus: true) == nil)
        field["focused"] = true
        field["identifier"] = "other"
        #expect(reference.currentPath(in: tree(field, owner: window), afterFocus: true) == nil)
        field["identifier"] = "title"
        var replacement = window
        replacement["identifier"] = "replacement"
        #expect(reference.currentPath(in: tree(field, owner: replacement), afterFocus: true) == nil)
    }
}
