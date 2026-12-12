import Foundation
import DeveloperAPI

/// Checks that a user-supplied signing identity can actually be used for provisioning,
/// i.e. that Apple has the corresponding certificate registered with the current team.
public struct DeveloperServicesVerifyIdentityOperation: DeveloperServicesOperation {

    public enum Error: LocalizedError, CustomStringConvertible {
        case certificateNotRegistered(name: String)
        case certificateMismatch(name: String)
        case certificateUnverifiable(name: String)
        case certificateRevoked(name: String)
        case certificateExpired(name: String, expirationDate: Date)
        case notDevelopmentCertificate(name: String)

        public var errorDescription: String? {
            description
        }

        public var description: String {
            switch self {
            case .certificateNotRegistered(let name):
                return """
                The certificate '\(name)' isn't registered with the Apple Developer account you're logged in \
                with. Export the identity for a certificate that belongs to this team, or omit --p12 to let \
                xtool create a certificate.
                """
            case .certificateMismatch(let name):
                return """
                The certificate in the .p12 file doesn't match the '\(name)' certificate registered with \
                Apple for this serial number. Export the identity from Keychain Access again, or omit \
                --p12 to let xtool create a certificate.
                """
            case .certificateUnverifiable(let name):
                return """
                Apple didn't return the certificate body for '\(name)', so xtool can't confirm the \
                identity matches. Try again, or omit --p12 to let xtool create a certificate.
                """
            case .certificateRevoked(let name):
                return """
                '\(name)' has been revoked or deactivated in your Apple Developer account, so it can't \
                be used to install apps. Create a new certificate and export a fresh .p12.
                """
            case .certificateExpired(let name, let expirationDate):
                return """
                The certificate '\(name)' expired on \(expirationDate.formatted(date: .abbreviated, time: .omitted)). \
                Renew it in your Apple Developer account and export a new .p12.
                """
            case .notDevelopmentCertificate(let name):
                return """
                '\(name)' isn't an Apple Development certificate, so it can't be used to install apps on a \
                device. Export an Apple Development identity instead.
                """
            }
        }
    }

    public let context: SigningContext
    public let signingInfo: SigningInfo

    public init(context: SigningContext, signingInfo: SigningInfo) {
        self.context = context
        self.signingInfo = signingInfo
    }

    public func perform() async throws {
        let name = (try? signingInfo.certificate.developerIdentity()) ?? "Unknown certificate"
        let certificates = try await DeveloperAPIPages(\.links.next) {
            try await context.developerAPIClient.certificatesGetCollection().ok.body.json
        }
        .map(\.data)
        .reduce(into: [], +=)

        guard let certificate = certificates.first(where: {
            $0.attributes?.serialNumber.map(signingInfo.certificate.hasSerialNumber) == true
        }) else {
            throw Error.certificateNotRegistered(name: name)
        }

        // A matching serial number doesn't prove the certificate is Apple-issued;
        // compare the DER bytes with the certificate Apple has on record.
        let content: String?
        if let listedContent = certificate.attributes?.certificateContent {
            content = listedContent
        } else {
            // The collection response may omit the certificate body.
            let response = try await context.developerAPIClient
                .certificatesGetInstance(path: .init(id: certificate.id))
                .ok.body.json
            content = response.data.attributes?.certificateContent
        }
        guard let content,
              let registeredData = Data(base64Encoded: content, options: .ignoreUnknownCharacters)
        else {
            throw Error.certificateUnverifiable(name: name)
        }
        guard try registeredData == signingInfo.certificate.data() else {
            throw Error.certificateMismatch(name: name)
        }

        if certificate.attributes?.activated == false {
            throw Error.certificateRevoked(name: name)
        }

        let expirationDate = signingInfo.certificate.raw.notValidAfter
        if expirationDate <= Date() {
            throw Error.certificateExpired(name: name, expirationDate: expirationDate)
        }

        if let type = certificate.attributes?.certificateType?.value1 {
            guard type == .development || type == .iosDevelopment else {
                throw Error.notDevelopmentCertificate(name: name)
            }
        } else if !Self.isDevelopmentIdentityName(name) {
            // fall back to the common name for older API responses that omit the type
            throw Error.notDevelopmentCertificate(name: name)
        }
    }

    private static func isDevelopmentIdentityName(_ name: String) -> Bool {
        name.hasPrefix("Apple Development") || name.hasPrefix("iPhone Developer")
    }

}
