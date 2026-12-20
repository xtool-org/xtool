import XUtils
import XCLIUtils
import Foundation
import XKit
import ArgumentParser
import Crypto
import Dependencies

enum AuthMode: String, CaseIterable, CustomStringConvertible, ExpressibleByArgument {
    case key
    case password

    var description: String {
        switch self {
        case .key: "API Key (requires paid Apple Developer Program membership)"
        case .password: "Password (works with any Apple ID but uses private APIs)"
        }
    }
}

struct AuthOperation {
    var username: String?
    var password: String?
    var logoutFromExisting: Bool

    var mode: AuthMode?
    var quiet = false

    func run() async throws {
        if let token = try? AuthToken.saved(), !logoutFromExisting {
            if !quiet {
                d.out.print("Logged in.\n\(token)")
            }
            return
        }

        let mode: AuthMode
        if let existing = self.mode {
            mode = existing
        } else {
            mode = try await Console.choose(
                from: AuthMode.allCases,
                onNoElement: { throw Console.Error("Mode selection is required") },
                multiPrompt: "Select login mode",
                formatter: \.description
            )
        }

        let (token, verifyResetAuthority): (
            AuthToken, (() throws -> Void)?
        ) = switch mode {
        case .password:
            try await logInWithPassword()
        case .key:
            (try await logInWithKey(), nil)
        }
        if let verifyResetAuthority {
            // Password login: recheck the reset authority
            // at the point of saving, so a device forgotten
            // after the login's last request does not leave
            // a saved token bound to the forgotten epoch.
            // The check and the write run under the storage
            // exclusion reset itself takes, so a reset
            // cannot land between them.
            @Dependency(\.keyValueStorage) var storage
            try storage.withExclusiveAccess {
                try verifyResetAuthority()
                try token.save()
            }
        } else {
            // Key login has no reset authority to check:
            // save directly instead of requiring the
            // provisioning lock, whose file may be
            // unopenable in a store the token write itself
            // could still land in.
            try token.save()
        }

        d.out.print("Logged in.\n\(token)")
    }

    private func logInWithKey() async throws -> AuthToken {
        let id = try await Console.promptRequired("Key ID: ", existing: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let issuerID = try await Console.promptRequired("Issuer ID: ", existing: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let path = try await Console.promptRequired("Key path: ", existing: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let pem = try String(decoding: Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
        do {
            _ = try P256.Signing.PrivateKey(pemRepresentation: pem)
        } catch {
            throw Console.Error("Key is invalid: \(error)")
        }

        return AuthToken.appStoreConnect(.init(id: id, issuerID: issuerID, pem: pem))
    }

    private func logInWithPassword() async throws -> (
        AuthToken, (() throws -> Void)?
    ) {
        @Dependency(\.anisetteDataProvider) var anisetteProvider
        // The password token is saved under the storage
        // exclusion at the end of login, but a usable
        // anisette cache lets authentication proceed
        // without ever taking it: surface a lock that
        // cannot be opened for writing now, before
        // credentials, authentication and team selection,
        // instead of after all of them succeed.
        try anisetteProvider.preflightProvisioningMutation()
        // Capture the reset authority when the login begins,
        // before credential and 2FA waits, and bind every
        // request of this login to it: a device forgotten
        // mid-login must abort the login, not be recreated
        // by a later request adopting the new epoch.
        // A provider with no reset authority would save
        // a token the read path rejects as a legacy
        // login, so fail here, before credentials,
        // rather than report a login that cannot be
        // used. The read-side legacy check stays as is.
        guard let resetAuthority = try anisetteProvider.resetAuthority
        else {
            throw Console.Error(
                "The configured anisette provider does not "
                    + "bind logins to a device reset authority."
            )
        }
        d.out.print("""
        Heads up:
          This works by emulating a virtual Mac to interact with Apple services.
          We use a third-party service to create a randomized device ID token
          (Anisette Data) but your credentials are only ever sent to Apple.
          Still, consider using a secondary Apple ID since this is a private API.
        """)

        let username = try await Console.promptRequired("Apple ID: ", existing: username)

        let password: String
        if let existing = self.password {
            password = existing
        } else {
            password = try await Console.getPassword("Password: ")
        }
        guard !password.isEmpty else {
            throw Console.Error("Password cannot be empty.")
        }

        d.out.print("Logging in...")

        let authDelegate = XToolAuthDelegate()
        let manager = DeveloperServicesLoginManager()
        let token = try await manager.logIn(
            withUsername: username,
            password: password,
            twoFactorDelegate: authDelegate,
            resetAuthority: resetAuthority
        )

        let client = DeveloperServicesClient(
            loginToken: token,
            boundResetAuthority: resetAuthority
        )
        let teams = try await client.send(DeveloperServicesListTeamsRequest())
        let team = try await Console.choose(
            from: teams,
            onNoElement: {
                throw Console.Error("No development teams found")
            },
            multiPrompt: "\nSelect a team",
            formatter: {
                "\($0.name) (\($0.id.rawValue))"
            }
        )

        let authToken = AuthToken.xcode(.init(
            appleID: username,
            adsid: token.adsid,
            token: token.token,
            expiry: token.expiry,
            teamID: team.id.rawValue,
            anisetteProviderID: anisetteProvider.providerID,
            resetAuthority: resetAuthority
        ))
        // The caller runs this immediately before saving:
        // the epoch this login began in must still be the
        // current one, and an unreadable epoch fails
        // closed instead of saving on assumption.
        return (authToken, {
            guard try anisetteProvider.resetAuthority
                == resetAuthority
            else {
                throw Console.Error(
                    "Device was forgotten during login; "
                        + "not saving the token."
                )
            }
        })
    }
}

struct AuthLoginCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "login",
        abstract: "Log in to Apple Developer Services"
    )

    @Option(name: [.short, .long], help: "Apple ID") var username: String?
    @Option(name: [.short, .long]) var password: String?
    @Option(name: [.short, .long]) var mode: AuthMode?

    func run() async throws {
        try await AuthOperation(
            username: username,
            password: password,
            logoutFromExisting: true,
            mode: mode
        ).run()
    }
}

struct AuthLogoutCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logout",
        abstract: "Log out of Apple Developer Services"
    )

    @Flag(
        name: [.short, .customLong("reset-2fa")],
        help: ArgumentHelp(
            "Reset 2-factor authentication data",
            discussion: """
            This resets the "pseudo-device" that xtool presents itself as \
            when authenticating with Apple using the password login mode.

            Effectively, this means you will be prompted to complete 2-factor \
            authentication again the next time you log in.

            Stop other xtool processes using this profile first, including \
            older versions: they do not participate in this version's \
            locking, so version handoff is sequential only, never \
            concurrent. If a reset or login is interrupted or reports an \
            error, do not assume the device was forgotten or saved: rerun \
            the reset until it reports "Forgot device", or log in again \
            to resume from the preserved state.
            """
        )
    ) var reset2FA = false

    func run() async throws {
        @Dependency(\.anisetteDataProvider) var anisetteProvider
        if reset2FA {
            // Surface a provisioning-mutation prerequisite
            // (e.g. the cross-process lock location not being
            // writable) before anything destructive. The
            // saved credential is removed before the reset
            // commits, not after: an older version reading
            // the same slot checks only the provider ID, so
            // a reset that commits — or a process that stops
            // after it commits — must never leave a
            // credential behind for a sequential rollback
            // to hand to Developer Services. The credential
            // is restored only when the reset is known not
            // to have committed; after commitment, or when
            // commitment is uncertain, restoring it would
            // hand the forgotten device's credential to a
            // sequential rollback, whose reader checks only
            // the provider ID. Plain logout
            // below stays independent of provisioning
            // storage.
            try anisetteProvider.preflightProvisioningMutation()
            let storedCredential = try AuthToken.storedBytes()
            if storedCredential != nil {
                try AuthToken.clear()
            }
            do {
                try await anisetteProvider.resetProvisioning()
            } catch let error
                as ResetProvisioningNotCommittedError {
                if let storedCredential {
                    do {
                        try AuthToken.restoreBytes(
                            storedCredential
                        )
                    } catch let restoreError {
                        // The reset did not commit, but the
                        // credential removed ahead of it
                        // could not be put back: report
                        // both failures, since the saved
                        // login is gone and the user must
                        // log in again.
                        throw Console.Error(
                            "Reset did not commit: "
                                + "\(error.underlying). "
                                + "The saved login could not "
                                + "be restored "
                                + "(\(restoreError)); "
                                + "log in again."
                        )
                    }
                }
                throw error.underlying
            }
            d.out.print("Forgot device")
            d.out.print(
                storedCredential != nil
                    ? "Logged out" : "Already logged out"
            )
            return
        }
        // Explicit logout deletes stored credentials
        // whether or not the read-only lookup accepts
        // them, and propagates any deletion failure.
        if try AuthToken.clearStored() {
            d.out.print("Logged out")
        } else {
            d.out.print("Already logged out")
        }
    }
}

struct AuthStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Get Apple Developer Services auth status"
    )

    func run() async throws {
        if let token = try AuthToken.savedIfPresent() {
            d.out.print("Logged in.\n\(token)")
        } else {
            d.out.print("Logged out")
        }
    }
}

struct AuthCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth",
        abstract: "Manage Apple Developer Services authentication",
        subcommands: [
            AuthLoginCommand.self,
            AuthLogoutCommand.self,
            AuthStatusCommand.self,
        ],
        defaultSubcommand: AuthLoginCommand.self
    )
}
