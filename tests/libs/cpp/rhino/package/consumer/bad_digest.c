#include <stdio.h>
#include <stdlib.h>

#include "rhino/runtime/runtime.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

int main() {
    const rasm_rhino_uuid product = {1U, 0U, 0U, {0U}};
    rasm_rhino_session* session = nullptr;
    const rasm_rhino_status status = rasm_rhino_open(RASM_RHINO_INTERFACE_DIGEST ^ 1ULL, product, &session);
    const bool refused = status == rasm_rhino_status_unsupported && session == nullptr;
    if (!refused) {
        fprintf(stderr, "Wrong digest: expected unsupported (%u) and cleared session; got %u, session returned: %d\n", rasm_rhino_status_unsupported, status, session != nullptr);
    }
    return refused ? EXIT_SUCCESS : EXIT_FAILURE;
}
