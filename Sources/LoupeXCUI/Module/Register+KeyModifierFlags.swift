import SwiftScriptInterpreter

extension XCUIModule {
    func registerKeyModifierFlags(into interpreter: Interpreter) {
        for type in KeyModifierFlags.typeNames {
            for (name, flags) in KeyModifierFlags.members {
                interpreter.bridges["static let \(type).\(name)"] = .staticValue(
                    .opaque(typeName: KeyModifierFlags.typeName, value: flags))
            }
            for name in ["capsLock", "alphaShift"] {
                interpreter.bridges["static let \(type).\(name)"] = .staticComputed {
                    // Keep unsupported SDK constants visible with an explicit remedy.
                    _ = try KeyModifierFlags.named(name)
                    return .void
                }
            }
        }
    }
}
