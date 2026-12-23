import Dependencies
import Foundation
import Subprocess
import SwiftyMobileDevice
import XCLIUtils
import XKit
import XUtils

enum TestCaseStatus: String, Codable, Sendable, Equatable {
    case passed
    case failed
    case skipped
}

struct TestFailureDetail: Sendable, Equatable {
    var suite: String
    var name: String
    var message: String
    var file: String?
    var line: Int?
}

struct TestRunRequest: Sendable, Equatable {
    var udid: String
    var connectionType: ConnectionType
    var appBundleID: String
    var testBundleName: String
    var testTargetName: String
    var filters: [String]
    var timeoutSeconds: Double
    var verbose: Bool
}

enum TestRunEvent: Sendable, Equatable, Decodable {
    case sessionStarted(iosVersion: String, deviceName: String)
    case testPlanStarted
    case suiteStarted(name: String)
    case testStarted(suite: String, name: String)
    case testFinished(suite: String, name: String, status: TestCaseStatus, duration: Double)
    case testFailure(suite: String, name: String, message: String, file: String?, line: Int?)
    case suiteFinished(name: String, runCount: Int, failures: Int, skipped: Int, duration: Double)
    case testPlanFinished
    case log(message: String)
    case error(message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case iosVersion
        case deviceName
        case name
        case suite
        case status
        case duration
        case message
        case file
        case line
        case runCount
        case failures
        case skipped
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "sessionStarted":
            self = .sessionStarted(
                iosVersion: try container.decode(String.self, forKey: .iosVersion),
                deviceName: try container.decode(String.self, forKey: .deviceName),
            )
        case "testPlanStarted":
            self = .testPlanStarted
        case "suiteStarted":
            self = .suiteStarted(name: try container.decode(String.self, forKey: .name))
        case "testStarted":
            self = .testStarted(
                suite: try container.decode(String.self, forKey: .suite),
                name: try container.decode(String.self, forKey: .name),
            )
        case "testFinished":
            self = .testFinished(
                suite: try container.decode(String.self, forKey: .suite),
                name: try container.decode(String.self, forKey: .name),
                status: try container.decode(TestCaseStatus.self, forKey: .status),
                duration: try container.decode(Double.self, forKey: .duration),
            )
        case "testFailure":
            self = .testFailure(
                suite: try container.decode(String.self, forKey: .suite),
                name: try container.decode(String.self, forKey: .name),
                message: try container.decode(String.self, forKey: .message),
                file: try container.decodeIfPresent(String.self, forKey: .file),
                line: try container.decodeIfPresent(Int.self, forKey: .line),
            )
        case "suiteFinished":
            self = .suiteFinished(
                name: try container.decode(String.self, forKey: .name),
                runCount: try container.decode(Int.self, forKey: .runCount),
                failures: try container.decode(Int.self, forKey: .failures),
                skipped: try container.decode(Int.self, forKey: .skipped),
                duration: try container.decode(Double.self, forKey: .duration),
            )
        case "testPlanFinished":
            self = .testPlanFinished
        case "log":
            self = .log(message: try container.decode(String.self, forKey: .message))
        case "error":
            self = .error(message: try container.decode(String.self, forKey: .message))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown test event type '\(type)'",
            )
        }
    }
}

struct TestRunSummary: Sendable, Equatable {
    var executedCount = 0
    var passedCount = 0
    var failedCount = 0
    var suiteFailureCount = 0
    var skippedCount = 0
    var duration: Double = 0
    var failures: [TestFailureDetail] = []
    var runnerErrors: [String] = []

    var exitSuccess: Bool {
        failedCount == 0 && suiteFailureCount == 0 && executedCount > 0 && runnerErrors.isEmpty
    }
}

struct TestRunAccumulator: Sendable {
    private(set) var summary = TestRunSummary()
    private(set) var didFinishPlan = false
    private let verbose: Bool

    init(verbose: Bool) {
        self.verbose = verbose
    }

    mutating func consume(_ event: TestRunEvent, out: CommandOutput) {
        switch event {
        case .sessionStarted(let iosVersion, let deviceName):
            out.print("Connected to \(deviceName) (iOS \(iosVersion)) via testmanagerd")
        case .testPlanStarted:
            out.print("Test plan started.")
        case .suiteStarted(let name):
            logVerbose("Suite '\(name)' started", out: out)
        case .testStarted(let suite, let name):
            logVerbose("  -> \(suite)/\(name)", out: out)
        case .testFailure(let suite, let name, let message, let file, let line):
            recordFailure(suite: suite, name: name, message: message, file: file, line: line, out: out)
        case .testFinished(let suite, let name, let status, let duration):
            recordFinished(suite: suite, name: name, status: status, duration: duration, out: out)
        case .suiteFinished(let name, let runCount, let failures, let skipped, let duration):
            if failures > 0 {
                summary.suiteFailureCount += failures
                out.print("  [FAIL] Suite \(name) reported \(failures) failure(s)", stream: .stderr)
            }
            let formatted = String(format: "%.3fs", duration)
            logVerbose(
                "Suite '\(name)' finished: \(runCount) run, \(failures) failed, \(skipped) skipped (\(formatted))",
                out: out,
            )
        case .testPlanFinished:
            didFinishPlan = true
        case .log(let message):
            logVerbose("  [log] \(message)", out: out)
        case .error(let message):
            summary.runnerErrors.append(message)
            out.print("Error: \(message)", stream: .stderr)
        }
    }

    private func logVerbose(_ message: String, out: CommandOutput) {
        if verbose {
            out.print(message)
        }
    }

    private mutating func recordFailure(
        suite: String,
        name: String,
        message: String,
        file: String?,
        line: Int?,
        out: CommandOutput
    ) {
        summary.failures.append(TestFailureDetail(
            suite: suite,
            name: name,
            message: message,
            file: file,
            line: line,
        ))
        let location = Self.formatLocation(file: file, line: line)
        out.print("  [FAIL] \(suite)/\(name)\(location): \(message)")
    }

    private mutating func recordFinished(
        suite: String,
        name: String,
        status: TestCaseStatus,
        duration: Double,
        out: CommandOutput
    ) {
        summary.executedCount += 1
        summary.duration += duration
        let formattedDuration = String(format: "%.3fs", duration)
        switch status {
        case .passed:
            summary.passedCount += 1
            out.print("  [PASS] \(suite)/\(name) (\(formattedDuration))")
        case .failed:
            summary.failedCount += 1
            out.print("  [FAIL] \(suite)/\(name) (\(formattedDuration))")
        case .skipped:
            summary.skippedCount += 1
            out.print("  [SKIP] \(suite)/\(name) (\(formattedDuration))")
        }
    }

    private static func formatLocation(file: String?, line: Int?) -> String {
        guard let file, !file.isEmpty else { return "" }
        let fileName = URL(fileURLWithPath: file).lastPathComponent
        return line.map { " (\(fileName):\($0))" } ?? " (\(fileName))"
    }
}

struct DeviceTestRunner: DependencyKey, Sendable {
    var run: @Sendable (TestRunRequest, @escaping @Sendable (TestRunEvent) -> Void) async throws -> Int32

    static var liveValue: Self {
        Self { request, onEvent in
            try await liveRun(request: request, onEvent: onEvent)
        }
    }

    static var testValue: Self {
        Self { _, _ in
            throw Console.Error("DeviceTestRunner dependency is not configured for tests")
        }
    }

    private struct RunnerPayload: Encodable {
        var udid: String
        var connectionType: String
        var appBundleID: String
        var testBundleName: String
        var testTargetName: String
        var filters: [String]
        var timeoutSeconds: Double
        var verbose: Bool
    }

    static func resolvePythonExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) async throws -> FilePath {
        if let override = environment["XTL_PYMOBILEDEVICE3_PYTHON"], !override.isEmpty {
            guard fileExists(override) else {
                throw Console.Error("XTL_PYMOBILEDEVICE3_PYTHON points to missing executable '\(override)'")
            }
            return FilePath(override)
        }

        let home = d.systemDirectories.home
        let candidates = [
            home.appending(path: ".local/share/xtool/venv/bin/python3").path,
            home.appending(path: ".local/share/pipx/venvs/pymobiledevice3/bin/python3").path,
            home.appending(path: ".local/pipx/venvs/pymobiledevice3/bin/python3").path,
        ]
        if let found = candidates.first(where: fileExists) {
            return FilePath(found)
        }

        if let pmd3Bin = try? await Executable.name("pymobiledevice3").resolveExecutablePath(in: .inherit) {
            let siblingPython = URL(fileURLWithPath: pmd3Bin.string)
                .deletingLastPathComponent()
                .appending(path: "python3")
                .path
            if fileExists(siblingPython) {
                return FilePath(siblingPython)
            }
        }

        if let pythonInPath = try? await Executable.name("python3").resolveExecutablePath(in: .inherit) {
            return pythonInPath
        }

        throw Console.Error("""
        Could not find Python 3 with `pymobiledevice3` installed. \
        Install it into '~/.local/share/xtool/venv' or set XTL_PYMOBILEDEVICE3_PYTHON.
        """)
    }

    static func decodeEventLine(
        _ line: String,
        verbose: Bool,
        decoder: JSONDecoder = JSONDecoder()
    ) -> TestRunEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let trimmedData = trimmed.data(using: .utf8) else { return nil }
        if let event = try? decoder.decode(TestRunEvent.self, from: trimmedData) {
            return event
        }
        return verbose ? .log(message: trimmed) : nil
    }

    private static func liveRun(
        request: TestRunRequest,
        onEvent: @escaping @Sendable (TestRunEvent) -> Void
    ) async throws -> Int32 {
        guard let scriptURL = Bundle.module.url(forResource: "xctest_runner", withExtension: "py") else {
            throw Console.Error("Internal error: xctest_runner.py resource is missing from XToolSupport bundle.")
        }

        let python = try await resolvePythonExecutable()
        let payload = RunnerPayload(
            udid: request.udid,
            connectionType: request.connectionType == .usb ? "usb" : "network",
            appBundleID: request.appBundleID,
            testBundleName: request.testBundleName,
            testTargetName: request.testTargetName,
            filters: request.filters,
            timeoutSeconds: request.timeoutSeconds,
            verbose: request.verbose,
        )
        let inputData = try JSONEncoder().encode(payload)
        let inputString = String(decoding: inputData, as: UTF8.self)

        let result = try await Subprocess.run(
            .path(python),
            arguments: ["-B", scriptURL.path],
            platformOptions: .withGracefulShutDown,
            input: .string(inputString),
            output: .sequence,
            error: .xtoolError(),
        ) { execution in
            let decoder = JSONDecoder()
            // Split strictly on LF so U+0085/U+2028/U+2029 inside JSON strings don't break records.
            for try await line in execution.standardOutput.strings(
                separatedBy: .unicodeScalarSequence(["\n"]),
                bufferingPolicy: .maxLineLength(16 * 1024 * 1024),
            ) {
                if let event = Self.decodeEventLine(line, verbose: request.verbose, decoder: decoder) {
                    onEvent(event)
                }
            }
        }

        switch result.terminationStatus {
        case .exited(let code):
            return code
        case .signaled(let signal):
            return 128 + signal
        }
    }
}

extension DependencyValues {
    var deviceTestRunner: DeviceTestRunner {
        get { self[DeviceTestRunner.self] }
        set { self[DeviceTestRunner.self] = newValue }
    }
}
