import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

/// What an app may do between being described and being touched.
enum ScreenChange: CaseIterable { case clock, progress, animation, keyboard, digitsInItsOwnLabel }

// The way of a touch from the host to the runner, without a simulator. DescribedElement.swift in this
// folder is a link to the runner's source, so the code that decides is the runner's own.
//
// The descriptions are written by hand in the runner's format. Recorded, on an iPhone 18 Pro with
// iOS 27.2, are only the home screen's 13 windows and their frames.
extension SimGeometryTests {
    @Suite struct SimChangingWindowTests {
        /// Only the element has to stay where it is. Everything else may change before the touch.
        @Test(arguments: ScreenChange.allCases)
        func touchGetsThrough(_ change: ScreenChange) async throws {
            let isTimer = change == .digitsInItsOwnLabel
            let fixture = GeometryFixture()
            try await press(isTimer ? "Timer 0:59" : "Save", in: fixture, timerApp(), then: timerApp(change))
            #expect(fixture.requestedElements.value.count == 2)
            #expect(fixture.elementWindow.value == "window-0")
            let touch = try #require(fixture.actions.value.first)
            #expect(touch["x"] as? Double == 201)
            #expect(touch["y"] as? Double == (isTimer ? 522 : 422))
        }

        @Test(arguments: [340, 460.0])
        func movedButtonIsNotTouched(_ y: Double) async throws {
            try await expectRefusal("Save", timerApp(), then: timerApp(saveAt: y))
        }

        /// The next window gets the banner's number, and its button the banner's place in the tree and
        /// on the screen.
        @Test func bannerThatHasGoneIsNotReplaced() async throws {
            let screen = homeScreen(banner: true)
            #expect(DescribedTree.windows(in: screen).count == 14)
            try await expectRefusal("Parcel arrived", screen, then: homeScreen(banner: false))
        }

        /// The windows after the banner get other numbers when it goes, and stay reachable.
        @Test func windowIsFoundUnderItsNewNumber() async throws {
            let fixture = GeometryFixture()
            try await press("Window 11", in: fixture, homeScreen(banner: true), then: homeScreen(banner: false))
            #expect(fixture.elementWindow.value == "window-11")
            #expect(fixture.actions.value.count == 1)
        }

        /// Rows that differ only in their number are different rows once they have moved.
        @Test func numberedRowIsNotReplacedByAnother() async throws {
            func list(_ rows: ClosedRange<Int>) -> [String: Any] {
                app([window(rows.map { node("cell", y: Double($0 - rows.lowerBound) * 44, label: "Row \($0)") })])
            }
            try await expectRefusal("Row 2", list(1...5), then: list(0...4))
        }

        /// Every row has the same button. The one of another row must not take its place, whether a row
        /// has come in above or the row itself has gone.
        @Test(arguments: [["Eve", "Ann", "Ben"], ["Ben", "Cleo"]])
        func buttonOfAnotherRowIsNotTouched(_ now: [String]) async throws {
            func chats(_ names: [String]) -> [String: Any] {
                app([window(names.enumerated().map { index, name in
                    node("cell", y: Double(index) * 44, [node("staticText", y: Double(index) * 44, label: name),
                                                         node("button", y: Double(index) * 44, label: "Delete")])
                })])
            }
            let fixture = GeometryFixture()
            try await press("Delete", in: fixture, chats(["Ann", "Ben", "Cleo"]), then: chats(["Ann", "Ben"]))
            #expect(fixture.actions.value.count == 1)
            try await expectRefusal("Delete", chats(["Ann", "Ben", "Cleo"]), then: chats(now))
        }

        @Test func clockInItsRowMayRun() async throws {
            func timers(_ left: String) -> [String: Any] {
                app([window([node("cell", y: 0, [node("staticText", y: 0, label: left),
                                                 node("button", y: 0, label: "Stop")])])])
            }
            let fixture = GeometryFixture()
            try await press("Stop", in: fixture, timers("0:59 left"), then: timers("0:58 left"))
            #expect(fixture.actions.value.count == 1)
        }

        @Test func elementWithoutANameIsKnownByItsPlaceOnly() async throws {
            let nameless = node("image", y: 100), other = node("button", y: 300, label: "Other")
            let fixture = GeometryFixture()
            let screen = app([window([nameless, other])])
            try await press("e/0/0", in: fixture, screen, then: app([window([nameless])]))
            #expect(fixture.actions.value.count == 1)
            try await expectRefusal("e/0/0", screen, then: app([window([other, nameless])]))
        }

        /// XCUI doesn't count alerts among the windows.
        @Test func alertBelongsToItsWindow() async throws {
            let alert = node("alert", y: 300, height: 200, [node("button", y: 440, label: "OK")])
            let fixture = GeometryFixture()
            let screen = app([window([]), window([node("staticText", y: 100, label: "Behind"), alert])])
            try await press("OK", in: fixture, screen, then: screen)
            #expect(fixture.elementWindow.value == "window-1")
            #expect(DescribedTree.windowIndex(containing: "e/2", in: screen) == nil)
        }

        // MARK: - The way of a touch

        private func press(
            _ element: String, in fixture: GeometryFixture, _ described: [String: Any], then now: [String: Any]
        ) async throws {
            fixture.screens.value = [described, now]
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            _ = try await SimDriver().performViaBridge(.press(node: element), via: bridge)
        }

        private func expectRefusal(
            _ element: String, _ described: [String: Any], then now: [String: Any]
        ) async throws {
            let fixture = GeometryFixture()
            let error = await #expect(throws: LoupeError.self) {
                try await press(element, in: fixture, described, then: now)
            }
            #expect(error?.errorDescription?.contains("stale element") == true)
            #expect(fixture.actions.value.isEmpty)
        }

        // MARK: - Descriptions

        /// An app that never stands still: a clock, an upload, an animated image, and two buttons.
        private func timerApp(_ change: ScreenChange? = nil, saveAt y: Double = 400) -> [String: Any] {
            let content = [
                node("staticText", y: 100, label: change == .clock ? "Elapsed 0:02" : "Elapsed 0:01"),
                node("progressIndicator", y: 150, label: "Upload", value: change == .progress ? "11%" : "10%"),
                node("image", y: change == .animation ? 200.333 : 200, label: "Loading"),
                node("button", y: y, label: "Save", identifier: "save"),
                node("button", y: 500, label: change == .digitsInItsOwnLabel ? "Timer 1:00" : "Timer 0:59")
            ]
            let keyboard = window([node("keyboard", y: 583, height: 291)])
            return app([window(content)] + (change == .keyboard ? [keyboard] : []))
        }

        /// All windows fill the display, except for the eighth. The banner has one more, the fourth.
        private func homeScreen(banner: Bool) -> [String: Any] {
            var windows = (0..<13).map { index in
                let content = [node("button", y: 60, label: "Window \(index)")]
                return index == 7 ? window(content, width: 134, height: 291.33) : window(content)
            }
            if banner {
                let content = node("button", y: 60, label: "Parcel arrived", identifier: "NotificationShortLookView")
                windows.insert(window([content]), at: 3)
            }
            return app(windows)
        }

        /// The description of an app with these windows. An element's id is its place in the tree.
        private func app(_ windows: [[String: Any]]) -> [String: Any] {
            func placed(_ node: [String: Any], at path: String) -> [String: Any] {
                let children = node["children"] as? [[String: Any]] ?? []
                return node.merging([
                    "id": path, "children": children.enumerated().map { placed($1, at: "\(path)/\($0)") }
                ]) { $1 }
            }
            return placed(node("application", y: 0, height: 874, windows), at: "e")
        }

        private func window(
            _ content: [[String: Any]], width: Double = 402, height: Double = 874
        ) -> [String: Any] {
            node("window", y: 0, width: width, height: height, content)
        }

        private func node(
            _ type: String, y: Double, width: Double = 402, height: Double = 44, label: String? = nil,
            value: String? = nil, identifier: String? = nil, _ children: [[String: Any]] = []
        ) -> [String: Any] {
            var node: [String: Any] = [
                "role": type, "rawRole": type, "enabled": true, "focused": false, "actions": ["press"],
                "frame": ["x": 0, "y": y, "width": width, "height": height] as [String: Double],
                "children": children
            ]
            node["label"] = label
            node["value"] = value
            node["identifier"] = identifier
            return node
        }
    }
}
