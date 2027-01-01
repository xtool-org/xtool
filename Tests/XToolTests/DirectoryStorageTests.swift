import Foundation
import Testing
import Dependencies
import XKit
import XUtils

struct DirectoryStorageTests {
    private let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("DirectoryStorageTests-\(UUID().uuidString)")

    private var dataDirectory: URL { root.appendingPathComponent(".config/xtool/data") }

    private func withStorage<T>(_ body: (DirectoryStorage) throws -> T) rethrows -> T {
        try withDependencies {
            $0.systemDirectories.home = root
        } operation: {
            try body(DirectoryStorage())
        }
    }

    private func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test
    func newValuesArePrivate() throws {
        defer { try? FileManager.default.removeItem(at: root) }

        try withStorage { (storage: DirectoryStorage) throws in
            try storage.setString("secret", forKey: "token")
            #expect(try storage.string(forKey: "token") == "secret")

            try storage.setString("updated", forKey: "token")
            #expect(try storage.string(forKey: "token") == "updated")
        }

        #expect(try permissions(dataDirectory) == 0o700)
        #expect(try permissions(dataDirectory.appendingPathComponent("token")) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dataDirectory.path) == ["token"])
    }

    @Test
    func existingValuesAreMadePrivateOnRead() throws {
        defer { try? FileManager.default.removeItem(at: root) }

        // simulate a directory written by an older version of xtool with umask 022
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dataDirectory.path)
        let file = dataDirectory.appendingPathComponent("token")
        try Data("secret".utf8).write(to: file)
        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

        let value = try withStorage { try $0.string(forKey: "token") }
        #expect(value == "secret")

        #expect(try permissions(dataDirectory) == 0o700)
        #expect(try permissions(file) == 0o600)
    }

    @Test
    func removingValueDeletesFile() throws {
        defer { try? FileManager.default.removeItem(at: root) }

        try withStorage { (storage: DirectoryStorage) throws in
            try storage.setString("secret", forKey: "token")
            try storage.setString(nil, forKey: "token")
            #expect(try storage.string(forKey: "token") == nil)
        }
    }
}
