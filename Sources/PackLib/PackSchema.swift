import Foundation
import Yams
import XUtils

public struct PackSchemaBase: Codable, Sendable {
    public enum Version: Int, Codable, Sendable {
        case v1 = 1
    }

    public var version: Version

    public var orgID: String?
    public var bundleID: String?

    public var product: String?

    public var infoPath: String?
    public var entitlementsPath: String?

    public var iconPath: String?
    public var resources: [String]?

    public var extensions: [Extension]?
    public var watchApp: WatchApp?

    /// Skip auto-creating the LSP support file if it's missing.
    public var skipLSP: Bool?

    public struct Extension: Codable, Sendable {
        public var product: String
        public var bundleID: String?
        public var infoPath: String
        public var resources: [String]?
        public var entitlementsPath: String?
    }

    public struct WatchApp: Codable, Sendable {
        public var product: String
        public var bundleID: String?
        public var infoPath: String?
        public var resources: [String]?
        public var entitlementsPath: String?
        public var iconPath: String?
        public var architectures: [String]?
    }
}

@dynamicMemberLookup
public struct PackSchema: Sendable {
    public typealias Extension = PackSchemaBase.Extension
    public typealias WatchApp = PackSchemaBase.WatchApp

    public enum IDSpecifier: Sendable {
        case orgID(String)
        case bundleID(String)

        func formBundleID(product: String) -> String {
            switch self {
            case .orgID(let orgID): "\(orgID).\(product)"
            case .bundleID(let bundleID): bundleID
            }
        }
    }

    public let base: PackSchemaBase
    public let idSpecifier: IDSpecifier

    public init(validating base: PackSchemaBase) throws {
        self.base = base

        if base.version != .v1 {
            throw StringError("xtool.yml: Unsupported schema version: \(base.version.rawValue)")
        }

        switch (base.bundleID, base.orgID) {
        case (let bundleID?, _):
            idSpecifier = .bundleID(bundleID)
        case (nil, let orgID?):
            idSpecifier = .orgID(orgID)
        case (nil, nil):
            throw StringError("xtool.yml: Must specify either orgID or bundleID")
        }

        if let iconPath = base.iconPath {
            let ext = URL(fileURLWithPath: iconPath).pathExtension
            guard ext == "png" else {
                throw StringError("xtool.yml: iconPath should have a 'png' path extension. Got '\(ext)'.")
            }
        }

        if let watchApp = base.watchApp {
            if let iconPath = watchApp.iconPath {
                let ext = URL(fileURLWithPath: iconPath).pathExtension
                guard ext == "png" else {
                    throw StringError("xtool.yml: watchApp.iconPath should have a 'png' path extension. Got '\(ext)'.")
                }
            }
            if let architectures = watchApp.architectures {
                guard !architectures.isEmpty else {
                    throw StringError("xtool.yml: watchApp.architectures must not be empty.")
                }
                let allowedArchitectures: Set<String> = ["arm64", "arm64_32", "x86_64"]
                for arch in architectures {
                    guard allowedArchitectures.contains(arch) else {
                        throw StringError(
                            "xtool.yml: Unsupported watchApp architecture '\(arch)'. Expected one of: arm64, arm64_32, x86_64."
                        )
                    }
                }
            }
        }
    }

    // swiftlint:disable:next force_try
    public static let `default` = try! PackSchema(validating: .init(
        version: .v1,
        orgID: "com.example"
    ))

    public init(url: URL) async throws {
        let data = try await Data(reading: url)
        let base = try YAMLDecoder().decode(PackSchemaBase.self, from: data)
        try self.init(validating: base)
    }

    public subscript<Subject>(dynamicMember keyPath: KeyPath<PackSchemaBase, Subject>) -> Subject {
        self.base[keyPath: keyPath]
    }
}
