#include <sys/types.h>
#include <string.h>
#include <stdio.h>

#if defined(_WIN32)
typedef unsigned char uint8_t;
typedef uint8_t u_int8_t;
typedef unsigned short uint16_t;
typedef uint16_t u_int16_t;
typedef unsigned uint32_t;
typedef uint32_t u_int32_t;
typedef unsigned long long uint64_t;
typedef uint64_t u_int64_t;
#define snprintf _snprintf
#define __attribute__(unused)
#else
#include <stdint.h>
#endif

/* RemoteFiles: upstream used memset, which the compiler drops for a buffer that is not read again.
 * memset_s is never optimised away. */
#define explicit_bzero(s,n) ((void)memset_s((s), (n), 0, (n)))
