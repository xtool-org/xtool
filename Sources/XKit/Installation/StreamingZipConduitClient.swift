import Foundation
#if canImport(CoreFoundation)
import func CoreFoundation.CFBooleanGetTypeID
import func CoreFoundation.CFGetTypeID
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Streams an unpackaged `.app` bundle directly to an Apple Watch over
/// `com.apple.streaming_zip_conduit` without creating an intermediate `.ipa` archive.
public struct StreamingZipConduitClient: Sendable {
    public static let serviceIdentifier = "com.apple.streaming_zip_conduit"

    public enum Error: LocalizedError, CustomStringConvertible, Sendable {
        case conduitError(String)
        case installFailed(code: String, description: String?)
        case entryTooLarge(String)
        case statFailed(path: String, code: Int32)

        public var errorDescription: String? {
            switch self {
            case .conduitError(let message):
                return "streaming_zip_conduit error: \(message)"
            case .installFailed(let code, let description):
                if let description {
                    return "Watch app installation failed (\(code)): \(description)"
                }
                return "Watch app installation failed (\(code))"
            case .entryTooLarge(let path):
                return "Entry '\(path)' exceeds the 4 GiB streaming zip conduit limit."
            case .statFailed(let path, let code):
                return "Failed to inspect '\(path)' (errno \(code))."
            }
        }

        public var description: String {
            errorDescription ?? "StreamingZipConduitClient error"
        }

        /// True when watchOS `installcoordinationd` (`IXErrorDomain Code=48`) reports another
        /// process (typically `companionappd` syncing immediately after iPhone install) holds
        /// an active install coordinator for the same bundle ID.
        internal var isCoordinatorConflict: Bool {
            guard case .installFailed(_, let description?) = self else { return false }
            if description.contains("scoped to a different process") {
                return true
            }
            let scalars = description.unicodeScalars
            var searchStart = description.startIndex
            while let range = description.range(
                of: "IXErrorDomain Code=",
                range: searchStart..<description.endIndex
            ) {
                let digitsStart = range.upperBound
                let digitsEnd = scalars[digitsStart...].firstIndex(where: {
                    $0 < "0" || $0 > "9"
                }) ?? scalars.endIndex
                if scalars[digitsStart..<digitsEnd].elementsEqual("48".unicodeScalars) {
                    return true
                }
                searchStart = range.upperBound
            }
            return false
        }
    }

    internal struct Entry: Sendable {
        enum Payload: Sendable {
            case empty
            case bytes(Data)
            case file(URL)
        }

        let name: String
        let mode: UInt16
        let size: UInt32
        let crc32: UInt32
        let payload: Payload

        var isDirectory: Bool {
            (mode & UInt16(S_IFMT)) == UInt16(S_IFDIR)
        }

        func localFileHeader() -> Data {
            let nameData = Data(name.utf8)
            let standardMode: UInt16 = isDirectory
                ? StreamingZipConduitClient.standardDirectoryMode
                : StreamingZipConduitClient.standardFileMode

            var extra = Data()
            if mode != standardMode {
                extra.append(contentsOf: [0x53, 0x5A]) // "SZ"
                extra.appendLittleEndian(UInt16(2))
                extra.appendLittleEndian(mode)
            }

            var header = Data()
            header.reserveCapacity(30 + nameData.count + extra.count)
            header.appendLittleEndian(UInt32(0x04034B50)) // Local file header signature
            header.appendLittleEndian(UInt16(20))         // Version needed (2.0)
            header.appendLittleEndian(UInt16(0))          // Flags
            header.appendLittleEndian(UInt16(0))          // Method: STORED
            header.appendLittleEndian(UInt16(0))          // Mod time
            header.appendLittleEndian(UInt16(0x0021))     // Mod date
            header.appendLittleEndian(crc32)
            header.appendLittleEndian(size)
            header.appendLittleEndian(size)
            header.appendLittleEndian(UInt16(nameData.count))
            header.appendLittleEndian(UInt16(extra.count))
            header.append(nameData)
            header.append(extra)
            return header
        }
    }

    internal static let standardDirectoryMode: UInt16 = UInt16(S_IFDIR) | 0o755
    internal static let standardFileMode: UInt16 = UInt16(S_IFREG) | 0o644
    internal static let centralDirectoryMarker = Data([0x50, 0x4B, 0x01, 0x02]) // "PK\x01\x02"
    private static let zipMetadataPath = "META-INF/com.apple.ZipMetadata.plist"
    private static let chunkSize = 256 * 1024

    private let channel: WatchChannel

    public init(channel: WatchChannel) {
        self.channel = channel
    }

    public func install(
        appAt appURL: URL,
        developer: Bool = true,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        progress: @Sendable (String, Double?) -> Void = { _, _ in }
    ) throws {
        let entries = try Self.buildStreamingEntries(forAppAt: appURL, isCancelled: isCancelled)
        if isCancelled() { throw CancellationError() }

        let setup: [String: Any] = [
            "InstallOptionsDictionary": [
                "PackageType": developer ? "Developer" : "Customer",
            ],
            "InstallTransferredDirectory": true,
            "MediaSubdir": "PublicStaging/xtool-\(UUID().uuidString).ipa",
            "UserInitiatedTransfer": false,
        ]
        try channel.sendPlist(setup)

        let totalBytes = max(1, entries.reduce(UInt64(0)) { $0 + UInt64($1.size) })
        var sentBytes: UInt64 = 0

        progress("Uploading \(appURL.lastPathComponent)", 0)
        for entry in entries {
            if isCancelled() { throw CancellationError() }
            try channel.sendRaw(entry.localFileHeader())
            switch entry.payload {
            case .empty:
                break
            case .bytes(let data):
                try channel.sendRaw(data)
                sentBytes += UInt64(data.count)
                progress("Uploading \(appURL.lastPathComponent)", Double(sentBytes) / Double(totalBytes))
            case .file(let fileURL):
                let handle = try FileHandle(forReadingFrom: fileURL)
                defer { try? handle.close() }
                while true {
                    if isCancelled() { throw CancellationError() }
                    let chunk = try handle.read(upToCount: Self.chunkSize) ?? Data()
                    if chunk.isEmpty { break }
                    try channel.sendRaw(chunk)
                    sentBytes += UInt64(chunk.count)
                    progress("Uploading \(appURL.lastPathComponent)", Double(sentBytes) / Double(totalBytes))
                }
            }
        }
        try channel.sendRaw(Self.centralDirectoryMarker)
        try waitForInstallCompletion(isCancelled: isCancelled, progress: progress)
    }

    private func waitForInstallCompletion(
        isCancelled: @Sendable () -> Bool,
        progress: @Sendable (String, Double?) -> Void
    ) throws {
        while true {
            if isCancelled() { throw CancellationError() }
            let response: [String: Any]
            do {
                response = try channel.receivePlist()
            } catch {
                if isCancelled() { throw CancellationError() }
                throw error
            }
            if isCancelled() { throw CancellationError() }
            if let error = response["Error"] as? String {
                throw Error.conduitError(error)
            }
            if let installProgress = response["InstallProgressDict"] as? [String: Any] {
                if let error = installProgress["Error"] as? String {
                    throw Error.installFailed(
                        code: error,
                        description: installProgress["ErrorDescription"] as? String
                    )
                }
                let status = (installProgress["Status"] as? String) ?? "Installing"
                let percent = Self.normalizedPercent(installProgress["PercentComplete"])
                progress(status, percent)
            }
            if (response["Status"] as? String) == "DataComplete" {
                break
            }
        }
    }

    internal static func normalizedPercent(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        if type(of: raw) == Bool.self {
            return nil
        }
        guard let number = raw as? NSNumber else {
            return nil
        }
        #if canImport(CoreFoundation)
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        #endif
        let value = number.doubleValue
        guard value.isFinite, (0.0...100.0).contains(value) else {
            return nil
        }
        return value / 100.0
    }

    internal static func buildStreamingEntries(
        forAppAt appURL: URL,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> [Entry] {
        var payloadEntries: [Entry] = [
            directoryEntry(name: "Payload/"),
            directoryEntry(name: "Payload/\(appURL.lastPathComponent)/"),
        ]
        try walkDirectory(
            appURL,
            prefix: "Payload/\(appURL.lastPathComponent)",
            isCancelled: isCancelled,
            into: &payloadEntries
        )

        let totalUncompressed = payloadEntries.reduce(UInt64(0)) { $0 + UInt64($1.size) }
        let metadataDict: [String: Any] = [
            "RecordCount": payloadEntries.count + 2,
            "StandardDirectoryPerms": Int(standardDirectoryMode),
            "StandardFilePerms": Int(standardFileMode),
            "TotalUncompressedBytes": totalUncompressed,
            "Version": 2,
        ]
        let metadataBytes = try PropertyListSerialization.data(
            fromPropertyList: metadataDict,
            format: .xml,
            options: 0
        )

        return [
            directoryEntry(name: "META-INF/"),
            bytesEntry(name: zipMetadataPath, mode: standardFileMode, data: metadataBytes),
        ] + payloadEntries
    }

    private static func walkDirectory(
        _ directory: URL,
        prefix: String,
        isCancelled: @Sendable () -> Bool,
        into entries: inout [Entry]
    ) throws {
        if isCancelled() { throw CancellationError() }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        var subdirs: [(name: String, url: URL, mode: UInt16)] = []
        var files: [(name: String, url: URL, mode: UInt16, size: UInt64)] = []

        for name in names {
            if isCancelled() { throw CancellationError() }
            let childURL = directory.appendingPathComponent(name)
            var st = stat()
            guard lstat(childURL.path, &st) == 0 else {
                throw Error.statFailed(path: childURL.path, code: errno)
            }
            let mode = UInt16(st.st_mode & 0xFFFF)
            let fileType = mode & UInt16(S_IFMT)
            if fileType == UInt16(S_IFDIR) {
                subdirs.append((name, childURL, mode))
            } else if fileType == UInt16(S_IFLNK) || fileType == UInt16(S_IFREG) {
                files.append((name, childURL, mode, UInt64(max(0, st.st_size))))
            }
        }

        for dir in subdirs {
            entries.append(directoryEntry(name: "\(prefix)/\(dir.name)/", mode: dir.mode))
        }
        for file in files {
            if isCancelled() { throw CancellationError() }
            let entryPath = "\(prefix)/\(file.name)"
            if (file.mode & UInt16(S_IFMT)) == UInt16(S_IFLNK) {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: file.url.path)
                entries.append(bytesEntry(name: entryPath, mode: file.mode, data: Data(target.utf8)))
            } else {
                guard let size32 = UInt32(exactly: file.size) else {
                    throw Error.entryTooLarge(entryPath)
                }
                let crc = try fileCRC32(at: file.url, isCancelled: isCancelled)
                entries.append(Entry(
                    name: entryPath,
                    mode: file.mode,
                    size: size32,
                    crc32: crc,
                    payload: .file(file.url)
                ))
            }
        }
        for dir in subdirs {
            try walkDirectory(
                dir.url,
                prefix: "\(prefix)/\(dir.name)",
                isCancelled: isCancelled,
                into: &entries
            )
        }
    }

    private static func directoryEntry(name: String, mode: UInt16 = standardDirectoryMode) -> Entry {
        let normalized = name.hasSuffix("/") ? name : "\(name)/"
        return Entry(name: normalized, mode: mode, size: 0, crc32: 0, payload: .empty)
    }

    private static func bytesEntry(name: String, mode: UInt16, data: Data) -> Entry {
        Entry(
            name: name,
            mode: mode,
            size: UInt32(data.count),
            crc32: crc32(of: data),
            payload: .bytes(data)
        )
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var c = UInt32(index)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    internal static func crc32(of data: Data, seed: UInt32 = 0) -> UInt32 {
        var crc = ~seed
        data.withUnsafeBytes { bytes in
            for byte in bytes {
                let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                crc = crcTable[idx] ^ (crc >> 8)
            }
        }
        return ~crc
    }

    private static func fileCRC32(at url: URL, isCancelled: @Sendable () -> Bool) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var crc: UInt32 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            crc = crc32(of: chunk, seed: crc)
        }
        return crc
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
