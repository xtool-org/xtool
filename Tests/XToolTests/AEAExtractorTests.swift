import Foundation
import Testing
import Crypto
@testable import XToolSupport

// Synthetic profile 0 AEA containers, built to the documented layout:
// prologue, root header at authDataSize + 0xEC, cluster header table at
// authDataSize + 0x13C, then segment data. Auth data is empty here.

private func le16(_ value: UInt16) -> [UInt8] {
    [UInt8(value & 0xFF), UInt8(value >> 8)]
}

private func le32(_ value: UInt32) -> [UInt8] {
    (0..<4).map { UInt8((value >> UInt32($0 * 8)) & 0xFF) }
}

private func le64(_ value: UInt64) -> [UInt8] {
    (0..<8).map { UInt8((value >> UInt64($0 * 8)) & 0xFF) }
}

private func aaEntry(
    path: String,
    type: Character,
    mode: UInt32 = 0o644,
    data: Data = Data(),
    linkTarget: String? = nil,
    hardLinkCluster: UInt64? = nil,
    includeData: Bool = true
) -> Data {
    var fields = Data()
    func field(_ key: String, _ type: Character, _ payload: [UInt8]) {
        fields.append(contentsOf: Array(key.utf8))
        fields.append(UInt8(type.unicodeScalars.first!.value))
        fields.append(contentsOf: payload)
    }
    let pathBytes = Array(path.utf8)
    field("PAT", "P", le16(UInt16(pathBytes.count)) + pathBytes)
    field("TYP", "1", [UInt8(type.unicodeScalars.first!.value)])
    field("MOD", "4", le32(mode))
    if let linkTarget {
        let targetBytes = Array(linkTarget.utf8)
        field("LNK", "P", le16(UInt16(targetBytes.count)) + targetBytes)
    }
    if let hardLinkCluster {
        field("HLC", "8", le64(hardLinkCluster))
    }
    if type == "F", includeData {
        field("DAT", "B", le32(UInt32(data.count)))
    }
    var out = Data("AA01".utf8)
    out.append(contentsOf: le16(UInt16(6 + fields.count)))
    out.append(fields)
    out.append(data)
    return out
}

private func syntheticPayload() -> Data {
    var payload = Data()
    payload.append(aaEntry(path: "Xcode.app/Contents/Developer", type: "D", mode: 0o755))
    payload.append(aaEntry(
        path: "Xcode.app/Contents/Info.plist", type: "F", data: Data("plist".utf8)
    ))
    payload.append(aaEntry(
        path: "Xcode.app/Contents/Developer/usr/lib/libx.tbd",
        type: "F",
        data: Data(String(repeating: "--- !tapi-tbd\n", count: 200).utf8)
    ))
    payload.append(aaEntry(
        path: "Xcode.app/Contents/Developer/usr/lib/link.tbd",
        type: "L",
        mode: 0o777,
        linkTarget: "libx.tbd"
    ))
    return payload
}

private func makeAEA(
    payload: Data,
    storedSegments: [Data]? = nil,
    segmentSize: UInt32 = 1_048_576,
    compression: Character = "-",
    profile: UInt32 = 0,
    corruptChecksum: Bool = false
) -> Data {
    var segments: [Data] = []
    var cursor = 0
    while cursor < payload.count {
        let end = min(cursor + Int(segmentSize), payload.count)
        segments.append(Data(payload[cursor..<end]))
        cursor = end
    }
    let stored = storedSegments ?? segments
    let perCluster = max(4, segments.count)
    let entrySize = 8 + 32
    let rootOffset = 0xEC
    let clusterHeaderOffset = 0x13C
    let payloadOffset = clusterHeaderOffset + perCluster * entrySize + 32 + perCluster * 32
    let totalStored = stored.reduce(0) { $0 + $1.count }

    var file = Data(count: payloadOffset)
    file.replaceSubrange(0..<4, with: Data("AEA1".utf8))
    file.replaceSubrange(4..<8, with: Data(le32(profile)))
    file.replaceSubrange(
        rootOffset..<rootOffset + 8, with: Data(le64(UInt64(payload.count)))
    )
    file.replaceSubrange(
        rootOffset + 8..<rootOffset + 16,
        with: Data(le64(UInt64(payloadOffset + totalStored)))
    )
    file.replaceSubrange(
        rootOffset + 16..<rootOffset + 20, with: Data(le32(segmentSize))
    )
    file.replaceSubrange(
        rootOffset + 20..<rootOffset + 24, with: Data(le32(UInt32(perCluster)))
    )
    file[rootOffset + 24] = UInt8(compression.unicodeScalars.first!.value)
    file[rootOffset + 25] = 2 // SHA-256 checksums

    for (index, original) in segments.enumerated() {
        let entryOffset = clusterHeaderOffset + index * entrySize
        file.replaceSubrange(
            entryOffset..<entryOffset + 4, with: Data(le32(UInt32(original.count)))
        )
        file.replaceSubrange(
            entryOffset + 4..<entryOffset + 8, with: Data(le32(UInt32(stored[index].count)))
        )
        var checksum = Data(SHA256.hash(data: original))
        if corruptChecksum, index == segments.count - 1 {
            checksum[0] ^= 0xFF
        }
        file.replaceSubrange(entryOffset + 8..<entryOffset + 40, with: checksum)
        file.append(stored[index])
    }
    return file
}

private func extractToTemporaryDirectory(_ aea: Data) throws -> (URL, Int) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("xtool-aea-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let input = directory.appendingPathComponent("Xcode.aea")
    let output = directory.appendingPathComponent("out", isDirectory: true)
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    try aea.write(to: input)
    let wanted = try AEAExtractor.extract(
        inputPath: input.path,
        outDir: output.path,
        isWanted: { $0.hasSuffix(".tbd") },
        progress: { _ in }
    )
    return (output, wanted)
}

@Test func aeaExtractsUncompressedSegments() throws {
    let (output, wanted) = try extractToTemporaryDirectory(makeAEA(payload: syntheticPayload()))
    #expect(wanted == 2)
    let plist = output.appendingPathComponent("Xcode.app/Contents/Info.plist")
    #expect(try String(contentsOf: plist, encoding: .utf8) == "plist")
    let tbd = output.appendingPathComponent(
        "Xcode.app/Contents/Developer/usr/lib/libx.tbd"
    )
    #expect(try Data(contentsOf: tbd).count == 2800)
    let link = output.appendingPathComponent(
        "Xcode.app/Contents/Developer/usr/lib/link.tbd"
    )
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == "libx.tbd")
}

@Test func aeaExtractsAcrossSegmentBoundaries() throws {
    // Small segments force entries (and file data) to span segments.
    var payload = syntheticPayload()
    payload.append(aaEntry(
        path: "Xcode.app/Contents/Developer/usr/lib/big.bin",
        type: "F",
        data: Data(repeating: 0xAB, count: 10_000)
    ))
    let aea = makeAEA(payload: payload, segmentSize: 4096)
    let (output, _) = try extractToTemporaryDirectory(aea)
    let big = output.appendingPathComponent(
        "Xcode.app/Contents/Developer/usr/lib/big.bin"
    )
    #expect(try Data(contentsOf: big).count == 10_000)
}

@Test func aeaExtractsLZMASegment() throws {
    // XZ stream of syntheticPayload(), generated with Python lzma (preset 6).
    let compressed = Data(base64Encoded: "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4AwJAKhdACDgvGI36HVG3lQ301/06ll0zpwpPJM9nhmF" +
        "zota0dYrC9S2FCYbTqdPM4Rw+jf5MDRYY6SktCBkPUHy7P+x1CEzUu+Cz1binHD/AenGjBKe391+" +
        "cknxKaqNnCp1E3MpFPbHOyE2PgT79Uijtc+TAJppNYhHbKq0L9B3/2GybyeE4N9bESvOj/oxVW8f" +
        "RC7bL9apc96z6j0cmWfGP1p2oLTR7HpE87QYAAAXkXVgXWoRNwABxAGKGAAAWAWd5LHEZ/sCAAAA" +
        "AARZWg==")!
    let aea = makeAEA(
        payload: syntheticPayload(),
        storedSegments: [compressed],
        compression: "x"
    )
    let (output, wanted) = try extractToTemporaryDirectory(aea)
    #expect(wanted == 2)
    let plist = output.appendingPathComponent("Xcode.app/Contents/Info.plist")
    #expect(try String(contentsOf: plist, encoding: .utf8) == "plist")
}

@Test func aeaRejectsChecksumMismatch() {
    let aea = makeAEA(payload: syntheticPayload(), corruptChecksum: true)
    #expect(throws: (any Error).self) {
        _ = try extractToTemporaryDirectory(aea)
    }
}

@Test func aeaRejectsEncryptedProfile() {
    let aea = makeAEA(payload: syntheticPayload(), profile: 5)
    #expect(throws: (any Error).self) {
        _ = try extractToTemporaryDirectory(aea)
    }
}

@Test func aeaRejectsPathTraversal() {
    var payload = Data()
    payload.append(aaEntry(path: "../evil.txt", type: "F", data: Data("evil".utf8)))
    #expect(throws: (any Error).self) {
        _ = try extractToTemporaryDirectory(makeAEA(payload: payload))
    }
}

@Test func aeaExtractsHardLinks() throws {
    var payload = Data()
    payload.append(aaEntry(
        path: "Xcode.app/usr/bin/tool", type: "F",
        data: Data("binary".utf8), hardLinkCluster: 7
    ))
    payload.append(aaEntry(
        path: "Xcode.app/usr/bin/tool-alias", type: "F",
        hardLinkCluster: 7, includeData: false
    ))
    let (output, _) = try extractToTemporaryDirectory(makeAEA(payload: payload))
    let first = output.appendingPathComponent("Xcode.app/usr/bin/tool")
    let alias = output.appendingPathComponent("Xcode.app/usr/bin/tool-alias")
    #expect(try String(contentsOf: alias, encoding: .utf8) == "binary")
    let firstInode = try FileManager.default
        .attributesOfItem(atPath: first.path)[.systemFileNumber] as? NSNumber
    let aliasInode = try FileManager.default
        .attributesOfItem(atPath: alias.path)[.systemFileNumber] as? NSNumber
    #expect(firstInode != nil && firstInode == aliasInode)
}

@Test func aeaRejectsFileWithoutDataOrHardLink() {
    var payload = Data()
    payload.append(aaEntry(
        path: "Xcode.app/usr/bin/tool", type: "F", includeData: false
    ))
    #expect(throws: (any Error).self) {
        _ = try extractToTemporaryDirectory(makeAEA(payload: payload))
    }
}

@Test func aeaRejectsSymlinkParentTraversal() {
    var payload = Data()
    payload.append(aaEntry(
        path: "Xcode.app/link", type: "L", mode: 0o777, linkTarget: "/tmp"
    ))
    payload.append(aaEntry(
        path: "Xcode.app/link/evil.txt", type: "F", data: Data("evil".utf8)
    ))
    #expect(throws: (any Error).self) {
        _ = try extractToTemporaryDirectory(makeAEA(payload: payload))
    }
}
