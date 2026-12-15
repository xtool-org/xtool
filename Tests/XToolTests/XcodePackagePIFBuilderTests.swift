import XCLIUtils
import CustomDump
import Dependencies
import DependenciesTestSupport
import Foundation
import Subprocess
import SwiftBuild
import Testing
import XcodeProjects
import XPIF
import XSwiftPM
import XUtils
@testable import XcodePIFConversion
@testable import XToolSupport

struct XcodePackagePIFBuilderTests {
    // TODO: needs an installed Darwin SDK on Linux
    #if os(macOS)
    @Test(.requiresXcode, .dependencies { $0.out.write = { _, _, _ in } })
    func resolvesPackagesDiscoveredInSynchronizedFolders() async throws {
        let fixtures = fixtureURL("Projects")
        let project = try XcodeProject(url: fixtures.appending(path: "DiscoveredPackages.xcodeproj"))
        #expect(project.project.packages.isEmpty)
        let builder = try XcodePIFBuilder(project: project)
        #expect(builder.packageReferences.count == 1)
        let loaded = try #require(builder.projects.values.first)
        #expect(!loaded.references.contains { $0.url?.lastPathComponent == "Account.swift" })
        let temporary = try TemporaryDirectory(name: "DiscoveredPackages")
        let packages = try await XcodePackagePIFBuilder(builder: builder, rootDirectory: temporary.url).build().projects
        let workspace = try builder.build(packageProjects: packages)
        let account = try #require(packages.flatMap(\.targets).first { $0.common.name == "Account-product" })
        #expect(workspace.projects[0].targets[0].common.dependencies.contains { $0.targetId == account.id })

        // An explicit declaration retains its traits and is not duplicated by discovery.
        var declared = project
        declared.project.packages = [.init(location: .local(.init(path: "Modules/Account")), traits: ["Feature"])]
        let references = try XcodePIFBuilder(project: declared).packageReferences
        #expect(references.count == 1)
        #expect(references[0].package.traits == ["Feature"])
        #expect(references[0].isRoot)
    }
    #endif

    @Test(arguments: [
        (XCSchema.SwiftPackageVersionConstraint.revision("abc123"), SwiftPMDependency.Requirement.revision("abc123")),
        (.branch("feature/main"), .branch("feature/main")),
        (.version("1.2.3"), .exact("1.2.3")),
        (.versionRange(min: "1.0.0", max: "2.0.0"), .range("1.0.0", "2.0.0")),
        (.upToNextMinorVersion("1.2.3"), .upToNextMinor(from: "1.2.3")),
        (.upToNextMajorVersion("1.2.3"), .upToNextMajor(from: "1.2.3")),
    ])
    func dependencyRequirements(
        constraint: XCSchema.SwiftPackageVersionConstraint,
        expected: SwiftPMDependency.Requirement
    ) throws {
        let dependencies = try XcodePackagePIFBuilder.dependencies(references: [remote(constraint)])
        expectNoDifference(dependencies, [
            .init(location: .remote(url: "https://example.com/Library.git", requirement: expected), traits: []),
        ])
    }

    @Test func deduplicatesReferencesAndResolvesLocalPaths() throws {
        let root = URL(filePath: "/tmp/Projects", directoryHint: .isDirectory).resolvingSymlinksInPath()
        let first = XcodePIFBuilder.PackageReference(sourceRoot: root, package: .init(
            location: .local(.init(path: "Library")), traits: ["Z", "A"]
        ))
        let second = XcodePIFBuilder.PackageReference(sourceRoot: root.appending(path: "Nested"), package: .init(
            location: .local(.init(path: "../Library")), traits: ["A", "Z"]
        ))
        let dependencies = try XcodePackagePIFBuilder.dependencies(references: [first, second])
        expectNoDifference(dependencies, [
            .init(location: .local(path: root.appending(path: "Library").path), traits: ["A", "Z"]),
        ])
        let remote = remote(.version("1.2.3"))
        #expect(throws: Console.Error.self) { try XcodePackagePIFBuilder.dependencies(references: [first, remote]) }
        #expect(throws: Console.Error.self) {
            try XcodePackagePIFBuilder.dependencies(references: [remote, self.remote(.branch("main"))])
        }
        #expect(throws: Console.Error.self) { try XcodePackagePIFBuilder.dependencies(references: [self.remote(nil)]) }
    }

    // TODO: needs an installed Darwin SDK on Linux
    #if os(macOS)
    @Test(.requiresXcode, .dependencies { $0.out.write = { _, _, _ in } })
    func buildsAppWithPackageResourcesAndTransitiveTarget() async throws {
        let temporary = try TemporaryDirectory(name: "PackageBuild")
        let fixtures = fixtureURL("Projects")
        #if os(macOS)
        let triple = "arm64-apple-ios-simulator"
        #else
        let triple = "arm64-apple-ios"
        #endif
        let description = try await XToolProject.testXcode(fixtures.appending(path: "Packages.xcodeproj"))
            .load()
        let package = try #require(description.basePIF.workspace.projects.first { $0.id == "PACKAGE:localpackage" })
        #expect(package.targets.contains { $0.common.name == "Helper" })
        #expect(!package.targets.contains { $0.common.name.contains("Tests") })
        try await description.withConfiguredBuild(ConfiguredBuild.Parameters()) { build in
            try await build.withScope(.test(triple: triple)) { scoped in
                let guid = try scoped.applicationGUID()
                var request = scoped.buildRequest()
                request.configuredTargets = [SWBConfiguredTarget(guid: guid)]
                request.parameters.overrides.synthesized?.set(value: "NO", for: "CODE_SIGNING_ALLOWED")
                request.parameters.overrides.synthesized?.set(value: "NO", for: "COMPILER_INDEX_STORE_ENABLE")
                let derived = temporary.url.appending(path: "DerivedData")
                request.parameters.arenaInfo = SWBArenaInfo(
                    derivedDataPath: derived.path, buildProductsPath: derived.appending(path: "Products").path,
                    buildIntermediatesPath: derived.appending(path: "Intermediates").path, pchPath: derived.path,
                    indexRegularBuildProductsPath: nil, indexRegularBuildIntermediatesPath: nil,
                    indexPCHPath: derived.path, indexDataStoreFolderPath: nil, indexEnableDataStore: false
                )
                let manager = build.swiftBuildSession
                let output = URL(filePath: try await manager.session.evaluateMacroAsString(
                    "TARGET_BUILD_DIR", level: .target(guid),
                    buildParameters: request.parameters, overrides: nil
                ))
                let operation = try await manager.createBuildOperation(request: request)
                var errors: [String] = []
                for await event in try await operation.start() {
                    if case .diagnostic(let diagnostic) = event, diagnostic.kind == .error { errors.append(diagnostic.message) }
                }
                await operation.waitForCompletion()
                #expect(operation.state == .succeeded, "Build errors: \(errors)")
                #expect(FileManager.default.fileExists(atPath: output.appending(path: "App.app/App").path))
                let resource = output.appending(path: "App.app/LocalPackage_Library.bundle/Message.txt")
                expectNoDifference(try String(contentsOf: resource, encoding: .utf8), "Package fixture\n")
            }
        }
    }

    @Test(.requiresXcode, .dependencies { $0.out.write = { _, _, _ in } })
    func resolvesGitPackageAtRequestedVersion() async throws {
        let temporary = try TemporaryDirectory(name: "GitPackage")
        let fixtures = fixtureURL("Projects")
        let repository = temporary.url.appending(path: "RemoteLibrary")
        try FileManager.default.copyItem(at: fixtures.appending(path: "LocalPackage"), to: repository)
        for arguments in [
            ["init", "--initial-branch=main"], ["add", "."],
            ["-c", "user.name=Package Test", "-c", "user.email=package@example.com", "commit", "-m", "Fixture"],
            ["tag", "1.2.3"],
        ] {
            _ = try await Subprocess.run(
                .name("git"), arguments: .init(["-C", repository.path] + arguments),
                output: .discarded, error: .discarded
            ).checkSuccess()
        }
        var project = try XcodeProject(url: fixtures.appending(path: "Packages.xcodeproj"))
            .withURL(temporary.url.appending(path: "App.xcodeproj"))
        project.project.packages = [.init(location: .remote(.init(
            repositoryURL: repository.absoluteString, versionConstraint: .version("1.2.3")
        )), traits: [])]
        let builder = try XcodePIFBuilder(project: project)
        let packages = try await XcodePackagePIFBuilder(builder: builder, rootDirectory: temporary.url).build().projects
        let package = try #require(packages.first { $0.id == "PACKAGE:remotelibrary" })
        #expect(package.projectDir.contains("/checkouts/RemoteLibrary"))
        let product = try #require(package.targets.first { $0.common.name == "Library-product" })
        let workspace = try builder.build(packageProjects: packages)
        #expect(workspace.projects[0].targets[0].common.dependencies.contains { $0.targetId == product.id })
        #expect(FileManager.default.fileExists(atPath: URL(filePath: package.projectDir).appending(path: "Package.swift").path))
        // Like Xcode, the pin is recorded in the project itself.
        let resolved = try String(contentsOf: builder.packageWorkspaceURL.appending(
            path: "xcshareddata/swiftpm/Package.resolved"
        ), encoding: .utf8)
        #expect(resolved.contains("\"version\" : \"1.2.3\""))
    }
    #endif

    private func remote(_ constraint: XCSchema.SwiftPackageVersionConstraint?) -> XcodePIFBuilder.PackageReference {
        .init(sourceRoot: URL(filePath: "/tmp"), package: .init(location: .remote(.init(
            repositoryURL: "https://example.com/Library.git", versionConstraint: constraint
        )), traits: []))
    }
}
