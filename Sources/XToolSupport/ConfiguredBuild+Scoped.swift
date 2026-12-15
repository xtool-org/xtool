import XCLIUtils
import Dependencies
import Foundation
import SwiftBuild
import XPIF
import XUtils

extension ConfiguredBuild {
    /// A ``ConfiguredBuild`` restricted to the targets in a ``BuildScope``, as resolved against the
    /// snapshot that's loaded into its session.
    ///
    /// Obtain one with ``ConfiguredBuild/withScope(_:_:)``.
    struct Scoped: Sendable {
        let build: ConfiguredBuild
        let snapshot: ProjectSnapshot
        let scope: BuildScope
        /// The scope's targets, as resolved against ``snapshot``.
        let targets: BuildScope.ResolvedTargets
        /// The request that builds ``targets``.
        let request: SWBBuildRequest

        var parameters: ConfiguredBuild.Parameters { build.parameters }
        private var swiftBuildSession: SwiftBuildSession { build.swiftBuildSession }
        private var buildParameters: SWBBuildParameters { request.parameters }

        func applicationGUID() throws -> String {
            guard let application = targets.application else {
                throw Console.Error("The selected targets don't include an application.")
            }
            return application.value
        }

        /// The request that builds the scope's targets.
        func buildRequest() -> SWBBuildRequest {
            request
        }

        struct Product: Sendable {
            var name: String
            var bundleID: String
            var output: URL
        }

        // TODO: swb: use product info request
        func application() async throws -> Product {
            let guid = try applicationGUID()
            // PBX product references can have stale names. Resolve the actual output with Swift Build,
            // including configuration, SDK conditions, xcconfigs, and build setting expressions.
            let fullProductName = try await evaluate("FULL_PRODUCT_NAME", target: guid)
            let bundleID = try await evaluate("PRODUCT_BUNDLE_IDENTIFIER", target: guid)
            let targetBuildDirectory = try await evaluate("TARGET_BUILD_DIR", target: guid)
            return Product(
                name: fullProductName.withoutSuffix(".app"),
                bundleID: bundleID,
                output: URL(filePath: targetBuildDirectory).appending(path: fullProductName)
            )
        }

        func createBuildOperation() async throws -> SWBBuildOperation {
            let request = buildRequest()
            return try await withParameterDependencies {
                try await swiftBuildSession.createBuildOperation(request: request)
            }
        }

        struct SourceFile: Sendable {
            var path: String
            var language: SWBSourceLanguage?
            var target: SWBConfiguredTargetIdentifier
            /// The toolchain used to build `target`, if known.
            var toolchain: String?
        }

        /// The source files of every target in the main build.
        func sourceFiles() async throws -> [SourceFile] {
            let request = buildRequest()
            let buildDescription = try await retainedBuildDescription(request: request)
            do {
                let files = try await sourceFiles(buildDescription: buildDescription, request: request)
                await swiftBuildSession.session.releaseBuildDescription(id: buildDescription)
                return files
            } catch {
                await swiftBuildSession.session.releaseBuildDescription(id: buildDescription)
                throw error
            }
        }

        private func sourceFiles(
            buildDescription: SWBBuildDescriptionID,
            request: SWBBuildRequest
        ) async throws -> [SourceFile] {
            let targets = try await swiftBuildSession.session.configuredTargets(
                buildDescription: buildDescription,
                buildRequest: request
            )
            let toolchains = Dictionary(
                targets.map { ($0.identifier, $0.toolchain?.pathString) },
                uniquingKeysWith: { first, _ in first }
            )
            return try await swiftBuildSession.session.sources(
                of: targets.map(\.identifier),
                buildDescription: buildDescription,
                buildRequest: request
            ).flatMap { info in
                info.sourceFiles.map {
                    SourceFile(
                        path: $0.path.pathString,
                        language: $0.language,
                        target: info.configuredTarget,
                        toolchain: toolchains[info.configuredTarget] ?? nil
                    )
                }
            }
        }

        struct RecompileCommand: Sendable {
            /// The frontend invocation, starting with the frontend executable.
            var commandLine: [String]
            /// Where `commandLine` writes the object file.
            var objectFile: String
            /// The SDK and target triple to link `objectFile` against.
            var sdk: String
            var target: String
        }

        /// A frontend command that recompiles `file` in the context of its module in the main build.
        ///
        /// Requires `hotReloadable`.
        func recompileCommand(for file: SourceFile) async throws -> RecompileCommand {
            let guid = file.target.targetGUID.rawValue
            // XOJIT preview "thunks" are the original file compiled as the primary file of its module.
            let request = buildRequest()
            let infos = try await withParameterDependencies {
                try await swiftBuildSession.generatePreviewInfo(
                    request: request,
                    targetID: guid,
                    sourceFile: file.path,
                    thunkVariantSuffix: "xtool"
                )
            }
            guard let info = infos.first(where: { !$0.compileCommandLine.isEmpty }) else {
                throw Console.Error("Could not determine compile command for \(file.path)")
            }
            return RecompileCommand(
                commandLine: info.compileCommandLine,
                objectFile: info.thunkObjectFile,
                // CURRENT_ARCH is only set per-arch during task construction
                sdk: try await evaluate("SDKROOT", target: guid, overrides: ["CURRENT_ARCH": info.architecture]),
                // what the Swift compiler spec passes as -target
                target: try await evaluate(
                    "SWIFT_TARGET_TRIPLE", target: guid, overrides: ["CURRENT_ARCH": info.architecture]
                )
            )
        }

        private func retainedBuildDescription(request: SWBBuildRequest) async throws -> SWBBuildDescriptionID {
            // after a build, this is served from Swift Build's build description cache.
            // The caller must release the returned description.
            let operation = try await withParameterDependencies {
                try await swiftBuildSession.createRetainedBuildDescriptionOperation(request: request)
            }
            var id: SWBBuildDescriptionID?
            for await event in try await operation.start() {
                if case .reportBuildDescription(let info) = event {
                    id = SWBBuildDescriptionID(info.buildDescriptionID)
                }
            }
            await operation.waitForCompletion()
            guard operation.state == .succeeded, let id else {
                if let id { await swiftBuildSession.session.releaseBuildDescription(id: id) }
                throw Console.Error("Failed to compute build description")
            }
            return id
        }

        private func evaluate(_ macro: String, target guid: String, overrides: [String: String]? = nil) async throws -> String {
            try await swiftBuildSession.session.evaluateMacroAsString(
                macro, level: .target(guid),
                buildParameters: buildParameters,
                overrides: overrides,
            )
        }

        /// Swift Build calls back into the operation's delegate, e.g. to run emulated tools.
        private func withParameterDependencies<R>(_ operation: () async throws -> R) async throws -> R {
            try await withDependencies {
                $0.isHotReloadableBuild = parameters.hotReloadable
            } operation: {
                try await operation()
            }
        }
    }
}
