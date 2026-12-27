import XUtils
import Foundation
import XKit
import SwiftyMobileDevice
import ArgumentParser

struct InstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install an ipa file to your device"
    )

    @OptionGroup var connectionOptions: ConnectionOptions

    @Flag(
        help: "Skip installing embedded watchOS apps directly to a paired Apple Watch"
    ) var skipWatch = false

    @Argument(
        help: "The path to a custom app/ipa to install"
    ) var path: String

    func run() async throws {
        let token = try AuthToken.saved()

        let client = try await connectionOptions.client()

        d.out.print("Installing to device: \(client.deviceName) (udid: \(client.udid))")

        let installDelegate = XToolInstallerDelegate()
        let installer = IntegratedInstaller(
            auth: token.authData(),
            delegate: installDelegate
        )

        do {
            try await installer.install(
                app: URL(fileURLWithPath: path),
                udid: client.udid,
                lookupMode: .only(client.connectionType),
                configureDevice: false,
                installWatchApps: !skipWatch
            )
            await installDelegate.finishUpdates()
            try Task.checkCancellation()
            d.out.print("\nSuccessfully installed!")
        } catch let error as CancellationError {
            await installDelegate.finishUpdates()
            throw error
        } catch {
            await installDelegate.finishUpdates()
            d.out.print("\nError: \(error)")
            throw ExitCode.failure
        }
    }
}
