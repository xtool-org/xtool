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
            let skipWatch = self.skipWatch
            let phoneUDID = client.udid
            try await installer.install(
                app: URL(fileURLWithPath: path),
                udid: phoneUDID,
                lookupMode: .only(client.connectionType),
                configureDevice: false,
                postInstallSignedApp: { signedApp in
                    guard !skipWatch else { return }
                    try await WatchInstaller.installEmbeddedWatchApps(in: signedApp, phoneUDID: phoneUDID)
                }
            )
            d.out.print("\nSuccessfully installed!")
        } catch let error as CancellationError {
            throw error
        } catch {
            d.out.print("\nError: \(error)")
            throw ExitCode.failure
        }
    }
}
