//
//  pkcs12_import.h
//  XKit
//
//  Created by xtool contributors.
//

#ifndef pkcs12_import_h
#define pkcs12_import_h

#include <stddef.h>

#pragma clang assume_nonnull begin

typedef enum {
    PKCS12_IMPORT_OK = 0,
    /// The data isn't a PKCS#12 archive, or uses unsupported algorithms.
    PKCS12_IMPORT_INVALID = 1,
    /// The archive is valid but the password doesn't unlock it.
    PKCS12_IMPORT_BAD_PASSWORD = 2,
    /// The archive doesn't contain both a certificate and its private key.
    PKCS12_IMPORT_MISSING_CONTENT = 3,
    /// The archive has no integrity MAC, which OpenSSL 3.0 can't parse.
    PKCS12_IMPORT_MAC_ABSENT = 4,
    /// Parsing failed without a MAC verification result; the password may be
    /// wrong or the archive content may be malformed.
    PKCS12_IMPORT_PARSE_FAILURE = 5,
} pkcs12_import_status_t;

/// Extracts the leaf certificate (DER) and its private key (unencrypted PKCS#8 PEM)
/// from a PKCS#12 archive.
///
/// On success, `cert_der` and `key_pem` are malloc'd and owned by the caller.
pkcs12_import_status_t pkcs12_import_extract(
    const void *data, size_t len,
    const char *password,
    void * _Nullable * _Nonnull cert_der, size_t *cert_len,
    void * _Nullable * _Nonnull key_pem, size_t *key_len
);

#pragma clang assume_nonnull end

#endif /* pkcs12_import_h */
