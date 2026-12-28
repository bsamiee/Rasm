#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_bar_cords = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) material_netting {
    material_cord cord MEANING("Twine, cord or braid the net is made of");
    material_course_rows knot MEANING("Courses of the cords through a knot, across, down and up in thicknesses of the cord. None where bars are braided into each other");
    material_hairs hairs;
    float bar PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a bar from the middle of one knot to the next") USUAL(0.005F, 0.15F);
    float hanging PARAMETER(parameter_unit_one, 0.05F, 0.99F, "Width of a mesh over its width stretched flat, square at 0.7071") USUAL(0.4F, 0.8F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the meshes. The net hangs a quarter turn from it");
    float slack PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Sag in the middle of a bar over its length") USUAL(0.0F, 0.08F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 0.3F, "Standard deviation of a knot from its place, in bars") USUAL(0.0F, 0.03F);
    simd_float2 exit PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Distance across and down from the middle of a knot at which its cords leave, in thicknesses");
    uint32_t doubled PARAMETER(parameter_unit_one, 0, material_bar_cords, "Cords side by side in a bar, at least 1");
    float parting PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Distance between the cords of a bar, in thicknesses");
    uint32_t seed MEANING("Draw of the knots");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
} material_netting;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_netting::spacings() const -> metal::array<Pattern_steps, 1> {
    const float2 half_mesh = bar * float2(hanging, metal::sqrt(1.0F - hanging * hanging));
    return {{{half_mesh, float2(-half_mesh.x, half_mesh.y), heading}}};
}

inline auto material_netting::operator()(const Surface_state held) const -> Surface_state {
    const Cord_form form = cord.formed();
    const material_yarn tied = cord.whole(form);
    const float thickness = 2.0F * form.rise;
    const auto turn = rotation(heading);
    const Repeating_lattice lattice = repeating(spacings()[0], held.period);
    const metal::float2x2 mesh = lattice.cell;
    const float area = metal::abs(metal::determinant(mesh));
    const uint lanes = metal::clamp(doubled, 1U, uint(material_bar_cords));
    const auto key_of = [&](const int2 site) { return pcg(uint4(as_type<uint2>(lattice.wrapped(site)), seed, 11U)); };
    const auto node = [&](const int2 site) { return mesh * float2(site) + unevenness * bar * normal_quantile(unit_draws(key_of(site)).xy); };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float2 place = lattice.inverse * point;
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const auto stretched = [&](const uint index, const Cloth_sample stack) {
            const int family = int(index & 1U);
            const float lane = float(index / 2U) - 0.5F * float(lanes - 1U);
            const int2 start = int2(family == 0 ? float2(metal::floor(place.x), metal::rint(place.y)) : float2(metal::rint(place.x), metal::floor(place.y)));
            const float2 from = node(start);
            const float2 reach = node(start + int2(1 - family, family)) - from;
            const float2 left = turn * (exit * thickness * metal::sign(reach * turn));
            const float2 span = reach - 2.0F * left;
            const float length = metal::length(span);
            const auto along_bar = rotation(safe_normalize(span));
            const float2 local = (point - from - left) * along_bar;
            const Dual<2> along(local.x, along_bar[0]);
            const auto drawn = [&] {
                const Dual<2> share = saturate(along / length);
                const Dual<2> sag = (4.0F * slack * length * metal::dot(along_bar[1], turn[1])) * share * (1.0F - share);
                const uint4 key = key_of(start);
                const Cloth_sample seen = cord.sampled(form,
                    {.along = along + unit_draws(key).x * cord.turn, .across = Dual<2>(local.y - lane * parting * thickness, along_bar[1]) - sag, .heading = along_bar[0], .key = branch(key.y, index)},
                    footprint);
                return stacked(stack, seen * smoothstep(-0.5F * pixel, 0.5F * pixel, min(along, length - along)), footprint);
            };
            return length > 0.0F && metal::abs(local.x - 0.5F * length) < 0.5F * length + pixel ? drawn() : stack;
        };
        const Cloth_sample bars = fold(Steps<2U * material_bar_cords>(2U * lanes), Cloth_sample{}, stretched);

        const int2 site = int2(metal::rint(place));
        const float2 from_knot = (point - node(site)) * turn;
        const auto knotted = [&](const uint index, const Cloth_sample stack) {
            const auto followed = [&] {
                const float3 scale(thickness);
                const Cloth_sample seen = knot.first[index].sampled(tied,
                    {.along = {from_knot.x, turn[0]},
                        .across = {from_knot.y, turn[1]},
                        .heading = turn[0],
                        .scale = scale,
                        .stride = knot.first[index].stride(scale),
                        .key = pcg(uint3(key_of(site).x, index, 1U)).x},
                    footprint);
                return stacked(stack, seen, footprint);
            };
            return knot.first[index].points.count > 3U ? followed() : stack;
        };
        return metal::all(metal::abs(from_knot) < (exit + 2.0F) * thickness + pixel) ? fold(Steps<field_rows_limit>(knot.count), bars, knotted) : bars;
    };
    const auto far = [&](const float) {
        const float2 tied_area = knot.count > 0U ? 2.0F * exit * thickness : float2(0.0F);
        const float cover = metal::saturate((4.0F * form.breadth * bar * float(lanes) + 0.75F * tied_area.x * tied_area.y) / area);
        return (cord.averaged(form, metal::normalize(mesh[0])) + cord.averaged(form, metal::normalize(mesh[1]))) * (0.5F * cover);
    };
    return bar > 0.0F ? hairs(sample_filtered_cloth<3U>(held.stock, cord.strand.diameter, near, far).over(held, 0.0F)) : held;
}

#endif
