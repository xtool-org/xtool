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
    case directoryNotWritable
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
    /// Runs `body` for reading, excluding concurrent writers
    /// where the backing store supports it. A read-only
    /// deployment whose store cannot be locked for writing
    /// must still be able to use cached values, so failure to
    /// acquire the lock degrades to an unlocked read instead
    /// of failing; mutation paths keep failing closed through
    /// the exclusive variants above. Not reentrant.
    /// Default: the exclusive variant.
    func withSharedAccess<T>(_ body: () throws -> T) throws -> T
    func withSharedAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T
    /// Validates, strictly, that a mutation can land.
    /// Callers run it under the exclusive access the
    /// mutation itself takes, before destructive or
    /// remote work a later write must complete. Holding
    /// the lock alone does not prove a directory store
    /// can write — an existing lock file can stay
    /// writable in a read-only directory — so that store
    /// also probes an actual write. A store whose values
    /// live elsewhere has no directory prerequisite.
    /// Read paths never call it: securing permissions
    /// there stays best-effort. Default: no prerequisite.
    func preflightMutation() throws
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

    public func withSharedAccess<T>(_ body: () throws -> T) throws -> T {
        try withExclusiveAccess(body)
    }

    public func withSharedAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        try await withExclusiveAccessAsync(body)
    }

    public func preflightMutation() throws {}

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


/// Advisory file lock serializing multi-key commits across
/// processes. The lock is released when the descriptor closes,
/// including on process exit, so a crashed holder cannot wedge
/// other processes. Exclusive acquisition fails closed: a
/// commit that cannot exclude other processes must not run.
/// Shared (read) acquisition degrades to an unlocked read when
/// the lock file cannot be opened, so a read-only deployment
/// can still use cached values; readers tolerate the mixed
/// states an unlocked read may observe.
private struct StorageFileLock {
    let url: URL
    /// Creates the containing directory (writable paths only).
    let prepareDirectory: () throws -> Void

    private func openWritable() throws -> FileDescriptor {
        try prepareDirectory()
        return try FileDescriptor.open(
            FilePath(url.path),
            .readWrite,
            options: [.create, .noFollow],
            permissions: [.ownerReadWrite]
        )
    }

    private func openForShared() -> FileDescriptor? {
        // Prefer an existing lock file opened read-only, so a
        // read-only store needs no write permission. Fall back
        // to creating it when the store is writable.
        if let fd = try? FileDescriptor.open(
            FilePath(url.path), .readOnly, options: [.noFollow]
        ) {
            return fd
        }
        return try? openWritable()
    }

    func withExclusive<T>(_ body: () throws -> T) throws -> T {
        let fd = try openWritable()
        return try fd.closeAfter {
            try fd.lock(mode: .exclusive)
            return try body()
        }
    }

    func withExclusiveAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        let fd = try openWritable()
        defer { try? fd.close() }
        try await acquire(fd, mode: .exclusive)
        return try await body()
    }

    func withShared<T>(_ body: () throws -> T) throws -> T {
        guard let fd = openForShared() else { return try body() }
        return try fd.closeAfter {
            // A lock that cannot be taken degrades to the
            // unlocked read rather than failing it.
            try? fd.lock(mode: .shared)
            return try body()
        }
    }

    func withSharedAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        guard let fd = openForShared() else { return try await body() }
        defer { try? fd.close() }
        // As in the synchronous variant, a lock that cannot
        // be taken degrades to the unlocked read; only
        // cancellation of the wait itself propagates.
        do {
            try await acquire(fd, mode: .shared)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
        }
        return try await body()
    }

    /// Nonblocking attempts with a cancellable wait, so a
    /// cancelled caller stops waiting (and stops retrying
    /// after EINTR) instead of blocking in flock while
    /// another process holds the exclusion.
    private func acquire(
        _ fd: FileDescriptor, mode: FileDescriptor.LockMode
    ) async throws {
        while true {
            try Task.checkCancellation()
            do {
                if try fd.tryLock(mode: mode) { break }
            } catch let error as Errno where error == .interrupted {
                continue
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
    }
}

/// Strict directory prerequisite for mutation: the
/// directory must exist as a directory and be writable
/// and searchable, since values are created, renamed and
/// deleted inside it, and enforces the 0700 a
/// value-holding directory carries on writes.
private func preflightWritableDirectory(
    _ directory: URL
) throws {
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: directory.path) {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
    let attributes = try fileManager.attributesOfItem(
        atPath: directory.path
    )
    guard attributes[.type] as? FileAttributeType == .typeDirectory
    else { throw KeyValueStorageError.directoryNotWritable }
    if attributes[.posixPermissions] as? Int != 0o700 {
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
    }
    guard fileManager.isWritableFile(atPath: directory.path),
          fileManager.isExecutableFile(atPath: directory.path)
    else { throw KeyValueStorageError.directoryNotWritable }
}

public struct DirectoryStorage: KeyValueStorage {
    @Dependency(\.persistentDirectory) var directory

    private static let securedDirectories = LockIsolated<Set<String>>([])

    private var base: URL { directory.appendingPathComponent("data") }

    public init() {}

    private func url(for key: String) -> URL {
        base.appendingPathComponent(key)
    }

    private var fileLock: StorageFileLock {
        StorageFileLock(
            url: base.appendingPathComponent(".storage-lock")
        ) {
            let base = base
            if !FileManager.default.fileExists(atPath: base.path) {
                try FileManager.default.createDirectory(
                    at: base,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
            // Securing permissions is best-effort here so a
            // cached read does not fail when the directory
            // cannot be secured; writes secure strictly.
            try? Self.secure(base)
        }
    }

    public func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        try fileLock.withExclusive(body)
    }

    public func withExclusiveAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        try await fileLock.withExclusiveAsync(body)
    }

    public func withSharedAccess<T>(_ body: () throws -> T) throws -> T {
        try fileLock.withShared(body)
    }

    public func withSharedAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        try await fileLock.withSharedAsync(body)
    }

    public func preflightMutation() throws {
        // Strict, unlike the best-effort securing on reads:
        // a directory or child file whose permissions
        // cannot be secured would fail the write itself,
        // so surface that before any work the write must
        // complete. Forced past the once-per-process cache
        // so a directory made read-only since it was
        // secured is still caught.
        try preflightWritableDirectory(base)
        try Self.secure(base, force: true)
        // Permission checks alone do not prove record
        // bytes can be written — a file-size limit or a
        // full filesystem passes them and fails the real
        // save only after remote work completed. Probe
        // the save's own create/write/rename/remove with
        // a disposable nonempty file, under the caller's
        // exclusive access. The probe reserves nothing:
        // the real save stays fallible.
        let probe = base.appendingPathComponent(
            ".preflight-probe.\(UUID().uuidString).tmp"
        )
        let renamed = probe.appendingPathExtension("renamed")
        do {
            let fd = try FileDescriptor.open(
                FilePath(probe.path),
                .writeOnly,
                options: [.create, .exclusiveCreate, .noFollow],
                permissions: [.ownerReadWrite]
            )
            try fd.closeAfter { _ = try fd.writeAll(Data([0])) }
            guard rename(probe.path, renamed.path) == 0 else {
                throw Errno(rawValue: errno)
            }
            try FileManager.default.removeItem(at: renamed)
        } catch {
            try? FileManager.default.removeItem(at: probe)
            try? FileManager.default.removeItem(at: renamed)
            throw error
        }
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

    /// Restricts `base` to 0700 and the regular files inside it to 0600. Runs once per directory per process unless forced.
    private static func secure(_ base: URL, force: Bool = false) throws {
        let path = base.path
        guard force || !securedDirectories.value.contains(path) else { return }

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

    // One lock for every instance in this process, so record
    // reads serialize with saves here as well as across
    // processes. Recursive because the exclusive/shared
    // wrappers below hold it while the body reads and writes
    // through data(forKey:)/setData.
    private static let lock = NSRecursiveLock()

    /// Keychain items have no compare-and-swap, so multi-key
    /// commits, reset-counter advances and conditional
    /// cleanup serialize on an advisory file lock in a
    /// canonical per-user location, never in the caller's
    /// configured persistent directory: callers sharing one
    /// Keychain namespace but configuring different
    /// directories would otherwise each lock a different
    /// file while writing the same items, and a replacement
    /// could publish across a reset neither side excluded.
    /// One lock file serves every service, including the
    /// nil default: a nil-service query carries no service
    /// constraint and can touch a named service's items, so
    /// partitioning the lock by requested service would let
    /// a default and a named instance write the same items
    /// under different locks. On macOS the location matches
    /// the default persistent directory. The lock file
    /// holds no values. If it cannot be opened, mutation
    /// fails closed and reads degrade to unlocked, exactly
    /// as in DirectoryStorage.
    private var lockDirectory: URL {
        #if os(macOS)
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".config/xtool")
        #else
        (FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory()))
            .appendingPathComponent("xtool")
        #endif
    }

    private var fileLock: StorageFileLock {
        let directory = lockDirectory
        return StorageFileLock(
            url: directory.appendingPathComponent(
                ".keychain-storage-lock"
            )
        ) {
            if !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        }
    }

    public func withExclusiveAccess<T>(_ body: () throws -> T) throws -> T {
        // File lock before the process lock, matching the
        // async wrappers, where the file lock is taken first
        // and the process lock only briefly inside data/setData.
        // The reverse order here could deadlock against an
        // async fetch holding the file lock while waiting for
        // the process lock this wrapper held while waiting
        // for the file lock.
        try fileLock.withExclusive {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return try body()
        }
    }

    public func withExclusiveAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        // No in-process lock across the suspension point: the
        // file lock itself conflicts between separate opens
        // even within one process, so it serializes against
        // synchronous saves here too.
        try await fileLock.withExclusiveAsync(body)
    }

    public func withSharedAccess<T>(_ body: () throws -> T) throws -> T {
        // File lock before the process lock, as above.
        try fileLock.withShared {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            return try body()
        }
    }

    public func withSharedAccessAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        try await fileLock.withSharedAsync(body)
    }

    public func preflightMutation() throws {
        // Values live in the Keychain, not in the
        // directory. The exclusive lock the caller holds
        // already proves the lock file opens, so no
        // directory prerequisite applies here: a
        // searchable-but-unwritable directory must not
        // block a Keychain write that never touches it.
    }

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
        Self.lock.lock()
        defer { Self.lock.unlock() }

        let query = makeQuery(forKey: key, [
            kSecReturnData: true
        ])

        var result: AnyObject?
        try Self.check(SecItemCopyMatching(query, &result), ignoreNotFound: true)

        return result as? Data
    }

    public func setData(_ data: Data?, forKey key: String) throws {
        Self.lock.lock()
        defer { Self.lock.unlock() }

        guard let data = data else {
            // Explicit removal is the only delete: replacing a
            // value must never pass through a state where the
            // key is absent, or an interrupted replacement
            // would lose the previous value — for the reset
            // epoch, absence means the initial authority, so
            // delete-then-add could resurrect a revoked epoch.
            try Self.check(
                SecItemDelete(makeQuery(forKey: key, [:])),
                ignoreNotFound: true
            )
            return
        }

        // Update in place so a failed or interrupted
        // replacement preserves the previous value. Add only
        // when the update reports the item is absent; if a
        // concurrent writer added it meanwhile, update that
        // item instead of failing on the duplicate.
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let query = makeQuery(forKey: key, [:])
        let updateStatus = SecItemUpdate(
            query, attributes as CFDictionary
        )
        if updateStatus == errSecItemNotFound {
            let addStatus = SecItemAdd(
                makeQuery(forKey: key, attributes), nil
            )
            if addStatus == errSecDuplicateItem {
                try Self.check(SecItemUpdate(
                    query, attributes as CFDictionary
                ))
            } else {
                try Self.check(addStatus)
            }
        } else {
            try Self.check(updateStatus)
        }
    }

}
#endif
