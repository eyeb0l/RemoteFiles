/*
 * Streamlined NTRU Prime 761 (sntrup761), the key encapsulation mechanism in
 * the sntrup761x25519-sha512 key exchange. The implementation is OpenSSH's
 * public-domain copy of SUPERCOP's; see Vendor/swift-nio-ssh/UPSTREAM.md.
 * Available on Apple platforms only.
 */
#ifndef CNIOSSH_SNTRUP761_H
#define CNIOSSH_SNTRUP761_H

#define crypto_kem_sntrup761_PUBLICKEYBYTES 1158
#define crypto_kem_sntrup761_SECRETKEYBYTES 1763
#define crypto_kem_sntrup761_CIPHERTEXTBYTES 1039
#define crypto_kem_sntrup761_BYTES 32

/* Each returns 0. Decapsulation rejects implicitly: a bad ciphertext yields an unrelated secret. */
int nio_ssh_sntrup761_keypair(unsigned char *pk, unsigned char *sk);
int nio_ssh_sntrup761_enc(unsigned char *cstr, unsigned char *k, const unsigned char *pk);
int nio_ssh_sntrup761_dec(unsigned char *k, const unsigned char *cstr, const unsigned char *sk);

#endif
