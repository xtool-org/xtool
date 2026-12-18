//
//  GrandSlamClient.swift
//  XKit
//
//  Created by Kabir Oberai on 19/11/19.
//  Copyright © 2019 Kabir Oberai. All rights reserved.
//

import Foundation
import Dependencies

struct GrandSlamClient: Sendable {

    private let encoder = PropertyListEncoder()

    private let lookupManager = GrandSlamLookupManager()

    @Dependency(\.anisetteDataProvider) var anisetteDataProvider
    @Dependency(\.httpClient) var httpClient

    init() {}

    func send<R: GrandSlamRequest>(_ request: R) async throws -> R.Decoder.Value {
        let anisetteData = try await anisetteDataProvider.fetchAnisetteData()
        let url = try await lookupManager.fetchURL(forEndpoint: R.endpoint)

        let content = request.content(anisetteData: anisetteData)
        var httpRequest = HTTPRequest(method: content.httpMethod, url: url)
        httpRequest.headerFields[.contentType] = "text/x-xml-plist"
        httpRequest.headerFields[.init(DeviceInfo.clientInfoKey)!] = anisetteData.deviceInfo.clientInfo
        let body: Data? = switch content {
        case .get:
            nil
        case .data(let body, _, .xml):
            try PropertyListSerialization.data(
                fromPropertyList: body, format: .xml, options: 0
            )
        case .data(let body, _, .json):
            try JSONSerialization.data(withJSONObject: body)
        }
        request.configure(request: &httpRequest, anisetteData: anisetteData)

        // GrandSlam doesn't seem to like reused (keep-alive) connections so create a
        // new one for each request. cf https://github.com/rileytestut/AltSign/pull/52
        // Apple's GsService2 edge also intermittently returns transient HTTP 503 responses.
        let resp = try await Self.retryTransient {
            try await httpClient.makeRequest(httpRequest, body: body, ephemeral: true)
        }
        return try R.Decoder.decode(data: resp.body)
    }

    static func retryTransient<T>(
        isolation: isolated (any Actor)? = #isolation,
        maxAttempts: Int = 6,
        operation: () async throws -> T
    ) async throws -> T {
        for attempt in 0..<max(0, maxAttempts - 1) {
            do {
                return try await operation()
            } catch let error as HTTPResponseError
                where [502, 503, 504].contains(error.status.code) {
                let delayMs = min(4000, 400 * (1 << attempt))
                try await Task.sleep(for: .milliseconds(delayMs))
            }
        }
        return try await operation()
    }
}
