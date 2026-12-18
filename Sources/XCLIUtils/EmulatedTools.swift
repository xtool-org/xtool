import Foundation
import Dependencies

package struct EmulatedTools: Sendable, TestDependencyKey {
    package var tools: [String: any EmulatedTool]

    package init(_ tools: [any EmulatedTool]) {
        self.tools = Dictionary(
            tools.map { ($0.name, $0) },
            uniquingKeysWith: { $1 },
        )
    }

    package func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult {
        guard let toolPath = commandLine.first else { return .deferred }
        let toolURL = URL(fileURLWithPath: toolPath)
        let toolName = toolURL.lastPathComponent
        guard let tool = tools[toolName] else { return .deferred }
        return try await tool.execute(
            commandLine: commandLine,
            workingDirectory: workingDirectory,
            environment: environment,
        )
    }

    package static let testValue = Self([])
}

extension DependencyValues {
    package var emulatedTools: EmulatedTools {
        get { self[EmulatedTools.self] }
        set { self[EmulatedTools.self] = newValue }
    }
}

package protocol EmulatedTool: Sendable {
    var name: String { get }

    func execute(
        commandLine: [String],
        workingDirectory: String?,
        environment: [String: String]
    ) async throws -> EmulatedToolResult
}

package enum EmulatedToolResult: Sendable {
    case deferred
    case result(status: EmulatedToolExitStatus, stdout: Data, stderr: Data)
}

package enum EmulatedToolExitStatus: Sendable {
    case exit(_ code: Int32)
    case uncaughtSignal(_ signal: Int32)
}
