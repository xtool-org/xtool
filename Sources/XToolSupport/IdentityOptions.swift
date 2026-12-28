import Foundation
import ArgumentParser
import XCLIUtils
import XKit

struct IdentityOptions: ParsableArguments {

    @Option(
        help: ArgumentHelp(
            "Sign with an existing .p12 identity instead of creating a new certificate",
            discussion: """
            Imports a certificate and its private key from a PKCS#12 archive, such as an \
            Apple Development identity exported from Keychain Access. The certificate must \
            already be registered with the Apple Developer team you're logged in with.

            The password is read from the XTOOL_P12_PASSWORD environment variable if set, \
            otherwise you'll be prompted. It is never stored.
            """
        )
    )
    var p12: String?

    var isProvided: Bool { p12 != nil }

    func validate() throws {
        guard let p12 else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p12, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw ValidationError("No .p12 file exists at '\(p12)'")
        }
    }

    func signingInfo() async throws -> SigningInfo? {
        guard let p12 else { return nil }
        let url = URL(fileURLWithPath: p12)
        let password: String
        if let envPassword = ProcessInfo.processInfo.environment["XTOOL_P12_PASSWORD"] {
            // Build subprocesses inherit the environment; don't hand them the password.
            unsetenv("XTOOL_P12_PASSWORD")
            password = envPassword
        } else {
            password = try await Console.getPassword("Password for \(url.lastPathComponent): ")
        }
        return try P12Identity(contentsOf: url, password: password).signingInfo
    }

}
