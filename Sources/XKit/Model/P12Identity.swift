import Foundation
import CXKit

/// A certificate and private key imported from a PKCS#12 (`.p12`) archive.
///
/// Use this to sign with an identity that already exists in your Apple Developer
/// account instead of letting xtool create a new certificate.
public struct P12Identity: Sendable {

    public enum Error: LocalizedError, Equatable {
        case invalidArchive
        case wrongPassword
        case missingCertificateOrKey
        case missingIntegrityMAC
        case unreadableArchive

        public var errorDescription: String? {
            switch self {
            case .invalidArchive:
                return """
                This file isn't a valid PKCS#12 archive. Export the identity from Keychain Access \
                (or your certificate authority) as a .p12 file.
                """
            case .wrongPassword:
                return "The password for this .p12 file is incorrect."
            case .missingCertificateOrKey:
                return """
                This .p12 file doesn't contain both a certificate and its private key. \
                Export the full identity, not just the certificate, from Keychain Access.
                """
            case .missingIntegrityMAC:
                return """
                This .p12 file has no integrity MAC, so this version of OpenSSL can't import it. \
                Re-export the identity from Keychain Access, or with `openssl pkcs12 -export` \
                without `-nomac`.
                """
            case .unreadableArchive:
                return """
                This .p12 file couldn't be read. The password may be incorrect, or the archive \
                may be damaged or use unsupported encryption. Check the password, then re-export \
                the identity from Keychain Access.
                """
            }
        }
    }

    public let signingInfo: SigningInfo

    public init(data: Data, password: String) throws {
        guard !data.isEmpty else { throw Error.invalidArchive }

        var certDER: UnsafeMutableRawPointer?
        var certLength = 0
        var keyPEM: UnsafeMutableRawPointer?
        var keyLength = 0

        let status = try data.withUnsafeBytes { buffer -> pkcs12_import_status_t in
            guard let baseAddress = buffer.baseAddress else { throw Error.invalidArchive }
            return pkcs12_import_extract(
                baseAddress, buffer.count, password,
                &certDER, &certLength,
                &keyPEM, &keyLength
            )
        }
        if status == PKCS12_IMPORT_BAD_PASSWORD {
            throw Error.wrongPassword
        }
        if status == PKCS12_IMPORT_MISSING_CONTENT {
            throw Error.missingCertificateOrKey
        }
        if status == PKCS12_IMPORT_MAC_ABSENT {
            throw Error.missingIntegrityMAC
        }
        if status == PKCS12_IMPORT_PARSE_FAILURE {
            throw Error.unreadableArchive
        }
        guard status == PKCS12_IMPORT_OK else {
            throw Error.invalidArchive
        }
        guard let certDER, let keyPEM, certLength > 0, keyLength > 0 else {
            throw Error.invalidArchive
        }

        let certificateData = Data(bytesNoCopy: certDER, count: certLength, deallocator: .free)
        let privateKeyData = Data(bytesNoCopy: keyPEM, count: keyLength, deallocator: .free)

        let certificate = try Certificate(data: certificateData)
        signingInfo = SigningInfo(
            privateKey: PrivateKey(data: privateKeyData),
            certificate: certificate
        )
    }

    public init(contentsOf url: URL, password: String) throws {
        try self.init(data: Data(contentsOf: url), password: password)
    }

}
