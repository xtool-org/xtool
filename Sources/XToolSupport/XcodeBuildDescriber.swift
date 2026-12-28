import XCLIUtils
import XPIF
import Foundation
import XcodeProjects
import XcodePIFConversion
import XUtils

struct XcodeBuildDescriber {
    let project: XToolProject.Xcode

    func describe() async throws -> (pif: XPIF.Container, builder: XcodePIFBuilder, sources: SourceMetadata) {
        let container = project.container
        let builder: XcodePIFBuilder
        if container.pathExtension == "xcworkspace" {
            builder = try XcodePIFBuilder(workspace: XcodeWorkspace(url: container))
        } else {
            builder = try XcodePIFBuilder(project: XcodeProject(url: container))
        }
        let (packages, packageSources) = try await XcodePackagePIFBuilder(
            builder: builder,
            rootDirectory: project.base.rootDirectory
        ).build()
        let workspace = try builder.build(packageProjects: packages)
        Signposter.track("Generated Xcode PIF")
        let pif = try describe(pif: XPIF.Container(workspace: workspace))
        var sources = SourceMetadata(headers: SourceMetadata.headers(in: pif))
        sources.merge(packageSources)
        return (pif, builder, sources)
    }

    /// Resolves the targets that `scheme` builds and runs.
    ///
    /// Schemes are read from disk on each call. They aren't part of the PIF, so they don't
    /// need to be captured when the project is loaded.
    static func resolve(
        scheme: String,
        schemes: XcodeSchemeResolver,
        workspace: XPIF.Workspace,
        configuration: BuildConfiguration
    ) throws -> BuildScope.ResolvedTargets {
        // TODO: swb: use bona fide scheme request
        let selection = try schemes.scheme(named: scheme)
        var seen: Set<XPIF.GUID> = []
        let targets = try selection.buildTargets.map { try schemes.targetGUID(for: $0) }
            .filter { seen.insert($0).inserted }
        guard !targets.isEmpty else { throw Console.Error("Scheme '\(scheme)' has no targets enabled for running.") }
        let runnable = try selection.runnable.map { try schemes.targetGUID(for: $0) }
        let apps = workspace.projects.flatMap(\.targets).compactMap { base -> XPIF.Target? in
            guard case .target(let target) = base, target.productType == .application,
                  runnable.map({ $0 == target.id }) ?? targets.contains(target.id) else { return nil }
            return target
        }
        guard apps.count == 1, let app = apps.first else {
            throw Console.Error("Expected one application target in scheme '\(scheme)', found \(apps.count).")
        }
        // A runnable can be built indirectly by an aggregate target. Reject schemes
        // that would build other targets and then deploy an unrelated, stale app.
        let allTargets = Dictionary(uniqueKeysWithValues: workspace.projects.flatMap(\.targets).map { ($0.id, $0) })
        var pending = targets
        var reachable: Set<XPIF.GUID> = []
        while let target = pending.popLast() {
            guard reachable.insert(target).inserted else { continue }
            pending += allTargets[target]?.common.dependencies.map(\.targetId) ?? []
        }
        guard reachable.contains(app.id) else {
            throw Console.Error("Scheme '\(scheme)' does not build its runnable application for running.")
        }
        let schemeConfiguration = switch configuration {
        case .debug: selection.launchConfiguration
        case .release: selection.archiveConfiguration
        }
        try validateConfiguration(schemeConfiguration ?? configuration.swiftBuildValue, for: targets, in: workspace)
        return BuildScope.ResolvedTargets(
            application: app.id,
            buildTargets: targets,
            buildImplicitDependencies: selection.buildImplicitDependencies,
            configurationName: schemeConfiguration
        )
    }

    /// Rejects configurations missing from non-package Xcode targets instead of letting
    /// Swift Build silently fall back to `defaultConfigurationName`.
    static func validateConfiguration(
        _ name: String,
        for targetIDs: [XPIF.GUID],
        in workspace: XPIF.Workspace
    ) throws {
        let selected = Set(targetIDs)
        for project in workspace.projects where !project.isPackage {
            let projectConfigs = project.buildConfigs.map(\.name)
            for target in project.targets where selected.contains(target.id) {
                let targetConfigs = target.common.buildConfigs.map(\.name)
                let available = targetConfigs.isEmpty ? projectConfigs : targetConfigs
                guard available.isEmpty || available.contains(name) else {
                    throw Console.Error(
                        "Build configuration '\(name)' does not exist in target '\(target.common.name)'. "
                            + "Available configurations: \(available.joined(separator: ", "))."
                    )
                }
            }
        }
    }

    func describe(pif: XPIF.Container) throws -> XPIF.Container {
        var pif = pif
        let projectIndex = try pif.workspace.projects.indices.first
            .orThrow(Console.Error("Xcode workspace contains no projects."))
        let configurations = pif.workspace.projects[projectIndex].buildConfigs.map(\.name)
        try pif.workspace.addUmbrellaTarget(
            toProjectAt: projectIndex,
            configurations: configurations.isEmpty ? ["Debug", "Release"] : configurations
        )
        return pif
    }
}
