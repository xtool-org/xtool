import ArgumentParser
import ConcurrencyExtras
import CustomDump
import Dependencies
import DependenciesTestSupport
import Foundation
import Testing
import XcodeProjects
import XCLIUtils
import XPIF
import XUtils
@testable import XToolSupport

struct DevTestCommandTests {
    @Test func parsesValidTestOptions() throws {
        let cmd = try DevTestCommand.parse([
            "--usb",
            "--udid", "00008110-001064AA26C2401E",
            "--scheme", "beaverly",
            "--filter", "APIConfigurationTests",
            "--filter", "DateTests/formatsISO",
            "--timeout", "90",
            "--verbose",
            "--configuration", "release",
        ])

        #expect(cmd.connectionOptions.search == .usb)
        #expect(cmd.connectionOptions.base.udid == "00008110-001064AA26C2401E")
        #expect(cmd.packOptions.scheme == "beaverly")
        expectNoDifference(cmd.filter, ["APIConfigurationTests", "DateTests/formatsISO"])
        #expect(cmd.timeout == 90)
        #expect(cmd.packOptions.verbose == true)
        #expect(cmd.packOptions.configuration == .release)
    }

    @Test func usesDefaultOptionsWhenOmitted() throws {
        let cmd = try DevTestCommand.parse([])
        #expect(cmd.filter.isEmpty)
        #expect(cmd.timeout == 300)
        #expect(cmd.connectionOptions.search == .all)
        #expect(cmd.connectionOptions.base.udid == nil)
        #expect(cmd.packOptions.configuration == .debug)
        #expect(cmd.packOptions.verbose == false)
    }

    @Test(arguments: ["", "   ", "\n\t"])
    func rejectsEmptyFilterOption(rawFilter: String) throws {
        let error = #expect(throws: (any Error).self) {
            try DevTestCommand.parse(["--filter", rawFilter])
        }
        #expect(error.map { DevTestCommand.message(for: $0) }?.contains("must not be empty") == true)

        var cmd = try DevTestCommand.parse([])
        cmd.filter = [rawFilter]
        #expect(throws: ValidationError.self) {
            try cmd.validate()
        }
    }

    @Test(arguments: [0.0, -1.0, -60.0])
    func rejectsNonPositiveTimeout(timeout: Double) throws {
        let error = #expect(throws: (any Error).self) {
            try DevTestCommand.parse(["--timeout=\(timeout)"])
        }
        #expect(error.map { DevTestCommand.message(for: $0) }?.contains("must be greater than 0") == true)

        var cmd = try DevTestCommand.parse([])
        cmd.timeout = timeout
        #expect(throws: ValidationError.self) {
            try cmd.validate()
        }
    }

    @Test func decodesAllTestRunEventsIncludingUnicodeAndSpecialCharacters() throws {
        let payloads = [
            #"{"type":"sessionStarted","iosVersion":"27.2.1","deviceName":"Vitalii's iPhone"}"#,
            #"{"type":"testPlanStarted"}"#,
            #"{"type":"suiteStarted","name":"APIConfiguration & Environment Tests (v2)"}"#,
            #"{"type":"testStarted","suite":"Suite [One]","name":"parses(rawValue: \"a/b\")"}"#,
            #"{"type":"testFinished","suite":"Suite [One]","name":"parses(rawValue: \"a/b\")","status":"passed","duration":0.012}"#,
            #"{"type":"testFailure","suite":"S","name":"f()","message":"Expected 1 == 2","file":"/tmp/F.swift","line":42}"#,
            #"{"type":"testFailure","suite":"S","name":"g()","message":"Assertion failed","file":null,"line":null}"#,
            #"{"type":"testFinished","suite":"Suite [One]","name":"skippedCase()","status":"skipped","duration":0.0}"#,
            #"{"type":"suiteFinished","name":"Suite [One]","runCount":3,"failures":1,"skipped":1,"duration":0.5}"#,
            #"{"type":"testPlanFinished"}"#,
            #"{"type":"log","message":"debug line"}"#,
            #"{"type":"error","message":"testmanagerd disconnected"}"#,
        ]

        let decoder = JSONDecoder()
        let decoded = try payloads.map { payload in
            try decoder.decode(TestRunEvent.self, from: Data(payload.utf8))
        }

        expectNoDifference(decoded[0], .sessionStarted(iosVersion: "27.2.1", deviceName: "Vitalii's iPhone"))
        expectNoDifference(decoded[1], .testPlanStarted)
        expectNoDifference(decoded[2], .suiteStarted(name: "APIConfiguration & Environment Tests (v2)"))
        expectNoDifference(decoded[4], .testFinished(
            suite: "Suite [One]",
            name: #"parses(rawValue: "a/b")"#,
            status: .passed,
            duration: 0.012,
        ))
        expectNoDifference(decoded[5], .testFailure(
            suite: "S",
            name: "f()",
            message: "Expected 1 == 2",
            file: "/tmp/F.swift",
            line: 42,
        ))
        expectNoDifference(decoded[6], .testFailure(
            suite: "S",
            name: "g()",
            message: "Assertion failed",
            file: nil,
            line: nil,
        ))
        expectNoDifference(decoded[7], .testFinished(
            suite: "Suite [One]",
            name: "skippedCase()",
            status: .skipped,
            duration: 0.0,
        ))
        expectNoDifference(decoded[9], .testPlanFinished)
        expectNoDifference(decoded[11], .error(message: "testmanagerd disconnected"))
    }

    @Test func rejectsUnknownTestRunEventType() throws {
        let data = Data(#"{"type":"unexpectedEvent"}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(TestRunEvent.self, from: data)
        }
    }

    @Test func accumulatesPassingSuiteAndProducesPassingOutcome() throws {
        let captured = LockIsolated<[String]>([])
        let out = CommandOutput(write: { data, _, _ in
            captured.withValue { $0.append(String(decoding: data, as: UTF8.self)) }
        })

        var accumulator = TestRunAccumulator(verbose: false)
        accumulator.consume(.sessionStarted(iosVersion: "27.2.1", deviceName: "iPhone"), out: out)
        accumulator.consume(.testPlanStarted, out: out)
        accumulator.consume(.suiteStarted(name: "APIConfigurationTests"), out: out)
        accumulator.consume(.testFinished(
            suite: "APIConfigurationTests",
            name: "productionDefaultsAreValidAndNotNgrok()",
            status: .passed,
            duration: 0.004,
        ), out: out)
        accumulator.consume(.testFinished(
            suite: "APIConfigurationTests",
            name: "validates[0]: тест — 🚀",
            status: .passed,
            duration: 0.006,
        ), out: out)
        accumulator.consume(.testPlanFinished, out: out)

        #expect(accumulator.didFinishPlan == true)
        #expect(accumulator.summary.executedCount == 2)
        #expect(accumulator.summary.passedCount == 2)
        #expect(accumulator.summary.failedCount == 0)
        #expect(accumulator.summary.skippedCount == 0)
        #expect(accumulator.summary.exitSuccess == true)

        try DevTestCommand.validateOutcome(
            runnerExitCode: 0,
            summary: accumulator.summary,
            didFinishPlan: accumulator.didFinishPlan,
            out: out,
        )

        let combined = captured.value.joined()
        #expect(combined.contains("[PASS] APIConfigurationTests/productionDefaultsAreValidAndNotNgrok()"))
        #expect(combined.contains("[PASS] APIConfigurationTests/validates[0]: тест — 🚀"))
    }

    @Test func reportsFailedTestLocationAndThrowsNonZeroExitCode() throws {
        let stdoutLines = LockIsolated<[String]>([])
        let out = CommandOutput(write: { data, _, _ in
            stdoutLines.withValue { $0.append(String(decoding: data, as: UTF8.self)) }
        })

        var accumulator = TestRunAccumulator(verbose: false)
        accumulator.consume(.testPlanStarted, out: out)
        accumulator.consume(.testFailure(
            suite: "APIConfigurationTests",
            name: "productionDefaultsAreValidAndNotNgrok()",
            message: "Expectation failed: config.isNgrok == true",
            file: "/home/safo/iosproj/beaverly-ios/beaverlyTests/APIConfigurationTests.swift",
            line: 15,
        ), out: out)
        accumulator.consume(.testFinished(
            suite: "APIConfigurationTests",
            name: "productionDefaultsAreValidAndNotNgrok()",
            status: .failed,
            duration: 0.002,
        ), out: out)
        accumulator.consume(.testPlanFinished, out: out)

        #expect(accumulator.summary.failedCount == 1)
        #expect(accumulator.summary.exitSuccess == false)
        let output = stdoutLines.value.joined()
        let expectedPrefix = "[FAIL] APIConfigurationTests/productionDefaultsAreValidAndNotNgrok() (APIConfigurationTests.swift:15)"
        #expect(output.contains(expectedPrefix))

        #expect(throws: ExitCode.self) {
            try DevTestCommand.validateOutcome(
                runnerExitCode: 0,
                summary: accumulator.summary,
                didFinishPlan: accumulator.didFinishPlan,
                out: out,
            )
        }
    }

    @Test func failsOutcomeOnSuiteLevelFailuresAfterPassingTests() throws {
        let stderrLines = LockIsolated<[String]>([])
        let out = CommandOutput(write: { data, stream, _ in
            if stream == .stderr {
                stderrLines.withValue { $0.append(String(decoding: data, as: UTF8.self)) }
            }
        })

        var accumulator = TestRunAccumulator(verbose: false)
        accumulator.consume(.testPlanStarted, out: out)
        accumulator.consume(.testFinished(
            suite: "TeardownSuite",
            name: "testPasses",
            status: .passed,
            duration: 0.01,
        ), out: out)
        accumulator.consume(.suiteFinished(
            name: "TeardownSuite",
            runCount: 1,
            failures: 1,
            skipped: 0,
            duration: 0.02,
        ), out: out)
        accumulator.consume(.testPlanFinished, out: out)

        #expect(accumulator.summary.failedCount == 0)
        #expect(accumulator.summary.suiteFailureCount == 1)
        #expect(accumulator.summary.exitSuccess == false)
        #expect(stderrLines.value.joined().contains("Suite TeardownSuite reported 1 failure(s)"))
        #expect(throws: ExitCode.self) {
            try DevTestCommand.validateOutcome(
                runnerExitCode: 0,
                summary: accumulator.summary,
                didFinishPlan: accumulator.didFinishPlan,
                out: out,
            )
        }
    }

    @Test func failsOutcomeOnZeroExecutedTestsIncompletePlanOrRunnerDisconnect() throws {
        let stderrLines = LockIsolated<[String]>([])
        let out = CommandOutput(write: { data, stream, _ in
            if stream == .stderr {
                stderrLines.withValue { $0.append(String(decoding: data, as: UTF8.self)) }
            }
        })

        // Zero tests executed (boundary)
        var zeroAcc = TestRunAccumulator(verbose: false)
        zeroAcc.consume(.testPlanStarted, out: out)
        zeroAcc.consume(.testPlanFinished, out: out)
        #expect(zeroAcc.summary.executedCount == 0)
        #expect(zeroAcc.summary.exitSuccess == false)
        #expect(throws: ExitCode.self) {
            try DevTestCommand.validateOutcome(
                runnerExitCode: 0,
                summary: zeroAcc.summary,
                didFinishPlan: zeroAcc.didFinishPlan,
                out: out,
            )
        }
        #expect(stderrLines.value.joined().contains("0 tests were executed"))

        // testmanagerd disconnect / runner error after a passing test
        var disconnectAcc = TestRunAccumulator(verbose: false)
        disconnectAcc.consume(.testPlanStarted, out: out)
        disconnectAcc.consume(.testFinished(
            suite: "SuiteA",
            name: "caseA()",
            status: .passed,
            duration: 0.01,
        ), out: out)
        disconnectAcc.consume(.error(message: "DTX connection dropped"), out: out)
        #expect(disconnectAcc.summary.runnerErrors == ["DTX connection dropped"])
        #expect(disconnectAcc.summary.exitSuccess == false)
        #expect(throws: ExitCode.self) {
            try DevTestCommand.validateOutcome(
                runnerExitCode: 0,
                summary: disconnectAcc.summary,
                didFinishPlan: disconnectAcc.didFinishPlan,
                out: out,
            )
        }

        // Session ended abruptly before testPlanFinished
        #expect(throws: ExitCode.self) {
            try DevTestCommand.validateOutcome(
                runnerExitCode: 0,
                summary: TestRunSummary(executedCount: 1, passedCount: 1),
                didFinishPlan: false,
                out: out,
            )
        }

        // Non-zero runner exit code propagates
        let caught = #expect(throws: ExitCode.self) {
            try DevTestCommand.validateOutcome(
                runnerExitCode: 2,
                summary: zeroAcc.summary,
                didFinishPlan: false,
                out: out,
            )
        }
        #expect(caught?.rawValue == 2)
    }

    @Test func embedsTestBundleAndStripsDsymBeforeSigning() throws {
        let temporary = try TemporaryDirectory(name: "EmbedXCTest")
        let staging = temporary.url.appending(path: "stage")
        let builtTest = temporary.url.appending(path: "Built/AppTests.xctest")
        let appOutput = temporary.url.appending(path: "xtool/App.app")
        let pluginsDir = appOutput.appending(path: "PlugIns", directoryHint: .isDirectory)
        let staleDsym = pluginsDir.appending(path: "AppTests.xctest.dSYM", directoryHint: .isDirectory)

        try FileManager.default.createDirectory(at: builtTest, withIntermediateDirectories: true)
        try Data("binary".utf8).write(to: builtTest.appending(path: "AppTests"))
        try FileManager.default.createDirectory(at: staleDsym, withIntermediateDirectories: true)
        try Data("dwarf".utf8).write(to: staleDsym.appending(path: "AppTests"))

        let embedded = try ProjectBuildOperation.prepareEmbeddedTestBundle(
            appOutput: appOutput,
            fullProductName: "AppTests.xctest",
            builtBundleURL: builtTest,
            stagingDir: staging,
        )

        #expect(embedded.path == pluginsDir.appending(path: "AppTests.xctest").path)
        #expect(FileManager.default.fileExists(atPath: embedded.appending(path: "AppTests").path))
        #expect(!FileManager.default.fileExists(atPath: staleDsym.path))
    }

    @Test func throwsWhenExpectedBuiltTestBundleIsMissing() throws {
        let temporary = try TemporaryDirectory(name: "MissingXCTest")
        #expect(throws: Console.Error.self) {
            try ProjectBuildOperation.prepareEmbeddedTestBundle(
                appOutput: temporary.url.appending(path: "App.app"),
                fullProductName: "AppTests.xctest",
                builtBundleURL: temporary.url.appending(path: "Missing/AppTests.xctest"),
                stagingDir: temporary.url.appending(path: "stage"),
            )
        }
    }

    @Test func describesUnitTestTargetWithAndWithoutScheme() async throws {
        let temporary = try TemporaryDirectory(name: "UnitTestDescribe")
        let projectURL = try createSampleProjectWithTests(in: temporary.url, unitTestCount: 1)

        let project = XToolProject.testXcode(projectURL)
        let runDesc = try await project.describe(configuration: .debug, triple: "arm64-apple-ios", purpose: .run)
        #expect(runDesc.purpose == .run)
        #expect(runDesc.targetSelection?.unitTest == nil)

        let testDesc = try await project.describe(configuration: .debug, triple: "arm64-apple-ios", purpose: .test)
        #expect(testDesc.purpose == .test)
        let selection = try #require(testDesc.targetSelection)
        #expect(selection.unitTest != nil)
        #expect(selection.buildTargets.count == 2)
        if let unitTest = selection.unitTest {
            #expect(selection.buildTargets.contains(unitTest))
        }

        let schemeDesc = try await project.describe(
            configuration: .debug,
            triple: "arm64-apple-ios",
            scheme: "App",
            purpose: .test,
        )
        let schemeSelection = try #require(schemeDesc.targetSelection)
        #expect(schemeSelection.unitTest == selection.unitTest)
    }

    @Test func rejectsMissingOrAmbiguousUnitTestTargets() async throws {
        let temporary = try TemporaryDirectory(name: "InvalidUnitTestDescribe")
        let noTestProject = XToolProject.testXcode(fixtureURL("Projects").appending(path: "App.xcodeproj"))
        await #expect(throws: Console.Error.self) {
            try await noTestProject.describe(configuration: .debug, triple: "arm64-apple-ios", purpose: .test)
        }

        let ambiguousURL = try createSampleProjectWithTests(in: temporary.url, unitTestCount: 2)
        let ambiguousProject = XToolProject.testXcode(ambiguousURL)
        await #expect(throws: Console.Error.self) {
            try await ambiguousProject.describe(configuration: .debug, triple: "arm64-apple-ios", purpose: .test)
        }
    }

    @Test func rejectsSkippedSchemeTestableWithoutWorkspaceFallback() async throws {
        let temporary = try TemporaryDirectory(name: "SkippedTestableDescribe")
        let projectURL = try createSampleProjectWithTests(in: temporary.url, unitTestCount: 1)
        let schemeURL = projectURL.appending(path: "xcshareddata/xcschemes/App.xcscheme")
        let xml = try String(contentsOf: schemeURL, encoding: .utf8)
            .replacingOccurrences(of: "skipped = \"NO\"", with: "skipped = \"YES\"")
            .replacingOccurrences(of: "skipped=\"NO\"", with: "skipped=\"YES\"")
        try xml.write(to: schemeURL, atomically: true, encoding: .utf8)

        let project = XToolProject.testXcode(projectURL)
        await #expect(throws: Console.Error.self) {
            try await project.describe(
                configuration: .debug,
                triple: "arm64-apple-ios",
                scheme: "App",
                purpose: .test,
            )
        }
    }

    @Test func rejectsMismatchedTestHostAndBundleLoader() async throws {
        let temporary = try TemporaryDirectory(name: "MismatchedTestHost")
        let projectURL = try createSampleProjectWithTests(
            in: temporary.url,
            unitTestCount: 1,
            testHostOverride: "$(BUILT_PRODUCTS_DIR)/OtherApp.app/OtherApp",
        )
        let project = XToolProject.testXcode(projectURL)
        await #expect(throws: Console.Error.self) {
            try await project.describe(
                configuration: .debug,
                triple: "arm64-apple-ios",
                scheme: "App",
                purpose: .test,
            )
        }

        let loaderDir = temporary.url.appending(path: "LoaderMismatch")
        try FileManager.default.createDirectory(at: loaderDir, withIntermediateDirectories: true)
        let loaderProjectURL = try createSampleProjectWithTests(
            in: loaderDir,
            unitTestCount: 1,
            bundleLoaderOverride: "$(BUILT_PRODUCTS_DIR)/OtherApp.app/OtherApp",
        )
        let loaderProject = XToolProject.testXcode(loaderProjectURL)
        await #expect(throws: Console.Error.self) {
            try await loaderProject.describe(
                configuration: .debug,
                triple: "arm64-apple-ios",
                purpose: .test,
            )
        }

        // Multiple unit test candidates where only AppTests matches App.app's TEST_HOST
        let multiDir = temporary.url.appending(path: "MultiSelect")
        try FileManager.default.createDirectory(at: multiDir, withIntermediateDirectories: true)
        let multiProjectURL = try createSampleProjectWithTests(
            in: multiDir,
            unitTestCount: 2,
            extraTestHostOverride: "$(BUILT_PRODUCTS_DIR)/OtherApp.app/OtherApp",
            extraDependencies: [],
        )
        let multiDesc = try await XToolProject.testXcode(multiProjectURL).describe(
            configuration: .debug,
            triple: "arm64-apple-ios",
            purpose: .test,
        )
        let multiTargets = multiDesc.basePIF.workspace.projects.flatMap(\.targets)
        let appTests = try #require(multiTargets.first { $0.common.name == "AppTests" })
        #expect(multiDesc.targetSelection?.unitTest == appTests.id)
    }

    @Test func validatesTestHostOnlyForActiveConfiguration() async throws {
        let temporary = try TemporaryDirectory(name: "ActiveConfigTestHost")
        let projectURL = try createSampleProjectWithTests(
            in: temporary.url,
            unitTestCount: 1,
            releaseTestHostOverride: "$(BUILT_PRODUCTS_DIR)/OtherApp.app/OtherApp",
        )
        let project = XToolProject.testXcode(projectURL)

        let debugDesc = try await project.describe(
            configuration: .debug,
            triple: "arm64-apple-ios",
            scheme: "App",
            purpose: .test,
        )
        #expect(debugDesc.targetSelection?.unitTest != nil)

        await #expect(throws: Console.Error.self) {
            try await project.describe(
                configuration: .release,
                triple: "arm64-apple-ios",
                scheme: "App",
                purpose: .test,
            )
        }
    }

    @Test func decodesEventLinesPreservingUnicodeLineSeparatorsInJSON() throws {
        let rawLine =
            #"{"type":"testFailure","suite":"MySuite","name":"testUnicode","message":"bad"#
            + "\u{0085}line\u{2028}and\u{2029}sep"
            + #"","file":"/tmp/Test.swift","line":42}"#
        let event = DeviceTestRunner.decodeEventLine(rawLine, verbose: false)
        #expect(event == .testFailure(
            suite: "MySuite",
            name: "testUnicode",
            message: "bad\u{0085}line\u{2028}and\u{2029}sep",
            file: "/tmp/Test.swift",
            line: 42,
        ))
    }

    @Test(.dependencies { $0.out.write = { _, _, _ in } })
    func rejectsTestPurposeForSwiftPackage() async throws {
        let temporary = try TemporaryDirectory(name: "SwiftPMTestReject")
        try Data("// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: \"Lib\")\n".utf8)
            .write(to: temporary.url.appending(path: "Package.swift"))
        let project = try await XToolProject.discover(start: temporary.url)
        await #expect(throws: Console.Error.self) {
            try await project.describe(configuration: .debug, triple: "arm64-apple-ios", purpose: .test)
        }
    }

    @Test func resolvesPythonExecutableFromEnvOrVenv() async throws {
        let overridePath = "/custom/venv/bin/python3"
        let resolvedOverride = try await DeviceTestRunner.resolvePythonExecutable(
            environment: ["XTL_PYMOBILEDEVICE3_PYTHON": overridePath],
            fileExists: { $0 == overridePath },
        )
        #expect(resolvedOverride.string == overridePath)

        await #expect(throws: Console.Error.self) {
            try await DeviceTestRunner.resolvePythonExecutable(
                environment: ["XTL_PYMOBILEDEVICE3_PYTHON": "/missing/python3"],
                fileExists: { _ in false },
            )
        }

        let defaultVenv = d.systemDirectories.home
            .appending(path: ".local/share/xtool/venv/bin/python3")
            .path
        let resolvedVenv = try await DeviceTestRunner.resolvePythonExecutable(
            environment: [:],
            fileExists: { $0 == defaultVenv },
        )
        #expect(resolvedVenv.string == defaultVenv)
    }

    private func createSampleProjectWithTests(
        in directory: URL,
        unitTestCount: Int,
        testHostOverride: String? = nil,
        bundleLoaderOverride: String? = nil,
        releaseTestHostOverride: String? = nil,
        extraTestHostOverride: String? = nil,
        extraDependencies: [String] = ["App"]
    ) throws -> URL {
        let projectURL = directory.appending(path: "Sample.xcodeproj")
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        try Data("import Foundation\n".utf8).write(to: directory.appending(path: "App.swift"))
        try Data("import Testing\n".utf8).write(to: directory.appending(path: "AppTests.swift"))

        let xcproj = sampleProjectSpec(
            unitTestCount: unitTestCount,
            testHostOverride: testHostOverride,
            bundleLoaderOverride: bundleLoaderOverride,
            releaseTestHostOverride: releaseTestHostOverride,
            extraTestHostOverride: extraTestHostOverride,
            extraDependencies: extraDependencies,
        )
        try Data(xcproj.utf8).write(to: projectURL.appending(path: "project.xcproj"))

        let appRef = XcodeScheme.TargetReference(
            projectURL: projectURL,
            objectID: "T10000000000000000000001",
            name: "App",
            buildableName: "App.app",
        )
        let testRef = XcodeScheme.TargetReference(
            projectURL: projectURL,
            objectID: "T20000000000000000000002",
            name: "AppTests",
            buildableName: "AppTests.xctest",
        )
        let scheme = XcodeScheme(
            name: "App",
            buildTargets: [appRef],
            testTargets: [testRef],
            runnable: appRef,
        )
        try scheme.write(in: projectURL, shared: true)
        return projectURL
    }

    private func sampleProjectSpec(
        unitTestCount: Int,
        testHostOverride: String? = nil,
        bundleLoaderOverride: String? = nil,
        releaseTestHostOverride: String? = nil,
        extraTestHostOverride: String? = nil,
        extraDependencies: [String] = ["App"]
    ) -> String {
        let extraProduct = extraUnitTestProductJSON(count: unitTestCount)
        let extraTarget = extraUnitTestTargetJSON(
            count: unitTestCount,
            testHostOverride: extraTestHostOverride,
            dependencies: extraDependencies,
        )
        let testHost = testHostOverride ?? "$(BUILT_PRODUCTS_DIR)/App.app/App"
        let bundleLoader = bundleLoaderOverride ?? "$(TEST_HOST)"
        let releaseConfigEntry = releaseTestHostOverride == nil
            ? ""
            : ", { \"id\": \"CF0000000000000000000002\", \"name\": \"Release\" }"
        let releaseTestHostEntry = releaseTestHostOverride.map {
            ",\n                \"TEST_HOST[config=Release]\": \"\($0)\""
        } ?? ""
        return """
        {
          "id": "PR0000000000000000000001",
          "root-group-debug-id": "RG0000000000000000000001",
          "configuration-list-debug-id": "CL0000000000000000000001",
          "default-configuration": "Debug",
          "configurations": [{ "id": "CF0000000000000000000001", "name": "Debug" }\(releaseConfigEntry)],
          "localizations": { "development": "en", "supported": [ "Base" ] },
          "files": [
            {
              "path": "App.swift",
              "id": "FL0000000000000000000001",
              "target-membership": [
                { "id": "FM0000000000000000000001", "build-phase": "id:BP0000000000000000000001" }
              ]
            },
            {
              "path": "AppTests.swift",
              "id": "FL0000000000000000000002",
              "target-membership": [
                { "id": "FM0000000000000000000002", "build-phase": "id:BP0000000000000000000002" }
              ]
            },
            {
              "kind": "group",
              "id": "PG0000000000000000000001",
              "name": "Products",
              "children": [
                {
                  "path": "<PRODUCTS>/App.app",
                  "id": "P10000000000000000000001",
                  "type": "wrapper.application",
                  "index": false
                },
                {
                  "path": "<PRODUCTS>/AppTests.xctest",
                  "id": "P20000000000000000000002",
                  "type": "wrapper.cfbundle",
                  "index": false
                }\(extraProduct)
              ]
            }
          ],
          "targets": [
            {
              "name": "App",
              "id": "T10000000000000000000001",
              "configuration-list-debug-id": "CL0000000000000000000002",
              "product": "id:P10000000000000000000001",
              "product-type": "application",
              "dependencies": [],
              "build-phases": [{ "kind": "compile-sources", "id": "BP0000000000000000000001" }],
              "build-settings": {
                "PRODUCT_BUNDLE_IDENTIFIER": "sh.xtool.examples.App",
                "PRODUCT_NAME": "$(TARGET_NAME)"
              }
            },
            {
              "name": "AppTests",
              "id": "T20000000000000000000002",
              "configuration-list-debug-id": "CL0000000000000000000003",
              "product": "id:P20000000000000000000002",
              "product-type": "bundle.unit-test",
              "dependencies": [ "App" ],
              "build-phases": [{ "kind": "compile-sources", "id": "BP0000000000000000000002" }],
              "build-settings": {
                "BUNDLE_LOADER": "\(bundleLoader)",
                "PRODUCT_BUNDLE_IDENTIFIER": "sh.xtool.examples.AppTests",
                "PRODUCT_NAME": "$(TARGET_NAME)",
                "TEST_HOST": "\(testHost)"\(releaseTestHostEntry)
              }
            }\(extraTarget)
          ],
          "build-settings": {
            "IPHONEOS_DEPLOYMENT_TARGET": "17.0",
            "SDKROOT": "iphoneos",
            "SWIFT_VERSION": "6.0"
          },
          "products-group": "id:PG0000000000000000000001",
          "last-upgrade": "16.0"
        }
        """
    }

    private func extraUnitTestProductJSON(count: Int) -> String {
        guard count > 1 else { return "" }
        return """
        , {
          "path": "<PRODUCTS>/ExtraTests.xctest",
          "id": "P30000000000000000000003",
          "type": "wrapper.cfbundle",
          "index": false
        }
        """
    }

    private func extraUnitTestTargetJSON(
        count: Int,
        testHostOverride: String? = nil,
        dependencies: [String] = ["App"]
    ) -> String {
        guard count > 1 else { return "" }
        let testHost = testHostOverride ?? "$(BUILT_PRODUCTS_DIR)/App.app/App"
        let depsJSON = dependencies.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        , {
          "name": "ExtraTests",
          "id": "T30000000000000000000003",
          "configuration-list-debug-id": "CL0000000000000000000004",
          "product": "id:P30000000000000000000003",
          "product-type": "bundle.unit-test",
          "dependencies": [ \(depsJSON) ],
          "build-phases": [
            { "kind": "compile-sources", "id": "BP0000000000000000000003" }
          ],
          "build-settings": {
            "BUNDLE_LOADER": "$(TEST_HOST)",
            "PRODUCT_BUNDLE_IDENTIFIER": "sh.xtool.examples.ExtraTests",
            "PRODUCT_NAME": "$(TARGET_NAME)",
            "TEST_HOST": "\(testHost)"
          }
        }
        """
    }
}
