//
//  HTTPClientProtocol.swift
//
//
//  Created by Kabir Oberai on 05/05/21.
//

import Foundation
import OpenAPIRuntime
import Dependencies
import HTTPTypes

public typealias HTTPRequest = HTTPTypes.HTTPRequest
public typealias HTTPResponse = HTTPTypes.HTTPResponse
public typealias HTTPBody = OpenAPIRuntime.HTTPBody

public protocol HTTPClientProtocol: Sendable {
    var asOpenAPITransport: ClientTransport { get }

    func makeWebSocket(url: URL) async throws -> WebSocketSession

    func withEphemeralClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T

    /// Runs `perform` with a client that never follows a redirect
    /// to a different authority, so a request body bound for one
    /// origin cannot be resent to another.
    func withRedirectRestrictedClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T
}

extension HTTPClientProtocol {
    public func send(
        _ request: HTTPRequest,
        body: HTTPBody? = nil
    ) async throws -> (response: HTTPResponse, body: HTTPBody?) {
        let transport = asOpenAPITransport
        let request = request
        var baseComponents = URLComponents()
        baseComponents.scheme = request.scheme
        // The authority may carry a port (a pinned anisette
        // server on a nondefault port); URLComponents.host
        // rejects "host:port" and would drop the port — or
        // produce no URL at all — so split host and port,
        // keeping bracketed IPv6 hosts intact.
        if let authority = request.authority {
            if authority.hasPrefix("["),
               let close = authority.firstIndex(of: "]") {
                // URLComponents.host keeps IPv6 brackets.
                baseComponents.host = String(
                    authority[...close]
                )
                let rest = authority[authority.index(after: close)...]
                if rest.hasPrefix(":") {
                    baseComponents.port = Int(rest.dropFirst())
                }
            } else if let colon = authority.lastIndex(of: ":"),
                      let port = Int(authority[authority.index(after: colon)...]) {
                baseComponents.host = String(authority[..<colon])
                baseComponents.port = port
            } else {
                baseComponents.host = authority
            }
        }
        return try await transport.send(
            request,
            body: body,
            baseURL: baseComponents.url!,
            operationID: "dummy"
        )
    }

    public func makeRequest(
        _ request: HTTPRequest,
        body: Data? = nil,
        requireHTTPSuccess: Bool = true,
        ephemeral: Bool = false,
        restrictRedirectsToOrigin: Bool = false,
        onProgress: @isolated(any) (Double?) -> Void = { _ in }
    ) async throws -> (response: HTTPResponse, body: Data) {
        if restrictRedirectsToOrigin {
            // The restricted client is already a fresh, single-use
            // client, so `ephemeral` is redundant here. Passing it
            // through would swap in an unrestricted ephemeral
            // client and silently drop the redirect restriction.
            return try await self.withRedirectRestrictedClient { client in
                try await client.makeRequest(
                    request,
                    body: body,
                    requireHTTPSuccess: requireHTTPSuccess,
                    ephemeral: false,
                    restrictRedirectsToOrigin: false,
                    onProgress: onProgress
                )
            }
        }
        if ephemeral {
            return try await self.withEphemeralClient { client in
                try await client.makeRequest(
                    request,
                    body: body,
                    requireHTTPSuccess: requireHTTPSuccess,
                    ephemeral: false,
                    onProgress: onProgress
                )
            }
        }

        await onProgress(0)
        let (response, responseBody) = try await send(request, body: body.map { HTTPBody($0) })
        guard !requireHTTPSuccess || ![.clientError, .serverError].contains(response.status.kind) else {
            let errorBody = (try? await responseBody.collect()) ?? Data()
            throw HTTPResponseError(
                method: request.method,
                url: "\(request.scheme ?? "https")://\(request.authority ?? "")\(request.path ?? "")",
                status: response.status,
                // we don't use `decoding:as:` because we want to validate the UTF8
                body: String(data: errorBody, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return (response, try await responseBody.collect(onProgress: onProgress))
    }
}

extension HTTPBody? {
    fileprivate func collect(
        onProgress: @isolated(any) (Double?) -> Void = { _ in }
    ) async throws -> Data {
        try await self?.collect(onProgress: onProgress) ?? Data()
    }
}

extension HTTPBody {
    fileprivate func collect(
        onProgress: @isolated(any) (Double?) -> Void
    ) async throws -> Data {
        switch self.length {
        case .unknown:
            return try await self.reduce(into: Data()) { $0 += $1 }
        case .known(let length):
            var data = Data(capacity: Int(length))
            let total = Double(length)
            for try await chunk in self {
                data += chunk
                await onProgress(Swift.min(Double(data.count) / total, 1))
            }
            return data
        }
    }
}

public struct HTTPResponseError: Error, LocalizedError, Sendable, CustomStringConvertible {
    public let method: HTTPRequest.Method
    public let url: String
    public let status: HTTPResponse.Status
    public let body: String?

    public var description: String {
        var description = "\(method.rawValue) \(url) failed: HTTP \(status.code)"
        if !status.reasonPhrase.isEmpty {
            description += " \(status.reasonPhrase)"
        }
        if let body, !body.isEmpty {
            description += ". Details:\n\(body)"
        }
        return description
    }

    public var errorDescription: String? { description }
}

private struct UnimplementedHTTPClient: HTTPClientProtocol, ClientTransport {
    public var asOpenAPITransport: ClientTransport { self }

    func send(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let closure: (HTTPRequest, HTTPBody?, URL, String) async throws -> (HTTPResponse, HTTPBody?) = unimplemented()
        return try await closure(request, body, baseURL, operationID)
    }

    func makeRequest(
        _ request: HTTPRequest,
        onProgress: sending @isolated(any) (Double?) -> Void
    ) async throws -> HTTPResponse {
        let closure: () throws -> HTTPResponse = unimplemented()
        return try closure()
    }

    func withEphemeralClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T {
        try await perform(self)
    }

    func withRedirectRestrictedClient<T>(
        perform: (any HTTPClientProtocol) async throws -> T
    ) async throws -> T {
        try await perform(self)
    }

    public func makeWebSocket(url: URL) async throws -> any WebSocketSession {
        let closure: (URL) async throws -> any WebSocketSession = unimplemented()
        return try await closure(url)
    }
}

public enum HTTPClientDependencyKey: TestDependencyKey {
    public static let testValue: HTTPClientProtocol = UnimplementedHTTPClient()
}

extension DependencyValues {
    public var httpClient: HTTPClientProtocol {
        get { self[HTTPClientDependencyKey.self] }
        set { self[HTTPClientDependencyKey.self] = newValue }
    }
}

public protocol WebSocketSession: Sendable {
    func receive() async throws -> WebSocketMessage
    func send(_ message: WebSocketMessage) async throws
    func close()
}

public enum WebSocketMessage: Sendable {
    case text(String)
    case data(Data)
}
