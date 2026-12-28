import XCLIUtils
import Crypto
import Foundation
import XUtils

struct ProjserverEndpoint: Codable, Sendable {
    var port: Int
    var authentication: Authentication
    /// The project that the server serves.
    var project: String
    /// The server's process ID.
    var pid = ProcessInfo.processInfo.processIdentifier

    struct Authentication: Codable, Sendable {
        var clientToken = Self.newToken()
        var serverToken = Self.newToken()

        private static func newToken() -> String {
            SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        }
    }

    static func read(from url: URL) throws -> Self {
        let endpoint = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
        guard (1...65535).contains(endpoint.port),
              !endpoint.authentication.clientToken.isEmpty,
              !endpoint.authentication.serverToken.isEmpty else {
            throw Console.Error("Invalid project server endpoint at \(url.path)")
        }
        return endpoint
    }

    func write(to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appending(path: "endpoint-\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let descriptor = try FileDescriptor.open(
            FilePath(temporary.path), .writeOnly,
            options: [.create, .exclusiveCreate, .closeOnExec],
            permissions: [.ownerRead, .ownerWrite]
        )
        defer { try? descriptor.close() }
        let handle = FileHandle(fileDescriptor: descriptor.rawValue, closeOnDealloc: false)
        try handle.write(contentsOf: JSONEncoder().encode(self))
        guard rename(temporary.path, url.path) == 0 else { throw Errno(rawValue: errno) }
    }
}
