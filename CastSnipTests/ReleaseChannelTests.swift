import Testing
@testable import CastSnip

@Suite("Release channel")
struct ReleaseChannelTests {

    @Test("Open source offers GitHub updates and the App Store does not")
    func githubUpdatesFollowTheChannel() {
        #expect(ReleaseChannel.openSource.offersGitHubUpdates)
        #expect(!ReleaseChannel.appStore.offersGitHubUpdates)
    }

    @Test("The tested build is the open-source channel")
    func testedBuildIsOpenSource() {
        #expect(ReleaseChannel.current == .openSource)
        #expect(ReleaseChannel.current.offersGitHubUpdates)
    }
}
