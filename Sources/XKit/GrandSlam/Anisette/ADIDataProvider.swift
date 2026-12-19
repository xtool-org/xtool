import Foundation
import Crypto
import ConcurrencyExtras
import Dependencies

public protocol RawADIProvider: Sendable {
    /// Whether this provider can choose between multiple
    /// servers/operators and therefore tracks which one created
    /// each provisioning blob. Single-server providers return
    /// false and keep the original reuse behavior.
    var tracksProvisioningOrigin: Bool { get }

    func clientInfo() async throws -> ClientInfoWithUserAgent

    // Original requirements, kept so existing conformers compile
    // unchanged.
    func startProvisioning(
        spim: Data,
        userID: UUID
    ) async throws -> (RawADIProvisioningSession, Data)

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data
    ) async throws -> (machineID: Data, otp: Data)

    // Origin-aware variants. Default implementations bridge to the
    // original methods; multi-server providers override these.
    func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigin: String?
    ) async throws -> (RawADIProvisioningSession, Data)

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data,
        origin: String?
    ) async throws -> (machineID: Data, otp: Data)
}

extension RawADIProvider {
    public var tracksProvisioningOrigin: Bool { false }

    public func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigin: String?
    ) async throws -> (RawADIProvisioningSession, Data) {
        try await startProvisioning(spim: spim, userID: userID)
    }

    public func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data,
        origin: String?
    ) async throws -> (machineID: Data, otp: Data) {
        try await requestOTP(
            userID: userID,
            routingInfo: &routingInfo,
            provisioningInfo: provisioningInfo
        )
    }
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
    /// Server/operator that created this session's provisioning
    /// data, paired with the blob it returns.
    var provisioningOrigin: String? { get }

    func endProvisioning(
        routingInfo: UInt64,
        ptm: Data,
        tk: Data
    ) async throws -> Data
}

extension RawADIProvisioningSession {
    public var provisioningOrigin: String? { nil }
}

/// Serializes provisioning/OTP work across all ADIDataProvider
/// instances so overlapping requests cannot interleave stored
/// provisioning records.
private final class ProvisioningGate: @unchecked Sendable {
    private let state = LockIsolated(
        (available: true, waiters: [CheckedContinuation<Void, Never>]())
    )

    func acquire() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withValue { state in
                if state.available {
                    state.available = false
                    return true
                }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let next = state.withValue { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.available = true
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}

// uses CoreADI APIs
public struct ADIDataProvider: AnisetteDataProvider {

    private static let gate = ProvisioningGate()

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
            self.clearProvisioning()
            try? storage.setString(Self.providerID, forKey: Self.providerIDKey)
        }
    }

    private static let localUserUIDKey = "XTLLocalUserUID"
    private static let providerIDKey = "XTLADIProviderID"
    // The whole origin-paired record (blob, routing info, origin)
    // is persisted as one value under one key, so an interrupted
    // write can never pair a blob with another server's origin.
    // It lives apart from the legacy keys, which are left untouched
    // so an older binary sharing this store keeps its own usable
    // record for rollback.
    private static let recordKey = "XTLProvisioningRecordV3"
    private static let v2ProvisioningKey = "XTLProvisioningInfoV2"
    private static let v2RoutingInfoKey = "XTLRoutingInfoV2"
    private static let v2OriginKey = "XTLProvisioningOriginV2"

    private struct ProvisioningRecord: Codable {
        var provisioningInfo: Data
        var routingInfo: UInt64
        var origin: String?
    }

    private func loadRecord() -> ProvisioningRecord? {
        if let data = try? storage.data(forKey: Self.recordKey),
           let record = try? JSONDecoder().decode(ProvisioningRecord.self, from: data) {
            return record
        }
        // One-time migration from the separately-keyed V2 layout:
        // only a complete V2 record is adopted, and it is rewritten
        // as a single unit before the V2 keys are cleared.
        if let info = try? storage.data(forKey: Self.v2ProvisioningKey),
           let routingString = try? storage.string(forKey: Self.v2RoutingInfoKey),
           let routing = UInt64(routingString) {
            let record = ProvisioningRecord(
                provisioningInfo: info,
                routingInfo: routing,
                origin: try? storage.string(forKey: Self.v2OriginKey)
            )
            if (try? saveRecord(record)) != nil {
                try? storage.setData(nil, forKey: Self.v2ProvisioningKey)
                try? storage.setString(nil, forKey: Self.v2RoutingInfoKey)
                try? storage.setString(nil, forKey: Self.v2OriginKey)
            }
            return record
        }
        return nil
    }

    private func saveRecord(_ record: ProvisioningRecord) throws {
        try storage.setData(
            JSONEncoder().encode(record),
            forKey: Self.recordKey
        )
    }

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

    private func provision(
        excludingOrigin: String? = nil
    ) async throws -> (routingInfo: UInt64, provisioningInfo: Data, origin: String?) {
        let resp: StartProvisioningResponse = try await sendRequest(
            endpoint: .lookup(\.midStartProvisioning),
            request: StartProvisioningRequest()
        )
        guard let spim = Data(base64Encoded: resp.spim) else { throw ADIError.badStartResponse }
        let (session, cpim) = try await rawProvider.startProvisioning(
            spim: spim, userID: localUserUID, excludingOrigin: excludingOrigin
        )
        let (rinfo, data) = try await endProvisioning(session: session, cpim: cpim)
        return (rinfo, data, session.provisioningOrigin)
    }

    private func makeAnisetteData(
        machineID: Data,
        otp: Data,
        routingInfo: UInt64,
        requestTime: Date
    ) async throws -> AnisetteData {
        AnisetteData(
            clientTime: requestTime,
            routingInfo: routingInfo,
            machineID: machineID.base64EncodedString(),
            localUserID: self.localUserID,
            oneTimePassword: otp.base64EncodedString(),
            deviceInfo: try await deviceInfo(),
        )
    }

    private func clearProvisioning() {
        // Only this format's record is cleared. The legacy record
        // belongs to older binaries and is never deleted here.
        try? storage.setData(nil, forKey: Self.recordKey)
        try? storage.setData(nil, forKey: Self.v2ProvisioningKey)
        try? storage.setString(nil, forKey: Self.v2RoutingInfoKey)
        try? storage.setString(nil, forKey: Self.v2OriginKey)
    }

    public func resetProvisioning() async {
        await Self.gate.acquire()
        defer { Self.gate.release() }
        clearProvisioning()
    }

    private static var providerID: String? {
        "mac-omnisette"
    }

    public var providerID: String? { Self.providerID }

    public func provisioningData() -> ProvisioningData? {
        guard let record = loadRecord() else { return nil }
        return ProvisioningData(
            localUserUID: localUserUID,
            routingInfo: record.routingInfo,
            adiPb: record.provisioningInfo
        )
    }

    public func fetchAnisetteData() async throws -> AnisetteData {
        await Self.gate.acquire()
        defer { Self.gate.release() }
        return try await fetchAnisetteDataLocked()
    }

    private func fetchAnisetteDataLocked() async throws -> AnisetteData {
        if let record = loadRecord(),
           record.origin != nil || !rawProvider.tracksProvisioningOrigin {
            let requestTime = Date()
            var updatedRoutingInfo = record.routingInfo
            do {
                let otpResult = try await rawProvider.requestOTP(
                    userID: localUserUID,
                    routingInfo: &updatedRoutingInfo,
                    provisioningInfo: record.provisioningInfo,
                    origin: record.origin
                )
                return try await makeAnisetteData(
                    machineID: otpResult.machineID, otp: otpResult.otp,
                    routingInfo: updatedRoutingInfo, requestTime: requestTime
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as OmnisetteADIProvider.OmnisetteError {
                // Configuration errors are not a reason to replace
                // the saved record; an unavailable origin falls
                // through to re-provisioning below.
                if case .invalidServerOverride = error { throw error }
                return try await reprovision(excludingOrigin: record.origin)
            } catch {
                // The saved record stays until a replacement has
                // proven itself with a successful OTP request.
                return try await reprovision(excludingOrigin: record.origin)
            }
        }
        return try await reprovision(excludingOrigin: nil)
    }

    private func reprovision(excludingOrigin: String?) async throws -> AnisetteData {
        // Provisioning and the first OTP request form one bounded
        // fallback loop: if a candidate's first OTP fails, try an
        // unfailed alternative origin. A candidate is persisted
        // only after its OTP succeeds, so the previous record
        // remains the last-known-usable one throughout. An explicit
        // single-server pin keeps returning the same origin, which
        // ends the loop after one attempt.
        var excluded = excludingOrigin
        var triedOrigins: Set<String> = []
        var lastError: Error?
        for _ in 0..<3 {
            let (rinfo, data, origin) = try await provision(excludingOrigin: excluded)
            if let origin {
                if triedOrigins.contains(origin) {
                    throw lastError ?? ADIError.noResponse
                }
                triedOrigins.insert(origin)
            }
            var routingInfo = rinfo
            let requestTime = Date()
            do {
                let (mid, otp) = try await rawProvider.requestOTP(
                    userID: localUserUID,
                    routingInfo: &routingInfo,
                    provisioningInfo: data,
                    origin: origin
                )
                try saveRecord(ProvisioningRecord(
                    provisioningInfo: data,
                    routingInfo: rinfo,
                    origin: origin
                ))
                return try await makeAnisetteData(
                    machineID: mid, otp: otp,
                    routingInfo: routingInfo, requestTime: requestTime
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as OmnisetteADIProvider.OmnisetteError {
                if case .invalidServerOverride = error { throw error }
                lastError = error
                excluded = origin
            } catch {
                lastError = error
                excluded = origin
            }
            if origin == nil { break }
        }
        throw lastError ?? ADIError.noResponse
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
