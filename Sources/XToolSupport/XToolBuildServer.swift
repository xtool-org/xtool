import XPIF
import Foundation
import Subprocess
import SwiftBuild
import BuildServerProtocol
import LanguageServerProtocol
import LanguageServerProtocolTransport
import ToolsProtocolsSwiftExtensions
import Dependencies
import XCLIUtils
import XInputTracking
import XUtils

// Based on SwiftPMBuildServer.swift in swift-package-manager.
// License: https://github.com/swiftlang/swift-package-manager/blob/main/LICENSE.txt

actor XToolBuildServer: QueueBasedMessageHandler {
    let messageHandlingHelper = QueueBasedMessageHandlerHelper(
        signpostLoggingCategory: "xtool-build-server-message-handling",
        createLoggingScope: false
    )
    let messageHandlingQueue = AsyncQueue<BuildServerMessageDependencyTracker>()

    private let connectionToUnderlyingBuildServer: LocalConnection
    private let connectionFromUnderlyingBuildServer: LocalConnection
    private let connectionToClient: any LanguageServerProtocol.Connection
    private var model: ProjectModel?
    /// The build server's own configured build: index preparation uses its own build arena.
    private var build: ConfiguredBuild?
    private var updatesTask: Task<Void, Never>?
    /// Serializes reloads, so that clients can wait for them with `WorkspaceWaitForBuildSystemUpdatesRequest`.
    private let reloadQueue = AsyncQueue<Serial>()
    /// File changes that haven't been processed yet.
    private var pendingChanges: [FileEvent] = []
    /// The generation of the snapshot that the underlying build server is using.
    private var appliedGeneration = 0
    private let triple: String
    private let scheme: String?
    private let exitHandler: @Sendable (Int) -> Void
    private var packageRoot: URL?
    private var headersByTargetGUID: [String: Set<URL>] = [:]
    private enum State {
        case awaitingInitialize, initializing, initialized, running, shutDown, failed, closed
    }
    private var state = State.awaitingInitialize

    init(
        triple: String,
        scheme: String? = nil,
        connectionToClient: any LanguageServerProtocol.Connection,
        exitHandler: @escaping @Sendable (Int) -> Void
    ) {
        self.triple = triple
        self.scheme = scheme
        self.exitHandler = exitHandler
        self.connectionToClient = connectionToClient
        self.connectionToUnderlyingBuildServer = LocalConnection(receiverName: "underlying-swift-build-server")
        self.connectionFromUnderlyingBuildServer = LocalConnection(receiverName: "xtool-build-server")
    }

    private func initialize(_ request: InitializeBuildRequest) async throws -> InitializeBuildResponse {
        guard state == .awaitingInitialize else {
            throw ResponseError.unknown("Build server has already been initialized")
        }
        guard let directory = request.rootUri.fileURL else {
            throw ResponseError.invalidParams("rootUri must be a file URI")
        }
        state = .initializing
        do {
            guard try await d.toolchain.swiftVersion.supportsSwiftBuild else {
                throw Console.Error("`xtool dev build-server` requires Swift 6.4 or later")
            }
            @Dependency(\.projectStore) var projectStore
            let model = try await projectStore.model(directory: directory)
            // subscribe first, so that we don't miss updates
            let updates = await model.updates()
            let build = try await model.makeConfiguredBuild(
                for: ConfiguredBuild.Parameters(arena: .index)
            )
            // The transport may have closed while the build was being configured.
            guard state == .initializing else {
                await build.close()
                throw CancellationError()
            }
            self.model = model
            self.build = build
            let snapshot = await build.snapshot
            // The build server covers every target, but still reject unknown schemes.
            let scope = BuildScope(targets: .all, configuration: .debug, triple: triple)
            if let scheme = scheme ?? snapshot.project.base.schema.scheme {
                var schemeScope = scope
                schemeScope.targets = .scheme(scheme)
                _ = try schemeScope.resolveTargets(in: snapshot)
            }
            use(snapshot)
            updatesTask = Task { [weak self] in
                for await update in updates {
                    await self?.received(update)
                }
            }
            let server = SWBBuildServer(
                session: build.swiftBuildSession.session,
                buildRequest: try await build.request(for: scope, targets: scope.resolveTargets(in: snapshot)),
                connectionToClient: connectionFromUnderlyingBuildServer,
                exitHandler: exitHandler
            )
            connectionToUnderlyingBuildServer.start(handler: server)
            connectionFromUnderlyingBuildServer.start(handler: BuildServerClient(connection: connectionToClient))
            var response = try await connectionToUnderlyingBuildServer.send(request)
            guard state == .initializing else { throw CancellationError() }
            response.displayName = "xtool Build Server"
            if var data = SourceKitInitializeBuildResponseData(fromLSPAny: response.data) {
                data.watchers = Self.watchers
                // Swift Build's defaults don't account for normal builds having index data that we can use
                let layout = ProjectLayout(project: directory)
                data.indexStorePath = layout.indexStore.path
                data.indexDatabasePath = layout.indexDatabase.path
                response.data = data.encodeToLSPAny()
            }
            state = .initialized
            return response
        } catch {
            if state == .initializing { state = .failed }
            throw error
        }
    }

    func close() async {
        guard state != .closed else { return }
        state = .closed
        connectionToUnderlyingBuildServer.close()
        connectionFromUnderlyingBuildServer.close()
        updatesTask?.cancel()
        updatesTask = nil
        await build?.close()
        build = nil
        model = nil
    }

    func handle(notification: some NotificationType) async {
        switch notification {
        case is OnBuildInitializedNotification:
            guard state == .initialized else { return }
            connectionToUnderlyingBuildServer.send(notification)
            state = .running
            // the project may have been reloaded before we started running
            reloadQueue.async { await self.applyLatestSnapshot() }
        case is OnBuildExitNotification:
            guard state != .closed else { return }
            state = .shutDown
            if packageRoot != nil {
                connectionToUnderlyingBuildServer.send(notification)
            } else {
                exitHandler(0)
            }
        case let notification as OnWatchedFilesDidChangeNotification:
            // The underlying build server only learns about changes via new PIFs.
            guard state == .running else { return }
            filesChanged(notification.changes)
        default:
            guard state == .running else { return }
            connectionToUnderlyingBuildServer.send(notification)
        }
    }

    func handle<Request: RequestType>(
        request: Request,
        id: RequestID,
        reply: @Sendable @escaping (Result<Request.Response, any Error>) -> Void
    ) async {
        let request = RequestAndReply(request, reply: reply)
        guard state == .running || request.params is InitializeBuildRequest else {
            await request.reply {
                throw ResponseError(code: .serverNotInitialized, message: "Build server is not running")
            }
            return
        }
        switch request {
        case let request as RequestAndReply<InitializeBuildRequest>:
            await request.reply { try await initialize(request.params) }
        case let request as RequestAndReply<BuildShutdownRequest>:
            await request.reply {
                let response = try await connectionToUnderlyingBuildServer.send(request.params)
                state = .shutDown
                return response
            }
        case let request as RequestAndReply<WorkspaceBuildTargetsRequest>:
            await request.reply {
                var response: WorkspaceBuildTargetsResponse
                do {
                    response = try await connectionToUnderlyingBuildServer.send(request.params)
                } catch {
                    logUnderlyingError(error)
                    response = WorkspaceBuildTargetsResponse(targets: [])
                }
                response.targets.append(BuildTarget(
                    id: .xtoolPackageManifest,
                    displayName: "Package Manifest",
                    tags: [.notBuildable],
                    languageIds: [.swift],
                    dependencies: []
                ))
                return response
            }
        case let request as RequestAndReply<BuildTargetSourcesRequest>:
            await request.reply { try await sources(request.params) }
        case let request as RequestAndReply<WorkspaceWaitForBuildSystemUpdatesRequest>:
            await request.reply {
                await reloadQueue.async {}.valuePropagatingCancellation
                return try await connectionToUnderlyingBuildServer.send(request.params)
            }
        case let request as RequestAndReply<BuildTargetPrepareRequest>:
            await request.reply {
                var params = request.params
                params.targets.removeAll { $0 == .xtoolPackageManifest }
                guard !params.targets.isEmpty else { return BuildTargetPrepareResponse() }
                return try await connectionToUnderlyingBuildServer.send(params)
            }
        case let request as RequestAndReply<TextDocumentSourceKitOptionsRequest>:
            await request.reply { try await sourceKitOptions(request.params) }
        default:
            await request.reply { try await connectionToUnderlyingBuildServer.send(request.params) }
        }
    }

    // MARK: Reloading

    /// Watched in addition to SourceKit-LSP's defaults.
    ///
    /// Any created or deleted file might change the project, e.g. by adding a source file to a
    /// target. ``ProjectModel`` filters out the ones that don't.
    static let watchers: [FileSystemWatcher] = [
        FileSystemWatcher(globPattern: "**/*", kind: [.create, .delete]),
    ] + [
        "**/Package.swift", "**/Package@swift-*.swift", "**/Package.resolved", "**/xtool.yml",
        "**/*.xcodeproj/project.pbxproj", "**/*.xcodeproj/project.xcproj",
        "**/*.xcworkspace/contents.xcworkspacedata", "**/*.xcconfig", "**/*.plist",
    ].map { FileSystemWatcher(globPattern: $0, kind: [.create, .change, .delete]) }

    private func filesChanged(_ changes: [FileEvent]) {
        let wasIdle = pendingChanges.isEmpty
        pendingChanges += changes
        // coalesce bursts of changes, e.g. from a git checkout
        guard wasIdle else { return }
        reloadQueue.async { await self.processPendingChanges() }
    }

    private func processPendingChanges() async {
        let changes = pendingChanges
        pendingChanges.removeAll()
        guard let model else { return }
        var xcconfigChanged = false
        let paths = changes.compactMap { change -> (path: String, kind: RecordedInputs.ChangeKind)? in
            guard let url = change.uri.fileURL else { return nil }
            let kind: RecordedInputs.ChangeKind
            switch change.type {
            case .created: kind = .created
            case .deleted: kind = .deleted
            default: kind = .changed
            }
            if url.pathExtension == "xcconfig" { xcconfigChanged = true }
            return (url.path, kind)
        }
        if await model.isAffected(by: paths), await model.isStale() {
            let taskID = TaskId(id: "xtool-reload-\(UUID().uuidString)")
            connectionToClient.send(TaskStartNotification(
                taskId: taskID,
                data: WorkDoneProgressTask(title: "xtool: Reloading project").encodeToLSPAny()
            ))
            let loaded = await model.refresh()
            let applied = await applyLatestSnapshot()
            connectionToClient.send(TaskFinishNotification(taskId: taskID, status: loaded && applied ? .ok : .error))
        } else if xcconfigChanged {
            // Swift Build reads xcconfigs itself, so they aren't part of the PIF.
            await regenerateBuildDescription()
        }
    }

    private func received(_ update: ProjectModel.Update) {
        switch update {
        case .loaded:
            // e.g. another command in the same process reloaded the project
            reloadQueue.async { await self.applyLatestSnapshot() }
        case .failed(let error):
            connectionToClient.send(OnBuildLogMessageNotification(
                type: .warning,
                message: "Failed to reload project: \(error)"
            ))
        }
    }

    /// Hands the latest snapshot of the project to the underlying build server.
    ///
    /// Returns `false` if that fails.
    @discardableResult
    private func applyLatestSnapshot() async -> Bool {
        guard state == .running, let model, let build,
              let snapshot = await model.lastSnapshot,
              snapshot.generation > appliedGeneration else { return true }
        do {
            try await build.update(to: snapshot)
        } catch {
            connectionToClient.send(OnBuildLogMessageNotification(
                type: .warning,
                message: "Failed to update build session: \(error)"
            ))
            return false
        }
        use(snapshot)
        return await regenerateBuildDescription()
    }

    private func use(_ snapshot: ProjectSnapshot) {
        appliedGeneration = snapshot.generation
        packageRoot = URL(filePath: snapshot.basePIF.workspace.path)
        headersByTargetGUID = snapshot.sources.headers
    }

    /// Asks the underlying build server to recompute its build description, and waits for it.
    ///
    /// Returns `false` if that fails.
    @discardableResult
    private func regenerateBuildDescription() async -> Bool {
        connectionToUnderlyingBuildServer.send(OnWatchedFilesDidChangeNotification(changes: [
            FileEvent(uri: SWBBuildServer.sessionPIFURI, type: .changed),
        ]))
        do {
            _ = try await connectionToUnderlyingBuildServer.send(WorkspaceWaitForBuildSystemUpdatesRequest())
            return true
        } catch {
            logUnderlyingError(error)
            return false
        }
    }

    // MARK: Requests

    private func sourceKitOptions(
        _ request: TextDocumentSourceKitOptionsRequest
    ) async throws -> TextDocumentSourceKitOptionsResponse? {
        if request.target == .xtoolPackageManifest {
            return try await manifestOptions(request)
        }
        if let guid = request.target.xtoolTargetGUID,
           let url = request.textDocument.uri.fileURL,
           headersByTargetGUID[guid]?.contains(where: {
               $0.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
           }) == true,
           let options = try await headerOptions(request) {
            return options
        }
        return try await connectionToUnderlyingBuildServer.send(request)
    }

    private func sources(_ request: BuildTargetSourcesRequest) async throws -> BuildTargetSourcesResponse {
        var params = request
        params.targets.removeAll { $0 == .xtoolPackageManifest }
        var response = BuildTargetSourcesResponse(items: [])
        if !params.targets.isEmpty {
            do {
                response = try await connectionToUnderlyingBuildServer.send(params)
            } catch {
                guard request.targets.contains(.xtoolPackageManifest) else { throw error }
                logUnderlyingError(error)
            }
        }
        for index in response.items.indices {
            guard let guid = response.items[index].target.xtoolTargetGUID else { continue }
            let existing = Set(response.items[index].sources.map(\.uri))
            for header in (headersByTargetGUID[guid] ?? []).sorted(by: { $0.path < $1.path }) {
                let uri = DocumentURI(header)
                guard !existing.contains(uri) else { continue }
                response.items[index].sources.append(SourceItem(
                    uri: uri,
                    kind: .file,
                    generated: false,
                    dataKind: .sourceKit,
                    data: SourceKitSourceItemData(kind: .header).encodeToLSPAny()
                ))
            }
        }
        if request.targets.contains(.xtoolPackageManifest) {
            guard let packageRoot else { throw ResponseError.unknown("Build server is not initialized") }
            let manifests = try FileManager.default.contentsOfDirectory(at: packageRoot, includingPropertiesForKeys: nil)
                .filter { Self.isManifest($0.lastPathComponent) }
                .sorted { $0.path < $1.path }
            response.items.append(SourcesItem(
                target: .xtoolPackageManifest,
                sources: manifests.map { SourceItem(uri: DocumentURI($0), kind: .file, generated: false) }
            ))
        }
        return response
    }

    private func logUnderlyingError(_ error: any Error) {
        connectionToClient.send(OnBuildLogMessageNotification(
            type: .warning,
            message: "Underlying SwiftBuild server reported an error: \(error)"
        ))
    }

    static func isManifest(_ name: String) -> Bool {
        name == "Package.swift" || name.wholeMatch(of: #/^Package@swift-\d+(?:\.\d+)?(?:\.\d+)?\.swift$/#) != nil
    }

    private func manifestOptions(
        _ request: TextDocumentSourceKitOptionsRequest
    ) async throws -> TextDocumentSourceKitOptionsResponse {
        guard let packageRoot, let url = request.textDocument.uri.fileURL,
              url.deletingLastPathComponent().resolvingSymlinksInPath().path == packageRoot.resolvingSymlinksInPath().path,
              Self.isManifest(url.lastPathComponent) else {
            throw ResponseError.unknown("Unknown package manifest: \(request.textDocument.uri)")
        }
        let contents = try String(contentsOf: url, encoding: .utf8)
        guard let version = contents.firstMatch(of: #/swift-tools-version:\s*(\d+)\.(\d+)(?:\.(\d+))?/#) else {
            throw ResponseError.unknown("Missing swift-tools-version in \(url.path)")
        }
        let major = Int(version.1) ?? 6
        let languageVersion = major >= 6 ? "6" : major == 5 ? "5" : (Int(version.2) ?? 0) < 2 ? "4" : "4.2"
        let toolsVersion = "\(version.1).\(version.2).\(version.3 ?? "0")"
        // Manifests run on the host, independently of the app's iOS SDK and triple.
        let modules = try await d.toolchain.runtimeResourcePath.appending("pm/ManifestAPI")
        var arguments = ["-swift-version", languageVersion, "-I", modules.string]
        #if os(macOS)
        let sdk = try await Subprocess.run(
            .path("/usr/bin/xcrun"),
            arguments: ["--sdk", "macosx", "--show-sdk-path"],
            output: .string(limit: .max)
        ).checkSuccess().standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        arguments += ["-sdk", sdk]
        #endif
        arguments += ["-package-description-version", toolsVersion, url.path]
        return TextDocumentSourceKitOptionsResponse(compilerArguments: arguments, workingDirectory: packageRoot.path)
    }

    private func headerOptions(
        _ request: TextDocumentSourceKitOptionsRequest
    ) async throws -> TextDocumentSourceKitOptionsResponse? {
        let response = try await connectionToUnderlyingBuildServer.send(BuildTargetSourcesRequest(targets: [request.target]))
        let source = response.items.flatMap(\.sources).first {
            guard $0.kind == .file else { return false }
            switch SourceKitSourceItemData(fromLSPAny: $0.data)?.language {
            case .c, .cpp, .objective_c, .objective_cpp: return true
            case nil: return ["c", "cc", "cp", "cpp", "cxx", "c++", "C", "m", "mm", "M"]
                    .contains($0.uri.fileURL?.pathExtension ?? "")
            default: return false
            }
        }
        guard let source, let sourceURL = source.uri.fileURL, let headerURL = request.textDocument.uri.fileURL else { return nil }
        let substitute = TextDocumentSourceKitOptionsRequest(
            textDocument: TextDocumentIdentifier(source.uri),
            target: request.target,
            language: request.language
        )
        guard var options = try await connectionToUnderlyingBuildServer.send(substitute),
              let index = options.compilerArguments.lastIndex(where: {
                  $0.hasSuffix(sourceURL.lastPathComponent) && sourceURL.path.hasSuffix($0)
              }) else { return nil }
        options.compilerArguments[index] = headerURL.path
        return options
    }
}

private extension BuildTargetIdentifier {
    static let xtoolPackageManifest = BuildTargetIdentifier(uri: URI(URL(string: "xtool://package-manifest")!))

    var xtoolTargetGUID: String? {
        URLComponents(url: uri.arbitrarySchemeURL, resolvingAgainstBaseURL: false)?
            .queryItems?.last { $0.name == "targetGUID" }?.value
    }
}

private actor BuildServerClient: QueueBasedMessageHandler {
    let messageHandlingHelper = QueueBasedMessageHandlerHelper(
        signpostLoggingCategory: "underlying-build-server-message-handling",
        createLoggingScope: false
    )
    let messageHandlingQueue = AsyncQueue<BuildServerMessageDependencyTracker>()
    let connection: any LanguageServerProtocol.Connection

    init(connection: any LanguageServerProtocol.Connection) {
        self.connection = connection
    }

    func handle(notification: some NotificationType) async {
        connection.send(notification)
    }

    func handle<Request: RequestType>(
        request: Request,
        id: RequestID,
        reply: @Sendable @escaping (Result<Request.Response, any Error>) -> Void
    ) async {
        await RequestAndReply(request, reply: reply).reply { throw ResponseError.methodNotFound(Request.method) }
    }
}
