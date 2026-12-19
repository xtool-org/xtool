//
//  KeyValueStorage.swift
//  XKit
//
//  Created by Kabir Oberai on 08/04/20.
//  Copyright © 2020 Kabir Oberai. All rights reserved.
//

import Foundation
import ConcurrencyExtras
import Dependencies
import XUtils

public enum KeyValueStorageError: Error {
    case stringConversionFailure
}

public protocol KeyValueStorage: Sendable {
    func data(forKey key: String) throws -> Data?
    func setData(_ data: Data?, forKey key: String) throws
    // default implementations provided
    func string(forKey key: String) throws -> String?
    func setString(_ string: String?, forKey key: String) throws
    /// Runs `body` while excluding other processes using the
    /// same storage, when the backing store supports it, so a
    /// multi-key commit cannot interleave with another process.
    /// Not reentrant. Default: no cross-process exclusion.
    func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T
    /// Async variant whose lock acquisition is cancellable:
    /// cancelling the task while another process holds the
    /// exclusion abandons the wait instead of blocking in it.
    /// Not reentrant. Default: no cross-process exclusion.
    func withExclusiveAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T
}

private enum KeyValueStorageDependencyKey: DependencyKey {
    static let testValue: KeyValueStorage = UnimplementedKeyValueStorage()
    static let liveValue: KeyValueStorage = DirectoryStorage()
}

extension DependencyValues {
    public var keyValueStorage: KeyValueStorage {
        get { self[KeyValueStorageDependencyKey.self] }
        set { self[KeyValueStorageDependencyKey.self] = newValue }
    }
}

extension KeyValueStorage {
    public func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        try body()
    }

    public func withExclusiveAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        try await body()
    }

    public func string(forKey key: String) throws -> String? {
        try data(forKey: key).map {
            try String(data: $0, encoding: .utf8).orThrow(KeyValueStorageError.stringConversionFailure)
        }
    }

    public func setString(_ string: String?, forKey key: String) throws {
        let data = try string.map { try $0.data(using: .utf8).orThrow(KeyValueStorageError.stringConversionFailure) }
        try setData(data, forKey: key)
    }

    public subscript(dataForKey key: String) -> Data? {
        get { try? data(forKey: key) }
        nonmutating set { try? setData(newValue, forKey: key) }
    }

    public subscript(stringForKey key: String) -> String? {
        get { try? string(forKey: key) }
        nonmutating set { try? setString(newValue, forKey: key) }
    }
}

public struct UnimplementedKeyValueStorage: KeyValueStorage {
    public func data(forKey key: String) throws -> Data? {
        unimplemented(placeholder: nil)
    }

    public func setData(_ data: Data?, forKey key: String) throws {
        unimplemented()
    }
}

public struct MemoryKeyValueStorage: KeyValueStorage {

    private let dict = LockIsolated<[String: Data]>([:])
    public init() {}

    public func data(forKey key: String) throws -> Data? {
        dict[key]
    }

    public func setData(_ data: Data?, forKey key: String) throws {
        dict.withValue { $0[key] = data }
    }

}

public struct DirectoryStorage: KeyValueStorage {
    @Dependency(\.persistentDirectory) var directory

    private static let securedDirectories = LockIsolated<Set<String>>([])

    private var base: URL { directory.appendingPathComponent("data") }

    public init() {}

    private func url(for key: String) -> URL {
        base.appendingPathComponent(key)
    }

    /// Creates the base directory if needed and opens the
    /// advisory lock file beside the values it serializes.
    /// Securing permissions is best-effort here so a cached
    /// read does not fail when the directory cannot be
    /// secured; writes still secure strictly in `setData`.
    private func openLockFile() throws -> FileDescriptor {
        let base = base
        if !FileManager.default.fileExists(atPath: base.path) {
            try FileManager.default.createDirectory(
                at: base,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try? Self.secure(base)
        return try FileDescriptor.open(
            FilePath(base.appendingPathComponent(".storage-lock").path),
            .readWrite,
            options: [.create, .noFollow],
            permissions: [.ownerReadWrite]
        )
    }

    public func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        // Failing to lock fails the whole operation rather than
        // committing without exclusion.
        let fd = try openLockFile()
        return try fd.closeAfter {
            try fd.lock(mode: .exclusive)
            return try body()
        }
    }

    public func withExclusiveAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        let fd = try openLockFile()
        // Closing the descriptor releases the lock, including
        // when the wait below is cancelled before acquiring it.
        defer { try? fd.close() }
        // Nonblocking attempts with a cancellable wait, so a
        // cancelled caller stops waiting (and stops retrying
        // after EINTR) instead of blocking in flock while
        // another process holds the exclusion.
        while true {
            try Task.checkCancellation()
            do {
                if try fd.tryLock(mode: .exclusive) { break }
            } catch let error as Errno where error == .interrupted {
                continue
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
        return try await body()
    }

    public func data(forKey key: String) throws -> Data? {
        let base = base
        if FileManager.default.fileExists(atPath: base.path) {
            // best-effort: a failure here shouldn't prevent reading.
            try? Self.secure(base)
        }
        do {
            return try Data(contentsOf: url(for: key))
        } catch let error as NSError where Self.isMissingFile(error) {
            // Genuinely absent is nil; any other read failure
            // (permissions, I/O) propagates so callers never
            // mistake an unreadable value for a missing one.
            return nil
        }
    }

    private static func isMissingFile(_ error: NSError) -> Bool {
        (error.domain == NSCocoaErrorDomain
            && (error.code == NSFileNoSuchFileError
                || error.code == NSFileReadNoSuchFileError))
            || (error.domain == NSPOSIXErrorDomain
                && error.code == Int(ENOENT))
    }

    public func setData(_ data: Data?, forKey key: String) throws {
        let base = base
        let url = url(for: key)
        guard let data else {
            try FileManager.default.removeItem(at: url)
            return
        }

        if !FileManager.default.fileExists(atPath: base.path) {
            try FileManager.default.createDirectory(
                at: base,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try Self.secure(base)

        // write to a fresh 0600 file and rename it into place (for atomicity)
        let temporary = base.appendingPathComponent(".\(key).\(UUID().uuidString).tmp")
        do {
            let fd = try FileDescriptor.open(
                FilePath(temporary.path),
                .writeOnly,
                options: [.create, .exclusiveCreate],
                permissions: [.ownerReadWrite]
            )
            try fd.closeAfter { _ = try fd.writeAll(data) }
            guard rename(temporary.path, url.path) == 0 else { throw Errno(rawValue: errno) }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Restricts `base` to 0700 and the regular files inside it to 0600. Runs once per directory per process.
    private static func secure(_ base: URL) throws {
        let path = base.path
        guard !securedDirectories.value.contains(path) else { return }

        let fileManager = FileManager.default
        do {
            try restrict(path, to: 0o700, fileManager: fileManager)
            for name in try fileManager.contentsOfDirectory(atPath: path) {
                let child = base.appendingPathComponent(name).path
                do {
                    // attributesOfItem doesn't follow symlinks, so this skips anything that isn't a plain file.
                    guard try fileManager.attributesOfItem(atPath: child)[.type] as? FileAttributeType == .typeRegular
                        else { continue }
                    try restrict(child, to: 0o600, fileManager: fileManager)
                } catch let error as NSError where isMissingFile(error) {
                    // Removed by another process mid-scan: there
                    // is nothing left to secure for this child.
                    continue
                }
            }
        } catch let error as NSError where isMissingFile(error) {
            // The directory itself vanished; do not mark it
            // secured, a later access retries.
            return
        }

        securedDirectories.withValue { _ = $0.insert(path) }
    }

    private static func restrict(_ path: String, to permissions: Int, fileManager: FileManager) throws {
        let current = try fileManager.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        guard current != permissions else { return }
        try fileManager.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
    }
}

#if canImport(Security)
import Security

public struct KeychainStorage: KeyValueStorage {

    public let service: String?
    public init(service: String? = nil) {
        self.service = service
    }

    private let lock = NSLock()

    private static func check(_ result: OSStatus, ignoreNotFound: Bool = false) throws {
        if result != errSecSuccess {
            if ignoreNotFound && result == errSecItemNotFound { return }
            let info: [String: Any]?
            if let message = SecCopyErrorMessageString(result, nil) {
                info = [NSLocalizedDescriptionKey: message as String]
            } else {
                info = nil
            }
            throw NSError(domain: NSOSStatusErrorDomain, code: .init(result), userInfo: info)
        }
    }

    private func makeQuery(forKey key: String, _ parameters: [CFString: Any]) -> CFDictionary {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrAccount: key,
            kSecUseDataProtectionKeychain: true,
        ]
        query[kSecAttrService] = service
        query.merge(parameters) { _, b in b }
        return query as CFDictionary
    }

    public func data(forKey key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }

        let query = makeQuery(forKey: key, [
            kSecReturnData: true
        ])

        var result: AnyObject?
        try Self.check(SecItemCopyMatching(query, &result), ignoreNotFound: true)

        return result as? Data
    }

    public func setData(_ data: Data?, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }

        // remove old before setting new value
        try Self.check(SecItemDelete(makeQuery(forKey: key, [:])), ignoreNotFound: true)

        guard let data = data else { return }

        let query = makeQuery(forKey: key, [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock
        ])

        try Self.check(SecItemAdd(query, nil))
    }

}
#endif
