#if !os(macOS)
import Foundation
import Testing
@testable import XToolSupport

struct AssetCatalogToolTests {
    @Test func reportsVersionForSwiftBuild() async throws {
        // SwiftBuild discovers actool with this invocation, then decodes
        // `com.apple.<tool basename>.version` from stdout.
        let result = try await AssetCatalogTool().execute(
            commandLine: ["/usr/bin/actool", "--version", "--output-format", "xml1"],
            workingDirectory: nil,
            environment: [:],
        )
        guard case .result(.exit(0), let stdout, _) = result else {
            Issue.record("Unexpected result: \(result)")
            return
        }
        let plist = try PropertyListSerialization.propertyList(from: stdout, format: nil) as? [String: Any]
        let version = plist?["com.apple.actool.version"] as? [String: String]
        #expect(version?["bundle-version"] != nil)
        #expect(version?["short-bundle-version"] != nil)
    }

    @Test func compilesCatalogRelativeToWorkingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AssetCatalogTool-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let color = root.appendingPathComponent("Assets.xcassets/Accent.colorset")
        try FileManager.default.createDirectory(at: color, withIntermediateDirectories: true)
        try Data(#"{ "info": { "version": 1, "author": "xcode" } }"#.utf8)
            .write(to: root.appendingPathComponent("Assets.xcassets/Contents.json"))
        try Data("""
        {
          "colors": [{
            "idiom": "universal",
            "color": { "color-space": "srgb", "components": { "red": "1", "green": "0", "blue": "0", "alpha": "1" } }
          }],
          "info": { "version": 1, "author": "xcode" }
        }
        """.utf8).write(to: color.appendingPathComponent("Contents.json"))

        let result = try await AssetCatalogTool().execute(
            commandLine: [
                "actool", "--output-format", "human-readable-text",
                "--accent-color", "Accent",
                "--output-partial-info-plist", "out/partial.plist",
                "--export-dependency-info", "out/deps",
                "--platform", "iphoneos", "--minimum-deployment-target", "17.0",
                "--compile", "out", "Assets.xcassets",
            ],
            workingDirectory: root.path,
            environment: [:],
        )
        guard case .result(.exit(0), let stdout, _) = result else {
            Issue.record("Unexpected result: \(result)")
            return
        }
        #expect(String(decoding: stdout, as: UTF8.self).contains("Assets.car"))
        for file in ["out/Assets.car", "out/partial.plist", "out/deps"] {
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path))
        }
    }

    @Test func reportsErrorsOnStdout() async throws {
        let result = try await AssetCatalogTool().execute(
            commandLine: ["actool", "--bogus-flag"],
            workingDirectory: nil,
            environment: [:],
        )
        guard case .result(.exit(1), let stdout, _) = result else {
            Issue.record("Unexpected result: \(result)")
            return
        }
        #expect(String(decoding: stdout, as: UTF8.self).contains("com.apple.actool.errors"))
    }
}

#endif
