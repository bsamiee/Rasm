#pragma once

#include "graphics/shading/fields/response.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/value_scale.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) chart_scalar : uint32_t {
    chart_scalar_constant MEANING("One number for every row"),
    chart_scalar_row MEANING("Number of the row itself"),
    chart_scalar_float16,
    chart_scalar_float32,
    chart_scalar_float64,
    chart_scalar_int8,
    chart_scalar_int16,
    chart_scalar_int32,
    chart_scalar_int64,
    chart_scalar_uint8,
    chart_scalar_uint16,
    chart_scalar_uint32,
    chart_scalar_uint64
} chart_scalar;

typedef struct chart_column {
#ifdef __METAL_VERSION__
    const device uchar* values;
    const device uchar* present;
#else
    uint64_t values MEANING("GPU address of the first number");
    uint64_t present MEANING("GPU address of one bit for each number, set where there is one, as Arrow keeps them. 0 where none is missing");
#endif
    packed_float2 origin MEANING("Taken from each number as the sum of two, so a time in seconds keeps its fraction");
    float number MEANING("Number of every row in a constant column");
    uint32_t stride PARAMETER(parameter_unit_one, 0U, 0xFFFFFFFFU, "Bytes from one number to the next");
    uint32_t first MEANING("Place of row 0 in the memory. Rows run on from its end to its start");
    uint32_t capacity MEANING("Numbers the memory holds, 0 where rows never run on");
    chart_scalar scalar;
    uint32_t count MEANING("Rows it states. Any past them is missing, so two states of a chart can differ in length. 0 for no limit");
} chart_column;

typedef struct chart_channel {
    chart_column column;
    metal_table_texture ranks MEANING("Values in rising order, for a ranked scale");
    field_response response MEANING("What the drawing takes at each share of the scale: a size, a turn or a color");
    value_scale scale;
    uint32_t reserved;
} chart_channel;

static_assert(sizeof(chart_column) == 48U && alignof(chart_column) == 8U);
static_assert(__builtin_offsetof(chart_column, origin) == 16U && __builtin_offsetof(chart_column, stride) == 28U);
static_assert(sizeof(chart_channel) == 120U && __builtin_offsetof(chart_channel, response) == 56U && __builtin_offsetof(chart_channel, scale) == 80U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace charts {

// --- [NUMBERS]

static inline auto difference(const long number, const float2 origin) -> float { return float(number - long(origin.x) - long(origin.y)); }

static inline auto difference(const float number, const float2 origin) -> float {
#pragma METAL fp math_mode(safe)
    return (number - origin.x) - origin.y;
}

static inline auto double_difference(const ulong bits, const float2 origin) -> float {
#pragma METAL fp math_mode(safe)
    constexpr ulong fraction = 52UL;
    constexpr ulong lower = 29UL;
    constexpr ulong implied = 1UL << fraction;
    constexpr int bias = 1023;
    const int exponent = int((bits >> fraction) & 0x7FFUL) - bias;
    const ulong digits = (bits & (implied - 1UL)) | implied;
    const float side = (bits >> 63UL) != 0UL ? -1.0F : 1.0F;
    const float high = metal::ldexp(float(digits >> lower), exponent - int(fraction - lower));
    const float low = metal::ldexp(float(digits & ((1UL << lower) - 1UL)), exponent - int(fraction));
    const float number = (side * high - origin.x) + (side * low - origin.y);
    return exponent == -bias ? -origin.x - origin.y : exponent <= bias ? number : digits == implied ? side * INFINITY : NAN;
}

static inline auto ordered_bits(const float number) -> uint {
    const uint bits = as_type<uint>(number);
    return (bits >> 31U) != 0U ? ~bits : bits | (1U << 31U);
}

static inline auto ordered_number(const uint bits) -> float { return as_type<float>((bits >> 31U) != 0U ? bits & ~(1U << 31U) : ~bits); }

// --- [ROWS]

static inline auto column_value(const chart_column column, const uint row) -> float {
    const uint before_end = column.capacity - column.first;
    const uint at = column.capacity == 0U ? column.first + row : row < before_end ? column.first + row : row - before_end;
    const float2 origin(column.origin);
    const device uchar* const place = column.values + size_t(at) * column.stride;
    const auto read = [&]() -> float {
        switch (column.scalar) {
        case chart_scalar_constant:
            return column.number;
        case chart_scalar_row:
            return difference(long(row), origin);
        case chart_scalar_float16:
            return difference(float(*reinterpret_cast<const device half*>(place)), origin);
        case chart_scalar_float32:
            return difference(*reinterpret_cast<const device float*>(place), origin);
        case chart_scalar_float64:
            return double_difference(*reinterpret_cast<const device ulong*>(place), origin);
        case chart_scalar_int8:
            return difference(long(*reinterpret_cast<const device char*>(place)), origin);
        case chart_scalar_int16:
            return difference(long(*reinterpret_cast<const device short*>(place)), origin);
        case chart_scalar_int32:
            return difference(long(*reinterpret_cast<const device int*>(place)), origin);
        case chart_scalar_int64:
            return difference(*reinterpret_cast<const device long*>(place), origin);
        case chart_scalar_uint8:
            return difference(long(*place), origin);
        case chart_scalar_uint16:
            return difference(long(*reinterpret_cast<const device ushort*>(place)), origin);
        case chart_scalar_uint32:
            return difference(long(*reinterpret_cast<const device uint*>(place)), origin);
        case chart_scalar_uint64:
            return difference(long(*reinterpret_cast<const device ulong*>(place)), origin);
        }
    };
    const bool stated = column.count == 0U || row < column.count;
    const bool held = column.scalar <= chart_scalar_row || column.present == nullptr || ((column.present[at >> 3U] >> (at & 7U)) & 1U) != 0U;
    return stated && held ? read() : NAN;
}

[[gnu::always_inline]] static inline auto channel_colors(const chart_channel channel) -> Value_colors { return {channel.scale, channel.ranks, channel.response}; }

[[gnu::always_inline]] static inline auto channel_answer(const chart_channel channel, const uint row) -> float4 { return channel_colors(channel).at(column_value(channel.column, row)); }

}
#endif
