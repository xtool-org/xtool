import XCLIUtils
import XUtils
import XPIF
import SwiftBuild
import Foundation
import Dependencies

/// A Swift Build session, on the process's shared service (see ``SwiftBuildServiceProvider``).
///
/// This knows nothing about xtool projects; see ``ConfiguredBuild`` for that.
actor SwiftBuildSession {
    nonisolated let session: SWBBuildServiceSession
    private let serviceProvider: SwiftBuildServiceProvider

    #if !os(macOS)
    nonisolated let darwinToolchain: DarwinToolchain
    nonisolated let xcode: XcodeInstallation
    #endif

    private var hasCalledClose = false

    init() async throws {
        #if !os(macOS)
        self.darwinToolchain = try await DarwinToolchain.current()
        self.xcode = try XcodeInstallation.selected().orThrow(Console.Error("""
        Xcode is not installed. Please download it from \(InstallXcodeOperation.link)
        and then install it with
          xtool xcode install <path to Xcode.xip or Xcode.app>
        """))
        let toolsetPath = darwinToolchain.binDirectory.path
        // swb looks here for tools first...
        setenv("__XCODE_BUILT_PRODUCTS_DIR_PATHS", toolsetPath, 1)
        // ...but also provide PATH as a fallback for nested tool invocations
        setenv("PATH", "\(toolsetPath):\(d.rawProcessEnvironment["PATH"] ?? "")", 1)
        setenv("XCODE_EXTRA_PLATFORM_FOLDERS", xcode.platformsDirectory.path, 1)
        if let executablePath = Bundle.main.executablePath {
            setenv("XTL_LOOPBACK_PATH", executablePath, 1)
        }
        #endif

        @Dependency(\.swiftBuildServiceProvider) var serviceProvider
        self.serviceProvider = serviceProvider
        let service = try await serviceProvider.acquire()
        do {
            self.session = try await Self.createSession(service: service)
        } catch {
            await serviceProvider.release()
            throw error
        }
    }

    private static func createSession(service: SWBBuildService) async throws -> SWBBuildServiceSession {
        Signposter.track("Creating build session")

        #if os(macOS)
        let (result, diagnostics) = await service.createSession(
            name: "xtool",
            developerPath: nil,
            resourceSearchPaths: [],
            cachePath: nil,
            inferiorProductsPath: nil,
            environment: nil,
        )
        #else
        let (result, diagnostics) = await service.createSession(
            name: "xtool",
            swiftToolchainPath: try await d.toolchain.toolchainRoot.string,
            resourceSearchPaths: [],
            cachePath: nil,
            inferiorProductsPath: nil,
            environment: nil,
        )
        #endif

        if !diagnostics.isEmpty {
            d.out.print("Diagnostics:")
            for diagnostic in diagnostics {
                d.out.print(diagnostic)
            }
        }
        return try result.get()
    }

    /// Must call this before deinit. Idempotent.
    func close() async {
        guard !hasCalledClose else { return }
        hasCalledClose = true

        do {
            try await session.close()
        } catch {
            d.out.print("Error closing build session: \(error)")
        }

        await serviceProvider.release()
    }

    /// Replaces the session's workspace with `container`.
    func load(pif container: XPIF.Container) async throws {
        let serialized = try container.data()
        let propertyList = try JSONSerialization.jsonObject(with: serialized, options: [])

        try await session.sendPIF(SWBPropertyListItem(unsafePropertyList: propertyList))

        try await session.setSystemInfo(.default())
        try await session.setUserInfo(.default)
        try await session.setUserPreferences(
            enableDebugActivityLogs: false,
            enableBuildDebugging: false,
            enableBuildSystemCaching: true,
            activityTextShorteningLevel: 3,
            usePerConfigurationBuildLocations: nil,
            // changed from default, allows delegation to our executeExternalTool()
            allowsExternalToolExecution: true,
        )
    }

    // Delegates are created per operation, so that they use the dependencies of the operation's
    // caller rather than those of whoever created the session.

    func createBuildOperation(request: SWBBuildRequest) async throws -> SWBBuildOperation {
        try await session.createBuildOperation(request: request, delegate: PlanningOperationDelegate())
    }

    /// Plans (but doesn't run) a build. The caller is responsible for releasing the
    /// resulting build description with `session.releaseBuildDescription(id:)`.
    func createRetainedBuildDescriptionOperation(request: SWBBuildRequest) async throws -> SWBBuildOperation {
        try await session.createBuildOperationForBuildDescriptionOnly(
            request: request,
            delegate: PlanningOperationDelegate(),
            retainBuildDescription: true,
        )
    }

    func generatePreviewInfo(
        request: SWBBuildRequest,
        targetID: String,
        sourceFile: String,
        thunkVariantSuffix: String
    ) async throws -> [SWBPreviewInfo] {
        try await session.generatePreviewInfo(
            for: request,
            targetID: targetID,
            sourceFile: sourceFile,
            thunkVariantSuffix: thunkVariantSuffix,
            delegate: PlanningOperationDelegate(),
        )
    }
}

private final class PlanningOperationDelegate: SWBPlanningOperationDelegate, SWBPreviewDelegate, Sendable {
    let dependencies = withEscapedDependencies(\.self)

    func provisioningTaskInputs(
        targetGUID: String,
        provisioningSourceData: SWBProvisioningTaskInputsSourceData
    ) async -> SWBProvisioningTaskInputs {
        // called on a GCD queue without task locals, so we need to explicitly propagate deps
        await dependencies.yield {
            await _provisioningTaskInputs(
                targetGUID: targetGUID,
                provisioningSourceData: provisioningSourceData
            )
        }
    }

    func _provisioningTaskInputs(
        targetGUID: String,
        provisioningSourceData: SWBProvisioningTaskInputsSourceData
    ) async -> SWBProvisioningTaskInputs {
        // swiftlint:disable:next line_length
        // based on https://github.com/swiftlang/swift-build/blob/02d98b1/Sources/SwiftBuild/ConsoleCommands/SWBServiceConsoleBuildCommand.swift#L491
        guard !provisioningSourceData.signingCertificateIdentifier.isEmpty else {
            return SWBProvisioningTaskInputs()
        }
        let entitlementsDestination = provisioningSourceData.entitlementsDestination
        let signedEntitlements = entitlementsDestination == "Signature"
            ? provisioningSourceData.productTypeEntitlements
                .merging(
                    provisioningSourceData.projectEntitlements ?? [:],
                    uniquingKeysWith: { _, new in new }
                )
            : [:]
        let simulatedEntitlements = entitlementsDestination == "__entitlements"
            ? provisioningSourceData.productTypeEntitlements
                .merging(
                    ["application-identifier": .plString(provisioningSourceData.bundleIdentifier)],
                    uniquingKeysWith: { _, new in new }
                )
                .merging(
                    provisioningSourceData.projectEntitlements ?? [:],
                    uniquingKeysWith: { _, new in new }
                )
            : [:]
        return SWBProvisioningTaskInputs(
            identityHash: "-",
            identityName: "-",
            signedEntitlements: signedEntitlements
                .merging(
                    provisioningSourceData.sdkRoot.contains("simulator")
                        ? ["com.apple.security.get-task-allow": .plBool(true)]
                        : [:],
                    uniquingKeysWith: { _, new in new }
                ),
            simulatedEntitlements: simulatedEntitlements,
        )
    }

    func executeExternalTool(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> SWBExternalToolResult {
        try await dependencies.yield {
            try await self._executeExternalTool(
                commandLine: commandLine,
                workingDirectory: workingDirectory,
                environment: environment
            )
        }
    }

    private func _executeExternalTool(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> SWBExternalToolResult {
        try await withDependencies {
            if let workingDirectory {
                $0.workingDirectory = URL(filePath: workingDirectory, directoryHint: .isDirectory)
            }
            // the tool's own invocation, not the command that started the build
            $0.rawCommandEnvironment = ProcessEnvironment(variables: environment)
        } operation: {
            try await d.emulatedTools.execute(commandLine: commandLine)
        }.swb
    }
}

extension EmulatedToolResult {
    fileprivate var swb: SWBExternalToolResult {
        switch self {
        case .deferred:
            .deferred
        case .result(let status, let stdout, let stderr):
            .result(status: status.swb, stdout: stdout, stderr: stderr)
        }
    }
}

extension EmulatedToolExitStatus {
    fileprivate var swb: SWBProcessExitStatus {
        switch self {
        case .exit(let code):
            .exit(code)
        case .uncaughtSignal(let signal):
            .uncaughtSignal(signal)
        }
    }
}
