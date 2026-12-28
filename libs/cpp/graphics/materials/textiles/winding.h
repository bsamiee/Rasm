#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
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
    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float2 local = point * turn;
        const auto wound = [&](const uint index) {
            const bool under = index > 1U;
            const float phase = 0.5F * float(under);
            const float first = metal::floor(local.y / pitch - 0.5F - phase);
            const float number = first + float(index % 2U) + phase;
            const uint key = pcg(uint4(as_type<uint>(int(metal::floor(number))), seed, uint(under), 0U)).x;
            return under && layers <= 0.0F ? Yarn_section{}
                                           : yarn_section(yarn,
                                                 {.along = {local.x, turn[0]},
                                                     .across = {local.y - (number + 0.5F) * pitch, turn[1]},
                                                     .heading = turn[0],
                                                     .lift = float(under) * (layers - 1.0F) * flatness * yarn.diameter,
                                                     .flatness = flatness,
                                                     .radius = 0.5F * yarn.diameter,
                                                     .crest = 1.0F - float(under),
                                                     .key = key},
                                                 footprint);
        };
        const metal::array<Yarn_section, 4> sections{{wound(0U), wound(1U), wound(2U), wound(3U)}};
        return composite_yarn_sections(
            sections,
            [&](const uint index) {
                const float gap = -sections[index].lift;
                return with<&Cloth_sample::open>(shade_yarn_section(yarn, sections[index], float3(yarn.color), footprint), 1.0F - fiber_horizon(gap, pitch));
            },
            footprint);
    };
    const auto far = [&](const float) {
        const float width = average_yarn_width(yarn) * metal::rsqrt(flatness) / pitch;
        const float top = metal::saturate(width);
        const float under = layers > 0.0F ? metal::min(top, 1.0F - top) : 0.0F;
        const float gap = (1.0F - layers) * flatness * yarn.diameter;
        const Cloth_sample mean = average_yarn_appearance(yarn, float3(yarn.color), turn[0], 0.0F, compression);
        const float crown = (M_PI_F / 8.0F) * average_yarn_width(yarn) * metal::sqrt(flatness);
        const float worn = metal::min((2.0F / 3.0F) * yarn.abrasion, 0.25F * yarn.diameter);
        const auto face = with<&Cloth_sample::height>(mean, crown - worn) * top;
        const auto bottom = [&] {
            return with<&Cloth_sample::color, &Cloth_sample::height, &Cloth_sample::open>(mean, average_yarn_color(yarn, float3(yarn.color), 0.0F), crown - gap, 1.0F - fiber_horizon(gap, pitch));
        };
        return under > 0.0F ? face + bottom() * under : face;
    };
    const Cloth_sample laid = sample_filtered_cloth<3U>(held.stock, metal::min(pitch, yarn.diameter), near, far);
    return hairs(laid.bedded(held));
}

#endif
