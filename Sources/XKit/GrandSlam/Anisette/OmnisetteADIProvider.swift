import Foundation
import Dependencies
import ConcurrencyExtras

// Mac anisette (Omnisette v3) provider with automatic server fallback.
//
// Apple only accepts GrandSlam login with Mac-generated anisette data;
// Android-generated data is refused with an environment mismatch. The
// public Mac servers go down independently (observed 502s from the
// default server), so try each known Mac server in turn instead of
// depending on a single one. XTL_ANISETTE_URL pins one server.
final class OmnisetteADIProvider: RawADIProvider, @unchecked Sendable {
    @Dependency(\.httpClient) private var client

    private static let macServers = [
        "https://mac-ani.jkcoxson.com",
        "https://new.ani.sidestore.io",
        "https://ani3.stikstore.app",
    ]

    enum OmnisetteError: Error, LocalizedError {
        case invalidServerOverride

        var errorDescription: String? {
            "XTL_ANISETTE_URL is set but is not a valid HTTPS URL. "
                + "Refusing to fall back to the public anisette servers."
        }
    }

    private let urls: [URL]
    private let configurationError: OmnisetteError?
    private let currentIndex = LockIsolated(0)

    init() {
        if let override = ProcessInfo.processInfo.environment["XTL_ANISETTE_URL"] {
            // A supplied pin that is invalid must fail closed, not
            // silently widen to the public server pool.
            if let overrideURL = URL(string: override),
               overrideURL.scheme == "https",
               overrideURL.host != nil,
               overrideURL.user == nil,
               overrideURL.password == nil,
               overrideURL.query == nil,
               overrideURL.fragment == nil {
                urls = [overrideURL]
                configurationError = nil
            } else {
                urls = []
                configurationError = .invalidServerOverride
            }
        } else {
            urls = Self.macServers.compactMap { URL(string: $0) }
            configurationError = nil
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

    // Run `operation` against the current server; on failure move to
    // the next server and try again, once per server.
    private func withFallback<T>(
        _ operation: (URL) async throws -> T
    ) async throws -> T {
        if let configurationError { throw configurationError }
        var lastError: Error?
        // Snapshot the starting index so concurrent calls updating
        // currentIndex cannot change this call's server sequence
        // mid-loop and skip a healthy server.
        let startIndex = currentIndex.value
        for offset in 0..<urls.count {
            let index = (startIndex + offset) % urls.count
            do {
                let result = try await operation(urls[index])
                currentIndex.setValue(index)
                return result
            } catch is CancellationError {
                // Cancellation is the caller's decision, not a
                // server failure; never advance to the next server.
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.cannotConnectToHost)
    }

    func clientInfo() async throws -> ClientInfoWithUserAgent {
        struct ClientInfo: Decodable {
            let clientInfo: String
            let userAgent: String
        }
        // Decode inside the fallback closure so a server answering
        // 200 with an invalid body also triggers fallback.
        let clientInfo = try await withFallback { url in
            let body = try await GrandSlamRetry.run(maxAttempts: 3) {
                try await client.makeRequest(
                    HTTPRequest(url: url.appendingPathComponent("v3/client_info"))
                ).body
            }
            return try Self.decoder.decode(ClientInfo.self, from: body)
        }
        return ClientInfoWithUserAgent(
            clientInfo: clientInfo.clientInfo,
            akdUserAgent: clientInfo.userAgent
        )
    }

    func startProvisioning(
        spim: Data,
        userID: UUID
    ) async throws -> (RawADIProvisioningSession, Data) {
        try await withFallback { baseURL in
            let url = baseURL.appendingPathComponent("v3/provisioning_session")
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            components.scheme = components.scheme == "http" ? "ws" : "wss"
            let socketURL = components.url!
            let task = try await client.makeWebSocket(url: socketURL)
            let connection = OmnisetteProvisioningSession(task: task)
            do {
                let cpim = try await connection.startProvisioning(
                    spim: spim, userID: userID
                )
                return (connection as RawADIProvisioningSession, cpim)
            } catch {
                connection.close()
                throw error
            }
        }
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

        let body = try Self.encoder.encode(Request(
            identifier: userID.rawBytes,
            adiPb: provisioningInfo
        ))
        // Decode inside the fallback closure so a server answering
        // 200 with an invalid body also triggers fallback.
        let decoded = try await withFallback { url in
            var request = HTTPRequest(url: url.appendingPathComponent("v3/get_headers"))
            request.method = .post
            request.headerFields[.contentType] = "application/json"
            let response = try await GrandSlamRetry.run(maxAttempts: 3) {
                try await client.makeRequest(request, body: body).body
            }
            return try Self.decoder.decode(Response.self, from: response)
        }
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

    func close() {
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
