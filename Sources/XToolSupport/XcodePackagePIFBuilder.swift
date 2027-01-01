import XCLIUtils
import XUtils
import Foundation
import Dependencies
import XcodePIFConversion
import XcodeProjects
import XPIF
import XSwiftPM

/// Resolves all Xcode package references as one SwiftPM graph.
struct XcodePackagePIFBuilder {
    let builder: XcodePIFBuilder
    /// The xtool project's root directory, whose derived data holds package checkouts by default.
    let rootDirectory: URL

    func build() async throws -> (projects: [XPIF.Project], sources: SourceMetadata) {
        guard !builder.packageReferences.isEmpty else { return ([], SourceMetadata()) }
        let references = builder.packageReferences
        let dependencies = try Self.dependencies(references: references)
        let rootPaths = Self.rootPaths(references)
        let swiftPMDirectory = builder.packageWorkspaceURL.appending(path: "xcshareddata/swiftpm")
        try FileManager.default.createDirectory(at: swiftPMDirectory, withIntermediateDirectories: true)
        let defaults = try await XcodePackageSDKDefaults.load()
        @Dependency(\.swiftPMPIFDumper) var dumper
        let dumped = try await dumper.dump(
            dependencies: dependencies,
            scratchDirectory: dumper.sourcePackagesDirectory
                ?? XToolProject.derivedDataDirectory(projectDirectory: rootDirectory).appending(path: "SourcePackages"),
            resolvedFile: swiftPMDirectory.appending(path: "Package.resolved"),
            configurationDirectory: swiftPMDirectory.appending(path: "configuration"),
            xcode: XcodePackageIntegration(
                rootPackagePaths: rootPaths,
                deviceFamilies: defaults.deviceFamilies,
                versionMaps: defaults.versionMaps
            )
        )
        let pif = dumped.container
        let allTargets = Dictionary(uniqueKeysWithValues: pif.workspace.projects.flatMap(\.targets).map { ($0.id, $0) })
        var pending = allTargets.values.compactMap { base -> XPIF.GUID? in
            guard case .target(let target) = base, target.id.value.hasPrefix("PACKAGE-PRODUCT:"),
                  ![.unitTest, .uiTest, .swiftpmTestRunner].contains(target.productType) else { return nil }
            return target.id
        }
        var reachable: Set<XPIF.GUID> = []
        while let id = pending.popLast() {
            guard reachable.insert(id).inserted, let target = allTargets[id] else { continue }
            pending += target.common.dependencies.map(\.targetId)
            if case .target(let target) = target, let dynamic = target.dynamicTargetVariantId { pending.append(dynamic) }
        }
        let projects = pif.workspace.projects.filter { $0.id != "AGGREGATE" }.map { project in
            var project = project
            // SwiftPM CLI includes test products; Xcode includes only the product dependency graph.
            project.targets.removeAll { !reachable.contains($0.id) }
            // Xcode emits a resource bundle before its first consuming module. The
            // SwiftPM CLI emits it afterwards; project target references keep their order.
            var emitted: Set<XPIF.GUID> = []
            project.targetSerializationOrder = (project.targetSerializationOrder ?? project.targets.map(\.id))
                .filter { reachable.contains($0) }.flatMap { id -> [XPIF.GUID] in
                    let resources = id.value.hasPrefix("PACKAGE-TARGET:") ? allTargets[id]?.common.dependencies.map(\.targetId)
                        .filter { $0.value.hasPrefix("PACKAGE-RESOURCE:") } ?? [] : []
                    return (resources + [id]).filter { emitted.insert($0).inserted }
                }
            return project
        }
        return (projects, dumped.sources)
    }

    private static func rootPaths(_ references: [XcodePIFBuilder.PackageReference]) -> Set<String> {
        Set(references.filter(\.isRoot).compactMap { reference -> String? in
            guard case .local(let package) = reference.package.location else { return nil }
            return URL(fileURLWithPath: package.path, relativeTo: reference.sourceRoot)
                .standardizedFileURL.resolvingSymlinksInPath().path
        })
    }

    static func dependencies(references: [XcodePIFBuilder.PackageReference]) throws -> [SwiftPMDependency] {
        var dependencies: [String: SwiftPMDependency] = [:]
        for reference in references {
            let identity: String
            let location: SwiftPMDependency.Location
            switch reference.package.location {
            case .local(let local):
                let sourceRoot = URL(filePath: reference.sourceRoot.path, directoryHint: .isDirectory)
                let url = URL(fileURLWithPath: local.path, relativeTo: sourceRoot)
                    .standardizedFileURL.resolvingSymlinksInPath()
                identity = url.lastPathComponent.lowercased()
                location = .local(path: url.path)
            case .remote(let remote):
                let component = (remote.repositoryURL as NSString).lastPathComponent
                identity = (component.hasSuffix(".git") ? String(component.dropLast(4)) : component).lowercased()
                guard let constraint = remote.versionConstraint else {
                    throw Console.Error("Swift package '\(remote.repositoryURL)' needs a version, branch, or revision requirement.")
                }
                location = .remote(url: remote.repositoryURL, requirement: requirement(constraint))
            }
            let dependency = SwiftPMDependency(location: location, traits: Set(reference.package.traits))
            if let existing = dependencies[identity], existing != dependency {
                throw Console.Error("Conflicting references for Swift package '\(identity)'.")
            }
            dependencies[identity] = dependency
        }
        return dependencies.sorted { $0.key < $1.key }.map(\.value)
    }

    static func requirement(_ constraint: XCSchema.SwiftPackageVersionConstraint) -> SwiftPMDependency.Requirement {
        switch constraint {
        case .revision(let value): .revision(value)
        case .branch(let value): .branch(value)
        case .version(let value): .exact(value)
        case .versionRange(let min, let max): .range(min, max)
        case .upToNextMinorVersion(let value): .upToNextMinor(from: value)
        case .upToNextMajorVersion(let value): .upToNextMajor(from: value)
        }
    }
}
