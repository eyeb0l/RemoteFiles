/*
 * Local glue for OpenSSH's sntrup761.c, which is kept byte-for-byte as upstream
 * ships it. OpenSSH's own includes.h pulls in its configuration; this one only
 * enables the code, on Apple platforms, where crypto_api.h can find SHA-512 and
 * arc4random. See Vendor/swift-nio-ssh/UPSTREAM.md.
 */
#ifndef NIOSSH_SNTRUP761_INCLUDES_H
#define NIOSSH_SNTRUP761_INCLUDES_H

#if defined(__APPLE__)
#define USE_SNTRUP761X25519 1
/* Declares memset_s, which crypto_api.h uses for OpenSSH's explicit_bzero. */
#define __STDC_WANT_LIB_EXT1__ 1
#endif

#endif
