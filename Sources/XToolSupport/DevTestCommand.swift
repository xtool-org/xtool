import ArgumentParser
import ConcurrencyExtras
import Dependencies
import Foundation
import XCLIUtils
import XKit
import XUtils

struct DevTestCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "test",
        abstract: "Build, sign, and run iOS unit tests on a connected device",
        discussion: """
        Builds the app and its unit test bundle (.xctest), signs and installs them, \
        and executes the tests on a physical iOS device via testmanagerd.
        """
    )

    @OptionGroup var packOptions: PackOperation.BuildOptions

    @OptionGroup var connectionOptions: ConnectionOptions

    @Option(
        name: .long,
        help: "Filter tests to run by suite or test name (repeatable)"
    ) var filter: [String] = []

    @Option(
        name: .long,
        help: "Maximum time in seconds to wait for the test plan to complete"
    ) var timeout: Double = 300

    func validate() throws {
        for item in filter {
            if item.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("`--filter` value must not be empty.")
            }
        }
        if timeout <= 0 {
            throw ValidationError("`--timeout` must be greater than 0.")
        }
    }

    func run() async throws {
        let operation = PackOperation(
            buildOptions: packOptions,
            purpose: .test,
        )
        let buildResult = try await operation.run()
        guard let testBundle = buildResult.testBundle else {
            throw Console.Error("No unit test bundle (.xctest) was produced by this build.")
        }

        let token = try AuthToken.saved()
        let client = try await connectionOptions.client()
        d.out.print("""
        Installing \(buildResult.url.lastPathComponent) with \(testBundle.fullProductName) \
        to \(client.deviceName) (udid: \(client.udid))
        """)

        let installDelegate = XToolInstallerDelegate()
        let installer = IntegratedInstaller(
            auth: token.authData(),
            delegate: installDelegate
        )

        let installedBundleID: String
        do {
            installedBundleID = try await installer.install(
                app: buildResult.url,
                udid: client.udid,
                lookupMode: .only(client.connectionType),
                configureDevice: false,
            )
            await installDelegate.finish()
            d.out.print()
        } catch let error as CancellationError {
            await installDelegate.finish()
            throw error
        } catch {
            await installDelegate.finish()
            d.out.print("\nError: \(error)")
            throw ExitCode.failure
        }

        let request = TestRunRequest(
            udid: client.udid,
            connectionType: client.connectionType,
            appBundleID: installedBundleID,
            testBundleName: testBundle.fullProductName,
            testTargetName: testBundle.productName,
            filters: filter.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
            timeoutSeconds: timeout,
            verbose: packOptions.verbose,
        )

        @Dependency(\.deviceTestRunner) var runner
        let accumulator = LockIsolated(TestRunAccumulator(verbose: packOptions.verbose))
        let out = d.out

        let runnerExitCode = try await runner.run(request) { event in
            accumulator.withValue { acc in
                acc.consume(event, out: out)
            }
        }

        let (summary, didFinishPlan) = accumulator.withValue { ($0.summary, $0.didFinishPlan) }
        let formattedTotal = String(format: "%.3fs", summary.duration)
        d.out.print("""
        \nTest Summary: \(summary.executedCount) executed, \(summary.passedCount) passed, \
        \(summary.failedCount) failed, \(summary.skippedCount) skipped (\(formattedTotal))
        """)

        try Self.validateOutcome(
            runnerExitCode: runnerExitCode,
            summary: summary,
            didFinishPlan: didFinishPlan,
            out: out,
        )
    }

    static func validateOutcome(
        runnerExitCode: Int32,
        summary: TestRunSummary,
        didFinishPlan: Bool,
        out: CommandOutput
    ) throws {
        if runnerExitCode != 0 {
            throw ExitCode(runnerExitCode)
        }
        if !didFinishPlan && summary.runnerErrors.isEmpty {
            out.print("Error: Test session ended before test plan finished.", stream: .stderr)
            throw ExitCode.failure
        }
        if summary.executedCount == 0 {
            out.print("Error: 0 tests were executed.", stream: .stderr)
            throw ExitCode.failure
        }
        if !summary.exitSuccess {
            throw ExitCode.failure
        }
    }
}
