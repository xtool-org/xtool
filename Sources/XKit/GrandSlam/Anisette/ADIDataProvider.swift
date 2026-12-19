import Foundation
import Crypto
import ConcurrencyExtras
import Dependencies

public protocol RawADIProvider: Sendable {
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

    var tracksProvisioningOrigin: Bool { get }
    var legacyProvisioningOrigin: String? { get }

    func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigins: Set<String>
    ) async throws -> (RawADIProvisioningSession, Data)

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data,
        origin: String?
    ) async throws -> (machineID: Data, otp: Data)

    func hasAlternativeOrigin(afterFailing failed: Set<String>) -> Bool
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
    /// Origin (server) that created this session, if the provider
    /// tracks provisioning provenance. The resulting blob must only
    /// ever be sent back to this origin.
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

extension RawADIProvider {
    /// Whether this provider binds provisioning blobs to the server
    /// that created them. Single-server providers need no binding.
    public var tracksProvisioningOrigin: Bool { false }

    /// Origin a pre-existing (legacy) record was created by, when
    /// that is deterministic. Nil means unknown: never guess.
    public var legacyProvisioningOrigin: String? { nil }

    public func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigins: Set<String>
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

    public func hasAlternativeOrigin(afterFailing failed: Set<String>) -> Bool {
        false
    }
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
    // Origin-bound record: blob, routing info and creating server
    // persisted as one value so they can never be paired wrongly.
    private static let recordKey = "XTLProvisioningRecordV3"
    // Bumped on reset so an in-flight fetch in another process
    // cannot recreate provisioning after the device was forgotten.
    private static let generationKey = "XTLProvisioningGeneration"

    private struct ProvisioningRecord: Codable {
        var routingInfo: UInt64
        var provisioningInfo: Data
        var origin: String?
    }

    private struct CandidateFailure: Error {
        let origin: String?
        let underlying: Error
    }

    /// Transient failure of the single-use finish POST: the
    /// caller restarts provisioning instead of replaying it.
    private struct TransientFinishFailure: Error {
        let underlying: Error
    }

    /// Transports surface cancellation differently (CancellationError,
    /// URLError.cancelled); both are the caller's decision, never a
    /// candidate-server failure.
    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        return Task.isCancelled
    }

    /// Removing an already-absent key is successful cleanup.
    private func removeIfPresent(_ key: String, string: Bool = false) throws {
        do {
            if string {
                try storage.setString(nil, forKey: key)
            } else {
                try storage.setData(nil, forKey: key)
            }
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain
                && error.code == NSFileNoSuchFileError {
            // Already gone: cleanup goal reached.
        }
    }

    /// Marker an older binary's reset removes but never creates:
    /// it clears both legacy keys, and its own provisioning writes
    /// a numeric routing value, not this sentinel. A V3 record is
    /// only valid while the legacy store still agrees with it, so
    /// forgetting the device on either version forgets it on both.
    private static func legacySentinel(for record: ProvisioningRecord) -> String {
        let digest = SHA256.hash(data: record.provisioningInfo)
            .map { String(format: "%02x", $0) }.joined()
        return "v3:" + digest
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
        // Apple's GrandSlam edge rejects client-info naming the OS
        // "<macOS;...>" or the client "com.apple.dt.Xcode" with an
        // HTML 503/403 before credentials are checked. Native macOS
        // reports "<Mac OS X;...>" and "com.apple.akd/1.0", so rewrite
        // those spellings to the ones Apple accepts.
        var sanitized = raw.clientInfo
            .replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
        sanitized = sanitized.replacingOccurrences(
            of: #"com\.apple\.dt\.Xcode(/[0-9][0-9A-Za-z.\-]*)?"#,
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
        request: Request,
        retryTransient: Bool = true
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

        let client = self.httpClient
        let (_, response) = try await GrandSlamRetry.run(
            maxAttempts: retryTransient ? 6 : 1
        ) {
            try await client.makeRequest(request, body: body, ephemeral: true)
        }

        return try GrandSlamOperationDecoder<Response>.decode(data: response)
    }

    private func endProvisioning(
        session: RawADIProvisioningSession,
        cpim: Data
    ) async throws -> (routingInfo: UInt64, provisioningInfo: Data) {
        // The CPIM is single-use session material: never replay
        // this POST after an ambiguous 502/503/504. The caller
        // restarts provisioning with a fresh session instead.
        let resp: EndProvisioningResponse
        do {
            resp = try await sendRequest(
                endpoint: .lookup(\.midFinishProvisioning),
                request: EndProvisioningRequest(cpim: cpim.base64EncodedString()),
                retryTransient: false
            )
        } catch let error where GrandSlamRetry.isTransient(error) {
            throw TransientFinishFailure(underlying: error)
        }

        guard let rinfo = UInt64(resp.rinfo),
              let ptm = Data(base64Encoded: resp.ptm),
              let tk = Data(base64Encoded: resp.tk)
            else { throw ADIError.badEndResponse }

        let provisioningInfo: Data
        do {
            provisioningInfo = try await session.endProvisioning(
                routingInfo: rinfo, ptm: ptm, tk: tk
            )
        } catch let error where Self.isCancellation(error) {
            throw CancellationError()
        } catch {
            // Only failures of the anisette finish exchange itself
            // may advance to another candidate server. Apple-side
            // finish errors above propagate without fallback.
            throw CandidateFailure(
                origin: session.provisioningOrigin,
                underlying: error
            )
        }

        return (rinfo, provisioningInfo)
    }

    private func provision(
        excludingOrigins: Set<String>
    ) async throws -> ProvisioningRecord {
        // A transient failure finishing provisioning restarts the
        // whole exchange with a fresh session/CPIM (bounded),
        // rather than replaying the single-use finish POST.
        var attempt = 0
        while true {
            do {
                let resp: StartProvisioningResponse = try await sendRequest(
                    endpoint: .lookup(\.midStartProvisioning),
                    request: StartProvisioningRequest()
                )
                guard let spim = Data(base64Encoded: resp.spim) else {
                    throw ADIError.badStartResponse
                }
                let (session, cpim) = try await rawProvider.startProvisioning(
                    spim: spim,
                    userID: localUserUID,
                    excludingOrigins: excludingOrigins
                )
                let (rinfo, data) = try await endProvisioning(
                    session: session, cpim: cpim
                )
                return ProvisioningRecord(
                    routingInfo: rinfo,
                    provisioningInfo: data,
                    origin: session.provisioningOrigin
                )
            } catch let failure as TransientFinishFailure where attempt < 2 {
                attempt += 1
                _ = failure
                try await Task.sleep(
                    for: .seconds(GrandSlamRetry.waitSeconds(attempt: attempt))
                )
            } catch let failure as TransientFinishFailure {
                throw failure.underlying
            }
        }
    }

    private func fetchAnisetteData(
        record: ProvisioningRecord
    ) async throws -> AnisetteData {
        let requestTime = Date()
        var routingInfo = record.routingInfo
        let mid: Data
        let otp: Data
        do {
            (mid, otp) = try await rawProvider.requestOTP(
                userID: localUserUID,
                routingInfo: &routingInfo,
                provisioningInfo: record.provisioningInfo,
                origin: record.origin
            )
        } catch let error where Self.isCancellation(error) {
            throw CancellationError()
        } catch {
            throw CandidateFailure(origin: record.origin, underlying: error)
        }
        return AnisetteData(
            clientTime: requestTime,
            routingInfo: routingInfo,
            machineID: mid.base64EncodedString(),
            localUserID: self.localUserID,
            oneTimePassword: otp.base64EncodedString(),
            deviceInfo: try await deviceInfo(),
        )
    }

    private func generation() -> String {
        (try? storage.string(forKey: Self.generationKey)) ?? "0"
    }

    private func loadRecord() throws -> ProvisioningRecord? {
        let legacyInfo = try storage.data(forKey: Self.provisioningKey)
        let legacyRouting = try storage.string(forKey: Self.routingInfoKey)
        let legacyPair: ProvisioningRecord? = {
            guard let legacyInfo, let legacyRouting,
                  let routingInfo = UInt64(legacyRouting)
            else { return nil }
            return ProvisioningRecord(
                routingInfo: routingInfo,
                provisioningInfo: legacyInfo,
                origin: rawProvider.legacyProvisioningOrigin
            )
        }()

        if let data = try storage.data(forKey: Self.recordKey),
           // A corrupt record must not brick login forever: treat
           // it as absent and fall through to the legacy pair or
           // fresh provisioning. Storage read errors still throw.
           let record = try? JSONDecoder().decode(ProvisioningRecord.self, from: data) {
            // Mirrored records (default origin, or a provider that
            // does not track origins) are valid only while the
            // legacy pair still agrees with them, so an older
            // binary's reset forgets them here too.
            let isMirrored = !rawProvider.tracksProvisioningOrigin
                || record.origin == rawProvider.legacyProvisioningOrigin
            if isMirrored {
                // Default-origin record is mirrored in the legacy
                // pair. If an older binary reset or reprovisioned,
                // the pair no longer matches: its state wins.
                if let legacyPair,
                   legacyPair.provisioningInfo == record.provisioningInfo,
                   legacyPair.routingInfo == record.routingInfo {
                    return record
                }
                return adoptableLegacy(legacyPair)
            }
            // Nondefault record: valid only while its sentinel is
            // untouched. An older binary's reset deletes it and
            // its reprovisioning replaces it with a numeric pair;
            // either way the stale V3 record must not come back.
            if legacyPair != nil {
                return adoptableLegacy(legacyPair)
            }
            guard legacyInfo == nil,
                  legacyRouting == Self.legacySentinel(for: record)
            else { return nil }
            return record
        }
        return adoptableLegacy(legacyPair)
    }

    private func adoptableLegacy(
        _ legacyPair: ProvisioningRecord?
    ) -> ProvisioningRecord? {
        // Legacy pair written by older binaries, which only ever
        // used their single default server. Adopt it only when its
        // origin is deterministic; an unknown origin is never sent
        // to a guessed server.
        guard let legacyPair else { return nil }
        if rawProvider.tracksProvisioningOrigin,
           rawProvider.legacyProvisioningOrigin == nil {
            return nil
        }
        return legacyPair
    }

    private func saveRecord(_ record: ProvisioningRecord) throws {
        try storage.setData(
            try JSONEncoder().encode(record),
            forKey: Self.recordKey
        )
        // Keep the rollback-visible legacy pair only for a record
        // created by the historical default server, the only one
        // an older binary would send it to. A nondefault record
        // must never be readable through the legacy keys.
        if !rawProvider.tracksProvisioningOrigin
            || (record.origin != nil
                && record.origin == rawProvider.legacyProvisioningOrigin) {
            try storage.setData(record.provisioningInfo, forKey: Self.provisioningKey)
            try storage.setString("\(record.routingInfo)", forKey: Self.routingInfoKey)
        } else if rawProvider.tracksProvisioningOrigin {
            // No rollback-readable pair, but leave the sentinel an
            // older binary's reset would remove (see loadRecord).
            try removeIfPresent(Self.provisioningKey)
            try storage.setString(
                Self.legacySentinel(for: record),
                forKey: Self.routingInfoKey
            )
        }
    }

    public func resetProvisioning() {
        try? storage.setData(nil, forKey: Self.recordKey)
        try? storage.setData(nil, forKey: Self.provisioningKey)
        try? storage.setString(nil, forKey: Self.routingInfoKey)
        let next = (UInt64(generation()) ?? 0) &+ 1
        try? storage.setString("\(next)", forKey: Self.generationKey)
    }

    private static var providerID: String? {
        "mac-omnisette"
    }

    public var providerID: String? { Self.providerID }

    public func provisioningData() -> ProvisioningData? {
        guard let record = try? loadRecord() else { return nil }
        return ProvisioningData(
            localUserUID: localUserUID,
            routingInfo: record.routingInfo,
            adiPb: record.provisioningInfo
        )
    }

    public func fetchAnisetteData() async throws -> AnisetteData {
        let startGeneration = generation()
        var failedOrigins: Set<String> = []

        if let record = try loadRecord() {
            do {
                return try await fetchAnisetteData(record: record)
            } catch let error where Self.isCancellation(error) {
                throw CancellationError()
            } catch let failure as CandidateFailure {
                // Only an OTP failure at the creating server may
                // authorize fresh provisioning elsewhere. Metadata
                // or other errors propagate with the record intact.
                if let origin = failure.origin {
                    failedOrigins.insert(origin)
                }
            }
        }

        var lastError: Error?
        for attempt in 0..<3 {
            if attempt > 0,
               !rawProvider.hasAlternativeOrigin(afterFailing: failedOrigins) {
                break
            }
            do {
                let candidate = try await provision(excludingOrigins: failedOrigins)
                // Prove the candidate with a real OTP request
                // before it replaces any saved record.
                let data = try await fetchAnisetteData(record: candidate)
                guard generation() == startGeneration else {
                    // A reset in another process forgot this
                    // device while we worked; do not recreate it.
                    throw CancellationError()
                }
                try saveRecord(candidate)
                return data
            } catch let error where Self.isCancellation(error) {
                throw CancellationError()
            } catch let failure as CandidateFailure {
                lastError = failure.underlying
                if let origin = failure.origin {
                    failedOrigins.insert(origin)
                } else {
                    break
                }
            } catch {
                // Apple-side provisioning errors and storage
                // failures propagate without candidate fallback.
                throw error
            }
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
