import Foundation
import Testing
@testable import XKit

struct AnisetteServerConfigurationTests {
    @Test
    func defaultsToUpstreamServer() throws {
        let url = try AnisetteServerConfiguration.baseURL(environment: [:])
        #expect(url == AnisetteServerConfiguration.defaultBaseURL)
    }

    @Test(arguments: [
        "https://ani.sidestore.app",
        "https://anisette.lillq.me",
        "http://localhost:6969",
    ])
    func acceptsHTTPAndHTTPSServers(_ raw: String) throws {
        let url = try AnisetteServerConfiguration.baseURL(
            environment: [AnisetteServerConfiguration.environmentVariable: raw]
        )
        #expect(url.absoluteString == raw)
    }

    @Test(arguments: [
        "ani.sidestore.app",
        "ftp://ani.sidestore.app",
        "https://",
    ])
    func rejectsInvalidServers(_ raw: String) {
        #expect(throws: AnisetteServerConfiguration.ConfigurationError.self) {
            try AnisetteServerConfiguration.baseURL(
                environment: [AnisetteServerConfiguration.environmentVariable: raw]
            )
        }
    }

    @Test
    func blankEnvironmentValueUsesDefault() throws {
        let url = try AnisetteServerConfiguration.baseURL(
            environment: [AnisetteServerConfiguration.environmentVariable: "   "]
        )
        #expect(url == AnisetteServerConfiguration.defaultBaseURL)
    }

    @Test
    func providerIDKeepsHistoricalValueForDefaultServer() {
        #expect(AnisetteServerConfiguration.providerID(environment: [:]) == "mac-omnisette")
        #expect(
            AnisetteServerConfiguration.providerID(environment: [
                AnisetteServerConfiguration.environmentVariable:
                    AnisetteServerConfiguration.defaultBaseURL.absoluteString,
            ]) == "mac-omnisette"
        )
    }

    @Test
    func providerIDIsScopedToTheConfiguredServer() {
        let custom = AnisetteServerConfiguration.providerID(environment: [
            AnisetteServerConfiguration.environmentVariable: "https://ani.sidestore.app",
        ])
        #expect(custom != "mac-omnisette")
        #expect(custom.contains("ani.sidestore.app"))
    }
}
