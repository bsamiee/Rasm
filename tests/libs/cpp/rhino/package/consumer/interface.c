#include "rhino/session/interface.h"

#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "rhino/session/interface_digest.h"
#include "rhino/values/errors.h"

// --- [TESTS] ---------------------------------------------------------------------------

static bool verify(uint64_t digest, rhino_status expected) {
    const rhino_status actual = rhino_interface_verify(digest);
    return actual == expected || ((void)fprintf(stderr, "interface digest 0x%016" PRIx64 " returned %" PRIu32 ", expected %" PRIu32 "\n", digest, +actual, +expected), false);
}

static bool reject_single_bit_changes(uint64_t digest, uint64_t bit) { return bit == 0 || (verify(digest ^ bit, rhino_status_unsupported) && reject_single_bit_changes(digest, bit >> 1U)); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    const uint64_t digest = rhino_interface_digest;
    const uint64_t highest_bit = UINT64_MAX ^ (UINT64_MAX >> 1U);
    return verify(digest, rhino_status_done) && reject_single_bit_changes(digest, highest_bit) && verify(digest, rhino_status_done) ? EXIT_SUCCESS : EXIT_FAILURE;
}
