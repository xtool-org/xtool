import Foundation
import XPIF

struct BuildDescription {
    var directory: URL
    var pif: XPIF.Container
    var configuration: BuildConfiguration
    var configurationName: String
    var triple: String
    var hotReloadable = false

    struct TargetSelection {
        var application: XPIF.GUID
        var buildTargets: [XPIF.GUID]
        var buildImplicitDependencies: Bool
        var launchBuildConfiguration: String?
        var profileBuildConfiguration: String?
        var archiveBuildConfiguration: String?
    }

    var targetSelection: TargetSelection?

    init(
        directory: URL,
        pif: XPIF.Container,
        configuration: BuildConfiguration,
        configurationName: String? = nil,
        triple: String,
        hotReloadable: Bool = false,
        targetSelection: TargetSelection? = nil,
    ) {
        self.directory = directory
        self.pif = pif
        self.configuration = configuration
        self.configurationName = configurationName ?? configuration.swiftBuildValue
        self.triple = triple
        self.hotReloadable = hotReloadable
        self.targetSelection = targetSelection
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
