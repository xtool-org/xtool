import Foundation
import Testing
@testable import XToolSupport

struct ObjcopyToolTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func install(in directory: URL, version: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tool = directory.appending(path: "llvm-objcopy")
        let script = """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
            echo probe >> "$PROBES"
            echo "LLVM version \(version)"
        elif [ "$1" = "-o" ] && [ "$3" = "-T" ] && [ -f "$4" ]; then
            /bin/cat "$4"
        else
            echo "\(version) $*"
        fi
        """
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    }

    private func strip(_ arguments: [String], path: String? = nil) async throws -> Data {
        let result = try await ObjcopyTool(mode: .strip).execute(
            commandLine: ["strip"] + arguments,
            workingDirectory: root.path,
            environment: ["PATH": path ?? root.path, "PROBES": root.appending(path: "probes").path]
        )
        guard case .result(.exit(0), let output, _) = result else {
            throw CocoaError(.executableRuntimeMismatch)
        }
        return output
    }

    @Test func earlierExecutableTakesPrecedence() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first")
        let path = "\(first.path):\(root.path)"
        try install(in: root, version: "22")
        #expect(try await strip(["input"], path: path) == Data("22 input\n".utf8))
        try install(in: first, version: "23")
        #expect(try await strip(["input"], path: path) == Data("23 input\n".utf8))
    }

    @Test func versionIsCachedUntilReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let arguments = ["-S", "-T", "-no_atom_info", "input"]
        try install(in: root, version: "22")
        for _ in 0..<2 {
            #expect(try await strip(arguments) == Data("22 -S input\n".utf8))
        }
        try install(in: root, version: "23.1.5")
        #expect(try await strip(arguments) == Data("23.1.5 -S -T input\n".utf8))
        #expect(try String(contentsOf: root.appending(path: "probes"), encoding: .utf8) == "probe\nprobe\n")
    }

    @Test func swiftImportsAreUnreferencedOnlyInStripCopy() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try install(in: root, version: "23")
        // 64-bit MH_DYLDLINK Mach-O with LC_SEGMENT_64(__objc_imageinfo), chained fixups,
        // one undefined Swift symbol, and one indirect entry.
        func makeMachO(swiftVersion: UInt32) -> [UInt32] {
            var words: [UInt32] = [0xfeed_facf, 0, 0, 2, 4, 272, 0x4, 0]
            // LC_SEGMENT_64 (72 bytes) + 1 section_64 (80 bytes) = 152 bytes (38 words)
            var seg = [UInt8](repeating: 0, count: 152)
            seg[0] = 0x19; seg[4] = 152 // cmd=LC_SEGMENT_64, cmdsize=152
            seg[64] = 1 // nsects=1
            for (i, b) in "__objc_imageinfo".utf8.enumerated() { seg[72 + i] = b }
            for (i, b) in "__DATA".utf8.enumerated() { seg[72 + 16 + i] = b }
            seg[72 + 40] = 8 // size=8
            // file offset of __objc_imageinfo sits right after header (32) + commands (272) = 304
            let infoOffset: UInt32 = 304
            for i in 0..<4 { seg[72 + 48 + i] = UInt8((infoOffset >> (i * 8)) & 0xff) }
            words += seg.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
            // LC_DYLD_CHAINED_FIXUPS (16 bytes), LC_SYMTAB (24 bytes), LC_DYSYMTAB (80 bytes)
            // symtab at 312 (16 bytes), strtab at 328 (4 bytes), indirect at 332 (4 bytes)
            words += [0x8000_0034, 16, 0, 0, 2, 24, 312, 1, 328, 4]
            words += [0xb, 80] + Array(repeating: 0, count: 12) + [332, 1, 0, 0, 0, 0]
            // __objc_imageinfo payload (8 bytes: version=0, flags=swiftVersion<<8)
            words += [0, swiftVersion << 8]
            // nlist_64 (16 bytes), strtab ("_$s\0"), indirect entry (index 0)
            words += [0, 1, 0, 0, 0x0073_245f, 0]
            return words
        }
        var words = makeMachO(swiftVersion: 5)
        let input = words.withUnsafeBytes { Data($0) }
        let file = root.appending(path: "input")
        try input.write(to: file)
        words[words.count - 1] = 0xc000_0000
        let expected = words.withUnsafeBytes { Data($0) }
        #expect(try await strip(["-T", "input"]) == expected)
        #expect(try Data(contentsOf: file) == input)

        // Without a non-zero Swift ABI version, llvm-objcopy retains Swift symbols, so leave indirect intact.
        let noSwift = makeMachO(swiftVersion: 0).withUnsafeBytes { Data($0) }
        let noSwiftFile = root.appending(path: "noswift")
        try noSwift.write(to: noSwiftFile)
        #expect(try await strip(["-T", "noswift"]) == Data("23 -T noswift\n".utf8))

        // `-s` takes no argument and `--` places `-o` before `--`, not after.
        let dashedOutput = try await strip(["-s", "-T", "--", "input"])
        let dashedText = String(decoding: dashedOutput, as: UTF8.self)
        #expect(dashedText.hasPrefix("23 -o "))
        #expect(dashedText.contains(" -s -T -- "))
    }
}
