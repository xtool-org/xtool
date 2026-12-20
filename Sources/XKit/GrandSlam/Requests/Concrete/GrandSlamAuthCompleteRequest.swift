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

    // Sends no prompt and consumes no one-time code, so
    // it is replayed after a transient edge failure; the
    // replay reuses the init cookie and proof.
    static var isReplaySafe: Bool { true }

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
