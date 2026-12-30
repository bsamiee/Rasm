#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "rhino/errors.h"
#include "rhino/interface_digest.h"
#include "rhino/session.h"

// --- [TESTS] ---------------------------------------------------------------------------

static bool verify(uint64_t change) {
    const uint64_t digest = rhino_interface_digest ^ change;
    const rhino_status expected = change == 0U ? rhino_status_done : rhino_status_unsupported;
    const rhino_status actual = rhino_interface_verify(digest);
    return actual == expected || ((void)fprintf(stderr, "interface digest 0x%016" PRIx64 " returned %" PRIu32 ", expected %" PRIu32 "\n", digest, +actual, +expected), false);
}

static bool verify_changes(uint64_t bit) { return verify(bit) && (bit == 0U || verify_changes(bit >> 1U)); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    constexpr uint64_t highest_bit = UINT64_MAX ^ (UINT64_MAX >> 1U);
    return verify(0U) && verify_changes(highest_bit) ? EXIT_SUCCESS : EXIT_FAILURE;
}
