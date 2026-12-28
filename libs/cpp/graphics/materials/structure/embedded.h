#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.5F) material_backing {
    packed_float3 color COLOR("Color of what lies against the far face of a clear body, as water under ice or paint behind glass, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light through the body that lands on it, 0 leaving the body clear to see through");
    STAGE
} material_backing;

#ifdef __METAL_VERSION__

#include "constituents.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/surfaces/properties.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_backing::operator()(const Surface_state held) const -> Surface_state {
    const auto laid = [&] {
        const auto& body = held.surface;
        const float landed = body.transmission.a * share;
        const auto clear = with<&metal_surface_properties::transmission>(body, float4(body.transmission.rgb, safe_div(body.transmission.a - landed, 1.0F - landed)));
        return held.with<&Surface_state::surface>(clear)
            .replaced(immersed(body, float3(color), Clear_matter::of(body), body.thickness), landed, held.constituent)
            .with<&Surface_state::height>(select(held.height, held.coat - body.thickness, landed > 0.5F));
    };
    return share * held.surface.transmission.a * held.surface.thickness > 0.0F ? laid() : held;
}

#endif
