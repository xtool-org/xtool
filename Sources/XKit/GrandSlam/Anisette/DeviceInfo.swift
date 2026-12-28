import Foundation

public struct DeviceInfo: Codable, Sendable {
    public static let xcodeVersionKey = "X-Xcode-Version"
    public static let xcodeVersion = "26.5 (17F42)"

    public static let appNameKey = "X-Apple-Client-App-Name"
    public static let appName = "Xcode"

    public static let serialNumberKey = "X-Apple-I-SRL-NO"
    public static let serialNumber = "C02000000000"

    public static let deviceIDKey = "X-Mme-Device-Id"
    public let deviceID: String

    public static let clientInfoKey = "X-MMe-Client-Info"
    public let clientInfo: String

    public let akdUserAgent: String

    public init(deviceID: String, clientInfo: String, akdUserAgent: String) {
        self.deviceID = deviceID
        self.clientInfo = clientInfo
        self.akdUserAgent = akdUserAgent
    }

    public var dictionary: [String: String] {
        [
            Self.clientInfoKey: clientInfo,
            Self.deviceIDKey: deviceID,
            Self.appNameKey: Self.appName,
            Self.serialNumberKey: Self.serialNumber,
        ]
    }
}
