#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "presets.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Measured {
    double (*read)(const void*);
    const void* at;
    double number;
    const char* (*code)(parameter_unit);
} Measured;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define READER(type) \
    static double read_##type(const void* at) { return *(const type*)at; }

READER(float)
READER(uint32_t)
READER(int32_t)
READER(uint16_t)
READER(uint8_t)

#define NUMBER(value) {.number = value}
#define LANE(type, place, lane) {.read = read_##type, .at = (const type*)&place + lane}
#define UNIT(unit) {.number = unit, .code = parameter_unit_code}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

static material_texel unformed;

static const Measured measured[] = {
#include "values.inc"
};

int main(void) {
    unformed = material_texel_unformed();
    for (size_t index = 0; index < sizeof(measured) / sizeof(measured[0]); ++index) {
        const Measured held = measured[index];
        held.code != nullptr ? printf("\"%s\"\n", held.code((parameter_unit)held.number)) : printf("%.17g\n", held.read != nullptr ? held.read(held.at) : held.number);
    }
    return 0;
}
