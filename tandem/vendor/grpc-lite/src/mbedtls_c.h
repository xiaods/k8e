// C API surface for src/mbedtls_c.zig (Zig 0.17 removed @cImport; the build
// translates this header into the "mbedtls_c" module).
#define MBEDTLS_USER_CONFIG_FILE "mbedtls_user_config.h"
#include <psa/crypto.h>
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/error.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>
