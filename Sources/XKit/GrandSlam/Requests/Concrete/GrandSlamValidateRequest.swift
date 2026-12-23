//
//  GrandSlamValidateRequest.swift
//  XKit
//
//  Created by Kabir Oberai on 20/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation

struct GrandSlamValidateRequest: GrandSlamTwoFactorRequest {
    struct Decoder: GrandSlamDataDecoder {
        // Errors are reported in the body of a 200 response. Unlike with GrandSlamOperationRequest,
        // the status is at the top level.
        private struct Status: Decodable {
            let errorCode: Int
            let errorMessage: String?

            private enum CodingKeys: String, CodingKey {
                case errorCode = "ec"
                case errorMessage = "em"
            }
        }

        static func decode(data: Data) throws {
            // If we can't parse the response, let the subsequent login decide whether the code was valid.
            guard let status = try? PropertyListDecoder().decode(Status.self, from: data),
                  status.errorCode != 0
            else { return }
            throw GrandSlamOperationError(
                code: status.errorCode,
                message: status.errorMessage ?? "Unknown error"
            )
        }
    }

    static let endpoint: GrandSlamEndpoint = .lookup(\.validateCode)

    let loginData: GrandSlamLoginData
    let verificationCode: String

    var extraHeaders: [String: String] {
        ["security-code": verificationCode]
    }
}

struct GrandSlamValidateSMSRequest: GrandSlamTwoFactorRequest {
    struct Decoder: GrandSlamDataDecoder {
        static func decode(data: Data) throws {}
    }

    static let endpoint: GrandSlamEndpoint = .url(URL(
        string: "https://gsa.apple.com/auth/verify/phone/securitycode"
    )!)

    let loginData: GrandSlamLoginData
    let phoneNumberID: Int
    let verificationCode: String

    var extraHeaders: [String: String] {
        [
            "Content-Type": "application/json",
            "Accept": "application/json",
        ]
    }

    func content(anisetteData: AnisetteData) -> GrandSlamRequestContent {
        .post([
            "securityCode": ["code": verificationCode],
            "phoneNumber": ["id": phoneNumberID],
            "mode": "sms",
        ], type: .json)
    }
}
