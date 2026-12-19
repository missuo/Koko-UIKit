import Foundation
import Testing
@testable import KokoShared

@Suite struct DeepLinkTests {
    @Test(arguments: [DeepLink.home, .transfers, .camera(UUID())])
    func roundTrips(_ link: DeepLink) {
        #expect(DeepLink(url: link.url) == link)
    }

    @Test func rejectsForeignURLs() throws {
        #expect(DeepLink(url: try #require(URL(string: "https://example.com/home"))) == nil)
        #expect(DeepLink(url: try #require(URL(string: "koko://camera/not-a-uuid"))) == nil)
    }

    @Test func stateRoundTripsThroughJSON() throws {
        let state = CameraActivityState(
            phase: .transferring,
            lastFixAt: Date(timeIntervalSince1970: 1_797_675_630),
            placeName: "Shibuya",
            transfer: .init(completed: 3, total: 12)
        )
        let decoded = try JSONDecoder().decode(CameraActivityState.self, from: JSONEncoder().encode(state))
        #expect(decoded == state)
    }
}
