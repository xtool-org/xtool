import XCLIUtils
import XUtils
import Foundation
import XKit

enum AuthToken: Codable, CustomStringConvertible {
    struct Xcode: Codable {
        var appleID: String
        var adsid: String
        var token: String
        var expiry: Date
        var teamID: String
        var anisetteProviderID: String?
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

    private static let storageKey = "XTLAuthToken"
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static let otherAnisetteProviderMessage = """
    Your saved login was created with a different Anisette provider than the one xtool is using now. \
    Please log in again with `xtool auth`. To keep using the previous login instead, set \
    XTL_ANISETTE_PROVIDER to the provider it was created with (`omnisette` if you logged in \
    before xtool generated Anisette data locally).
    """

    static func saved(
        missingMessage: String = "Please log in with `xtool auth` before running this command."
    ) throws -> Self {
        switch try load() {
        case .token(let token):
            return token
        case .otherAnisetteProvider:
            throw Console.Error(otherAnisetteProviderMessage)
        case .none:
            throw Console.Error(missingMessage)
        }
    }

    /// Whether any login is stored, even one made with another Anisette provider.
    static func isStored() throws -> Bool {
        try d.keyValueStorage.data(forKey: storageKey) != nil
    }

    enum Loaded {
        case none
        case token(AuthToken)
        /// Kept rather than deleted, so switching `XTL_ANISETTE_PROVIDER` back restores it.
        case otherAnisetteProvider
    }

    static func load() throws -> Loaded {
        guard let data = try d.keyValueStorage.data(forKey: storageKey) else {
            return .none
        }
        let decoded = try decoder.decode(AuthToken.self, from: data)
        switch decoded {
        case .xcode(let xcode):
            guard xcode.anisetteProviderID == d.anisetteDataProvider.providerID else {
                return .otherAnisetteProvider
            }
        case .appStoreConnect:
            break
        }
        return .token(decoded)
    }

    static func clear() throws {
        try d.keyValueStorage.setData(nil, forKey: storageKey)
    }

    func save() throws {
        let data = try Self.encoder.encode(self)
        try d.keyValueStorage.setData(data, forKey: Self.storageKey)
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
