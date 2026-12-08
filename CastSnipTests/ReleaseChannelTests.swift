import Testing
@testable import CastSnip

@Suite("Release channel")
struct ReleaseChannelTests {

    @Test("Open source offers GitHub updates and the App Store does not")
    func githubUpdatesFollowTheChannel() {
        #expect(ReleaseChannel.openSource.offersGitHubUpdates)
        #expect(!ReleaseChannel.appStore.offersGitHubUpdates)
    }

    @Test("The tested build matches its channel")
    func testedBuildMatchesItsChannel() {
        #if APP_STORE
        #expect(ReleaseChannel.current == .appStore)
        #expect(!ReleaseChannel.current.offersGitHubUpdates)
        #elseif OPEN_SOURCE
        #expect(ReleaseChannel.current == .openSource)
        #expect(ReleaseChannel.current.offersGitHubUpdates)
        #else
        Issue.record("CastSnipTests defines neither OPEN_SOURCE nor APP_STORE")
        #endif
    }
}
