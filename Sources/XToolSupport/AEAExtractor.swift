import Foundation
import XCLIUtils
import Crypto

#if canImport(Compression)
import Compression
#endif
#if canImport(CLZMA)
import CLZMA
#endif

/// Extracts profile 0 (signed, not encrypted) AEA archives, which is
/// what Apple now ships Xcode in. The payload is an Apple Archive stream.
enum AEAExtractor {
    // Returns how many extracted entries match `isWanted`, like the xip path.
    static func extract(
        inputPath: String,
        outDir: String,
        isWanted: (String) -> Bool,
        progress: (Int) -> Void
    ) throws -> Int {
        let archive = try Archive(path: inputPath)
        let source = DecodedSource(archive: archive)
        return try AppleArchive.extract(
            source: source,
            outDir: outDir,
            isWanted: isWanted,
            progress: progress
        )
    }
}

private struct Segment {
    var fileOffset: UInt64
    var compressedSize: Int
    var originalSize: Int
    var checksum: Data
}

private struct Archive {
    var handle: FileHandle
    var fileSize: UInt64
    var rawSize: UInt64
    var compression: UInt8
    var checksumMode: UInt8
    var segments: [Segment]

    init(path: String) throws {
        let url = URL(fileURLWithPath: path)
        handle = try FileHandle(forReadingFrom: url)
        fileSize = try handle.seekToEnd()
        rawSize = 0
        compression = 0
        checksumMode = 0
        segments = []

        let prologue = try read(offset: 0, count: 12)
        guard prologue.prefix(4).elementsEqual("AEA1".utf8) else {
            throw Console.Error("The file at '\(path)' does not appear to be a valid AEA file.")
        }
        let profile = prologue.le32(at: 4) & 0x00FF_FFFF
        guard profile == 0 else {
            throw Console.Error("""
            The AEA file at '\(path)' uses profile \(profile), which is encrypted. \
            Only profile 0 (signed, not encrypted), as used for Xcode, is supported.
            """)
        }
        let authDataSize = UInt64(prologue.le32(at: 8))

        let rootOffset = authDataSize + 0xEC
        let root = try read(offset: rootOffset, count: 26)
        rawSize = root.le64(at: 0)
        let containerSize = root.le64(at: 8)
        let segmentSize = root.le32(at: 16)
        let segmentsPerCluster = root.le32(at: 20)
        compression = root[root.startIndex + 24]
        checksumMode = root[root.startIndex + 25]

        guard segmentSize >= 4096, segmentSize <= 64 * 1024 * 1024,
              segmentsPerCluster >= 1, segmentsPerCluster <= 1024,
              rawSize > 0, containerSize > 0, containerSize <= fileSize else {
            throw Console.Error("The file at '\(path)' does not appear to be a valid AEA file.")
        }

        guard checksumMode == 2 else {
            throw Console.Error("Unsupported AEA checksum mode \(checksumMode) in '\(path)'.")
        }
        let checksumSize = 32
        let entrySize = 8 + checksumSize
        // Each segment costs a table entry plus at least a byte of data in
        // the file, so a rawSize implying more segments than that is bogus.
        // Check before it drives any arithmetic or allocation.
        let segmentCount64 = rawSize / UInt64(segmentSize)
            + (rawSize % UInt64(segmentSize) == 0 ? 0 : 1)
        guard segmentCount64 <= fileSize / UInt64(entrySize + 1) else {
            throw Console.Error("The file at '\(path)' does not appear to be a valid AEA file.")
        }
        let segmentCount = Int(segmentCount64)

        var segments: [Segment] = []
        segments.reserveCapacity(segmentCount)
        var headerOffset = authDataSize + 0x13C
        var index = 0
        while index < segmentCount {
            let inCluster = min(Int(segmentsPerCluster), segmentCount - index)
            let tableBytes = UInt64(segmentsPerCluster) * UInt64(entrySize)
            let hmacBytes = 32 + UInt64(segmentsPerCluster) * 32
            var dataOffset = headerOffset + tableBytes + hmacBytes
            guard dataOffset <= fileSize else {
                throw Console.Error("Truncated AEA file at '\(path)'.")
            }
            for position in 0..<inCluster {
                let entry = try read(
                    offset: headerOffset + UInt64(position * entrySize),
                    count: entrySize
                )
                let originalSize = Int(entry.le32(at: 0))
                let compressedSize = Int(entry.le32(at: 4))
                guard originalSize > 0, originalSize <= Int(segmentSize),
                      compressedSize > 0, compressedSize <= Int(segmentSize),
                      dataOffset + UInt64(compressedSize) <= fileSize else {
                    throw Console.Error("Malformed AEA segment \(index) in '\(path)'.")
                }
                segments.append(Segment(
                    fileOffset: dataOffset,
                    compressedSize: compressedSize,
                    originalSize: originalSize,
                    checksum: Data(entry.dropFirst(8))
                ))
                dataOffset += UInt64(compressedSize)
                index += 1
            }
            headerOffset = dataOffset
        }

        guard segments.reduce(UInt64(0), { $0 + UInt64($1.originalSize) }) == rawSize else {
            throw Console.Error("Malformed AEA segment table in '\(path)'.")
        }
        self.segments = segments
    }

    func read(offset: UInt64, count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw Console.Error("Truncated AEA file.")
        }
        return data
    }

    func decompress(_ segment: Segment, index: Int) throws -> Data {
        let stored = try read(offset: segment.fileOffset, count: segment.compressedSize)
        if compression == UInt8(ascii: "-"), segment.compressedSize != segment.originalSize {
            throw Console.Error("Malformed AEA segment \(index).")
        }
        let decoded: Data
        if segment.compressedSize == segment.originalSize {
            // Segments that don't compress are stored verbatim.
            decoded = stored
        } else {
            decoded = try Self.decode(
                stored,
                compression: compression,
                originalSize: segment.originalSize,
                index: index
            )
        }
        guard decoded.count == segment.originalSize else {
            throw Console.Error("AEA segment \(index) decompressed to the wrong size.")
        }
        // TODO: verify the archive signature/HMAC too
        if checksumMode == 2 {
            let digest = SHA256.hash(data: decoded)
            guard Array(digest) == Array(segment.checksum) else {
                throw Console.Error("Checksum mismatch in segment \(index).")
            }
        }
        return decoded
    }

    private static func decode(
        _ stored: Data,
        compression: UInt8,
        originalSize: Int,
        index: Int
    ) throws -> Data {
        // Xcode archives use 'x' (one XZ stream per segment). Other AEA
        // compression modes exist but nothing we need to read uses them.
        guard compression == UInt8(ascii: "x") else {
            throw Console.Error(
                "Unsupported AEA compression '\(Character(UnicodeScalar(compression)))'."
            )
        }
        #if canImport(Compression)
        return try [UInt8](unsafeUninitializedCapacity: originalSize) { buffer, count in
            let written = stored.withUnsafeBytes { raw in
                compression_decode_buffer(
                    buffer.baseAddress!, originalSize,
                    raw.bindMemory(to: UInt8.self).baseAddress!, stored.count,
                    nil, COMPRESSION_LZMA
                )
            }
            guard written == originalSize else {
                throw Console.Error("Failed to decompress AEA segment \(index).")
            }
            count = originalSize
        }.withUnsafeBufferPointer { Data($0) }
        #elseif canImport(CLZMA)
        return try [UInt8](unsafeUninitializedCapacity: originalSize) { buffer, count in
            var memlimit = UInt64.max
            var inIndex = 0
            var outIndex = 0
            let status = stored.withUnsafeBytes { raw in
                lzma_stream_buffer_decode(
                    &memlimit, 0, nil,
                    raw.bindMemory(to: UInt8.self).baseAddress, &inIndex, stored.count,
                    buffer.baseAddress, &outIndex, originalSize
                )
            }
            guard status == LZMA_OK, outIndex == originalSize else {
                throw Console.Error("Failed to decompress AEA segment \(index).")
            }
            count = originalSize
        }.withUnsafeBufferPointer { Data($0) }
        #else
        throw Console.Error("No LZMA decoder on this platform.")
        #endif
    }
}

private final class DecodedSource {
    let archive: Archive
    var size: UInt64 { archive.rawSize }
    private var cachedIndex = -1
    private var cachedData = Data()
    private var cachedStart: UInt64 = 0

    init(archive: Archive) {
        self.archive = archive
    }

    func read(offset: UInt64, count: Int) throws -> Data {
        guard offset + UInt64(count) <= size else {
            throw Console.Error("Truncated Apple Archive payload.")
        }
        var result = Data()
        result.reserveCapacity(count)
        var cursor = offset
        while result.count < count {
            let (index, start) = segment(containing: cursor)
            if index != cachedIndex {
                cachedData = try archive.decompress(archive.segments[index], index: index)
                cachedIndex = index
                cachedStart = start
            }
            let within = Int(cursor - cachedStart)
            let take = min(count - result.count, cachedData.count - within)
            result.append(cachedData[cachedData.startIndex + within..<cachedData.startIndex + within + take])
            cursor += UInt64(take)
        }
        return result
    }

    private func segment(containing offset: UInt64) -> (index: Int, start: UInt64) {
        // Segments are almost always read in order; start from the cache.
        var index = max(cachedIndex, 0)
        var start: UInt64 = cachedIndex >= 0 ? cachedStart : 0
        if offset < start {
            index = 0
            start = 0
        }
        while offset >= start + UInt64(archive.segments[index].originalSize) {
            start += UInt64(archive.segments[index].originalSize)
            index += 1
        }
        return (index, start)
    }
}

private enum AppleArchive {
    // swiftlint:disable:next function_body_length
    static func extract(
        source: DecodedSource,
        outDir: String,
        isWanted: (String) -> Bool,
        progress: (Int) -> Void
    ) throws -> Int {
        let fileManager = FileManager.default
        let root = URL(fileURLWithPath: outDir, isDirectory: true)
        let fixedLengths: [UInt8: Int] = [
            UInt8(ascii: "*"): 0, UInt8(ascii: "F"): 4, UInt8(ascii: "G"): 20,
            UInt8(ascii: "H"): 32, UInt8(ascii: "I"): 48, UInt8(ascii: "J"): 64,
            UInt8(ascii: "S"): 8, UInt8(ascii: "T"): 12,
        ]

        var wanted = 0
        var directoryModes: [(URL, UInt32)] = []
        var hardLinks: [UInt64: URL] = [:]
        var offset: UInt64 = 0
        var lastProgress = -1

        while offset + 6 <= source.size {
            let headerStart = try source.read(offset: offset, count: 6)
            let magic = headerStart.prefix(4)
            if magic.allSatisfy({ $0 == 0 }) {
                break // trailing zero padding
            }
            guard magic.elementsEqual("AA01".utf8) || magic.elementsEqual("YAA1".utf8) else {
                throw Console.Error("Malformed Apple Archive entry at offset \(offset).")
            }
            let headerSize = Int(headerStart[headerStart.startIndex + 4])
                | (Int(headerStart[headerStart.startIndex + 5]) << 8)
            guard headerSize >= 6, offset + UInt64(headerSize) <= source.size else {
                throw Console.Error("Truncated Apple Archive entry at offset \(offset).")
            }
            let header = Data(try source.read(offset: offset, count: headerSize))

            var path = ""
            var entryType: UInt8 = 0
            var mode: UInt32 = 0
            var linkTarget: String?
            var hardLinkCluster: UInt64?
            var blobs: [(key: String, size: UInt64)] = []

            var cursor = 6
            while cursor + 4 <= headerSize {
                let key = String(bytes: header[cursor..<cursor + 3], encoding: .ascii) ?? ""
                let type = header[cursor + 3]
                cursor += 4
                switch type {
                case UInt8(ascii: "1"), UInt8(ascii: "2"), UInt8(ascii: "4"), UInt8(ascii: "8"):
                    let byteCount = Int(type - UInt8(ascii: "0"))
                    guard cursor + byteCount <= headerSize else {
                        throw Console.Error("Malformed Apple Archive field '\(key)'.")
                    }
                    var value: UInt64 = 0
                    for i in 0..<byteCount {
                        value |= UInt64(header[cursor + i]) << UInt64(i * 8)
                    }
                    cursor += byteCount
                    if key == "TYP" { entryType = UInt8(truncatingIfNeeded: value) }
                    if key == "MOD" { mode = UInt32(truncatingIfNeeded: value) }
                    if key == "HLC" { hardLinkCluster = value }
                case UInt8(ascii: "P"), UInt8(ascii: "p"):
                    let lengthSize = type == UInt8(ascii: "P") ? 2 : 4
                    guard cursor + lengthSize <= headerSize else {
                        throw Console.Error("Malformed Apple Archive field '\(key)'.")
                    }
                    var length = 0
                    for i in 0..<lengthSize {
                        length |= Int(header[cursor + i]) << (i * 8)
                    }
                    cursor += lengthSize
                    guard cursor + length <= headerSize else {
                        throw Console.Error("Malformed Apple Archive field '\(key)'.")
                    }
                    let string = String(
                        bytes: header[cursor..<cursor + length], encoding: .utf8
                    ) ?? ""
                    cursor += length
                    if key == "PAT" { path = string }
                    if key == "LNK" { linkTarget = string }
                case UInt8(ascii: "A"), UInt8(ascii: "B"), UInt8(ascii: "C"):
                    let byteCount = type == UInt8(ascii: "A") ? 2 : (type == UInt8(ascii: "B") ? 4 : 8)
                    guard cursor + byteCount <= headerSize else {
                        throw Console.Error("Malformed Apple Archive field '\(key)'.")
                    }
                    var size: UInt64 = 0
                    for i in 0..<byteCount {
                        size |= UInt64(header[cursor + i]) << UInt64(i * 8)
                    }
                    cursor += byteCount
                    blobs.append((key, size))
                default:
                    guard let fixedLength = fixedLengths[type],
                          cursor + fixedLength <= headerSize else {
                        throw Console.Error("Unknown Apple Archive field type in '\(key)'.")
                    }
                    cursor += fixedLength
                }
            }

            var blobCursor = offset + UInt64(headerSize)
            var dataOffset = blobCursor
            var dataSize: UInt64 = 0
            var hasData = false
            for blob in blobs {
                if blob.key == "DAT" {
                    hasData = true
                    dataOffset = blobCursor
                    dataSize = blob.size
                }
                guard blob.size <= source.size - blobCursor else {
                    throw Console.Error("Truncated Apple Archive entry '\(path)'.")
                }
                blobCursor += blob.size
            }

            if !path.isEmpty {
                if isWanted(path) {
                    wanted += 1
                }
                try writeEntry(
                    path: path,
                    entryType: entryType,
                    mode: mode,
                    linkTarget: linkTarget,
                    hardLinkCluster: hardLinkCluster,
                    hasData: hasData,
                    dataOffset: dataOffset,
                    dataSize: dataSize,
                    source: source,
                    root: root,
                    directoryModes: &directoryModes,
                    hardLinks: &hardLinks
                )
            }

            offset = blobCursor
            let percent = source.size > 0
                ? Int(Double(offset) / Double(source.size) * 100) : 100
            if percent != lastProgress {
                lastProgress = percent
                progress(percent)
            }
        }

        if lastProgress != 100 {
            progress(100)
        }
        // Apply directory modes last so read-only directories don't block children.
        // TODO: restore xattrs (XAT) if the SDK ever needs them
        for (url, mode) in directoryModes where mode != 0 {
            // The path may have been replaced by a symlink since; setting
            // attributes would follow it out of the extraction directory.
            guard (try? fileManager.destinationOfSymbolicLink(atPath: url.path)) == nil,
                  (try? fileManager.attributesOfItem(atPath: url.path))?[.type]
                    as? FileAttributeType == .typeDirectory else { continue }
            try? fileManager.setAttributes(
                [.posixPermissions: NSNumber(value: mode & 0o777)],
                ofItemAtPath: url.path
            )
        }
        return wanted
    }

    private static func writeEntry(
        path: String,
        entryType: UInt8,
        mode: UInt32,
        linkTarget: String?,
        hardLinkCluster: UInt64?,
        hasData: Bool,
        dataOffset: UInt64,
        dataSize: UInt64,
        source: DecodedSource,
        root: URL,
        directoryModes: inout [(URL, UInt32)],
        hardLinks: inout [UInt64: URL]
    ) throws {
        // "." components are noise; dropping them keeps "./link/x" from
        // slipping past the checks below.
        let components = path.split(separator: "/").filter { $0 != "." }
        guard !path.hasPrefix("/"), !components.isEmpty, !components.contains("..") else {
            throw Console.Error("Unsafe path '\(path)'.")
        }
        let fileManager = FileManager.default
        // Check the parents as they are on disk, not as spelled in the
        // archive: writing through a symlinked parent escapes outDir, and
        // the disk lookup also catches case variants on case-insensitive
        // filesystems.
        var parent = root
        for component in components.dropLast() {
            parent.appendPathComponent(String(component))
            if (try? fileManager.destinationOfSymbolicLink(atPath: parent.path)) != nil {
                throw Console.Error("Unsafe path '\(path)'.")
            }
        }
        let target = parent.appendingPathComponent(String(components.last!))

        switch entryType {
        case UInt8(ascii: "D"):
            guard (try? fileManager.destinationOfSymbolicLink(atPath: target.path)) == nil else {
                throw Console.Error("Unsafe path '\(path)'.")
            }
            try fileManager.createDirectory(at: target, withIntermediateDirectories: true)
            directoryModes.append((target, mode))
        case UInt8(ascii: "L"):
            guard let linkTarget, !linkTarget.isEmpty else { return }
            try fileManager.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try removeExisting(at: target, path: path, hardLinks: &hardLinks)
            try fileManager.createSymbolicLink(
                atPath: target.path, withDestinationPath: linkTarget
            )
        case UInt8(ascii: "F"):
            try fileManager.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            guard hasData else {
                // Later members of a hard-link cluster carry no DAT.
                guard let hardLinkCluster, let first = hardLinks[hardLinkCluster],
                      (try? fileManager.destinationOfSymbolicLink(atPath: first.path)) == nil,
                      (try? fileManager.attributesOfItem(atPath: first.path))?[.type]
                        as? FileAttributeType == .typeRegular else {
                    throw Console.Error("Malformed Apple Archive entry '\(path)'.")
                }
                try removeExisting(at: target, path: path, hardLinks: &hardLinks)
                // Removing the target may have removed the first file
                // itself (same entry, another spelling); linking then
                // would pick up whatever replaces it.
                guard hardLinks[hardLinkCluster] != nil,
                      (try? fileManager.destinationOfSymbolicLink(atPath: first.path)) == nil,
                      (try? fileManager.attributesOfItem(atPath: first.path))?[.type]
                        as? FileAttributeType == .typeRegular else {
                    throw Console.Error("Malformed Apple Archive entry '\(path)'.")
                }
                do {
                    try fileManager.linkItem(at: first, to: target)
                } catch {
                    try fileManager.copyItem(at: first, to: target)
                }
                return
            }
            // Remove first so overwriting doesn't truncate through an
            // existing hard link and corrupt its other members.
            try removeExisting(at: target, path: path, hardLinks: &hardLinks)
            _ = fileManager.createFile(atPath: target.path, contents: nil)
            let handle = try FileHandle(forWritingTo: target)
            defer { try? handle.close() }
            var remaining = dataSize
            var cursor = dataOffset
            while remaining > 0 {
                let blockSize = Int(min(UInt64(1024 * 1024), remaining))
                try handle.write(contentsOf: source.read(offset: cursor, count: blockSize))
                cursor += UInt64(blockSize)
                remaining -= UInt64(blockSize)
            }
            if mode != 0 {
                try? fileManager.setAttributes(
                    [.posixPermissions: NSNumber(value: mode & 0o777)],
                    ofItemAtPath: target.path
                )
            }
            if let hardLinkCluster, hardLinks[hardLinkCluster] == nil {
                hardLinks[hardLinkCluster] = target
            }
        default:
            // FIFO/socket/device entries don't occur in Xcode; skip them.
            return
        }
    }

    // Clear whatever an entry replaces, but never recursively: a
    // non-empty directory in the way means the archive is malformed.
    private static func removeExisting(
        at target: URL,
        path: String,
        hardLinks: inout [UInt64: URL]
    ) throws {
        let fileManager = FileManager.default
        var removed = false
        if (try? fileManager.destinationOfSymbolicLink(atPath: target.path)) != nil {
            try fileManager.removeItem(at: target)
            removed = true
        } else if fileManager.fileExists(atPath: target.path) {
            if (try? fileManager.attributesOfItem(atPath: target.path))?[.type]
                as? FileAttributeType == .typeDirectory,
               !(try fileManager.contentsOfDirectory(atPath: target.path)).isEmpty {
                throw Console.Error("Malformed Apple Archive entry '\(path)'.")
            }
            try fileManager.removeItem(at: target)
            removed = true
        }
        // Nothing was replaced, so no cluster can have lost its first
        // file here. Skipping the scan keeps extraction linear when
        // most entries land at new paths.
        guard removed, !hardLinks.isEmpty else { return }
        // A cluster only dies with its first file. Replacing an alias
        // (same inode, different name) leaves the first file in place,
        // so check existence instead of inode equality. This runs
        // before the replacement is created, so a replaced first file
        // is still missing here. destinationOfSymbolicLink keeps the
        // check from following a symlink at the first path.
        hardLinks = hardLinks.filter { _, first in
            fileManager.fileExists(atPath: first.path)
                || (try? fileManager.destinationOfSymbolicLink(atPath: first.path)) != nil
        }
    }
}

private extension Data {
    func le32(at offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | (UInt32(self[startIndex + offset + $1]) << UInt32($1 * 8)) }
    }

    func le64(at offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | (UInt64(self[startIndex + offset + $1]) << UInt64($1 * 8)) }
    }
}
