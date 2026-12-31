import Foundation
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
            let result = try await Subprocess.run(
                .name("cp"),
                arguments: ["-R", srcURL.path, dstURL.path],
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

    /// Removes the item at `url`, relaxing owner permissions on nested directories
    /// (without following symbolic links) if the initial removal fails due to permissions.
    package func removeItemForcingWritable(at url: URL) throws {
        do {
            try removeItem(at: url)
        } catch {
            guard Self.isPermissionError(error) else {
                throw error
            }
            makeDirectoriesWritable(under: url)
            try removeItem(at: url)
        }
    }

    private func makeDirectoriesWritable(under url: URL) {
        var stack: [URL] = [url]
        while let current = stack.popLast() {
            var path = current.path
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
            guard let attributes = try? attributesOfItem(atPath: path),
                  let fileType = attributes[.type] as? FileAttributeType,
                  fileType == .typeDirectory
            else {
                continue
            }

            let existingPermissions = (attributes[.posixPermissions] as? Int)
                ?? (attributes[.posixPermissions] as? NSNumber)?.intValue
                ?? 0
            let writablePermissions = existingPermissions | 0o700
            if writablePermissions != existingPermissions {
                try? setAttributes([.posixPermissions: writablePermissions], ofItemAtPath: path)
            }

            if let children = try? contentsOfDirectory(at: current, includingPropertiesForKeys: nil) {
                stack.append(contentsOf: children)
            }
        }
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        var current: Error? = error
        var depth = 0
        while let err = current, depth < 8 {
            depth += 1
            if let cocoaError = err as? CocoaError,
               cocoaError.code == .fileWriteNoPermission || cocoaError.code == .fileReadNoPermission {
                return true
            }
            if let posixError = err as? POSIXError,
               posixError.code == .EACCES || posixError.code == .EPERM {
                return true
            }
            let nsError = err as NSError
            if nsError.domain == NSCocoaErrorDomain,
               nsError.code == CocoaError.fileWriteNoPermission.rawValue
                   || nsError.code == CocoaError.fileReadNoPermission.rawValue {
                return true
            }
            if nsError.domain == NSPOSIXErrorDomain,
               nsError.code == Int(POSIXError.EACCES.rawValue)
                   || nsError.code == Int(POSIXError.EPERM.rawValue) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return false
    }
}

package func stderrPrint(_ message: String, terminator: String = "\n") {
    try? FileHandle.standardError.write(contentsOf: Data("\(message)\(terminator)".utf8))
}
