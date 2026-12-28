#pragma once

#include "cordage.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_bar_cords = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(substance, 0.3F) SUBJECT(pattern) material_netting {
    material_cord_rows cords MEANING("Twine, cord or braid the net is made of, and those that mend it. The first is the one it is tied from");
    material_course_rows knot MEANING("Courses of the cords through a knot, across, down and up in thicknesses of the cord. None where bars are braided or twisted into each other");
    material_strand_stretch_rows stretches MEANING("Stretches of single bars cut out, or mended with another cord");
    material_strand_wear wear;
    material_guide tears PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a tear, below 0 inside. Bars cut there hang from the knot they keep. None where it follows no field");
    float bar PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a bar from the middle of one knot to the next") USUAL(0.005F, 0.15F);
    float hanging PARAMETER(parameter_unit_one, 0.05F, 0.99F, "Width of a mesh over its width stretched flat, square at 0.7071") USUAL(0.4F, 0.8F);
    float upright PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Length of an upright bar over that of a slanting one, 0 for meshes of four sides and above it for six") USUAL(0.0F, 1.0F);
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the meshes. The net hangs a quarter turn from it");
    float slack PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Sag in the middle of a bar over its length") USUAL(0.0F, 0.08F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 0.3F, "Standard deviation of a knot from its place, in bars") USUAL(0.0F, 0.03F);
    simd_float2 exit PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Distance across and down from the middle of a knot at which its cords leave, in thicknesses");
    uint32_t doubled PARAMETER(parameter_unit_one, 0, material_bar_cords, "Cords side by side in a bar, at least 1");
    float parting PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Distance between the cords of a bar, in thicknesses");
    uint32_t seed SEED("Draw of the knots");
    STAGE
#ifdef __METAL_VERSION__
    auto half_mesh() const -> float3 { return bar * float3(hanging, metal::sqrt(1.0F - hanging * hanging), upright); }

    auto spacings() const -> metal::array<Pattern_steps, 1> {
        const float3 half_way = half_mesh();
        return {{{float2(half_way.x, half_way.y + half_way.z), float2(-half_way.x, half_way.y + half_way.z), heading}}};
    }
#endif
} material_netting;

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

struct Net_knot {
    float2 place;
    uint4 key;
    float clear MEANING("Meters to the nearest tear, below 0 inside it");
};

struct Net_bar {
    Net_knot from;
    float2 way;
    uint kind;
    float cut MEANING("Meters from that knot to the end it was cut at");
    bool shown;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_netting::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint kinds = 3U;
    constexpr uint falls = 3U;
    constexpr float swing = 0.35F;
    constexpr float uncut = 0x1p20F;
    const auto tied = [&] {
        const Cord_form form = cords.first[0].formed();
        const material_yarn whole = cords.first[0].whole(form);
        const float thickness = 2.0F * form.rise;
        const auto turn = rotation(heading);
        const float3 half_way = half_mesh();
        const Repeating_lattice lattice = repeating(spacings()[0], held.period);
        const metal::float2x2 mesh = lattice.cell;
        const float middle = 0.5F * half_way.z / (half_way.y + half_way.z);
        const uint lanes = metal::clamp(doubled, 1U, uint(material_bar_cords));
        const bool torn = tears.field != 0U;
        const Rubbed_crowns rubbed = wear.rubbed(held, float2(form.rise, 1.5F * cords.first[0].strand.unevenness * thickness));

        const auto torn_at = [&](const float2 place) { return torn ? tears.mean(place, metal::float2x2(thickness)) : uncut; };
        const auto knotted = [&](const int2 site, const bool upper) -> Net_knot {
            const bool apart = upper && upright > 0.0F;
            const uint4 key = pcg(uint4(as_type<uint2>(lattice.wrapped(site)), seed, 11U + uint(apart)));
            const float2 place = mesh * (float2(site) + (apart ? middle : 0.0F)) + unevenness * bar * normal_quantile(unit_draws(key).xy);
            return {place, key, torn_at(place)};
        };
        const auto stepped = [](const uint kind, const bool end) { return end ? int2(kind == 0U, kind == 1U) : int2(0); };
        const auto ending = [&](const uint kind, const bool end) { return float2(stepped(kind, end)) + ((kind < 2U) != end ? middle : 0.0F); };
        const auto knot_at = [&](const uint kind, const bool end, const int2 site) { return knotted(site + stepped(kind, end), (kind < 2U) != end); };

        const auto near = [&](const float2 point, const metal::float2x2 footprint) {
            const float2 place = lattice.inverse * point;
            const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));

            const auto bar_at = [&](const uint index) -> Net_bar {
                const uint kind = index % kinds;
                const uint turned = index / kinds;
                const bool whole_bar = turned == 0U;
                const bool end = !whole_bar && turned % 2U == 0U;
                const float fall = float(metal::subsat(turned, 1U) / 2U);
                const auto above = [&](const float drop) { return int2(metal::rint(place - ending(kind, end) - lattice.inverse * (turn[1] * (0.5F * bar * drop)))); };
                const int2 site = whole_bar ? int2(metal::rint(place - 0.5F * (ending(kind, false) + ending(kind, true)))) : above(fall);
                const Net_knot from = knot_at(kind, end, site);
                const Net_knot to = knot_at(kind, !end, site);
                const float2 way = to.place - from.place;
                const float2 hung = turn * bearing(M_PI_2_F + swing * normal_quantile(unit_draws(to.key).z)) * metal::length(way);
                const bool again = fall > 0.0F && metal::all(above(fall) == above(fall - 1.0F));
                const bool shown = from.clear > 0.0F && (to.clear > 0.0F) == whole_bar && !again && (kind < 2U || upright > 0.0F);
                return {from, whole_bar ? way : hung, kind, whole_bar ? uncut : metal::length(way) * safe_div(from.clear, from.clear - to.clear), shown};
            };
            const auto stretched = [&](const uint index, const Cloth_sample below) {
                const Net_bar own = bar_at(index);
                const bool whole_bar = own.cut == uncut;
                const float2 left = turn * (exit * thickness * metal::sign(own.way * turn));
                const float2 span = own.way - left * (whole_bar ? 2.0F : 1.0F);
                const float length = metal::length(span);
                const auto axes = rotation(safe_normalize(span));
                const float2 local = (point - own.from.place - left) * axes;
                const Dual<2> along(local.x, axes[0]);
                const auto laid = [&](const uint lane, const Cloth_sample stack) {
                    const Dual<2> share = saturate(along / length);
                    const Dual<2> sag = (4.0F * slack * length * metal::dot(axes[1], turn[1])) * share * (1.0F - share);
                    const Dual<2> across = Dual<2>(local.y - (float(lane) - 0.5F * float(lanes - 1U)) * parting * thickness, axes[1]) - sag;
                    const auto placed_at = [&](const float2 at) { return float2(along.value, across.value) + (at - point) * axes; };
                    const Cord_path path{
                        .along = along + unit_draws(own.from.key.y, own.kind).x * cords.first[0].turn,
                        .across = across,
                        .heading = axes[0],
                        .lift = whole_bar ? 0.0F : thickness,
                        .key = branch(own.from.key.z, material_bar_cords * own.kind + lane)
                    };
                    const Cut_stretch cut =
                        whole_bar ? cut_stretch(stretches, point, held.period.length, along, 0.5F * metal::max(parting, 1.0F) * thickness, placed_at) : Cut_stretch{.apart = own.cut - along};
                    const Cloth_sample seen = strung(cords, 1U, cut, wear, rubbed, path, {.point = point, .heading = axes[0], .pixel = pixel}, footprint);
                    return stacked(stack, seen * smoothstep(-0.5F * pixel, 0.5F * pixel, min(along, length - along)), footprint);
                };
                const bool met = own.shown && length > 0.0F && metal::abs(local.x - 0.5F * length) < 0.5F * length + pixel;
                return met ? fold(Steps<material_bar_cords>(lanes), below, laid) : below;
            };
            constexpr uint every = kinds * (1U + 2U * falls);
            const Cloth_sample bars = fold(Steps<every>(torn && torn_at(point) < 2.0F * bar ? every : kinds), Cloth_sample{}, stretched);

            const auto tied_in = [&](const uint half, const Cloth_sample below) {
                const Net_knot own = knotted(int2(metal::rint(place - (half > 0U ? middle : 0.0F))), half > 0U);
                const float2 local = (point - own.place) * turn;
                const auto followed = [&](const uint index, const Cloth_sample stack) {
                    const auto seen = [&] {
                        const float3 scale(thickness);
                        const Course_path path{
                            .along = {local.x, turn[0]},
                            .across = {local.y, turn[1]},
                            .heading = turn[0],
                            .scale = scale,
                            .stride = knot.first[index].stride(scale),
                            .key = pcg(uint3(own.key.x, index, 1U)).x
                        };
                        return stacked(stack, knot.first[index].sampled(whole, path, footprint), footprint);
                    };
                    return knot.first[index].points.count > 3U ? seen() : stack;
                };
                return own.clear > 0.0F && metal::all(metal::abs(local) < (exit + 2.0F) * thickness + pixel) ? fold(Steps<field_rows_limit>(knot.count), below, followed) : below;
            };
            return knot.count > 0U ? fold(Steps<2U>(upright > 0.0F ? 2U : 1U), bars, tied_in) : bars;
        };
        const auto far = [&](const float) {
            const float2 knots = knot.count > 0U ? 2.0F * exit * thickness : float2(0.0F);
            const float area = metal::abs(metal::determinant(mesh));
            const float whole_cover = (2.0F * form.breadth * float(lanes) * (2.0F * bar + half_way.z) + 0.75F * knots.x * knots.y * (upright > 0.0F ? 2.0F : 1.0F)) / area;
            const auto mean = [&](const float2 way, const float share) { return cords.first[0].averaged(form, turn * way, rubbed.depth.value) * (share / (2.0F + upright)); };
            const Cloth_sample whole_net = mean(half_way.xy / bar, 1.0F) + mean(float2(-half_way.x, half_way.y) / bar, 1.0F) + mean(float2(0.0F, 1.0F), upright);
            const Dual<2> left = torn ? plane_field(held.stock, shape_coverage(-tears(held.stock))) : Dual<2>(1.0F);
            return whole_net * (left * (metal::saturate(whole_cover) * (1.0F - wear.missing(rubbed, cords.first[0].breaking, thickness, bar))));
        };
        const Cloth_sample sample = sample_filtered_cloth<3U>(held.stock, cords.first[0].strand.diameter, near, far);
        return rubbed.marked(sample.over(held, 0.0F), sample, 0.1F * thickness);
    };
    return cords.count > 0U && bar > 0.0F ? tied() : held;
}

#endif
