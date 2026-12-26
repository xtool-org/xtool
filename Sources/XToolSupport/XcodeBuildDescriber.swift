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
    var configuration: BuildConfiguration = .debug

    private var activeConfigurationName: String {
        switch configuration {
        case .debug: "Debug"
        case .release: "Release"
        }
    }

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
                let candidates: [XPIF.Target]
                if let explicitTestTargets = selection.testTargets {
                    let candidateIDs = Set(try explicitTestTargets.map { try builder.targetGUID(for: $0) })
                    candidates = allNativeTargets.filter {
                        $0.productType == .unitTest && candidateIDs.contains($0.id)
                    }
                } else {
                    let schemeUnitTests = allNativeTargets.filter {
                        $0.productType == .unitTest && targets.contains($0.id)
                    }
                    candidates = schemeUnitTests.isEmpty
                        ? allNativeTargets.filter { $0.productType == .unitTest }
                        : schemeUnitTests
                }
                let unitTest = try selectUnitTestTarget(
                    candidates: candidates,
                    hostApp: app,
                    allApplicationIDs: Set(allNativeTargets.filter { $0.productType == .application }.map(\.id)),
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
            hostApp: app,
            allApplicationIDs: Set(apps.map(\.id)),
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
        hostApp: XPIF.Target,
        allApplicationIDs: Set<XPIF.GUID>,
        contextDescription: String
    ) throws -> XPIF.Target {
        guard !candidates.isEmpty else {
            throw Console.Error("No unit test target (com.apple.product-type.bundle.unit-test) found in \(contextDescription).")
        }
        let expectedApps = expectedAppBundleNames(for: hostApp)
        if candidates.count == 1, let only = candidates.first {
            let compatible = isUnitTestTarget(
                only,
                compatibleWith: hostApp,
                expectedAppBundles: expectedApps,
                allApplicationIDs: allApplicationIDs,
            )
            guard compatible else {
                throw Console.Error("""
                    Unit test target '\(only.common.name)' in \(contextDescription) \
                    is not hosted by application '\(hostApp.common.name)'.
                    """)
            }
            return only
        }
        let compatible = candidates.filter {
            isUnitTestTarget($0, compatibleWith: hostApp, expectedAppBundles: expectedApps, allApplicationIDs: allApplicationIDs)
        }
        guard !compatible.isEmpty else {
            throw Console.Error(
                "No unit test target in \(contextDescription) is hosted by application '\(hostApp.common.name)'."
            )
        }
        if compatible.count == 1, let only = compatible.first {
            return only
        }
        let hostedByApp = compatible.filter { target in
            target.common.dependencies.contains { $0.targetId == hostApp.id }
                || hostSettingsStatus(for: target, expectedAppBundles: expectedApps) == true
        }
        if hostedByApp.count == 1, let only = hostedByApp.first {
            return only
        }
        throw Console.Error("""
            Expected one unit test target in \(contextDescription), found \(compatible.count). \
            Select a test target with --scheme or 'scheme' in xtool.yml.
            """)
    }

    private func isUnitTestTarget(
        _ target: XPIF.Target,
        compatibleWith hostApp: XPIF.Target,
        expectedAppBundles: Set<String>,
        allApplicationIDs: Set<XPIF.GUID>
    ) -> Bool {
        let appDependencies = Set(target.common.dependencies.map(\.targetId)).intersection(allApplicationIDs)
        if !appDependencies.isEmpty && !appDependencies.contains(hostApp.id) {
            return false
        }
        if hostSettingsStatus(for: target, expectedAppBundles: expectedAppBundles) == false {
            return false
        }
        return true
    }

    /// Returns `true` if `TEST_HOST`/`BUNDLE_LOADER` explicitly match `expectedAppBundles`,
    /// `false` if any setting explicitly targets a different host, or `nil` when absent/unresolved.
    private func hostSettingsStatus(
        for target: XPIF.Target,
        expectedAppBundles: Set<String>
    ) -> Bool? {
        var sawMatch = false
        for config in target.common.buildConfigs where config.name == activeConfigurationName {
            let testHost = config.settings[single: "TEST_HOST"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let testHost, !testHost.isEmpty {
                switch settingMatchesHostApp(testHost, expectedAppBundles: expectedAppBundles) {
                case false:
                    return false
                case true:
                    sawMatch = true
                case nil:
                    break
                }
            }
            if let rawLoader = config.settings[single: "BUNDLE_LOADER"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !rawLoader.isEmpty
            {
                let resolvedLoader = rawLoader
                    .replacingOccurrences(of: "$(TEST_HOST)", with: testHost ?? "")
                    .replacingOccurrences(of: "${TEST_HOST}", with: testHost ?? "")
                switch settingMatchesHostApp(resolvedLoader, expectedAppBundles: expectedAppBundles) {
                case false:
                    if !(rawLoader.contains("TEST_HOST") && (testHost?.isEmpty ?? true)) {
                        return false
                    }
                case true:
                    sawMatch = true
                case nil:
                    break
                }
            }
        }
        return sawMatch ? true : nil
    }

    private func settingMatchesHostApp(
        _ value: String,
        expectedAppBundles: Set<String>
    ) -> Bool? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let components = trimmed.split(separator: "/").map(String.init)
        if let appComponent = components.first(where: { $0.hasSuffix(".app") }) {
            if appComponent.contains("$") {
                return nil
            }
            return expectedAppBundles.contains(appComponent)
        }
        if trimmed.contains("$") {
            return nil
        }
        return false
    }

    private func expectedAppBundleNames(for app: XPIF.Target) -> Set<String> {
        var names: Set<String> = ["\(app.common.name).app"]
        if app.productName.hasSuffix(".app") {
            names.insert(app.productName)
        }
        for config in app.common.buildConfigs where config.name == activeConfigurationName {
            if let productName = config.settings[.PRODUCT_NAME], !productName.isEmpty {
                let resolved = productName
                    .replacingOccurrences(of: "$(TARGET_NAME)", with: app.common.name)
                    .replacingOccurrences(of: "${TARGET_NAME}", with: app.common.name)
                if !resolved.contains("$") {
                    names.insert(resolved.hasSuffix(".app") ? resolved : "\(resolved).app")
                }
            }
        }
        return names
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
