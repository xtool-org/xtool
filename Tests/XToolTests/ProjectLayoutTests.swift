import ConcurrencyExtras
import CustomDump
import Dependencies
import Foundation
import Testing
import XCLIUtils
import XUtils
@testable import XToolSupport

struct ProjectLayoutTests {
    @Test
    func buildOutputIsLinkedIntoTheProject() throws {
        let temporary = try TemporaryDirectory(name: "ProjectLayout")
        let layout = ProjectLayout(project: temporary.url.appending(path: "App"))
        try layout.prepare()
        #expect(layout.cache.dirExists)
        #expect(!layout.cache.path.hasPrefix(temporary.url.path))
        #expect(try linkDestination(layout) == layout.cache.path)
        // and stays that way
        try layout.prepare()
        #expect(try linkDestination(layout) == layout.cache.path)
    }

    @Test(arguments: [false, true])
    func movedAndCopiedProjectsGetTheirOwnBuildDirectories(isMove: Bool) throws {
        let temporary = try TemporaryDirectory(name: "ProjectLayout")
        let (project, other) = (temporary.url.appending(path: "App"), temporary.url.appending(path: "Other"))
        let original = ProjectLayout(project: project)
        try original.prepare()
        let file = original.cache.appending(path: "output.o")
        try Data().write(to: file)

        if isMove {
            try FileManager.default.moveItem(at: project, to: other)
        } else {
            try FileManager.default.copyItem(at: project, to: other)
        }
        let layout = ProjectLayout(project: other)
        #expect(layout.cache != original.cache)
        #expect(try linkDestination(layout) == original.cache.path)
        try layout.prepare()
        #expect(try linkDestination(layout) == layout.cache.path)
        // replacing the link doesn't affect what it pointed to
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: layout.cache.path).isEmpty)
        if !isMove { #expect(try linkDestination(original) == original.cache.path) }
    }

    @Test
    func copiesOfBuildOutputAreReplacedWithLinks() throws {
        let temporary = try TemporaryDirectory(name: "ProjectLayout")
        let layout = ProjectLayout(project: temporary.url.appending(path: "App"))
        try FileManager.default.createDirectory(
            at: layout.buildLink.appending(path: "DerivedData"), withIntermediateDirectories: true
        )
        try layout.prepare()
        #expect(try linkDestination(layout) == layout.cache.path)
    }

    @Test(arguments: [
        ("/Users/me/My App", ["/^project": "/Users/me/My App", "/^parent": "/Users/me"]),
        // mapping the parent would affect every path
        ("/app", ["/^project": "/app"]),
        // compilers can't parse this
        ("/Users/me/a=b", ["/^parent": "/Users/me"]),
    ])
    func prefixMapHidesWhereTheProjectIs(project: String, expected: [String: String]) {
        let layout = ProjectLayout(project: URL(filePath: project))
        var map = Dictionary(uniqueKeysWithValues: layout.prefixMap.map { ($0.prefix, $0.path) })
        expectNoDifference(map.removeValue(forKey: "/^cache"), layout.cache.path)
        expectNoDifference(map, expected)
    }

    @Test
    func legacyBuildOutputIsRemoved() throws {
        let temporary = try TemporaryDirectory(name: "ProjectLayout")
        let layout = ProjectLayout(project: temporary.url.appending(path: "App"))
        for name in ["DerivedData/Build", "Install/arm64-apple-ios", "HotReload", "App.xcodeproj"] {
            try FileManager.default.createDirectory(
                at: layout.scratch.appending(path: name), withIntermediateDirectories: true
            )
        }
        try layout.prepare()
        // the user might be using the generated project
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: layout.scratch.path)) == ["App.xcodeproj", "build"])
    }

    @Test
    func missingLinksAreNotFatal() throws {
        let temporary = try TemporaryDirectory(name: "ProjectLayout")
        let project = temporary.url.appending(path: "App")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        // so we can't create a directory here
        try Data().write(to: project.appending(path: "xtool"))
        let printed = LockIsolated("")
        try withDependencies {
            $0.out = CommandOutput { data, _, _ in printed.withValue { $0 += String(decoding: data, as: UTF8.self) } }
        } operation: {
            let layout = ProjectLayout(project: project)
            try layout.prepare()
            #expect(layout.cache.dirExists)
        }
        #expect(printed.value.contains("warning: Could not link"))
    }

    private func linkDestination(_ layout: ProjectLayout) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: layout.buildLink.path)
    }
}
