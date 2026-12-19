import Foundation
import Crypto
import ConcurrencyExtras
import Dependencies

public protocol RawADIProvider: Sendable {
    /// Identifier of the server/operator that created the current
    /// provisioning data, if the provider tracks it. Stored
    /// provisioning data is only ever sent back to its origin.
    var provisioningOrigin: String? { get }

    /// Restrict OTP requests to provisioning data's origin server.
    func restrictProvisioning(toOrigin origin: String?)

    func clientInfo() async throws -> ClientInfoWithUserAgent

    func startProvisioning(
        spim: Data,
        userID: UUID
    ) async throws -> (RawADIProvisioningSession, Data)

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data
    ) async throws -> (machineID: Data, otp: Data)
}

extension RawADIProvider {
    public var provisioningOrigin: String? { nil }
    public func restrictProvisioning(toOrigin origin: String?) {}
}

public struct ClientInfoWithUserAgent: Sendable {
    public let clientInfo: String
    public let akdUserAgent: String
}

private struct UnimplementedRawADIProvider: RawADIProvider {
    func startProvisioning(
        spim: Data,
        userID: UUID
    ) async throws -> (any RawADIProvisioningSession, Data) {
        let closure: (Data, UUID) async throws -> (any RawADIProvisioningSession, Data) = unimplemented()
        return try await closure(spim, userID)
    }

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data
    ) async throws -> (machineID: Data, otp: Data) {
        let closure: (UUID, inout UInt64, Data) async throws -> (Data, Data) = unimplemented()
        return try await closure(userID, &routingInfo, provisioningInfo)
    }

    func clientInfo() async throws -> ClientInfoWithUserAgent {
        let closure: () async throws -> ClientInfoWithUserAgent = unimplemented()
        return try await closure()
    }
}

private enum RawADIProviderDependencyKey: DependencyKey {
    static let testValue: RawADIProvider = UnimplementedRawADIProvider()
    static let liveValue: RawADIProvider = OmnisetteADIProvider()
}

extension DependencyValues {
    public var rawADIProvider: RawADIProvider {
        get { self[RawADIProviderDependencyKey.self] }
        set { self[RawADIProviderDependencyKey.self] = newValue }
    }
}

public protocol RawADIProvisioningSession: Sendable {
    func endProvisioning(
        routingInfo: UInt64,
        ptm: Data,
        tk: Data
    ) async throws -> Data
}

// uses CoreADI APIs
public struct ADIDataProvider: AnisetteDataProvider {

    public enum ADIError: Error {
        case hashingFailed
        case noResponse
        case badStartResponse
        case badEndResponse
    }

    @Dependency(\.keyValueStorage) var storage
    @Dependency(\.rawADIProvider) var rawProvider
    @Dependency(\.httpClient) var httpClient

    private let lookupManager = GrandSlamLookupManager()
    private let localUserUID: UUID
    private let localUserID: String

    private let _clientInfo = LockIsolated<ClientInfoWithUserAgent?>(nil)

    public init() {
        @Dependency(\.keyValueStorage) var storage

        if let localUserUIDString = try? storage.string(forKey: Self.localUserUIDKey),
           let localUserUID = UUID(uuidString: localUserUIDString) {
            self.localUserUID = localUserUID
        } else {
            let localUserUID = UUID()
            try? storage.setString(localUserUID.uuidString, forKey: Self.localUserUIDKey)
            self.localUserUID = localUserUID
        }
        // localUserID = SHA256(local user UID)
        self.localUserID = SHA256.hash(data: Data(localUserUID.uuidString.utf8))
            .map { String(format: "%02X", $0) }
            .joined()

        if (try? storage.string(forKey: Self.providerIDKey)) != Self.providerID {
            self.resetProvisioning()
            try? storage.setString(Self.providerID, forKey: Self.providerIDKey)
        }
    }

    private static let localUserUIDKey = "XTLLocalUserUID"
    private static let providerIDKey = "XTLADIProviderID"
    private static let provisioningKey = "XTLProvisioningInfo"
    private static let routingInfoKey = "XTLRoutingInfo"
    private static let provisioningOriginKey = "XTLProvisioningOrigin"

    private struct GSARequest<T: Encodable>: Encodable {
        let header: [String: String] = [:]
        let request: T

        private enum CodingKeys: String, CodingKey {
            case header = "Header"
            case request = "Request"
        }
    }

    private struct StartProvisioningRequest: Encodable {}
    private struct StartProvisioningResponse: Decodable {
        let spim: String
    }

    private struct EndProvisioningRequest: Encodable {
        let cpim: String
    }
    private struct EndProvisioningResponse: Decodable {
        let ptm: String // base64
        let tk: String // base64
        let rinfo: String // number (u64)

        private enum CodingKeys: String, CodingKey {
            case ptm
            case tk
            case rinfo = "X-Apple-I-MD-RINFO"
        }
    }

    private static let encoder: PropertyListEncoder = {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        return encoder
    }()

    private func clientInfo() async throws -> ClientInfoWithUserAgent {
        if let clientInfo = _clientInfo.value { return clientInfo }
        let raw = try await rawProvider.clientInfo()
        // Apple's GrandSlam edge drops requests whose client info names
        // the OS "<macOS;...>" or the client "com.apple.dt.Xcode" with an
        // HTML 503/403 before credentials are checked. Native macOS
        // reports "<Mac OS X;...>" and "com.apple.akd/1.0", so rewrite
        // those tokens if an anisette server ever serves the blocked
        // spellings.
        var sanitized = raw.clientInfo
            .replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
        sanitized = sanitized.replacingOccurrences(
            of: #"com\.apple\.dt\.Xcode(/[0-9.]+)?"#,
            with: "com.apple.akd/1.0",
            options: .regularExpression
        )
        let clientInfo = ClientInfoWithUserAgent(
            clientInfo: sanitized,
            akdUserAgent: raw.akdUserAgent
        )
        _clientInfo.setValue(clientInfo)
        return clientInfo
    }

    private func sendRequest<Request: Encodable, Response: Decodable>(
        endpoint: GrandSlamEndpoint,
        request: Request
    ) async throws -> Response {
        let endpointURL = try await lookupManager.fetchURL(forEndpoint: endpoint)

        let body = try Self.encoder.encode(GSARequest(request: request))

        var request = HTTPRequest(url: endpointURL)
        request.method = .post
        request.headerFields = [
            .contentType: "text/xml",
            .acceptLanguage: "en_US",
            .init(AnisetteData.localUserIDKey)!: self.localUserID,
        ]
        request.headerFields[.init("X-MMe-Country")!] = Locale.current.region?.identifier

        for (key, value) in try await deviceInfo().dictionary {
            request.headerFields[.init(key)!] = value
        }

        let (_, response) = try await GrandSlamRetry.run(maxAttempts: 6) {
            try await self.httpClient.makeRequest(request, body: body, ephemeral: true)
        }

        return try GrandSlamOperationDecoder<Response>.decode(data: response)
    }

    private func endProvisioning(
        session: RawADIProvisioningSession,
        cpim: Data
    ) async throws -> (routingInfo: UInt64, provisioningInfo: Data) {
        let resp: EndProvisioningResponse = try await sendRequest(
            endpoint: .lookup(\.midFinishProvisioning),
            request: EndProvisioningRequest(cpim: cpim.base64EncodedString())
        )

        guard let rinfo = UInt64(resp.rinfo),
              let ptm = Data(base64Encoded: resp.ptm),
              let tk = Data(base64Encoded: resp.tk)
            else { throw ADIError.badEndResponse }

        let provisioningInfo = try await session.endProvisioning(
            routingInfo: rinfo, ptm: ptm, tk: tk
        )

        return (rinfo, provisioningInfo)
    }

    private func provision() async throws -> (routingInfo: UInt64, provisioningInfo: Data) {
        let resp: StartProvisioningResponse = try await sendRequest(
            endpoint: .lookup(\.midStartProvisioning),
            request: StartProvisioningRequest()
        )
        guard let spim = Data(base64Encoded: resp.spim) else { throw ADIError.badStartResponse }
        let (session, cpim) = try await rawProvider.startProvisioning(spim: spim, userID: localUserUID)
        return try await endProvisioning(session: session, cpim: cpim)
    }

    private func fetchAnisetteData(
        routingInfo: UInt64,
        provisioningInfo: Data
    ) async throws -> AnisetteData {
        let requestTime = Date()
        var routingInfo = routingInfo
        let (mid, otp) = try await rawProvider.requestOTP(
            userID: localUserUID,
            routingInfo: &routingInfo,
            provisioningInfo: provisioningInfo
        )
        return AnisetteData(
            clientTime: requestTime,
            routingInfo: routingInfo,
            machineID: mid.base64EncodedString(),
            localUserID: self.localUserID,
            oneTimePassword: otp.base64EncodedString(),
            deviceInfo: try await deviceInfo(),
        )
    }

    public func resetProvisioning() {
        try? storage.setData(nil, forKey: Self.provisioningKey)
        try? storage.setString(nil, forKey: Self.routingInfoKey)
        try? storage.setString(nil, forKey: Self.provisioningOriginKey)
        rawProvider.restrictProvisioning(toOrigin: nil)
    }

    private static var providerID: String? {
        "mac-omnisette"
    }

    public var providerID: String? { Self.providerID }

    public func provisioningData() -> ProvisioningData? {
        guard let provisioningInfo = try? storage.data(forKey: Self.provisioningKey),
              let routingInfoString = try? storage.string(forKey: Self.routingInfoKey),
              let routingInfo = UInt64(routingInfoString)
        else { return nil }
        return ProvisioningData(
            localUserUID: localUserUID,
            routingInfo: routingInfo,
            adiPb: provisioningInfo
        )
    }

    public func fetchAnisetteData() async throws -> AnisetteData {
        if let provisioningInfo = try storage.data(forKey: Self.provisioningKey),
                  let routingInfoString = try storage.string(forKey: Self.routingInfoKey),
                  let routingInfo = UInt64(routingInfoString),
                  let origin = try storage.string(forKey: Self.provisioningOriginKey) {
            // Stored provisioning data only goes back to the server
            // that created it. If that server is unavailable,
            // re-provision with another server instead of sending
            // the existing blob to a different operator.
            rawProvider.restrictProvisioning(toOrigin: origin)
            do {
                return try await fetchAnisetteData(
                    routingInfo: routingInfo,
                    provisioningInfo: provisioningInfo
                )
            } catch {
                await resetProvisioning()
            }
        }
        // Provisioning data with no recorded origin (stored by an
        // older version) is discarded rather than sent to an
        // unknown operator.

        let (rinfo, data) = try await provision()

        try self.storage.setData(data, forKey: Self.provisioningKey)
        try self.storage.setString("\(rinfo)", forKey: Self.routingInfoKey)
        try self.storage.setString(
            rawProvider.provisioningOrigin, forKey: Self.provisioningOriginKey
        )
        rawProvider.restrictProvisioning(toOrigin: rawProvider.provisioningOrigin)

        return try await fetchAnisetteData(
            routingInfo: rinfo,
            provisioningInfo: data
        )
    }

    public func deviceInfo() async throws -> DeviceInfo {
        let clientInfo = try await clientInfo()
        return DeviceInfo(
            deviceID: localUserUID.uuidString,
            clientInfo: clientInfo.clientInfo,
            akdUserAgent: clientInfo.akdUserAgent,
        )
    }

}

public struct ADIError: Error, CustomStringConvertible {
    public var code: Int

    public var description: String {
        switch code {
        case -45061:
            return """
            You were logged out. Please log in again with `xtool auth`.

            If you see this repeatedly, please file an issue at https://github.com/xtool-org/xtool/issues/new/choose
            """
        default:
            return """
            Apple Anisette library returned error \(code). Please try logging in again with `xtool auth`.

            If this problem persists, file an issue at https://github.com/xtool-org/xtool/issues/new/choose
            """
        }
    }
}
