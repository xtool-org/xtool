//
//  DeveloperServicesLoginManager.swift
//  XKit
//
//  Created by Kabir Oberai on 10/04/20.
//  Copyright © 2020 Kabir Oberai. All rights reserved.
//

import Foundation
import Dependencies

public struct DeveloperServicesLoginToken: Codable, Sendable {
    public let adsid: String
    public let token: String
    public let expiry: Date

    public init(adsid: String, token: String, expiry: Date) {
        self.adsid = adsid
        self.token = token
        self.expiry = expiry
    }
}

public struct DeveloperServicesLoginManager: Sendable {

    public enum Error: Swift.Error {
        case missingLoginToken
    }

    private let client = GrandSlamClient()

    public init() {}

    private func logIn(
        withLoginData loginData: GrandSlamLoginData,
        resetAuthority: String?
    ) async throws -> DeveloperServicesLoginToken {
        let tokens = try await GrandSlamFetchAppTokensOperation(
            client: client,
            resetAuthority: resetAuthority,
            apps: [.xcode],
            loginData: loginData
        ).perform()
        guard let token = tokens[.xcode]
            else { throw Error.missingLoginToken }
        return .init(adsid: loginData.adsid, token: token.value, expiry: token.expiry)
    }

    /// Logs in bound to `resetAuthority`, which the caller
    /// captures from the anisette provider when the login
    /// begins — before credential or 2FA waits — so every
    /// request of the login, including validation resuming
    /// after a 2FA wait and the re-authentication after it,
    /// is bound to the epoch the login started in. A reset
    /// during the login aborts it instead of being adopted
    /// by a later request.
    public func logIn(
        withUsername username: String,
        password: String,
        twoFactorDelegate: TwoFactorAuthDelegate,
        resetAuthority: String?
    ) async throws -> DeveloperServicesLoginToken {
        let loginData = try await GrandSlamAuthenticateOperation(
            client: client,
            resetAuthority: resetAuthority,
            // GSA requires Apple IDs in lowercase for SRP
            username: username.lowercased(),
            password: password,
            twoFactorDelegate: twoFactorDelegate
        ).authenticate()
        _ = twoFactorDelegate
        return try await self.logIn(
            withLoginData: loginData,
            resetAuthority: resetAuthority
        )
    }

}
