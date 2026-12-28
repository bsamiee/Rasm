#include <stdint.h>
#include <stdlib.h>

#include "rhino/errors.h"
#include "rhino/interface_digest.h"
#include "rhino/session.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    const uint64_t digest = rhino_interface_digest;
    return rhino_interface_verify(digest) == rhino_status_done && rhino_interface_verify(digest ^ 1U) == rhino_status_unsupported ? EXIT_SUCCESS : EXIT_FAILURE;
}
