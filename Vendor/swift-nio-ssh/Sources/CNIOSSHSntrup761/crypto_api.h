/*
 * Local glue for OpenSSH's sntrup761.c, replacing OpenSSH's crypto_api.h with
 * only what that file uses. See Vendor/swift-nio-ssh/UPSTREAM.md.
 */
#ifndef NIOSSH_SNTRUP761_CRYPTO_API_H
#define NIOSSH_SNTRUP761_CRYPTO_API_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <CommonCrypto/CommonDigest.h>

/* Exported names carry a prefix so they cannot collide with another copy. */
#define crypto_kem_sntrup761_keypair nio_ssh_sntrup761_keypair
#define crypto_kem_sntrup761_enc nio_ssh_sntrup761_enc
#define crypto_kem_sntrup761_dec nio_ssh_sntrup761_dec
#define crypto_int16_optblocker nio_ssh_sntrup761_int16_optblocker
#define crypto_int32_optblocker nio_ssh_sntrup761_int32_optblocker
#define crypto_int64_optblocker nio_ssh_sntrup761_int64_optblocker

typedef int8_t crypto_int8;
typedef uint8_t crypto_uint8;
typedef int16_t crypto_int16;
typedef uint16_t crypto_uint16;
typedef int32_t crypto_int32;
typedef uint32_t crypto_uint32;
typedef int64_t crypto_int64;
typedef uint64_t crypto_uint64;

/* As in OpenSSH: the system's cryptographically secure generator. */
#define randombytes(buf, buf_len) arc4random_buf((buf), (buf_len))
#define small_random32() arc4random()

/* OpenSSH's portability layer supplies explicit_bzero; memset_s is never optimised away. */
static inline void
nio_ssh_sntrup761_explicit_bzero(void *p, size_t n)
{
	(void)memset_s(p, n, 0, n);
}
#define explicit_bzero nio_ssh_sntrup761_explicit_bzero

#define crypto_hash_sha512_BYTES 64U

/* Inputs are at most a ciphertext and a few bytes, far below CC_LONG's range. */
static inline int
crypto_hash_sha512(unsigned char *out, const unsigned char *in,
    unsigned long long inlen)
{
	CC_SHA512(in, (CC_LONG)inlen, out);
	return 0;
}

#include "CNIOSSHSntrup761.h"

#endif
