@testable import Projserver
import Dependencies
import Foundation
import Testing
import XUtils

struct ProjserverLocationTests {
    @Test
    func clientUsesTheWorkingDirectory() {
        let (client, expected) = withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": "/caches"])
            $0.workingDirectory = URL(filePath: "/workspace", directoryHint: .isDirectory)
        } operation: {
            (ProjserverClient(options: ProjserverServerOptions()), d.projectCacheDirectory(for: URL(filePath: "/workspace")))
        }
        #expect(client.directory == expected)
        #expect(client.project.path == "/workspace")
    }

    @Test
    func allServersAreFoundByTheirEndpoints() throws {
        let cache = URL(filePath: "/tmp/xtool-location-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        try withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": cache.path])
        } operation: {
            #expect(ProjserverClient.allServers(options: ProjserverServerOptions()).isEmpty)
            for project in ["/first", "/second"] {
                let directory = d.projectCacheDirectory(for: URL(filePath: project))
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try ProjserverEndpoint(port: 1234, authentication: .init(), project: project)
                    .write(to: ProjserverClient.endpointURL(in: directory))
            }
            // a server directory that never published an endpoint
            try FileManager.default.createDirectory(
                at: d.projectCacheDirectory(for: URL(filePath: "/third")), withIntermediateDirectories: true
            )
            let projects = ProjserverClient.allServers(options: ProjserverServerOptions()).map(\.project.path)
            #expect(Set(projects) == ["/first", "/second"])
        }
    }
}
