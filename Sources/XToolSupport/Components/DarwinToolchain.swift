import Foundation
import ArgumentParser
import Dependencies
import Subprocess
import XCLIUtils
import XKit // HTTPClient
import XUtils

/// Linux builds of the Darwin-targeting tools that ship with Xcode on macOS
/// (linker, archiver, Apple macros server, etc.)
struct DarwinToolchain: Sendable {
    // bump this when the installation logic changes
    static let epoch = 2

    // tag from https://github.com/xtool-org/darwin-tools-linux-llvm
    static let darwinToolsVersion = "1.4.0"
    // tag from https://github.com/xtool-org/OpenAppleMacros
    static let oamVersion = "1.5.0"

    // most EmulatedTools don't need this because we can intercept their invocation
    // at the SwiftBuild/llbuild level. but for some tools we need a physical path
    // on disk, which is where this comes in handy.
    // bump epoch when this changes
    static let toolsToEmulate = [
        "strip",
        "bitcode_strip",
    ]

    static func version(for arch: DarwinToolchainInstaller.Arch) -> String {
        "epoch=\(epoch),darwinTools=\(darwinToolsVersion),oam=\(oamVersion),arch=\(arch.rawValue)"
    }

    /// The version that this copy of xtool expects on this host.
    static var currentVersion: String {
        version(for: .host)
    }

    static var directory: URL {
        Components.directory.appending(path: "darwin-toolchain", directoryHint: .isDirectory)
    }

    static func versionFile(in root: URL) -> URL {
        root.appending(path: "xtool-version.txt", directoryHint: .notDirectory)
    }

    let root: URL
    let version: String

    var binDirectory: URL { root.appending(path: "bin", directoryHint: .isDirectory) }
    var pluginsDirectory: URL { root.appending(path: "plugins", directoryHint: .isDirectory) }
    var macrosServer: URL { binDirectory.appending(path: "OpenAppleMacrosServer", directoryHint: .notDirectory) }

    var isUpToDate: Bool { version == Self.currentVersion }

    init?(root: URL) {
        // the version file is written last, so it doubles as an installation marker
        guard let data = try? Data(contentsOf: Self.versionFile(in: root)) else { return nil }
        self.root = root
        self.version = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The installed toolchain, if any. It may be out of date.
    static func installed() -> DarwinToolchain? {
        DarwinToolchain(root: directory)
    }

    /// The installed toolchain, after installing or updating it if needed.
    static func current() async throws -> DarwinToolchain {
        if let installed = installed(), installed.isUpToDate {
            return installed
        }
        return try await installLatest(quiet: true)
    }

    /// Installs the toolchain that ships with xtool, replacing any existing one.
    ///
    /// Development builds don't include a toolchain, so they download it instead.
    @discardableResult
    static func installLatest(quiet: Bool = false) async throws -> DarwinToolchain {
        // nil iff this is a development build without a bundled toolchain
        let bundled = try usableBundled()
        if !quiet {
            if let existing = installed(), !existing.isUpToDate {
                d.out.print("Darwin toolchain is out of date. Updating...")
            } else {
                d.out.print("Installing Darwin toolchain...")
            }
        }
        let toolchain = if let bundled {
            try await bundled.install()
        } else {
            try await DarwinToolchainInstaller(arch: .host).install()
        }
        if !quiet {
            d.out.print("Installed Darwin toolchain")
        }
        return toolchain
    }

    /// The toolchain that ships with xtool, if any.
    ///
    /// Release builds for Linux (i.e. the AppImage) bundle a toolchain at
    /// `<Bundle.module>/darwin-toolchain`. Builds can't use it in place since the
    /// AppImage is mounted at a different path each time it runs, and the toolchain's
    /// path is part of every compile command. So instead, we install a copy of it.
    static func bundled() -> DarwinToolchain? {
        Bundle.module.url(forResource: "darwin-toolchain", withExtension: nil)
            .flatMap(DarwinToolchain.init(root:))
    }

    /// The bundled toolchain, if it's compatible with this copy of xtool.
    ///
    /// Release builds must ship a compatible toolchain, so this throws if they
    /// don't. Development builds don't bundle one, so this returns nil.
    static func usableBundled() throws -> DarwinToolchain? {
        let bundled = bundled()
        if let bundled, bundled.isUpToDate { return bundled }
        #if DEBUG
        return nil
        #else
        let problem = if let bundled {
            """
            includes an incompatible Darwin toolchain.
              Toolchain version: \(bundled.version)
              Required version:  \(currentVersion)
            """
        } else {
            "is missing its Darwin toolchain."
        }
        throw Console.Error("""
        This copy of xtool \(problem)
        Please reinstall xtool.
        """)
        #endif
    }

    /// Installs a copy of this toolchain at `destination`, replacing any existing toolchain there.
    @discardableResult
    func install(to destination: URL = DarwinToolchain.directory) async throws -> DarwinToolchain {
        let staging = try Components.prepareStagingDirectory(for: destination)
        defer { try? FileManager.default.removeItem(at: staging) }
        // cp -R would copy into staging if it already existed
        try FileManager.default.removeItem(at: staging)
        // don't preserve the owner/permissions of the read-only AppImage mount
        try await FileManager.default.copyItem(at: root, to: staging, preserveOwner: false)
        try Components.replace(destination, with: staging)
        return try DarwinToolchain(root: destination)
            .orThrow(Console.Error("Darwin toolchain installation failed"))
    }
}

// MARK: - Commands

struct DarwinToolchainCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "darwin-toolchain",
        abstract: "Manage the Darwin toolchain on Linux",
        // xtool manages the toolchain automatically, so most users won't need this
        shouldDisplay: false,
        subcommands: [
            DarwinToolchainInstallCommand.self,
            DarwinToolchainStatusCommand.self,
            DarwinToolchainExportCommand.self,
        ],
    )

    static let macOSMessage = "The Darwin toolchain is not needed on macOS: xtool uses Xcode's toolchain."
}

struct DarwinToolchainInstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install or update the Darwin toolchain",
    )

    @Flag(help: "Reinstall the toolchain even if it's already up to date")
    var force = false

    func run() async throws {
        #if os(macOS)
        d.out.print(DarwinToolchainCommand.macOSMessage)
        #else
        if !force, let installed = DarwinToolchain.installed(), installed.isUpToDate {
            d.out.print("Darwin toolchain is up to date.")
            return
        }
        try await DarwinToolchain.installLatest()
        #endif
    }
}

struct DarwinToolchainStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show whether the Darwin toolchain is installed",
    )

    func run() async throws {
        #if os(macOS)
        d.out.print(DarwinToolchainCommand.macOSMessage)
        #else
        guard let toolchain = DarwinToolchain.installed() else {
            d.out.print("Darwin toolchain status: not installed")
            return
        }
        d.out.print("""
        Darwin toolchain status: \(toolchain.isUpToDate ? "up to date" : "out of date")
        Path: \(toolchain.root.path)
        Version: \(toolchain.version)
        """)
        if !toolchain.isUpToDate {
            d.out.print("Latest version: \(DarwinToolchain.currentVersion)")
        }
        #endif
    }
}

struct DarwinToolchainExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Build a copy of the Darwin toolchain",
    )

    @Argument(
        help: "Directory to create the toolchain at. Must not already exist.",
        completion: .directory
    )
    var output: String

    @Option(help: "The architecture of the Linux machine that will use the toolchain.")
    var arch: DarwinToolchainInstaller.Arch = .host

    func run() async throws {
        let destination = URL(filePath: (output as NSString).expandingTildeInPath, directoryHint: .isDirectory)
        let toolchain = try await DarwinToolchain.export(arch: arch, to: destination)
        d.out.print("Exported Darwin toolchain (\(toolchain.version)) to \(toolchain.root.path)")
    }
}

extension DarwinToolchain {
    /// Builds a toolchain for `arch` at `destination`, which must not exist yet.
    @discardableResult
    static func export(arch: DarwinToolchainInstaller.Arch, to destination: URL) async throws -> DarwinToolchain {
        // don't replace whatever's there: it could be anything
        guard !destination.fileOrSymlinkExists else {
            throw Console.Error("Cannot export the Darwin toolchain: '\(destination.path)' already exists")
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try await DarwinToolchainInstaller(arch: arch, destination: destination).install()
    }
}

// MARK: - Installer

extension DarwinToolchainInstaller.Arch: ExpressibleByArgument {
    init?(argument: String) {
        switch argument {
        case "x86_64", "amd64": self = .x86_64
        case "aarch64", "arm64": self = .aarch64
        default: return nil
        }
    }

    static var allValueStrings: [String] { ["x86_64", "aarch64"] }
}

struct DarwinToolchainInstaller {
    enum Arch: String {
        case x86_64
        case aarch64

        static var host: Self {
            #if arch(arm64)
            .aarch64
            #elseif arch(x86_64)
            .x86_64
            #else
            #error("Unsupported host architecture")
            #endif
        }
    }

    var arch: Arch
    var destination: URL = DarwinToolchain.directory

    @discardableResult
    func install() async throws -> DarwinToolchain {
        let staging = try Components.prepareStagingDirectory(for: destination)
        defer { try? FileManager.default.removeItem(at: staging) }

        try await installTools(in: staging)
        try await installMacros(in: staging)
        try Data("\(DarwinToolchain.version(for: arch))\n".utf8)
            .write(to: DarwinToolchain.versionFile(in: staging))

        try Components.replace(destination, with: staging)
        return try DarwinToolchain(root: destination)
            .orThrow(Console.Error("Darwin toolchain installation failed"))
    }

    private func installTools(in root: URL) async throws {
        let url = URL(string: """
        https://github.com/xtool-org/darwin-tools-linux-llvm/releases/download/\
        v\(DarwinToolchain.darwinToolsVersion)/toolset-\(arch.rawValue).tar.gz
        """)!
        try await fetchTarball(
            url: url,
            destination: root,
            displayName: "Darwin tools",
            envOverride: "XTL_TOOLSET_TARBALL",
        )

        try ELFStack.raise(inDirectory: root.appending(path: "bin"))

        let emulatorURL = root.appending(path: "bin/xtool-emulate-tool")
        try Data("""
        #!/bin/sh
        exec "${XTL_LOOPBACK_PATH}" _emulate "$0" "$@"
        """.utf8).write(to: emulatorURL)
        // chmod +x
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: emulatorURL.path
        )

        for tool in DarwinToolchain.toolsToEmulate {
            try FileManager.default.createSymbolicLink(
                atPath: root.appending(path: "bin/\(tool)").path,
                withDestinationPath: "xtool-emulate-tool"
            )
        }
    }

    private func installMacros(in root: URL) async throws {
        let url = URL(string: """
        https://github.com/xtool-org/OpenAppleMacros/releases/download/\
        v\(DarwinToolchain.oamVersion)/OpenAppleMacrosServer-\(arch.rawValue).tar.gz
        """)!

        let tmpMacrosDir = root.appendingPathComponent("OpenAppleMacros")
        try await fetchTarball(
            url: url,
            destination: tmpMacrosDir,
            displayName: "OpenAppleMacros",
            envOverride: "XTL_OAM_TARBALL",
        )

        struct MacrosInfo: Decodable {
            var plugins: [String]
        }
        let macrosInfo = try JSONDecoder().decode(
            MacrosInfo.self,
            from: Data(contentsOf: tmpMacrosDir.appendingPathComponent("info.json"))
        )
        try FileManager.default.moveItem(
            at: tmpMacrosDir.appendingPathComponent("OpenAppleMacrosServer"),
            to: root.appendingPathComponent("bin/OpenAppleMacrosServer")
        )
        try FileManager.default.removeItem(at: tmpMacrosDir)

        let pluginsDir = root.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        // create a lib*.so file for each macro 'library' that we support.
        // the files are stubs (empty) because we just need them to convince swiftc that
        // yes we can handle said modules. the actual logic lives in the OpenAppleMacros
        // server.
        for library in macrosInfo.plugins {
            let target = pluginsDir.appendingPathComponent("lib\(library).so")
            try Data().write(to: target)
        }
    }

    private func fetchTarball(
        url: URL,
        destination directory: URL,
        displayName: String,
        envOverride: String? = nil,
    ) async throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        if let envOverride, let path = ProcessInfo.processInfo.environment[envOverride] {
            let source = URL(fileURLWithPath: path)
            if source.dirExists {
                d.out.print("[Copying \(displayName)] \(source.path)")
                try await Subprocess.run(
                    .name("cp"),
                    arguments: ["-RL", "\(source.path)/.", "."],
                    workingDirectory: FilePath(directory),
                    output: .discarded,
                    error: .discarded,
                )
                .checkSuccess()
                // later steps write into the copy
                try await Subprocess.run(
                    .name("chmod"),
                    arguments: ["-R", "u+w", "."],
                    workingDirectory: FilePath(directory),
                    output: .discarded,
                    error: .discarded,
                )
                .checkSuccess()
                return
            }

            d.out.print("[Extracting \(displayName)] \(source.path)")
            try await Subprocess.run(
                .name("tar"),
                arguments: ["xzf", source.path],
                workingDirectory: FilePath(directory),
                output: .discarded,
                error: .discarded,
            )
            .checkSuccess()
            return
        }

        @Dependency(\.httpClient) var httpClient
        let (response, body) = try await httpClient.send(HTTPRequest(url: url))
        guard response.status == 200, let body else {
            throw Console.Error("Could not fetch tarball at \(url)")
        }
        let length: Int64? = switch body.length {
        case .known(let known): known
        case .unknown: nil
        }

        defer { d.out.print() }
        try await Subprocess.run(
            .name("tar"),
            arguments: ["xzf", "-"],
            workingDirectory: FilePath(directory),
            input: .inputWriter,
            output: .discarded,
            error: .discarded,
        ) { execution in
            var totalWritten: Int64 = 0
            for try await chunk in body {
                var remaining = chunk
                while !remaining.isEmpty {
                    let written = try await execution.standardInputWriter.write(Array(remaining))
                    remaining = remaining.dropFirst(written)
                    totalWritten += Int64(written)

                    guard let length else { continue }
                    let progress = Int(Double(totalWritten) / Double(length) * 100)
                    d.out.print("\r[Downloading \(displayName)] \(progress)%", terminator: "", flush: true)
                }
            }
            try await execution.standardInputWriter.finish()
        }
        .checkSuccess()
    }
}

// The static musl tools ship with a zero PT_GNU_STACK size. ThinLTO workers in ld64.lld
// can overflow musl's default thread stack, so request the equivalent of -z stack-size=8388608.
enum ELFStack {
    private static let size: UInt64 = 8 << 20

    static func raise(inDirectory directory: URL) throws {
        let manager = FileManager.default
        for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            // Visit the multi-call llvm binary once, skipping all its symlinks.
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { continue }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            guard let offset = stackSizeOffset(in: data) else { continue }

            // Only the staging directory is modified. Temporarily add owner write permission if
            // the archive extracted a read-only executable (e.g. 0555) and restore it afterward.
            let originalMode = (attributes[.posixPermissions] as? NSNumber)?.intValue
            let needsWrite = originalMode.map { ($0 & 0o200) == 0 } ?? false
            if needsWrite, let originalMode {
                try manager.setAttributes([.posixPermissions: originalMode | 0o200], ofItemAtPath: url.path)
            }
            defer {
                if needsWrite, let originalMode {
                    try? manager.setAttributes([.posixPermissions: originalMode], ofItemAtPath: url.path)
                }
            }
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seek(toOffset: UInt64(offset))
            try file.write(contentsOf: withUnsafeBytes(of: size.littleEndian) { Data($0) })
        }
    }

    /// Locate p_memsz in an ELF64 little-endian program header table.
    private static func stackSizeOffset(in data: Data) -> Int? {
        func load<T: FixedWidthInteger>(_ offset: Int, as type: T.Type) -> T {
            data.withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
        }
        guard data.count >= 64, data.starts(with: [0x7f, 0x45, 0x4c, 0x46, 2, 1]) else { return nil }
        let table = load(32, as: UInt64.self)
        let stride = Int(load(54, as: UInt16.self))
        let count = Int(load(56, as: UInt16.self))
        guard table >= 64, table <= UInt64(data.count), stride >= 56,
              count <= (data.count - Int(table)) / stride else { return nil }

        var stack: Int?
        for index in 0..<count {
            let header = Int(table) + index * stride
            switch load(header, as: UInt32.self) {
            case 3: // PT_INTERP can follow PT_GNU_STACK. Leave glibc and unknown loaders alone.
                let start = load(header + 8, as: UInt64.self)
                let length = load(header + 32, as: UInt64.self)
                guard start <= UInt64(data.count), length <= UInt64(data.count) - start else { return nil }
                let bytes = data[Int(start)..<Int(start + length)]
                guard bytes.last == 0 else { return nil }
                let path = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                guard path.split(separator: "/").last?.hasPrefix("ld-musl-") == true else { return nil }
            case 0x6474_e551: // PT_GNU_STACK
                if load(header + 40, as: UInt64.self) < size {
                    stack = header + 40
                }
            default:
                continue
            }
        }
        return stack
    }
}
