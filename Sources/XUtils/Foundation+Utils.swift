import Foundation
#if os(Linux)
import CXKit
import Glibc
#endif
#if canImport(Subprocess)
import Subprocess
#endif

extension Data {
    // AsyncBytes is Darwin-only :/

    package init(reading fileHandle: FileHandle) async throws {
        #if canImport(Darwin)
        self = try await fileHandle.bytes.reduce(into: Data()) { $0.append($1) }
        #else
        self = try fileHandle.readToEnd() ?? Data()
        #endif
    }

    package init(reading file: URL) async throws {
        #if canImport(Darwin)
        self = try await file.resourceBytes.reduce(into: Data()) { $0.append($1) }
        #else
        try self.init(contentsOf: file)
        #endif
    }
}

extension URL {
    /// Like `fileExists` but doesn't follow a symlink at this path.
    package var fileOrSymlinkExists: Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }
}

extension FileManager {
    /// Like `copyItem(at:to:)` but allows opting out of preserving the owner
    package func copyItem(
        at srcURL: URL,
        to dstURL: URL,
        preserveOwner: Bool,
    ) async throws {
        // why this is needed: https://github.com/xtool-org/xtool/issues/254

        #if canImport(Subprocess)
        if !preserveOwner {
            let environment = d.processEnvironment["PATH"].map {
                Environment.inherit.updating(["PATH": $0])
            } ?? .inherit
            #if os(Linux)
            let supportsReflink = await Self.cpSupportsReflink(in: environment)
            let arguments: Arguments = supportsReflink
                ? Arguments(["-R", "--reflink=auto", "--", srcURL.path, dstURL.path])
                : ["-R", srcURL.path, dstURL.path]
            #else
            let arguments: Arguments = ["-R", srcURL.path, dstURL.path]
            #endif
            let result = try await Subprocess.run(
                .name("cp"),
                arguments: arguments,
                environment: environment,
                output: .discarded,
                error: .string(limit: .max, encoding: UTF8.self),
            )
            do {
                try result.checkSuccess()
            } catch {
                d.out.print("Error copying \(srcURL.path) to \(dstURL.path): \(result.standardError)")
                throw error
            }
            return
        }
        #endif

        try self.copyItem(at: srcURL, to: dstURL)
    }

    /// Copies source to destination _nearly_ atomically.
    /// 
    /// We first perform an intermediate copy into `stagingDir`, then swap
    /// it with `destination`.
    /// 
    /// The operation has a strong-exception guarantee except if the final
    /// swap fails, in which case the destination may be left absent (but this
    /// is less likely than the copy failing).
    public func atomicallyCopyItem(
        at source: URL,
        to destination: URL,
        via stagingDir: URL,
    ) throws {
        let newStaged = stagingDir.appending(path: "new-\(destination.lastPathComponent)")
        let oldStaged = stagingDir.appending(path: "old-\(destination.lastPathComponent)")
        try? removeItem(at: stagingDir)
        try createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? removeItem(at: stagingDir) }
        try copyItemPreferringReflink(at: source, to: newStaged)
        do {
            try moveItem(at: destination, to: oldStaged)
        } catch CocoaError.fileNoSuchFile {
            // destination doesn't exist yet, that's fine
        }
        try moveItem(at: newStaged, to: destination)
    }

    /// Copies a regular file using a copy-on-write reflink on Linux when supported, falling
    /// back to `copyItem(at:to:)`.
    package func copyFilePreferringReflink(at source: URL, to destination: URL) throws {
        #if os(Linux)
        switch reflinkRegularFile(at: source, to: destination) {
        case .cloned:
            return
        case .destinationExists:
            throw CocoaError(.fileWriteFileExists)
        case .fallback:
            break
        }
        #endif
        try copyItem(at: source, to: destination)
    }

    private func copyItemPreferringReflink(at source: URL, to destination: URL) throws {
        #if os(Linux)
        switch reflinkRegularFile(at: source, to: destination) {
        case .cloned:
            return
        case .destinationExists:
            throw CocoaError(.fileWriteFileExists)
        case .fallback:
            break
        }
        if !destination.fileOrSymlinkExists {
            let flags = Self.cpSupportsReflinkSync() ? ["-a", "--reflink=auto", "--"] : ["-a"]
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/env")
            process.arguments = ["cp"] + flags + [source.path, destination.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil {
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    return
                }
                if destination.fileOrSymlinkExists {
                    try removeItem(at: destination)
                }
            }
        }
        #endif
        try copyItem(at: source, to: destination)
    }

    #if os(Linux)
    private enum ReflinkResult {
        case cloned
        case destinationExists
        case fallback
    }

    #if canImport(Subprocess)
    private static func cpSupportsReflink(in environment: Environment) async -> Bool {
        guard let result = try? await Subprocess.run(
            .name("cp"),
            arguments: ["--help"],
            environment: environment,
            output: .string(limit: 65_536, encoding: UTF8.self),
            error: .discarded,
        ) else {
            return false
        }
        return result.terminationStatus.isSuccess && result.standardOutput.contains("--reflink")
    }
    #endif

    private static func cpSupportsReflinkSync() -> Bool {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["cp", "--help"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        return String(decoding: data, as: UTF8.self).contains("--reflink")
    }

    private func reflinkRegularFile(at source: URL, to destination: URL) -> ReflinkResult {
        let srcFD = open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard srcFD >= 0 else { return .fallback }
        defer { _ = close(srcFD) }

        var info = stat()
        guard fstat(srcFD, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return .fallback }

        // Preserve rwx permission bits only; never copy setuid/setgid/sticky bits.
        let mode = info.st_mode & 0o777
        let dstFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        if dstFD < 0 {
            return errno == EEXIST ? .destinationExists : .fallback
        }

        let cloned = xtl_reflink_fd(dstFD, srcFD) == 0
        let modeOK = cloned && fchmod(dstFD, mode) == 0
        let closeOK = close(dstFD) == 0
        if cloned && modeOK && closeOK {
            return .cloned
        }
        _ = unlink(destination.path)
        return .fallback
    }
    #endif
}

package func stderrPrint(_ message: String, terminator: String = "\n") {
    try? FileHandle.standardError.write(contentsOf: Data("\(message)\(terminator)".utf8))
}
