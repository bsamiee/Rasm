#pragma once

#ifndef __METAL_VERSION__

#include <stdint.h>

#include "parameter.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) texture_scalar : uint32_t {
    texture_scalar_float32,
    texture_scalar_float16,
    texture_scalar_uint32,
    texture_scalar_int32,
    texture_scalar_uint16,
    texture_scalar_int16,
    texture_scalar_uint8,
    texture_scalar_int8,
    texture_scalar_unorm16 MEANING("A share from 0 to 1, held as a whole number from 0 to 65,535"),
    texture_scalar_unorm8 MEANING("A share from 0 to 1, held as a whole number from 0 to 255")
} texture_scalar;

typedef struct texture_memory {
    void* first MEANING(
        "First texel, aligned to its scalar. A library working without a GPU takes this record wherever an operation takes a texture. It copies the record and leaves the texels where they are, so "
        "the caller keeps them in place, and those of a picture unchanged, for as long as it would keep a texture");
    uint64_t row MEANING("Bytes from one row to the next, 0 where nothing lies between them");
    uint64_t slice MEANING("Bytes from one slice to the next, 0 where nothing lies between them");
    uint32_t width;
    uint32_t height;
    uint32_t depth MEANING("Slices of a volume, 0 for a flat picture");
    uint32_t pictures MEANING("Slices of an array, 0 for one picture");
    uint32_t lanes MEANING("Numbers of one texel, 1 to 4. A lane past them reads as 0, and the fourth as 1");
    texture_scalar scalar;
} texture_memory;

static_assert(sizeof(texture_memory) == 48U && alignof(texture_memory) == 8U);

#pragma clang assume_nonnull end

#endif
