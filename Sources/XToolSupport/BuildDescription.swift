import Foundation
import SwiftBuild
import XPIF

enum BuildPurpose: Sendable, Equatable {
    case run
    case test
}

struct BuildDescription {
    var directory: URL
    /// The project's PIF, before any adjustments that depend on the build service.
    ///
    /// Use ``pif(buildTargetInfo:)`` to get the PIF to send to Swift Build.
    var basePIF: XPIF.Container
    var configuration: BuildConfiguration
    var triple: String
    var purpose: BuildPurpose = .run
    var hotReloadable = false

    struct TargetSelection {
        var application: XPIF.GUID
        var unitTest: XPIF.GUID?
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
