/*
 * The optimisation blockers sntrup761.c declares extern. OpenSSH defines them
 * in kexsntrup761x25519.c. They are always zero; being volatile, they stop the
 * compiler from turning constant-time arithmetic into branches.
 */
#include "includes.h"

#ifdef USE_SNTRUP761X25519
#include "crypto_api.h"

volatile crypto_int16 crypto_int16_optblocker = 0;
volatile crypto_int32 crypto_int32_optblocker = 0;
volatile crypto_int64 crypto_int64_optblocker = 0;
#endif
