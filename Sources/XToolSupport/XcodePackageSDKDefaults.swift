import XInputTracking
import Foundation
import XUtils

/// The platform version mappings and device families that Xcode supplies to libSwiftPM
/// (via `XcodePackageIntegration`).
struct XcodePackageSDKDefaults {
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
        let platforms = try contents(of: developerDirectory.appending(path: "Platforms"))
            .filter { $0.pathExtension == "platform" }
        var result = Self()
        for platform in platforms {
            let sdksURL = platform.appending(path: "Developer/SDKs")
            let sdks = (try? contents(of: sdksURL)) ?? []
            for sdk in sdks where sdk.pathExtension == "sdk" {
                let settingsURL = sdk.appending(path: "SDKSettings.plist")
                let settingsData = try? Data(contentsOf: settingsURL)
                // the installed SDKs affect the PIFs of packages
                d.inputRecorder?.recordContents(settingsURL.path, data: settingsData)
                guard let data = settingsData,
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

    private static func contents(of directory: URL) throws -> [URL] {
        let contents = Result {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }
        d.inputRecorder?.recordListing(
            directory.path, filter: .visible, entries: try? contents.get().map(\.lastPathComponent)
        )
        return try contents.get()
    }
}
