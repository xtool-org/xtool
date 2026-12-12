import Foundation
import Testing
@testable import XToolSupport

struct ExutilToolTests {
    @Test func writesEmptyAppExtensionPlist() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExutilToolTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // The shape of Swift Build's call, with the paths shortened.
        try ExutilTool().execute(commandLine: [
            "exutil", "generate-appextension-plist",
            "--module-name", "Report",
            "--sdk-root", "/sdk/iPhoneOS.sdk",
            "--xcode-version", "99T999",
            "--platform-family", "iOS",
            "--deployment-target", "26.0",
            "--bundle-identifier", "com.example.app.Report",
            "--output", "Report-appextension-generated-info.plist",
            "Report.swiftconstvalues",
        ], workingDirectory: directory.path)

        let data = try Data(contentsOf: directory.appendingPathComponent("Report-appextension-generated-info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        #expect((plist as? [String: Any])?.isEmpty == true)
    }

    @Test func rejectsOtherSubcommands() {
        #expect(throws: (any Error).self) {
            try ExutilTool().execute(commandLine: ["exutil", "validate"], workingDirectory: nil)
        }
    }
}
