#if !os(macOS)
import Foundation
import Testing
@testable import XToolSupport

struct ObjcopyToolTests {
    // Swift Build strips an app extension in place with `-x -T`, then strips the
    // result again when installing it.
    @Test func stripKeepsImportedSwiftSymbolsForTheInstallStrip() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "xtool-strip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let binary = root.appending(path: "Extension")
        let installed = root.appending(path: "Installed")
        try machO().write(to: binary)

        let strip = ObjcopyTool(mode: .strip)
        let environment = ProcessInfo.processInfo.environment
        for commandLine in [
            ["strip", "-D", "-x", "-T", "-no_atom_info", binary.path],
            ["strip", "-D", "-S", "-no_atom_info", binary.path, "-o", installed.path],
        ] {
            let result = try await strip.execute(commandLine: commandLine, workingDirectory: nil, environment: environment)
            guard case .result(.exit(0), _, let stderr) = result else {
                Issue.record("\(commandLine) failed: \(result)")
                return
            }
            #expect(stderr.isEmpty)
        }
        #expect(try gotSymbol(in: Data(contentsOf: installed)) == "_$s1L1gyyF")
    }

    // The name of the symbol that the sole indirect symbol table entry points at.
    private func gotSymbol(in data: Data) throws -> String {
        func read32(_ offset: Int) -> Int {
            Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) })
        }
        var symtab: (symoff: Int, nsyms: Int, stroff: Int)?
        var indirectsymoff: Int?
        var offset = 32
        for _ in 0..<read32(16) {
            switch read32(offset) {
            case 0x2: symtab = (read32(offset + 8), read32(offset + 12), read32(offset + 16))
            case 0xb: indirectsymoff = read32(offset + 56)
            default: break
            }
            offset += read32(offset + 4)
        }
        let table = try #require(symtab)
        let index = read32(try #require(indirectsymoff))
        try #require(index < table.nsyms)
        let name = table.stroff + read32(table.symoff + index * 16)
        return String(decoding: data[name...].prefix { $0 != 0 }, as: UTF8.self)
    }

    // A minimal arm64 MH_EXECUTE like a linked Swift app extension: a local symbol,
    // a Swift symbol it defines, and an imported Swift symbol bound by a __got entry.
    private func machO() -> Data {
        var commands = Data()
        func append32(_ values: UInt32..., to data: inout Data) {
            for value in values { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        }
        func append64(_ values: UInt64..., to data: inout Data) {
            for value in values { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        }
        func appendName(_ name: String, to data: inout Data) {
            data.append(contentsOf: name.utf8)
            data.append(Data(repeating: 0, count: 16 - name.utf8.count))
        }

        var strings = Data([0])
        var symbols = Data()
        for (name, type, section, value): (String, UInt8, UInt8, UInt64) in [
            ("_local", 0x0e, 1, 0x1000), // N_SECT
            ("_$s1M1fyyF", 0x0f, 1, 0x1000), // N_SECT | N_EXT
            ("_$s1L1gyyF", 0x01, 0, 0), // N_UNDF | N_EXT
        ] {
            append32(UInt32(strings.count), to: &symbols)
            symbols.append(contentsOf: [type, section, 0, 0])
            append64(value, to: &symbols)
            strings.append(contentsOf: name.utf8)
            strings.append(0)
        }
        strings.append(Data(repeating: 0, count: (8 - strings.count % 8) % 8))
        let linkedit = 0x8000
        let indirectsymoff = linkedit + symbols.count
        let stroff = indirectsymoff + 8

        // name, vmaddr/fileoff, size, protection, sections: (name, addr, size, align, flags)
        let segments: [(String, UInt64, UInt64, UInt32, [(String, UInt64, UInt64, UInt32, UInt32)])] = [
            ("__TEXT", 0, 0x4000, 5, [("__text", 0x1000, 4, 2, 0x8000_0400)]),
            ("__DATA", 0x4000, 0x4000, 3, [
                ("__got", 0x4000, 8, 3, 0x6), // S_NON_LAZY_SYMBOL_POINTERS
                ("__objc_imageinfo", 0x4008, 8, 2, 0),
            ]),
            ("__LINKEDIT", UInt64(linkedit), UInt64(stroff + strings.count - linkedit), 1, []),
        ]
        for (name, address, size, protection, sections) in segments {
            append32(0x19, UInt32(72 + 80 * sections.count), to: &commands) // LC_SEGMENT_64
            appendName(name, to: &commands)
            append64(address, size, address, size, to: &commands)
            append32(protection, protection, UInt32(sections.count), 0, to: &commands)
            for (sectionName, sectionAddress, sectionSize, align, flags) in sections {
                appendName(sectionName, to: &commands)
                appendName(name, to: &commands)
                append64(sectionAddress, sectionSize, to: &commands)
                // The __got entry is indirect symbol 0 (reserved1).
                append32(UInt32(sectionAddress), align, 0, 0, flags, 0, 0, 0, to: &commands)
            }
        }
        append32(0x2, 24, UInt32(linkedit), 3, UInt32(stroff), UInt32(strings.count), to: &commands) // LC_SYMTAB
        append32(0xb, 80, 0, 1, 1, 1, 2, 1, 0, 0, 0, 0, 0, 0, to: &commands) // LC_DYSYMTAB
        append32(UInt32(indirectsymoff), 1, 0, 0, 0, 0, to: &commands)

        var data = Data()
        // MH_EXECUTE, flags MH_DYLDLINK | MH_TWOLEVEL
        append32(0xfeed_facf, 0x0100_000c, 0, 2, 5, UInt32(commands.count), 0x84, 0, to: &data)
        data.append(commands)
        data.append(Data(repeating: 0, count: 0x1000 - data.count))
        append32(0xd65f_03c0, to: &data) // ret
        data.append(Data(repeating: 0, count: 0x4008 - data.count))
        append32(0, 7 << 8, to: &data) // __objc_imageinfo with a Swift ABI version
        data.append(Data(repeating: 0, count: linkedit - data.count))
        data.append(symbols)
        append32(2, 0, to: &data) // indirect symbol 0 -> _$s1L1gyyF, then padding
        data.append(strings)
        return data
    }
}
#endif
