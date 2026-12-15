#include <stdio.h>
#include <stdlib.h>

#include "rhino/core/runtime.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

int main() {
    const rasm_rhino_uuid product = {1U, 0U, 0U, {0U}};
    rasm_rhino_session* session = nullptr;
    const rasm_rhino_status status = rasm_rhino_open(RASM_RHINO_INTERFACE_DIGEST ^ 1ULL, product, &session);
    fprintf(stderr, "digest: mismatched\nexpected status: %u\nstatus: %u\nsession returned: %d\n", rasm_rhino_status_unsupported, status, session != nullptr);
    return status == rasm_rhino_status_unsupported && session == nullptr ? EXIT_SUCCESS : EXIT_FAILURE;
}
