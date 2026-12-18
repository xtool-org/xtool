import Foundation
import XUtils

/// The platform version mappings and device families that Xcode supplies to libSwiftPM
/// (via `XcodePackageIntegration`).
struct XcodePackageSDKDefaults {
    static let requiredPlatforms = ["iPhoneOS", "iPhoneSimulator", "MacOSX"]
    static let optionalPlatforms = ["AppleTVOS", "AppleTVSimulator", "WatchOS", "WatchSimulator", "XROS", "XRSimulator"]
    static let allPlatforms = requiredPlatforms + optionalPlatforms

    var versionMaps: [String: [String: String]] = [:]
    var deviceFamilies: Set<Int> = []

    static func load() async throws -> Self {
        let developerDirectory: URL?
        #if os(macOS)
        let resourcePath = try await d.toolchain.runtimeResourcePath
        // <Developer>/Toolchains/<toolchain>/usr/lib/swift
        developerDirectory = URL(filePath: resourcePath.string)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        #else
        developerDirectory = try XcodeInstallation.selected()?.developerDirectory
        #endif
        guard let developerDirectory else { return Self() }
        let platforms = try FileManager.default.contentsOfDirectory(
            at: developerDirectory.appending(path: "Platforms"),
            includingPropertiesForKeys: nil
        )
        .filter { $0.pathExtension == "platform" }
        var result = Self()
        for platform in platforms {
            let sdksURL = platform.appending(path: "Developer/SDKs")
            let sdks = (try? FileManager.default.contentsOfDirectory(at: sdksURL, includingPropertiesForKeys: nil)) ?? []
            for sdk in sdks where sdk.pathExtension == "sdk" {
                guard let data = try? Data(contentsOf: sdk.appending(path: "SDKSettings.plist")),
                      let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                      let targets = plist["SupportedTargets"] as? [String: [String: Any]] else { continue }
                for (name, versions) in plist["VersionMap"] as? [String: [String: String]] ?? [:] {
                    result.versionMaps[name] = versions
                }
                for target in targets.values {
                    for family in target["DeviceFamilies"] as? [[String: String]] ?? [] {
                        if let value = family["Identifier"].flatMap(Int.init) { result.deviceFamilies.insert(value) }
                    }
                }
            }
        }
        return result
    }
}
