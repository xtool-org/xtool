import Foundation
import SwiftBuild
import XPIF
import XUtils

struct BuildDescription {
    var directory: URL
    /// The project's PIF, before any adjustments that depend on the build service.
    ///
    /// Use ``pif(buildTargetInfo:)`` to get the PIF to send to Swift Build.
    var basePIF: XPIF.Container
    var configuration: BuildConfiguration
    var triple: String
    var hotReloadable = false

    struct TargetSelection {
        var application: XPIF.GUID
        var buildTargets: [XPIF.GUID]
        var buildImplicitDependencies: Bool
    }

    var targetSelection: TargetSelection?

    var derivedDataDirectory: URL { Self.derivedDataDirectory(projectDirectory: directory) }

    static func derivedDataDirectory(projectDirectory: URL) -> URL {
        projectDirectory.appending(path: "xtool/.xtool-tmp/DerivedData")
    }

    /// The PIF to send to Swift Build.
    ///
    /// - Parameter buildTargetInfo: The build service's target info for the *host* triple,
    ///   which determines where host tools (e.g. those used by build tool plugins) are built.
    func pif(buildTargetInfo: SWBBuildTargetInfo) -> XPIF.Container {
        basePIF.relocatingPluginTools(hostSuffix: buildTargetInfo.buildProductsDirectorySuffix)
    }
}

/// Both slices of a universal build use the first slice's platform and SDK.
struct UniversalDestination {
    let architectures: [String]
    private let platform: String

    var triple: String { "universal-apple-\(platform)" }
    var primaryTriple: String { "arm64-apple-\(platform)" }

    init(_ triple: String) throws {
        // SwiftBuild can fall back to the device platform for unknown environments.
        let invalid = Console.Error("Universal builds require a macOS or watchOS device triple")
        guard let match = triple.wholeMatch(of: /([^-]+)-apple-(macosx?|watchos)(\d+(?:\.\d+)*)?/),
              match.1 != "universal" || match.2 != "macos" else { throw invalid }
        let watch = match.2 == "watchos"
        architectures = watch ? ["arm64", "arm64_32"] : ["arm64", "x86_64"]
        guard match.1 == "universal" || architectures.contains(String(match.1)) else { throw invalid }
        platform = (watch ? "watchos" : "macosx") + (match.3 ?? "")
    }
}

enum BuildConfiguration: String, CaseIterable, Sendable {
    case debug
    case release

    var swiftBuildValue: String {
        switch self {
        case .debug: "Debug"
        case .release: "Release"
        }
    }
}
