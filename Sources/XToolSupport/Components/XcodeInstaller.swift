import XCLIUtils
import Foundation
import Dependencies
import libunxip
import Subprocess
import XUtils // System.File{Path,Descriptor}

/// Installs the `xcode` component from an Xcode.xip or Xcode.app.
struct XcodeInstaller {
    enum Input {
        case xip(URL)
        case app(URL)

        init(path: String) throws {
            let path = (path as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
                throw Console.Error("""
                Could not read file or directory at path '\(path)'.
                  See 'xtool help xcode install' for usage.
                """)
            }

            let url = URL(fileURLWithPath: path).standardizedFileURL

            if isDir.boolValue {
                self = .app(url)
                let devDir = url.appendingPathComponent("Contents/Developer")
                guard devDir.dirExists else {
                    throw Console.Error("""
                    The provided directory at '\(path)' does not appear to be a version of Xcode: \
                    could not read '\(devDir.path)'.
                    """)
                }
            } else {
                self = .xip(url)
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }

                let expectedMagic = "xar!".utf8
                let actualMagic = try handle.read(upToCount: expectedMagic.count) ?? Data()

                guard actualMagic.elementsEqual(expectedMagic) else {
                    throw Console.Error("""
                    The file at '\(path)' does not appear to be a valid XIP file.
                    """)
                }
            }
        }
    }

    enum Method: String, Sendable, CaseIterable {
        /// Copy (or extract) Xcode into the component directory.
        case copy
        /// Symlink the component to an existing Xcode.app.
        case symlink
        /// Hardlink the files of an existing Xcode.app into the component directory.
        case hardlink
    }

    let input: Input
    var method: Method = .copy
    /// Whether to only retain the parts of Xcode described by ``SlimXcode``.
    var slim = false
    var allPlatforms = false
    private let keepAllPlatforms = d.processEnvironment["XTL_ALL_PLATFORMS"] == "1"
    private var rules: [SlimXcode.Rule] {
        allPlatforms || keepAllPlatforms ? SlimXcode.allPlatformsRules : SlimXcode.rules
    }

    private static let expectedXcodeChildren = ["Info.plist", "version.plist", "Developer"]

    @discardableResult
    func install() async throws -> XcodeInstallation {
        let destination = XcodeInstallation.componentDirectory
        let staging = try Components.prepareStagingDirectory(for: destination)
        defer { try? FileManager.default.removeItem(at: staging) }

        try await makeApp(at: staging.appending(path: "Xcode.app", directoryHint: .isDirectory))

        // supersede any installation in a legacy location
        try XcodeInstallation.migrateLegacyInstallation()
        try Components.replace(destination, with: staging)

        return try XcodeInstallation.installedComponent()
            .orThrow(Console.Error("Xcode installation failed"))
    }

    /// Creates a copy of Xcode at `destination`, which must not exist yet.
    ///
    /// The copy is assembled in `<destination>.tmp`, and moved into place once complete.
    func export(to destination: URL) async throws {
        guard !destination.fileOrSymlinkExists else {
            throw Console.Error("'\(destination.path)' already exists")
        }
        let staging = try Components.prepareStagingDirectory(for: destination)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedApp = staging.appending(path: "Xcode.app", directoryHint: .isDirectory)
        try await makeApp(at: stagedApp)
        try FileManager.default.moveItem(at: stagedApp, to: destination)
    }

    /// Creates Xcode.app at `app`, which must not exist yet.
    private func makeApp(at app: URL) async throws {
        if case .app(let source) = input {
            // We can't add back files that a slim copy is missing, so it's only
            // usable if it's compatible with this version of xtool.
            try SlimXcode.checkCompatible(app: source, remedy: "Please use a full copy of Xcode instead.")
        }

        switch (input, method) {
        case (.xip(let xip), .copy):
            try await Self.extractXcode(fromXIP: xip, to: app)
            // we own this copy, so we can trim it
            try cleanUpXcode(app)
            if slim {
                d.out.print("[Trimming Xcode]")
                try Self.prune(app, path: [], rules: rules)
            }
        case (.xip, .symlink), (.xip, .hardlink):
            throw Console.Error("--\(method.rawValue) requires an Xcode.app, not an Xcode.xip.")
        case (.app, .symlink) where slim:
            throw Console.Error("--slim can't be combined with --symlink.")
        case (.app(let source), .copy):
            d.out.print("[Copying Xcode.app] This might take a minute...")
            try await transferExpectedChildren(from: source, to: app) { source, destination in
                try await FileManager.default.copyItem(at: source, to: destination, preserveOwner: false)
            }
        case (.app(let source), .hardlink):
            d.out.print("[Linking Xcode.app] This might take a minute...")
            try await transferExpectedChildren(from: source, to: app) { source, destination in
                try FileManager.default.linkItem(at: source, to: destination)
            }
        case (.app(let source), .symlink):
            try FileManager.default.createSymbolicLink(at: app, withDestinationURL: source)
        }
        try Task.checkCancellation()

        try Self.validate(developerDirectory: app.appending(path: "Contents/Developer"))
        if slim {
            try SlimXcode.writeMarker(app: app)
        }
    }

    /// Checks that the developer directory contains the SDKs we need, printing them.
    @discardableResult
    static func validate(developerDirectory dev: URL, quiet: Bool = false) throws -> [String] {
        func sdk(platform: String) throws -> String {
            let regex = try NSRegularExpression(pattern: #"^\#(platform)\d+\.\d+(?:\.\d+)?\.sdk$"#)
            let dir = dev.appendingPathComponent("Platforms/\(platform).platform/Developer/SDKs")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            guard let name = names.first(where: {
                regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil
                    && dir.appendingPathComponent($0).dirExists
            }) else {
                let unversioned = "\(platform).sdk"
                if XcodePackageSDKDefaults.optionalPlatforms.contains(platform),
                   names.contains(unversioned),
                   dir.appendingPathComponent(unversioned).dirExists {
                    return unversioned
                }
                throw Console.Error("Could not find the \(platform) SDK in '\(dev.path)'")
            }
            return name
        }

        let sdks = try XcodePackageSDKDefaults.requiredPlatforms.map(sdk(platform:))
            + XcodePackageSDKDefaults.optionalPlatforms.compactMap { try? sdk(platform: $0) }
        if !quiet {
            d.out.print(sdks.map { "- \($0)" }.joined(separator: "\n"))
        }
        return sdks
    }

    private func transferExpectedChildren(
        from source: URL,
        to destination: URL,
        transfer: (URL, URL) async throws -> Void
    ) async throws {
        let sourceContentsDir = source.appendingPathComponent("Contents")
        let destinationContentsDir = destination.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: destinationContentsDir, withIntermediateDirectories: true)
        for child in Self.expectedXcodeChildren {
            let sourceFile = sourceContentsDir.appendingPathComponent(child)
            guard FileManager.default.fileExists(atPath: sourceFile.path) else {
                throw Console.Error("""
                The provided directory at '\(source.path)' does not appear to be a known version of Xcode: \
                could not read '\(sourceFile.path)'
                """)
            }
            try await transferRetained(
                from: sourceFile,
                to: destinationContentsDir.appendingPathComponent(child),
                path: ["Contents", child],
                transfer: transfer
            )
        }
        // copies of slim copies are slim too
        let marker = sourceContentsDir.appendingPathComponent(SlimXcode.markerName)
        if marker.fileOrSymlinkExists {
            try await transfer(marker, destinationContentsDir.appendingPathComponent(SlimXcode.markerName))
        }
    }

    /// Transfers the parts of `source` that this installation retains to `destination`.
    ///
    /// - Parameter path: The path of `source` relative to Xcode.app.
    private func transferRetained(
        from source: URL,
        to destination: URL,
        path: [String],
        transfer: (URL, URL) async throws -> Void
    ) async throws {
        try Task.checkCancellation()
        switch slim ? SlimXcode.match(path, rules: rules) : .all {
        case .none:
            break
        case .all:
            try await transfer(source, destination)
        case .some:
            switch try Self.fileType(source) {
            case .typeSymbolicLink:
                // transfer methods differ in how they treat symlinks, so handle them ourselves.
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: source.path)
                try FileManager.default.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
            case .typeDirectory:
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                for child in children {
                    try await transferRetained(
                        from: child,
                        to: destination.appending(path: child.lastPathComponent),
                        path: path + [child.lastPathComponent],
                        transfer: transfer
                    )
                }
            default:
                try await transfer(source, destination)
            }
        }
    }

    /// Deletes the descendants of `url` that a slim installation doesn't retain.
    ///
    /// - Parameter path: The path of `url` relative to Xcode.app.
    /// - Important: ONLY call this if we own `url`, lest we delete files from the user's Xcode.
    static func prune(_ url: URL, path: [String], rules: [SlimXcode.Rule] = SlimXcode.rules) throws {
        let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        for child in children {
            try Task.checkCancellation()
            let childPath = path + [child.lastPathComponent]
            switch SlimXcode.match(childPath, rules: rules) {
            case .none:
                try FileManager.default.removeItem(at: child)
            case .all:
                break
            case .some:
                // don't follow symlinks: we don't own their destinations
                if try fileType(child) == .typeDirectory {
                    try prune(child, path: childPath, rules: rules)
                }
            }
        }
    }

    /// The type of the item at `url`, without following symlinks.
    private static func fileType(_ url: URL) throws -> FileAttributeType? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }

    /// Removes unneeded files from a copy of Xcode.app that's owned by xtool.
    ///
    /// - Important: ONLY call this if we own appDir, lest we delete files from the user's Xcode.
    private func cleanUpXcode(_ appDir: URL) throws {
        let contentsDir = appDir.appendingPathComponent("Contents")
        let contents = try FileManager.default.contentsOfDirectory(
            at: contentsDir,
            includingPropertiesForKeys: nil
        )
        let expectedChildren = Set(Self.expectedXcodeChildren)
        let missingChildren = expectedChildren.subtracting(contents.map(\.lastPathComponent))
        guard missingChildren.isEmpty else {
            let missing = missingChildren.sorted().joined(separator: ", ")
            throw Console.Error("Unrecognized xip layout: missing \(missing)")
        }
        for child in contents where !expectedChildren.contains(child.lastPathComponent) {
            try FileManager.default.removeItem(at: child)
        }
    }

    /// Extracts the app inside `xip` (e.g. Xcode.app or Xcode-beta.app) to `destination`.
    ///
    /// Extraction happens in `<destination>.tmp`, which is moved into place once complete.
    /// `destination` must not exist yet.
    static func extractXcode(fromXIP xip: URL, to destination: URL) async throws {
        guard !destination.fileOrSymlinkExists else {
            throw Console.Error("Cannot extract Xcode: '\(destination.path)' already exists")
        }
        let staging = destination.deletingLastPathComponent()
            .appending(path: "\(destination.lastPathComponent).tmp", directoryHint: .isDirectory)
        // possibly left over from an interrupted extraction
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        try await extractXIP(xip, into: staging)
        try Task.checkCancellation()

        let apps = try FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first else {
            throw Console.Error("Unrecognized xip layout (expected exactly one app, found \(apps.count))")
        }
        try FileManager.default.moveItem(at: app, to: destination)
    }

    private static func extractXIP(_ xip: URL, into outDir: URL) async throws {
        // unxip doesn't like cooperative cancellation atm so shield it.
        // if the user does a ^C during unxip, we'll just wait until extraction
        // is over before bailing
        try await Task {
            try await _extractXIP(xip, into: outDir)
        }.value
    }

    private static func _extractXIP(_ xip: URL, into outDir: URL) async throws {
        let fd = try FileDescriptor.open(xip.path, .readOnly)
        defer { try? fd.close() }

        let length = try fd.seek(offset: 0, from: .end)
        try fd.seek(offset: 0, from: .start)

        let outputFD = try FileDescriptor.open(outDir.path, .readOnly, options: .directory)
        defer { try? outputFD.close() }

        let inputStream = DataReader.data(readingFrom: fd.rawValue)

        let (observer, source) = inputStream.lockstepSplit()

        async let readTask: Void = {
            var read = 0
            for try await chunk in observer {
                read += chunk.count
                let progress = Int(Double(read) / Double(length) * 100)
                d.out.print("\r[Extracting XIP] \(progress)%", terminator: "", flush: true)
                if read == length { break }
            }
        }()

        let xipToChunks = XIP.transform(
            DataReader(data: source),
            options: nil
        )

        let chunksToFiles = Chunks.transform(
            xipToChunks,
            options: nil
        )

        let filesToDisk = Files.transform(
            chunksToFiles,
            options: .init(
                compress: false,
                dryRun: false,
                output: outputFD.rawValue
            )
        )

        for try await _ in filesToDisk {}
        _ = try await readTask

        d.out.print()
    }
}
