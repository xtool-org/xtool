import Foundation
import Crypto
import ConcurrencyExtras
import Dependencies

/// The reset epoch could not be read during a disclosure
/// check. Distinct from a server/candidate failure: it must
/// propagate to the caller unwrapped and must never advance
/// issuer failover or authorize replacement provisioning,
/// because whether the device was forgotten is unknown.
struct ResetAuthorityUnavailableError: Error {
    let underlying: Error
}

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

    /// Like the above, but `beforeAttempt` runs before each
    /// issuer attempt begins, so the caller can stop failover
    /// (e.g. after a reset) before material reaches a new issuer.
    /// Every conformer must implement this explicitly: a
    /// provider that fails over internally has to run the
    /// callback before each of its own attempts, which no
    /// default implementation can guarantee. A single-issuer
    /// provider may run the callback once and forward to the
    /// callback-free overload.
    func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigins: Set<String>,
        beforeAttempt: @escaping @Sendable () throws -> Void
    ) async throws -> (RawADIProvisioningSession, Data)

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data,
        origin: String?
    ) async throws -> (machineID: Data, otp: Data)

    /// Like the above, but `beforeAttempt` runs before every
    /// OTP attempt, including retries inside the provider, so
    /// the caller can stop the blob being resent (e.g. after
    /// a reset) before each attempt. Every conformer must
    /// implement this explicitly, for the same reason as the
    /// callback-aware `startProvisioning`.
    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data,
        origin: String?,
        beforeAttempt: @escaping @Sendable () throws -> Void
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

    func startProvisioning(
        spim: Data,
        userID: UUID,
        excludingOrigins: Set<String>,
        beforeAttempt: @escaping @Sendable () throws -> Void
    ) async throws -> (any RawADIProvisioningSession, Data) {
        let closure: (Data, UUID) async throws -> (any RawADIProvisioningSession, Data) = unimplemented()
        return try await closure(spim, userID)
    }

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: Data,
        origin: String?,
        beforeAttempt: @escaping @Sendable () throws -> Void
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

    // Serializes reset against record load/save within this
    // process, so a replacement cannot be republished after a
    // reset that completed here. Cross-process, the storage's
    // exclusive access serializes the commit where supported,
    // with generation ordering as the fallback elsewhere.
    private static let stateLock = LockIsolated(())

    public init() {
        @Dependency(\.keyValueStorage) var storage

        // Coordinate the identity read/write with the
        // exclusion saves validate under, so concurrent
        // initializers cannot each mint a different UUID
        // and leave this provider holding one the stored
        // key no longer names. A store that cannot be
        // locked (read-only deployment) falls back to the
        // unlocked read; save-side validation reads the
        // persisted value itself, so it stays correct
        // even then.
        let persistedUID = try? storage.withExclusiveAccess {
            if let string = try? storage.string(
                   forKey: Self.localUserUIDKey
               ),
               let uid = UUID(uuidString: string) {
                return uid
            }
            let uid = UUID()
            try? storage.setString(
                uid.uuidString, forKey: Self.localUserUIDKey
            )
            return uid
        }
        let localUserUID = persistedUID
            ?? (try? storage.string(forKey: Self.localUserUIDKey))
                .flatMap { $0.flatMap { UUID(uuidString: $0) } }
            ?? UUID()
        self.localUserUID = localUserUID
        // localUserID = SHA256(local user UID)
        self.localUserID = Self.makeLocalUserID(for: localUserUID)

        if (try? storage.string(forKey: Self.providerIDKey)) != Self.providerID {
            try? self.resetProvisioning()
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
    // The reset commit, as one atomic value:
    // "<new epoch>:<digests of the blobs being forgotten>".
    // Writing it is the reset: before it lands, the previous
    // epoch and record stay authoritative; once it lands,
    // fetch validity (the digests) and in-flight authority
    // (the embedded epoch, which generation() consults) move
    // together, even if the cleanup after it fails. It is
    // removed only after the epoch is mirrored to
    // generationKey and the reset's deletions land. A legacy
    // pair carries no epoch of its own, so without the
    // digests an interrupted reset is indistinguishable from
    // a pair an older binary wrote after a downgrade, and
    // adopting it would undo the recorded reset: a pair
    // whose blob the tombstone names is never adopted, while
    // a different blob written later still is. Values
    // without an embedded epoch are the previous format
    // (digests only); generation() derives a distinct
    // authority from them so work bound to the pre-reset
    // epoch is still rejected beside them.
    private static let resetTombstoneKey = "XTLProvisioningResetTombstone"
    // Recoverable copy of the authoritative predecessor,
    // written before a publish stages its marker over the
    // routing key, so a publish interrupted before the V3
    // record lands does not destroy the only record.
    // Cleared when the publish completes; reset deletes
    // it too.
    private static let legacyBackupKey = "XTLProvisioningLegacyBackup"

    private static func makeLocalUserID(for userID: UUID) -> String {
        SHA256.hash(data: Data(userID.uuidString.utf8))
            .map { String(format: "%02X", $0) }
            .joined()
    }

    private struct ProvisioningRecord: Codable, Equatable {
        var routingInfo: UInt64
        var provisioningInfo: Data
        var origin: String?
        // The UUID used to create this blob. Processes can
        // initialize different UUIDs concurrently; a reader
        // must use the winner's UUID with its saved record.
        var localUserUID: UUID?
        /// Reset epoch this record was published in. Reset
        /// advances the epoch before deleting anything, so a
        /// record stamped with an older epoch was forgotten
        /// even if the reset was interrupted before its
        /// deletions landed, while a record stamped with the
        /// current epoch whose legacy keys are mid-handoff is
        /// a publish interrupted by process exit and may be
        /// recovered. Nil for records written before stamping
        /// existed: those keep the previous, stricter rules.
        var generation: String?
        /// Published with a staging marker written to the
        /// routing key before this record (see saveRecord).
        /// For such a record, a complete legacy pair holding
        /// a different blob cannot be an interrupted publish
        /// — that state leaves the marker in the routing key
        /// — so it is legacy state written after this record,
        /// e.g. by an older binary after a downgrade. Nil for
        /// records published before staging markers existed,
        /// where that inference is not available.
        var stagedPublish: Bool?
    }

    /// The authoritative predecessor preserved across a
    /// staged publish, stamped with the epoch the publish
    /// began in so a reset since then — which advances the
    /// epoch before deleting anything — invalidates it,
    /// and bound to that publish's staging marker: a marker
    /// naming a different publish must not resurrect this
    /// copy, while the creating publish stopping before
    /// its V3 record lands leaves exactly that marker
    /// behind. The full record is carried because a
    /// nondefault predecessor exists only as a V3 record
    /// behind its sentinel: staging the marker over that
    /// sentinel otherwise leaves the reader refusing the
    /// record with no recoverable copy. Nil only in copies
    /// written before the record was carried, which held a
    /// legacy pair and recover as one; a nil publishMarker
    /// predates the binding and is not recovered. A copy
    /// whose record a legacy-pair recovery would bind to
    /// the wrong origin stamps its generation
    /// "record:<epoch>": earlier readers compare the stamp
    /// verbatim, so they refuse the copy instead of
    /// recovering its blob under the legacy origin, while
    /// this reader accepts the tag only beside the record
    /// it names. A retry that preserves the predecessor
    /// again also stamps the staging marker still in the
    /// routing key as supersededMarker: overwriting the
    /// copy before that marker moves must not strand a
    /// predecessor — a legacy pair above all, which has
    /// no V3 record to match the copy against — behind a
    /// marker naming the earlier publish. When a
    /// mirrored replacement's
    /// routing differs from the numeric routing of the
    /// legacy pair an older binary can read, the mirror is
    /// deferred instead of written: the legacy keys keep
    /// the predecessor pair whole, so no interruption can
    /// expose the replacement blob beside the
    /// predecessor's routing, and deferredMirror carries
    /// that pair's complete record. The copy then stays
    /// after the publish as the evidence binding the
    /// retained pair to the V3 record — publishMarker
    /// naming it, or supersededMarker naming the V3
    /// record a further replacement had not yet replaced
    /// when it stopped — so this reader accepts the V3
    /// record beside the retained pair, while a pair an
    /// older binary wrote after forgetting the device
    /// does not match deferredMirror and wins instead.
    private struct LegacyBackup: Codable {
        var routingInfo: UInt64
        var provisioningInfo: Data
        var generation: String
        var publishMarker: String?
        var record: ProvisioningRecord?
        var supersededMarker: String?
        var deferredMirror: ProvisioningRecord?
    }

    /// Another fetch committed a record while this one was
    /// provisioning. Distinct from a reset: the winner may
    /// be usable, so the caller recovers from it instead of
    /// cancelling the request.
    private struct CompetingSaveError: Error {}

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
    private static func digest(of data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    private static func legacySentinel(for record: ProvisioningRecord) -> String {
        "v3:" + digest(of: record.provisioningInfo)
    }

    /// Staging marker written to the routing key before a
    /// record is published, naming the blob being published.
    /// Nonnumeric, so an older binary cannot treat it as
    /// routing, and stored in a key an older binary's reset
    /// removes, so forgetting the device on either version
    /// also removes the evidence that would let an
    /// interrupted publish be recovered. A record whose
    /// legacy keys are simply absent — no marker, no blob,
    /// no routing — is never recovered on that absence
    /// alone: that is also the state a completed reset
    /// leaves behind.
    private static func stagingMarker(for record: ProvisioningRecord) -> String {
        "v3-staging:" + digest(of: record.provisioningInfo)
    }

    /// Parses a tombstone value into its embedded epoch
    /// (nil for the previous digests-only format) and the
    /// blob digests it names (nil when present but
    /// unreadable as digests — corrupt reset evidence
    /// fails closed rather than reading as no reset).
    private static func parseResetTombstone(
        _ raw: String
    ) -> (epoch: String?, digests: Set<String>?) {
        func digests(_ value: Substring) -> Set<String>? {
            if value.isEmpty { return [] }
            let parts = value.split(separator: ",")
            guard parts.allSatisfy({
                $0.count == 64 && $0.allSatisfy { $0.isHexDigit }
            }) else { return nil }
            return Set(parts.map(String.init))
        }
        let parts = raw.split(
            separator: ":", maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard parts.count == 2 else {
            return (nil, digests(Substring(raw)))
        }
        guard !parts[0].isEmpty else { return (nil, nil) }
        return (String(parts[0]), digests(parts[1]))
    }

    /// Blob digests named by the reset tombstone.
    private func resetTombstoneDigests() throws -> Set<String>? {
        guard let raw = try storage.string(
            forKey: Self.resetTombstoneKey
        ), !raw.isEmpty else { return [] }
        return Self.parseResetTombstone(raw).digests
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
        cpim: Data,
        generation startGeneration: String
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

        // The Apple finish POST may have been pending while the
        // user forgot this device. PTM/TK are provisioning
        // material for the issuer: do not send them after a reset.
        try guardGenerationUnchanged(startGeneration)

        let provisioningInfo: Data
        do {
            provisioningInfo = try await session.endProvisioning(
                routingInfo: rinfo, ptm: ptm, tk: tk
            )
        } catch let error as ResetAuthorityUnavailableError {
            // The session's disclosure check could not read
            // the epoch: propagate unwrapped, never as a
            // candidate failure that would advance failover.
            throw error
        } catch let error where Self.isCancellation(error) {
            throw CancellationError()
        } catch {
            // A reset during the exchange is not a candidate
            // failure and must not advance failover.
            try guardGenerationUnchanged(startGeneration)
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
        excludingOrigins: Set<String>,
        generation startGeneration: String
    ) async throws -> ProvisioningRecord {
        // A transient failure finishing provisioning restarts the
        // whole exchange with a fresh session/CPIM (bounded),
        // rather than replaying the single-use finish POST.
        var attempt = 0
        while true {
            // Never begin (or restart) a remote provisioning
            // exchange after the device was forgotten.
            try guardGenerationUnchanged(startGeneration)
            do {
                let resp: StartProvisioningResponse = try await sendRequest(
                    endpoint: .lookup(\.midStartProvisioning),
                    request: StartProvisioningRequest()
                )
                guard let spim = Data(base64Encoded: resp.spim) else {
                    throw ADIError.badStartResponse
                }
                try guardGenerationUnchanged(startGeneration)
                let storage = self.storage
                let (session, cpim) = try await rawProvider.startProvisioning(
                    spim: spim,
                    userID: localUserUID,
                    excludingOrigins: excludingOrigins,
                    beforeAttempt: {
                        // Checked before every issuer attempt, so
                        // a reset during one issuer's exchange
                        // stops failover before the next issuer
                        // receives the device identifier and SPIM.
                        try Self.checkGeneration(
                            in: storage,
                            unchangedFrom: startGeneration
                        )
                    }
                )
                try guardGenerationUnchanged(startGeneration)
                let (rinfo, data) = try await endProvisioning(
                    session: session, cpim: cpim, generation: startGeneration
                )
                return ProvisioningRecord(
                    routingInfo: rinfo,
                    provisioningInfo: data,
                    origin: session.provisioningOrigin,
                    localUserUID: localUserUID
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
        record: ProvisioningRecord,
        generation startGeneration: String
    ) async throws -> AnisetteData {
        let requestTime = Date()
        var routingInfo = record.routingInfo
        let userID = record.localUserUID ?? localUserUID
        let mid: Data
        let otp: Data
        let storage = self.storage
        do {
            (mid, otp) = try await rawProvider.requestOTP(
                userID: userID,
                routingInfo: &routingInfo,
                provisioningInfo: record.provisioningInfo,
                origin: record.origin,
                beforeAttempt: {
                    // Checked before every OTP attempt,
                    // including provider retries, so the blob
                    // is not resent after the device was
                    // forgotten.
                    try Self.checkGeneration(
                        in: storage,
                        unchangedFrom: startGeneration
                    )
                }
            )
        } catch let error as ResetAuthorityUnavailableError {
            // The attempt check could not read the epoch:
            // propagate unwrapped, never as an OTP failure
            // that would authorize fresh provisioning.
            throw error
        } catch let error where Self.isCancellation(error) {
            throw CancellationError()
        } catch {
            // A reset during the attempt is not an OTP
            // failure at the origin and must not authorize
            // fresh provisioning elsewhere.
            try guardGenerationUnchanged(startGeneration)
            throw CandidateFailure(origin: record.origin, underlying: error)
        }
        return AnisetteData(
            clientTime: requestTime,
            routingInfo: routingInfo,
            machineID: mid.base64EncodedString(),
            localUserID: Self.makeLocalUserID(for: userID),
            oneTimePassword: otp.base64EncodedString(),
            deviceInfo: try await deviceInfo(for: userID),
        )
    }

    private func generation() throws -> String {
        try Self.generation(in: storage)
    }

    /// The reset epoch. While a reset tombstone is present
    /// it is the authority: its embedded epoch is the one
    /// the reset committed, whether or not the mirror to
    /// generationKey landed, so in-flight work and fetch
    /// validity agree on the reset. A tombstone without a
    /// usable embedded epoch (previous format, or corrupt)
    /// still revokes the pre-reset authority by deriving a
    /// distinct one from its contents. With no tombstone,
    /// the mirrored epoch applies; zero only when that key
    /// is confirmed missing — no reset has ever bumped it.
    /// A failed read propagates: converting it to a value
    /// would invent an authority the operation was never
    /// bound to, and could bind it to a post-reset epoch.
    private static func generation(in storage: KeyValueStorage) throws -> String {
        if let raw = try storage.string(forKey: resetTombstoneKey),
           !raw.isEmpty {
            let parsed = parseResetTombstone(raw)
            if let epoch = parsed.epoch, parsed.digests != nil {
                return epoch
            }
            return "reset:" + digest(of: Data(raw.utf8))
        }
        return try storage.string(forKey: generationKey) ?? "0"
    }

    /// Disclosure check run inside provider callbacks,
    /// immediately before provisioning material is sent. A
    /// failed epoch read is wrapped distinctly so no layer
    /// between the callback and the caller can mistake it
    /// for a candidate-server failure and advance failover
    /// or authorize replacement provisioning while whether
    /// the device was forgotten is unknown. A changed epoch
    /// is cancellation, as before.
    private static func checkGeneration(
        in storage: KeyValueStorage,
        unchangedFrom startGeneration: String
    ) throws {
        let current: String
        do {
            current = try generation(in: storage)
        } catch {
            throw ResetAuthorityUnavailableError(underlying: error)
        }
        guard current == startGeneration else {
            throw CancellationError()
        }
    }

    /// A reset since `startGeneration` means the user forgot
    /// this device: abort instead of advancing to another
    /// issuer or recreating provisioning material.
    private func guardGenerationUnchanged(_ startGeneration: String) throws {
        guard try generation() == startGeneration else {
            throw CancellationError()
        }
    }

    private func loadRecord() throws -> ProvisioningRecord? {
        // Reset evidence first: corrupt tombstone data
        // fails closed, and a legacy blob a reset named is
        // never adopted, however complete its pair looks —
        // that is exactly the state an interrupted reset
        // leaves behind. A different blob written after a
        // downgrade is not named and remains adoptable.
        guard let tombstoneDigests = try resetTombstoneDigests()
        else { return nil }
        let legacyInfo = try storage.data(forKey: Self.provisioningKey)
        let legacyRouting = try storage.string(forKey: Self.routingInfoKey)
        // A corrupt record must not brick login forever: it
        // reads as absent and the legacy pair or fresh
        // provisioning takes over. Storage read errors
        // still throw.
        let storedRecord = try storage.data(
            forKey: Self.recordKey
        ).flatMap {
            try? JSONDecoder().decode(
                ProvisioningRecord.self, from: $0
            )
        }
        let storedBackup = try storage.data(
            forKey: Self.legacyBackupKey
        ).flatMap {
            try? JSONDecoder().decode(LegacyBackup.self, from: $0)
        }
        let rawLegacyPair: ProvisioningRecord? = {
            guard let legacyInfo, let legacyRouting,
                  let routingInfo = UInt64(legacyRouting),
                  !tombstoneDigests.contains(Self.digest(of: legacyInfo))
            else { return nil }
            return ProvisioningRecord(
                routingInfo: routingInfo,
                provisioningInfo: legacyInfo,
                origin: rawProvider.legacyProvisioningOrigin,
                localUserUID: localUserUID
            )
        }()
        // The preserved copy binds the legacy pair to the
        // publish that retained or interrupted beside it:
        // stamped with the current epoch (a reset since
        // advances the epoch and invalidates it), its
        // marker naming the stored V3 record, and a carried
        // record matching the pair whole. Only on that
        // evidence is the pair the predecessor the copy
        // preserved, recoverable with its saved UUID
        // instead of this process's; a pair written after
        // a downgrade matches no carried record.
        func preservedPairRecord() throws -> ProvisioningRecord? {
            guard let rawLegacyPair, let storedRecord,
                  let storedBackup,
                  storedBackup.publishMarker
                    == Self.stagingMarker(for: storedRecord)
                    || storedBackup.supersededMarker
                        == Self.stagingMarker(for: storedRecord),
                  let preserved = [
                      storedBackup.record,
                      storedBackup.deferredMirror,
                  ].compactMap({ $0 }).first(where: {
                      $0.provisioningInfo
                          == rawLegacyPair.provisioningInfo
                          && $0.routingInfo
                              == rawLegacyPair.routingInfo
                          && (!rawProvider
                              .tracksProvisioningOrigin
                              || $0.origin == rawProvider
                                  .legacyProvisioningOrigin)
                  }),
                  storedBackup.generation == (try generation())
            else { return nil }
            return preserved
        }
        let legacyPair = try preservedPairRecord() ?? rawLegacyPair

        // A publish interrupted after staging its marker
        // over the routing key but before the V3 record
        // landed leaves the predecessor recoverable only
        // from its preserved copy: a legacy pair lost its
        // routing, and a nondefault record's sentinel was
        // overwritten, so the reader above refuses it.
        // Restore the copy only on reset-aware evidence:
        // the marker still in place (a reset deletes
        // routing, so this is an interrupted publish, not
        // a forgotten device), the copy stamped with the
        // current epoch (a reset since the publish began
        // advances the epoch and invalidates it) and its
        // blob not named by a reset tombstone. The copy
        // carries the blob itself, so recovery does not
        // depend on the legacy blob key still holding it.
        func recoveredLegacyBackup() throws -> ProvisioningRecord? {
            guard let legacyRouting,
                  let backup = storedBackup,
                  !tombstoneDigests.contains(
                      Self.digest(of: backup.provisioningInfo)
                  )
            else { return nil }
            // Normally the current marker identifies the publish
            // that preserved this copy. Before a retry updates that
            // marker, however, its backup may already have replaced
            // the prior one. In that window the carried record is
            // still authoritative only if it exactly matches the
            // current V3 record; the epoch and tombstone checks
            // below still reject records invalidated by reset.
            let backupMatchesCurrentRecord =
                backup.record != nil && backup.record == storedRecord
            guard backup.publishMarker == legacyRouting
                    || backup.supersededMarker == legacyRouting
                    || backupMatchesCurrentRecord
            else { return nil }
            let currentGeneration = try generation()
            guard backup.generation == currentGeneration
                    || (backup.record != nil
                        && backup.generation
                            == "record:" + currentGeneration)
            else { return nil }
            if let record = backup.record {
                // The carried record must be the predecessor
                // the copy's own fields name; a mismatch is
                // corrupt evidence and recovers nothing.
                guard record.routingInfo == backup.routingInfo,
                      record.provisioningInfo
                        == backup.provisioningInfo
                else { return nil }
                return record
            }
            return adoptableLegacy(ProvisioningRecord(
                routingInfo: backup.routingInfo,
                provisioningInfo: backup.provisioningInfo,
                origin: rawProvider.legacyProvisioningOrigin,
                localUserUID: localUserUID
            ))
        }

        if let record = storedRecord {
            // A record a reset named was forgotten even if
            // it carries no epoch stamp (written before
            // stamping existed) and the reset stopped before
            // deleting it. A differing legacy pair not named
            // by the tombstone may still be downgrade state
            // written after that reset.
            if tombstoneDigests.contains(
                Self.digest(of: record.provisioningInfo)
            ) {
                return try adoptableLegacy(legacyPair)
                    ?? recoveredLegacyBackup()
            }
            // A record from an older reset epoch was forgotten,
            // even if that reset stopped before deleting it,
            // and the epoch bump invalidates a legacy blob
            // from before the reset along with it: blob
            // inequality alone does not prove the legacy pair
            // was written after the reset, since an
            // interrupted publish also leaves a different
            // legacy blob beside the new record. Only with
            // additional evidence may a differing complete
            // pair be adopted as legacy state written after a
            // downgrade: for a staged publish, an interrupted
            // publish would have left the staging marker in
            // the routing key, not a complete numeric pair,
            // so a complete differing pair was written after
            // this record was published.
            if let stamped = record.generation,
               stamped != (try generation()) {
                guard record.stagedPublish == true,
                      legacyInfo != record.provisioningInfo
                else { return try recoveredLegacyBackup() }
                return try adoptableLegacy(legacyPair)
                    ?? recoveredLegacyBackup()
            }
            // A staging marker naming this record proves a
            // publish of it was interrupted after the marker
            // landed — including a first publish interrupted
            // before any legacy key was written — and the
            // epoch stamp above proves no reset intervened.
            // Recover the validated record. Absence of both
            // legacy keys without the marker proves nothing:
            // a completed reset leaves exactly that state.
            if legacyRouting == Self.stagingMarker(for: record),
               record.generation != nil {
                return record
            }
            // Deferred mirror: the legacy keys retain a
            // predecessor pair whole beside this record,
            // bound to it by the preserved copy (see
            // LegacyBackup). The epoch stamps prove no
            // reset intervened, and the retained pair
            // matching the copy proves it is the pair a
            // publish retained, not legacy state written
            // after a downgrade. The copy's stamp takes
            // the record: form when the predecessor it
            // preserved was not itself legacy-readable.
            // This holds for a nondefault record too: its
            // publish carries the predecessor's binding
            // forward, so stopping after the copy or the
            // record landed, before the legacy cleanup,
            // still reads the committed record instead of
            // adopting the retained pair over it. The
            // complete V3 record is authoritative here;
            // the retained pair stays consistent for an
            // older binary, never a mixed mirror.
            // Mirrored records are those from the historical
            // default server, or from a provider that does not
            // track origins; they are mirrored into the legacy
            // keys so an older binary can read and forget them.
            let isMirrored = !rawProvider.tracksProvisioningOrigin
                || (record.origin != nil
                    && record.origin == rawProvider.legacyProvisioningOrigin)
            if let legacyPair, let storedBackup,
               let deferred = storedBackup.deferredMirror,
               deferred.provisioningInfo
                   == legacyPair.provisioningInfo,
               deferred.routingInfo == legacyPair.routingInfo,
               // Routing inequality only distinguishes a
               // mirrored replacement from legacy state
               // written after a downgrade: a mirrored
               // publish with equal routing completes its
               // mirror instead of deferring. A nondefault
               // replacement defers its legacy cleanup
               // beside the retained pair whatever its
               // routing, and the marker, epoch and exact
               // retained-pair checks bind it.
               !isMirrored
                   || record.routingInfo != legacyPair.routingInfo,
               record.generation == (try generation()),
               storedBackup.generation == record.generation
                   || storedBackup.generation
                       == "record:" + (record.generation ?? ""),
               storedBackup.publishMarker
                   == Self.stagingMarker(for: record)
                   || storedBackup.supersededMarker
                       == Self.stagingMarker(for: record) {
                return record
            }
            if isMirrored {
                // The mirrored blob is written before the routing
                // mirror, so a blob matching this record means
                // either a complete mirror or a handoff interrupted
                // before routing was written. The complete V3
                // record wins over that mixed pair; a reset deletes
                // the blob and advances the epoch first, so this
                // cannot resurrect a forgotten device. For a
                // staged publish the routing key holds the marker
                // throughout the handoff, so routing simply being
                // absent beside a staged record is not an
                // interrupted publish: it is an older binary's
                // reset that stopped after deleting routing, and
                // must not resurrect the record.
                if legacyInfo == record.provisioningInfo,
                   legacyRouting != nil || record.stagedPublish != true {
                    return record
                }
                // Pre-staging publish interrupted after routing
                // was invalidated but before the replacement blob
                // landed: the old blob remains, routing is gone,
                // and the stamp proves no reset intervened, so
                // the validated replacement is recovered instead
                // of discarded. A staged publish never leaves
                // routing absent, so this recovery does not
                // apply to it.
                if legacyRouting == nil, legacyInfo != nil,
                   record.generation != nil,
                   record.stagedPublish != true {
                    return record
                }
                return try adoptableLegacy(legacyPair)
                    ?? recoveredLegacyBackup()
            }
            // Nondefault record: valid while its sentinel is
            // untouched, or while a handoff interrupted before
            // the sentinel left the blob removed and the
            // previous routing value — numeric, or the previous
            // record's sentinel — behind. The epoch stamp
            // distinguishes that interruption from a reset,
            // which advances the epoch before deleting routing;
            // an older binary's reset deletes routing too, and
            // its reprovisioning writes a complete pair, which
            // wins below. Neither can be mistaken for the
            // interrupted handoff.
            if legacyPair != nil {
                return adoptableLegacy(legacyPair)
            }
            // A staging marker naming a different record is
            // not accepted here: it is also the state an
            // older binary's reset followed by an
            // interrupted publish leaves, and the two
            // cannot be told apart, so the stored record
            // must not be reused on that evidence. The
            // exact-marker check above still recovers a
            // publish of this record, and a preserved legacy
            // copy bound to that marker still recovers the
            // predecessor pair below.
            guard legacyInfo == nil, let legacyRouting,
                  legacyRouting == Self.legacySentinel(for: record)
                    || UInt64(legacyRouting) != nil
                    || (record.generation != nil
                        && legacyRouting.hasPrefix("v3:"))
            else {
                // A legacy blob beside a nondefault record
                // with a staging marker in routing is a
                // publish interrupted before its V3 record
                // landed; the pair that was authoritative
                // before it is recoverable from its preserved
                // copy.
                return try recoveredLegacyBackup()
            }
            return record
        }
        return try adoptableLegacy(legacyPair)
            ?? recoveredLegacyBackup()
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

    private func saveRecord(
        _ record: ProvisioningRecord,
        generation startGeneration: String
    ) throws {
        // Stamp the reset epoch this publish was authorized
        // in, never an epoch read back here: a reset that
        // lands after the conditional check but before this
        // stamp must not adopt the stale candidate into its
        // successor epoch, where a reader would accept it
        // through its staging marker. Stamped with the
        // authorized epoch, the same interruption leaves a
        // record the reader refuses as forgotten. The
        // recheck also stops the publish before it mutates
        // anything when the reset is already visible.
        try guardGenerationUnchanged(startGeneration)
        var record = record
        record.generation = startGeneration
        record.stagedPublish = true
        // Encode before mutating anything, so an encoding
        // failure leaves the previous state intact.
        let encoded = try JSONEncoder().encode(record)
        // Keep the rollback-visible legacy pair only for a record
        // created by the historical default server, the only one
        // an older binary would send it to. A nondefault record
        // must never be readable through the legacy keys.
        let isMirrored = !rawProvider.tracksProvisioningOrigin
            || (record.origin != nil
                && record.origin == rawProvider.legacyProvisioningOrigin)
        let routingValue = isMirrored
            ? "\(record.routingInfo)"
            : Self.legacySentinel(for: record)
        // Snapshot the previous state before mutating, so a
        // failed replacement restores the previous record —
        // including an old nondefault sentinel — instead of
        // destroying it. A snapshot read failure mutates nothing.
        let previous: [(key: String, value: Data?)] = [
            (Self.recordKey, try storage.data(forKey: Self.recordKey)),
            (Self.provisioningKey, try storage.data(forKey: Self.provisioningKey)),
            (Self.routingInfoKey, try storage.data(forKey: Self.routingInfoKey)),
            (Self.legacyBackupKey, try storage.data(forKey: Self.legacyBackupKey)),
        ]
        // Preserve a recoverable copy of the authoritative
        // predecessor before the staging marker overwrites
        // the routing key: a publish interrupted before the
        // V3 record lands would otherwise destroy a legacy
        // pair's routing and a nondefault record's sentinel
        // alike, leaving neither readable. Only what
        // loadRecord accepts right now — under the same
        // exclusion, on the state the conditional publish
        // just verified — is preserved, so a record an
        // older binary already forgot, whose legacy keys it
        // cleared, is never resurrected from this copy.
        // Encoded before mutating anything, like the record
        // itself, and bound to this publish's marker so
        // only this publish stopping early can recover it.
        let marker = Self.stagingMarker(for: record)
        let predecessor = try loadRecord()
        // A predecessor an older binary can read — the
        // historical default origin, or a provider that
        // does not track origins — stays readable through
        // the legacy keys: staging the marker over its
        // numeric routing would strand that pair behind
        // routing the older binary cannot use, so a
        // sequential rollback during the publish would
        // provision a new device and the preserved
        // predecessor would lose to it on return. The
        // marker is staged only when no complete
        // rollback-readable pair is retained beside the
        // publish.
        let predecessorLegacySafe = predecessor.map {
            !rawProvider.tracksProvisioningOrigin
                || $0.origin == rawProvider.legacyProvisioningOrigin
        } ?? false
        // Mirroring a replacement whose routing differs
        // from the retained pair's numeric routing can
        // never be made atomic across the two legacy
        // keys: either write order stops between them
        // with a usable mixed pair an older binary would
        // accept. Defer that mirror instead — the legacy
        // keys keep the predecessor pair whole for the
        // older binary, the V3 record is authoritative
        // here, and the preserved copy binds the two
        // (see LegacyBackup). Equal routing mirrors as
        // before: the replacement blob beside it is the
        // complete pair at every interruption point.
        let legacyBlob = try storage.data(
            forKey: Self.provisioningKey
        )
        let legacyRoutingValue = try storage.string(
            forKey: Self.routingInfoKey
        ).flatMap { UInt64($0) }
        // The complete legacy pair this publish retains
        // or mirrors over, carried in the preserved copy
        // so an interruption beside it recovers the pair
        // whole, saved UUID included. A nondefault
        // replacement carries its predecessor's binding
        // forward the same way: stopping after the
        // copy, or after the record, landed must not
        // strand the committed predecessor behind the
        // retained pair. It stays in the copy after
        // the publish only when the legacy handoff is
        // deferred; a completed mirror or cleanup
        // clears it.
        let retainedPair: ProvisioningRecord? = try {
            guard let predecessor,
                  let legacyBlob,
                  let legacyRoutingValue,
                  let tombstoneDigests
                      = try resetTombstoneDigests(),
                  !tombstoneDigests.contains(
                      Self.digest(of: legacyBlob)
                  )
            else { return nil }
            if predecessor.provisioningInfo == legacyBlob,
               predecessor.routingInfo == legacyRoutingValue {
                return predecessor
            }
            // A further replacement beside an already
            // deferred mirror: carry the retained pair
            // forward only on the evidence that bound it
            // to the predecessor being replaced.
            if let data = try storage.data(
                   forKey: Self.legacyBackupKey
               ),
               let existing = try? JSONDecoder().decode(
                   LegacyBackup.self, from: data
               ),
               let deferred = existing.deferredMirror,
               deferred.provisioningInfo == legacyBlob,
               deferred.routingInfo == legacyRoutingValue,
               existing.generation == startGeneration
                   || existing.generation
                       == "record:" + startGeneration,
               existing.publishMarker
                   == Self.stagingMarker(for: predecessor)
                   || existing.supersededMarker
                       == Self.stagingMarker(for: predecessor) {
                return deferred
            }
            // Only a rollback-readable predecessor's pair
            // may be synthesized from the legacy keys; a
            // nondefault predecessor beside an unbound
            // pair carries nothing forward.
            guard predecessorLegacySafe else { return nil }
            if predecessor.provisioningInfo == legacyBlob {
                var retained = predecessor
                retained.routingInfo = legacyRoutingValue
                return retained
            }
            return ProvisioningRecord(
                routingInfo: legacyRoutingValue,
                provisioningInfo: legacyBlob,
                origin: rawProvider.legacyProvisioningOrigin,
                localUserUID: localUserUID
            )
        }()
        // A mirrored replacement defers its mirror when
        // routing differs. A nondefault replacement
        // defers its legacy cleanup beside a retained
        // rollback-readable pair: deleting that pair
        // would strand an older binary without the
        // default-origin provisioning it could reuse
        // once that server recovers, even though the
        // nondefault blob itself must stay out of the
        // legacy keys. Either way the legacy keys keep
        // the retained pair whole, the V3 record is
        // authoritative here, and the preserved copy
        // binds the two until a later publish mirrors
        // or a reset forgets both. Deferral also
        // requires the retained pair's saved UUID to
        // be the one the legacy keys carry: an older
        // binary pairs the retained blob with the
        // XTLLocalUserUID value, so a retained record
        // saved under a different UUID (concurrent
        // init() calls writing different values) would
        // be sent with the wrong identity. Declining
        // instead mirrors or cleans up as before, and
        // rollback provisions fresh rather than reuse
        // a mismatched pair. The key itself is never
        // rewritten: it also sets this provider's
        // device identity. The comparison reads the
        // persisted value here, under the same
        // exclusion identity initialization takes —
        // this provider's own snapshot can be stale
        // when another initializer's value won, and
        // comparing against it would decline a pair
        // the persisted key actually matches. A
        // retained record with no saved UUID pairs
        // with whatever the key holds, as both
        // readers already do.
        let retainedRollbackReadable = retainedPair.map {
            !rawProvider.tracksProvisioningOrigin
                || $0.origin == rawProvider.legacyProvisioningOrigin
        } ?? false
        let persistedUID = (try? storage.string(
            forKey: Self.localUserUIDKey
        )).flatMap { $0.flatMap { UUID(uuidString: $0) } }
        let retainedUUIDMatchesKey = retainedPair.map {
            $0.localUserUID == nil
                || $0.localUserUID == persistedUID
        } ?? false
        let deferMirror = retainedPair != nil
            && retainedUUIDMatchesKey
            && (isMirrored
                ? legacyRoutingValue != record.routingInfo
                : retainedRollbackReadable)
        // Numeric routing that differs from the
        // replacement's and is not retained whole beside
        // it — no complete pair, or a pair a reset named
        // — is invalidated with the marker before the
        // blob moves, so no interruption pairs the
        // replacement blob with that routing. A deferred
        // handoff never stages the marker: it would
        // overwrite the retained pair's routing and
        // strand the pair it exists to keep whole.
        let stageMarker = !deferMirror
            && (!predecessorLegacySafe
                || (isMirrored
                    && legacyRoutingValue != nil
                    && legacyRoutingValue != record.routingInfo))
        let legacyBackup: Data? = try {
            guard let predecessor,
                  let generation = record.generation
            else { return nil }
            // Tag the stamp when recovering this copy as a
            // legacy pair would assign the wrong origin
            // (see LegacyBackup).
            let legacySafe = predecessorLegacySafe
            // The predecessor was accepted under the state
            // now stored; if that state is an earlier
            // publish's staging marker, carry it so this
            // copy stays recoverable while the marker still
            // names that publish (see LegacyBackup). The
            // epoch and tombstone checks on recovery still
            // reject the copy after any reset.
            let currentRouting = try storage.string(
                forKey: Self.routingInfoKey
            )
            // Beside a deferred mirror the retained pair
            // is not the predecessor's own, so the marker
            // naming the predecessor's record is carried
            // instead: a publish stopping before its V3
            // record lands leaves that record bound to
            // the retained pair, not stranded behind it.
            let supersededMarker: String?
            if let retainedPair,
               retainedPair.provisioningInfo
                   != predecessor.provisioningInfo
                   || retainedPair.routingInfo
                       != predecessor.routingInfo {
                supersededMarker = Self.stagingMarker(
                    for: predecessor
                )
            } else {
                supersededMarker = currentRouting.flatMap {
                    $0.hasPrefix("v3-staging:") ? $0 : nil
                }
            }
            return try JSONEncoder().encode(LegacyBackup(
                routingInfo: predecessor.routingInfo,
                provisioningInfo: predecessor.provisioningInfo,
                generation: legacySafe
                    ? generation : "record:" + generation,
                publishMarker: marker,
                record: predecessor,
                supersededMarker: supersededMarker,
                deferredMirror: retainedPair
            ))
        }()
        // Values this save writes, per key, so restoration only
        // undoes our own writes and never clobbers a newer state
        // another process committed meanwhile.
        var written: [String: Set<Data?>] = [
            Self.recordKey: [encoded],
        ]
        if !deferMirror {
            written[Self.provisioningKey] = [
                isMirrored ? record.provisioningInfo : nil
            ]
            written[Self.routingInfoKey] = stageMarker
                ? [Data(marker.utf8), Data(routingValue.utf8)]
                : [Data(routingValue.utf8)]
        }
        if let legacyBackup {
            // The preserved copy, and its removal once the
            // publish completes.
            written[Self.legacyBackupKey] = [nil, legacyBackup]
        }
        do {
            if let legacyBackup {
                try storage.setData(
                    legacyBackup, forKey: Self.legacyBackupKey
                )
            } else {
                // No accepted predecessor means an existing backup
                // is stale (for example, an older binary reset the
                // legacy pair). Invalidate it before staging so a
                // later marker cannot make it recoverable.
                try removeIfPresent(Self.legacyBackupKey)
            }
            // Stage the publish in the routing key first: the
            // nonnumeric marker invalidates the old routing —
            // no reader can pair a new blob with old numeric
            // routing — and names the blob being published, so
            // a publish interrupted at any later step, even a
            // first publish into an empty store, is recoverable
            // from the marker plus the epoch stamp. A legacy
            // reader that read the old blob before this
            // invalidation and the new routing after the publish
            // can still straddle the commit: no write order
            // closes that window for a reader taking neither
            // the lock nor a snapshot, and a legacy writer
            // clearing the legacy keys after the conditional
            // publish check likewise participates in neither
            // the lock nor the epoch, so this version cannot
            // prevent either overlap. Concurrent use of one
            // profile by two versions is therefore
            // unsupported: operators must stop legacy readers
            // and writers before this version takes over.
            // Sequential use — rollback to an older binary
            // and back — is the supported handoff, and this
            // order keeps every state it can observe
            // consistent or incomplete, never a usable
            // mixed pair.
            if stageMarker {
                try storage.setString(
                    marker, forKey: Self.routingInfoKey
                )
            }
            // Commit the complete record. Until the legacy keys
            // below move, the marker — or, beside a
            // rollback-readable predecessor, the still-complete
            // predecessor pair — identifies the state a reader
            // may recover from.
            try storage.setData(encoded, forKey: Self.recordKey)
            if deferMirror {
                // The legacy keys keep the predecessor pair
                // whole and the preserved copy stays as the
                // evidence binding it to this record (see
                // LegacyBackup): no legacy write here can
                // expose this blob beside the predecessor's
                // routing, at any interruption point.
            } else if isMirrored {
                try storage.setData(
                    record.provisioningInfo, forKey: Self.provisioningKey
                )
                try storage.setString(
                    routingValue, forKey: Self.routingInfoKey
                )
                // The V3 record is recoverable now; the
                // preserved legacy copy must not outlive
                // the publish.
                try removeIfPresent(Self.legacyBackupKey)
            } else {
                // No retained rollback-readable pair beside
                // a nondefault record: remove the blob, then
                // leave the sentinel an older binary's reset
                // would remove (see loadRecord).
                try removeIfPresent(Self.provisioningKey)
                try storage.setString(
                    routingValue, forKey: Self.routingInfoKey
                )
                try removeIfPresent(Self.legacyBackupKey)
            }
        } catch {
            restorePrevious(
                previous, writtenByThisSave: written, marker: marker
            )
            throw error
        }
    }

    /// Best-effort restoration of the pre-save state after a
    /// failed replacement. A key is restored only while it still
    /// holds a value this save wrote (or the invalidated routing
    /// slot); a different value means another process committed
    /// meanwhile and wins. If restoration itself fails, the
    /// partial state is still never a mixed authoritative pair:
    /// loadRecord then prefers the previous pair, the complete
    /// new record, or nothing (forced re-provision).
    private func restorePrevious(
        _ previous: [(key: String, value: Data?)],
        writtenByThisSave written: [String: Set<Data?>],
        marker: String
    ) {
        // Record first, in the order `previous` is built. If
        // the record cannot be put back — its restore failed,
        // or another process committed meanwhile — the legacy
        // keys must not be restored either: the staging marker
        // left in the routing key keeps the new record
        // recoverable, while restoring the old pair beside it
        // would leave a state indistinguishable from legacy
        // state written after a downgrade.
        //
        // Numeric routing is restored only after the blob it
        // belongs with is confirmed in place — already there,
        // or restored successfully. Restoring it beside a
        // blob that could not be put back would leave a
        // complete-looking mixed pair loadRecord could adopt;
        // leaving (or returning) routing to the nonnumeric
        // marker keeps the state incomplete instead. The
        // preserved legacy copy is likewise kept while
        // routing was not restored, since it is then the
        // only recovery path for the previous pair.
        //
        // Published numeric routing is invalidated with the
        // marker before the blob changes at all: restoring
        // the blob first and then failing to move routing
        // would pair the restored blob with this save's
        // routing as a complete-looking mixed pair. If the
        // marker cannot be written, nothing is rolled back
        // and the validated replacement pair stays intact.
        let previousBlob = previous.first {
            $0.key == Self.provisioningKey
        }?.value
        let currentBlob: Data?
        let currentRouting: Data?
        do {
            currentBlob = try storage.data(
                forKey: Self.provisioningKey
            )
            currentRouting = try storage.data(
                forKey: Self.routingInfoKey
            )
        } catch {
            return
        }
        if currentBlob != previousBlob,
           written[Self.provisioningKey]?.contains(currentBlob)
               == true,
           let currentRouting,
           UInt64(String(decoding: currentRouting, as: UTF8.self))
               != nil {
            guard written[Self.routingInfoKey]?
                .contains(currentRouting) == true
            else { return }
            do {
                try storage.setString(
                    marker, forKey: Self.routingInfoKey
                )
            } catch {
                return
            }
        }
        var blobConfirmed = false
        var routingRestored = false
        for (key, value) in previous {
            guard let ours = written[key] else { continue }
            // Read without try?: a key this save deleted reads
            // back as nil and must still be restored, while a
            // failed read means the current value is unknown
            // and must not be clobbered.
            let current: Data?
            do {
                current = try storage.data(forKey: key)
            } catch {
                if key == Self.recordKey { return }
                continue
            }
            if current == value {
                if key == Self.provisioningKey { blobConfirmed = true }
                if key == Self.routingInfoKey { routingRestored = true }
                continue
            }
            guard ours.contains(current) else {
                // A value this save did not write: another
                // process committed meanwhile and wins whole.
                if key == Self.recordKey { return }
                continue
            }
            if key == Self.routingInfoKey, let value,
               UInt64(String(decoding: value, as: UTF8.self)) != nil,
               !blobConfirmed {
                // Do not pair restored numeric routing with
                // an unconfirmed blob. If this save already
                // wrote its numeric routing, return the key
                // to the nonnumeric marker instead.
                if let current,
                   UInt64(String(decoding: current, as: UTF8.self)) != nil {
                    try? storage.setString(marker, forKey: key)
                }
                continue
            }
            if key == Self.legacyBackupKey, !routingRestored {
                continue
            }
            do {
                try storage.setData(value, forKey: key)
                if key == Self.provisioningKey { blobConfirmed = true }
                if key == Self.routingInfoKey { routingRestored = true }
            } catch {
                if key == Self.recordKey { return }
            }
        }
    }

    /// Stored state a fetch based its decisions on. A save
    /// that finds different state under the commit lock —
    /// another process committed, or an older binary forgot
    /// the device without advancing the epoch — must not
    /// publish over it.
    private struct StoredState: Equatable {
        var record: Data?
        var blob: Data?
        var routing: Data?
        // A reset commit (the tombstone value, carrying the
        // new epoch) or its epoch mirror, or a competing
        // publish that preserved a legacy copy, has moved
        // the state this fetch based its decisions on even
        // when the record keys above have not moved yet.
        var resetTombstone: Data?
        var generation: Data?
        var legacyBackup: Data?
    }

    private func storedState() throws -> StoredState {
        StoredState(
            record: try storage.data(forKey: Self.recordKey),
            blob: try storage.data(forKey: Self.provisioningKey),
            routing: try storage.data(forKey: Self.routingInfoKey),
            resetTombstone: try storage.data(
                forKey: Self.resetTombstoneKey
            ),
            generation: try storage.data(
                forKey: Self.generationKey
            ),
            legacyBackup: try storage.data(
                forKey: Self.legacyBackupKey
            )
        )
    }

    /// Saves only if no reset happened since `startGeneration`.
    /// The in-process lock plus the storage's cross-process
    /// exclusive access serialize the whole commit against a
    /// reset or another commit, in this or another process.
    /// Where the backing store cannot exclude other processes,
    /// the generation ordering still applies: reset bumps the
    /// generation before deleting, so either the recheck below
    /// sees the bump and rolls back, or the reset's deletions
    /// land after these writes and remove them — a forced
    /// re-provision, never a mixed record.
    private func saveRecord(
        _ record: ProvisioningRecord,
        ifGenerationUnchanged startGeneration: String,
        expecting expectedState: StoredState
    ) throws {
        try Self.stateLock.withValue { _ in
            try storage.withExclusiveAccess {
                try guardGenerationUnchanged(startGeneration)
                // Conditional publish, checked at the point of
                // mutation under the same exclusion reset and
                // other commits take: state that moved since
                // this fetch loaded it — a successor record, or
                // legacy keys cleared by an older binary's
                // reset, which never advances the epoch — wins,
                // and this save aborts instead of overwriting
                // or resurrecting it.
                guard try storedState() == expectedState else {
                    // Not necessarily a reset: another fetch may
                    // have committed a usable record in the same
                    // epoch. The caller distinguishes by
                    // reloading, and recovers from the winner
                    // instead of cancelling the request. A
                    // cleared store reloads as no usable record
                    // and still cancels there.
                    throw CompetingSaveError()
                }
                try saveRecord(
                    record, generation: startGeneration
                )
                guard try generation() == startGeneration else {
                    rollbackSavedRecord(record)
                    throw CancellationError()
                }
            }
        }
    }

    /// Undoes a save raced by a cross-process reset, removing
    /// only values still equal to what this save wrote, so a
    /// newer record from another process is never deleted.
    private func rollbackSavedRecord(_ record: ProvisioningRecord) {
        if let data = try? storage.data(forKey: Self.recordKey),
           let stored = try? JSONDecoder().decode(
               ProvisioningRecord.self, from: data
           ),
           stored.provisioningInfo == record.provisioningInfo,
           stored.routingInfo == record.routingInfo,
           stored.origin == record.origin {
            try? removeIfPresent(Self.recordKey)
        }
        if (try? storage.data(forKey: Self.provisioningKey))
            == record.provisioningInfo {
            try? removeIfPresent(Self.provisioningKey)
        }
        let routing = try? storage.string(forKey: Self.routingInfoKey)
        if routing == "\(record.routingInfo)"
            || routing == Self.legacySentinel(for: record)
            || routing == Self.stagingMarker(for: record) {
            try? removeIfPresent(Self.routingInfoKey, string: true)
        }
    }

    public func preflightProvisioningMutation() throws {
        // Acquiring the exclusive access a mutation needs —
        // on macOS, the filesystem lock beside the Keychain
        // items — and validating the strict directory
        // write and permission prerequisites under it,
        // including the tombstone write a reset begins
        // with, proves the mutation can land without
        // changing any provisioning state. The lock alone
        // does not: its file can stay writable in a
        // directory values can no longer be written to.
        try storage.withExclusiveAccess {
            try storage.preflightMutation()
        }
    }

    public func resetProvisioning() throws {
        // Only a failure before the commit write is
        // attempted is known not to have committed. The
        // commit write itself can land and still throw,
        // and cleanup after it cannot uncommit, so those
        // failures propagate unwrapped: callers must not
        // restore pre-reset state beside them.
        let commitAttempted = LockIsolated(false)
        do {
        try Self.stateLock.withValue { _ in
          try storage.withExclusiveAccess {
            // Gather what is being forgotten before anything
            // is deleted or the epoch moves: digests of every
            // blob currently stored — legacy pair, V3 record
            // and preserved legacy copy — plus any an earlier
            // interrupted reset already named. Nothing is
            // mutated until the single commit write below;
            // if it fails, the previous epoch and record stay
            // authoritative and the caller can retry.
            let previousTombstone = try storage.string(
                forKey: Self.resetTombstoneKey
            )
            let previousParsed = previousTombstone.flatMap {
                $0.isEmpty ? nil : Self.parseResetTombstone($0)
            }
            var digests = previousParsed?.digests ?? []
            if let blob = try storage.data(
                forKey: Self.provisioningKey
            ) {
                digests.insert(Self.digest(of: blob))
            }
            if let data = try storage.data(forKey: Self.recordKey),
               let record = try? JSONDecoder().decode(
                   ProvisioningRecord.self, from: data
               ) {
                digests.insert(Self.digest(of: record.provisioningInfo))
            }
            if let data = try storage.data(
                   forKey: Self.legacyBackupKey
               ),
               let backup = try? JSONDecoder().decode(
                   LegacyBackup.self, from: data
               ) {
                digests.insert(Self.digest(of: backup.provisioningInfo))
            }
            // The successor epoch is never a previously used
            // authority: it advances past both the mirrored
            // epoch and any epoch an interrupted reset
            // committed, and a corrupt or exhausted counter
            // is replaced with a fresh random epoch instead
            // of wrapping or restarting at a value older
            // work may still hold.
            let mirrored = try storage.string(
                forKey: Self.generationKey
            ) ?? "0"
            let committed = previousParsed?.digests != nil
                ? previousParsed?.epoch : nil
            let next: String
            if let mirroredValue = UInt64(mirrored),
               committed.map({ UInt64($0) != nil }) ?? true {
                let highest = max(
                    mirroredValue,
                    committed.flatMap { UInt64($0) } ?? 0
                )
                next = highest < UInt64.max
                    ? "\(highest + 1)" : UUID().uuidString
            } else {
                next = UUID().uuidString
            }
            // The reset commits in this one write: new epoch
            // and tombstone digests land together, so fetch
            // validity and in-flight authority can never
            // disagree about whether the reset happened.
            commitAttempted.setValue(true)
            try storage.setString(
                next + ":" + digests.sorted()
                    .joined(separator: ","),
                forKey: Self.resetTombstoneKey
            )

            var firstError: Error?
            func attempt(_ operation: () throws -> Void) {
                do { try operation() } catch {
                    if firstError == nil { firstError = error }
                }
            }
            // Mirror the epoch for readers that only know
            // generationKey, and so the tombstone can be
            // removed below without the authority reverting.
            // A failure here does not uncommit the reset:
            // generation() reads the embedded epoch while
            // the tombstone remains, and the tombstone is
            // kept until the mirror lands.
            attempt {
                try storage.setString(next, forKey: Self.generationKey)
            }
            // Routing is deleted before the blob and the
            // record, so any single failed deletion still
            // leaves no usable record behind; the preserved
            // legacy copy goes too, and the tombstone last,
            // once nothing it names remains. Every
            // provisioning deletion is attempted even if an
            // earlier one fails, and the first failure is
            // reported instead of swallowed. A tombstone left behind
            // by a failed deletion names only forgotten
            // blobs, so it cannot block a later record.
            attempt { try removeIfPresent(Self.routingInfoKey, string: true) }
            attempt { try removeIfPresent(Self.provisioningKey) }
            attempt { try removeIfPresent(Self.recordKey) }
            attempt { try removeIfPresent(Self.legacyBackupKey) }
            // The tombstone goes only once the epoch mirror
            // and every deletion it guards have landed:
            // removing it earlier would let the authority
            // revert or the surviving blob be adopted again
            // as if never forgotten.
            if firstError == nil {
                attempt {
                    try removeIfPresent(
                        Self.resetTombstoneKey, string: true
                    )
                }
            }
            if let firstError { throw firstError }
          }
        }
        } catch {
            if commitAttempted.value { throw error }
            throw ResetProvisioningNotCommittedError(
                underlying: error
            )
        }
    }

    private static var providerID: String? {
        "mac-omnisette"
    }

    public var providerID: String? { Self.providerID }

    public func provisioningData() -> ProvisioningData? {
        // No stateLock: the storage exclusion already keeps a
        // commit or reset in another process from interleaving,
        // and loadRecord never treats a mixed state as
        // authoritative if one is read anyway. Holding
        // stateLock across a blocking lock wait would stall
        // unrelated provisioning operations behind it.
        guard let record = try? storage.withSharedAccess({
            try loadRecord()
        }) else { return nil }
        return ProvisioningData(
            localUserUID: record.localUserUID ?? localUserUID,
            routingInfo: record.routingInfo,
            adiPb: record.provisioningInfo
        )
    }

    public var resetAuthority: String? {
        get throws { try generation() }
    }

    public func fetchAnisetteData() async throws -> AnisetteData {
        try await fetchAnisetteData(
            boundToResetAuthority: generation()
        )
    }

    public func fetchAnisetteData(
        boundToResetAuthority authority: String?
    ) async throws -> AnisetteData {
        // Bound to the epoch the caller's operation began in:
        // a reset since then aborts this fetch instead of
        // letting it adopt the post-reset epoch and recreate
        // the forgotten device.
        let startGeneration = try authority ?? generation()
        var failedOrigins: Set<String> = []

        // Cancellable lock acquisition without holding
        // stateLock while waiting: if another process holds
        // the exclusion, cancelling this fetch abandons the
        // wait instead of blocking in flock and stalling every
        // other local provisioning operation behind stateLock.
        // State is revalidated by the generation guard below
        // before any material is sent.
        // Shared access: a read-only store that cannot be
        // locked for writing still serves its cached record;
        // only the save below fails closed there.
        // Stored state first, record second: if a competing
        // commit lands between the two reads in a store whose
        // shared access degraded to an unlocked read, the
        // fingerprint still names the older state, so the
        // conditional save below fails closed instead of
        // publishing over the winner. The reverse order
        // would pair an old record with the winner's
        // fingerprint and let the stale save through.
        var loadedState: StoredState
        let savedRecord: ProvisioningRecord?
        (loadedState, savedRecord) =
            try await storage.withSharedAccessAsync {
                (try storedState(), try loadRecord())
            }
        try guardGenerationUnchanged(startGeneration)
        if let record = savedRecord {
            do {
                try guardGenerationUnchanged(startGeneration)
                let data = try await fetchAnisetteData(
                    record: record, generation: startGeneration
                )
                // Do not hand out anisette data for a device the
                // user forgot while the request was in flight.
                try guardGenerationUnchanged(startGeneration)
                return data
            } catch let error where Self.isCancellation(error) {
                throw CancellationError()
            } catch let failure as CandidateFailure {
                // Only an OTP failure at the creating server may
                // authorize fresh provisioning elsewhere, and only
                // if the device was not forgotten meanwhile:
                // advancing would send the stable device identifier
                // and fresh provisioning material to a new issuer
                // after the reset. Metadata or other errors
                // propagate with the record intact.
                try guardGenerationUnchanged(startGeneration)
                if let origin = failure.origin {
                    failedOrigins.insert(origin)
                }
            }
        }

        // Replacement provisioning is necessary: surface a
        // mutation prerequisite that cannot be met — the
        // cross-process lock, or the strict directory write
        // and permission prerequisites the save needs —
        // before any remote provisioning begins, instead
        // of after it succeeds and only the local save
        // fails. The cached-record path above needs no
        // mutation and stays usable read-only. Cancellable
        // acquisition, like the shared read.
        try await storage.withExclusiveAccessAsync {
            try storage.preflightMutation()
        }
        try guardGenerationUnchanged(startGeneration)

        var lastError: Error?
        for attempt in 0..<3 {
            if attempt > 0,
               !rawProvider.hasAlternativeOrigin(afterFailing: failedOrigins) {
                break
            }
            do {
                try guardGenerationUnchanged(startGeneration)
                let candidate = try await provision(
                    excludingOrigins: failedOrigins,
                    generation: startGeneration
                )
                // Prove the candidate with a real OTP request
                // before it replaces any saved record, but not
                // after the device was forgotten.
                try guardGenerationUnchanged(startGeneration)
                let data = try await fetchAnisetteData(
                    record: candidate, generation: startGeneration
                )
                try saveRecord(
                    candidate,
                    ifGenerationUnchanged: startGeneration,
                    expecting: loadedState
                )
                return data
            } catch let error where Self.isCancellation(error) {
                throw CancellationError()
            } catch is CompetingSaveError {
                // The stale candidate was rejected without
                // overwriting whoever committed meanwhile.
                // Recover from that winner when it is a usable
                // record in the same epoch: reload it and take
                // the OTP from its bound origin. A reset or a
                // cleared store reloads as an epoch mismatch
                // or no usable record, and still cancels.
                try guardGenerationUnchanged(startGeneration)
                let (winnerState, winner) =
                    try await storage.withSharedAccessAsync {
                        (try storedState(), try loadRecord())
                    }
                try guardGenerationUnchanged(startGeneration)
                guard let winner else { throw CancellationError() }
                do {
                    let data = try await fetchAnisetteData(
                        record: winner, generation: startGeneration
                    )
                    try guardGenerationUnchanged(startGeneration)
                    return data
                } catch let failure as CandidateFailure {
                    // The winner's origin cannot serve OTP:
                    // fall through to fresh provisioning
                    // elsewhere, expecting the winner's state
                    // so the next save is conditional on it.
                    try guardGenerationUnchanged(startGeneration)
                    lastError = failure.underlying
                    if let origin = failure.origin {
                        failedOrigins.insert(origin)
                    } else {
                        break
                    }
                    loadedState = winnerState
                }
            } catch let failure as CandidateFailure {
                // A reset during this attempt must not advance
                // failover to another issuer.
                try guardGenerationUnchanged(startGeneration)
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
        try await deviceInfo(for: localUserUID)
    }

    private func deviceInfo(for userID: UUID) async throws -> DeviceInfo {
        let clientInfo = try await clientInfo()
        return DeviceInfo(
            deviceID: userID.uuidString,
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
