import XCLIUtils
import XPIF
import Foundation
import XcodeProjects
import XcodePIFConversion
import XUtils

struct XcodeBuildDescriber {
    let project: XToolProject.Xcode
    var scheme: String?
    var purpose: BuildPurpose = .run

    func describe() async throws -> (pif: XPIF.Container, targetSelection: BuildDescription.TargetSelection?) {
        let container = project.container
        let builder: XcodePIFBuilder
        if container.pathExtension == "xcworkspace" {
            builder = try XcodePIFBuilder(workspace: XcodeWorkspace(url: container))
        } else {
            builder = try XcodePIFBuilder(project: XcodeProject(url: container))
        }
        let packages = try await XcodePackagePIFBuilder(
            builder: builder,
            rootDirectory: project.base.rootDirectory
        ).build()
        let workspace = try builder.build(packageProjects: packages)
        Signposter.track("Generated Xcode PIF")
        let pif = try describe(pif: XPIF.Container(workspace: workspace))
        let targetSelection = try resolveTargetSelection(builder: builder, workspace: workspace)
        return (pif, targetSelection)
    }

    private func resolveTargetSelection(
        builder: XcodePIFBuilder,
        workspace: XPIF.Workspace
    ) throws -> BuildDescription.TargetSelection? {
        let allNativeTargets = workspace.projects.flatMap(\.targets).compactMap { base -> XPIF.Target? in
            guard case .target(let target) = base else { return nil }
            return target
        }
        let allTargets = Dictionary(uniqueKeysWithValues: workspace.projects.flatMap(\.targets).map { ($0.id, $0) })

        if let scheme {
            // TODO: swb: use bona fide scheme request
            let selection = try builder.scheme(named: scheme)
            var seen: Set<XPIF.GUID> = []
            var targets = try selection.buildTargets.map { try builder.targetGUID(for: $0) }
                .filter { seen.insert($0).inserted }
            guard !targets.isEmpty else { throw Console.Error("Scheme '\(scheme)' has no targets enabled for running.") }
            let runnable = try selection.runnable.map { try builder.targetGUID(for: $0) }
            let apps = allNativeTargets.filter { target in
                target.productType == .application &&
                    runnable.map { $0 == target.id } ?? targets.contains(target.id)
            }
            guard apps.count == 1, let app = apps.first else {
                throw Console.Error("Expected one application target in scheme '\(scheme)', found \(apps.count).")
            }
            // A runnable can be built indirectly by an aggregate target. Reject schemes
            // that would build other targets and then deploy an unrelated, stale app.
            guard reachableTargets(from: targets, in: allTargets).contains(app.id) else {
                throw Console.Error("Scheme '\(scheme)' does not build its runnable application for running.")
            }
            var unitTestID: XPIF.GUID?
            if purpose == .test {
                let candidateIDs = try selection.testTargets.map { try builder.targetGUID(for: $0) }
                let schemeUnitTests = allNativeTargets.filter { target in
                    target.productType == .unitTest &&
                        (candidateIDs.isEmpty ? targets.contains(target.id) : candidateIDs.contains(target.id))
                }
                let unitTest = try selectUnitTestTarget(
                    candidates: schemeUnitTests.isEmpty
                        ? allNativeTargets.filter { $0.productType == .unitTest }
                        : schemeUnitTests,
                    hostAppID: app.id,
                    contextDescription: "scheme '\(scheme)'"
                )
                unitTestID = unitTest.id
                if seen.insert(unitTest.id).inserted {
                    targets.append(unitTest.id)
                }
            }
            return .init(
                application: app.id,
                unitTest: unitTestID,
                buildTargets: targets,
                buildImplicitDependencies: selection.buildImplicitDependencies
            )
        }

        guard purpose == .test else { return nil }
        let apps = allNativeTargets.filter { $0.productType == .application }
        guard apps.count == 1, let app = apps.first else {
            throw Console.Error("""
                Expected one application target in Xcode project or workspace, found \(apps.count). \
                Select an application with --scheme or 'scheme' in xtool.yml.
                """)
        }
        let unitTest = try selectUnitTestTarget(
            candidates: allNativeTargets.filter { $0.productType == .unitTest },
            hostAppID: app.id,
            contextDescription: "Xcode project or workspace"
        )
        return .init(
            application: app.id,
            unitTest: unitTest.id,
            buildTargets: [app.id, unitTest.id],
            buildImplicitDependencies: true
        )
    }

    private func selectUnitTestTarget(
        candidates: [XPIF.Target],
        hostAppID: XPIF.GUID,
        contextDescription: String
    ) throws -> XPIF.Target {
        guard !candidates.isEmpty else {
            throw Console.Error("No unit test target (com.apple.product-type.bundle.unit-test) found in \(contextDescription).")
        }
        if candidates.count == 1, let only = candidates.first {
            return only
        }
        let hostedByApp = candidates.filter { target in
            target.common.dependencies.contains { $0.targetId == hostAppID }
        }
        if hostedByApp.count == 1, let only = hostedByApp.first {
            return only
        }
        throw Console.Error("""
            Expected one unit test target in \(contextDescription), found \(candidates.count). \
            Select a test target with --scheme or 'scheme' in xtool.yml.
            """)
    }

    private func reachableTargets(from roots: [XPIF.GUID], in allTargets: [XPIF.GUID: XPIF.BaseTarget]) -> Set<XPIF.GUID> {
        var pending = roots
        var reachable: Set<XPIF.GUID> = []
        while let target = pending.popLast() {
            guard reachable.insert(target).inserted else { continue }
            pending += allTargets[target]?.common.dependencies.map(\.targetId) ?? []
        }
        return reachable
    }

    func describe(pif: XPIF.Container) throws -> XPIF.Container {
        var pif = pif
        let projectIndex = try pif.workspace.projects.indices.first
            .orThrow(Console.Error("Xcode workspace contains no projects."))
        try pif.workspace.addUmbrellaTarget(toProjectAt: projectIndex)
        return pif
    }
}
