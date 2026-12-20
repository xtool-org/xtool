import XCLIUtils
import XUtils
import Foundation
import XKit
import Dependencies

enum AuthToken: Codable, CustomStringConvertible {
    struct Xcode: Codable {
        var appleID: String
        var adsid: String
        var token: String
        var expiry: Date
        var teamID: String
        var anisetteProviderID: String?
        /// Reset epoch the login was bound to. Forgetting
        /// the device advances the epoch, which invalidates
        /// this token even if deleting it afterwards fails.
        /// Nil only in tokens saved before the binding
        /// existed; those are not accepted where the
        /// provider has an epoch.
        var resetAuthority: String?
    }

    struct AppStoreConnect: Codable {
        var id: String
        var issuerID: String
        var pem: String
    }

    case appStoreConnect(AppStoreConnect)
    case xcode(Xcode)

    var description: String {
        switch self {
        case .appStoreConnect(let data):
            """
            - ASC key ID: \(data.id)
            - Issuer ID: \(data.issuerID)
            """
        case .xcode(let data):
            """
            - Apple ID: \(data.appleID)
            - Team ID: \(data.teamID)
            - Token expiry: \(data.expiry.formatted(.dateTime))
            """
        }
    }
}

extension AuthToken {

    private static var storage: KeyValueStorage {
        @Dependency(\.keyValueStorage) var storage
        return storage
    }

    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static func saved() throws -> Self {
        guard let token = try savedIfPresent() else {
            throw Console.Error("Please log in with `xtool auth` before running this command.")
        }
        return token
    }

    static func savedIfPresent() throws -> Self? {
        guard let data = try storage.data(forKey: "XTLAuthToken") else {
            return nil
        }
        let decoded = try decoder.decode(AuthToken.self, from: data)
        switch decoded {
        case .xcode(let xcode):
            @Dependency(\.anisetteDataProvider) var anisetteProvider
            // A token from a forgotten epoch is not
            // accepted, however it survived: the reset
            // commit itself invalidates it, so a failed
            // token deletion after the reset cannot leave
            // it usable. An unreadable epoch also fails
            // closed: the read error propagates instead
            // of reporting that login is required, so the
            // caller sees the storage failure. The stored
            // token is left in place either way: this
            // read may be stale by the time it decides,
            // and deleting then could remove a
            // replacement a concurrent login just saved.
            // Rejecting without deleting also keeps this
            // read free of writes.
            let authority = try anisetteProvider.resetAuthority
            guard xcode.anisetteProviderID
                    == anisetteProvider.providerID,
                  xcode.resetAuthority == authority
            else { return nil }
        case .appStoreConnect:
            break
        }
        return decoded
    }

    static func clear() throws {
        try Self.storage.setData(nil, forKey: "XTLAuthToken")
    }

    /// Deletes whatever credentials are stored, without
    /// validating them first, and reports whether any
    /// were present. Explicit logout uses this so a
    /// token the read-only lookup rejects — a legacy
    /// token with no reset authority, one from a
    /// forgotten epoch or another provider, or bytes
    /// that no longer decode — can still be removed
    /// instead of being left stored behind an "Already
    /// logged out" report. Ordinary reads never delete:
    /// only this explicit path does, and a deletion
    /// failure propagates to its caller.
    static func clearStored() throws -> Bool {
        guard try storage.data(forKey: "XTLAuthToken") != nil
        else { return false }
        try clear()
        return true
    }

    func save() throws {
        let data = try Self.encoder.encode(self)
        try Self.storage.setData(data, forKey: "XTLAuthToken")
    }

    func authData() -> DeveloperAPIAuthData {
        switch self {
        case .appStoreConnect(let data):
            return .appStoreConnect(.init(id: data.id, issuerID: data.issuerID, pem: data.pem))
        case .xcode(let data):
            return .xcode(.init(
                loginToken: DeveloperServicesLoginToken(
                    adsid: data.adsid,
                    token: data.token,
                    expiry: data.expiry
                ),
                teamID: .init(rawValue: data.teamID)
            ))
        }
    }

}
