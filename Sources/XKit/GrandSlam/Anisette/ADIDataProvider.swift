import Foundation
import ConcurrencyExtras
import Dependencies
import XUtils

public protocol RawADIProvider: Sendable {
    var providerID: String { get }

    /// Whether anisette is generated on this machine rather than by a remote service.
    var isLocal: Bool { get }

    func localUserID(for userID: UUID) -> String

    func clientInfo() async throws -> ClientInfoWithUserAgent

    func startProvisioning(
        spim: Data,
        userID: UUID
    ) async throws -> (RawADIProvisioningSession, Data)

    func requestOTP(
        userID: UUID,
        routingInfo: inout UInt64,
        provisioningInfo: inout Data
    ) async throws -> (machineID: Data, otp: Data)

    /// Releases any cached in-memory session state (for example after provisioning is reset).
    func reset() async
}

extension RawADIProvider {
    public func reset() async {}
}

public struct ClientInfoWithUserAgent: Sendable {
    public let clientInfo: String
    public let akdUserAgent: String
}

private struct UnimplementedRawADIProvider: RawADIProvider {
    let providerID = "unimplemented"
    let isLocal = false

    func localUserID(for userID: UUID) -> String {
        let closure: (UUID) -> String = unimplemented(placeholder: "")
        return closure(userID)
    }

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
        provisioningInfo: inout Data
    ) async throws -> (machineID: Data, otp: Data) {
        let closure: (UUID, inout UInt64, inout Data) async throws -> (Data, Data) = unimplemented()
        return try await closure(userID, &routingInfo, &provisioningInfo)
    }

    func clientInfo() async throws -> ClientInfoWithUserAgent {
        let closure: () async throws -> ClientInfoWithUserAgent = unimplemented()
        return try await closure()
    }
}

enum RawADIProviderDependencyKey: DependencyKey {
    static let testValue: RawADIProvider = UnimplementedRawADIProvider()
    static let liveValue: RawADIProvider = provider(named: ProcessInfo.processInfo.environment["XTL_ANISETTE_PROVIDER"])

    /// `XTL_ANISETTE_PROVIDER` selects `local` (Anisette, macOS/Linux only) or `omnisette`.
    /// The remote provider is a fallback for when local ADI's pinned Apple or Unicorn
    /// downloads become unavailable.
    static func provider(named name: String?) -> RawADIProvider {
        switch name {
        case nil, "": break
        case "omnisette": return OmnisetteADIProvider()
        #if os(macOS) || os(Linux)
        case "local": return AnisetteProvider()
        #endif
        case let name?:
            stderrPrint("warning: Ignoring unsupported XTL_ANISETTE_PROVIDER value '\(name)'.")
        }
        #if os(macOS) || os(Linux)
        return AnisetteProvider()
        #else
        return OmnisetteADIProvider()
        #endif
    }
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

private actor ADIStateGate {
    static let shared = ADIStateGate()

    private var occupied = false
    private var nextID: UInt64 = 0
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !occupied {
            occupied = true
            return
        }
        let id = nextID
        nextID += 1
        try await withTaskCancellationHandler {
            try await enqueueWaiter(id: id)
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func enqueueWaiter(id: UInt64) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                waiters.append((id, continuation))
            }
        }
    }

    private func cancelWaiter(id: UInt64) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        }
    }

    private func release() {
        if waiters.isEmpty {
            occupied = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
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
    @Dependency(\.persistentDirectory) var persistentDirectory

    private let lookupManager = GrandSlamLookupManager()

    private struct Identity: Sendable {
        let localUserUID: UUID
        let localUserID: String
    }
    private let _identity = LockIsolated<Identity?>(nil)

    private struct State: Sendable {
        let routingInfo: UInt64
        let provisioningInfo: Data
    }

    private let _clientInfo = LockIsolated<ClientInfoWithUserAgent?>(nil)

    public init() {}

    private var stateLockURL: URL {
        // Next to the stored state, so cache settings like XTL_TMPDIR can't split the lock.
        persistentDirectory.appendingPathComponent("anisette-state.lock")
    }

    private static var supportsLocalProvider: Bool {
        #if os(macOS) || os(Linux)
        true
        #else
        false
        #endif
    }

    /// Serializes the read → generate → persist transaction on the stored ADI state.
    private func withStateLock<T: Sendable>(
        useFileLock: Bool? = nil,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        try await ADIStateGate.shared.run {
            // Local ADI advances the stored state as it issues OTPs, so other xtool
            // processes have to be kept out too. Remote state never changes.
            guard useFileLock ?? rawProvider.isLocal else { return try await operation() }
            return try await withFileLock(at: stateLockURL, onContention: {
                stderrPrint("Waiting for another xtool process to finish generating Anisette data...")
            }, operation)
        }
    }

    static let localUserUIDKey = "XTLLocalUserUID"
    /// Tags which provider owns the unsuffixed legacy keys (see ``provisioningKey(for:)``).
    static let providerIDKey = "XTLADIProviderID"
    static let legacyProviderID = OmnisetteADIProvider.id

    /// State is kept per provider so that switching `XTL_ANISETTE_PROVIDER` and back
    /// doesn't throw away a provisioned device. The omnisette provider keeps the
    /// unsuffixed keys it has always used, so existing logins carry over.
    static func provisioningKey(for providerID: String) -> String {
        providerID == legacyProviderID ? "XTLProvisioningInfo" : "XTLProvisioningInfo.\(providerID)"
    }

    static func routingInfoKey(for providerID: String) -> String {
        providerID == legacyProviderID ? "XTLRoutingInfo" : "XTLRoutingInfo.\(providerID)"
    }

    /// Every provider ID that may have stored state on this machine.
    private var knownProviderIDs: Set<String> {
        var ids: Set<String> = [rawProvider.providerID, OmnisetteADIProvider.id]
        #if os(macOS) || os(Linux)
        ids.insert(AnisetteProvider.id)
        #endif
        return ids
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
        let clientInfo = try await rawProvider.clientInfo()
        _clientInfo.setValue(clientInfo)
        return clientInfo
    }

    private func makeIdentity(_ localUserUID: UUID) -> Identity {
        let identity = Identity(localUserUID: localUserUID, localUserID: rawProvider.localUserID(for: localUserUID))
        _identity.setValue(identity)
        return identity
    }

    private func storedIdentity() throws -> Identity? {
        if let identity = _identity.value { return identity }
        guard let string = try storage.string(forKey: Self.localUserUIDKey),
              let localUserUID = UUID(uuidString: string)
        else { return nil }
        return makeIdentity(localUserUID)
    }

    /// Must run under the state lock, so concurrent first runs agree on one device ID.
    /// It runs before anything else in the locked transaction, so later lookups inside
    /// it (such as `deviceInfo()` during provisioning) never need the lock again.
    private func lockedIdentity() throws -> Identity {
        if let identity = try storedIdentity() { return identity }
        let localUserUID = UUID()
        try storage.setString(localUserUID.uuidString, forKey: Self.localUserUIDKey)
        return makeIdentity(localUserUID)
    }

    private func identity() async throws -> Identity {
        if let identity = try storedIdentity() { return identity }
        return try await withStateLock { try lockedIdentity() }
    }

    private func storedState() throws -> State? {
        let providerID = rawProvider.providerID
        if providerID == Self.legacyProviderID,
           try storage.string(forKey: Self.providerIDKey) != Self.legacyProviderID {
            // The legacy keys belong to another provider from before state was per provider.
            return nil
        }
        guard let provisioningInfo = try storage.data(forKey: Self.provisioningKey(for: providerID)),
              let routingInfoString = try storage.string(forKey: Self.routingInfoKey(for: providerID)),
              let routingInfo = UInt64(routingInfoString)
        else { return nil }
        return State(routingInfo: routingInfo, provisioningInfo: provisioningInfo)
    }

    private func saveState(_ state: State) throws {
        let providerID = rawProvider.providerID
        try storage.setData(state.provisioningInfo, forKey: Self.provisioningKey(for: providerID))
        try storage.setString("\(state.routingInfo)", forKey: Self.routingInfoKey(for: providerID))
        if providerID == Self.legacyProviderID {
            try storage.setString(providerID, forKey: Self.providerIDKey)
        }
    }

    private func sendRequest<Request: Encodable, Response: Decodable>(
        endpoint: GrandSlamEndpoint,
        identity: Identity,
        request: Request
    ) async throws -> Response {
        let endpointURL = try await lookupManager.fetchURL(forEndpoint: endpoint)

        let body = try Self.encoder.encode(GSARequest(request: request))

        var request = HTTPRequest(url: endpointURL)
        request.method = .post
        request.headerFields = [
            .accept: "*/*",
            .userAgent: try await clientInfo().akdUserAgent,
            .contentType: "text/x-xml-plist",
            .acceptLanguage: "en_US",
            .init(AnisetteData.localUserIDKey)!: identity.localUserID,
        ]
        request.headerFields[.init("X-MMe-Country")!] = Locale.current.region?.identifier

        for (key, value) in try await deviceInfo(for: identity).dictionary {
            request.headerFields[.init(key)!] = value
        }

        let (_, response) = try await self.httpClient.makeRequest(request, body: body, ephemeral: true)

        return try GrandSlamOperationDecoder<Response>.decode(data: response)
    }

    private func endProvisioning(
        session: RawADIProvisioningSession,
        identity: Identity,
        cpim: Data
    ) async throws -> State {
        let resp: EndProvisioningResponse = try await sendRequest(
            endpoint: .lookup(\.midFinishProvisioning),
            identity: identity,
            request: EndProvisioningRequest(cpim: cpim.base64EncodedString())
        )

        guard let rinfo = UInt64(resp.rinfo),
              let ptm = Data(base64Encoded: resp.ptm),
              let tk = Data(base64Encoded: resp.tk)
            else { throw ADIError.badEndResponse }

        let provisioningInfo = try await session.endProvisioning(
            routingInfo: rinfo, ptm: ptm, tk: tk
        )

        return State(routingInfo: rinfo, provisioningInfo: provisioningInfo)
    }

    private func provision(_ identity: Identity) async throws -> State {
        let resp: StartProvisioningResponse = try await sendRequest(
            endpoint: .lookup(\.midStartProvisioning),
            identity: identity,
            request: StartProvisioningRequest()
        )
        guard let spim = Data(base64Encoded: resp.spim) else { throw ADIError.badStartResponse }
        let (session, cpim) = try await rawProvider.startProvisioning(spim: spim, userID: identity.localUserUID)
        return try await endProvisioning(session: session, identity: identity, cpim: cpim)
    }

    private struct OTPResult: Sendable {
        let identity: Identity
        let routingInfo: UInt64
        let machineID: Data
        let otp: Data
    }

    private func requestOTP(identity: Identity, state: State) async throws -> OTPResult {
        let providerID = rawProvider.providerID
        var routingInfo = state.routingInfo
        var provisioningInfo = state.provisioningInfo
        let (mid, otp) = try await rawProvider.requestOTP(
            userID: identity.localUserUID,
            routingInfo: &routingInfo,
            provisioningInfo: &provisioningInfo
        )
        if provisioningInfo != state.provisioningInfo {
            try storage.setData(provisioningInfo, forKey: Self.provisioningKey(for: providerID))
        }
        if routingInfo != state.routingInfo {
            try storage.setString("\(routingInfo)", forKey: Self.routingInfoKey(for: providerID))
        }
        return OTPResult(identity: identity, routingInfo: routingInfo, machineID: mid, otp: otp)
    }

    /// Forgets the device for every provider, not only the active one.
    public func resetProvisioning() async {
        try? await withStateLock(useFileLock: rawProvider.isLocal || Self.supportsLocalProvider) {
            for providerID in knownProviderIDs {
                try? storage.setData(nil, forKey: Self.provisioningKey(for: providerID))
                try? storage.setString(nil, forKey: Self.routingInfoKey(for: providerID))
            }
            try? storage.setString(nil, forKey: Self.providerIDKey)
            await rawProvider.reset()
        }
    }

    public var providerID: String? { rawProvider.providerID }
    public var isLocal: Bool { rawProvider.isLocal }

    public func provisioningData() -> ProvisioningData? {
        guard let identity = try? storedIdentity(),
              let state = try? storedState()
        else { return nil }
        return ProvisioningData(
            localUserUID: identity.localUserUID,
            routingInfo: state.routingInfo,
            adiPb: state.provisioningInfo
        )
    }

    public func fetchAnisetteData() async throws -> AnisetteData {
        let result: OTPResult
        if rawProvider.isLocal {
            result = try await withStateLock {
                let (identity, state) = try await ensureProvisioned()
                return try await requestOTP(identity: identity, state: state)
            }
        } else {
            // Remote state never changes once provisioned, so its OTP requests can run concurrently.
            let (identity, state): (Identity, State)
            if let existingIdentity = try storedIdentity(), let existingState = try storedState() {
                (identity, state) = (existingIdentity, existingState)
            } else {
                (identity, state) = try await withStateLock { try await ensureProvisioned() }
            }
            result = try await requestOTP(identity: identity, state: state)
        }
        return AnisetteData(
            clientTime: Date(),
            routingInfo: result.routingInfo,
            machineID: result.machineID.base64EncodedString(),
            localUserID: result.identity.localUserID,
            oneTimePassword: result.otp.base64EncodedString(),
            deviceInfo: try await deviceInfo(for: result.identity),
        )
    }

    private func ensureProvisioned() async throws -> (Identity, State) {
        let identity = try lockedIdentity()
        if let state = try storedState() {
            return (identity, state)
        }
        let state = try await provision(identity)
        try saveState(state)
        return (identity, state)
    }

    private func deviceInfo(for identity: Identity) async throws -> DeviceInfo {
        let clientInfo = try await clientInfo()
        return DeviceInfo(
            deviceID: identity.localUserUID.uuidString,
            clientInfo: clientInfo.clientInfo,
            akdUserAgent: clientInfo.akdUserAgent,
        )
    }

    public func deviceInfo() async throws -> DeviceInfo {
        try await deviceInfo(for: try await identity())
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
