import Foundation
import Dependencies
import XUtils
import Superutils

/// The copy of Xcode that xtool builds against on Linux.
///
/// This is either the `xcode` component (managed with `xtool xcode`),
/// or an `Xcode.app` supplied via `XTL_XCODE_APP`.
struct XcodeInstallation: Sendable, Equatable {
    enum Source: Sendable, Equatable {
        /// Selected via `XTL_XCODE_APP`.
        case environment
        /// The `xcode` component.
        case component
    }

    // We don't use DEVELOPER_DIR since swift-build also reads that, which would make it
    // search Xcode.app for platforms (duplicating ours) and tools (which are Mach-Os).
    static let environmentVariable = "XTL_XCODE_APP"

    /// `Xcode.app`. May be a symlink.
    let app: URL
    let source: Source

    /// `Xcode.app/Contents/Developer`
    var developerDirectory: URL {
        Self.developerDirectory(app: app)
    }

    var platformsDirectory: URL {
        developerDirectory.appending(path: "Platforms", directoryHint: .isDirectory)
    }

    private static func developerDirectory(app: URL) -> URL {
        app.appending(path: "Contents/Developer", directoryHint: .isDirectory)
    }

    /// The Xcode version, e.g. "26.1 (17B55)", if known.
    var version: String? {
        guard let data = try? Data(contentsOf: app.appending(path: "Contents/version.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = plist["CFBundleShortVersionString"] as? String
        else { return nil }
        if let build = plist["ProductBuildVersion"] as? String {
            return "\(version) (\(build))"
        }
        return version
    }

    /// If this is a slim copy of Xcode (see ``SlimXcode``), the version of the rules
    /// that it was created with.
    var slimVersion: Int? {
        SlimXcode.marker(app: app)?.version
    }

    /// The selected Xcode: the `Xcode.app` from the environment if one is
    /// specified, otherwise the installed `xcode` component (if any).
    static func selected() throws -> XcodeInstallation? {
        if let fromEnvironment = try fromEnvironment() {
            return fromEnvironment
        }
        return try installedComponent()
    }

    /// The `Xcode.app` specified by ``environmentVariable``, if any.
    static func fromEnvironment() throws -> XcodeInstallation? {
        let variable = environmentVariable
        guard let value = d.processEnvironment[variable], !value.isEmpty else { return nil }
        let app = URL(fileURLWithPath: (value as NSString).expandingTildeInPath, isDirectory: true)
        guard developerDirectory(app: app).appending(path: "Platforms").dirExists else {
            var message = "\(variable) is set to '\(value)', but that does not appear to be an Xcode.app."
            if app.appending(path: "Platforms").dirExists {
                message += " It should point to Xcode.app itself, not its developer directory."
            }
            throw Console.Error(message)
        }
        try SlimXcode.checkCompatible(app: app, remedy: """
        Please recreate it with `xtool xcode prepare --slim <path to Xcode.xip or Xcode.app> <output>`.
        """)
        return XcodeInstallation(app: app, source: .environment)
    }

    // MARK: - Component

    /// `<persistentDir>/components/xcode`
    static var componentDirectory: URL {
        Components.directory.appending(path: "xcode", directoryHint: .isDirectory)
    }

    /// `<persistentDir>/components/xcode/Xcode.app`. May be a symlink.
    static var componentApp: URL {
        componentDirectory.appending(path: "Xcode.app", directoryHint: .isDirectory)
    }

    /// The installed `xcode` component, if any.
    ///
    /// Migrates installations from legacy locations if needed. Throws if the component
    /// is a slim copy of Xcode created by a different version of xtool.
    static func installedComponent() throws -> XcodeInstallation? {
        try migrateLegacyInstallation()
        // dirExists follows symlinks, so this also catches dangling --symlink installs
        guard developerDirectory(app: componentApp).dirExists else { return nil }
        try SlimXcode.checkCompatible(app: componentApp, remedy: """
        Please reinstall Xcode with `xtool xcode install [--slim] <path to Xcode.xip or Xcode.app>`.
        """)
        return XcodeInstallation(app: componentApp, source: .component)
    }

    /// Returns true if there was something to uninstall
    @discardableResult
    static func uninstallComponent() throws -> Bool {
        // make sure we don't leave a legacy installation lying around, lest it
        // get migrated back in the next time we look for the component.
        try migrateLegacyInstallation()
        do {
            // if Xcode.app is a symlink, this removes the link rather than its target
            try FileManager.default.removeItem(at: componentDirectory)
        } catch CocoaError.fileNoSuchFile {
            return false
        }
        return true
    }

    // MARK: - Migration

    static func swiftPMDirectory() throws -> URL {
        if let configurationDirectory = d.processEnvironment["XDG_CONFIG_HOME"] {
            guard (configurationDirectory as NSString).isAbsolutePath else {
                throw StringError("XDG_CONFIG_HOME must be an absolute path: '\(configurationDirectory)'")
            }
            return URL(fileURLWithPath: configurationDirectory, isDirectory: true)
                .appendingPathComponent("swiftpm", isDirectory: true)
        } else {
            return d.systemDirectories.home.appendingPathComponent(".swiftpm", isDirectory: true)
        }
    }

    /// Locations where older versions of xtool stored Xcode, in order of preference.
    ///
    /// These were "Darwin SDK" bundles which contained both Xcode.app and the Darwin
    /// toolchain. Only the former is worth salvaging: the toolchain is cheap to
    /// rebuild and its layout has changed.
    static func legacyBundles() -> [URL] {
        var bundles = [d.persistentDirectory.appending(path: "darwin.xtoolsdk", directoryHint: .isDirectory)]
        // if we can't figure out the SwiftPM directory, there's nothing to migrate from there
        if let swiftPMDirectory = try? swiftPMDirectory() {
            bundles.append(swiftPMDirectory.appending(path: "swift-sdks/darwin.artifactbundle", directoryHint: .isDirectory))
        }
        return bundles
    }

    /// If there's no `xcode` component but there's a copy of Xcode in a legacy location,
    /// moves it into the component directory.
    static func migrateLegacyInstallation() throws {
        guard !componentApp.fileOrSymlinkExists else { return }
        let bundles = legacyBundles()
        guard let bundle = bundles.first(where: {
            $0.appending(path: "Xcode.app/Contents/Developer").dirExists
        }) else { return }

        try FileManager.default.createDirectory(at: componentDirectory, withIntermediateDirectories: true)
        let legacyApp = bundle.appending(path: "Xcode.app")
        // Bundles created with `xtool sdk install --slim` only contain parts of Xcode. Their
        // contents don't match any version of SlimXcode.rules, so mark them as incompatible.
        if bundle.appending(path: "slim-marker").fileOrSymlinkExists {
            try SlimXcode.writeMarker(SlimXcode.Marker(version: 0), app: legacyApp)
        }
        try FileManager.default.moveItem(at: legacyApp, to: componentApp)
        // the rest of the bundle is obsolete
        try? FileManager.default.removeItem(at: bundle)
    }
}
