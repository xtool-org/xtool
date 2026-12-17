//
//  GrandSlamTrustedDeviceRequest.swift
//  XKit
//
//  Created by Kabir Oberai on 20/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation

struct GrandSlamTrustedDeviceRequest: GrandSlamTwoFactorRequest {
    struct Decoder: GrandSlamDataDecoder {
        static func decode(data: Data) throws {
            if let alert = BuddyMLAlertParser.parse(data) {
                throw GrandSlamTwoFactorAuthenticateOperation.Error.smsRejected(
                    title: alert.title, message: alert.message
                )
            }
        }
    }

    static let endpoint: GrandSlamEndpoint = .lookup(\.trustedDeviceSecondaryAuth)

    let loginData: GrandSlamLoginData
}

struct GrandSlamSecondaryAuthRequest: GrandSlamTwoFactorRequest {
    struct Decoder: GrandSlamDataDecoder {
        static func decode(data: Data) throws {
            if let alert = BuddyMLAlertParser.parse(data) {
                throw GrandSlamTwoFactorAuthenticateOperation.Error.smsRejected(
                    title: alert.title, message: alert.message
                )
            }
        }
    }

    static let endpoint: GrandSlamEndpoint = .lookup(\.secondaryAuth)

    let loginData: GrandSlamLoginData
}

/// The account's trusted phone numbers, used to pick where to send the SMS code.
struct GrandSlamTrustedPhoneNumbersRequest: GrandSlamTwoFactorRequest {
    struct Decoder: GrandSlamDataDecoder {
        private struct Response: Decodable {
            struct PhoneNumber: Decodable {
                let id: Int
                let pushMode: String?
            }
            let trustedPhoneNumbers: [PhoneNumber]?
        }

        static func decode(data: Data) throws -> [Int] {
            let numbers = try JSONDecoder().decode(Response.self, from: data).trustedPhoneNumbers ?? []
            return numbers
                .filter { $0.pushMode == "sms" }
                .map(\.id)
                + numbers.filter { $0.pushMode != "sms" }.map(\.id)
        }
    }

    static let endpoint: GrandSlamEndpoint = .url(URL(string: "https://gsa.apple.com/auth")!)

    let loginData: GrandSlamLoginData

    var extraHeaders: [String: String] {
        GrandSlamSMSAuthRequest.jsonHeaders
    }
}

struct GrandSlamSMSAuthRequest: GrandSlamTwoFactorRequest {
    struct Decoder: GrandSlamDataDecoder {
        static func decode(data: Data) throws {
            if let alert = BuddyMLAlertParser.parse(data) {
                throw GrandSlamTwoFactorAuthenticateOperation.Error.smsRejected(
                    title: alert.title, message: alert.message
                )
            }
        }
    }

    static let endpoint: GrandSlamEndpoint = .url(URL(string: "https://gsa.apple.com/auth/verify/phone")!)

    static let jsonHeaders = [
        "Content-Type": "application/json",
        "Accept": "application/json",
    ]

    let loginData: GrandSlamLoginData
    let phoneNumberID: Int

    var extraHeaders: [String: String] {
        Self.jsonHeaders
    }

    func content(anisetteData: AnisetteData) -> GrandSlamRequestContent {
        .put([
            "phoneNumber": ["id": phoneNumberID],
            "mode": "sms",
        ], type: .json)
    }
}
