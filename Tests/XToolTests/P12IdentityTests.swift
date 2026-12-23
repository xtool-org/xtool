import Foundation
import Testing
import XKit

private let fixturePassword = "xtool-test-password"

private func fixtureURL(_ name: String) throws -> URL {
    try #require(Bundle.module.url(forResource: name, withExtension: "p12"))
}

@Test func importsP12Identity() throws {
    let identity = try P12Identity(
        contentsOf: try fixtureURL("test-identity"),
        password: fixturePassword
    )

    let certificate = identity.signingInfo.certificate
    let developerIdentity = try certificate.developerIdentity()
    let teamID = try certificate.teamID()
    #expect(developerIdentity == "Apple Development: xtool tests (TESTTEAM01)")
    #expect(teamID == "TESTTEAM01")

    let key = String(decoding: identity.signingInfo.privateKey.data, as: UTF8.self)
    #expect(key.contains("-----BEGIN PRIVATE KEY-----"))
    #expect(key.contains("-----END PRIVATE KEY-----"))
}

@Test func importsP12IdentityWithEmptyPassword() throws {
    let identity = try P12Identity(
        contentsOf: try fixtureURL("test-identity-empty-password"),
        password: ""
    )
    let teamID = try identity.signingInfo.certificate.teamID()
    #expect(teamID == "TESTTEAM01")
}

@Test func rejectsMissingPrivateKey() throws {
    let url = try fixtureURL("test-certificate-only")
    #expect(throws: P12Identity.Error.missingCertificateOrKey) {
        try P12Identity(contentsOf: url, password: fixturePassword)
    }
}

@Test func rejectsWrongPassword() throws {
    let url = try fixtureURL("test-identity")
    #expect(throws: P12Identity.Error.wrongPassword) {
        try P12Identity(contentsOf: url, password: "not-the-password")
    }
}

@Test func rejectsNonPKCS12Data() {
    #expect(throws: P12Identity.Error.invalidArchive) {
        try P12Identity(data: Data("definitely not a p12".utf8), password: "")
    }
    #expect(throws: P12Identity.Error.invalidArchive) {
        try P12Identity(data: Data(), password: "")
    }
}
