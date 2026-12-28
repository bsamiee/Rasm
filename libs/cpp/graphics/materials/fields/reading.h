#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(field, 1.0F) material_reading {
    material_property property MEANING("Property read, every lane of it in its own unit");
    uint32_t surface SURFACE("Surface it is read off");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_reading;

static_assert(sizeof(material_reading) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sample_of(const Dual<2> held) -> Field_sample { return Field_sample(held); }

static inline auto sample_of(const Differential held) -> Field_sample { return Field_sample(held.field()); }

static inline auto sample_of(const Filtered held) -> Field_sample { return Field_sample(held.field()); }

static inline auto sample_of(const float held) -> Field_sample { return Field_sample(Dual<2>(metal::min(held, FLT_MAX))); }

static inline auto sample_of(const float2 held) -> Field_sample { return Field_sample(float4(held, 0.0F, 0.0F)); }

static inline auto sample_of(const float3 held) -> Field_sample { return Field_sample(float4(held, 0.0F)); }

#define HELD_READ(name, number, lanes, start, weight, type, member, ...) named == material_property_##name ? varied(sample_of(held.member)):
#define AROUND_READ(name, ...) named == material_property_##name ? sample_of(around.name):

template <typename Read>
inline auto material_reading::operator()(const Field_site, const Read read) const -> Field_sample {
    const Surface_state held = read.surface(surface);
    const auto& around = held.surroundings;
    const uint named = uint(property);
    const auto varied = [&](const Field_sample sample) { return with<&Field_sample::variance>(sample, sample.variance + held.varied(named)); };
    const auto shown = [&] {
        const material_texel texel = texel_of(held, 1.0F);
        const auto row = [&](const uint wanted) { return each_row(texel, [&](const uint index, const float4 stored) { return metal::select(float4(0.0F), stored, bool4(index == wanted)); }); };
        return Field_sample(property_value(row, named));
    };
    return named == material_property_visibility ? sample_of(around.visibility.field() * held.local_visibility) : MATERIAL_PROPERTIES(HELD_READ, AROUND_READ, NOTHING) shown();
}

#endif
