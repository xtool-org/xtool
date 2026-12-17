import CXKit
import Foundation
import SwiftyMobileDevice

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
    private static let rawReceiveTimeout: Duration = .seconds(30)
    private static let rawReceiveSliceSeconds: TimeInterval = 0.25

    private let connection: Device.Connection
    private let tlsLock = NSLock()
    private let rawWriteLock = NSLock()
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

        let fileHandle = try connection.fileHandle()
        try rawWriteLock.withLock {
            try Self.writeRaw(
                data,
                toFD: fileHandle.fileDescriptor,
                cancelToken: cancelToken,
                isCancelled: { self.currentTLSState().cancelled }
            )
        }
    }

    internal final class RawCancelToken: @unchecked Sendable {
        let raw: xtl_tls_cancel_token_t?

        init() {
            self.raw = xtl_tls_cancel_token_create()
        }

        deinit {
            if let raw {
                xtl_tls_cancel_token_free(raw)
            }
        }

        func cancel() {
            if let raw {
                xtl_tls_cancel_token_signal(raw)
            }
        }

        var isCancelled: Bool {
            guard let raw else { return false }
            return xtl_tls_cancel_token_is_cancelled(raw) != 0
        }
    }

    internal static func writeRaw(
        _ data: Data,
        toFD fd: Int32,
        timeoutMilliseconds: Int32 = 60_000,
        cancelToken: RawCancelToken,
        onBackpressure: (() -> Void)? = nil
    ) throws {
        try writeRaw(
            data,
            toFD: fd,
            timeoutMilliseconds: timeoutMilliseconds,
            cancelToken: cancelToken.raw,
            isCancelled: { cancelToken.isCancelled },
            onBackpressure: onBackpressure
        )
    }

    internal static func writeRaw(
        _ data: Data,
        toFD fd: Int32,
        timeoutMilliseconds: Int32 = 60_000,
        cancelToken: xtl_tls_cancel_token_t?,
        isCancelled: () -> Bool = { false },
        onBackpressure: (() -> Void)? = nil
    ) throws {
        guard !data.isEmpty else { return }
        if isCancelled() {
            throw CancellationError()
        }
        let status: Int32 = data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return 0 }
            guard let onBackpressure else {
                return xtl_fd_write_all(
                    fd,
                    base,
                    buf.count,
                    timeoutMilliseconds,
                    cancelToken,
                    nil,
                    nil
                )
            }
            return withoutActuallyEscaping(onBackpressure) { escaping in
                var callback = escaping
                return withUnsafeMutablePointer(to: &callback) { ptr in
                    xtl_fd_write_all(
                        fd,
                        base,
                        buf.count,
                        timeoutMilliseconds,
                        cancelToken,
                        { ctx in
                            guard let ctx else { return }
                            ctx.assumingMemoryBound(to: (() -> Void).self).pointee()
                        },
                        ptr
                    )
                }
            }
        }
        switch status {
        case 0:
            return
        case -2:
            throw CancellationError()
        case -3:
            throw Error.timedOut
        default:
            if isCancelled() {
                throw CancellationError()
            }
            throw Error.unexpectedEOF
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
