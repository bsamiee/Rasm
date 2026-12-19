#pragma once

#include "graphics/effects/materials/field.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Illuminated_field {
    shader_surface_finish finish;
    const device uchar* payload;

    auto studio() const -> const device shader_finish_studio& { return *reinterpret_cast<const device shader_finish_studio*>(payload); }

    auto lights() const -> const device shader_finish_light* { return reinterpret_cast<const device shader_finish_light*>(step_after<shader_finish_studio>(payload)); }

    auto material(const bool lit = true) const -> Material_field { return {finish, lit ? reinterpret_cast<const device uchar*>(lights() + studio().lights) : payload}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::noinline]] auto finish_color(const Surface_material sample, const Surface_relief relief, const Illuminated_field field, const float2 orientation) -> float3;
