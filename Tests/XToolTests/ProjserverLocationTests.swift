@testable import Projserver
import Dependencies
import Foundation
import Testing
import XUtils

struct ProjserverLocationTests {
    @Test
    func eachProjectHasItsOwnServer() {
        let locations = withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": "/caches"])
        } operation: {
            [URL(filePath: "/workspace"), URL(filePath: "/other")].map(ProjserverClient.directoryURL(for:))
        }
        let root = URL(filePath: "/caches/sh.xtool/proj", directoryHint: .isDirectory)
        #expect(locations[0] == root.appending(path: "c52ddf65534b7b46035084358ab7902b/"))
        #expect(locations[1].deletingLastPathComponent() == root)
        #expect(locations[0] != locations[1])
    }

    @Test
    func clientUsesTheWorkingDirectory() {
        let (client, expected) = withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": "/caches"])
            $0.workingDirectory = URL(filePath: "/workspace", directoryHint: .isDirectory)
        } operation: {
            (ProjserverClient(options: ProjserverServerOptions()), ProjserverClient.directoryURL(for: URL(filePath: "/workspace")))
        }
        #expect(client.directory == expected)
        #expect(client.project.path == "/workspace")
    }

    @Test
    func projectAliasesShareAServerAndDifferentProjectsDoNot() throws {
        let directory = URL(filePath: "/tmp/xtool-location-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appending(path: "first/project")
        let other = directory.appending(path: "second/project")
        let alias = directory.appending(path: "alias")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        let location = ProjserverClient.directoryURL(for: project)
        #expect(location == ProjserverClient.directoryURL(for: alias))
        #expect(location == ProjserverClient.directoryURL(for: project.appending(path: "../project")))
        #expect(location != ProjserverClient.directoryURL(for: other))
    }

    @Test
    func longProjectPathsDoNotLengthenServerPaths() {
        let short = ProjserverClient.directoryURL(for: URL(filePath: "/workspace"))
        let long = ProjserverClient.directoryURL(for: URL(filePath: "/" + String(repeating: "workspace/", count: 100)))
        #expect(short.path.utf8.count == long.path.utf8.count)
        #expect(short != long)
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
                let directory = ProjserverClient.directoryURL(for: URL(filePath: project))
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try ProjserverEndpoint(port: 1234, authentication: .init(), project: project)
                    .write(to: ProjserverClient.endpointURL(in: directory))
            }
            // a server directory that never published an endpoint
            try FileManager.default.createDirectory(
                at: ProjserverClient.directoryURL(for: URL(filePath: "/third")), withIntermediateDirectories: true
            )
            let projects = ProjserverClient.allServers(options: ProjserverServerOptions()).map(\.project.path)
            #expect(Set(projects) == ["/first", "/second"])
        }
    }
}
