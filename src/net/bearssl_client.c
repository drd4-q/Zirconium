#include "bearssl.h"
#include <string.h>

#define ROOT_LIMIT 96
#define ROOT_DN_LIMIT 1024
#define ROOT_KEY_LIMIT 1024

/* The browser runs one foreground request at a time. */
static br_ssl_client_context client;
static br_x509_minimal_context validator;
static unsigned char record_buffer[BR_SSL_BUFSIZE_BIDI];
static br_x509_trust_anchor anchors[ROOT_LIMIT];
static struct {
    unsigned char dn[ROOT_DN_LIMIT];
    unsigned char key[ROOT_KEY_LIMIT];
} anchor_bytes[ROOT_LIMIT];
static size_t anchor_count;

static unsigned char address[4];
static int verify_address;
static int leaf;
static size_t leaf_len;
static unsigned char leaf_bytes[16384];
static const br_x509_class *x509_adapter;

extern int browser_verify_ipv4(const unsigned char *certificate, size_t length,
    const unsigned char *expected_address);

static void start_chain(const br_x509_class **ctx, const char *server_name)
{
    (void)ctx;
    leaf = 1;
    leaf_len = 0;
    validator.vtable->start_chain(&validator.vtable,
        verify_address ? NULL : server_name);
}

static void start_cert(const br_x509_class **ctx, uint32_t length)
{
    (void)ctx;
    validator.vtable->start_cert(&validator.vtable, length);
}

static void append_cert(const br_x509_class **ctx, const unsigned char *buf,
    size_t len)
{
    (void)ctx;
    if (verify_address && leaf) {
        if (len <= sizeof leaf_bytes - leaf_len) {
            memcpy(leaf_bytes + leaf_len, buf, len);
            leaf_len += len;
        } else {
            /* An overlong leaf cannot be parsed as a complete certificate. */
            leaf_len = sizeof leaf_bytes;
        }
    }
    validator.vtable->append(&validator.vtable, buf, len);
}

static void end_cert(const br_x509_class **ctx)
{
    (void)ctx;
    leaf = 0;
    validator.vtable->end_cert(&validator.vtable);
}

static unsigned end_chain(const br_x509_class **ctx)
{
    (void)ctx;
    unsigned result = validator.vtable->end_chain(&validator.vtable);
    if (result == 0 && verify_address &&
        (leaf_len == sizeof leaf_bytes || !browser_verify_ipv4(leaf_bytes, leaf_len, address))) {
        return BR_ERR_X509_BAD_SERVER_NAME;
    }
    return result;
}

static const br_x509_pkey *get_pkey(const br_x509_class *const *ctx,
    unsigned *usages)
{
    (void)ctx;
    return validator.vtable->get_pkey(&validator.vtable, usages);
}

static const br_x509_class x509_vtable = {
    sizeof x509_adapter, start_chain, start_cert, append_cert, end_cert,
    end_chain, get_pkey
};

struct dn_capture {
    unsigned char *out;
    size_t length;
    int overflow;
};

static void save_dn(void *context, const void *bytes, size_t length)
{
    struct dn_capture *capture = context;
    if (length > ROOT_DN_LIMIT - capture->length) {
        capture->overflow = 1;
        return;
    }
    memcpy(capture->out + capture->length, bytes, length);
    capture->length += length;
}

void browser_tls_reset_trust(void)
{
    anchor_count = 0;
}

int browser_tls_add_root(const unsigned char *der, size_t length)
{
    if (anchor_count == ROOT_LIMIT) return 0;
    br_x509_decoder_context decoder;
    struct dn_capture dn = { anchor_bytes[anchor_count].dn, 0, 0 };
    br_x509_decoder_init(&decoder, save_dn, &dn);
    br_x509_decoder_push(&decoder, der, length);
    const br_x509_pkey *key = br_x509_decoder_get_pkey(&decoder);
    if (!key || !br_x509_decoder_isCA(&decoder) || dn.overflow) return 0;

    br_x509_trust_anchor *anchor = &anchors[anchor_count];
    unsigned char *buffer = anchor_bytes[anchor_count].key;
    anchor->dn.data = dn.out;
    anchor->dn.len = dn.length;
    anchor->flags = BR_X509_TA_CA;
    anchor->pkey = *key;
    if (key->key_type == BR_KEYTYPE_RSA) {
        const br_rsa_public_key *rsa = &key->key.rsa;
        if (rsa->nlen > ROOT_KEY_LIMIT || rsa->elen > ROOT_KEY_LIMIT - rsa->nlen) return 0;
        memcpy(buffer, rsa->n, rsa->nlen);
        memcpy(buffer + rsa->nlen, rsa->e, rsa->elen);
        anchor->pkey.key.rsa.n = buffer;
        anchor->pkey.key.rsa.e = buffer + rsa->nlen;
    } else if (key->key_type == BR_KEYTYPE_EC) {
        if (key->key.ec.qlen > ROOT_KEY_LIMIT) return 0;
        memcpy(buffer, key->key.ec.q, key->key.ec.qlen);
        anchor->pkey.key.ec.q = buffer;
    } else {
        return 0;
    }
    anchor_count++;
    return 1;
}

int browser_tls_start(const char *host, const unsigned char *ipv4,
    uint32_t days, uint32_t seconds, const unsigned char *entropy, size_t size)
{
    static const uint16_t suites[] = {
        BR_TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
        BR_TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,
        BR_TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256,
        BR_TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256,
        BR_TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,
        BR_TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384,
    };
    br_ssl_client_init_full(&client, &validator, anchors, anchor_count);
    br_ssl_engine_set_versions(&client.eng, BR_TLS12, BR_TLS12);
    br_ssl_engine_set_suites(&client.eng, suites, sizeof suites / sizeof suites[0]);
    br_ssl_engine_add_flags(&client.eng, BR_OPT_NO_RENEGOTIATION);
    br_x509_minimal_set_minrsa(&validator, 256);
    br_x509_minimal_set_hash(&validator, br_sha1_ID, NULL);
    br_x509_minimal_set_time(&validator, days, seconds);
    verify_address = ipv4 != NULL;
    if (verify_address) memcpy(address, ipv4, sizeof address);
    x509_adapter = &x509_vtable;
    br_ssl_engine_set_x509(&client.eng, &x509_adapter);
    br_ssl_engine_set_buffer(&client.eng, record_buffer, sizeof record_buffer, 1);
    br_ssl_engine_inject_entropy(&client.eng, entropy, size);
    return br_ssl_client_reset(&client, verify_address ? NULL : host, 0);
}

void browser_tls_finish(void)
{
    memset(&client, 0, sizeof client);
    memset(&validator, 0, sizeof validator);
    memset(record_buffer, 0, sizeof record_buffer);
}

unsigned browser_tls_state(void)
{
    return br_ssl_engine_current_state(&client.eng);
}

int browser_tls_error(void)
{
    switch (br_ssl_engine_last_error(&client.eng)) {
    case 0: return 0;
    case BR_ERR_X509_BAD_SERVER_NAME: return 1;
    case BR_ERR_X509_NOT_TRUSTED: return 2;
    case BR_ERR_X509_EXPIRED: return 3;
    default: return 4;
    }
}

unsigned char *browser_tls_buffer(unsigned kind, size_t *length)
{
    switch (kind) {
    case BR_SSL_SENDREC: return br_ssl_engine_sendrec_buf(&client.eng, length);
    case BR_SSL_RECVREC: return br_ssl_engine_recvrec_buf(&client.eng, length);
    case BR_SSL_SENDAPP: return br_ssl_engine_sendapp_buf(&client.eng, length);
    case BR_SSL_RECVAPP: return br_ssl_engine_recvapp_buf(&client.eng, length);
    default: *length = 0; return NULL;
    }
}

void browser_tls_ack(unsigned kind, size_t length)
{
    switch (kind) {
    case BR_SSL_SENDREC: br_ssl_engine_sendrec_ack(&client.eng, length); break;
    case BR_SSL_RECVREC: br_ssl_engine_recvrec_ack(&client.eng, length); break;
    case BR_SSL_SENDAPP:
        br_ssl_engine_sendapp_ack(&client.eng, length);
        br_ssl_engine_flush(&client.eng, 0);
        break;
    case BR_SSL_RECVAPP: br_ssl_engine_recvapp_ack(&client.eng, length); break;
    }
}

size_t strlen(const char *s)
{
    size_t length = 0;
    while (s[length]) length++;
    return length;
}
