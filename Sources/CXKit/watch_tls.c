#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>

#include <openssl/asn1.h>
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/rsa.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
#include <openssl/core_names.h>
#include <openssl/decoder.h>
#endif

#include "watch_tls.h"

struct xtl_tls_cancel_token {
    atomic_int cancelled;
};

struct xtl_tls {
    SSL_CTX *ctx;
    SSL *ssl;
    int fd;
    int saved_fd_flags;
    int restore_fd_flags;
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    int saved_nosigpipe;
    int restore_nosigpipe;
#endif
    atomic_int cancelled;
    xtl_tls_cancel_token_t cancel_token;
};

typedef struct {
    int fd;
    int eof;
} xtl_sock_bio_state_t;

static int xtl_sock_bio_create(BIO *bio) {
    xtl_sock_bio_state_t *st = calloc(1, sizeof(*st));
    if (!st) {
        return 0;
    }
    st->fd = -1;
    BIO_set_data(bio, st);
    BIO_set_init(bio, 0);
    BIO_set_shutdown(bio, BIO_NOCLOSE);
    BIO_set_flags(bio, 0);
    return 1;
}

static int xtl_sock_bio_destroy(BIO *bio) {
    if (!bio) {
        return 0;
    }
    xtl_sock_bio_state_t *st = BIO_get_data(bio);
    free(st);
    BIO_set_data(bio, NULL);
    BIO_set_init(bio, 0);
    return 1;
}

static int xtl_sock_bio_read(BIO *bio, char *out, int outl) {
    if (!out || outl <= 0) {
        return 0;
    }
    xtl_sock_bio_state_t *st = BIO_get_data(bio);
    if (!st || st->fd < 0) {
        return -1;
    }
    errno = 0;
    ssize_t ret = recv(st->fd, out, (size_t)outl, 0);
    int saved_errno = errno;
    BIO_clear_retry_flags(bio);
    if (ret < 0) {
        errno = saved_errno;
        if (BIO_sock_should_retry((int)ret)) {
            BIO_set_retry_read(bio);
        }
        errno = saved_errno;
        return -1;
    }
    if (ret == 0) {
        st->eof = 1;
    }
    return (int)ret;
}

static int xtl_sock_bio_write(BIO *bio, const char *in, int inl) {
    if (!in || inl <= 0) {
        return 0;
    }
    xtl_sock_bio_state_t *st = BIO_get_data(bio);
    if (!st || st->fd < 0) {
        return -1;
    }
    errno = 0;
#ifdef MSG_NOSIGNAL
    int flags = MSG_NOSIGNAL;
#else
    int flags = 0;
#endif
    ssize_t ret = send(st->fd, in, (size_t)inl, flags);
    int saved_errno = errno;
    BIO_clear_retry_flags(bio);
    if (ret < 0) {
        errno = saved_errno;
        if (BIO_sock_should_retry((int)ret)) {
            BIO_set_retry_write(bio);
        }
        errno = saved_errno;
        return -1;
    }
    return (int)ret;
}

static long xtl_sock_bio_ctrl(BIO *bio, int cmd, long num, void *ptr) {
    xtl_sock_bio_state_t *st = BIO_get_data(bio);
    switch (cmd) {
    case BIO_C_SET_FD:
        if (!st || !ptr) {
            return 0;
        }
        st->fd = *(int *)ptr;
        st->eof = 0;
        BIO_set_shutdown(bio, (int)num);
        BIO_set_init(bio, 1);
        return 1;
    case BIO_C_GET_FD:
        if (!BIO_get_init(bio) || !st) {
            return -1;
        }
        if (ptr) {
            *(int *)ptr = st->fd;
        }
        return st->fd;
    case BIO_CTRL_GET_CLOSE:
        return BIO_get_shutdown(bio);
    case BIO_CTRL_SET_CLOSE:
        BIO_set_shutdown(bio, (int)num);
        return 1;
    case BIO_CTRL_EOF:
        return st ? st->eof : 0;
    case BIO_CTRL_DUP:
    case BIO_CTRL_FLUSH:
        return 1;
    default:
        return 0;
    }
}

static pthread_once_t xtl_sock_bio_once = PTHREAD_ONCE_INIT;
static BIO_METHOD *xtl_sock_bio_method = NULL;

static void init_sock_bio_method(void) {
    int type = BIO_get_new_index();
    if (type < 0) {
        return;
    }
    BIO_METHOD *method = BIO_meth_new(
        type | BIO_TYPE_SOURCE_SINK | BIO_TYPE_DESCRIPTOR,
        "xtl_nosigpipe_socket"
    );
    if (!method) {
        return;
    }
    if (BIO_meth_set_write(method, xtl_sock_bio_write) != 1
        || BIO_meth_set_read(method, xtl_sock_bio_read) != 1
        || BIO_meth_set_ctrl(method, xtl_sock_bio_ctrl) != 1
        || BIO_meth_set_create(method, xtl_sock_bio_create) != 1
        || BIO_meth_set_destroy(method, xtl_sock_bio_destroy) != 1) {
        BIO_meth_free(method);
        return;
    }
    xtl_sock_bio_method = method;
}

static BIO *create_nosigpipe_socket_bio(int fd) {
    (void)pthread_once(&xtl_sock_bio_once, init_sock_bio_method);
    if (!xtl_sock_bio_method) {
        return NULL;
    }
    BIO *bio = BIO_new(xtl_sock_bio_method);
    if (!bio) {
        return NULL;
    }
    if (BIO_set_fd(bio, fd, BIO_NOCLOSE) != 1) {
        BIO_free(bio);
        return NULL;
    }
    return bio;
}

static void restore_socket_options(
    int fd,
    int restore_fd_flags,
    int saved_fd_flags
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    ,
    int restore_nosigpipe,
    int saved_nosigpipe
#endif
) {
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    if (restore_nosigpipe) {
        (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &saved_nosigpipe, sizeof(saved_nosigpipe));
    }
#endif
    if (restore_fd_flags) {
        (void)fcntl(fd, F_SETFL, saved_fd_flags);
    }
}

xtl_tls_cancel_token_t xtl_tls_cancel_token_create(void) {
    xtl_tls_cancel_token_t token = calloc(1, sizeof(struct xtl_tls_cancel_token));
    if (token) {
        atomic_init(&token->cancelled, 0);
    }
    return token;
}

void xtl_tls_cancel_token_signal(xtl_tls_cancel_token_t token) {
    if (token) {
        atomic_store(&token->cancelled, 1);
    }
}

int xtl_tls_cancel_token_is_cancelled(xtl_tls_cancel_token_t token) {
    return (token && atomic_load(&token->cancelled) != 0) ? 1 : 0;
}

void xtl_tls_cancel_token_free(xtl_tls_cancel_token_t token) {
    free(token);
}

static int is_cancelled_any(const atomic_int *a, const atomic_int *b) {
    return (a && atomic_load(a) != 0) || (b && atomic_load(b) != 0);
}

static void set_openssl_error(char *err_buf, size_t err_buf_len, const char *fallback) {
    if (!err_buf || err_buf_len == 0) {
        return;
    }
    unsigned long code = ERR_get_error();
    if (code != 0) {
        ERR_error_string_n(code, err_buf, err_buf_len);
    } else if (fallback) {
        snprintf(err_buf, err_buf_len, "%s", fallback);
    } else {
        err_buf[0] = '\0';
    }
}

static X509 *load_x509_pem(const void *pem, size_t len) {
    if (!pem || len == 0 || len > (size_t)INT_MAX) {
        return NULL;
    }
    BIO *bio = BIO_new_mem_buf(pem, (int)len);
    if (!bio) {
        return NULL;
    }
    X509 *cert = PEM_read_bio_X509(bio, NULL, NULL, NULL);
    BIO_free(bio);
    return cert;
}

static EVP_PKEY *load_private_key_pem(const void *pem, size_t len) {
    if (!pem || len == 0 || len > (size_t)INT_MAX) {
        return NULL;
    }
    BIO *bio = BIO_new_mem_buf(pem, (int)len);
    if (!bio) {
        return NULL;
    }
    EVP_PKEY *key = PEM_read_bio_PrivateKey(bio, NULL, NULL, NULL);
    BIO_free(bio);
    return key;
}

static EVP_PKEY *load_public_key_pem(const void *pem, size_t len) {
    if (!pem || len == 0 || len > (size_t)INT_MAX) {
        return NULL;
    }
    BIO *bio = BIO_new_mem_buf(pem, (int)len);
    if (!bio) {
        return NULL;
    }
    EVP_PKEY *pkey = PEM_read_bio_PUBKEY(bio, NULL, NULL, NULL);
    if (pkey) {
        BIO_free(bio);
        return pkey;
    }
    ERR_clear_error();
    BIO_free(bio);

#if OPENSSL_VERSION_NUMBER >= 0x30000000L
    OSSL_DECODER_CTX *dctx = OSSL_DECODER_CTX_new_for_pkey(
        &pkey, "PEM", NULL, "RSA", OSSL_KEYMGMT_SELECT_PUBLIC_KEY, NULL, NULL
    );
    if (dctx) {
        const unsigned char *pdata = (const unsigned char *)pem;
        size_t pdata_len = len;
        if (OSSL_DECODER_from_data(dctx, &pdata, &pdata_len) != 1) {
            EVP_PKEY_free(pkey);
            pkey = NULL;
        }
        OSSL_DECODER_CTX_free(dctx);
    }
#else
    bio = BIO_new_mem_buf(pem, (int)len);
    if (bio) {
        RSA *rsa = PEM_read_bio_RSAPublicKey(bio, NULL, NULL, NULL);
        BIO_free(bio);
        if (rsa) {
            pkey = EVP_PKEY_new();
            if (!pkey || EVP_PKEY_assign_RSA(pkey, rsa) != 1) {
                EVP_PKEY_free(pkey);
                RSA_free(rsa);
                pkey = NULL;
            }
        }
    }
#endif
    return pkey;
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static int wait_for_ssl_io(
    int fd,
    int ssl_err,
    int timeout_ms,
    const atomic_int *cancelled_a,
    const atomic_int *cancelled_b
) {
    const int slice_ms = 250;
    const int64_t budget_ms = timeout_ms > 0 ? (int64_t)timeout_ms : 1;
    const int64_t deadline_ms = monotonic_ms() + budget_ms;
    while (1) {
        if (is_cancelled_any(cancelled_a, cancelled_b)) {
            return -1;
        }
        int64_t now_ms = monotonic_ms();
        if (now_ms >= deadline_ms) {
            return -1;
        }
        int64_t left_ms = deadline_ms - now_ms;
        int wait_ms = left_ms < slice_ms ? (int)left_ms : slice_ms;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = (ssl_err == SSL_ERROR_WANT_READ) ? POLLIN : POLLOUT;
        pfd.revents = 0;
        int rc = poll(&pfd, 1, wait_ms);
        if (rc > 0) {
            return 0;
        }
        if (rc < 0 && errno != EINTR) {
            return -1;
        }
    }
}

static int verify_peer_certificate(SSL *ssl, const void *device_cert_pem, size_t device_cert_len) {
    X509 *expected = load_x509_pem(device_cert_pem, device_cert_len);
    if (!expected) {
        return -1;
    }
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
    X509 *peer = SSL_get1_peer_certificate(ssl);
#else
    X509 *peer = SSL_get_peer_certificate(ssl);
#endif
    int matched = (peer != NULL && X509_cmp(peer, expected) == 0) ? 0 : -1;
    X509_free(peer);
    X509_free(expected);
    return matched;
}

xtl_tls_t xtl_tls_create(
    int fd,
    const void *host_cert_pem,
    size_t host_cert_len,
    const void *root_cert_pem,
    size_t root_cert_len,
    const void *host_key_pem,
    size_t host_key_len,
    const void *device_cert_pem,
    size_t device_cert_len,
    xtl_tls_cancel_token_t cancel_token,
    char *err_buf,
    size_t err_buf_len
) {
    ERR_clear_error();

    const atomic_int *cancel_flag = cancel_token ? &cancel_token->cancelled : NULL;
    if (is_cancelled_any(cancel_flag, NULL)) {
        set_openssl_error(err_buf, err_buf_len, "TLS handshake cancelled");
        return NULL;
    }

    int saved_fd_flags = fcntl(fd, F_GETFL, 0);
    if (saved_fd_flags < 0) {
        set_openssl_error(err_buf, err_buf_len, "Failed to inspect socket flags");
        return NULL;
    }
    int restore_fd_flags = 0;
    if ((saved_fd_flags & O_NONBLOCK) == 0) {
        if (fcntl(fd, F_SETFL, saved_fd_flags | O_NONBLOCK) < 0) {
            set_openssl_error(err_buf, err_buf_len, "Failed to enable nonblocking socket mode");
            return NULL;
        }
        restore_fd_flags = 1;
    }

#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    int saved_nosigpipe = 0;
    int restore_nosigpipe = 0;
    socklen_t nosigpipe_len = sizeof(saved_nosigpipe);
    if (getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &saved_nosigpipe, &nosigpipe_len) < 0) {
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, 0, 0);
        set_openssl_error(err_buf, err_buf_len, "Failed to inspect SO_NOSIGPIPE on socket");
        return NULL;
    }
    if (saved_nosigpipe == 0) {
        int one = 1;
        if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) {
            restore_socket_options(fd, restore_fd_flags, saved_fd_flags, 0, 0);
            set_openssl_error(err_buf, err_buf_len, "Failed to enable SO_NOSIGPIPE on socket");
            return NULL;
        }
        restore_nosigpipe = 1;
    }
#endif

    SSL_CTX *ctx = SSL_CTX_new(TLS_client_method());
    if (!ctx) {
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        set_openssl_error(err_buf, err_buf_len, "SSL_CTX_new failed");
        return NULL;
    }

    SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
    SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
    SSL_CTX_set_mode(ctx, SSL_MODE_AUTO_RETRY);

    X509 *host_cert = load_x509_pem(host_cert_pem, host_cert_len);
    if (!host_cert || SSL_CTX_use_certificate(ctx, host_cert) != 1) {
        set_openssl_error(err_buf, err_buf_len, "Failed to load host certificate");
        X509_free(host_cert);
        SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        return NULL;
    }
    X509_free(host_cert);

    if (root_cert_pem && root_cert_len > 0) {
        X509 *root_cert = load_x509_pem(root_cert_pem, root_cert_len);
        if (root_cert) {
            if (SSL_CTX_add_extra_chain_cert(ctx, root_cert) != 1) {
                X509_free(root_cert);
            }
        }
    }

    EVP_PKEY *host_key = load_private_key_pem(host_key_pem, host_key_len);
    if (!host_key || SSL_CTX_use_PrivateKey(ctx, host_key) != 1) {
        set_openssl_error(err_buf, err_buf_len, "Failed to load host private key");
        EVP_PKEY_free(host_key);
        SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        return NULL;
    }
    EVP_PKEY_free(host_key);

    SSL *ssl = SSL_new(ctx);
    if (!ssl) {
        set_openssl_error(err_buf, err_buf_len, "SSL_new failed");
        SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        return NULL;
    }

    BIO *bio = create_nosigpipe_socket_bio(fd);
    if (!bio) {
        set_openssl_error(err_buf, err_buf_len, "Failed to create TLS socket BIO");
        SSL_free(ssl);
        SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        return NULL;
    }
    SSL_set_bio(ssl, bio, bio);

    while (1) {
        if (is_cancelled_any(cancel_flag, NULL)) {
            set_openssl_error(err_buf, err_buf_len, "TLS handshake cancelled");
            SSL_free(ssl);
            SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
            restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
            restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
            return NULL;
        }
        int ret = SSL_connect(ssl);
        if (ret == 1) {
            break;
        }
        int saved_errno = errno;
        int err = SSL_get_error(ssl, ret);
        if (err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE) {
            if (wait_for_ssl_io(fd, err, 30000, cancel_flag, NULL) == 0) {
                continue;
            }
            set_openssl_error(
                err_buf,
                err_buf_len,
                is_cancelled_any(cancel_flag, NULL)
                    ? "TLS handshake cancelled"
                    : "SSL_connect timed out"
            );
        } else if (err == SSL_ERROR_SYSCALL && (saved_errno == EPIPE || saved_errno == ECONNRESET)) {
            set_openssl_error(err_buf, err_buf_len, "SSL_connect failed: peer closed connection");
        } else {
            set_openssl_error(err_buf, err_buf_len, "SSL_connect failed");
        }
        SSL_free(ssl);
        SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        return NULL;
    }

    // Verify the peer presented the exact DeviceCertificate from the pairing record
    // before sending any lockdown or installation traffic.
    if (verify_peer_certificate(ssl, device_cert_pem, device_cert_len) != 0) {
        set_openssl_error(
            err_buf,
            err_buf_len,
            "Apple Watch peer certificate did not match pairing record DeviceCertificate"
        );
        SSL_shutdown(ssl);
        SSL_free(ssl);
        SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        return NULL;
    }

    xtl_tls_t handle = calloc(1, sizeof(struct xtl_tls));
    if (!handle) {
        SSL_shutdown(ssl);
        SSL_free(ssl);
        SSL_CTX_free(ctx);
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
        set_openssl_error(err_buf, err_buf_len, "Out of memory");
        return NULL;
    }
    handle->ctx = ctx;
    handle->ssl = ssl;
    handle->fd = fd;
    handle->saved_fd_flags = saved_fd_flags;
    handle->restore_fd_flags = restore_fd_flags;
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    handle->saved_nosigpipe = saved_nosigpipe;
    handle->restore_nosigpipe = restore_nosigpipe;
#endif
    atomic_init(&handle->cancelled, 0);
    handle->cancel_token = cancel_token;
    return handle;
}

void xtl_tls_cancel(xtl_tls_t tls) {
    if (tls) {
        atomic_store(&tls->cancelled, 1);
    }
}

int xtl_tls_write_all(xtl_tls_t tls, const void *data, size_t len) {
    const unsigned char *ptr = (const unsigned char *)data;
    size_t remaining = len;
    int fd = SSL_get_fd(tls->ssl);
    const atomic_int *token_flag = tls->cancel_token ? &tls->cancel_token->cancelled : NULL;
    while (remaining > 0) {
        if (is_cancelled_any(&tls->cancelled, token_flag)) {
            return -1;
        }
        int chunk = remaining > (size_t)INT_MAX ? INT_MAX : (int)remaining;
        int n = SSL_write(tls->ssl, ptr, chunk);
        if (n > 0) {
            ptr += n;
            remaining -= (size_t)n;
        } else {
            int err = SSL_get_error(tls->ssl, n);
            if ((err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE)
                && wait_for_ssl_io(fd, err, 60000, &tls->cancelled, token_flag) == 0) {
                continue;
            }
            return -1;
        }
    }
    return 0;
}

int xtl_tls_read_exact(xtl_tls_t tls, void *buf, size_t len) {
    unsigned char *ptr = (unsigned char *)buf;
    size_t remaining = len;
    int fd = SSL_get_fd(tls->ssl);
    const atomic_int *token_flag = tls->cancel_token ? &tls->cancel_token->cancelled : NULL;
    while (remaining > 0) {
        if (is_cancelled_any(&tls->cancelled, token_flag)) {
            return -1;
        }
        int chunk = remaining > (size_t)INT_MAX ? INT_MAX : (int)remaining;
        int n = SSL_read(tls->ssl, ptr, chunk);
        if (n > 0) {
            ptr += n;
            remaining -= (size_t)n;
        } else {
            int err = SSL_get_error(tls->ssl, n);
            if ((err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE)
                && wait_for_ssl_io(fd, err, 120000, &tls->cancelled, token_flag) == 0) {
                continue;
            }
            return -1;
        }
    }
    return 0;
}

int xtl_fd_write_all(
    int fd,
    const void *data,
    size_t len,
    int timeout_ms,
    xtl_tls_cancel_token_t cancel_token,
    void (*on_wait)(void *),
    void *on_wait_ctx
) {
    if (len == 0) {
        return 0;
    }
    const atomic_int *cancel_flag = cancel_token ? &cancel_token->cancelled : NULL;
    if (is_cancelled_any(cancel_flag, NULL)) {
        return -2;
    }

    int saved_fd_flags = 0;
    int restore_fd_flags = 0;
#ifndef MSG_DONTWAIT
    saved_fd_flags = fcntl(fd, F_GETFL, 0);
    if (saved_fd_flags < 0) {
        return -1;
    }
    if ((saved_fd_flags & O_NONBLOCK) == 0) {
        if (fcntl(fd, F_SETFL, saved_fd_flags | O_NONBLOCK) < 0) {
            return -1;
        }
        restore_fd_flags = 1;
    }
#endif

#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    int saved_nosigpipe = 0;
    int restore_nosigpipe = 0;
    socklen_t nosigpipe_len = sizeof(saved_nosigpipe);
    if (getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &saved_nosigpipe, &nosigpipe_len) < 0) {
        restore_socket_options(fd, restore_fd_flags, saved_fd_flags, 0, 0);
        return -1;
    }
    if (saved_nosigpipe == 0) {
        int one = 1;
        if (setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) < 0) {
            restore_socket_options(fd, restore_fd_flags, saved_fd_flags, 0, 0);
            return -1;
        }
        restore_nosigpipe = 1;
    }
#endif

    const unsigned char *ptr = (const unsigned char *)data;
    size_t remaining = len;
    int result = 0;
    int notified_wait = 0;
    const int64_t budget_ms = timeout_ms > 0 ? (int64_t)timeout_ms : 1;
    int64_t deadline_ms = monotonic_ms() + budget_ms;
    const int slice_ms = 250;
    int send_flags = 0;
#ifdef MSG_NOSIGNAL
    send_flags |= MSG_NOSIGNAL;
#endif
#ifdef MSG_DONTWAIT
    send_flags |= MSG_DONTWAIT;
#endif

    while (remaining > 0) {
        if (is_cancelled_any(cancel_flag, NULL)) {
            result = -2;
            break;
        }
        ssize_t n = send(fd, ptr, remaining, send_flags);
        if (n > 0) {
            ptr += (size_t)n;
            remaining -= (size_t)n;
            deadline_ms = monotonic_ms() + budget_ms;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (on_wait && !notified_wait) {
                notified_wait = 1;
                on_wait(on_wait_ctx);
            }
            int64_t now_ms = monotonic_ms();
            if (now_ms >= deadline_ms) {
                result = -3;
                break;
            }
            int64_t left_ms = deadline_ms - now_ms;
            int wait_ms = left_ms < slice_ms ? (int)left_ms : slice_ms;
            struct pollfd pfd;
            pfd.fd = fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int rc = poll(&pfd, 1, wait_ms);
            if (rc < 0 && errno != EINTR) {
                result = -1;
                break;
            }
            continue;
        }
        result = -1;
        break;
    }

#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    restore_socket_options(fd, restore_fd_flags, saved_fd_flags, restore_nosigpipe, saved_nosigpipe);
#else
    restore_socket_options(fd, restore_fd_flags, saved_fd_flags);
#endif
    return result;
}

void xtl_tls_free(xtl_tls_t tls) {
    if (!tls) {
        return;
    }
    if (tls->ssl) {
        SSL_shutdown(tls->ssl);
        SSL_free(tls->ssl);
    }
    if (tls->ctx) {
        SSL_CTX_free(tls->ctx);
    }
#if !defined(MSG_NOSIGNAL) && defined(SO_NOSIGPIPE)
    restore_socket_options(
        tls->fd,
        tls->restore_fd_flags,
        tls->saved_fd_flags,
        tls->restore_nosigpipe,
        tls->saved_nosigpipe
    );
#else
    restore_socket_options(tls->fd, tls->restore_fd_flags, tls->saved_fd_flags);
#endif
    free(tls);
}

static EVP_PKEY *generate_rsa_2048_key(void) {
    EVP_PKEY_CTX *pctx = EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, NULL);
    if (!pctx) {
        return NULL;
    }
    EVP_PKEY *pkey = NULL;
    if (EVP_PKEY_keygen_init(pctx) <= 0
        || EVP_PKEY_CTX_set_rsa_keygen_bits(pctx, 2048) <= 0
        || EVP_PKEY_keygen(pctx, &pkey) <= 0) {
        EVP_PKEY_free(pkey);
        pkey = NULL;
    }
    EVP_PKEY_CTX_free(pctx);
    return pkey;
}

static int add_x509_ext(X509 *cert, X509 *issuer, int nid, const char *value) {
    X509V3_CTX ctx;
    X509V3_set_ctx_nodb(&ctx);
    X509V3_set_ctx(&ctx, issuer, cert, NULL, NULL, 0);
    X509_EXTENSION *ext = X509V3_EXT_conf_nid(NULL, &ctx, nid, value);
    if (!ext) {
        return -1;
    }
    int ok = X509_add_ext(cert, ext, -1);
    X509_EXTENSION_free(ext);
    return ok == 1 ? 0 : -1;
}

static X509 *build_pair_cert(
    EVP_PKEY *subject_key,
    X509 *issuer_cert,
    EVP_PKEY *signing_key,
    int is_ca,
    int include_ski
) {
    X509 *cert = X509_new();
    if (!cert) {
        return NULL;
    }
    if (X509_set_version(cert, 2) != 1
        || ASN1_INTEGER_set(X509_get_serialNumber(cert), 1) != 1
        || !X509_gmtime_adj(X509_getm_notBefore(cert), -60)
        || !X509_gmtime_adj(X509_getm_notAfter(cert), 60L * 60L * 24L * 365L * 10L)
        || X509_set_pubkey(cert, subject_key) != 1) {
        X509_free(cert);
        return NULL;
    }

    X509 *ext_issuer = issuer_cert ? issuer_cert : cert;
    if (is_ca) {
        if (add_x509_ext(cert, ext_issuer, NID_basic_constraints, "critical,CA:TRUE") != 0) {
            X509_free(cert);
            return NULL;
        }
    } else {
        if (add_x509_ext(cert, ext_issuer, NID_basic_constraints, "critical,CA:FALSE") != 0
            || add_x509_ext(cert, ext_issuer, NID_key_usage, "critical,digitalSignature,keyEncipherment") != 0) {
            X509_free(cert);
            return NULL;
        }
        if (include_ski && add_x509_ext(cert, ext_issuer, NID_subject_key_identifier, "hash") != 0) {
            X509_free(cert);
            return NULL;
        }
    }

    if (X509_sign(cert, signing_key, EVP_sha256()) == 0) {
        X509_free(cert);
        return NULL;
    }
    return cert;
}

static int bio_to_buffer(BIO *bio, char **out_buf, size_t *out_len) {
    char *mem_ptr = NULL;
    long mem_len = BIO_get_mem_data(bio, &mem_ptr);
    if (mem_len <= 0 || !mem_ptr) {
        return -1;
    }
    char *copy = malloc((size_t)mem_len + 1);
    if (!copy) {
        return -1;
    }
    memcpy(copy, mem_ptr, (size_t)mem_len);
    copy[mem_len] = '\0';
    *out_buf = copy;
    *out_len = (size_t)mem_len;
    return 0;
}

static int serialize_x509_pem(X509 *cert, char **out_buf, size_t *out_len) {
    BIO *bio = BIO_new(BIO_s_mem());
    if (!bio) {
        return -1;
    }
    int rc = PEM_write_bio_X509(bio, cert) == 1 ? bio_to_buffer(bio, out_buf, out_len) : -1;
    BIO_free(bio);
    return rc;
}

static int serialize_private_key_pem(EVP_PKEY *key, char **out_buf, size_t *out_len) {
    BIO *bio = BIO_new(BIO_s_mem());
    if (!bio) {
        return -1;
    }
    int rc = PEM_write_bio_PrivateKey(bio, key, NULL, NULL, 0, NULL, NULL) == 1
        ? bio_to_buffer(bio, out_buf, out_len)
        : -1;
    BIO_free(bio);
    return rc;
}

int xtl_generate_pair_certs(
    const void *device_pubkey_pem,
    size_t device_pubkey_len,
    xtl_pair_certs_t *out,
    char *err_buf,
    size_t err_buf_len
) {
    ERR_clear_error();
    memset(out, 0, sizeof(*out));

    EVP_PKEY *device_pub = load_public_key_pem(device_pubkey_pem, device_pubkey_len);
    if (!device_pub) {
        set_openssl_error(err_buf, err_buf_len, "Failed to parse device public key");
        return -1;
    }

    EVP_PKEY *root_key = generate_rsa_2048_key();
    EVP_PKEY *host_key = generate_rsa_2048_key();
    X509 *root_cert = NULL;
    X509 *host_cert = NULL;
    X509 *device_cert = NULL;
    int rc = -1;

    if (!root_key || !host_key) {
        set_openssl_error(err_buf, err_buf_len, "Failed to generate RSA-2048 pairing keys");
        goto cleanup;
    }

    root_cert = build_pair_cert(root_key, NULL, root_key, 1, 0);
    if (!root_cert) {
        set_openssl_error(err_buf, err_buf_len, "Failed to build root certificate");
        goto cleanup;
    }

    host_cert = build_pair_cert(host_key, root_cert, root_key, 0, 0);
    if (!host_cert) {
        set_openssl_error(err_buf, err_buf_len, "Failed to build host certificate");
        goto cleanup;
    }

    device_cert = build_pair_cert(device_pub, root_cert, root_key, 0, 1);
    if (!device_cert) {
        set_openssl_error(err_buf, err_buf_len, "Failed to build device certificate");
        goto cleanup;
    }

    if (serialize_x509_pem(root_cert, &out->root_cert_pem, &out->root_cert_len) != 0
        || serialize_private_key_pem(root_key, &out->root_key_pem, &out->root_key_len) != 0
        || serialize_x509_pem(host_cert, &out->host_cert_pem, &out->host_cert_len) != 0
        || serialize_private_key_pem(host_key, &out->host_key_pem, &out->host_key_len) != 0
        || serialize_x509_pem(device_cert, &out->device_cert_pem, &out->device_cert_len) != 0) {
        set_openssl_error(err_buf, err_buf_len, "Failed to serialize pairing certificates");
        xtl_pair_certs_free(out);
        goto cleanup;
    }

    rc = 0;

cleanup:
    X509_free(device_cert);
    X509_free(host_cert);
    X509_free(root_cert);
    EVP_PKEY_free(host_key);
    EVP_PKEY_free(root_key);
    EVP_PKEY_free(device_pub);
    return rc;
}

void xtl_pair_certs_free(xtl_pair_certs_t *certs) {
    if (!certs) {
        return;
    }
    if (certs->root_key_pem && certs->root_key_len > 0) {
        OPENSSL_cleanse(certs->root_key_pem, certs->root_key_len);
    }
    if (certs->host_key_pem && certs->host_key_len > 0) {
        OPENSSL_cleanse(certs->host_key_pem, certs->host_key_len);
    }
    free(certs->root_cert_pem);
    free(certs->root_key_pem);
    free(certs->host_cert_pem);
    free(certs->host_key_pem);
    free(certs->device_cert_pem);
    memset(certs, 0, sizeof(*certs));
}
