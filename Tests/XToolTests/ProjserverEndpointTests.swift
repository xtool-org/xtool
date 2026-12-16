import XCLIUtils
import XUtils
@testable import Projserver
import Foundation
import Testing

struct ProjserverEndpointTests {
    @Test
    func publicationIsPrivateAndReplacesStaleEndpoints() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "projserver.json")
        try Data("stale".utf8).write(to: url)
        let endpoint = ProjserverEndpoint(port: 12345, authentication: .init(), project: "/workspace")
        try endpoint.write(to: url)
        let read = try ProjserverEndpoint.read(from: url)
        #expect(read.port == endpoint.port)
        #expect(read.project == endpoint.project)
        #expect(read.pid == ProcessInfo.processInfo.processIdentifier)
        #expect(read.authentication.clientToken == endpoint.authentication.clientToken)
        #expect(read.authentication.serverToken == endpoint.authentication.serverToken)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["projserver.json"])
    }

    @Test
    func concurrentReadersOnlyObserveCompleteEndpoints() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "projserver.json")
        try ProjserverEndpoint(port: 10000, authentication: .init(), project: "/workspace").write(to: url)
        let reader = Task {
            for _ in 0..<100 {
                let read = try ProjserverEndpoint.read(from: url)
                #expect((10000..<10100).contains(read.port))
            }
        }
        defer { reader.cancel() }
        for port in 10000..<10100 {
            try ProjserverEndpoint(port: port, authentication: .init(), project: "/workspace").write(to: url)
        }
        try await reader.value
    }

    @Test(arguments: [0, -1, 65536])
    func invalidPortsAreRejected(port: Int) throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "projserver.json")
        try ProjserverEndpoint(port: port, authentication: .init(), project: "/workspace").write(to: url)
        #expect(throws: Console.Error.self) { try ProjserverEndpoint.read(from: url) }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = URL(filePath: "/tmp/xtool-endpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
