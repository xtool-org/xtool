//
//  GrandSlamTwoFactorAuthenticateOperation.swift
//  XKit
//
//  Created by Kabir Oberai on 20/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import XUtils
import Foundation

public protocol TwoFactorAuthDelegate: AnyObject, Sendable {
    func fetchCode() async -> String?
}

struct GrandSlamTwoFactorAuthenticateOperation {

    enum Error: Swift.Error, LocalizedError {
        case incorrectVerificationCode
        case userCancelled

        var errorDescription: String? {
            switch self {
            case .incorrectVerificationCode:
                return NSLocalizedString(
                    "apple_id_2fa.error.incorrect_code",
                    value: "Incorrect verification code.",
                    comment: ""
                )
            case .userCancelled:
                return NSLocalizedString(
                    "apple_id_2fa.error.user_cancelled",
                    value: "Verification was cancelled.",
                    comment: ""
                )
            }
        }
    }

    let client: GrandSlamClient
    let mode: GrandSlamAuthMode?
    let loginData: GrandSlamLoginData
    unowned let delegate: TwoFactorAuthDelegate

    private func performSMSAuth() async throws {
        // TODO: parse phone number list from o=complete req?
        let phoneNumberID = 1
        do {
            try await client.send(GrandSlamSMSAuthRequest(loginData: loginData, phoneNumberID: phoneNumberID))
        } catch let error as HTTPResponseError where error.status.code == 403 {
            d.out.print("""
            warning: Could not send verification code via SMS. Falling back to trusted device authentication...
            """)
            try await performTrustedDeviceAuth()
            return
        }
        try await validateCode(phoneNumberID: phoneNumberID)
    }

    private func validateCode(phoneNumberID: Int? = nil) async throws {
        guard let code = await self.delegate.fetchCode() else { throw Error.userCancelled }
        let request: any GrandSlamRequest = if let phoneNumberID {
            GrandSlamValidateSMSRequest(
                loginData: loginData,
                phoneNumberID: phoneNumberID,
                verificationCode: code
            )
        } else {
            GrandSlamValidateRequest(loginData: loginData, verificationCode: code)
        }
        do {
            _ = try await client.send(request)
        } catch let error as GrandSlamOperationError where error.code == -21669 {
            throw Error.incorrectVerificationCode
        }
    }

    private func performTrustedDeviceAuth() async throws {
        let request = GrandSlamTrustedDeviceRequest(loginData: loginData)
        do {
            try await client.send(request)
        } catch let error as HTTPResponseError where error.status.code == 403 {
            d.out.print("""
            warning: Could not send verification code. Generate one manually.
                     See https://github.com/xtool-org/xtool/discussions/368
            """)
        }
        try await validateCode()
    }

    func perform() async throws {
        switch mode {
        case .secondaryAuth:
            try await self.performSMSAuth()
        case .trustedDeviceSecondaryAuth:
            try await self.performTrustedDeviceAuth()
        case .repair: // should be handled in GrandSlamAuthenticateOperation
            return
        case nil: // means 2FA was automatically requested
            try await validateCode()
        }
    }

}
