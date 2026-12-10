import Foundation
import Dependencies

/// Provisions and codesigns.
public struct AutoSigner {

    @Dependency(\.signer) private var signer

    public enum Error: LocalizedError {
        case errorReading(String)
        case errorWriting(String)

        public var errorDescription: String? {
            switch self {
            case .errorReading(let file):
                return "\(file)".withCString {
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "signer.error.error_reading", value: "Error while reading %s", comment: ""
                        ), $0
                    )
                }
            case .errorWriting(let file):
                return "\(file)".withCString {
                    String.localizedStringWithFormat(
                        NSLocalizedString(
                            "signer.error.error_writing", value: "Error while writing %s", comment: ""
                        ), $0
                    )
                }
            }
        }
    }

    public let context: SigningContext
    public let confirmRevocation: @Sendable ([DeveloperServicesCertificate]) async -> Bool
    public init(
        context: SigningContext,
        confirmRevocation: @escaping @Sendable ([DeveloperServicesCertificate]) async -> Bool
    ) {
        self.context = context
        self.confirmRevocation = confirmRevocation
    }

    public func sign(
        app: URL,
        status: @escaping (String) -> Void,
        progress: @escaping @Sendable (Double?) -> Void,
        didProvision: @escaping () throws -> Void = {}
    ) async throws -> String {
        status(NSLocalizedString("signer.provisioning", value: "Provisioning", comment: ""))
        let response = try await DeveloperServicesProvisioningOperation(
            context: context,
            app: app,
            confirmRevocation: confirmRevocation,
            progress: progress
        ).perform()

        let provisioningDict = response.provisioningDict
        let signingInfo = response.signingInfo
        guard let mainInfo = provisioningDict[app] else {
            throw Error.errorReading("app bundle ID")
        }

        try didProvision()

        var renamedBundleIDs: [String: String] = [:]
        for (url, info) in provisioningDict {
            let infoPlist = url.appendingPathComponent("Info.plist")
            guard let data = try? Data(contentsOf: infoPlist),
                let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { throw Error.errorReading(infoPlist.lastPathComponent) }
            if let oldBundleID = dict["CFBundleIdentifier"] as? String {
                renamedBundleIDs[oldBundleID] = info.newBundleID
            }
            let nsDict = NSMutableDictionary(dictionary: dict)
            nsDict["CFBundleIdentifier"] = info.newBundleID
            guard nsDict.write(to: infoPlist, atomically: true) else {
                throw Error.errorWriting(infoPlist.lastPathComponent)
            }

            let profURL = url.appendingPathComponent("embedded.mobileprovision")
            if profURL.exists {
                try FileManager.default.removeItem(at: profURL)
            }
            try info.mobileprovision.data().write(to: profURL)
        }

        // Keep Watch companion/extension bundle ID references in sync with
        // the provisioned bundle IDs before signing.
        for url in provisioningDict.keys {
            try Self.rewriteCompanionReferences(
                in: url,
                mainBundleID: mainInfo.newBundleID,
                mapping: renamedBundleIDs
            )
        }

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let entitlements = try provisioningDict.mapValues { try encoder.encode($0.entitlements) }

        status(NSLocalizedString("signer.signing", value: "Signing", comment: ""))
        try await signer.sign(
            app: app,
            identity: .real(signingInfo.certificate, signingInfo.privateKey),
            entitlementMapping: entitlements,
            deep: true,
            progress: progress
        )
        progress(1)

        return mainInfo.newBundleID
    }

    internal static func rewriteCompanionReferences(
        in bundle: URL,
        mainBundleID: String,
        mapping: [String: String]
    ) throws {
        let infoPlist = bundle.appendingPathComponent("Info.plist")
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let data = try? Data(contentsOf: infoPlist),
              var dict = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: &format
              ) as? [String: Any] else {
            throw Error.errorReading(infoPlist.lastPathComponent)
        }

        var modified = false

        if let oldCompanionID = dict["WKCompanionAppBundleIdentifier"] as? String {
            let newCompanionID = mapping[oldCompanionID] ?? mainBundleID
            if newCompanionID != oldCompanionID {
                dict["WKCompanionAppBundleIdentifier"] = newCompanionID
                modified = true
            }
        }

        if var nsExtension = dict["NSExtension"] as? [String: Any],
           var extAttributes = nsExtension["NSExtensionAttributes"] as? [String: Any],
           let oldWatchAppID = extAttributes["WKAppBundleIdentifier"] as? String {
            let newWatchAppID = mapping[oldWatchAppID] ?? oldWatchAppID
            if newWatchAppID != oldWatchAppID {
                extAttributes["WKAppBundleIdentifier"] = newWatchAppID
                nsExtension["NSExtensionAttributes"] = extAttributes
                dict["NSExtension"] = nsExtension
                modified = true
            }
        }

        guard modified else { return }

        let outputFormat: PropertyListSerialization.PropertyListFormat = format == .binary ? .binary : .xml
        do {
            let serialized = try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: outputFormat,
                options: 0
            )
            try serialized.write(to: infoPlist, options: .atomic)
        } catch {
            throw Error.errorWriting(infoPlist.lastPathComponent)
        }
    }
}
