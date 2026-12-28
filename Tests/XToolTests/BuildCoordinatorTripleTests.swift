import CustomDump
import Dependencies
import Foundation
import SwiftBuild
import Testing
import XPIF
import XUtils
@testable import XToolSupport

struct BuildCoordinatorTripleTests {
    @Test func resolvesAppleDestinations() async throws {
        let service = try await SWBBuildService(connectionMode: .xtool)
        defer { await service.close() }
        #if os(macOS)
        let (result, _) = await service.createSession(
            name: "AppleDestinations", resourceSearchPaths: [], cachePath: nil, inferiorProductsPath: nil, environment: nil
        )
        #else
        let (result, _) = try await service.createSession(
            name: "AppleDestinations", swiftToolchainPath: d.toolchain.toolchainRoot.string,
            resourceSearchPaths: [], cachePath: nil, inferiorProductsPath: nil, environment: nil
        )
        #endif
        let session = try result.get()
        defer { try? await session.close() }
        let platforms = [
            ("ios", "iphoneos", "iphonesimulator", ["arm64"]),
            ("tvos", "appletvos", "appletvsimulator", ["arm64"]),
            ("watchos", "watchos", "watchsimulator", ["arm64", "arm64_32"]),
            ("xros", "xros", "xrsimulator", ["arm64"]),
            ("macosx", "macosx", "", ["arm64", "x86_64"]),
        ]
        for (os, device, simulator, deviceArchs) in platforms {
            let devices = deviceArchs.map { ($0, device, "") }
            let simulators = simulator.isEmpty ? [] : ["arm64", "x86_64"].map { ($0, simulator, "-simulator") }
            let universal = deviceArchs.count > 1 ? [("universal", device, "")] : []
            for (arch, sdk, suffix) in devices + simulators + universal {
                let triple = "\(arch)-apple-\(os)\(suffix)"
                let (_, destination) = try await BuildCoordinator.resolveDestination(triple: triple, session: session)
                let expected = SWBRunDestinationInfo.SWBBuildTarget.toolchainSDK(platform: sdk, sdk: sdk, sdkVariant: nil)
                expectNoDifference(diff(destination.buildTarget, expected), nil)
                let slices = arch == "universal" ? deviceArchs : [arch]
                #expect(destination.targetArchitecture == slices[0])
                #expect(destination.supportedArchitectures == slices)
                #expect(destination.disableOnlyActiveArch == (arch == "universal"))
                let overrides = BuildCoordinator.architectureOverrides(for: destination)
                #expect(overrides["ONLY_ACTIVE_ARCH"] == (arch == "universal" ? "NO" : "YES"))
                #expect(overrides["ARCHS[__destination_platform=YES]"] == slices.joined(separator: " "))
                if arch == "universal" {
                    #expect(overrides["EXCLUDED_ARCHS[__destination_platform=YES]"] == "")
                    #expect(overrides["VALID_ARCHS[__destination_platform=YES]"] == slices.joined(separator: " "))
                } else {
                    #expect(overrides["EXCLUDED_ARCHS[__destination_platform=YES]"] == nil)
                    #expect(overrides["VALID_ARCHS[__destination_platform=YES]"] == nil)
                }
            }
        }
        for invalid in ["watchos-simlator", "watchos-simulator", "watchostypo", "macosx-", "ios"] {
            await #expect(throws: Console.Error.self) {
                _ = try await BuildCoordinator.resolveDestination(triple: "universal-apple-\(invalid)", session: session)
            }
        }
    }

    @Test func universalFlag() throws {
        #expect(try DevBuildCommand.parse(["--universal"]).triple == "universal-apple-macosx")
        let mac = try DevBuildCommand.parse(["--universal", "--triple", "x86_64-apple-macos14.0"])
        #expect(mac.triple == "universal-apple-macosx14.0")
        let command = try DevBuildCommand.parse(["--universal", "--triple", "arm64_32-apple-watchos11.0"])
        #expect(command.triple == "universal-apple-watchos11.0")
        #expect(throws: (any Error).self) {
            try DevBuildCommand.parse(["--triple", "universal-apple-watchos-simlator"])
        }
        #expect(throws: (any Error).self) {
            try DevBuildCommand.parse(["--universal", "--triple", "arm64-apple-watchos-simulator"])
        }
    }

    #if os(macOS)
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
        let directory = try TemporaryDirectory(name: "BuildCoordinatorTripleTests")
        let description = description(triple: triple, root: directory.url)
        let coordinator = try await withDependencies {
            $0.out = .liveValue
        } operation: {
            try await BuildCoordinator(description: description)
        }
        defer { await coordinator.close() }
        let parameters = await coordinator.buildRequest.parameters
        let destination = try #require(parameters.activeRunDestination)
        let expectedTarget = SWBRunDestinationInfo.SWBBuildTarget.toolchainSDK(
            platform: platform, sdk: platform, sdkVariant: variant
        )
        expectNoDifference(diff(destination.buildTarget, expectedTarget), nil)
        expectNoDifference(destination.targetArchitecture, arch)
        expectNoDifference(parameters.activeArchitecture, arch)
        let session = await coordinator.sessionManager.session
        let actualDeployment = try await session.evaluateMacroAsString(
            deploymentSetting, level: .project("project"), buildParameters: parameters, overrides: nil
        )
        expectNoDifference(actualDeployment, deployment)
    }

    @Test(.requiresXcode, arguments: ["arm64", "arm64-apple-ios-invalid-version", "arm64-apple-unrecognized"])
    func rejectsInvalidTriples(triple: String) async throws {
        let directory = try TemporaryDirectory(name: "InvalidTripleTests")
        let description = description(triple: triple, root: directory.url)
        await #expect(throws: (any Error).self) {
            let coordinator = try await BuildCoordinator(description: description)
            await coordinator.close()
        }
    }

    private func description(triple: String, root: URL) -> BuildDescription {
        var projectSettings = XPIF.BuildSettings()
        projectSettings[.SDKROOT] = "auto"
        projectSettings[.IPHONEOS_DEPLOYMENT_TARGET] = "16.0"
        projectSettings[.MACOSX_DEPLOYMENT_TARGET] = "13.0"
        let project = XPIF.Project(
            id: "project", path: root.appending(path: "Package.swift").path, projectDir: root.path, name: "Package",
            buildConfigs: [.init(id: "debug", name: "Debug", settings: projectSettings)]
        )
        let pif = XPIF.Container(workspace: .init(id: "workspace", name: "Package", path: root.path, projects: [project]))
        return BuildDescription(directory: root, basePIF: pif, configuration: .debug, triple: triple)
    }
    #endif
}
