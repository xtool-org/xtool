import CXKit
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

/// A raw or TLS-upgraded connection over a forwarded Apple Watch port.
public final class WatchChannel: @unchecked Sendable {
    public enum Error: LocalizedError, CustomStringConvertible, Sendable {
        case invalidFrameLength(UInt32)
        case unexpectedEOF
        case timedOut
        case invalidPlistResponse
        case tlsHandshakeFailed(String)
        case tlsIOFailed

        public var errorDescription: String? {
            switch self {
            case .invalidFrameLength(let length):
                return "Invalid plist frame length from Apple Watch: \(length)"
            case .unexpectedEOF:
                return "Connection to Apple Watch closed unexpectedly."
            case .timedOut:
                return "Timed out waiting for a response from Apple Watch. "
                    + "Make sure your Apple Watch is unlocked and near your iPhone."
            case .invalidPlistResponse:
                return "Received a non-dictionary plist response from Apple Watch."
            case .tlsHandshakeFailed(let message):
                return "TLS handshake with Apple Watch failed: \(message)"
            case .tlsIOFailed:
                return "TLS read/write with Apple Watch failed."
            }
        }

        public var description: String {
            errorDescription ?? "WatchChannel error"
        }
    }

    private static let maxPlistFrameBytes: UInt32 = 32 * 1024 * 1024

    private let connection: Device.Connection
    private let tlsLock = NSLock()
    private let cancelToken: xtl_tls_cancel_token_t?
    private var tls: xtl_tls_t?
    private var isCancelled = false

    public init(connection: Device.Connection) {
        self.connection = connection
        self.cancelToken = xtl_tls_cancel_token_create()
    }

    deinit {
        if let tls {
            xtl_tls_free(tls)
        }
        if let cancelToken {
            xtl_tls_cancel_token_free(cancelToken)
        }
    }

    /// Signals any active blocking handshake or I/O on this channel to abort promptly.
    public func cancel() {
        tlsLock.lock()
        isCancelled = true
        let handle = tls
        let token = cancelToken
        tlsLock.unlock()
        if let token {
            xtl_tls_cancel_token_signal(token)
        }
        if let handle {
            xtl_tls_cancel(handle)
        }
    }

    public func enableTLS(
        hostCertificatePEM: Data,
        rootCertificatePEM: Data?,
        hostPrivateKeyPEM: Data,
        deviceCertificatePEM: Data
    ) throws {
        let state = currentTLSState()
        if state.cancelled {
            throw CancellationError()
        }
        guard state.handle == nil else { return }

        let fileHandle = try connection.fileHandle()
        let fd = fileHandle.fileDescriptor
        let handle = try Self.createTLSHandle(
            fd: fd,
            hostCertificatePEM: hostCertificatePEM,
            rootCertificatePEM: rootCertificatePEM,
            hostPrivateKeyPEM: hostPrivateKeyPEM,
            deviceCertificatePEM: deviceCertificatePEM,
            cancelToken: cancelToken,
            isCancelled: { self.currentTLSState().cancelled }
        )

        tlsLock.lock()
        self.tls = handle
        let cancelledNow = isCancelled
        tlsLock.unlock()
        if cancelledNow {
            xtl_tls_cancel(handle)
            throw CancellationError()
        }
    }

    internal static func createTLSHandle(
        fd: Int32,
        hostCertificatePEM: Data,
        rootCertificatePEM: Data?,
        hostPrivateKeyPEM: Data,
        deviceCertificatePEM: Data,
        cancelToken: xtl_tls_cancel_token_t? = nil,
        isCancelled: () -> Bool = { false }
    ) throws -> xtl_tls_t {
        var errBuf = [CChar](repeating: 0, count: 256)

        let handle: xtl_tls_t? = hostCertificatePEM.withUnsafeBytes { hostCertBuf in
            hostPrivateKeyPEM.withUnsafeBytes { hostKeyBuf in
                deviceCertificatePEM.withUnsafeBytes { deviceCertBuf in
                    if let rootCertificatePEM, !rootCertificatePEM.isEmpty {
                        return rootCertificatePEM.withUnsafeBytes { rootCertBuf in
                            xtl_tls_create(
                                fd,
                                hostCertBuf.baseAddress!,
                                hostCertBuf.count,
                                rootCertBuf.baseAddress,
                                rootCertBuf.count,
                                hostKeyBuf.baseAddress!,
                                hostKeyBuf.count,
                                deviceCertBuf.baseAddress!,
                                deviceCertBuf.count,
                                cancelToken,
                                &errBuf,
                                errBuf.count
                            )
                        }
                    }
                    return xtl_tls_create(
                        fd,
                        hostCertBuf.baseAddress!,
                        hostCertBuf.count,
                        nil,
                        0,
                        hostKeyBuf.baseAddress!,
                        hostKeyBuf.count,
                        deviceCertBuf.baseAddress!,
                        deviceCertBuf.count,
                        cancelToken,
                        &errBuf,
                        errBuf.count
                    )
                }
            }
        }

        guard let handle else {
            if isCancelled() {
                throw CancellationError()
            }
            let message = errBuf.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "unknown OpenSSL error" }
                return String(cString: base)
            }
            throw Error.tlsHandshakeFailed(message)
        }
        return handle
    }

    private static let rawReceiveTimeout: Duration = .seconds(30)
    private static let rawReceiveSliceSeconds: TimeInterval = 0.25

    private func currentTLSState() -> (handle: xtl_tls_t?, cancelled: Bool) {
        tlsLock.lock()
        defer { tlsLock.unlock() }
        return (tls, isCancelled)
    }

    public func sendRaw(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let state = currentTLSState()
        if state.cancelled {
            throw CancellationError()
        }
        if let tls = state.handle {
            let status = data.withUnsafeBytes { buf in
                xtl_tls_write_all(tls, buf.baseAddress!, buf.count)
            }
            if status != 0 {
                if currentTLSState().cancelled {
                    throw CancellationError()
                }
                throw Error.tlsIOFailed
            }
            return
        }

        var offset = 0
        while offset < data.count {
            if currentTLSState().cancelled {
                throw CancellationError()
            }
            let slice = data.subdata(in: offset..<data.count)
            let sent = try connection.send(slice)
            guard sent > 0 else { throw Error.unexpectedEOF }
            offset += sent
        }
    }

    public func receiveExact(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        let state = currentTLSState()
        if state.cancelled {
            throw CancellationError()
        }
        if let tls = state.handle {
            var buffer = Data(count: count)
            let status = buffer.withUnsafeMutableBytes { buf in
                xtl_tls_read_exact(tls, buf.baseAddress!, count)
            }
            if status != 0 {
                if currentTLSState().cancelled {
                    throw CancellationError()
                }
                throw Error.tlsIOFailed
            }
            return buffer
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: Self.rawReceiveTimeout)
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            if currentTLSState().cancelled {
                throw CancellationError()
            }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else {
                throw Error.timedOut
            }
            let remainingSeconds = Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
            let sliceSeconds = min(Self.rawReceiveSliceSeconds, max(0.001, remainingSeconds))
            do {
                let chunk = try connection.receive(
                    maxLength: count - result.count,
                    timeout: sliceSeconds
                )
                guard !chunk.isEmpty else { throw Error.unexpectedEOF }
                result.append(chunk)
            } catch Device.Error.timeout {
                if clock.now >= deadline {
                    throw Error.timedOut
                }
            }
        }
        if clock.now > deadline {
            throw Error.timedOut
        }
        return result
    }

    public func sendPlist(_ dictionary: [String: Any]) throws {
        let payload = try PropertyListSerialization.data(
            fromPropertyList: dictionary,
            format: .xml,
            options: 0
        )
        var lengthBE = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &lengthBE, count: MemoryLayout<UInt32>.size)
        frame.append(payload)
        try sendRaw(frame)
    }

    public func receivePlist() throws -> [String: Any] {
        let header = try receiveExact(4)
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard length > 0, length <= Self.maxPlistFrameBytes else {
            throw Error.invalidFrameLength(length)
        }
        let payload = try receiveExact(Int(length))
        guard let dict = try PropertyListSerialization.propertyList(
            from: payload,
            options: [],
            format: nil
        ) as? [String: Any] else {
            throw Error.invalidPlistResponse
        }
        return dict
    }
}

/// Pair record persisted for direct Apple Watch lockdown connections.
public struct WatchPairRecord: Codable, Sendable {
    public let deviceCertificate: Data
    public let hostCertificate: Data
    public let hostPrivateKey: Data
    public let rootCertificate: Data
    public let rootPrivateKey: Data
    public let hostID: String
    public let systemBUID: String
    public let wifiMACAddress: String?
    public let escrowBag: Data?

    enum CodingKeys: String, CodingKey {
        case deviceCertificate = "DeviceCertificate"
        case hostCertificate = "HostCertificate"
        case hostPrivateKey = "HostPrivateKey"
        case rootCertificate = "RootCertificate"
        case rootPrivateKey = "RootPrivateKey"
        case hostID = "HostID"
        case systemBUID = "SystemBUID"
        case wifiMACAddress = "WiFiMACAddress"
        case escrowBag = "EscrowBag"
    }

    func toLockdownPairDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "DeviceCertificate": deviceCertificate,
            "HostCertificate": hostCertificate,
            "HostID": hostID,
            "RootCertificate": rootCertificate,
            "RootPrivateKey": rootPrivateKey,
            "SystemBUID": systemBUID,
        ]
        if let wifiMACAddress {
            dict["WiFiMACAddress"] = wifiMACAddress
        }
        return dict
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
            }
        }

        public var description: String {
            errorDescription ?? "WatchLockdownClient error"
        }
    }

    private struct ActiveService {
        let channel: WatchChannel
        let forward: CompanionProxyClient.PortForward
    }

    private static let forwardCleanupTimeout: TimeInterval = 2.0
    private static let cleanupQueue = DispatchQueue(
        label: "sh.xtool.watch-cleanup",
        qos: .utility,
        attributes: .concurrent
    )

    private let phoneDevice: Device
    private let companion: CompanionProxyClient
    public let watchUDID: String
    private let channelLock = NSLock()
    private var channel: WatchChannel
    private var activeServices: [ActiveService] = []
    private var isCancelled = false
    private var pairRecord: WatchPairRecord?
    private var sessionID: String?
    private var lockdownForward: CompanionProxyClient.PortForward?

    private var isClientCancelled: Bool {
        channelLock.lock()
        defer { channelLock.unlock() }
        return isCancelled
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
        _ operation: @escaping @Sendable () -> Void
    ) -> Bool {
        let deadline = DispatchTime.now() + max(0, timeout)
        return runBoundedCleanup(until: deadline, operation)
    }

    @discardableResult
    internal static func runBoundedCleanup(
        until deadline: DispatchTime,
        _ operation: @escaping @Sendable () -> Void
    ) -> Bool {
        let semaphore = DispatchSemaphore(value: 0)
        cleanupQueue.async {
            operation()
            semaphore.signal()
        }
        return semaphore.wait(timeout: deadline) == .success
    }

    @discardableResult
    private func stopForwardingBounded(
        _ remotePort: UInt16,
        until deadline: DispatchTime? = nil
    ) -> Bool {
        let companion = self.companion
        let targetDeadline = deadline ?? (DispatchTime.now() + Self.forwardCleanupTimeout)
        return Self.runBoundedCleanup(until: targetDeadline) {
            try? companion.stopForwardingServicePort(remotePort)
        }
    }

    public private(set) var displayName: String?
    public private(set) var productType: String?

    private init(
        phoneDevice: Device,
        companion: CompanionProxyClient,
        watchUDID: String,
        channel: WatchChannel,
        lockdownForward: CompanionProxyClient.PortForward
    ) {
        self.phoneDevice = phoneDevice
        self.companion = companion
        self.watchUDID = watchUDID
        self.channel = channel
        self.lockdownForward = lockdownForward
    }

    public static func connect(
        phoneDevice: Device,
        companion: CompanionProxyClient,
        watchUDID: String,
        pairTimeout: TimeInterval = 120,
        status: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> WatchLockdownClient {
        let client = try await WatchAppInstaller.runBlockingIO {
            let forward = try companion.startForwardingServicePort(Self.lockdownPort)
            let connection: Device.Connection
            do {
                connection = try phoneDevice.connect(to: forward.localPort)
            } catch {
                Self.runBoundedCleanup(timeout: Self.forwardCleanupTimeout) {
                    try? companion.stopForwardingServicePort(Self.lockdownPort)
                }
                throw error
            }
            return WatchLockdownClient(
                phoneDevice: phoneDevice,
                companion: companion,
                watchUDID: watchUDID,
                channel: WatchChannel(connection: connection),
                lockdownForward: forward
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
            await WatchAppInstaller.runBlockingIOIgnoringError { client.close() }
            throw error
        }
    }

    public func close() {
        let remainingForwards: [CompanionProxyClient.PortForward]
        do {
            channelLock.lock()
            let services = activeServices
            activeServices.removeAll()
            channelLock.unlock()
            remainingForwards = services.map(\.forward)
        }
        if let sessionID {
            _ = try? request("StopSession", fields: ["SessionID": sessionID])
            self.sessionID = nil
        }
        let lockdownForward = self.lockdownForward
        self.lockdownForward = nil

        let forwardsToStop = remainingForwards.reversed() + (lockdownForward.map { [$0] } ?? [])
        let cleanupDeadline = DispatchTime.now() + Self.forwardCleanupTimeout
        for forward in forwardsToStop {
            guard DispatchTime.now() < cleanupDeadline else { break }
            if !stopForwardingBounded(forward.remotePort, until: cleanupDeadline) {
                break
            }
        }
    }

    public func startService(_ serviceName: String) throws -> WatchChannel {
        if isClientCancelled {
            throw CancellationError()
        }
        let response = try request("StartService", fields: ["Service": serviceName])
        if isClientCancelled {
            throw CancellationError()
        }
        guard let portNumber = response["Port"] as? Int,
              let remotePort = UInt16(exactly: portNumber) else {
            throw Error.invalidServiceResponse(serviceName)
        }
        let enableSSL = (response["EnableServiceSSL"] as? Bool) ?? false

        let forward = try companion.startForwardingServicePort(remotePort)
        var registeredChannel: WatchChannel?
        do {
            if isClientCancelled {
                throw CancellationError()
            }
            let conn = try phoneDevice.connect(to: forward.localPort)
            let serviceChannel = WatchChannel(connection: conn)
            channelLock.lock()
            let cancelledNow = isCancelled
            if !cancelledNow {
                activeServices.append(ActiveService(channel: serviceChannel, forward: forward))
            }
            channelLock.unlock()
            if cancelledNow {
                serviceChannel.cancel()
                throw CancellationError()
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
            if isClientCancelled {
                serviceChannel.cancel()
                throw CancellationError()
            }
            return serviceChannel
        } catch {
            if let registeredChannel {
                _ = detachService(registeredChannel)
            }
            registeredChannel = nil
            stopForwardingBounded(remotePort)
            throw error
        }
    }

    private func detachService(_ serviceChannel: WatchChannel) -> CompanionProxyClient.PortForward? {
        channelLock.lock()
        defer { channelLock.unlock() }
        guard let index = activeServices.firstIndex(where: { $0.channel === serviceChannel }) else {
            return nil
        }
        return activeServices.remove(at: index).forward
    }

    /// Detaches `serviceChannel` from this client and stops its companion-proxy port forward.
    public func releaseService(_ serviceChannel: WatchChannel) {
        if let forward = detachService(serviceChannel) {
            stopForwardingBounded(forward.remotePort)
        }
    }

    /// Opens a Watch service for the scope of `body`, releasing both the service channel and
    /// its port forward before returning or propagating any error from `body`.
    public func withService<T>(
        _ serviceName: String,
        _ body: (WatchChannel) throws -> T
    ) throws -> T {
        var forwardToStop: CompanionProxyClient.PortForward?
        defer {
            if let forwardToStop {
                stopForwardingBounded(forwardToStop.remotePort)
            }
        }
        return try {
            let serviceChannel = try startService(serviceName)
            defer {
                forwardToStop = detachService(serviceChannel)
            }
            return try body(serviceChannel)
        }()
    }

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
        if isClientCancelled {
            throw CancellationError()
        }
        if let existing = lockdownForward {
            lockdownForward = nil
            stopForwardingBounded(existing.remotePort)
        }

        let forward = try companion.startForwardingServicePort(Self.lockdownPort)
        let connection: Device.Connection
        do {
            connection = try phoneDevice.connect(to: forward.localPort)
        } catch {
            stopForwardingBounded(Self.lockdownPort)
            throw error
        }
        let newChannel = WatchChannel(connection: connection)
        channelLock.lock()
        let cancelledNow = isCancelled
        self.channel = newChannel
        channelLock.unlock()
        if cancelledNow {
            newChannel.cancel()
            stopForwardingBounded(Self.lockdownPort)
            throw CancellationError()
        }
        lockdownForward = forward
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

        guard let sessionID = response["SessionID"] as? String, !sessionID.isEmpty else {
            return false
        }
        self.sessionID = sessionID
        if (response["EnableSessionSSL"] as? Bool) == true {
            do {
                try channel.enableTLS(
                    hostCertificatePEM: record.hostCertificate,
                    rootCertificatePEM: record.rootCertificate,
                    hostPrivateKeyPEM: record.hostPrivateKey,
                    deviceCertificatePEM: record.deviceCertificate
                )
            } catch is CancellationError {
                self.sessionID = nil
                throw CancellationError()
            } catch {
                self.sessionID = nil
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

    private func request(_ name: String, fields: [String: Any] = [:]) throws -> [String: Any] {
        var payload = fields
        payload["Label"] = "xtool"
        payload["Request"] = name
        try channel.sendPlist(payload)
        let response = try channel.receivePlist()
        if let error = response["Error"] as? String {
            throw Error.lockdownError(error)
        }
        return response
    }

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
