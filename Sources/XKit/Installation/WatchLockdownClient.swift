import CXKit
import Dependencies
import Foundation
import SwiftyMobileDevice
import XUtils

/// A raw or TLS-upgraded connection over a forwarded Apple Watch port.
public final class WatchChannel: @unchecked Sendable {
    public enum Error: LocalizedError, Sendable {
        case invalidFrameLength(UInt32)
        case unexpectedEOF
        case invalidPlistResponse
        case tlsHandshakeFailed(String)
        case tlsIOFailed

        public var errorDescription: String? {
            switch self {
            case .invalidFrameLength(let length):
                return "Invalid plist frame length from Apple Watch: \(length)"
            case .unexpectedEOF:
                return "Connection to Apple Watch closed unexpectedly."
            case .invalidPlistResponse:
                return "Received a non-dictionary plist response from Apple Watch."
            case .tlsHandshakeFailed(let message):
                return "TLS handshake with Apple Watch failed: \(message)"
            case .tlsIOFailed:
                return "TLS read/write with Apple Watch failed."
            }
        }
    }

    private static let maxPlistFrameBytes: UInt32 = 32 * 1024 * 1024

    private let connection: Device.Connection
    private var tls: xtl_tls_t?

    public init(connection: Device.Connection) {
        self.connection = connection
    }

    deinit {
        if let tls {
            xtl_tls_free(tls)
        }
    }

    public func enableTLS(
        hostCertificatePEM: Data,
        rootCertificatePEM: Data?,
        hostPrivateKeyPEM: Data
    ) throws {
        guard tls == nil else { return }
        let fileHandle = try connection.fileHandle()
        let fd = fileHandle.fileDescriptor
        var errBuf = [CChar](repeating: 0, count: 256)

        let handle: xtl_tls_t? = hostCertificatePEM.withUnsafeBytes { hostCertBuf in
            hostPrivateKeyPEM.withUnsafeBytes { hostKeyBuf in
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
                    &errBuf,
                    errBuf.count
                )
            }
        }

        guard let handle else {
            let message = errBuf.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "unknown OpenSSL error" }
                return String(cString: base)
            }
            throw Error.tlsHandshakeFailed(message)
        }
        self.tls = handle
    }

    public func sendRaw(_ data: Data) throws {
        guard !data.isEmpty else { return }
        if let tls {
            let status = data.withUnsafeBytes { buf in
                xtl_tls_write_all(tls, buf.baseAddress!, buf.count)
            }
            guard status == 0 else { throw Error.tlsIOFailed }
            return
        }

        var offset = 0
        while offset < data.count {
            let slice = data.subdata(in: offset..<data.count)
            let sent = try connection.send(slice)
            guard sent > 0 else { throw Error.unexpectedEOF }
            offset += sent
        }
    }

    public func receiveExact(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        if let tls {
            var buffer = Data(count: count)
            let status = buffer.withUnsafeMutableBytes { buf in
                xtl_tls_read_exact(tls, buf.baseAddress!, count)
            }
            guard status == 0 else { throw Error.tlsIOFailed }
            return buffer
        }

        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            let chunk = try connection.receive(maxLength: count - result.count)
            guard !chunk.isEmpty else { throw Error.unexpectedEOF }
            result.append(chunk)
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

    public enum Error: LocalizedError, Sendable {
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
    }

    private let phoneDevice: Device
    private let companion: CompanionProxyClient
    public let watchUDID: String
    private var channel: WatchChannel
    private var pairRecord: WatchPairRecord?
    private var sessionID: String?
    private var portForwards: [CompanionProxyClient.PortForward] = []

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
        self.portForwards = [lockdownForward]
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
                try? companion.stopForwardingServicePort(Self.lockdownPort)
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
            try await client.establishSession(pairTimeout: pairTimeout, status: status)
            return client
        } catch {
            await WatchAppInstaller.runBlockingIOIgnoringError { client.close() }
            throw error
        }
    }

    public func close() {
        if let sessionID {
            _ = try? request("StopSession", fields: ["SessionID": sessionID])
            self.sessionID = nil
        }
        for forward in portForwards.reversed() {
            try? companion.stopForwardingServicePort(forward.remotePort)
        }
        portForwards.removeAll()
    }

    public func startService(_ serviceName: String) throws -> WatchChannel {
        let response = try request("StartService", fields: ["Service": serviceName])
        guard let portNumber = response["Port"] as? Int,
              let remotePort = UInt16(exactly: portNumber) else {
            throw Error.invalidServiceResponse(serviceName)
        }
        let enableSSL = (response["EnableServiceSSL"] as? Bool) ?? false

        let forward = try companion.startForwardingServicePort(remotePort)
        portForwards.append(forward)

        let conn = try phoneDevice.connect(to: forward.localPort)
        let serviceChannel = WatchChannel(connection: conn)
        if enableSSL, let pairRecord {
            try serviceChannel.enableTLS(
                hostCertificatePEM: pairRecord.hostCertificate,
                rootCertificatePEM: pairRecord.rootCertificate,
                hostPrivateKeyPEM: pairRecord.hostPrivateKey
            )
        }
        return serviceChannel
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
        let freshRecord = try await pair(timeout: pairTimeout, status: status)
        Self.savePairRecord(freshRecord, forWatchUDID: watchUDID)
        let connected = try await WatchAppInstaller.runBlockingIO {
            try self.startSession(with: freshRecord, allowRetryOnTLSError: false)
        }
        guard connected else {
            throw Error.lockdownError("StartSession failed after pairing")
        }
        self.pairRecord = freshRecord
        await WatchAppInstaller.runBlockingIOIgnoringError { self.loadDeviceSummary() }
    }

    private func reconnectLockdown() throws {
        for forward in portForwards where forward.remotePort == Self.lockdownPort {
            try? companion.stopForwardingServicePort(forward.remotePort)
        }
        portForwards.removeAll { $0.remotePort == Self.lockdownPort }

        let forward = try companion.startForwardingServicePort(Self.lockdownPort)
        let connection: Device.Connection
        do {
            connection = try phoneDevice.connect(to: forward.localPort)
        } catch {
            try? companion.stopForwardingServicePort(Self.lockdownPort)
            throw error
        }
        portForwards.append(forward)
        self.channel = WatchChannel(connection: connection)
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

        self.sessionID = response["SessionID"] as? String
        if (response["EnableSessionSSL"] as? Bool) == true {
            do {
                try channel.enableTLS(
                    hostCertificatePEM: record.hostCertificate,
                    rootCertificatePEM: record.rootCertificate,
                    hostPrivateKeyPEM: record.hostPrivateKey
                )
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

        let deadline = Date().addingTimeInterval(timeout)
        var notifiedUser = false
        while true {
            try Task.checkCancellation()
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
                if Date() >= deadline {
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

    private struct GeneratedCerts {
        let rootCert: Data
        let rootKey: Data
        let hostCert: Data
        let hostKey: Data
        let deviceCert: Data
    }

    private static func generatePairCertificates(devicePublicKeyPEM: Data) throws -> GeneratedCerts {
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

    private static func savePairRecord(_ record: WatchPairRecord, forWatchUDID udid: String) {
        let url = pairRecordURL(forWatchUDID: udid)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        guard let data = try? encoder.encode(record) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
