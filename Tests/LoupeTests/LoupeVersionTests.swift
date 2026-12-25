import Testing

@testable import LoupeMCP

@Suite("Version")
struct LoupeVersionTests {

    /// `@MCPServer` only takes a literal, which is easily forgotten in a release.
    @Test func serversIntroduceThemselvesWithLoupesVersion() {
        let server = LoupeMCPServer()
        #expect(server.serverVersion == LoupeVersion.current)
        #expect(LoupeBoundedServer(server).serverVersion == LoupeVersion.current)
    }
}
