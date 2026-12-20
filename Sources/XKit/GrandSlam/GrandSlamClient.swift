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

    /// Transient failure of the GrandSlam request itself,
    /// as opposed to a transient failure while preparing
    /// it (anisette fetching or endpoint lookup, which
    /// have their own retry/fallback budgets). Only the
    /// marking send below surfaces it; the plain send
    /// unwraps it, so other callers keep seeing the
    /// underlying error.
    struct TransientRequestFailure: Error {
        let underlying: Error
    }

    /// Sends one request of a login bound to
    /// `resetAuthority`, captured when that login began.
    /// Every request of the login — authentication, the
    /// validation that resumes after a 2FA wait, the
    /// re-authentication after it, token fetching, and any
    /// retry of any of them — passes the same authority, so
    /// a reset at any point during the login aborts the next
    /// preparation instead of being adopted by it and
    /// recreating the forgotten device on behalf of the
    /// older login. Capturing here, per request, would
    /// recapture the post-reset epoch whenever a later
    /// request of the same login started.
    func send<R: GrandSlamRequest>(
        _ request: R,
        resetAuthority: String?,
        retryBudget: GrandSlamRetryBudget = .init()
    ) async throws -> R.Decoder.Value {
        do {
            return try await sendMarkingTransientFailure(
                request,
                resetAuthority: resetAuthority,
                retryBudget: retryBudget
            )
        } catch let failure as TransientRequestFailure {
            throw failure.underlying
        }
    }

    /// Like `send`, but a transient failure of the
    /// request itself is thrown as
    /// `TransientRequestFailure`, preserving its source:
    /// a caller restarting a whole exchange on it must
    /// not also restart when preparation failed before
    /// any request was sent, which would restart the
    /// preparation budgets this send deliberately does
    /// not wrap. Preparation failures and non-transient
    /// request failures propagate unwrapped.
    func sendMarkingTransientFailure<R: GrandSlamRequest>(
        _ request: R,
        resetAuthority: String?,
        retryBudget: GrandSlamRetryBudget = .init()
    ) async throws -> R.Decoder.Value {
        // Retry only the GrandSlam request itself. Anisette fetching
        // and endpoint lookup have their own retry/fallback budgets;
        // wrapping them here would restart those budgets when they
        // are exhausted. Fresh anisette data is still fetched for
        // each actual attempt, bound to the login's authority.
        // Retries draw from `retryBudget`, shared with any
        // outer restart loop, instead of a fresh allowance
        // per send.
        while true {
            let prepared = try await prepare(
                request, resetAuthority: resetAuthority
            )
            do {
                return try await perform(prepared, request: request)
            } catch let error where GrandSlamRetry.isTransient(error) {
                guard R.isReplaySafe,
                      let retry = await retryBudget.nextRetry()
                else {
                    throw TransientRequestFailure(underlying: error)
                }
                try await Task.sleep(
                    for: .seconds(GrandSlamRetry.waitSeconds(attempt: retry))
                )
            }
        }
    }

    private struct PreparedRequest {
        let httpRequest: HTTPRequest
        let body: Data?
    }

    private func prepare<R: GrandSlamRequest>(
        _ request: R,
        resetAuthority: String?
    ) async throws -> PreparedRequest {
        let anisetteData = try await anisetteDataProvider
            .fetchAnisetteData(boundToResetAuthority: resetAuthority)
        let url = try await lookupManager.fetchURL(forEndpoint: R.endpoint)

        let content = request.content(anisetteData: anisetteData)
        var httpRequest = HTTPRequest(method: content.httpMethod, url: url)
        httpRequest.headerFields[.contentType] = "text/xml"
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
        return PreparedRequest(httpRequest: httpRequest, body: body)
    }

    private func perform<R: GrandSlamRequest>(
        _ prepared: PreparedRequest,
        request: R
    ) async throws -> R.Decoder.Value {
        // GrandSlam doesn't seem to like reused (keep-alive) connections so create a
        // new one for each request. cf https://github.com/rileytestut/AltSign/pull/52
        let resp = try await httpClient.makeRequest(
            prepared.httpRequest, body: prepared.body, ephemeral: true
        )
        return try R.Decoder.decode(data: resp.body)
    }

}
