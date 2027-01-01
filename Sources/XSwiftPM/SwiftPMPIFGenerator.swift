@_spi(SwiftPMInternal) internal import Basics
@preconcurrency internal import PackageGraph
internal import PackageLoading
internal import PackageModel
internal import SPMBuildCore
internal import SwiftBuildSupport
internal import TSCBasic
internal import struct TSCUtility.Version
internal import Workspace
import Dependencies
import Foundation
import XInputTracking
import XUtils

/// A package graph's PIF, and information about it that the PIF doesn't capture.
package struct GeneratedPIF: Sendable {
    package var pif: Data
    /// Header files, keyed by PIF target GUID.
    package var headers: [String: Set<String>]
    /// DocC catalogs, keyed by PIF target GUID.
    package var doccCatalogs: [String: Set<String>]
}

/// Resolves a package graph and generates its PIF using SwiftPM in-process.
///
/// This is equivalent to `swift package dump-pif --experimental-build-dylibs-as-frameworks`.
///
/// If there's an input recorder (`@Dependency(\.inputRecorder)`), this records the files in
/// local packages that the PIF depends on.
package struct SwiftPMPIFGenerator: Sendable {
    /// Stands in for the directory containing host tools (e.g. executables used by build tool plugins).
    ///
    /// Plugins receive absolute tool paths and embed them in their commands, but the real directory
    /// depends on the build arena, configuration, and host platform. Clients should replace this
    /// prefix with the actual location before building.
    package static let hostBuildProductsPlaceholder = "/__XTOOL_HOST_BUILD_PRODUCTS__"

    /// The `swift` executable of the toolchain used to compile manifests and plugins.
    package var swiftTool: URL
    /// The JSON output of `swiftTool -print-target-info`.
    package var targetInfo: Data
    package var disableSandbox: Bool

    package init(swiftTool: URL, targetInfo: Data, disableSandbox: Bool) {
        self.swiftTool = swiftTool
        self.targetInfo = targetInfo
        self.disableSandbox = disableSandbox
    }

    /// Returns the PIF for the package at `packagePath`.
    package func generatePIF(packagePath: URL) async throws -> GeneratedPIF {
        // like the SwiftPM CLI (which chdirs into the package), use the package's real path.
        let packageRoot = try Basics.resolveSymlinks(
            Basics.AbsolutePath(validating: packagePath.standardizedFileURL.path)
        )
        return try await generatePIF(
            rootInput: PackageGraphRootInput(packages: [packageRoot]),
            location: Workspace.Location(forRootPackage: packageRoot, fileSystem: Basics.localFileSystem)
        )
    }

    /// Returns the PIF for a graph of `dependencies`, without a root package.
    ///
    /// This is how Xcode resolves the package dependencies of a project or workspace.
    ///
    /// - Parameters:
    ///   - scratchDirectory: Where SwiftPM keeps its state, including checkouts. Checkout paths
    ///     appear in the PIF, so this should be stable across invocations.
    ///   - resolvedFile: The `Package.resolved` file to read and update.
    ///   - configurationDirectory: The directory containing local configuration, e.g. `mirrors.json`.
    ///   - xcode: Configures packages the way Xcode's package integration does.
    package func generatePIF(
        dependencies: [SwiftPMDependency],
        scratchDirectory: URL,
        resolvedFile: URL,
        configurationDirectory: URL,
        xcode: XcodePackageIntegration
    ) async throws -> GeneratedPIF {
        let fileSystem = Basics.localFileSystem
        let scratchDirectory = try Basics.AbsolutePath(validating: scratchDirectory.path)
        let location = try Workspace.Location(
            scratchDirectory: scratchDirectory,
            editsDirectory: scratchDirectory.appending("Packages"),
            resolvedVersionsFile: Basics.AbsolutePath(validating: resolvedFile.path),
            localConfigurationDirectory: Basics.AbsolutePath(validating: configurationDirectory.path),
            sharedConfigurationDirectory: fileSystem.swiftPMConfigurationDirectory,
            sharedSecurityDirectory: fileSystem.swiftPMSecurityDirectory,
            sharedCacheDirectory: fileSystem.swiftPMCacheDirectory
        )
        return try await generatePIF(
            rootInput: PackageGraphRootInput(packages: [], dependencies: dependencies.map { try $0.packageDependency() }),
            location: location,
            xcode: xcode
        )
    }

    private func generatePIF(
        rootInput: PackageGraphRootInput,
        location: Workspace.Location,
        xcode: XcodePackageIntegration? = nil
    ) async throws -> GeneratedPIF {
        let localFileSystem = Basics.localFileSystem
        try localFileSystem.createDirectory(location.scratchDirectory, recursive: true)
        let lock = try Self.lockScratchDirectory(location.scratchDirectory)
        defer { lock.unlock() }

        let scope = ObservabilitySystem { _, diagnostic in Self.report(diagnostic) }.topScope

        // xcrun passes an SDKROOT that messes with our sdk configuration
        var processEnvironment = d.rawProcessEnvironment.variables()
        processEnvironment["SDKROOT"] = nil
        let environment = Basics.Environment(processEnvironment)

        let toolchain = try UserToolchain(
            swiftSDK: SwiftSDK.hostSwiftSDK(
                Basics.AbsolutePath(validating: swiftTool.deletingLastPathComponent().path),
                environment: environment,
                observabilityScope: scope,
                fileSystem: localFileSystem
            ),
            environment: environment,
            // Otherwise SwiftPM blocks this thread while it asks the compiler. SWIFT_EXEC overrides
            // the compiler, so our info might not apply to it.
            customTargetInfo: processEnvironment["SWIFT_EXEC"] == nil ? JSON(data: targetInfo) : nil,
            observabilityScope: scope,
            fileSystem: localFileSystem
        )

        // Record into a separate recorder, so that we can drop files that don't belong to local packages.
        @Dependency(\.inputRecorder) var outerRecorder
        let recorder = outerRecorder.map { _ in InputRecorder() }
        let fileSystem: any Basics.FileSystem = recorder.map {
            RecordingFileSystem(base: localFileSystem, recorder: $0)
        } ?? localFileSystem

        let context = Context(
            fileSystem: fileSystem,
            environment: environment,
            location: location,
            scope: scope,
            toolchain: toolchain,
            disableSandbox: disableSandbox,
            xcode: xcode
        )

        var graph: ModulesGraph?
        defer {
            if let recorder {
                outerRecorder?.merge(Self.localInputs(
                    recorder.inputs, rootInput: rootInput, graph: graph, location: location
                ))
            }
        }

        // the workspace only holds a weak reference to its delegate
        let workspaceDelegate = WorkspaceOutputDelegate()
        let loadedGraph = try await context.makeWorkspace(delegate: workspaceDelegate).loadPackageGraph(
            rootInput: rootInput,
            observabilityScope: scope
        )
        withExtendedLifetime(workspaceDelegate) {}
        graph = loadedGraph
        try Self.checkErrors(scope, "Failed to load package graph.")

        let result = try await context.generatePIF(graph: loadedGraph)
        try Self.checkErrors(scope, "Failed to generate package PIF.")
        var headers: [String: Set<String>] = [:]
        var doccCatalogs: [String: Set<String>] = [:]
        for moduleOrProduct in result.accompanyingMetadata {
            guard let guid = moduleOrProduct.pifTarget?.id.value else { continue }
            if !moduleOrProduct.headerFiles.isEmpty {
                headers[guid, default: []].formUnion(moduleOrProduct.headerFiles.map(\.pathString))
            }
            if !moduleOrProduct.doccCatalogs.isEmpty {
                doccCatalogs[guid, default: []].formUnion(moduleOrProduct.doccCatalogs.map(\.pathString))
            }
        }
        return GeneratedPIF(pif: Data(result.pif.utf8), headers: headers, doccCatalogs: doccCatalogs)
    }

    /// The inputs that belong to local packages: the ones a user might edit.
    ///
    /// Remote packages only change when they're re-resolved, which changes the resolved file.
    /// But their checkouts can be deleted, so the inputs also record that they exist.
    private static func localInputs(
        _ inputs: RecordedInputs,
        rootInput: PackageGraphRootInput,
        graph: ModulesGraph?,
        location: Workspace.Location
    ) -> RecordedInputs {
        let packages = PackageLocations(rootInput: rootInput, graph: graph, location: location)
        let scratch = location.scratchDirectory
        let edits = location.editsDirectory
        func isDownloaded(_ path: Basics.AbsolutePath) -> Bool {
            path.isDescendantOfOrEqual(to: scratch) && !path.isDescendantOfOrEqual(to: edits)
        }
        let manifestFilter = PackageManifestFilter()
        // A local package that fails to load isn't in the graph, but fixing it should trigger a reload.
        // If it's missing altogether, SwiftPM only looks for its manifests.
        let manifests = (Array(inputs.contents.keys) + inputs.probes.keys)
            .compactMap { try? Basics.AbsolutePath(validating: $0) }
            .filter { manifestFilter.includes($0.basename) && !isDownloaded($0) }
        let roots = packages.roots.union(manifests.map(\.parentDirectory))
        var result = inputs.filter { pathString in
            guard let path = try? Basics.AbsolutePath(validating: pathString) else { return false }
            if path == location.resolvedVersionsFile { return true }
            if isDownloaded(path) { return false }
            return roots.contains { path.isDescendantOfOrEqual(to: $0) }
        }
        // SwiftPM lists the package root to find version-specific manifests. Unless a module lives
        // in the root, those are the only entries that matter.
        for root in roots where !packages.rootsWithModules.contains(root) {
            let listing = RecordedInputs.Listing(path: root.pathString, filter: .visible)
            guard let entries = result.listings.removeValue(forKey: listing) else { continue }
            let manifests = RecordedInputs.Listing(path: root.pathString, filter: manifestFilter)
            // not a subscript, which would drop the listing if the directory couldn't be listed (`nil`)
            result.listings.updateValue(entries.map { $0.filter(manifestFilter.includes) }, forKey: manifests)
        }
        for path in packages.downloads where result.probes[path.pathString] == nil {
            result.probes[path.pathString] = RecordedInputs.PathKind(path: path.pathString)
        }
        result.removeRedundantProbes()
        return result
    }

    /// Where the packages in a graph live.
    private struct PackageLocations {
        /// Local packages: the ones a user might edit.
        var roots: Set<Basics.AbsolutePath>
        /// Local packages with a module in their root directory.
        var rootsWithModules: Set<Basics.AbsolutePath> = []
        /// Downloaded files that the PIF refers to: remote package checkouts and binary artifacts.
        ///
        /// The resolved file pins their contents, but they can still be deleted (e.g. along with the
        /// scratch directory).
        var downloads: Set<Basics.AbsolutePath> = []

        init(rootInput: PackageGraphRootInput, graph: ModulesGraph?, location: Workspace.Location) {
            roots = Set(rootInput.packages)
            for dependency in rootInput.dependencies {
                if case .fileSystem(let settings) = dependency { roots.insert(settings.path) }
            }
            for package in graph?.packages ?? [] {
                for module in package.modules {
                    if let binary = module.underlying as? BinaryModule { downloads.insert(binary.artifactPath) }
                    if module.underlying.path == package.path { rootsWithModules.insert(package.path) }
                }
                switch package.manifest.packageKind {
                case .root, .fileSystem:
                    roots.insert(package.path)
                case .localSourceControl, .remoteSourceControl, .registry:
                    // edited packages are checked out into the edits directory
                    if package.path.isDescendantOfOrEqual(to: location.editsDirectory) {
                        roots.insert(package.path)
                    } else {
                        downloads.insert(package.path)
                    }
                }
            }
        }
    }

    /// Mirrors the configuration that the SwiftPM CLI (`SwiftCommandState`) uses by default.
    private struct Context {
        let fileSystem: any Basics.FileSystem
        let environment: Basics.Environment
        let location: Workspace.Location
        let scope: ObservabilityScope
        let toolchain: UserToolchain
        let disableSandbox: Bool
        let xcode: XcodePackageIntegration?

        var additionalFileRules: [FileRuleDescription] {
            FileRuleDescription.swiftBuildFileTypes(targetTriple: toolchain.targetTriple)
        }

        func makeWorkspace(delegate: any WorkspaceDelegate) throws -> Workspace {
            var configuration = WorkspaceConfiguration.default
            // like `swift package dump-pif`
            configuration.shouldCreateMultipleTestProducts = true
            configuration.additionalFileRules = additionalFileRules
            configuration.usePrebuilts = true

            let authorization = Workspace.Configuration.Authorization.default
            return try Workspace(
                fileSystem: fileSystem,
                environment: environment,
                location: location,
                authorizationProvider: authorization.makeAuthorizationProvider(
                    fileSystem: fileSystem,
                    observabilityScope: scope
                ),
                registryAuthorizationProvider: authorization.makeRegistryAuthorizationProvider(
                    fileSystem: fileSystem,
                    observabilityScope: scope
                ),
                configuration: configuration,
                initializationWarningHandler: { [scope] in scope.emit(warning: $0) },
                customHostToolchain: toolchain,
                customManifestLoader: ManifestLoader(
                    toolchain: toolchain,
                    isManifestSandboxEnabled: !disableSandbox,
                    cacheDir: location.sharedManifestsCacheDirectory,
                    pruneDependencies: configuration.pruneDependencies
                ),
                delegate: delegate
            )
        }

        /// Equivalent to `SwiftBuildSystem.generatePIF`, but with a placeholder for the host build products
        /// directory. This also avoids spinning up a Swift Build session just to compute that directory.
        func generatePIF(graph: ModulesGraph) async throws -> PIFGenerationResult {
            let pluginWorkingDirectory = location.pluginWorkingDirectory
            return try await PIFBuilder.generatePIF(
                buildParameters: buildParameters(),
                packageGraph: graph,
                fileSystem: fileSystem,
                observabilityScope: scope,
                preservePIFModelStructure: false,
                pluginScriptRunner: DefaultPluginScriptRunner(
                    fileSystem: fileSystem,
                    cacheDir: pluginWorkingDirectory.appending("cache"),
                    toolchain: toolchain,
                    enableSandbox: !disableSandbox
                ),
                disableSandbox: disableSandbox,
                pluginWorkingDirectory: pluginWorkingDirectory,
                pkgConfigDirectories: [],
                additionalFileRules: additionalFileRules,
                // Matches Xcode, which only imparts local rpaths to clients in the Debug configuration.
                addLocalRpaths: xcode == nil ? .always : .debugOnly,
                // SwiftBuildSystem enables this iff there's a single root package. Without a root package,
                // this has no effect.
                materializeStaticArchiveProductsForRootPackages: true,
                createDynamicVariantsForLibraryProducts: true,
                hostBuildProductsPath: Basics.AbsolutePath(validating: SwiftPMPIFGenerator.hostBuildProductsPlaceholder),
                hostTriple: toolchain.targetTriple,
                makeBuildDelegate: xcode.map { xcode in
                    { XcodePackagePIFBuilderDelegate(package: $0, xcode: xcode) }
                }
            )
        }

        private func buildParameters() throws -> BuildParameters {
            let triple = toolchain.targetTriple
            return try BuildParameters(
                destination: .target,
                dataPath: location.scratchDirectory.appending(
                    component: triple.platformBuildPathComponent(buildSystem: .swiftbuild)
                ),
                configuration: .debug,
                toolchain: toolchain,
                triple: triple,
                flags: BuildFlags(),
                buildSystemKind: .swiftbuild,
                // --experimental-build-dylibs-as-frameworks
                shouldCreateDylibForDynamicProducts: false,
                driverParameters: .init(
                    // all toolchains we support have `-package-name`
                    isPackageAccessModifierSupported: true
                )
            )
        }
    }

    private static func checkErrors(_ scope: ObservabilityScope, _ message: String) throws {
        // the diagnostics themselves have already been printed by `report`.
        if scope.errorsReported {
            throw Console.Error(message)
        }
    }

    private static func report(_ diagnostic: Basics.Diagnostic) {
        let label: String
        switch diagnostic.severity {
        case .error: label = "error"
        case .warning: label = "warning"
        case .info, .debug: return
        }
        var message = "\(label): "
        if let package = diagnostic.metadata?.packageIdentity {
            message += "'\(package)': "
        }
        message += diagnostic.message
        d.out.print(message, stream: .stderr)
    }

    private static func lockScratchDirectory(_ scratchDirectory: Basics.AbsolutePath) throws -> FileLock {
        let lock = try FileLock.prepareLock(fileToLock: scratchDirectory)
        let lockFile = scratchDirectory.appending(".lock").pathString
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        do {
            try lock.lock(type: .exclusive, blocking: false)
        } catch ProcessLockError.unableToAquireLock(let errno) where errno == EWOULDBLOCK {
            let lockingPID = try? String(contentsOfFile: lockFile, encoding: .utf8)
            let pidInfo = lockingPID.map { "(PID: \($0)) " } ?? ""
            d.out.print(
                """
                Another instance of xtool \(pidInfo)is already running using '\(scratchDirectory)', \
                waiting until that process has finished execution...
                """,
                stream: .stderr
            )
            try lock.lock(type: .exclusive, blocking: true)
        }
        try? pid.write(toFile: lockFile, atomically: true, encoding: .utf8)
        return lock
    }
}

/// Prints workspace progress the way the `swift package` CLI does.
private final class WorkspaceOutputDelegate: WorkspaceDelegate {
    private func log(_ message: String) {
        d.out.print(message, stream: .stderr)
    }

    func willFetchPackage(package: PackageIdentity, packageLocation: String?, fetchDetails: PackageFetchDetails) {
        log("Fetching \(packageLocation ?? package.description)\(fetchDetails.fromCache ? " from cache" : "")")
    }

    func didFetchPackage(
        package: PackageIdentity,
        packageLocation: String?,
        result: Result<PackageFetchDetails, Swift.Error>,
        duration: DispatchTimeInterval
    ) {
        guard case .success(let fetchDetails) = result else { return }
        log(
            "Fetched \(packageLocation ?? package.description)\(fetchDetails.fromCache ? " from cache" : "")"
                + " (\(duration.descriptionInSeconds))"
        )
    }

    func willUpdateRepository(package: PackageIdentity, repository url: String) {
        log("Updating \(url)")
    }

    func didUpdateRepository(package: PackageIdentity, repository url: String, duration: DispatchTimeInterval) {
        log("Updated \(url) (\(duration.descriptionInSeconds))")
    }

    func willCreateWorkingCopy(package: PackageIdentity, repository url: String, at path: Basics.AbsolutePath) {
        log("Creating working copy for \(url)")
    }

    func didCheckOut(
        package: PackageIdentity,
        repository url: String,
        revision: String,
        at path: Basics.AbsolutePath,
        duration: DispatchTimeInterval
    ) {
        log("Working copy of \(url) resolved at \(revision)")
    }

    func removing(package: PackageIdentity, packageLocation: String?) {
        log("Removing \(packageLocation ?? package.description)")
    }

    func willComputeVersion(package: PackageIdentity, location: String) {
        log("Computing version for \(location)")
    }

    func didComputeVersion(package: PackageIdentity, location: String, version: String, duration: DispatchTimeInterval) {
        log("Computed \(location) at \(version) (\(duration.descriptionInSeconds))")
    }

    func willDownloadBinaryArtifact(from url: String, fromCache: Bool) {
        log(fromCache ? "Fetching binary artifact \(url) from cache" : "Downloading binary artifact \(url)")
    }

    func didDownloadBinaryArtifact(
        from url: String,
        result: Result<(path: Basics.AbsolutePath, fromCache: Bool), Swift.Error>,
        duration: DispatchTimeInterval
    ) {
        guard case .success(let fetchDetails) = result else { return }
        log(
            fetchDetails.fromCache
                ? "Fetched \(url) from cache (\(duration.descriptionInSeconds))"
                : "Downloaded \(url) (\(duration.descriptionInSeconds))"
        )
    }

    func willDownloadPrebuilt(package: PackageIdentity, from url: String, fromCache: Bool) {
        log(fromCache ? "Fetching package prebuilt \(url) from cache" : "Downloading package prebuilt \(url)")
    }

    func didDownloadPrebuilt(
        package: PackageIdentity,
        from url: String,
        result: Result<(path: Basics.AbsolutePath, fromCache: Bool), Swift.Error>,
        duration: DispatchTimeInterval
    ) {
        guard case .success(let fetchDetails) = result else { return }
        log(
            fetchDetails.fromCache
                ? "Fetched \(url) from cache (\(duration.descriptionInSeconds))"
                : "Downloaded \(url) (\(duration.descriptionInSeconds))"
        )
    }

    // noop
    func willLoadManifest(
        packageIdentity: PackageIdentity,
        packagePath: Basics.AbsolutePath,
        url: String,
        version: Version?,
        packageKind: PackageReference.Kind
    ) {}
    // swiftlint:disable:next function_parameter_count
    func didLoadManifest(
        packageIdentity: PackageIdentity,
        packagePath: Basics.AbsolutePath,
        url: String,
        version: Version?,
        packageKind: PackageReference.Kind,
        manifest: Manifest?,
        diagnostics: [Basics.Diagnostic],
        duration: DispatchTimeInterval
    ) {}
    func willCompileManifest(packageIdentity: PackageIdentity, packageLocation: String) {}
    func didCompileManifest(packageIdentity: PackageIdentity, packageLocation: String, duration: DispatchTimeInterval) {}
    func willEvaluateManifest(packageIdentity: PackageIdentity, packageLocation: String) {}
    func didEvaluateManifest(packageIdentity: PackageIdentity, packageLocation: String, duration: DispatchTimeInterval) {}
    func fetchingPackage(package: PackageIdentity, packageLocation: String?, progress: Int64, total: Int64?) {}
    func dependenciesUpToDate() {}
    func didCreateWorkingCopy(
        package: PackageIdentity,
        repository url: String,
        at path: Basics.AbsolutePath,
        duration: DispatchTimeInterval
    ) {}
    func willCheckOut(package: PackageIdentity, repository url: String, revision: String, at path: Basics.AbsolutePath) {}
    func willResolveDependencies(reason: WorkspaceResolveReason) {}
    func resolvedFileChanged() {}
    func downloadingBinaryArtifact(from url: String, bytesDownloaded: Int64, totalBytesToDownload: Int64?) {}
    func didDownloadAllBinaryArtifacts() {}
    func downloadingPrebuilt(
        package: PackageIdentity,
        from url: String,
        bytesDownloaded: Int64,
        totalBytesToDownload: Int64?
    ) {}
    func didDownloadAllPrebuilts() {}
    func willUpdateDependencies() {}
    func didUpdateDependencies(duration: DispatchTimeInterval) {}
    func willResolveDependencies() {}
    func didResolveDependencies(duration: DispatchTimeInterval) {}
    func willLoadGraph() {}
    func didLoadGraph(duration: DispatchTimeInterval) {}
}
