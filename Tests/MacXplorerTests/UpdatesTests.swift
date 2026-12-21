import Testing
@testable import MacXplorer

/// The update check offers a release only when it is really newer than the running copy.
@Suite struct UpdatesTests {
    @Test func comparesVersionsNumberByNumber() {
        #expect(Updates.isNewer("1.2.10", than: "1.2.9"))
        #expect(Updates.isNewer("1.3.0", than: "1.2.9"))
        #expect(Updates.isNewer("2.0.0", than: "1.12.0"))
        #expect(!Updates.isNewer("1.2.2", than: "1.2.2"))
        #expect(!Updates.isNewer("1.2.1", than: "1.2.2"))
    }
}
