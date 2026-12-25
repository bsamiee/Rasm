#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/materials/field.h"
#include "graphics/shading/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Patina {
    shader_patina record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        constexpr float deviation = 0.15F;
        const auto place = at * float3(1.0F / record.patch);
        const auto patched = [&] {
            const float3 growth = filtered_fbm(place, {4.0F, 0.55F, 2.2F}, field.finish.seed) / deviation;
            const float band = metal::max(record.margin, metal::length(growth.yz)) + FLT_EPSILON;
            const float front = growth.x - normal_quantile(1.0F - metal::clamp(record.age, 0.001F, 0.999F));
            return metal::smoothstep(-0.5F * band, 0.5F * band, front);
        };
        const float crust = record.age > 0.0F ? crossfade(detail_weight(place.footprint()), patched, [&] { return record.age; }) : 0.0F;
        const float film = metal::saturate(4.0F * record.age);
        const float3 clean = record.sourced != 0U ? source.rgb : record.metal.rgb;
        const float3 grown = record.crust.rgb * (1.0F + record.bloom * 4.0F * crust * (1.0F - crust));
        const float3 color = metal::mix(metal::mix(clean, record.tarnish.rgb, film), grown, crust);
        const float roughness = phase_roughness(field.finish.roughness, record.roughness, metal::max(0.5F * film, crust), 0.0F);
        auto surface = field.built(float4(color, 1.0F), record.thickness * crust, roughness, float4(crust, film, 0.0F, 0.0F));
        surface.metalness = (1.0F - film) * (1.0F - crust);
        return surface;
    }
};

static inline auto material_source_coverage(const device Patina& pattern, const float4 source) -> float { return pattern.record.sourced != 0U ? source.a : 1.0F; }

#endif
