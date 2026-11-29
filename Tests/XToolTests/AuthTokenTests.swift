import Foundation
import Dependencies
import Testing
import XCLIUtils
import XUtils
@testable import XKit
@testable import XToolSupport

struct AuthTokenTests {
    private struct StubAnisetteProvider: AnisetteDataProvider {
        var providerID: String?

        func deviceInfo() async throws -> DeviceInfo {
            DeviceInfo(deviceID: "device", clientInfo: "client", akdUserAgent: "agent")
        }

        func fetchAnisetteData() async throws -> AnisetteData {
            throw CancellationError()
        }
    }

    private static func sampleXcodeToken(providerID: String?) -> AuthToken {
        .xcode(.init(
            appleID: "user@example.com",
            adsid: "adsid",
            token: "secret",
            expiry: Date(timeIntervalSince1970: 1_800_000_000),
            teamID: "TEAM123",
            anisetteProviderID: providerID
        ))
    }

    @Test func preservesTokenAcrossAnisetteProviderSwitch() throws {
        let storage = MemoryKeyValueStorage()

        try withDependencies {
            $0.keyValueStorage = storage
            $0.anisetteDataProvider = StubAnisetteProvider(providerID: "mac-omnisette")
        } operation: {
            try Self.sampleXcodeToken(providerID: "mac-omnisette").save()
            guard case .token = try AuthToken.load() else {
                Issue.record("Expected token for matching provider")
                return
            }
        }

        try withDependencies {
            $0.keyValueStorage = storage
            $0.anisetteDataProvider = StubAnisetteProvider(providerID: "local-anisette-v1")
        } operation: {
            guard case .otherAnisetteProvider = try AuthToken.load() else {
                Issue.record("Expected otherAnisetteProvider for mismatched provider")
                return
            }
            #expect(try AuthToken.isStored())
            #expect(throws: Console.Error.self) {
                _ = try AuthToken.saved()
            }
            #expect(try AuthToken.isStored())
        }

        try withDependencies {
            $0.keyValueStorage = storage
            $0.anisetteDataProvider = StubAnisetteProvider(providerID: "mac-omnisette")
        } operation: {
            let restored = try AuthToken.saved()
            guard case .xcode(let data) = restored else {
                Issue.record("Expected restored xcode token")
                return
            }
            #expect(data.appleID == "user@example.com")
        }
    }

    @Test func appStoreConnectTokenIgnoresAnisetteProvider() throws {
        let storage = MemoryKeyValueStorage()
        let asc = AuthToken.appStoreConnect(.init(id: "KEY", issuerID: "ISSUER", pem: "PEM"))

        try withDependencies {
            $0.keyValueStorage = storage
            $0.anisetteDataProvider = StubAnisetteProvider(providerID: "local-anisette-v1")
        } operation: {
            try asc.save()
            guard case .appStoreConnect(let data) = try AuthToken.saved() else {
                Issue.record("Expected App Store Connect token")
                return
            }
            #expect(data.id == "KEY")
        }
    }

    @Test func directoryStorageWritesAtomicallyAndIgnoresMissingDelete() throws {
        let tmp = try TemporaryDirectory(name: "directory-storage")
        let dir = tmp.url.appendingPathComponent("persistent")

        try withDependencies {
            $0.persistentDirectory = dir
        } operation: {
            let storage = DirectoryStorage()
            #expect(try storage.data(forKey: "missing") == nil)
            try storage.setData(nil, forKey: "missing")
            #expect(!FileManager.default.fileExists(atPath: dir.path))

            try storage.setData(Data("hello".utf8), forKey: "key")
            #expect(try storage.data(forKey: "key") == Data("hello".utf8))

            try storage.setData(nil, forKey: "key")
            #expect(try storage.data(forKey: "key") == nil)
            try storage.setData(nil, forKey: "key")
        }
    }
}
