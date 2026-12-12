//
//  pkcs12_import.c
//  XKit
//
//  Created by xtool contributors.
//

#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/provider.h>
#include <openssl/x509.h>
#include "pkcs12_import.h"

static pthread_once_t providers_once = PTHREAD_ONCE_INIT;

static void load_providers(void) {
    // Keychain exports may use RC2/3DES, which OpenSSL 3 only offers through
    // the legacy provider. It's fine if that provider isn't bundled.
    OSSL_PROVIDER_load(NULL, "default");
    OSSL_PROVIDER_load(NULL, "legacy");
}

static pkcs12_import_status_t extract(
    const void *data, size_t len,
    const char *password,
    void **cert_der, size_t *cert_len,
    void **key_pem, size_t *key_len
) {
    // Loading providers concurrently with PKCS12_parse has been observed to
    // race, so only do it once per process.
    pthread_once(&providers_once, load_providers);
    ERR_clear_error();

    pkcs12_import_status_t status = PKCS12_IMPORT_INVALID;
    PKCS12 *p12 = NULL;
    EVP_PKEY *pkey = NULL;
    X509 *cert = NULL;
    STACK_OF(X509) *ca = NULL;
    BIO *key_bio = NULL;
    unsigned char *der = NULL;

    const unsigned char *cursor = data;
    p12 = d2i_PKCS12(NULL, &cursor, (long)len);
    if (p12 == NULL) goto done;

    if (!PKCS12_parse(p12, password, &pkey, &cert, &ca)) {
        // OpenSSL 3.0 refuses archives without a MAC before attempting
        // decryption, so a missing MAC can't be inferred from a verify failure.
        int mac_absent = 0;
        int mac_failure = 0;
        int parse_failure = 0;
        unsigned long err;
        while ((err = ERR_get_error()) != 0) {
            if (ERR_GET_LIB(err) != ERR_LIB_PKCS12) continue;
            switch (ERR_GET_REASON(err)) {
            case PKCS12_R_MAC_ABSENT:
                mac_absent = 1;
                break;
            case PKCS12_R_MAC_VERIFY_FAILURE:
                mac_failure = 1;
                break;
            case PKCS12_R_PARSE_ERROR:
                // A decryption failure in a MAC-less archive surfaces here,
                // but malformed content that passed MAC verification does too.
                parse_failure = 1;
                break;
            }
        }
        if (mac_absent) {
            status = PKCS12_IMPORT_MAC_ABSENT;
        } else if (mac_failure) {
            status = PKCS12_IMPORT_BAD_PASSWORD;
        } else if (parse_failure) {
            status = PKCS12_IMPORT_PARSE_FAILURE;
        }
        goto done;
    }
    if (pkey == NULL || cert == NULL) {
        status = PKCS12_IMPORT_MISSING_CONTENT;
        goto done;
    }

    int der_len = i2d_X509(cert, &der);
    if (der_len <= 0) goto done;

    key_bio = BIO_new(BIO_s_mem());
    if (key_bio == NULL) goto done;
    if (!PEM_write_bio_PKCS8PrivateKey(key_bio, pkey, NULL, NULL, 0, NULL, NULL)) goto done;

    char *pem = NULL;
    long pem_len = BIO_get_mem_data(key_bio, &pem);
    if (pem == NULL || pem_len <= 0) goto done;

    void *cert_copy = malloc((size_t)der_len);
    void *key_copy = malloc((size_t)pem_len);
    if (cert_copy == NULL || key_copy == NULL) {
        free(cert_copy);
        free(key_copy);
        goto done;
    }
    memcpy(cert_copy, der, (size_t)der_len);
    memcpy(key_copy, pem, (size_t)pem_len);

    *cert_der = cert_copy;
    *cert_len = (size_t)der_len;
    *key_pem = key_copy;
    *key_len = (size_t)pem_len;
    status = PKCS12_IMPORT_OK;

done:
    OPENSSL_free(der);
    BIO_free(key_bio);
    if (ca != NULL) sk_X509_pop_free(ca, X509_free);
    X509_free(cert);
    EVP_PKEY_free(pkey);
    PKCS12_free(p12);
    return status;
}

pkcs12_import_status_t pkcs12_import_extract(
    const void *data, size_t len,
    const char *password,
    void **cert_der, size_t *cert_len,
    void **key_pem, size_t *key_len
) {
    *cert_der = NULL;
    *key_pem = NULL;
    *cert_len = 0;
    *key_len = 0;
    return extract(data, len, password, cert_der, cert_len, key_pem, key_len);
}
