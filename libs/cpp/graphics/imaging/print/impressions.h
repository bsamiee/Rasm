#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "inks.h"
#include "paper.h"
#include "plates.h"
#include "press.h"
#include "processes.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Plate_films {
    float4 share;
    float4 film;

    auto operator[](const uint plate) const -> float2 { return float2(share[plate], film[plate]); }

    friend auto operator+(const Plate_films a, const Plate_films b) -> Plate_films { return {a.share + b.share, a.film + b.film}; }

    friend auto operator*(const Plate_films films, const float amount) -> Plate_films { return {films.share * amount, films.film * amount}; }
};

struct Print_place {
    Plate_films near;
    Plate_films wide;
};

struct Print_face {
    Printed_light light;
    float3 facing;
    float3 edge;
    float mirrored;
    float scatter;
    float roughness;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Texture>
static inline auto plate_films(const Texture impressions, const metal::sampler filter, const float2 uv, const uint group, const uint groups) -> Plate_films {
    return {impressions.sample(filter, uv, group), impressions.sample(filter, uv, group + groups)};
}

template <typename Table, typename Look>
static inline auto print_face(const device Print_process& process, const Table inks, const Look look) -> Print_face {
    const device Print_plate* const plates = print_plates(process);
    const float texel = process.texel_size;
    const float scattering = process.stock.scattering;
    const auto inked = [&](const uint index, const Print_place place, const Print_face held) {
        const device Print_plate& plate = plates[index];
        const float2 near = place.near[index % 4U];
        const float2 wide = place.wide[index % 4U];
        const auto covered = [&] {
            const Ink_layer ink = solved_ink(inks, index);
            const float contrast = unresolved_contrast(plate.screen, scattering, texel);
            const float own = near.x * plate.ink.metal.cover;
            const float4 facing = inks.read(uint2(ink_table_facing, index));
            const float4 edge = inks.read(uint2(ink_table_edge, index));
            const Band_spectrum through = filmed(ink, near.x, safe_div(near.y, near.x)).passed;
            const float3 tint = (through * through).color();
            const float beneath = held.mirrored * (1.0F - own);
            return Print_face{
                ink_over(held.light, ink, near, wide, contrast),
                held.facing * tint + facing.rgb * own,
                held.edge * tint + edge.rgb * own,
                beneath + own,
                safe_div(held.scatter * beneath + edge.w * own, beneath + own),
                metal::mix(held.roughness, metal::saturate(plate.press.roughness), near.x)
            };
        };
        return near.x > 0.0F || wide.x > 0.0F ? covered() : held;
    };
    const auto grouped = [&](const uint group, const Print_face held) {
        const Print_place place = look(group);
        return fold(Steps<4U>(metal::subsat(process.count, 4U * group)), held, [&](const uint plate, const Print_face under) { return inked(4U * group + plate, place, under); });
    };
    return fold(Steps<(plate_limit_count + 3U) / 4U>(print_groups(process)), Print_face{{1.0F, 0.0F, 0.0F}, float3(0.0F), float3(0.0F), 0.0F, 0.0F, process.stock.roughness}, grouped);
}

#endif
