import Foundation
import Testing
@testable import XKit

struct AnisetteURLOverrideTests {
    @Test(arguments: [
        "https://ani.sidestore.io",
        "https://ani.example.com:8443/base",
        "http://localhost:6969",
        "http://127.0.0.1:6969",
        "http://[::1]:6969",
    ])
    func acceptsHTTPSAndLoopbackHTTP(value: String) throws {
        let url = try OmnisetteADIProvider.overrideURL(value).get()
        #expect(url.absoluteString == value)
    }

    @Test(arguments: ["ani.sidestore.io", "ftp://ani.example.com", "https://", "/v3"])
    func rejectsNonAbsoluteURLs(value: String) {
        #expect(OmnisetteADIProvider.overrideURL(value) == .failure(.notAbsolute))
    }

    @Test(arguments: ["http://ani.example.com", "http://user:pass@remote.example"])
    func rejectsRemoteCleartext(value: String) {
        #expect(OmnisetteADIProvider.overrideURL(value) == .failure(.cleartextRemote))
    }

    @Test func redactsCredentials() throws {
        let url = try #require(URL(string: "https://user:secret@ani.example.com:8443/base"))
        let shown = OmnisetteADIProvider.redacted(url)
        #expect(!shown.contains("secret"))
        #expect(!shown.contains("user"))
        #expect(shown == "https://ani.example.com:8443/base")
    }
}
