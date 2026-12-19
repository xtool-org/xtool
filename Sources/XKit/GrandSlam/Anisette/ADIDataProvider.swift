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

    /// Origin a pre-origin-tracking (legacy) record was created
    /// by, when that is deterministic (the old binary's fixed
    /// default server, or an explicit pin). Nil when unknown:
    /// legacy data must then never be sent to a guessed server.
    var legacyProvisioningOrigin: String? { get }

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

    /// Multi-origin variant: exclude every failed origin, not
    /// just the latest. Default bridges to the single-exclusion
    /// method for existing conformers.
    func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigins: Set<String>
    ) async throws -> (RawADIProvisioningSession, Data)

    /// Whether another candidate can be tried after the given
    /// origins have already failed in this round.
    func hasAlternativeOrigin(afterFailing triedOrigins: Set<String>) -> Bool
}

extension RawADIProvider {
    public var tracksProvisioningOrigin: Bool { false }
    public var legacyProvisioningOrigin: String? { nil }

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

    public func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigins: Set<String>
    ) async throws -> (RawADIProvisioningSession, Data) {
        try await startProvisioning(
            spim: spim,
            userID: userID,
            excludingOrigin: excludingOrigins.first
        )
    }

    public func hasAlternativeOrigin(afterFailing triedOrigins: Set<String>) -> Bool {
        true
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
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let state = LockIsolated(
        (available: true, waiters: [Waiter]())
    )

    func acquire() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                // Check cancellation under the same lock that
                // registers the waiter, so a fetch cancelled
                // before queuing never enters the queue at all.
                enum Decision { case run, queued, cancelled }
                let decision = state.withValue { state -> Decision in
                    if Task.isCancelled { return .cancelled }
                    if state.available {
                        state.available = false
                        return .run
                    }
                    state.waiters.append(Waiter(id: id, continuation: continuation))
                    return .queued
                }
                switch decision {
                case .run: continuation.resume()
                case .cancelled: continuation.resume(throwing: CancellationError())
                case .queued: break
                }
            }
        } onCancel: {
            // Remove and fail the queued waiter so a cancelled
            // fetch never enters the critical section later.
            let waiter = state.withValue { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id })
                else { return nil }
                return state.waiters.remove(at: index)
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    func release() {
        let next = state.withValue { state -> Waiter? in
            if state.waiters.isEmpty {
                state.available = true
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.continuation.resume()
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
            self.forgetDevice()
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
    // Pre-upgrade layout written by older binaries.
    private static let legacyProvisioningKey = "XTLProvisioningInfo"
    private static let legacyRoutingInfoKey = "XTLRoutingInfo"
    // Cross-process reset guard: reset replaces this generation;
    // a fetch that started before a reset in another process
    // refuses to save a replacement record afterwards, so an
    // in-flight fetch cannot resurrect a forgotten device.
    // Best-effort (check-then-save is not one atomic step), but
    // it closes the practical race without a file lock.
    private static let generationKey = "XTLProvisioningGenerationV3"

    private struct ProvisioningRecord: Codable {
        var provisioningInfo: Data
        var routingInfo: UInt64
        var origin: String?
    }

    private func currentGeneration() -> String? {
        try? storage.string(forKey: Self.generationKey) ?? nil
    }

    private func loadV2Record() -> ProvisioningRecord? {
        guard let info = try? storage.data(forKey: Self.v2ProvisioningKey),
              let routingString = try? storage.string(forKey: Self.v2RoutingInfoKey),
              let routing = UInt64(routingString)
        else { return nil }
        // Distinguish a missing origin (nil, genuinely
        // originless) from a read error (throw): on error do
        // not adopt or delete V2, or the blob/origin binding
        // would be lost.
        let origin: String?
        do {
            origin = try storage.string(forKey: Self.v2OriginKey)
        } catch {
            return nil
        }
        return ProvisioningRecord(
            provisioningInfo: info, routingInfo: routing, origin: origin
        )
    }

    private func loadLegacyRecord() -> ProvisioningRecord? {
        guard let info = try? storage.data(forKey: Self.legacyProvisioningKey),
              let routingString = try? storage.string(forKey: Self.legacyRoutingInfoKey),
              let routing = UInt64(routingString)
        else { return nil }
        // Only adopt when the creating operator is deterministic
        // (old binary's fixed default, or an explicit pin).
        // Unknown origin: never send the blob to a guessed server.
        if rawProvider.tracksProvisioningOrigin,
           rawProvider.legacyProvisioningOrigin == nil {
            return nil
        }
        return ProvisioningRecord(
            provisioningInfo: info, routingInfo: routing,
            origin: rawProvider.legacyProvisioningOrigin
        )
    }

    private func loadRecord(migrating: Bool) -> ProvisioningRecord? {
        if let data = try? storage.data(forKey: Self.recordKey),
           let record = try? JSONDecoder().decode(ProvisioningRecord.self, from: data) {
            return record
        }
        if let record = loadV2Record() {
            guard migrating else { return record }
            // Rewrite as a single unit before clearing V2 keys.
            if (try? saveRecord(record)) != nil {
                try? storage.setData(nil, forKey: Self.v2ProvisioningKey)
                try? storage.setString(nil, forKey: Self.v2RoutingInfoKey)
                try? storage.setString(nil, forKey: Self.v2OriginKey)
            }
            return record
        }
        // Pre-upgrade record usable at the same operator: reuse
        // it instead of requiring a fresh Apple provisioning
        // exchange. It is adopted into V3 only after a
        // successful OTP request (see fetch path).
        return loadLegacyRecord()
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
            try await self.httpClient.makeRequest(request, body: body, ephemeral: true, followRedirects: false)
        }

        return try GrandSlamOperationDecoder<Response>.decode(data: response)
    }

    /// Apple finish exchange. Its errors are common to every
    /// candidate and propagate without candidate fallback.
    private func finishWithApple(
        cpim: Data
    ) async throws -> (routingInfo: UInt64, ptm: Data, tk: Data) {
        let resp: EndProvisioningResponse = try await sendRequest(
            endpoint: .lookup(\.midFinishProvisioning),
            request: EndProvisioningRequest(cpim: cpim.base64EncodedString())
        )
        guard let rinfo = UInt64(resp.rinfo),
              let ptm = Data(base64Encoded: resp.ptm),
              let tk = Data(base64Encoded: resp.tk)
            else { throw ADIError.badEndResponse }
        return (rinfo, ptm, tk)
    }

    /// A failure in the final exchange with one candidate server,
    /// tagged with that server's origin so the caller can fall
    /// back to an alternative. Errors common to all candidates
    /// (Apple endpoints, cancellation, configuration) are not
    /// wrapped in this type.
    private struct CandidateFailure: Error {
        let origin: String?
        let underlying: Error
    }

    private func provision(
        excludingOrigins: Set<String>
    ) async throws -> (routingInfo: UInt64, provisioningInfo: Data, origin: String?) {
        let resp: StartProvisioningResponse = try await sendRequest(
            endpoint: .lookup(\.midStartProvisioning),
            request: StartProvisioningRequest()
        )
        guard let spim = Data(base64Encoded: resp.spim) else { throw ADIError.badStartResponse }
        let (session, cpim) = try await rawProvider.startProvisioning(
            spim: spim, userID: localUserUID, excludingOrigins: excludingOrigins
        )
        // Only the anisette finish exchange is candidate-specific;
        // Apple finish errors and reply validation propagate.
        let (rinfo, ptm, tk) = try await finishWithApple(cpim: cpim)
        do {
            let data = try await session.endProvisioning(
                routingInfo: rinfo, ptm: ptm, tk: tk
            )
            return (rinfo, data, session.provisioningOrigin)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as OmnisetteADIProvider.OmnisetteError {
            throw error
        } catch {
            throw CandidateFailure(origin: session.provisioningOrigin, underlying: error)
        }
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
        try? storage.setData(nil, forKey: Self.recordKey)
        try? storage.setData(nil, forKey: Self.v2ProvisioningKey)
        try? storage.setString(nil, forKey: Self.v2RoutingInfoKey)
        try? storage.setString(nil, forKey: Self.v2OriginKey)
    }

    /// Full device forget: every provisioning copy (including
    /// the legacy rollback pair), a fresh generation so
    /// in-flight fetches in other processes cannot resurrect a
    /// record, and a rotated pseudo-device identifier.
    private func forgetDevice() {
        try? storage.setString(UUID().uuidString, forKey: Self.generationKey)
        clearProvisioning()
        try? storage.setData(nil, forKey: Self.legacyProvisioningKey)
        try? storage.setString(nil, forKey: Self.legacyRoutingInfoKey)
        try? storage.setString(UUID().uuidString, forKey: Self.localUserUIDKey)
    }

    public func resetProvisioning() async {
        do {
            try await Self.gate.acquire()
        } catch {
            // Even if waiting for the gate is cancelled, the
            // forget must still happen; the generation bump
            // stops any in-flight fetch from saving afterwards.
            forgetDevice()
            return
        }
        defer { Self.gate.release() }
        forgetDevice()
    }

    private static var providerID: String? {
        "mac-omnisette"
    }

    public var providerID: String? { Self.providerID }

    public func provisioningData() -> ProvisioningData? {
        guard let record = loadRecord(migrating: false) else { return nil }
        return ProvisioningData(
            localUserUID: localUserUID,
            routingInfo: record.routingInfo,
            adiPb: record.provisioningInfo
        )
    }

    public func fetchAnisetteData() async throws -> AnisetteData {
        try await Self.gate.acquire()
        defer { Self.gate.release() }
        return try await fetchAnisetteDataLocked()
    }

    private func fetchAnisetteDataLocked() async throws -> AnisetteData {
        let generation = currentGeneration()
        if let record = loadRecord(migrating: true),
           record.origin != nil || !rawProvider.tracksProvisioningOrigin {
            let requestTime = Date()
            var updatedRoutingInfo = record.routingInfo
            let otpResult: (machineID: Data, otp: Data)
            do {
                otpResult = try await rawProvider.requestOTP(
                    userID: localUserUID,
                    routingInfo: &updatedRoutingInfo,
                    provisioningInfo: record.provisioningInfo,
                    origin: record.origin
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as OmnisetteADIProvider.OmnisetteError {
                // Configuration errors are not a reason to replace
                // the saved record; an unavailable origin falls
                // through to re-provisioning below.
                if case .invalidServerOverride = error { throw error }
                return try await reprovision(excludingOrigin: record.origin, generation: generation)
            } catch {
                // The saved record stays until a replacement has
                // proven itself with a successful OTP request.
                return try await reprovision(excludingOrigin: record.origin, generation: generation)
            }
            // Adopt a legacy/V2 record into the single-unit V3
            // layout only after OTP proved it usable, and only
            // if no reset happened meanwhile. Best-effort: a
            // failed adoption write does not fail this fetch.
            if currentGeneration() == generation,
               (try? storage.data(forKey: Self.recordKey)) == nil {
                try? saveRecord(record)
            }
            // Assembling the result is outside the OTP handler:
            // its failures propagate instead of excluding an origin.
            return try await makeAnisetteData(
                machineID: otpResult.machineID, otp: otpResult.otp,
                routingInfo: updatedRoutingInfo, requestTime: requestTime
            )
        }
        return try await reprovision(excludingOrigin: nil, generation: generation)
    }

    private func reprovision(excludingOrigin: String?, generation: String?) async throws -> AnisetteData {
        // Provisioning, the final exchange, and the first OTP
        // request form one bounded fallback loop. Every failed
        // origin stays excluded for the rest of the round. A
        // candidate is persisted only after its OTP succeeds, so
        // the previous record remains last-known-usable throughout.
        var excluded: Set<String> = excludingOrigin.map { [$0] } ?? []
        var triedOrigins: Set<String> = []
        var lastError: Error?
        for _ in 0..<3 {
            // Stop before starting another exchange when no
            // eligible replacement remains (e.g. a failed pin).
            if !triedOrigins.isEmpty,
               !rawProvider.hasAlternativeOrigin(
                   afterFailing: excluded.union(triedOrigins)
               ) {
                break
            }
            let candidate: (routingInfo: UInt64, provisioningInfo: Data, origin: String?)
            do {
                candidate = try await provision(excludingOrigins: excluded)
            } catch let failure as CandidateFailure {
                lastError = failure.underlying
                if let origin = failure.origin {
                    excluded.insert(origin)
                    triedOrigins.insert(origin)
                    continue
                }
                throw failure.underlying
            }
            let (rinfo, data, origin) = candidate
            if let origin {
                if triedOrigins.contains(origin) {
                    throw lastError ?? ADIError.noResponse
                }
                triedOrigins.insert(origin)
            }
            var routingInfo = rinfo
            let requestTime = Date()
            let otpResult: (machineID: Data, otp: Data)
            do {
                otpResult = try await rawProvider.requestOTP(
                    userID: localUserUID,
                    routingInfo: &routingInfo,
                    provisioningInfo: data,
                    origin: origin
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as OmnisetteADIProvider.OmnisetteError {
                if case .invalidServerOverride = error { throw error }
                lastError = error
                if let origin { excluded.insert(origin) }
                if origin == nil { break }
                continue
            } catch {
                lastError = error
                if let origin { excluded.insert(origin) }
                if origin == nil { break }
                continue
            }
            // Saving and assembling are outside the OTP handler:
            // their failures propagate with the real error instead
            // of trying another origin.
            // A reset in another process during this fetch wins:
            // never resurrect provisioning after a device forget.
            guard currentGeneration() == generation else {
                throw CancellationError()
            }
            try saveRecord(ProvisioningRecord(
                provisioningInfo: data,
                routingInfo: rinfo,
                origin: origin
            ))
            return try await makeAnisetteData(
                machineID: otpResult.machineID, otp: otpResult.otp,
                routingInfo: routingInfo, requestTime: requestTime
            )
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
