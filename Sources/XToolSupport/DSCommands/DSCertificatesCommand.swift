import XUtils
import XCLIUtils
import Foundation
import ArgumentParser
import XKit
import DeveloperAPI

struct DSCertificatesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "certificates",
        abstract: "Interact with certificates",
        subcommands: [
            DSCertificatesListCommand.self,
            DSCertificatesRevokeCommand.self,
        ],
        defaultSubcommand: DSCertificatesListCommand.self
    )
}

struct DSCertificatesRevokeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "revoke",
        abstract: "Revoke certificates"
    )

    @Argument(help: "IDs of the certificates to revoke, as shown by `xtool ds certificates list`")
    var ids: [String]

    @Flag(name: [.short, .long], help: "Don't ask for confirmation")
    var yes = false

    func run() async throws {
        let client = DeveloperAPIClient(auth: try AuthToken.saved().authData())

        let certificates = try await DeveloperAPIPages(\.links.next) {
            try await client.certificatesGetCollection().ok.body.json
        }
        .map(\.data)
        .reduce(into: [], +=)
        let certificatesByID = Dictionary(certificates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // resolve every ID before revoking anything, so a typo doesn't leave us half-done
        let targets = try Array(Set(ids)).sorted().map {
            try certificatesByID[$0].orThrow(Console.Error("No certificate with ID '\($0)'."))
        }

        d.out.print("The following certificates will be revoked:")
        for certificate in targets {
            d.out.print("- \(Self.describe(certificate))")
        }

        if !yes {
            guard try await Console.confirm("Continue?") else { throw CancellationError() }
        }

        for certificate in targets {
            _ = try await client.certificatesDeleteInstance(path: .init(id: certificate.id)).noContent
            d.out.print("Revoked \(certificate.id)")
        }
    }

    private static func describe(_ certificate: DeveloperServicesCertificate) -> String {
        var parts: [String] = []
        if let attributes = certificate.attributes {
            if let name = attributes.name { parts.append(name) }
            if let serialNumber = attributes.serialNumber { parts.append("serial \(serialNumber)") }
            if let expirationDate = attributes.expirationDate {
                parts.append("expires \(expirationDate.formatted(date: .abbreviated, time: .shortened))")
            }
        }
        return parts.isEmpty ? certificate.id : "\(certificate.id): \(parts.joined(separator: ", "))"
    }
}

struct DSCertificatesListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List certificates"
    )

    // swiftlint:disable:next cyclomatic_complexity
    func run() async throws {
        let client = DeveloperAPIClient(auth: try AuthToken.saved().authData())

        let certificates = try await DeveloperAPIPages(\.links.next) {
            try await client.certificatesGetCollection().ok.body.json
        }
        .map(\.data)
        .reduce(into: [], +=)

        for certificate in certificates {
            d.out.print("- id: \(certificate.id)")
            guard let attributes = certificate.attributes else {
                continue
            }

            if let name = attributes.name {
                d.out.print("  name: \(name)")
            }

            if let certificateType = attributes.certificateType {
                d.out.print("  type: \(certificateType.rawValue)")
            }

            if let displayName = attributes.displayName {
                d.out.print("  display name: \(displayName)")
            }

            if let serialNumber = attributes.serialNumber {
                d.out.print("  serial number: \(serialNumber)")
            }

            if let platform = attributes.platform {
                d.out.print("  platform: \(platform.rawValue)")
            }

            if let expirationDate = attributes.expirationDate {
                d.out.print("  expiry: \(expirationDate.formatted(.dateTime))")
            }

            if let contentString = attributes.certificateContent {
                guard let content = Data(base64Encoded: contentString) else {
                    d.out.print("  content: error: bad base64")
                    continue
                }
                do {
                    let certificate = try Certificate(data: content)
                    d.out.print("  content:")
                    switch Result(catching: { try certificate.developerIdentity() }) {
                    case .success(let id):
                        d.out.print("    common name: \(id)")
                    case .failure(let error):
                        d.out.print("    common name: error: \(error)")
                    }
                    switch Result(catching: { try certificate.teamID() }) {
                    case .success(let teamID):
                        d.out.print("    team id: \(teamID)")
                    case .failure(let error):
                        d.out.print("    team id: error: \(error)")
                    }
                } catch {
                    d.out.print("  content: error: \(error)")
                }
            }
        }
    }
}
