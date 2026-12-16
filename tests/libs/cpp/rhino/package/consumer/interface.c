#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>

#include "rhino/session/library.h"
#include "rhino/values/errors.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static bool incompatible(uint64_t digest, uint64_t bit) {
    return bit == 0 || (rhino_interface_verify(digest ^ bit) == rhino_status_unsupported && incompatible(digest, bit >> 1U));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

int main(void) {
    const uint64_t digest = RHINO_INTERFACE_DIGEST;
    return rhino_interface_verify(digest) == rhino_status_done && incompatible(digest, UINT64_C(1) << 63U) ? EXIT_SUCCESS : EXIT_FAILURE;
}
