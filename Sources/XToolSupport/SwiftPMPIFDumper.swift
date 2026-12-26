import XPIF
import Foundation
import XUtils
import XSwiftPM
import Dependencies

/// Uses libSwiftPM to resolve a package graph and generate its PIF.
struct SwiftPMPIFDumper: DependencyKey, Sendable {
    static var liveValue: Self { Self() }
    static var testValue: Self { liveValue }

    var disableManifestSandbox = false

    // NB: in the returned PIFs, host tool paths contain a placeholder; see `relocatingPluginTools(hostSuffix:)`.

    func dump(packagePath: URL) async throws -> XPIF.Container {
        let pif = try await generator().generatePIF(packagePath: packagePath)
        Signposter.track("Dumped PIF")
        return try XPIF.Container(data: pif)
    }

    /// Dumps the PIF for a graph of `dependencies` without a root package.
    ///
    /// See ``SwiftPMPIFGenerator/generatePIF(dependencies:scratchDirectory:resolvedFile:configurationDirectory:xcode:)``.
    func dump(
        dependencies: [SwiftPMDependency],
        scratchDirectory: URL,
        resolvedFile: URL,
        configurationDirectory: URL,
        xcode: XcodePackageIntegration
    ) async throws -> XPIF.Container {
        let pif = try await generator().generatePIF(
            dependencies: dependencies,
            scratchDirectory: scratchDirectory,
            resolvedFile: resolvedFile,
            configurationDirectory: configurationDirectory,
            xcode: xcode
        )
        Signposter.track("Dumped PIF")
        return try XPIF.Container(data: pif)
    }

    private func generator() async throws -> SwiftPMPIFGenerator {
        SwiftPMPIFGenerator(
            swiftTool: URL(filePath: try await d.toolchain.swiftTool.string),
            disableSandbox: disableManifestSandbox
        )
    }
}

extension XPIF.Container {
    /// Fixes up build tool plugin command paths.
    ///
    /// Plugins embed absolute paths to their tools, but SwiftPM doesn't know where we'll
    /// build those tools, so it uses `SwiftPMPIFGenerator.hostBuildProductsPlaceholder`.
    /// Rewrite that to the build arena's products directory for the host platform.
    ///
    /// - Parameter hostSuffix: The host platform's build products directory suffix, as reported
    ///   by `SWBBuildTargetInfo.buildProductsDirectorySuffix` (e.g. `""` on macOS).
    func relocatingPluginTools(hostSuffix: String) -> Self {
        let placeholder = SwiftPMPIFGenerator.hostBuildProductsPlaceholder
        func relocate(_ value: String) -> String {
            value.replacing(placeholder, with: "$(BUILD_DIR)/$(CONFIGURATION)\(hostSuffix)")
        }

        var container = self
        container.workspace.projects = workspace.projects.map { project in
            var project = project
            project.targets = project.targets.map { target in
                var target = target
                target.common.customTasks = target.common.customTasks.map { task in
                    var task = task
                    task.commandLine = task.commandLine.map(relocate)
                    task.environment = task.environment.map { .init(relocate($0.first), relocate($0.second)) }
                    task.workingDirectory = task.workingDirectory.map(relocate)
                    task.inputFilePaths = task.inputFilePaths.map(relocate)
                    task.outputFilePaths = task.outputFilePaths.map(relocate)
                    return task
                }
                return target
            }
            return project
        }
        return container
    }
}

extension DependencyValues {
    var swiftPMPIFDumper: SwiftPMPIFDumper {
        get { self[SwiftPMPIFDumper.self] }
        set { self[SwiftPMPIFDumper.self] = newValue }
    }
}
