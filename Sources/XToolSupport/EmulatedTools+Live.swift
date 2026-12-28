import ConcurrencyExtras
import Dependencies
import Foundation
import StringCatalogs
import Subprocess
import XCLIUtils
import XUtils

// MARK: - Tools

extension EmulatedTools: DependencyKey {
    package static let liveValue = EmulatedTools({
        var tools: [any EmulatedTool] = [
            SwiftCompilerTool(),
            MetalTool(),
        ]
        #if !os(macOS)
        tools += [
            LSRegisterTool(),
            EmbeddedBinaryValidationTool(),
            ObjcopyTool(mode: .strip),
            ObjcopyTool(mode: .bitcodeStrip),
            ChmodTool(),
            CodesignTool(),
            DerqTool(),
            AssetCatalogTool(),
            XCStringsTool(),
        ]
        #endif
        return tools
    }())
}

private struct LSRegisterTool: EmulatedTool {
    var name: String { "lsregister" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        .result(status: .exit(0), stdout: Data(), stderr: Data())
    }
}

private struct EmbeddedBinaryValidationTool: EmulatedTool {
    var name: String { "embeddedBinaryValidationUtility" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        .result(status: .exit(0), stdout: Data(), stderr: Data())
    }
}

struct ObjcopyTool: EmulatedTool {
    enum Mode {
        case strip
        case bitcodeStrip

        var name: String {
            switch self {
            case .strip: "strip"
            case .bitcodeStrip: "bitcode_strip"
            }
        }
    }

    let mode: Mode
    var name: String { mode.name }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        var arguments = commandLine.dropFirst().filter { $0 != "-no_atom_info" }
        let objcopyPath = try await Self.objcopy(environment: environment)
        // Keep Swift symbols (-T) with an older llvm-objcopy: before LLVM 23, it also removes
        // the ones that the indirect symbol table still uses, which corrupts the binary and
        // crashes the next strip (https://github.com/llvm/llvm-project/issues/228595).
        if mode == .strip, arguments.contains("-T"),
           await Self.llvmMajorVersion(objcopyPath, environment: environment).map({ $0 < 23 }) ?? true {
            arguments.removeAll { $0 == "-T" }
        }
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        let removesAtomInfo = mode == .strip && commandLine.contains("-no_atom_info")
        let keepsUndefined = arguments.contains("-U") || arguments.contains("--keep-undefined")
        let removesSwiftSymbols = mode == .strip && arguments.contains("-T") && !keepsUndefined
        if removesAtomInfo || removesSwiftSymbols,
           let copy = try Self.preparedCopy(arguments, workingDirectory: workingDirectory, transform: { data in
               // llvm-objcopy rejects LC_ATOM_INFO (which -no_atom_info removes).
               let withoutAtomInfo = removesAtomInfo ? MachOFile.withoutAtomInfo(data) : nil
               // strip -T also removes the Swift symbols that dyld imports by name, like cctools.
               let unreferenced = removesSwiftSymbols ? MachOFile.withSwiftImportsUnreferenced(withoutAtomInfo ?? data) : nil
               return unreferenced ?? withoutAtomInfo
           }) {
            arguments = copy.arguments
            temporary = copy.file
        }
        return try await Subprocess.run(
            .path(objcopyPath),
            arguments: Arguments(
                executablePathOverride: name,
                remainingValues: arguments,
            ),
            environment: Environment(environment),
            workingDirectory: workingDirectory.map { FilePath($0) },
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

extension ObjcopyTool {
    private struct VersionCacheKey: Hashable, Sendable {
        var path: String
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var modifiedSec: Int64
        var modifiedNsec: Int64
        var changedSec: Int64
        var changedNsec: Int64
    }

    private static let pathCache = LockIsolated<[String: (path: FilePath, earlier: [FilePath])]>([:])
    private static let versionCache = LockIsolated<[VersionCacheKey: Int?]>([:])

    // llvm-objcopy ships with the Swift toolchain, but the toolchain's bin directory
    // is not always on PATH (for example if only the swift binary is linked into it).
    private static func objcopy(environment: [String: String]) async throws -> FilePath {
        let name = "llvm-objcopy"
        let searchPath = environment["PATH"]
        if let searchPath, let cached = pathCache.value[searchPath],
           !cached.earlier.contains(where: { FileManager.default.isExecutableFile(atPath: $0.string) }),
           FileManager.default.isExecutableFile(atPath: cached.path.string),
           cached.path.string.withCString({ path in
               var info = stat()
               return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
           }) {
            return cached.path
        }
        if let path = try? await Executable.name(name).resolveExecutablePath(in: Environment(environment)) {
            if let searchPath {
                // Match Subprocess's absolute PATH entries. A new earlier tool must win.
                let earlier = searchPath.split(separator: ":")
                    .map { FilePath(String($0)) }
                    .filter(\.isAbsolute)
                    .map { $0.appending(name) }
                    .prefix { $0 != path }
                pathCache.withValue { $0[searchPath] = (path, Array(earlier)) }
            }
            return path
        }
        let toolchainBin = try await d.toolchain.runtimeResourcePath
            .removingLastComponent()
            .removingLastComponent()
            .appending("bin")
        let path = toolchainBin.appending(name)
        guard FileManager.default.isExecutableFile(atPath: path.string) else {
            throw Console.Error("Could not find \(name) in PATH or in \(toolchainBin)")
        }
        return path
    }

    // The major version in `llvm-objcopy --version` ("LLVM version 23.1.5"), or nil if it
    // does not run or prints no version.
    private static func llvmMajorVersion(_ objcopy: FilePath, environment: [String: String]) async -> Int? {
        let cacheKey = versionCacheKey(for: objcopy)
        if let cacheKey, let cached = versionCache.value[cacheKey] {
            return cached
        }
        guard let result = try? await Subprocess.run(
            .path(objcopy),
            arguments: ["--version"],
            environment: Environment(environment),
            output: .string(limit: 4096),
            error: .discarded,
        ), result.terminationStatus.isSuccess else { return nil }
        let words = result.standardOutput.split(whereSeparator: \.isWhitespace)
        let version: Int?
        if let index = words.indices.first(where: { $0 > 0 && words[$0 - 1] == "LLVM" && words[$0] == "version" }),
           index + 1 < words.count {
            version = words[index + 1].split(separator: ".").first.flatMap { Int($0) }
        } else {
            version = nil
        }
        if let cacheKey, !Task.isCancelled {
            versionCache.withValue { $0[cacheKey] = version }
        }
        return version
    }

    private static func versionCacheKey(for objcopy: FilePath) -> VersionCacheKey? {
        let resolved = URL(filePath: objcopy.string).resolvingSymlinksInPath().path
        var info = stat()
        guard resolved.withCString({ stat($0, &info) == 0 }) else { return nil }
        #if os(Linux)
        let modifiedSec = Int64(info.st_mtim.tv_sec)
        let modifiedNsec = Int64(info.st_mtim.tv_nsec)
        let changedSec = Int64(info.st_ctim.tv_sec)
        let changedNsec = Int64(info.st_ctim.tv_nsec)
        #else
        let modifiedSec = Int64(info.st_mtimespec.tv_sec)
        let modifiedNsec = Int64(info.st_mtimespec.tv_nsec)
        let changedSec = Int64(info.st_ctimespec.tv_sec)
        let changedNsec = Int64(info.st_ctimespec.tv_nsec)
        #endif
        return VersionCacheKey(
            path: resolved,
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modifiedSec: modifiedSec,
            modifiedNsec: modifiedNsec,
            changedSec: changedSec,
            changedNsec: changedNsec
        )
    }

    // SwiftBuild strips with `strip <options> -no_atom_info <input> [-o <output>]`. Writes
    // `transform` of the input next to the output and returns the arguments that strip that
    // copy into the output. Nil if `transform` returns nil or for any other invocation or
    // file, which goes to llvm-objcopy as before.
    private static func preparedCopy(
        _ arguments: [String],
        workingDirectory: String?,
        transform: (Data) -> Data?
    ) throws -> (arguments: [String], file: URL)? {
        guard let operands = stripOperands(arguments) else { return nil }
        let (inputIndex, outputIndex) = operands
        let base = workingDirectory.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let input = URL(filePath: arguments[inputIndex], relativeTo: base).standardizedFileURL
        let output = outputIndex.map { URL(filePath: arguments[$0], relativeTo: base).standardizedFileURL } ?? input
        guard let data = try? Data(contentsOf: input, options: .alwaysMapped),
              let copy = transform(data)
        else { return nil }
        let file = output.deletingLastPathComponent()
            .appending(path: ".\(output.lastPathComponent).\(UUID().uuidString)")
        do {
            try copy.write(to: file)
            // llvm-objcopy gives a new output the permissions of its input.
            if let permissions = try FileManager.default.attributesOfItem(atPath: input.path)[.posixPermissions] {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        var result = arguments
        result[inputIndex] = file.path
        // Insert -o before any `--` end-of-options marker so llvm-objcopy parses it as an option.
        if outputIndex == nil { result.insert(contentsOf: ["-o", input.path], at: 0) }
        return (result, file)
    }

    private static func stripOperands(_ arguments: [String]) -> (input: Int, output: Int?)? {
        let optionsWithValue: Set<String> = ["-o", "-R", "-arch", "-K", "-N"]
        var inputIndex: Int?
        var outputIndex: Int?
        var afterDoubleDash = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if !afterDoubleDash && argument == "--" {
                afterDoubleDash = true
                index += 1
            } else if !afterDoubleDash && optionsWithValue.contains(argument) {
                if argument == "-o" { outputIndex = index + 1 }
                index += 2
            } else {
                if afterDoubleDash || !argument.hasPrefix("-") {
                    guard inputIndex == nil else { return nil }
                    inputIndex = index
                }
                index += 1
            }
        }
        guard let inputIndex, (outputIndex ?? 0) < arguments.count else { return nil }
        return (inputIndex, outputIndex)
    }
}

private enum MachOFile {
    private static let fatMagic: UInt32 = 0xcafe_babe
    private static let fatMagic64: UInt32 = 0xcafe_babf
    private static let magic: UInt32 = 0xfeed_face
    private static let magic64: UInt32 = 0xfeed_facf
    private static let atomInfoCommand: UInt32 = 0x36
    private static let segment64Command: UInt32 = 0x19
    private static let symtabCommand: UInt32 = 0x2
    private static let dysymtabCommand: UInt32 = 0xb
    private static let dyldInfoCommands: Set<UInt32> = [0x22, 0x8000_0022, 0x8000_0034] // info, info only, chained fixups
    private static let mhDyldLink: UInt32 = 0x4
    private static let referencedDynamically: UInt16 = 0x10
    private static let indirectSymbolLocalAbsolute: UInt32 = 0xc000_0000

    private struct LoadCommand {
        var offset: Int
        var command: UInt32
        var size: Int
    }

    private struct Slice {
        var start: Int
        var end: Int
        var commandsStart: Int
        var commandsSize: Int
        var commands: [LoadCommand]
    }

    /// A copy of `data` without its `LC_ATOM_INFO` load commands, or nil if `data` is not
    /// a Mach-O file (or a fat file of them) or has none. The atom info itself stays in
    /// `__LINKEDIT` with nothing pointing to it; llvm-objcopy lays out `__LINKEDIT` again
    /// from the load commands it knows, which leaves it out.
    static func withoutAtomInfo(_ data: Data) -> Data? {
        let found = data.withUnsafeBytes { bytes in
            slices(bytes)?.filter { $0.commands.contains { $0.command == atomInfoCommand } }
        }
        guard let found, !found.isEmpty else { return nil }
        var copy = Data(data)
        copy.withUnsafeMutableBytes { bytes in
            for slice in found {
                let kept = slice.commands.filter { $0.command != atomInfoCommand }
                let removedSize = slice.commands.reduce(0) { $0 + ($1.command == atomInfoCommand ? $1.size : 0) }
                var commands = [UInt8]()
                for command in kept {
                    commands += bytes[command.offset..<(command.offset + command.size)]
                }
                for (index, byte) in commands.enumerated() {
                    bytes[slice.commandsStart + index] = byte
                }
                for index in (slice.commandsStart + commands.count)..<(slice.commandsStart + slice.commandsSize) {
                    bytes[index] = 0
                }
                bytes.storeBytes(of: UInt32(kept.count).littleEndian, toByteOffset: slice.start + 16, as: UInt32.self)
                bytes.storeBytes(
                    of: UInt32(slice.commandsSize - removedSize).littleEndian,
                    toByteOffset: slice.start + 20,
                    as: UInt32.self
                )
            }
        }
        return copy
    }

    /// A copy of `data` in which the indirect symbol table entries of undefined Swift symbols
    /// are `INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS`, or nil if there are none. cctools
    /// strip -T does this for binaries that dyld binds by name (dyld info or chained fixups),
    /// so the imported Swift symbols leave the symbol table too; llvm-objcopy keeps every symbol
    /// that the indirect symbol table uses. Only 64-bit slices change.
    static func withSwiftImportsUnreferenced(_ data: Data) -> Data? {
        var copy = Data(data)
        let changed = copy.withUnsafeMutableBytes { bytes -> Bool in
            let view = UnsafeRawBufferPointer(bytes)
            guard let slices = slices(view) else { return false }
            var changed = false
            for slice in slices where read(UInt32.self, view, at: slice.start) == magic64 {
                // Mirror LLVM 23 MachOObjcopy::updateAndRemoveSymbols: only strip Swift symbols when
                // MH_DYLDLINK is set and __objc_imageinfo declares a non-zero Swift ABI version.
                guard let flags = read(UInt32.self, view, at: slice.start + 24), flags & mhDyldLink != 0,
                      hasNonZeroSwiftVersion(in: slice, bytes: view),
                      slice.commands.contains(where: { dyldInfoCommands.contains($0.command) }),
                      let symtab = slice.commands.first(where: { $0.command == symtabCommand }), symtab.size >= 24,
                      let dysymtab = slice.commands.first(where: { $0.command == dysymtabCommand }), dysymtab.size >= 64,
                      let symbolOffset = read(UInt32.self, view, at: symtab.offset + 8),
                      let symbolCount = read(UInt32.self, view, at: symtab.offset + 12),
                      let stringOffset = read(UInt32.self, view, at: symtab.offset + 16),
                      let stringSize = read(UInt32.self, view, at: symtab.offset + 20),
                      let indirectOffset = read(UInt32.self, view, at: dysymtab.offset + 56),
                      let indirectCount = read(UInt32.self, view, at: dysymtab.offset + 60)
                else { continue }
                let symbols = slice.start + Int(symbolOffset)
                let strings = slice.start + Int(stringOffset)
                let stringsEnd = strings + Int(stringSize)
                let indirect = slice.start + Int(indirectOffset)
                guard symbols + Int(symbolCount) * 16 <= slice.end, stringsEnd <= slice.end,
                      indirect + Int(indirectCount) * 4 <= slice.end
                else { continue }
                for entry in 0..<Int(indirectCount) {
                    let entryOffset = indirect + entry * 4
                    guard let index = read(UInt32.self, view, at: entryOffset),
                          index & indirectSymbolLocalAbsolute == 0, index < symbolCount
                    else { continue }
                    let symbol = symbols + Int(index) * 16
                    // nlist_64: n_strx, n_type, n_sect, n_desc. Undefined (N_UNDF), external (N_EXT),
                    // not a stab, and not REFERENCED_DYNAMICALLY.
                    guard let nameOffset = read(UInt32.self, view, at: symbol),
                          let type = read(UInt8.self, view, at: symbol + 4),
                          let desc = read(UInt16.self, view, at: symbol + 6),
                          type & 0xee == 0, type & 0x01 != 0, desc & referencedDynamically == 0
                    else { continue }
                    let name = strings + Int(nameOffset)
                    guard name + 3 <= stringsEnd,
                          view[name] == UInt8(ascii: "_"), view[name + 1] == UInt8(ascii: "$"),
                          view[name + 2] == UInt8(ascii: "s") || view[name + 2] == UInt8(ascii: "S")
                    else { continue }
                    bytes.storeBytes(of: indirectSymbolLocalAbsolute.littleEndian, toByteOffset: entryOffset, as: UInt32.self)
                    changed = true
                }
            }
            return changed
        }
        return changed ? copy : nil
    }

    /// True when the 64-bit slice contains an `__objc_imageinfo` section with a non-zero
    /// Swift ABI version (`(flags >> 8) & 0xff != 0`), matching LLVM's `Obj.SwiftVersion`.
    private static func hasNonZeroSwiftVersion(in slice: Slice, bytes: UnsafeRawBufferPointer) -> Bool {
        let imageInfoName = Array("__objc_imageinfo".utf8)
        for command in slice.commands where command.command == segment64Command && command.size >= 72 {
            guard let sectionCount = read(UInt32.self, bytes, at: command.offset + 64) else { continue }
            let sectionsStart = command.offset + 72
            let sectionsEnd = command.offset + command.size
            guard Int(sectionCount) <= (sectionsEnd - sectionsStart) / 80 else { continue }
            for index in 0..<Int(sectionCount) {
                let section = sectionsStart + index * 80
                let nameMatches = imageInfoName.indices.allSatisfy { bytes[section + $0] == imageInfoName[$0] }
                guard nameMatches,
                      let size = read(UInt64.self, bytes, at: section + 40), size >= 8,
                      let fileOffset = read(UInt32.self, bytes, at: section + 48)
                else { continue }
                let infoStart = slice.start + Int(fileOffset)
                guard infoStart + 8 <= slice.end,
                      let flags = read(UInt32.self, bytes, at: infoStart + 4)
                else { continue }
                return ((flags >> 8) & 0xff) != 0
            }
        }
        return false
    }

    private static func read<T: FixedWidthInteger>(
        _: T.Type,
        _ bytes: UnsafeRawBufferPointer,
        at offset: Int,
        bigEndian: Bool = false
    ) -> T? {
        guard offset >= 0, offset <= bytes.count - MemoryLayout<T>.size else { return nil }
        let value = bytes.loadUnaligned(fromByteOffset: offset, as: T.self)
        return bigEndian ? T(bigEndian: value) : T(littleEndian: value)
    }

    /// The little-endian Mach-O slices in `bytes` with their load commands, or nil if
    /// `bytes` is not a Mach-O file (or a fat file of them) or does not fit its headers.
    private static func slices(_ bytes: UnsafeRawBufferPointer) -> [Slice]? {
        func slice(at start: Int, end: Int) -> Slice? {
            let headerSize: Int
            switch read(UInt32.self, bytes, at: start) {
            case magic64: headerSize = 32
            case magic: headerSize = 28
            default: return nil
            }
            guard start + headerSize <= end,
                  let commandCount = read(UInt32.self, bytes, at: start + 16),
                  let commandsSize = read(UInt32.self, bytes, at: start + 20),
                  start + headerSize + Int(commandsSize) <= end
            else { return nil }
            let commandsStart = start + headerSize
            let commandsEnd = commandsStart + Int(commandsSize)
            var commands: [LoadCommand] = []
            var commandOffset = commandsStart
            for _ in 0..<commandCount {
                guard let command = read(UInt32.self, bytes, at: commandOffset),
                      let commandSize = read(UInt32.self, bytes, at: commandOffset + 4),
                      commandSize >= 8, commandOffset + Int(commandSize) <= commandsEnd
                else { return nil }
                commands.append(LoadCommand(offset: commandOffset, command: command, size: Int(commandSize)))
                commandOffset += Int(commandSize)
            }
            return Slice(start: start, end: end, commandsStart: commandsStart, commandsSize: Int(commandsSize), commands: commands)
        }

        let fat = read(UInt32.self, bytes, at: 0, bigEndian: true)
        guard fat == fatMagic || fat == fatMagic64 else { return slice(at: 0, end: bytes.count).map { [$0] } }
        let is64 = fat == fatMagic64
        guard let archCount = read(UInt32.self, bytes, at: 4, bigEndian: true), archCount > 0 else { return nil }
        var slices: [Slice] = []
        for index in 0..<Int(archCount) {
            let entry = 8 + index * (is64 ? 32 : 20)
            let (offset, size) = is64
                ? (read(UInt64.self, bytes, at: entry + 8, bigEndian: true),
                   read(UInt64.self, bytes, at: entry + 16, bigEndian: true))
                : (read(UInt32.self, bytes, at: entry + 8, bigEndian: true).map(UInt64.init),
                   read(UInt32.self, bytes, at: entry + 12, bigEndian: true).map(UInt64.init))
            guard let offset, let size,
                  offset <= UInt64(bytes.count), size <= UInt64(bytes.count) - offset,
                  let slice = slice(at: Int(offset), end: Int(offset + size))
            else { return nil }
            slices.append(slice)
        }
        return slices
    }
}

private struct ChmodTool: EmulatedTool {
    var name: String { "chmod" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        var remaining = Array(commandLine.dropFirst())
        // SetAttributesSpec conditions the -H flag on whether the target is Darwin, rather
        // than whether the host is Darwin
        if let index = remaining.firstIndex(of: "-RH") {
            remaining[index] = "-R"
        }
        return try await Subprocess.run(
            .name("chmod"),
            arguments: Arguments(remaining),
            environment: Environment(environment),
            workingDirectory: workingDirectory.map { FilePath($0) },
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

private struct MetalTool: EmulatedTool {
    var name: String { "metal" }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        try await Subprocess.run(
            MetalToolchainManager.shared.metalCommand(
                Array(commandLine.dropFirst()),
                environment: Environment(environment),
                workingDirectory: workingDirectory.map { FilePath($0) },
            ),
            output: .data(limit: .max),
            error: .data(limit: .max),
        )
        .emulatedToolResult
    }
}

extension Environment {
    init(_ dictionary: [String: String]) {
        self = .custom([]).updating(
            Dictionary(uniqueKeysWithValues: dictionary.map {
                (Environment.Key(stringLiteral: $0.key), $0.value)
            })
        )
    }
}

extension ExecutionResult where Output == DataOutput, Error == DataOutput {
    var emulatedToolResult: EmulatedToolResult {
        .result(
            status: terminationStatus.emulatedToolExitStatus,
            stdout: standardOutput,
            stderr: standardError
        )
    }
}

extension TerminationStatus {
    var emulatedToolExitStatus: EmulatedToolExitStatus {
        switch self {
        case .exited(let code): .exit(numericCast(code))
        case .signaled(let signal): .uncaughtSignal(numericCast(signal))
        }
    }
}
