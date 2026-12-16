import Dependencies
import Foundation
import Testing
import XUtils

struct ProjectCacheDirectoryTests {
    @Test(arguments: [
        ("/workspace", "workspace-c52ddf65534b7b46035084358ab7902b"),
        ("/", "8a5edab282632443219e051e4ade2d1d"),
    ])
    func isNamedAfterTheProjectAndItsPath(project: String, name: String) {
        withDependencies {
            $0.rawCommandEnvironment = ProcessEnvironment(variables: ["XTL_TMPDIR": "/caches"])
        } operation: {
            #expect(d.projectCacheDirectory(for: URL(filePath: project)).path == "/caches/sh.xtool/proj/\(name)")
        }
    }

    @Test(arguments: [
        ("My App", "My-App-"),
        ("My_App.swift", "My_App-swift-"),
        (".hidden", "hidden-"),
        ("Café (2)", "Caf-2-"),
        // only the hash
        ("日本語", ""),
        (String(repeating: "a", count: 100), String(repeating: "a", count: 32) + "-"),
    ])
    func projectNamesAreSanitized(project: String, prefix: String) {
        let name = d.projectCacheDirectory(for: URL(filePath: "/\(project)")).lastPathComponent
        #expect(name.hasPrefix(prefix))
        #expect(name.dropFirst(prefix.count).wholeMatch(of: /[0-9a-f]{32}/) != nil, "\(name)")
    }

    @Test
    func projectAliasesShareADirectoryAndDifferentProjectsDoNot() throws {
        let directory = URL(filePath: "/tmp/xtool-location-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appending(path: "first/project")
        let other = directory.appending(path: "second/project")
        let alias = directory.appending(path: "alias")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        let location = d.projectCacheDirectory(for: project)
        #expect(location == d.projectCacheDirectory(for: alias))
        #expect(location == d.projectCacheDirectory(for: project.appending(path: "../project")))
        #expect(location != d.projectCacheDirectory(for: other))
    }
}
