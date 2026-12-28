@_spi(SwiftPMInternal) internal import Basics
internal import TSCBasic
import Foundation
import Dependencies
import XInputTracking

/// Forwards to another file system, recording what SwiftPM reads.
///
/// SwiftPM loads packages on its own threads, so this holds the recorder directly rather
/// than relying on `@Dependency(\.inputRecorder)`.
final class RecordingFileSystem: Basics.FileSystem {
    private let base: any Basics.FileSystem
    private let recorder: InputRecorder

    init(base: any Basics.FileSystem, recorder: InputRecorder) {
        self.base = base
        self.recorder = recorder
    }

    private func probe(_ path: TSCBasic.AbsolutePath) {
        recorder.recordProbe(path.pathString)
    }

    // MARK: Recorded

    func exists(_ path: TSCBasic.AbsolutePath, followSymlink: Bool) -> Bool {
        probe(path)
        return base.exists(path, followSymlink: followSymlink)
    }

    func isDirectory(_ path: TSCBasic.AbsolutePath) -> Bool {
        probe(path)
        return base.isDirectory(path)
    }

    func isFile(_ path: TSCBasic.AbsolutePath) -> Bool {
        probe(path)
        return base.isFile(path)
    }

    func getDirectoryContents(_ path: TSCBasic.AbsolutePath) throws -> [String] {
        do {
            let contents = try base.getDirectoryContents(path)
            recorder.recordListing(path.pathString, filter: .visible, entries: contents)
            return contents
        } catch {
            recorder.recordListing(path.pathString, filter: .visible, entries: nil)
            throw error
        }
    }

    func readFileContents(_ path: TSCBasic.AbsolutePath) throws -> ByteString {
        do {
            let contents = try base.readFileContents(path)
            recorder.recordContents(path.pathString, data: Data(contents.contents))
            return contents
        } catch {
            recorder.recordContents(path.pathString, data: nil)
            throw error
        }
    }

    // SwiftPM writes some inputs itself (e.g. Package.resolved). Record what it wrote, so that
    // the write doesn't look like an external change.

    func writeFileContents(_ path: TSCBasic.AbsolutePath, bytes: ByteString) throws {
        try base.writeFileContents(path, bytes: bytes)
        recordWrite(path, bytes: bytes)
    }

    func writeFileContents(_ path: TSCBasic.AbsolutePath, bytes: ByteString, atomically: Bool) throws {
        try base.writeFileContents(path, bytes: bytes, atomically: atomically)
        recordWrite(path, bytes: bytes)
    }

    private func recordWrite(_ path: TSCBasic.AbsolutePath, bytes: ByteString) {
        recorder.recordProbe(path.pathString, kind: .file)
        recorder.recordContents(path.pathString, data: Data(bytes.contents))
    }

    // MARK: Forwarded

    func isExecutableFile(_ path: TSCBasic.AbsolutePath) -> Bool { base.isExecutableFile(path) }
    func isSymlink(_ path: TSCBasic.AbsolutePath) -> Bool { base.isSymlink(path) }
    func isReadable(_ path: TSCBasic.AbsolutePath) -> Bool { base.isReadable(path) }
    func isWritable(_ path: TSCBasic.AbsolutePath) -> Bool { base.isWritable(path) }
    func itemReplacementDirectories(for path: TSCBasic.AbsolutePath) throws -> [TSCBasic.AbsolutePath] {
        try base.itemReplacementDirectories(for: path)
    }
    func hasAttribute(_ name: FileSystemAttribute, _ path: TSCBasic.AbsolutePath) -> Bool {
        base.hasAttribute(name, path)
    }
    var currentWorkingDirectory: TSCBasic.AbsolutePath? { base.currentWorkingDirectory }
    func changeCurrentWorkingDirectory(to path: TSCBasic.AbsolutePath) throws {
        try base.changeCurrentWorkingDirectory(to: path)
    }
    var homeDirectory: TSCBasic.AbsolutePath { get throws { try base.homeDirectory } }
    var cachesDirectory: TSCBasic.AbsolutePath? { base.cachesDirectory }
    var tempDirectory: TSCBasic.AbsolutePath { get throws { try base.tempDirectory } }
    func createDirectory(_ path: TSCBasic.AbsolutePath) throws { try base.createDirectory(path) }
    func createDirectory(_ path: TSCBasic.AbsolutePath, recursive: Bool) throws {
        try base.createDirectory(path, recursive: recursive)
    }
    func createSymbolicLink(
        _ path: TSCBasic.AbsolutePath, pointingAt destination: TSCBasic.AbsolutePath, relative: Bool
    ) throws {
        try base.createSymbolicLink(path, pointingAt: destination, relative: relative)
    }
    func removeFileTree(_ path: TSCBasic.AbsolutePath) throws { try base.removeFileTree(path) }
    func chmod(_ mode: FileMode, path: TSCBasic.AbsolutePath, options: Set<FileMode.Option>) throws {
        try base.chmod(mode, path: path, options: options)
    }
    func getFileInfo(_ path: TSCBasic.AbsolutePath) throws -> FileInfo { try base.getFileInfo(path) }
    func copy(from sourcePath: TSCBasic.AbsolutePath, to destinationPath: TSCBasic.AbsolutePath) throws {
        try base.copy(from: sourcePath, to: destinationPath)
    }
    func move(from sourcePath: TSCBasic.AbsolutePath, to destinationPath: TSCBasic.AbsolutePath) throws {
        try base.move(from: sourcePath, to: destinationPath)
    }
    func withLock<T>(
        on path: TSCBasic.AbsolutePath, type: FileLock.LockType, blocking: Bool, _ body: () throws -> T
    ) throws -> T {
        try base.withLock(on: path, type: type, blocking: blocking, body)
    }
    func withLock<T>(
        on path: TSCBasic.AbsolutePath, type: FileLock.LockType, blocking: Bool, _ body: () async throws -> T
    ) async throws -> T {
        try await base.withLock(on: path, type: type, blocking: blocking, body)
    }
}
