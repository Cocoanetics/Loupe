/// Loupe's version: what `loupe --version` prints, and what Loupe's MCP servers
/// and its host client introduce themselves with.
///
/// Set it in the change that prepares a release. `@MCPServer` only takes a
/// literal, so `LoupeMCPServer` repeats the number; a test compares the two.
public enum LoupeVersion {
    public static let current = "0.2.0"
}
