#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "rhino/session/library.h"
#include "rhino/values/errors.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static bool verify(uint64_t digest, rhino_status expected) {
    const rhino_status actual = rhino_interface_verify(digest);
    if (actual == expected) {
        return true;
    }
    fprintf(stderr, "interface digest 0x%016" PRIx64 " returned %d, expected %d\n", digest, (int)actual, (int)expected);
    return false;
}

static bool incompatible(uint64_t digest, uint64_t bit) { return bit == 0 || (verify(digest ^ bit, rhino_status_unsupported) && incompatible(digest, bit >> 1U)); }

// --- [COMPOSITION] ---------------------------------------------------------------------

int main(void) {
    const uint64_t digest = RHINO_INTERFACE_DIGEST;
    return verify(digest, rhino_status_done) && incompatible(digest, UINT64_C(1) << 63U) && verify(digest, rhino_status_done) ? EXIT_SUCCESS : EXIT_FAILURE;
}
