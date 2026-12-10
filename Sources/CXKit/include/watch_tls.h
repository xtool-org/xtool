#ifndef watch_tls_h
#define watch_tls_h

#include <stddef.h>
#include <stdint.h>

#pragma clang assume_nonnull begin

typedef struct xtl_tls *xtl_tls_t;

/// Wraps an already-connected socket file descriptor in a TLS 1.2+ client session
/// using the supplied PEM-encoded host certificate, optional root certificate, host
/// private key, and expected Watch device certificate from the pairing record.
/// Verifies the peer certificate matches `device_cert_pem` before returning.
/// Does not take ownership of `fd`.
_Nullable xtl_tls_t xtl_tls_create(
    int fd,
    const void *host_cert_pem,
    size_t host_cert_len,
    const void * _Nullable root_cert_pem,
    size_t root_cert_len,
    const void *host_key_pem,
    size_t host_key_len,
    const void *device_cert_pem,
    size_t device_cert_len,
    char * _Nullable err_buf,
    size_t err_buf_len
);

/// Signals any in-flight blocking TLS read/write on `tls` to abort promptly.
/// Safe to call from another thread while `tls` is alive.
void xtl_tls_cancel(xtl_tls_t tls);

/// Writes all `len` bytes over the TLS session. Returns 0 on success, -1 on error.
int xtl_tls_write_all(xtl_tls_t tls, const void *data, size_t len);

/// Reads exactly `len` bytes from the TLS session. Returns 0 on success, -1 on error/EOF.
int xtl_tls_read_exact(xtl_tls_t tls, void *buf, size_t len);

/// Shuts down and frees the TLS session without closing the underlying file descriptor.
void xtl_tls_free(xtl_tls_t tls);

typedef struct {
    char * _Nullable root_cert_pem;
    size_t root_cert_len;
    char * _Nullable root_key_pem;
    size_t root_key_len;
    char * _Nullable host_cert_pem;
    size_t host_cert_len;
    char * _Nullable host_key_pem;
    size_t host_key_len;
    char * _Nullable device_cert_pem;
    size_t device_cert_len;
} xtl_pair_certs_t;

/// Generates an Apple lockdownd pairing certificate chain (root CA, host cert, and
/// device cert signed from `device_pubkey_pem`). Returns 0 on success, -1 on error.
int xtl_generate_pair_certs(
    const void *device_pubkey_pem,
    size_t device_pubkey_len,
    xtl_pair_certs_t *out,
    char * _Nullable err_buf,
    size_t err_buf_len
);

/// Frees all PEM buffers owned by `certs`.
void xtl_pair_certs_free(xtl_pair_certs_t *certs);

#pragma clang assume_nonnull end

#endif /* watch_tls_h */
