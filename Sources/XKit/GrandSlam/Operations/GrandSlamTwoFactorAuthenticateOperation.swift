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
        case smsRejected(title: String, message: String)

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
            case .smsRejected(let title, let message):
                return "\(title): \(message)"
            }
        }
    }

    let client: GrandSlamClient
    let mode: GrandSlamAuthMode?
    let loginData: GrandSlamLoginData
    unowned let delegate: TwoFactorAuthDelegate

    private func performSMSAuth() async throws {
        let phoneNumberIDs = (try? await client.send(
            GrandSlamTrustedPhoneNumbersRequest(loginData: loginData)
        )) ?? []
        let preferredPhoneNumberID = phoneNumberIDs.first ?? 1
        let phoneNumberID: Int
        do {
            phoneNumberID = try await sendSMSCode(to: preferredPhoneNumberID)
        } catch let error as HTTPResponseError where error.status.code == 403 {
            d.out.print("""
            warning: Could not send verification code via SMS. Falling back to trusted device authentication...
            """)
            try await performTrustedDeviceAuth()
            return
        } catch Error.smsRejected(let title, let message) {
            d.out.print("""
            warning: Could not send verification code via SMS (\(title): \(message)).
                     Falling back to trusted device authentication...
            """)
            try await performTrustedDeviceAuth()
            return
        }
        try await validateCode(phoneNumberID: phoneNumberID)
    }

    private func sendSMSCode(to phoneNumberID: Int) async throws -> Int {
        do {
            try await client.send(GrandSlamSMSAuthRequest(loginData: loginData, phoneNumberID: phoneNumberID))
            return phoneNumberID
        } catch let error as HTTPResponseError where error.status.code == 412 {
            guard let fallbackPhoneNumberID = Self.smsPhoneNumberID(in: error.body) else { throw error }
            try await client.send(
                GrandSlamSMSAuthRequest(loginData: loginData, phoneNumberID: fallbackPhoneNumberID)
            )
            return fallbackPhoneNumberID
        }
    }

    static func smsPhoneNumberID(in body: String?) -> Int? {
        guard let data = body?.data(using: .utf8) else { return nil }
        return smsPhoneNumberID(in: data)
    }

    static func smsPhoneNumberID(in data: Data) -> Int? {
        struct Response: Decodable {
            struct PhoneNumber: Decodable {
                let id: Int
                let pushMode: String?
            }
            let trustedPhoneNumbers: [PhoneNumber]
        }
        guard let numbers = try? JSONDecoder().decode(Response.self, from: data).trustedPhoneNumbers
        else { return nil }
        return (numbers.first { $0.pushMode == "sms" } ?? numbers.first)?.id
    }

    private func validateCode(phoneNumberID: Int? = nil) async throws {
        d.out.print("""
        If you do not receive a verification code, start a sign-in for the same Apple ID at
        https://account.apple.com and enter the code it sends here. See
        https://github.com/xtool-org/xtool/discussions/368 for other workarounds.
        """)
        guard let code = await self.delegate.fetchCode() else { throw Error.userCancelled }
        if let phoneNumberID {
            do {
                _ = try await client.send(GrandSlamValidateSMSRequest(
                    loginData: loginData,
                    phoneNumberID: phoneNumberID,
                    verificationCode: code
                ))
                return
            } catch let error where Self.isCodeRejection(error) {
                // A code from a separate sign-in (e.g. account.apple.com) is a
                // trusted-device code, so the SMS endpoint rejects it. Retry it
                // against the trusted-device endpoint below.
            }
        }
        do {
            _ = try await client.send(GrandSlamValidateRequest(loginData: loginData, verificationCode: code))
        } catch let error as GrandSlamOperationError where error.code == -21669 {
            throw Error.incorrectVerificationCode
        } catch let error where Self.isCodeRejection(error) {
            throw Error.incorrectVerificationCode
        }
    }

    private static func isCodeRejection(_ error: any Swift.Error) -> Bool {
        switch error {
        case GrandSlamTwoFactorAuthenticateOperation.Error.smsRejected:
            return true
        case let error as HTTPResponseError:
            return [400, 401, 403, 412].contains(error.status.code)
        case let error as GrandSlamOperationError:
            return error.code == -21669
        default:
            return false
        }
    }

    private func printManualCodeInstructions() {
        d.out.print("""
        warning: Could not send a verification code to your trusted device.
                 Start a sign-in for the same Apple ID at https://account.apple.com and enter the code
                 it sends here. See https://github.com/xtool-org/xtool/discussions/368 for other workarounds.
        """)
    }

    private func performTrustedDeviceAuth() async throws {
        let request = GrandSlamTrustedDeviceRequest(loginData: loginData)
        do {
            try await client.send(request)
        } catch let error as HTTPResponseError where error.status.code == 403 {
            printManualCodeInstructions()
        } catch Error.smsRejected(let title, let message) {
            d.out.print("warning: \(title): \(message)")
            printManualCodeInstructions()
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
