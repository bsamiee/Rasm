#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "yarn.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.05F) material_winding {
    material_yarn yarn MEANING("Yarn, cord or rope laid turn beside turn");
    material_hairs hairs;
    float pitch PARAMETER(parameter_unit_meter, 0.00005F, 0.2F, "Distance from one turn to the next") USUAL(0.0003F, 0.03F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the turns run in");
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Thickness a turn loses to its width") USUAL(0.0F, 0.4F);
    float layers PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Height of the turns below over a diameter, seen between those on top, 0 for one layer on bare ground");
    uint32_t seed MEANING("Draw of the turns");
    STAGE
} material_winding;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_winding::operator()(const Surface_state held) const -> Surface_state {
    const auto turn = rotation(heading);
    const float flatness = 1.0F - compression;
    const auto near = [&](const float2 point, const float pixel) {
        const float2 local = point * turn;
        const float first = metal::floor(local.y / pitch - 0.5F);
        const auto wound = [&](const uint index) {
            const bool under = index > 1U;
            const float number = first + float(index % 2U) + 0.5F * float(under);
            const uint key = pcg(uint4(as_type<uint>(int(metal::floor(number))), seed, uint(under), 0U)).x;
            return under && layers <= 0.0F ? Yarn_section{}
                                           : yarn_section(yarn,
                                                 {.along = local.x,
                                                     .offset = float2(0.0F, local.y - (number + 0.5F) * pitch),
                                                     .heading = turn[0],
                                                     .lift = float(under) * (layers - 1.0F) * flatness * yarn.diameter,
                                                     .flatness = flatness,
                                                     .radius = 0.5F * yarn.diameter,
                                                     .crest = 1.0F - float(under),
                                                     .key = key},
                                                 pixel);
        };
        const metal::array<Yarn_section, 4> sections{{wound(0U), wound(1U), wound(2U), wound(3U)}};
        return yarn_layered(sections, [&](const uint index) { return yarn_shaded(yarn, sections[index], float3(yarn.color), pixel); });
    };
    const auto far = [&](const float) {
        const float width = yarn.diameter * metal::rsqrt(flatness) / pitch;
        return yarn_averaged(yarn, float3(yarn.color), turn[0], 0.0F, compression) * (layers > 0.0F ? 1.0F : metal::min(width, 1.0F));
    };
    const Cloth_sample laid = cloth_sampled<3U>(held.stock, metal::min(pitch, yarn.diameter), near, far);
    return hairs(laid.bedded(held));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_winding material_winding_manila_rope = {
    .yarn = {.color = {0.5F, 0.35F, 0.18F}, .blend = {0.62F, 0.47F, 0.28F}, .blend_share = 0.3F, .fiber = {.diameter = 0.00018F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.14F, .mottle = 0.14F, .relief = 0.25F, .clumping = 0.85F, .tuft = 3.0F, .run = 150.0F, .roundness = 0.7F}, .diameter = 0.018F, .plies = 3U, .ply_press = 0.3F, .ply_twist = 18.0F, .twist = -30.0F, .unevenness = 0.03F, .reach = 0.05F, .drift = 5.3F, .looseness = 0.1F, .shade = 0.05F, .wander = 0.02F},
    .hairs = {.strands = {.length = 0.012F, .length_spread = 1.0F, .width = 0.00015F, .width_spread = 0.6F, .depth = 0.0001F, .curvature_spread = 120.0F, .orientation_spread = 3.1416F, .density = 0.05F, .density_spread = 2.0F, .taper = 0.4F, .seed = 9U}, .fiber = material_fiber_jute, .color = {0.62F, 0.47F, 0.28F}, .paling = 0.5F, .lift = 0.002F, .curl = 80.0F, .fuzz = 0.08F, .lie = 0.6F},
    .pitch = 0.0175F,
    .layers = 0.5F,
    .seed = 1U
};
PRESET material_winding material_winding_danish_cord = {
    .yarn = {.color = {0.55F, 0.40F, 0.23F}, .fiber = {.diameter = 0.0003F, .roughness = 0.5F, .ior = 1.53F, .disorder = 0.05F, .mottle = 0.05F, .relief = 0.12F, .clumping = 0.5F, .tuft = 2.0F, .run = 200.0F, .roundness = 0.4F}, .diameter = 0.0032F, .plies = 3U, .ply_press = 0.4F, .ply_twist = 110.0F, .twist = -150.0F, .unevenness = 0.015F, .reach = 0.03F, .drift = 5.3F, .looseness = 0.02F, .shade = 0.03F, .wander = 0.02F},
    .pitch = 0.0032F,
    .compression = 0.08F,
    .layers = 0.4F,
    .seed = 2U
};
PRESET material_winding material_winding_thread = {
    .yarn = {.color = {0.62F, 0.05F, 0.04F}, .fiber = material_fiber_polyester, .diameter = 0.00023F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -300.0F, .twist = 450.0F, .unevenness = 0.02F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .wander = 0.05F},
    .pitch = 0.00023F,
    .compression = 0.1F,
    .layers = 0.5F,
    .seed = 3U
};
