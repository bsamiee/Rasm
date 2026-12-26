#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "presets.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Measured {
    double (*read_scalar)(const void*);
    const void* address;
    double literal;
    const char* (*unit_name)(parameter_unit);
} Measured;

// --- [OPERATIONS] ----------------------------------------------------------------------

#define READER(type) \
    static double read_##type(const void* address) { \
        type value; \
        memcpy(&value, address, sizeof(value)); \
        return value; \
    }

READER(float)
READER(uint32_t)
READER(int32_t)
READER(uint16_t)
READER(uint8_t)

#define NUMBER(value) {.literal = value}
#define LANE(type, place, lane) {.read_scalar = read_##type, .address = (const unsigned char*)&(place) + sizeof(type) * (lane)}
#define UNIT(unit) {.literal = unit, .unit_name = parameter_unit_code}

// --- [VALUES] --------------------------------------------------------------------------

static material_texel unformed;

static const Measured measurements[] = {
#include "values.inc"
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

int main(void) {
    unformed = material_texel_unformed();
    for (size_t index = 0; index < sizeof(measurements) / sizeof(measurements[0]); ++index) {
        const Measured held = measurements[index];
        held.unit_name != nullptr ? printf("\"%s\"\n", held.unit_name((parameter_unit)held.literal)) : printf("%.17g\n", held.read_scalar != nullptr ? held.read_scalar(held.address) : held.literal);
    }
    return 0;
}
