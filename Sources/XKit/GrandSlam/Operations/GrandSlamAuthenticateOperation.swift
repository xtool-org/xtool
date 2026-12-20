//
//  GrandSlamAuthenticateOperation.swift
//  XKit
//
//  Created by Kabir Oberai on 20/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation
import Crypto

struct GrandSlamAuthenticateOperation {

    enum Error: Swift.Error, LocalizedError {
        case internalError
        case failedSecondaryAuth

        var errorDescription: String? {
            switch self {
            case .internalError:
                return NSLocalizedString(
                    "apple_id_auth.error.internal",
                    value: "An internal authentication error occurred.",
                    comment: ""
                )
            case .failedSecondaryAuth:
                return NSLocalizedString(
                    "apple_id_auth.error.failed_secondary_auth",
                    value: "Could not complete 2-factor authentication.",
                    comment: ""
                )
            }
        }
    }

    private struct Response: Decodable {
        let statusCode: Int
        let url: String?

        private enum CodingKeys: String, CodingKey {
            case statusCode = "status-code"
            case url
        }
    }

    private let decoder = PropertyListDecoder()

    let client: GrandSlamClient
    /// Reset authority captured when the login began; the
    /// re-authentication after 2FA reuses it rather than
    /// recapturing whatever epoch is current then.
    let resetAuthority: String?
    let username: String
    let password: String
    unowned let twoFactorDelegate: TwoFactorAuthDelegate

    private func authenticateTwoFactor(
        mode: GrandSlamAuthMode?,
        loginData: GrandSlamLoginData,
        retryBudget: GrandSlamRetryBudget
    ) async throws -> GrandSlamLoginData {
        let operation = GrandSlamTwoFactorAuthenticateOperation(
            client: client,
            resetAuthority: resetAuthority,
            mode: mode,
            loginData: loginData,
            delegate: twoFactorDelegate
        )
        try await operation.perform()
        return try await authenticate(
            isRetry: true, retryBudget: retryBudget
        )
    }

    private func authenticate(
        isRetry: Bool,
        retryBudget: GrandSlamRetryBudget
    ) async throws -> GrandSlamLoginData {
        while true {
            do {
                return try await authenticateOnce(
                    isRetry: isRetry, retryBudget: retryBudget
                )
            } catch let failure
                as GrandSlamClient.TransientRequestFailure {
                // Only a transient failure of the complete
                // request itself reaches here (see
                // authenticateOnce): the exchange restarts
                // from a fresh init instead of replaying
                // the cookie and proof. The restart draws
                // from the same budget as init retries, so
                // the nested loops share five retries in
                // total instead of multiplying.
                guard let retry = await retryBudget.nextRetry()
                else { throw failure.underlying }
                try await Task.sleep(
                    for: .seconds(
                        GrandSlamRetry.waitSeconds(attempt: retry)
                    )
                )
            }
        }
    }

    private func authenticateOnce(
        isRetry: Bool,
        retryBudget: GrandSlamRetryBudget
    ) async throws -> GrandSlamLoginData {
        var srpClient = SRPClient()

        srpClient.add(string: GrandSlamAuthInitRequest.protocols.joined(separator: ","))
        srpClient.add(string: "|")

        let publicKey = srpClient.publicKey()
        let initRequest = GrandSlamAuthInitRequest(username: username, publicKey: publicKey)
        let initResponse = try await client.send(
            initRequest,
            resetAuthority: resetAuthority,
            retryBudget: retryBudget
        )

        srpClient.add(string: "|")
        srpClient.add(string: initResponse.selectedProtocol.rawValue)

        let m1Data = try srpClient.processChallenge(
            withUsername: username,
            password: password,
            salt: initResponse.salt,
            iterations: initResponse.iterations,
            isLegacyProtocol: initResponse.selectedProtocol == .s2k_fo,
            serverPublicKey: initResponse.serverPublicKey
        )

        let completeRequest = GrandSlamAuthCompleteRequest(
            username: username, cookie: initResponse.cookie, m1Data: m1Data
        )
        // The marking send preserves whether a transient
        // failure came from the complete request itself
        // or from preparing it: only the former restarts
        // the exchange (in authenticate above), while a
        // preparation failure propagates directly instead
        // of restarting preparation with fresh budgets,
        // and a non-transient rejection (wrong password,
        // replay refusal) propagates so credentials are
        // never resubmitted on it.
        let completeResponse = try await client
            .sendMarkingTransientFailure(
                completeRequest,
                resetAuthority: resetAuthority,
                retryBudget: retryBudget
            )

        srpClient.add(string: "|")
        srpClient.add(data: completeResponse.encryptedResponse)
        srpClient.add(string: "|")
        completeResponse.sc.map { srpClient.add(data: $0) }
        srpClient.add(string: "|")

        guard srpClient.verify(hamk: completeResponse.hamk) && srpClient.verify(negProto: completeResponse.negProto)
            else { throw Error.internalError }

        let rawLoginResponse = try srpClient.decrypt(cbc: completeResponse.encryptedResponse)

        let response = try decoder.decode(Response.self, from: rawLoginResponse)

        let loginData = try decoder.decode(GrandSlamLoginData.self, from: rawLoginResponse)

        if response.statusCode == 409 {
            // 2FA
            guard !isRetry else { throw Error.failedSecondaryAuth }
            let authMode = response.url.flatMap { GrandSlamAuthMode(rawValue: $0) }
            if authMode == .repair {
                return loginData
            }
            return try await authenticateTwoFactor(
                mode: authMode,
                loginData: loginData,
                retryBudget: retryBudget
            )
        }

        return loginData
    }

    func authenticate() async throws -> GrandSlamLoginData {
        // One budget for the whole authentication,
        // including the re-authentication after 2FA.
        try await authenticate(
            isRetry: false, retryBudget: GrandSlamRetryBudget()
        )
    }

}
