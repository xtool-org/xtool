//
//  GrandSlamAuthCompleteRequest.swift
//  XKit
//
//  Created by Kabir Oberai on 19/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation

struct GrandSlamAuthCompleteRequest: GrandSlamOperationRequest {

    typealias Decoder = GrandSlamOperationDecoder<Value>
    struct Value: Decodable {
        let hamk: Data
        let encryptedResponse: Data
        let negProto: Data
        let sc: Data?

        private enum CodingKeys: String, CodingKey {
            case hamk = "M2"
            case encryptedResponse = "spd"
            case negProto = "np"
            case sc
        }
    }

    static let operation = "complete"

    // Never replayed: the init cookie and proof belong to
    // one exchange, and whether Apple accepts them twice
    // — or prompts again for a replayed acceptance — is
    // not established. A transient edge failure instead
    // restarts the whole exchange with a fresh init (see
    // GrandSlamAuthenticateOperation), so no cookie or
    // proof is ever reused.
    static var isReplaySafe: Bool { false }

    let username: String
    let cookie: String
    let m1Data: Data

    var parameters: [String: Any] {
        [
            "c": cookie,
            "M1": m1Data,
        ]
    }

}
