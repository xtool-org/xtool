import Foundation
import SwiftyMobileDevice

public struct PairedWatchInfo: Equatable, Sendable {
    public let udid: String
    public let name: String?
    public let productType: String?
    public let productVersion: String?
    public let buildVersion: String?

    public init(
        udid: String,
        name: String? = nil,
        productType: String? = nil,
        productVersion: String? = nil,
        buildVersion: String? = nil
    ) {
        self.udid = udid
        self.name = name
        self.productType = productType
        self.productVersion = productVersion
        self.buildVersion = buildVersion
    }

    public var displayOSVersion: String {
        switch (productVersion, buildVersion) {
        case let (version?, build?):
            return "\(version) (\(build))"
        case let (version?, nil):
            return version
        case let (nil, build?):
            return "build \(build)"
        case (nil, nil):
            return "unknown"
        }
    }

    public var recommendedArch: String? {
        Self.recommendedArch(forProductType: productType)
    }

    public static func recommendedArch(forProductType productType: String?) -> String? {
        guard let productType, productType.hasPrefix("Watch") else {
            return nil
        }
        let versionPart = productType.dropFirst("Watch".count)
        let majorString = versionPart.prefix { $0.isNumber }
        guard let major = Int(majorString) else {
            return nil
        }
        return major >= 7 ? "arm64" : "arm64_32"
    }
}

public final class CompanionProxyClient: Sendable {
    public static let serviceIdentifier = "com.apple.companion_proxy"

    public enum Error: LocalizedError, CustomStringConvertible, Sendable {
        case serviceError(String)
        case missingForwardedPort

        public var errorDescription: String? {
            switch self {
            case .serviceError(let message):
                return "companion_proxy error: \(message)"
            case .missingForwardedPort:
                return "companion_proxy did not return a forwarded port."
            }
        }

        public var description: String {
            errorDescription ?? "CompanionProxyClient error"
        }
    }

    private let device: Device
    private let lockdownClient: LockdownClient
    private let lockdownLock = NSLock()
    internal let forwardCleanup: PortForwardCleanupCoordinator
    internal let cleanupScope: String

    public init(device: Device, lockdownClient: LockdownClient) {
        self.device = device
        self.lockdownClient = lockdownClient
        self.forwardCleanup = .shared
        self.cleanupScope = (try? device.udid()) ?? ObjectIdentifier(device).debugDescription
    }

    private func openService() throws -> PropertyListClient {
        try lockdownLock.withLock {
            try PropertyListClient(
                device: device,
                lockdownClient: lockdownClient,
                serviceIdentifier: Self.serviceIdentifier
            )
        }
    }

    public func listPairedWatchUDIDs() throws -> [String] {
        struct Request: Encodable {
            let Command = "GetDeviceRegistry"
        }
        struct Response: Decodable {
            let PairedDevicesArray: [String]?
            let Error: String?
        }

        let service = try openService()
        try service.send(Request(), format: .binary)
        let response: Response = try service.receive()
        if let error = response.Error {
            if error == "NoPairedWatches" {
                return []
            }
            throw Error.serviceError(error)
        }
        return response.PairedDevicesArray ?? []
    }

    public func stringValue(forKey key: String, watchUDID: String) throws -> String? {
        struct Request: Encodable {
            let Command = "GetValueFromRegistry"
            let GetValueGizmoUDIDKey: String
            let GetValueKeyKey: String
        }
        struct Response: Decodable {
            let RetrievedValueDictionary: [String: String]?
        }

        let service = try openService()
        try service.send(
            Request(GetValueGizmoUDIDKey: watchUDID, GetValueKeyKey: key),
            format: .binary
        )
        let response: Response = try service.receive()
        return response.RetrievedValueDictionary?[key]
    }

    public func discoverPairedWatches() throws -> [PairedWatchInfo] {
        let udids = try listPairedWatchUDIDs()
        return udids.map { udid in
            PairedWatchInfo(
                udid: udid,
                name: try? stringValue(forKey: "DeviceName", watchUDID: udid),
                productType: try? stringValue(forKey: "ProductType", watchUDID: udid),
                productVersion: try? stringValue(forKey: "ProductVersion", watchUDID: udid),
                buildVersion: try? stringValue(forKey: "BuildVersion", watchUDID: udid)
            )
        }
    }

    /// Holds an active `companion_proxy` port forward open until `close()` or deallocation.
    public final class PortForward: @unchecked Sendable {
        public let remotePort: UInt16
        public let localPort: UInt16
        private let service: PropertyListClient

        fileprivate init(remotePort: UInt16, localPort: UInt16, service: PropertyListClient) {
            self.remotePort = remotePort
            self.localPort = localPort
            self.service = service
        }
    }

    public func startForwardingServicePort(
        _ remotePort: UInt16,
        serviceName: String? = nil
    ) throws -> PortForward {
        struct Request: Encodable {
            let Command = "StartForwardingServicePort"
            let GizmoRemotePortNumber: UInt16
            let IsServiceLowPriority = false
            let PreferWifi = false
            let ForwardedServiceName: String?
        }
        struct Response: Decodable {
            let CompanionProxyServicePort: UInt16?
            let Error: String?
        }

        let service = try openService()
        try service.send(
            Request(GizmoRemotePortNumber: remotePort, ForwardedServiceName: serviceName),
            format: .binary
        )
        let response: Response = try service.receive()
        if let error = response.Error {
            throw Error.serviceError(error)
        }
        guard let forwardedPort = response.CompanionProxyServicePort else {
            throw Error.missingForwardedPort
        }
        return PortForward(remotePort: remotePort, localPort: forwardedPort, service: service)
    }

    public func stopForwardingServicePort(_ remotePort: UInt16) throws {
        struct Request: Encodable {
            let Command = "StopForwardingServicePort"
            let GizmoRemotePortNumber: UInt16
        }
        struct Response: Decodable {
            let Error: String?
        }

        let service = try openService()
        try service.send(Request(GizmoRemotePortNumber: remotePort), format: .binary)
        let response: Response = try service.receive()
        if let error = response.Error {
            throw Error.serviceError(error)
        }
    }
}
