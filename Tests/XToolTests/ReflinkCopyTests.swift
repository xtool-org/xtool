import Foundation
#if os(Linux)
import Dependencies
import Glibc
#endif
import Testing
import XUtils

@Test func atomicallyCopyItemAndReflinkPreserveContentsAndMode() throws {
    let temp = try TemporaryDirectory(name: "ReflinkCopyTests")
    let fm = FileManager.default
    let srcDir = temp.url.appending(path: "Sample.app", directoryHint: .isDirectory)
    try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
    let payload = Data(repeating: 0xAB, count: 65_536)
    let bin = srcDir.appending(path: "Sample")
    try payload.write(to: bin)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)

    let dstDir = temp.url.appending(path: "Out.app", directoryHint: .isDirectory)
    let staging = temp.url.appending(path: "staging", directoryHint: .isDirectory)
    try fm.atomicallyCopyItem(at: srcDir, to: dstDir, via: staging)
    #expect(try Data(contentsOf: dstDir.appending(path: "Sample")) == payload)
    let perms = try fm.attributesOfItem(atPath: dstDir.appending(path: "Sample").path)[.posixPermissions] as? Int
    #expect(perms == 0o755)

    let singleDst = temp.url.appending(path: "SampleCopy")
    try fm.copyFilePreferringReflink(at: bin, to: singleDst)
    #expect(try Data(contentsOf: singleDst) == payload)
    let singlePerms = try fm.attributesOfItem(atPath: singleDst.path)[.posixPermissions] as? Int
    #expect(singlePerms == 0o755)

    try fm.atomicallyCopyItem(at: bin, to: singleDst, via: staging)
    try Data([0]).write(to: bin)
    #expect(try Data(contentsOf: singleDst) == payload)
    #expect(!staging.fileOrSymlinkExists)

    #if os(Linux)
    // A FIFO has no writer. Probing for reflink support must not wait for one.
    let fifo = temp.url.appending(path: "pipe")
    let copied = temp.url.appending(path: "copied-pipe")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    try fm.atomicallyCopyItem(at: fifo, to: copied, via: staging)
    var info = stat()
    #expect(lstat(copied.path, &info) == 0)
    #expect(info.st_mode & S_IFMT == S_IFIFO)
    #endif
}

#if os(Linux)
@Test func copyFallsBackWhenCpLacksGNUReflinkOption() async throws {
    let temp = try TemporaryDirectory(name: "PortableCopy")
    let cp = temp.url.appending(path: "cp")
    let source = temp.url.appending(path: "source")
    let destination = temp.url.appending(path: "destination")
    let script = """
        #!/bin/sh
        if [ "$1" = "--help" ]; then
            echo "usage: cp [-R] source target"
            exit 0
        fi
        for arg in "$@"; do
            if [ "$arg" = "--reflink=auto" ]; then
                exit 99
            fi
        done
        exec /bin/cp "$@"
        """
    try script.write(to: cp, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cp.path)
    try Data([42]).write(to: source)
    let path = temp.url.path
    try await withDependencies {
        $0.processEnvironment = ProcessEnvironment(variables: ["PATH": path])
    } operation: {
        try await FileManager.default.copyItem(at: source, to: destination, preserveOwner: false)
    }
    #expect(try Data(contentsOf: destination) == Data([42]))
}

@Test func reflinkStripsSpecialModeBitsAndRejectsExistingDestination() throws {
    let temp = try TemporaryDirectory(name: "ReflinkMode")
    let fm = FileManager.default
    let src = temp.url.appending(path: "tool")
    let dst = temp.url.appending(path: "tool-copy")
    try Data(repeating: 0x55, count: 8192).write(to: src)
    try fm.setAttributes([.posixPermissions: 0o6755], ofItemAtPath: src.path)
    try fm.copyFilePreferringReflink(at: src, to: dst)
    let perms = try fm.attributesOfItem(atPath: dst.path)[.posixPermissions] as? Int
    #expect(perms == 0o755)
    #expect(throws: (any Error).self) {
        try fm.copyFilePreferringReflink(at: src, to: dst)
    }
}
#endif
