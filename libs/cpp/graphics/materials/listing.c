#include <stddef.h>
#include <stdio.h>

#include "stages.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MEASURED(value) _Generic((value), const char*: text, default: number)(value);

static void text(const char* value) { printf("\"%s\"\n", value); }

static void number(double value) { printf("%.17g\n", value); }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    const material_texel unformed = material_texel_unformed();
#include "values.inc"
    return 0;
}
