#include <stddef.h>
#include <stdio.h>

#include "stages.h"

int main(void) {
    const material_texel unformed = material_texel_unformed();
    const double values[] = {
#include "values.inc"
    };
    for (size_t index = 0U; index < sizeof values / sizeof *values; ++index) {
        printf("%.9g\n", values[index]);
    }
    return (int)(unformed.coverage - 1.0F);
}
