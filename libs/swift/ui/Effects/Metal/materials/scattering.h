#pragma once

#include "graphics/effects/materials/field.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Illuminated_field {
    shader_surface_finish finish;
    const device uchar* payload;
    float3 underlay = float3(0.0F);

    auto studio() const -> const device shader_finish_studio& { return *reinterpret_cast<const device shader_finish_studio*>(payload); }

    auto lights() const -> const device shader_finish_light* { return reinterpret_cast<const device shader_finish_light*>(step_after(studio())); }

    auto material(const bool lit = true, const float meters_per_unit = 1.0F) const -> Material_field {
        return {finish, lit ? step_after<shader_finish_light>(lights(), studio().lights) : payload, meters_per_unit};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::noinline]] auto finish_color(const Surface_material sample, const Surface_relief relief, const Illuminated_field field, const float2 orientation) -> float3;
