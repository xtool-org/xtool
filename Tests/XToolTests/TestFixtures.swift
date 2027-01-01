import Foundation
@testable import XToolSupport

func fixtureURL(_ path: String) -> URL {
    URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/\(path)")
}

extension XToolProject {
    /// An Xcode project whose scratch files live in the current directory rather than next to the fixture.
    static func testXcode(_ container: URL, schema: PackSchema = .default) -> Self {
        .xcode(.init(base: .init(rootDirectory: URL(filePath: "."), schema: schema), container: container))
    }
}

extension ProjectSnapshot {
    /// Runs `body` with this snapshot configured with `parameters`, then closes the configured build.
    func withConfiguredBuild<R>(
        _ parameters: ConfiguredBuild.Parameters,
        _ body: (ConfiguredBuild) async throws -> R
    ) async throws -> R {
        let build = try await ConfiguredBuild(snapshot: self, parameters: parameters)
        do {
            let result = try await body(build)
            await build.close()
            return result
        } catch {
            await build.close()
            throw error
        }
    }
}

extension BuildScope {
    /// A debug scope, for tests that don't care about the configuration.
    static func test(_ targets: Targets = .automatic, triple: String = "arm64-apple-ios") -> BuildScope {
        BuildScope(targets: targets, configuration: .debug, triple: triple)
    }
}
