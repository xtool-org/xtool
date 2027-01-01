import CustomDump
import Dependencies
import Foundation
import SwiftBuild
import Testing
import XPIF
import XUtils
@testable import XToolSupport

#if os(macOS)
struct BuildScopeRequestTests {
    @Test(.requiresXcode, arguments: [
        ("arm64-apple-ios", "arm64", "iphoneos", nil, "IPHONEOS_DEPLOYMENT_TARGET", "16.0"),
        ("arm64e-apple-ios17.0", "arm64e", "iphoneos", nil, "IPHONEOS_DEPLOYMENT_TARGET", "17.0"),
        ("arm64-apple-ios17.2-simulator", "arm64", "iphonesimulator", nil, "IPHONEOS_DEPLOYMENT_TARGET", "17.2"),
        ("x86_64-apple-ios17.0-simulator", "x86_64", "iphonesimulator", nil, "IPHONEOS_DEPLOYMENT_TARGET", "17.0"),
        ("arm64-apple-ios17.0-macabi", "arm64", "macosx", "iosmac", "IPHONEOS_DEPLOYMENT_TARGET", "17.0"),
        ("arm64-apple-macos14.0", "arm64", "macosx", nil, "MACOSX_DEPLOYMENT_TARGET", "14.0"),
    ] as [(String, String, String, String?, String, String)])
    func resolvesTriple(
        triple: String, arch: String, platform: String, variant: String?, deploymentSetting: String, deployment: String
    ) async throws {
        let directory = try TemporaryDirectory(name: "BuildScopeRequestTests")
        let snapshot = snapshot(root: directory.url)
        try await withDependencies {
            $0.out = .liveValue
        } operation: {
            try await snapshot.withConfiguredBuild(ConfiguredBuild.Parameters()) { build in
                try await checkRequest(
                    build: build, triple: triple, arch: arch, platform: platform, variant: variant,
                    deploymentSetting: deploymentSetting, deployment: deployment
                )
            }
        }
    }

    private func checkRequest(
        build: ConfiguredBuild, triple: String, arch: String, platform: String, variant: String?,
        deploymentSetting: String, deployment: String
    ) async throws {
        let parameters = try await build.baseRequest(for: .test(triple: triple)).parameters
        let destination = try #require(parameters.activeRunDestination)
        let expectedTarget = SWBRunDestinationInfo.SWBBuildTarget.toolchainSDK(
            platform: platform, sdk: platform, sdkVariant: variant
        )
        expectNoDifference(diff(destination.buildTarget, expectedTarget), nil)
        expectNoDifference(destination.targetArchitecture, arch)
        expectNoDifference(parameters.activeArchitecture, arch)
        let actualDeployment = try await build.swiftBuildSession.session.evaluateMacroAsString(
            deploymentSetting, level: .project("project"), buildParameters: parameters, overrides: nil
        )
        expectNoDifference(actualDeployment, deployment)
    }

    @Test(.requiresXcode, arguments: ["arm64", "arm64-apple-ios-invalid-version", "arm64-apple-unrecognized"])
    func rejectsInvalidTriples(triple: String) async throws {
        let directory = try TemporaryDirectory(name: "InvalidTripleTests")
        let snapshot = snapshot(root: directory.url)
        await #expect(throws: (any Error).self) {
            try await snapshot.withConfiguredBuild(ConfiguredBuild.Parameters()) { build in
                _ = try await build.baseRequest(for: .test(triple: triple))
            }
        }
    }

    @Test(.requiresXcode) func servesScopesWithDifferentConfigurationsAndTriples() async throws {
        let directory = try TemporaryDirectory(name: "BuildScopeRequestTests")
        try await snapshot(root: directory.url).withConfiguredBuild(ConfiguredBuild.Parameters()) { build in
            let device = try await build.baseRequest(
                for: BuildScope(configuration: .debug, triple: "arm64-apple-ios")
            ).parameters
            let simulator = try await build.baseRequest(
                for: BuildScope(configuration: .release, triple: "arm64-apple-ios-simulator")
            ).parameters
            expectNoDifference(device.configurationName, "Debug")
            expectNoDifference(device.action, "build")
            expectNoDifference(simulator.configurationName, "Release")
            expectNoDifference(simulator.action, "install")
            let deviceTarget = SWBRunDestinationInfo.SWBBuildTarget.toolchainSDK(
                platform: "iphoneos", sdk: "iphoneos", sdkVariant: nil
            )
            let simulatorTarget = SWBRunDestinationInfo.SWBBuildTarget.toolchainSDK(
                platform: "iphonesimulator", sdk: "iphonesimulator", sdkVariant: nil
            )
            expectNoDifference(diff(device.activeRunDestination?.buildTarget, deviceTarget), nil)
            expectNoDifference(diff(simulator.activeRunDestination?.buildTarget, simulatorTarget), nil)
        }
    }

    @Test(.requiresXcode, arguments: [
        // macros and plugins only run on this machine
        ("arm64-apple-ios", "tool", ["$(HOST_ARCH)"]),
        ("arm64-apple-ios", "app", ["arm64"]),
        // here they're no different from any other target
        ("x86_64-apple-macos14.0", "tool", ["x86_64"]),
        // this can't run on the destination either, but it isn't for this machine
        ("arm64-apple-ios", "simulator", ["arm64", "x86_64"]),
    ] as [(String, String, [String])])
    func buildsHostToolsForTheHostArchitecture(triple: String, target: String, expected: [String]) async throws {
        let directory = try TemporaryDirectory(name: "BuildScopeRequestTests")
        let targets = [("app", "iphoneos"), ("tool", "macosx"), ("simulator", "iphonesimulator")].map { id, sdk in
            var settings = XPIF.BuildSettings()
            settings[.SDKROOT] = sdk
            settings[.SUPPORTED_PLATFORMS] = [sdk]
            return XPIF.BaseTarget.target(XPIF.Target(
                id: XPIF.GUID(id), productType: .framework, name: id, productName: id,
                buildConfigs: [.init(id: XPIF.GUID("\(id)-debug"), name: "Debug", settings: settings)]
            ))
        }
        try await snapshot(root: directory.url, targets: targets).withConfiguredBuild(ConfiguredBuild.Parameters()) { build in
            let parameters = try await build.baseRequest(for: .test(triple: triple)).parameters
            func archs(_ expression: String) async throws -> [String] {
                try await build.swiftBuildSession.session.evaluateMacroExpressionAsStringList(
                    expression, level: .target(target), buildParameters: parameters, overrides: nil
                )
            }
            var expectedArchs: [String] = []
            for arch in expected { expectedArchs += try await archs(arch) }
            let actualArchs = try await archs("$(ARCHS)")
            expectNoDifference(actualArchs.sorted(), expectedArchs.sorted())
        }
    }

    @Test(.requiresXcode, arguments: [nil, "NO"] as [String?])
    func cachesCompilationsUnlessTheProjectOptsOut(setting: String?) async throws {
        let directory = try TemporaryDirectory(name: "BuildScopeRequestTests")
        let root = directory.url.appending(path: "My App")
        var settings = XPIF.BuildSettings()
        settings[.SDKROOT] = "iphoneos"
        if let setting { settings[single: "COMPILATION_CACHE_ENABLE_CACHING"] = setting }
        let target = XPIF.BaseTarget.target(XPIF.Target(
            id: "app", productType: .framework, name: "app", productName: "app",
            buildConfigs: [.init(id: "app-debug", name: "Debug", settings: settings)]
        ))
        try await snapshot(root: root, targets: [target]).withConfiguredBuild(ConfiguredBuild.Parameters()) { build in
            let parameters = try await build.baseRequest(for: .test(triple: "arm64-apple-ios")).parameters
            let layout = ProjectLayout(project: root)
            for compiler in ["CLANG", "SWIFT"] {
                let isEnabled = try await build.swiftBuildSession.session.evaluateMacroAsBoolean(
                    "\(compiler)_ENABLE_COMPILE_CACHE", level: .target("app"), buildParameters: parameters, overrides: nil
                )
                #expect(isEnabled == (setting == nil))
                // these are split on spaces if we don't quote them correctly
                let mappings = try await build.swiftBuildSession.session.evaluateMacroAsStringList(
                    "\(compiler)_OTHER_PREFIX_MAPPINGS", level: .target("app"), buildParameters: parameters, overrides: nil
                )
                expectNoDifference(mappings, layout.prefixMap.map { "\($0.path)=\($0.prefix)" })
            }
        }
    }

    private func snapshot(root: URL, targets: [XPIF.BaseTarget] = []) -> ProjectSnapshot {
        var projectSettings = XPIF.BuildSettings()
        projectSettings[.SDKROOT] = "auto"
        projectSettings[.IPHONEOS_DEPLOYMENT_TARGET] = "16.0"
        projectSettings[.MACOSX_DEPLOYMENT_TARGET] = "13.0"
        let project = XPIF.Project(
            id: "project", path: root.appending(path: "Package.swift").path, projectDir: root.path, name: "Package",
            buildConfigs: [.init(id: "debug", name: "Debug", settings: projectSettings)], targets: targets
        )
        let pif = XPIF.Container(workspace: .init(id: "workspace", name: "Package", path: root.path, projects: [project]))
        let xtoolProject = XToolProject.swiftPM(.init(
            base: .init(rootDirectory: root, schema: .default), manifest: root.appending(path: "Package.swift")
        ))
        return ProjectSnapshot(project: xtoolProject, basePIF: pif, schemes: .unsupported)
    }
}
#endif
