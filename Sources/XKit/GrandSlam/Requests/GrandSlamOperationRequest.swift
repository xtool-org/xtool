//
//  GrandSlamOperationRequest.swift
//  XKit
//
//  Created by Kabir Oberai on 19/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation

struct GrandSlamOperationError: Error, LocalizedError {
    let code: Int
    let message: String

    var errorDescription: String? {
        "\(message) (\(code))"
    }
}

struct GrandSlamOperationResponseStatusWrapper: Decodable {
    struct Status: Decodable {
        let errorCode: Int
        let errorMessage: String

        private enum CodingKeys: String, CodingKey {
            case errorCode = "ec"
            case errorMessage = "em"
        }
    }
    let status: Status

    private enum CodingKeys: String, CodingKey {
        case status = "Status"
    }
}

struct GrandSlamOperationResponseWrapper<T: Decodable>: Decodable {
    let value: T
    private enum CodingKeys: String, CodingKey {
        case value = "Response"
    }
}

struct GrandSlamOperationDecoder<T: Decodable>: GrandSlamDataDecoder {
    static func decode(data: Data) throws -> T {
        let decoder = PropertyListDecoder()
        let status = try decoder.decode(
            GrandSlamOperationResponseWrapper<GrandSlamOperationResponseStatusWrapper>.self,
            from: data
        ).value.status
        guard status.errorCode == 0 else {
            throw GrandSlamOperationError(code: status.errorCode, message: status.errorMessage)
        }
        return try decoder.decode(GrandSlamOperationResponseWrapper<T>.self, from: data).value
    }
}

protocol GrandSlamOperationRequest: GrandSlamRequest
    where Decoder == GrandSlamOperationDecoder<Value> {
    associatedtype Value: Decodable

    static var operation: String { get }

    /// Whether the request names the client app (see `GrandSlamClientApp`).
    static var namesClientApp: Bool { get }

    var username: String { get }
    var parameters: [String: Any] { get }
}

/// Since 2026-12-25 Apple answers a GrandSlam `init` that names no client app
/// with -20970 ("Your account information was entered incorrectly"), before
/// looking at the account. Any non-empty name in either header is enough.
/// Only the SRP exchange (`init`, `complete`) sends them, as SideInstaller
/// v2.7.1 / isideload do; app token requests stay as before.
enum GrandSlamClientApp {
    static let bundleID = "sh.xtool.xtool"
    static let name = "xtool"
}

extension GrandSlamOperationRequest {

    static var endpoint: GrandSlamEndpoint { .lookup(\.gsService) }

    static var namesClientApp: Bool { false }

    func configure(request: inout HTTPRequest, anisetteData: AnisetteData) {
        request.headerFields[.accept] = "*/*"
        request.headerFields[.userAgent] = anisetteData.deviceInfo.akdUserAgent
        if Self.namesClientApp {
            request.headerFields[.init("X-Apple-I-Client-Bundle-Id")!] = GrandSlamClientApp.bundleID
            request.headerFields[.init("X-Apple-Client-App-Name")!] = GrandSlamClientApp.name
        }
    }

    func content(anisetteData: AnisetteData) -> GrandSlamRequestContent {
        var clientData: [String: Any] = [
            "bootstrap": true,
            "icscrec": true,
            "pbe": false,
            "prkgen": true,
            "svct": "iCloud",
            "loc": Locale.current.identifier
        ]
        clientData.merge(anisetteData.dictionary) { _, b in b }

        var request: [String: Any] = [
            "o": Self.operation,
            "u": username,
            "cpd": clientData
        ]
        request.merge(parameters) { _, b in b }

        let body = [
            "Header": ["Version": "1.0.1"],
            "Request": request
        ]
        return .post(body)
    }

}
