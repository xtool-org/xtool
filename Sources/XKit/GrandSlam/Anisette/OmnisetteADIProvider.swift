import Foundation
import Dependencies
import XUtils

struct OmnisetteADIProvider: RawADIProvider {
    @Dependency(\.httpClient) private var client

    // should implement v3 of https://github.com/SideStore/omnisette-server
    // list: https://servers.sidestore.io/servers.json
    private let url: URL
    init(url: URL? = nil) {
        self.url = url ?? Self.defaultURL
    }

    /// XTL_ANISETTE_URL picks another v3 server from the list above (the default one sometimes answers 502).
    /// The provider ID stays "mac-omnisette", so the saved provisioning is kept.
    static var defaultURL: URL {
        let fallback = URL(string: "https://mac-ani.jkcoxson.com")!
        guard let value = ProcessInfo.processInfo.environment["XTL_ANISETTE_URL"], !value.isEmpty else {
            return fallback
        }
        switch overrideURL(value) {
        case .success(let url):
            return url
        case .failure(let reason):
            // The value itself is not repeated: it may carry credentials (http://user:pass@host).
            stderrPrint("warning: ignoring XTL_ANISETTE_URL (\(reason)); using \(fallback.absoluteString)")
            return fallback
        }
    }

    /// An absolute http(s) URL with a host. Provisioning data and one-time passwords go to this server, so plain
    /// http is only accepted for a server on this machine (a self-hosted one, e.g. http://localhost:6969).
    static func overrideURL(_ value: String) -> Result<URL, OverrideError> {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty
        else { return .failure(.notAbsolute) }
        if scheme == "http" && !["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased()) {
            return .failure(.cleartextRemote)
        }
        return .success(url)
    }

    /// The URL without user and password, for messages.
    static func redacted(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "<anisette server>" }
        components.user = nil
        components.password = nil
        return components.string ?? "<anisette server>"
    }

    enum Errors: Error, CustomStringConvertible {
        case serverError(url: URL, result: String, message: String?)

        var description: String {
            switch self {
            case let .serverError(url, result, message):
                "Anisette server \(OmnisetteADIProvider.redacted(url)) answered \(result)\(message.map { ": \($0)" } ?? "")"
            }
        }
    }

    enum OverrideError: Error, CustomStringConvertible {
        case notAbsolute
        case cleartextRemote

        var description: String {
            switch self {
            case .notAbsolute: "not an absolute http(s) URL with a host"
            case .cleartextRemote: "plain http is only allowed for localhost; use https"
            }
        }
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dataDecodingStrategy = .base64
        return decoder
    }()

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dataEncodingStrategy = .base64
        return encoder
    }()

    func clientInfo() async throws -> ClientInfoWithUserAgent {
        struct ClientInfo: Decodable {
            let clientInfo: String
            let userAgent: String
        }
        let body = try await client.makeRequest(
            HTTPRequest(url: url.appendingPathComponent("v3/client_info"))
        ).body
        let clientInfo = try Self.decoder.decode(ClientInfo.self, from: body)
        return ClientInfoWithUserAgent(
            clientInfo: clientInfo.clientInfo,
            akdUserAgent: clientInfo.userAgent,
        )
    }

    func startProvisioning(spim: Data, userID: UUID) async throws -> (RawADIProvisioningSession, Data) {
        var url = url.appendingPathComponent("v3/provisioning_session")
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "http" ? "ws" : "wss"
        url = components.url!

        let task = try await client.makeWebSocket(url: url)
        let connection = OmnisetteProvisioningSession(task: task)
        let cpim = try await connection.startProvisioning(spim: spim, userID: userID)
        return (connection, cpim)
    }

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data
    ) async throws -> (machineID: Data, otp: Data) {
        struct Request: Encodable {
            let identifier: Data
            let adiPb: Data
        }

        struct Response: Decodable {
            var machineID: Data
            var otp: Data
            var rinfo: String

            private enum CodingKeys: String, CodingKey {
                case machineID = "X-Apple-I-MD-M"
                case otp = "X-Apple-I-MD"
                case rinfo = "X-Apple-I-MD-RINFO"
            }
        }

        var request = HTTPRequest(url: url.appendingPathComponent("v3/get_headers"))
        request.method = .post
        request.headerFields[.contentType] = "application/json"
        let body = try Self.encoder.encode(Request(
            identifier: userID.rawBytes,
            adiPb: provisioningInfo
        ))
        let response = try await client.makeRequest(request, body: body).body
        // A server answers {"result": "GetHeadersError", "message": ..} when it can't use this provisioning
        // (e.g. "not provisioned" after XTL_ANISETTE_URL switched to an incompatible server): say so.
        struct Failure: Decodable { var result: String; var message: String? }
        if let failure = try? Self.decoder.decode(Failure.self, from: response), failure.result != "Headers" {
            throw Errors.serverError(url: url, result: failure.result, message: failure.message)
        }
        let decoded = try Self.decoder.decode(Response.self, from: response)
        if let rinfo = UInt64(decoded.rinfo) {
            routingInfo = rinfo
        }
        return (decoded.machineID, decoded.otp)
    }
}

private final class OmnisetteProvisioningSession: RawADIProvisioningSession {
    let task: WebSocketSession

    init(task: WebSocketSession) {
        self.task = task
    }

    deinit {
        close()
    }

    private func close() {
        task.close()
    }

    func startProvisioning(
        spim: Data,
        userID: UUID
    ) async throws -> Data {
        do {
            struct Response: Encodable {
                let identifier: Data
            }
            try await receive("GiveIdentifier")
            try await send(Response(identifier: userID.rawBytes))
        }

        do {
            struct Response: Encodable {
                let spim: Data
            }
            try await receive("GiveStartProvisioningData")
            try await send(Response(spim: spim))
        }

        do {
            struct Request: Decodable {
                let cpim: Data
            }
            return try await receive("GiveEndProvisioningData", as: Request.self).cpim
        }
    }

    func endProvisioning(routingInfo: UInt64, ptm: Data, tk: Data) async throws -> Data {
        defer { close() }
        do {
            struct Response: Encodable {
                let ptm: Data
                let tk: Data
            }
            try await send(Response(ptm: ptm, tk: tk))
        }

        do {
            struct Request: Decodable {
                let adiPb: Data
            }
            return try await receive("ProvisioningSuccess", as: Request.self).adiPb
        }
    }

    private struct Header: Decodable {
        let result: String
    }

    @discardableResult
    private func receive<T: Decodable>(_ message: String, as type: T.Type = EmptyResponse.self) async throws -> T {
        let data = switch try await task.receive() {
        case .data(let data): data
        case .text(let text): Data(text.utf8)
        @unknown default: Data()
        }
        let header = try OmnisetteADIProvider.decoder.decode(Header.self, from: data)
        guard header.result == message else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: [],
                debugDescription: "Expected message '\(message)', got \(header.result)"
            ))
        }
        return try OmnisetteADIProvider.decoder.decode(type, from: data)
    }

    private func send<T: Encodable>(_ message: T) async throws {
        let encoded = try OmnisetteADIProvider.encoder.encode(message)
        try await task.send(.text(String(decoding: encoded, as: UTF8.self)))
    }
}

extension UUID {
    fileprivate var rawBytes: Data {
        withUnsafeBytes(of: uuid) { Data($0) }
    }
}
