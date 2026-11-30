import SwiftUI

@main
struct TaskDemoApp: App {
    @StateObject private var store = TaskStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .background {
                    if ProcessInfo.processInfo.arguments.contains("-loupe-audit") {
                        AuditSceneProbe().frame(width: 1, height: 1)
                    }
                }
        }
    }
}

/// Source-only, opt-in diagnostics. Reads the target scene, never the test runner's scene.
/// The transparent accessibility element adds no visible UI or production sizing policy.
private struct AuditSceneProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> AuditSceneView { AuditSceneView() }
    func updateUIView(_ uiView: AuditSceneView, context: Context) {}
}

private final class AuditSceneView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityIdentifier = "audit-scene"
        accessibilityLabel = "Audit scene diagnostics"
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if ProcessInfo.processInfo.arguments.contains("-loupe-audit-minimum") {
            window?.windowScene?.sizeRestrictions?.minimumSize = CGSize(width: 700, height: 500)
        }
    }

    override var accessibilityValue: String? {
        get {
            guard let window, let scene = window.windowScene else { return nil }
            let orientation: String
            switch scene.effectiveGeometry.interfaceOrientation {
                case .portrait: orientation = "portrait"
                case .portraitUpsideDown: orientation = "portrait-upside-down"
                case .landscapeLeft: orientation = "landscape-left"
                case .landscapeRight: orientation = "landscape-right"
                default: orientation = "unknown"
            }
            let frame = window.convert(window.bounds, to: scene.screen.coordinateSpace)
            let info = Bundle.main.infoDictionary ?? [:]
            let value: [String: Any] = [
                "interfaceOrientation": orientation,
                "sceneWidth": window.bounds.width, "sceneHeight": window.bounds.height,
                "screenX": frame.minX, "screenY": frame.minY,
                "horizontalSizeClass": traitCollection.horizontalSizeClass == .compact ? "compact" : "regular",
                "resizingSupported": scene.sizeRestrictions != nil,
                "minimumWidth": scene.sizeRestrictions?.minimumSize.width ?? 0,
                "appVersion": info["CFBundleShortVersionString"] as? String ?? "unset",
                "appBuild": info["CFBundleVersion"] as? String ?? "unset",
                "diagnosticsRevision": 1
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {}
    }
}

/// One task. `id` doubles as the accessibility identifier, which is what makes
/// the list addressable from a script without depending on the visible title.
struct TaskItem: Identifiable, Hashable {
    let id: String
    var title: String
    var notes: String
    var isDone: Bool
    var priority: Int
}

@MainActor
final class TaskStore: ObservableObject {
    @Published var tasks: [TaskItem]

    init() {
        tasks = (1...12).map {
            TaskItem(
                id: "task-\($0)",
                title: "Task \($0)",
                notes: "Notes for task \($0)",
                isDone: $0 % 4 == 0,
                priority: $0 % 3)
        }
    }

    func add(title: String) {
        let next = tasks.count + 1
        tasks.insert(
            TaskItem(id: "task-\(next)", title: title, notes: "", isDone: false, priority: 1),
            at: 0)
    }

    func toggle(_ id: String) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[index].isDone.toggle()
    }
}
