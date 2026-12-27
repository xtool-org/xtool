import CXKit
import ConcurrencyExtras
import Dependencies
import Foundation
import SwiftyMobileDevice
import XUtils

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Outcome of a bounded cleanup attempt.
public enum ForwardCleanupResult: Sendable {
    case succeeded
    case failed(any Swift.Error)
    case pending
}

/// Tracks port-forward generations and deferred stop ownership across clients targeting the
/// same device so a bounded cleanup never discards unattempted forwards, never sends a stale
/// stop for a reused port, and prevents reusing a remote port while an earlier stop is in flight.
internal final class PortForwardCleanupCoordinator: @unchecked Sendable {
    static let shared = PortForwardCleanupCoordinator()

    struct PortKey: Hashable, Sendable {
        let scope: String
        let remotePort: UInt16
    }

    struct TrackedForward: @unchecked Sendable {
        let scope: String
        let remotePort: UInt16
        let generation: UInt64
        /// Keeps the underlying `PortForward` handle alive until its stop is attempted or skipped.
        let keepAlive: AnyObject?

        init(
            scope: String = "default",
            remotePort: UInt16,
            generation: UInt64,
            keepAlive: AnyObject? = nil
        ) {
            self.scope = scope
            self.remotePort = remotePort
            self.generation = generation
            self.keepAlive = keepAlive
        }
    }

    private struct PortState {
        var activeGeneration: UInt64?
        var inFlightStopGeneration: UInt64?
        var pendingStartCount = 0

        var isEmpty: Bool {
            activeGeneration == nil && inFlightStopGeneration == nil && pendingStartCount == 0
        }
    }

    private let condition = NSCondition()
    private var nextGeneration: UInt64 = 0
    private var statesByPort: [PortKey: PortState] = [:]

    /// Reserves a provisional generation for `(scope, remotePort)` without superseding any
    /// previously active forward until `commitForward` is called. Returns `nil` if an earlier
    /// stop or replacement start for this port is already in flight.
    func beginForward(scope: String = "default", forPort remotePort: UInt16) -> UInt64? {
        let key = PortKey(scope: scope, remotePort: remotePort)
        condition.lock()
        defer { condition.unlock() }
        var state = statesByPort[key] ?? PortState()
        guard state.inFlightStopGeneration == nil, state.pendingStartCount == 0 else {
            return nil
        }
        nextGeneration &+= 1
        if nextGeneration == 0 {
            nextGeneration = 1
        }
        let generation = nextGeneration
        state.pendingStartCount += 1
        statesByPort[key] = state
        return generation
    }

    /// Commits a provisional reservation after the new port forward has started, superseding
    /// any previously active generation so queued deferred stops for older forwards are skipped.
    func commitForward(scope: String = "default", forPort remotePort: UInt16, generation: UInt64) {
        let key = PortKey(scope: scope, remotePort: remotePort)
        condition.lock()
        var state = statesByPort[key] ?? PortState()
        state.pendingStartCount = max(0, state.pendingStartCount - 1)
        state.activeGeneration = generation
        statesByPort[key] = state
        condition.broadcast()
        condition.unlock()
    }

    /// Aborts a provisional reservation when starting the replacement forward fails, leaving
    /// any previously active generation intact so queued cleanup still attempts its stop.
    func abortForward(scope: String = "default", forPort remotePort: UInt16, generation: UInt64) {
        _ = generation
        let key = PortKey(scope: scope, remotePort: remotePort)
        condition.lock()
        if var state = statesByPort[key] {
            state.pendingStartCount = max(0, state.pendingStartCount - 1)
            if state.isEmpty {
                statesByPort.removeValue(forKey: key)
            } else {
                statesByPort[key] = state
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    private func claimStop(for item: TrackedForward, key: PortKey) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while (statesByPort[key]?.pendingStartCount ?? 0) > 0 {
            condition.wait()
        }
        guard var state = statesByPort[key],
              state.activeGeneration == item.generation,
              state.inFlightStopGeneration == nil else {
            return false
        }
        state.inFlightStopGeneration = item.generation
        statesByPort[key] = state
        return true
    }

    private func finishStop(for item: TrackedForward, key: PortKey) {
        condition.lock()
        defer { condition.unlock() }
        guard var state = statesByPort[key] else {
            return
        }
        if state.inFlightStopGeneration == item.generation {
            state.inFlightStopGeneration = nil
        }
        if state.activeGeneration == item.generation {
            state.activeGeneration = nil
        }
        if state.isEmpty {
            statesByPort.removeValue(forKey: key)
        } else {
            statesByPort[key] = state
        }
    }

    /// Stops `forwards` in order on a background cleanup worker, waiting at most until `deadline`.
    /// If the deadline expires while a stop is still running, the worker retains ownership of any
    /// remaining forwards and skips any port whose active generation has since changed.
    @discardableResult
    func stopForwards(
        _ forwards: [TrackedForward],
        until deadline: DispatchTime,
        queue: DispatchQueue,
        onBatchComplete: (@Sendable () -> Void)? = nil,
        stopPort: @escaping @Sendable (UInt16) throws -> Void
    ) -> ForwardCleanupResult {
        guard !forwards.isEmpty else {
            onBatchComplete?()
            return .succeeded
        }
        let semaphore = DispatchSemaphore(value: 0)
        let firstError = LockIsolated<(any Swift.Error)?>(nil)

        queue.async {
            var remaining = forwards
            while !remaining.isEmpty {
                let item = remaining.removeFirst()
                let key = PortKey(scope: item.scope, remotePort: item.remotePort)
                guard self.claimStop(for: item, key: key) else {
                    continue
                }
                do {
                    try stopPort(item.remotePort)
                } catch {
                    firstError.withValue { existing in
                        if existing == nil {
                            existing = error
                        }
                    }
                }
                self.finishStop(for: item, key: key)
            }
            onBatchComplete?()
            semaphore.signal()
        }

        guard semaphore.wait(timeout: deadline) == .success else {
            return .pending
        }
        if let error = firstError.value {
            return .failed(error)
        }
        return .succeeded
    }
}

/// Manages a lockdownd session to a paired Apple Watch via the iPhone's `companion_proxy`.
public final class WatchLockdownClient: @unchecked Sendable {
    public static let lockdownPort: UInt16 = 62078

    public enum Error: LocalizedError, CustomStringConvertible, Sendable {
        case lockdownError(String)
        case missingDevicePublicKey
        case certGenerationFailed(String)
        case pairingTimedOut
        case userDeniedPairing
        case invalidServiceResponse(String)
        case clientClosed
        case portForwardCleanupPending(UInt16)

        public var errorDescription: String? {
            switch self {
            case .lockdownError(let code):
                return "Apple Watch lockdownd error: \(code)"
            case .missingDevicePublicKey:
                return "Apple Watch did not return a DevicePublicKey for pairing."
            case .certGenerationFailed(let message):
                return "Failed to generate Apple Watch pairing certificates: \(message)"
            case .pairingTimedOut:
                return "Timed out waiting for you to tap \"Trust\" on your Apple Watch."
            case .userDeniedPairing:
                return "Pairing was denied on the Apple Watch."
            case .invalidServiceResponse(let service):
                return "Apple Watch did not return a port for service '\(service)'."
            case .clientClosed:
                return "Apple Watch lockdown session is already closed."
            case .portForwardCleanupPending(let port):
                return "Previous companion_proxy cleanup for Apple Watch port \(port) is still pending."
            }
        }

        public var description: String {
            errorDescription ?? "WatchLockdownClient error"
        }
    }

    private struct ActiveService {
        let channel: WatchChannel
        let forward: PortForwardCleanupCoordinator.TrackedForward
    }

    private static let forwardCleanupTimeout: TimeInterval = 2.0
    private static let stopSessionCleanupTimeout: TimeInterval = 1.0
    private static let cleanupQueue = DispatchQueue(
        label: "sh.xtool.watch-cleanup",
        qos: .utility,
        attributes: .concurrent
    )

    private let phoneDevice: Device
    private let companion: CompanionProxyClient
    public let watchUDID: String
    private let channelLock = NSLock()
    private let exchangeLock = NSLock()
    private var channel: WatchChannel
    private var activeServices: [ActiveService] = []
    private var isCancelled = false
    private var isClosed = false
    private var pairRecord: WatchPairRecord?
    private var sessionID: String?
    private var lockdownForward: PortForwardCleanupCoordinator.TrackedForward?

    private var inactiveError: (any Swift.Error)? {
        channelLock.lock()
        defer { channelLock.unlock() }
        if isCancelled {
            return CancellationError()
        }
        if isClosed {
            return Error.clientClosed
        }
        return nil
    }

    /// Cancels any active lockdown or service channel associated with this client.
    public func cancel() {
        channelLock.lock()
        isCancelled = true
        let lockdownChannel = channel
        let serviceChannels = activeServices.map(\.channel)
        channelLock.unlock()
        lockdownChannel.cancel()
        for serviceChannel in serviceChannels {
            serviceChannel.cancel()
        }
    }

    @discardableResult
    internal static func runBoundedCleanup(
        timeout: TimeInterval,
        _ operation: @escaping @Sendable () throws -> Void
    ) -> ForwardCleanupResult {
        let deadline = DispatchTime.now() + max(0, timeout)
        return runBoundedCleanup(until: deadline, operation)
    }

    @discardableResult
    internal static func runBoundedCleanup(
        until deadline: DispatchTime,
        _ operation: @escaping @Sendable () throws -> Void
    ) -> ForwardCleanupResult {
        let semaphore = DispatchSemaphore(value: 0)
        let capturedError = LockIsolated<(any Swift.Error)?>(nil)
        cleanupQueue.async {
            do {
                try operation()
            } catch {
                capturedError.setValue(error)
            }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: deadline) == .success else {
            return .pending
        }
        if let error = capturedError.value {
            return .failed(error)
        }
        return .succeeded
    }

    @discardableResult
    private func stopForwardsBounded(
        _ forwards: [PortForwardCleanupCoordinator.TrackedForward],
        until deadline: DispatchTime? = nil
    ) -> ForwardCleanupResult {
        let companion = self.companion
        let targetDeadline = deadline ?? (DispatchTime.now() + Self.forwardCleanupTimeout)
        return companion.forwardCleanup.stopForwards(
            forwards,
            until: targetDeadline,
            queue: Self.cleanupQueue
        ) { port in
            try companion.stopForwardingServicePort(port)
        }
    }

    public private(set) var displayName: String?
    public private(set) var productType: String?

    private init(
        phoneDevice: Device,
        companion: CompanionProxyClient,
        watchUDID: String,
        channel: WatchChannel,
        lockdownForward: PortForwardCleanupCoordinator.TrackedForward
    ) {
        self.phoneDevice = phoneDevice
        self.companion = companion
        self.watchUDID = watchUDID
        self.channel = channel
        self.lockdownForward = lockdownForward
    }

    internal static func combineCleanupResults(
        _ first: ForwardCleanupResult,
        _ second: ForwardCleanupResult
    ) -> ForwardCleanupResult {
        switch (first, second) {
        case (.succeeded, .succeeded):
            return .succeeded
        case (.pending, _), (_, .pending):
            return .pending
        case (.failed(let error), _):
            return .failed(error)
        case (.succeeded, .failed(let error)):
            return .failed(error)
        }
    }

    private static func startTrackedForward(
        remotePort: UInt16,
        companion: CompanionProxyClient
    ) throws -> (forward: CompanionProxyClient.PortForward, tracked: PortForwardCleanupCoordinator.TrackedForward) {
        let scope = companion.cleanupScope
        guard let generation = companion.forwardCleanup.beginForward(scope: scope, forPort: remotePort) else {
            throw Error.portForwardCleanupPending(remotePort)
        }
        let forward: CompanionProxyClient.PortForward
        do {
            forward = try companion.startForwardingServicePort(remotePort)
        } catch {
            companion.forwardCleanup.abortForward(scope: scope, forPort: remotePort, generation: generation)
            throw error
        }
        companion.forwardCleanup.commitForward(scope: scope, forPort: remotePort, generation: generation)
        let tracked = PortForwardCleanupCoordinator.TrackedForward(
            scope: scope,
            remotePort: forward.remotePort,
            generation: generation,
            keepAlive: forward
        )
        return (forward, tracked)
    }

    public static func connect(
        phoneDevice: Device,
        companion: CompanionProxyClient,
        watchUDID: String,
        pairTimeout: TimeInterval = 120,
        status: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> WatchLockdownClient {
        let client = try await WatchAppInstaller.runBlockingIO {
            let (forward, tracked) = try Self.startTrackedForward(
                remotePort: Self.lockdownPort,
                companion: companion
            )
            let connection: Device.Connection
            do {
                connection = try phoneDevice.connect(to: forward.localPort)
            } catch {
                companion.forwardCleanup.stopForwards(
                    [tracked],
                    until: DispatchTime.now() + Self.forwardCleanupTimeout,
                    queue: Self.cleanupQueue
                ) { port in
                    try companion.stopForwardingServicePort(port)
                }
                throw error
            }
            return WatchLockdownClient(
                phoneDevice: phoneDevice,
                companion: companion,
                watchUDID: watchUDID,
                channel: WatchChannel(connection: connection),
                lockdownForward: tracked
            )
        }

        do {
            try await withTaskCancellationHandler {
                try await client.establishSession(pairTimeout: pairTimeout, status: status)
            } onCancel: {
                client.cancel()
            }
            return client
        } catch {
            await WatchAppInstaller.runBlockingIOIgnoringError { _ = client.close() }
            throw error
        }
    }

    /// Closes the lockdown session and stops all active forwards within a bounded cleanup deadline.
    /// Any forwards whose stops have not completed before the deadline remain owned by the
    /// background cleanup worker and are skipped if their remote port has since been reused.
    @discardableResult
    public func close() -> ForwardCleanupResult {
        let lockdownChannel: WatchChannel
        let wasCancelled: Bool
        let remainingForwards: [PortForwardCleanupCoordinator.TrackedForward]
        let sessionToStop: String?
        let lockdownForwardToStop: PortForwardCleanupCoordinator.TrackedForward?

        do {
            channelLock.lock()
            isClosed = true
            wasCancelled = isCancelled
            lockdownChannel = channel
            let services = activeServices
            activeServices.removeAll()
            sessionToStop = sessionID
            sessionID = nil
            lockdownForwardToStop = lockdownForward
            lockdownForward = nil
            channelLock.unlock()
            remainingForwards = services.map(\.forward)
        }

        let cleanupDeadline = DispatchTime.now() + Self.forwardCleanupTimeout
        var stopSessionResult: ForwardCleanupResult = .succeeded
        if !wasCancelled, let sessionToStop {
            let stopSessionDeadline = min(
                cleanupDeadline,
                DispatchTime.now() + Self.stopSessionCleanupTimeout
            )
            let exchangeLock = self.exchangeLock
            stopSessionResult = Self.runBoundedCleanup(until: stopSessionDeadline) {
                try exchangeLock.withLock {
                    _ = try Self.performExchange([
                        "Label": "xtool",
                        "Request": "StopSession",
                        "SessionID": sessionToStop,
                    ], on: lockdownChannel)
                }
            }
            if case .pending = stopSessionResult {
                lockdownChannel.cancel()
            }
        }

        let forwardsToStop = remainingForwards.reversed()
            + (lockdownForwardToStop.map { [$0] } ?? [])
        let forwardResult = stopForwardsBounded(forwardsToStop, until: cleanupDeadline)
        return Self.combineCleanupResults(stopSessionResult, forwardResult)
    }

    public func startService(_ serviceName: String) throws -> WatchChannel {
        if let error = inactiveError {
            throw error
        }
        let response = try request("StartService", fields: ["Service": serviceName])
        if let error = inactiveError {
            throw error
        }
        guard let portNumber = response["Port"] as? Int,
              let remotePort = UInt16(exactly: portNumber) else {
            throw Error.invalidServiceResponse(serviceName)
        }
        let enableSSL = (response["EnableServiceSSL"] as? Bool) ?? false

        let (forward, tracked) = try Self.startTrackedForward(
            remotePort: remotePort,
            companion: companion
        )

        var registeredChannel: WatchChannel?
        do {
            if let error = inactiveError {
                throw error
            }
            let conn = try phoneDevice.connect(to: forward.localPort)
            let serviceChannel = WatchChannel(connection: conn)
            channelLock.lock()
            let cancelledNow = isCancelled
            let closedNow = isClosed
            if !cancelledNow && !closedNow {
                activeServices.append(ActiveService(channel: serviceChannel, forward: tracked))
            }
            channelLock.unlock()
            if cancelledNow || closedNow {
                serviceChannel.cancel()
                throw cancelledNow ? CancellationError() : Error.clientClosed
            }
            registeredChannel = serviceChannel
            if enableSSL, let pairRecord {
                try serviceChannel.enableTLS(
                    hostCertificatePEM: pairRecord.hostCertificate,
                    rootCertificatePEM: pairRecord.rootCertificate,
                    hostPrivateKeyPEM: pairRecord.hostPrivateKey,
                    deviceCertificatePEM: pairRecord.deviceCertificate
                )
            }
            if let error = inactiveError {
                serviceChannel.cancel()
                throw error
            }
            return serviceChannel
        } catch {
            if let registeredChannel {
                _ = detachService(registeredChannel)
            }
            registeredChannel = nil
            stopForwardsBounded([tracked])
            throw error
        }
    }

    private func detachService(
        _ serviceChannel: WatchChannel
    ) -> PortForwardCleanupCoordinator.TrackedForward? {
        channelLock.lock()
        defer { channelLock.unlock() }
        guard let index = activeServices.firstIndex(where: { $0.channel === serviceChannel }) else {
            return nil
        }
        return activeServices.remove(at: index).forward
    }

    /// Detaches `serviceChannel` from this client and starts bounded cleanup of its port forward.
    @discardableResult
    public func releaseService(_ serviceChannel: WatchChannel) -> ForwardCleanupResult {
        guard let forward = detachService(serviceChannel) else {
            return .succeeded
        }
        return stopForwardsBounded([forward])
    }

    /// Opens a Watch service for the scope of `body` and performs bounded cleanup of its channel
    /// and port forward before returning or propagating any error from `body`.
    /// Cleanup status (`.succeeded`, `.failed`, or `.pending`) is delivered to `onCleanup`
    /// without replacing any error thrown by `body`.
    public func withService<T>(
        _ serviceName: String,
        onCleanup: (ForwardCleanupResult) -> Void = { _ in },
        body: (WatchChannel) throws -> T
    ) throws -> T {
        var forwardToStop: PortForwardCleanupCoordinator.TrackedForward?
        let bodyResult: Result<T, any Swift.Error>
        do {
            let serviceChannel = try startService(serviceName)
            defer {
                forwardToStop = detachService(serviceChannel)
            }
            bodyResult = .success(try body(serviceChannel))
        } catch {
            bodyResult = .failure(error)
        }
        if let forwardToStop {
            let cleanupResult = stopForwardsBounded([forwardToStop])
            onCleanup(cleanupResult)
        }
        return try bodyResult.get()
    }
}

// MARK: - Lockdown session and pairing

extension WatchLockdownClient {
    private func establishSession(
        pairTimeout: TimeInterval,
        status: @escaping @Sendable (String) -> Void
    ) async throws {
        if let cached = Self.loadPairRecord(forWatchUDID: watchUDID) {
            let connected = try await WatchAppInstaller.runBlockingIO {
                try self.startSession(with: cached, allowRetryOnTLSError: true)
            }
            if connected {
                self.pairRecord = cached
                await WatchAppInstaller.runBlockingIOIgnoringError { self.loadDeviceSummary() }
                return
            }
        }

        // Re-open a clean lockdown connection if the cached pair record failed TLS.
        try await WatchAppInstaller.runBlockingIO { try self.reconnectLockdown() }
        try Task.checkCancellation()
        let freshRecord = try await pair(timeout: pairTimeout, status: status)
        let connected = try await WatchAppInstaller.runBlockingIO {
            try self.startSession(with: freshRecord, allowRetryOnTLSError: false)
        }
        guard connected else {
            throw Error.lockdownError("StartSession failed after pairing")
        }
        Self.savePairRecord(freshRecord, forWatchUDID: watchUDID, status: status)
        self.pairRecord = freshRecord
        await WatchAppInstaller.runBlockingIOIgnoringError { self.loadDeviceSummary() }
    }

    private func reconnectLockdown() throws {
        if let error = inactiveError {
            throw error
        }
        let previousForward: PortForwardCleanupCoordinator.TrackedForward? = channelLock.withLock {
            let existing = lockdownForward
            lockdownForward = nil
            return existing
        }
        if let previousForward {
            _ = stopForwardsBounded([previousForward])
        }

        let (forward, tracked) = try Self.startTrackedForward(
            remotePort: Self.lockdownPort,
            companion: companion
        )

        let connection: Device.Connection
        do {
            connection = try phoneDevice.connect(to: forward.localPort)
        } catch {
            stopForwardsBounded([tracked])
            throw error
        }
        let newChannel = WatchChannel(connection: connection)
        channelLock.lock()
        let cancelledNow = isCancelled
        let closedNow = isClosed
        if !cancelledNow && !closedNow {
            self.channel = newChannel
            self.lockdownForward = tracked
        }
        channelLock.unlock()
        if cancelledNow || closedNow {
            newChannel.cancel()
            stopForwardsBounded([tracked])
            throw cancelledNow ? CancellationError() : Error.clientClosed
        }
    }

    private func loadDeviceSummary() {
        displayName = (try? getValue(key: "DeviceName")) as? String
        productType = (try? getValue(key: "ProductType")) as? String
    }

    private func startSession(with record: WatchPairRecord, allowRetryOnTLSError: Bool) throws -> Bool {
        let response: [String: Any]
        do {
            response = try request("StartSession", fields: [
                "HostID": record.hostID,
                "SystemBUID": record.systemBUID,
            ])
        } catch Error.lockdownError(let code)
            where code == "InvalidHostID" || code == "InvalidConnection" {
            return false
        }

        guard let newSessionID = response["SessionID"] as? String, !newSessionID.isEmpty else {
            return false
        }
        channelLock.withLock {
            self.sessionID = newSessionID
        }
        if (response["EnableSessionSSL"] as? Bool) == true {
            do {
                let lockdownChannel = channelLock.withLock { self.channel }
                try lockdownChannel.enableTLS(
                    hostCertificatePEM: record.hostCertificate,
                    rootCertificatePEM: record.rootCertificate,
                    hostPrivateKeyPEM: record.hostPrivateKey,
                    deviceCertificatePEM: record.deviceCertificate
                )
            } catch is CancellationError {
                channelLock.withLock { self.sessionID = nil }
                throw CancellationError()
            } catch {
                channelLock.withLock { self.sessionID = nil }
                if allowRetryOnTLSError {
                    return false
                }
                throw error
            }
        }
        return true
    }

    private func pair(
        timeout: TimeInterval,
        status: @escaping @Sendable (String) -> Void
    ) async throws -> WatchPairRecord {
        let (pubKeyData, wifiAddress) = try await WatchAppInstaller.runBlockingIO {
            guard let pubKeyData = try self.getValue(key: "DevicePublicKey") as? Data,
                  !pubKeyData.isEmpty else {
                throw Error.missingDevicePublicKey
            }
            let wifiAddress = (try? self.getValue(key: "WiFiAddress")) as? String
            return (pubKeyData, wifiAddress)
        }
        let certs = try await WatchAppInstaller.runBlockingIO {
            try Self.generatePairCertificates(devicePublicKeyPEM: pubKeyData)
        }

        let hostID = UUID().uuidString.uppercased()
        let systemBUID = UUID().uuidString.uppercased()
        let candidate = WatchPairRecord(
            deviceCertificate: certs.deviceCert,
            hostCertificate: certs.hostCert,
            hostPrivateKey: certs.hostKey,
            rootCertificate: certs.rootCert,
            rootPrivateKey: certs.rootKey,
            hostID: hostID,
            systemBUID: systemBUID,
            wifiMACAddress: wifiAddress,
            escrowBag: nil
        )

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        var notifiedUser = false
        while true {
            try Task.checkCancellation()
            if clock.now >= deadline {
                throw Error.pairingTimedOut
            }
            do {
                let escrowBag = try await WatchAppInstaller.runBlockingIO {
                    let pairFields: [String: Any] = [
                        "HostName": ProcessInfo.processInfo.hostName,
                        "PairRecord": candidate.toLockdownPairDictionary(),
                        "ProtocolVersion": "2",
                        "PairingOptions": ["ExtendedPairingErrors": true],
                    ]
                    let response = try self.request("Pair", fields: pairFields)
                    return response["EscrowBag"] as? Data
                }
                if clock.now >= deadline {
                    throw Error.pairingTimedOut
                }
                return WatchPairRecord(
                    deviceCertificate: candidate.deviceCertificate,
                    hostCertificate: candidate.hostCertificate,
                    hostPrivateKey: candidate.hostPrivateKey,
                    rootCertificate: candidate.rootCertificate,
                    rootPrivateKey: candidate.rootPrivateKey,
                    hostID: candidate.hostID,
                    systemBUID: candidate.systemBUID,
                    wifiMACAddress: candidate.wifiMACAddress,
                    escrowBag: escrowBag
                )
            } catch Error.lockdownError("PairingDialogResponsePending") {
                if !notifiedUser {
                    status("If prompted on your Apple Watch, tap \"Trust\" to pair.")
                    notifiedUser = true
                }
                if clock.now >= deadline {
                    throw Error.pairingTimedOut
                }
                try await Task.sleep(for: .seconds(1))
            } catch Error.lockdownError("UserDeniedPairing") {
                throw Error.userDeniedPairing
            }
        }
    }

    private func getValue(domain: String? = nil, key: String? = nil) throws -> Any? {
        var fields: [String: Any] = [:]
        if let domain { fields["Domain"] = domain }
        if let key { fields["Key"] = key }
        let response = try request("GetValue", fields: fields)
        return response["Value"]
    }

    private static func performExchange(
        _ payload: [String: Any],
        on lockdownChannel: WatchChannel
    ) throws -> [String: Any] {
        try lockdownChannel.sendPlist(payload)
        let response = try lockdownChannel.receivePlist()
        if let error = response["Error"] as? String {
            throw Error.lockdownError(error)
        }
        return response
    }

    private func request(_ name: String, fields: [String: Any] = [:]) throws -> [String: Any] {
        try exchangeLock.withLock {
            if let error = inactiveError {
                throw error
            }
            var payload = fields
            payload["Label"] = "xtool"
            payload["Request"] = name
            let lockdownChannel = channelLock.withLock { self.channel }
            return try Self.performExchange(payload, on: lockdownChannel)
        }
    }
}

// MARK: - Pairing certificates and storage

extension WatchLockdownClient {
    internal struct GeneratedCerts {
        let rootCert: Data
        let rootKey: Data
        let hostCert: Data
        let hostKey: Data
        let deviceCert: Data
    }

    internal static func generatePairCertificates(devicePublicKeyPEM: Data) throws -> GeneratedCerts {
        var raw = xtl_pair_certs_t()
        var errBuf = [CChar](repeating: 0, count: 256)
        let status = devicePublicKeyPEM.withUnsafeBytes { buf in
            xtl_generate_pair_certs(buf.baseAddress!, buf.count, &raw, &errBuf, errBuf.count)
        }
        defer { xtl_pair_certs_free(&raw) }

        guard status == 0,
              let rootCertPtr = raw.root_cert_pem,
              let rootKeyPtr = raw.root_key_pem,
              let hostCertPtr = raw.host_cert_pem,
              let hostKeyPtr = raw.host_key_pem,
              let deviceCertPtr = raw.device_cert_pem else {
            let message = errBuf.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "unknown OpenSSL error" }
                return String(cString: base)
            }
            throw Error.certGenerationFailed(message)
        }

        return GeneratedCerts(
            rootCert: Data(bytes: rootCertPtr, count: raw.root_cert_len),
            rootKey: Data(bytes: rootKeyPtr, count: raw.root_key_len),
            hostCert: Data(bytes: hostCertPtr, count: raw.host_cert_len),
            hostKey: Data(bytes: hostKeyPtr, count: raw.host_key_len),
            deviceCert: Data(bytes: deviceCertPtr, count: raw.device_cert_len)
        )
    }

    private static func pairRecordURL(forWatchUDID udid: String) -> URL {
        @Dependency(\.persistentDirectory) var persistentDirectory
        return persistentDirectory
            .appendingPathComponent("watch-pairing", isDirectory: true)
            .appendingPathComponent("\(udid).plist")
    }

    private static func loadPairRecord(forWatchUDID udid: String) -> WatchPairRecord? {
        let primary = pairRecordURL(forWatchUDID: udid)
        let fallback = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".pymobiledevice3", isDirectory: true)
            .appendingPathComponent("\(udid).plist")

        for url in [primary, fallback] {
            guard let data = try? Data(contentsOf: url),
                  let record = try? PropertyListDecoder().decode(WatchPairRecord.self, from: data) else {
                continue
            }
            return record
        }
        return nil
    }

    internal static func writePrivateFileAtomically(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var tempURL: URL?
        var fileDescriptor: FileDescriptor?
        for _ in 0..<16 {
            let candidate = dir.appendingPathComponent(
                ".\(url.lastPathComponent).tmp-\(UUID().uuidString)"
            )
            do {
                fileDescriptor = try FileDescriptor.open(
                    FilePath(candidate.path),
                    .writeOnly,
                    options: [.create, .exclusiveCreate, .noFollow],
                    permissions: [.ownerReadWrite]
                )
                tempURL = candidate
                break
            } catch let error as Errno where error == .fileExists {
                continue
            }
        }
        guard let tempURL, let fd = fileDescriptor else {
            throw Errno.fileExists
        }

        var closed = false
        var renamed = false
        defer {
            if !closed {
                try? fd.close()
            }
            if !renamed {
                _ = unlink(tempURL.path)
            }
        }

        var chmodResult: Int32
        repeat {
            chmodResult = fchmod(fd.rawValue, mode_t(0o600))
        } while chmodResult < 0 && errno == EINTR
        guard chmodResult == 0 else {
            throw Errno(rawValue: errno)
        }

        _ = try fd.writeAll(data)

        var syncResult: Int32
        repeat {
            syncResult = fsync(fd.rawValue)
        } while syncResult < 0 && errno == EINTR
        guard syncResult == 0 else {
            throw Errno(rawValue: errno)
        }

        closed = true
        try fd.close()

        guard rename(tempURL.path, url.path) == 0 else {
            throw Errno(rawValue: errno)
        }
        renamed = true
    }

    private static func savePairRecord(
        _ record: WatchPairRecord,
        forWatchUDID udid: String,
        status: @Sendable (String) -> Void
    ) {
        let url = pairRecordURL(forWatchUDID: udid)
        do {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .xml
            let data = try encoder.encode(record)
            try Self.writePrivateFileAtomically(data, to: url)
        } catch {
            status("Warning: could not cache Watch pairing record at \(url.path): \(error.localizedDescription)")
        }
    }
}
