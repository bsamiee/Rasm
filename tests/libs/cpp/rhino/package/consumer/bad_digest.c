#include <stdio.h>
#include <stdlib.h>

#include "rhino/session/library.h"
#include "rhino/values/errors.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

int main() {
    const rasm_rhino_status status = rasm_rhino_interface_verify(RASM_RHINO_INTERFACE_DIGEST ^ 1ULL);
    fprintf(stderr, "digest: mismatched\nexpected status: %u\nstatus: %u\n", rasm_rhino_status_unsupported, status);
    return status == rasm_rhino_status_unsupported ? EXIT_SUCCESS : EXIT_FAILURE;
}
