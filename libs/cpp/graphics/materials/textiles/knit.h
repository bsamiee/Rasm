#pragma once

#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_chart_side = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_chart {
    uint32_t purls MEANING("Stitches drawn to the back, one bit per wale in one word per course")[material_chart_side];
    uint32_t motif MEANING("Stitches knitted with the second yarn color")[material_chart_side];
    uint32_t eyelets MEANING("Stitches opened into a hole by a yarn over")[material_chart_side];
    uint32_t wales PARAMETER(parameter_unit_one, 1, 32, "Stitches across the repeat");
    uint32_t courses PARAMETER(parameter_unit_one, 1, 32, "Stitches up the repeat");
} material_chart;

typedef struct material_loop {
    simd_float2 gauge PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Distance between wales and between courses") USUAL(0.0005F, 0.01F);
    float bulge PARAMETER(parameter_unit_one, 0.0F, 0.3F, "How far a loop widens over its foot, in wales") USUAL(0.06F, 0.24F);
    float height PARAMETER(parameter_unit_one, 0.5F, 1.4F, "Half the height of a loop, in courses") USUAL(0.8F, 1.0F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Half the thickness of the fabric, in yarn diameters") USUAL(0.3F, 0.6F);
    float compression PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Thickness the yarn loses in the fabric") USUAL(0.1F, 0.4F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of a stitch's place and size, in stitches") USUAL(0.01F, 0.08F);
    float skew PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Lean of the wales from yarn that wants to untwist") USUAL(-0.1F, 0.1F);
} material_loop;

typedef struct material_cable {
    uint32_t wales PARAMETER(parameter_unit_one, 0, 16, "Stitches in each of the 2 strands, 0 for none");
    uint32_t first PARAMETER(parameter_unit_one, 0, 31, "Wale the cable starts at in the chart");
    float courses PARAMETER(parameter_unit_one, 2.0F, 200.0F, "Courses from one crossing to the next of the same strand") USUAL(8.0F, 32.0F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Height the upper strand rises, in yarn diameters") USUAL(0.8F, 2.0F);
} material_cable;

typedef struct material_knit {
    material_yarn yarn;
    simd_float4 contrast MEANING("Color of the second yarn, linear Rec.709");
    material_loop loop;
    material_chart chart;
    material_cable cable;
    material_hairs hairs;
    float ribbing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height knitted wales stand over purled ones, in yarn diameters") USUAL(0.0F, 1.5F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Radius of an eyelet, in wales") USUAL(0.3F, 0.7F);
    uint32_t reverse MEANING("1 shows the back");
    uint32_t seed MEANING("Draw of the fabric");
    STAGE
} material_knit;

#ifdef __METAL_VERSION__

struct Knit_place {
    float2 at;
    float lift;
    float open;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

struct Knit_fabric {
    material_knit knit;
    float2 counts;

    auto repeated(const float2 stitch) const -> float2 { return float2(repeated_index(stitch.x, counts.x), repeated_index(stitch.y, counts.y)); }

    auto charted(const uint row, const float wale) const -> bool {
        const float wales = float(knit.chart.wales);
        return metal::extract_bits(row, uint(wale - wales * metal::floor(wale / wales)), 1U) != 0U;
    }

    auto row(const float course) const -> uint {
        const float courses = float(knit.chart.courses);
        return uint(course - courses * metal::floor(course / courses));
    }

    template <typename Rows>
    auto share(const Rows rows, const float2 stitch, const float width) const -> float {
        const float2 repeat(knit.chart.wales, knit.chart.courses);
        const float2 place = stitch - 0.5F;
        const float2 cell = metal::floor(place);
        const float2 part = metal::smoothstep(0.5F - 0.5F * metal::min(width, 1.0F), 0.5F + 0.5F * metal::min(width, 1.0F), place - cell);
        const auto marked = [&](const float2 corner) { return float(charted(rows[row(cell.y + corner.y)], cell.x + corner.x)); };
        const float2 sides = metal::mix(float2(marked(float2(0.0F)), marked(float2(0.0F, 1.0F))), float2(marked(float2(1.0F, 0.0F)), marked(float2(1.0F))), part.x);
        const uint count = fold(0U, knit.chart.courses, 1U, 0U, [&](const uint index, const uint sum) { return sum + metal::popcount(metal::extract_bits(rows[index], 0U, knit.chart.wales)); });
        const float2 lost = metal::smoothstep(0.25F * repeat, repeat, float2(width));
        return metal::mix(metal::mix(sides.x, sides.y, part.y), float(count) / (repeat.x * repeat.y), metal::max(lost.x, lost.y));
    }

    auto face(const uint purls, const float wale) const -> float { return charted(purls, wale) != (knit.reverse != 0U) ? -1.0F : 1.0F; }

    auto loop(const float at, const uint purls, const float course) const -> float4 {
        const float whole = metal::floor(at);
        const float turn = at - whole - 0.5F;
        float cosine;
        const float sine = metal::sincos(math_tau * turn, cosine);
        const float own = face(purls, whole);
        const float beside = face(purls, whole + (turn < 0.0F ? -1.0F : 1.0F));
        const float edge = 0.5F * metal::smoothstep(0.32F, 0.5F, metal::abs(turn));
        const float side = metal::mix(own, beside, edge);
        const float4 draw = unit_draws(pcg(uint4(as_type<uint2>(int2(repeated(float2(whole, course)))), knit.seed, 3U))) - 0.5F;
        const float held = 0.5F + 0.5F * cosine;
        const float2 stray = 3.5F * knit.loop.unevenness * held * draw.xy;
        const float2 place(at + knit.loop.bulge * 2.0F * sine * cosine + stray.x, course + 0.5F + knit.loop.height * (cosine + 2.0F * knit.loop.unevenness * draw.z * held) + stray.y);
        const float thickness = knit.yarn.diameter;
        return float4(place * float2(knit.loop.gauge), thickness * (side * (knit.loop.depth * (1.0F - 2.0F * cosine * cosine) + 0.5F * knit.ribbing)), 0.5F * thickness);
    }

    auto opened(const float2 at) const -> Knit_place {
        const float2 first = metal::floor(at - 0.5F);
        const auto nearest = [&](const uint index, const float4 held) {
            const float2 cell = first + float2(float(index & 1U), float(index >> 1U));
            const float2 offset = at - cell - 0.5F;
            const float reach = metal::length(offset);
            return charted(knit.chart.eyelets[row(cell.y)], cell.x) && reach < held.z ? float4(offset, reach, 1.0F) : held;
        };
        const float4 hole = fold(0U, 4U, 1U, float4(0.0F, 0.0F, INFINITY, 0.0F), nearest);
        const float radius = knit.opening;
        const float bound = 1.6F * radius;
        const float moved = radius < hole.z ? bound * (hole.z - radius) / (bound - radius) : 0.0F;
        const bool pushed = hole.w > 0.0F && hole.z < bound;
        return {pushed ? at + hole.xy * (moved / metal::max(hole.z, FLT_MIN) - 1.0F) : at, 0.0F, pushed && hole.z < radius ? 0.0F : 1.0F};
    }

    auto crossed(const float2 at, const uint strand) const -> Knit_place {
        const float width = float(knit.cable.wales);
        const float wales = float(knit.chart.wales);
        const float inside = at.x - float(knit.cable.first);
        const float local = inside - wales * metal::floor(inside / wales);
        const float phase = math_tau * at.y / (2.0F * knit.cable.courses) + float(strand) * M_PI_F;
        const float center = width + 0.5F * width * metal::cos(phase);
        const float across = local - center;
        const float home = strand == 0U ? 1.5F * width : 0.5F * width;
        const bool taken = metal::abs(across) < 0.5F * width;
        return {float2(at.x - local + home + across, at.y), knit.yarn.diameter * (knit.cable.lift * metal::sin(phase) + 1.0F - metal::powr(2.0F * metal::abs(across) / width, 4.0F)), local < 2.0F * width && taken ? 1.0F : 0.0F};
    }
};

inline auto material_knit::operator()(const Surface_state held) const -> Surface_state {
    constexpr float resolved = 0.4F;
    constexpr uint finest = 3U;
    constexpr uint steps = 12U;
    const Surface_location at = held.stock;
    const float2 counts(repeats_in(held.period.x, loop.gauge.x, float(chart.wales)), repeats_in(held.period.y, loop.gauge.y, float(chart.courses)));
    const float2 gauge(fitted_pitch(held.period.x, loop.gauge.x, counts.x), fitted_pitch(held.period.y, loop.gauge.y, counts.y));
    material_knit fitted = *this;
    fitted.loop.gauge = gauge;
    const Knit_fabric fabric{fitted, counts};
    const float width = at.footprint();
    const float narrow = metal::min(metal::min(gauge.x, gauge.y), yarn.diameter);
    const uint side = uint(metal::clamp(metal::ceil(width / (resolved * narrow)), 1.0F, float(finest)));
    const float pixel = width / float(side);
    const float distance = metal::smoothstep(0.75F, 1.0F, width / (resolved * narrow * float(finest)));
    const float flatness = 1.0F - loop.compression;
    const float depth = yarn.diameter * (loop.depth + 0.5F * ribbing + 0.5F);

    const auto stitched = [&](const Knit_place place, const thread metal::array<Yarn_section, 3>& sections) {
        const auto visible = yarn_visible(sections);
        const auto lit = [&](const uint index, const Cloth_sample sum) {
            const auto colored = [&] {
                const Yarn_section section = sections[index];
                const float course = metal::floor(place.at.y) + float(index) - 1.0F;
                const float wale = metal::floor(section.path.along * 0.25F / gauge.x);
                const bool second = fabric.charted(chart.motif[fabric.row(course)], wale);
                return yarn_shaded(yarn, section, second ? contrast.rgb : yarn.fiber.color.rgb, pixel) * visible[index];
            };
            return visible[index] > 0x1p-9F ? sum + colored() : sum;
        };
        return fold(0U, 3U, 1U, Cloth_sample{}, lit);
    };
    const auto traced = [&](const Knit_place place) {
        const float2 point = place.at * gauge;
        const auto section = [&](const float course) {
            const uint purls = chart.purls[fabric.row(course)];
            const auto curve = [&](const float t) { return fabric.loop(t, purls, course); };
            Yarn_section made = yarn_swept(yarn, curve, point, float2(place.at.x - 0.72F, place.at.x + 0.72F), steps, 4.0F * gauge.x, flatness, pcg(uint3(as_type<uint>(int(repeated_index(course, fabric.counts.y))), 0U, seed)).x, pixel);
            made.height += place.lift;
            made.cover *= place.open;
            return made;
        };
        const float course = metal::floor(place.at.y);
        return metal::array<Yarn_section, 3>{{section(course - 1.0F), section(course), section(course + 1.0F)}};
    };
    const auto near = [&](const uint tap, const Cloth_sample sum) {
        const float2 shift = (float2(float(tap % side), float(tap / side)) + 0.5F) / float(side) - 0.5F;
        const float2 point = at.point.xy + at.dx.xy * shift.x + at.dy.xy * shift.y;
        const float2 stitches = float2(point.x + loop.skew * point.y, point.y) / gauge;
        const auto ground = [&] {
            const Knit_place place = fabric.opened(stitches);
            const auto sections = traced(place);
            return place.open > 0.0F ? stitched(place, sections) : Cloth_sample{};
        };
        const auto strands = [&](const uint index, const Cloth_sample below) {
            const Knit_place place = fabric.crossed(stitches, index);
            const auto over = [&] {
                const auto sections = traced(place);
                const Cloth_sample upper = stitched(place, sections);
                const bool higher = upper.height > below.height * upper.cover || below.cover <= 0.0F;
                return higher ? upper + below * (1.0F - upper.cover) : below + upper * (1.0F - below.cover);
            };
            return place.open > 0.0F ? over() : below;
        };
        const float2 cabled(cable.wales > 0U ? fabric.crossed(stitches, 0U).open : 0.0F, cable.wales > 0U ? fabric.crossed(stitches, 1U).open : 0.0F);
        return sum + (metal::any(cabled > 0.0F) ? fold(0U, 2U, 1U, Cloth_sample{}, strands) : ground());
    };
    const auto far = [&]() -> Cloth_sample {
        const auto stitch = [&](const uint index, const Cloth_sample sum) {
            const float t = (float(index) + 0.5F) / 8.0F;
            const auto curve = [&](const float place) { return fabric.loop(place, chart.purls[0], 0.0F); };
            const float3 way = 50.0F * (curve(t + 0.01F) - curve(t - 0.01F)).xyz;
            const float2 heading = safe_normalize(way.xy);
            const float climb = way.z / metal::max(metal::length(way.xy), FLT_MIN);
            const float covered = 2.0F * metal::length(way.xy) * yarn.diameter * metal::rsqrt(flatness) / (gauge.x * gauge.y);
            return sum + yarn_averaged(yarn, yarn.fiber.color.rgb, heading, climb, loop.compression, 0.125F * metal::min(covered, 1.0F));
        };
        const float2 stitches = float2(at.point.x + loop.skew * at.point.y, at.point.y) / gauge;
        const float stitch_width = width / metal::min(gauge.x, gauge.y);
        const float second = fabric.share(chart.motif, stitches, stitch_width);
        const float back = fabric.share(chart.purls, stitches, stitch_width);
        const float hole = metal::min(M_PI_F * opening * opening, 1.0F) * fabric.share(chart.eyelets, stitches, stitch_width);
        Cloth_sample sample = fold(0U, 8U, 1U, Cloth_sample{}, stitch);
        sample.color += second * sample.cover * (contrast.rgb - yarn.fiber.color.rgb);
        sample.height = sample.cover * ribbing * yarn.diameter * (0.5F - back) * (reverse != 0U ? -1.0F : 1.0F);
        sample = sample * (1.0F - hole);
        return sample;
    };
    const Cloth_sample close = distance < 1.0F ? fold(0U, side * side, 1U, Cloth_sample{}, near) * ((1.0F - distance) / float(side * side)) : Cloth_sample{};
    return hairs(clothed(held, distance > 0.0F ? close + far() * distance : close, depth));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_knit material_knit_jersey = {
    .yarn = {.fiber = {.color = {0.36F, 0.37F, 0.38F, 0.1F}, .blend = {0.11F, 0.115F, 0.12F, 0.35F}, .diameter = 0.000014F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.14F, .mottle = 0.08F, .relief = 0.12F}, .diameter = 0.0003F, .plies = 1U, .ply_twist = 0.0F, .twist = 900.0F, .unevenness = 0.09F, .reach = 0.01F, .shade = 0.04F, .wander = 0.06F},
    .loop = {.gauge = {0.00075F, 0.00056F}, .bulge = 0.19F, .height = 0.92F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.04F, .skew = 0.03F},
    .chart = {.purls = {0x00000000U}, .motif = {0x00000000U}, .eyelets = {0x00000000U}, .wales = 1U, .courses = 1U},
    .hairs = {.strands = {.length = 0.002F, .length_spread = 1.2F, .width = 0.000014F, .width_spread = 0.4F, .depth = 0.000007F, .curvature_spread = 1100.0F, .orientation_spread = 3.1416F, .density = 0.012F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.7F, 0.7F, 0.7F, 0.5F}, .lift = 0.00015F, .fuzz = 0.12F, .lie = 0.5F},
    .ribbing = 0.0F,
    .opening = 0.0F,
    .reverse = 0U,
    .seed = 3U
};

PRESET material_knit material_knit_jersey_back = {
    .yarn = {.fiber = {.color = {0.36F, 0.37F, 0.38F, 0.1F}, .blend = {0.11F, 0.115F, 0.12F, 0.35F}, .diameter = 0.000014F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.14F, .mottle = 0.08F, .relief = 0.12F}, .diameter = 0.0003F, .plies = 1U, .ply_twist = 0.0F, .twist = 900.0F, .unevenness = 0.09F, .reach = 0.01F, .shade = 0.04F, .wander = 0.06F},
    .loop = {.gauge = {0.00075F, 0.00056F}, .bulge = 0.19F, .height = 0.92F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.04F, .skew = 0.0F},
    .chart = {.purls = {0x00000000U}, .motif = {0x00000000U}, .eyelets = {0x00000000U}, .wales = 1U, .courses = 1U},
    .hairs = {.strands = {.length = 0.002F, .length_spread = 1.2F, .width = 0.000014F, .width_spread = 0.4F, .depth = 0.000007F, .curvature_spread = 1100.0F, .orientation_spread = 3.1416F, .density = 0.012F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.7F, 0.7F, 0.7F, 0.5F}, .lift = 0.00015F, .fuzz = 0.12F, .lie = 0.5F},
    .ribbing = 0.0F,
    .opening = 0.0F,
    .reverse = 1U,
    .seed = 3U
};

PRESET material_knit material_knit_rib = {
    .yarn = {.fiber = {.color = {0.3F, 0.05F, 0.035F, 0.1F}, .diameter = 0.000024F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.24F, .mottle = 0.1F, .relief = 0.24F}, .diameter = 0.0025F, .plies = 1U, .ply_twist = 60.0F, .twist = 75.0F, .unevenness = 0.09F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F},
    .loop = {.gauge = {0.0045F, 0.0034F}, .bulge = 0.19F, .height = 0.92F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.04F, .skew = 0.0F},
    .chart = {.purls = {0x0000000CU}, .motif = {0x00000000U}, .eyelets = {0x00000000U}, .wales = 4U, .courses = 1U},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.2F, .width = 0.000022F, .width_spread = 0.4F, .depth = 0.000011F, .curvature_spread = 1100.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.75F, 0.72F, 0.65F, 0.35F}, .lift = 0.0005F, .fuzz = 0.3F, .lie = 0.5F},
    .ribbing = 1.1F,
    .opening = 0.0F,
    .reverse = 0U,
    .seed = 3U
};

PRESET material_knit material_knit_purl = {
    .yarn = {.fiber = {.color = {0.42F, 0.4F, 0.35F, 0.1F}, .diameter = 0.000024F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.24F, .mottle = 0.1F, .relief = 0.24F}, .diameter = 0.0025F, .plies = 2U, .ply_twist = 60.0F, .twist = -130.0F, .unevenness = 0.09F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F},
    .loop = {.gauge = {0.0045F, 0.0034F}, .bulge = 0.19F, .height = 0.92F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.04F, .skew = 0.0F},
    .chart = {.purls = {0x00000001U}, .motif = {0x00000000U}, .eyelets = {0x00000000U}, .wales = 1U, .courses = 1U},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.2F, .width = 0.000022F, .width_spread = 0.4F, .depth = 0.000011F, .curvature_spread = 1100.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.75F, 0.72F, 0.65F, 0.35F}, .lift = 0.0005F, .fuzz = 0.3F, .lie = 0.5F},
    .ribbing = 0.0F,
    .opening = 0.0F,
    .reverse = 0U,
    .seed = 3U
};

PRESET material_knit material_knit_cable = {
    .yarn = {.fiber = {.color = {0.62F, 0.57F, 0.47F, 0.1F}, .diameter = 0.000024F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.24F, .mottle = 0.1F, .relief = 0.24F}, .diameter = 0.0025F, .plies = 1U, .ply_twist = 60.0F, .twist = 75.0F, .unevenness = 0.09F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F},
    .loop = {.gauge = {0.0045F, 0.0034F}, .bulge = 0.19F, .height = 0.92F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.04F, .skew = 0.0F},
    .chart = {.purls = {0x00000E07U}, .motif = {0x00000000U}, .eyelets = {0x00000000U}, .wales = 12U, .courses = 1U},
    .cable = {.wales = 3U, .first = 3U, .courses = 14.0F, .lift = 1.1F},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.2F, .width = 0.000022F, .width_spread = 0.4F, .depth = 0.000011F, .curvature_spread = 1100.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.75F, 0.72F, 0.65F, 0.35F}, .lift = 0.0005F, .fuzz = 0.3F, .lie = 0.5F},
    .ribbing = 0.7F,
    .opening = 0.0F,
    .reverse = 0U,
    .seed = 3U
};

PRESET material_knit material_knit_fair_isle = {
    .yarn = {.fiber = {.color = {0.035F, 0.055F, 0.1F, 0.1F}, .diameter = 0.000024F, .roughness = 0.45F, .ior = 1.55F, .disorder = 0.24F, .mottle = 0.1F, .relief = 0.24F}, .diameter = 0.0025F, .plies = 1U, .ply_twist = 60.0F, .twist = 75.0F, .unevenness = 0.09F, .reach = 0.02F, .shade = 0.05F, .wander = 0.06F},
    .contrast = {0.62F, 0.58F, 0.48F, 1.0F},
    .loop = {.gauge = {0.0045F, 0.004F}, .bulge = 0.19F, .height = 0.92F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.04F, .skew = 0.0F},
    .chart = {.purls = {0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U}, .motif = {0x00000000U, 0x00000AAAU, 0x00000000U, 0x00000444U, 0x00000248U, 0x00000150U, 0x000000E0U, 0x00000249U, 0x000000E0U, 0x00000150U, 0x00000248U, 0x00000444U, 0x00000000U, 0x00000000U, 0x00000AAAU, 0x00000000U}, .eyelets = {0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U}, .wales = 12U, .courses = 16U},
    .hairs = {.strands = {.length = 0.004F, .length_spread = 1.2F, .width = 0.000022F, .width_spread = 0.4F, .depth = 0.000011F, .curvature_spread = 1100.0F, .orientation_spread = 3.1416F, .density = 0.03F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.75F, 0.72F, 0.65F, 0.35F}, .lift = 0.0005F, .fuzz = 0.3F, .lie = 0.5F},
    .ribbing = 0.0F,
    .opening = 0.0F,
    .reverse = 0U,
    .seed = 3U
};

PRESET material_knit material_knit_lace = {
    .yarn = {.fiber = {.color = {0.76F, 0.73F, 0.66F, 0.1F}, .diameter = 0.000015F, .roughness = 0.35F, .ior = 1.55F, .disorder = 0.06F, .mottle = 0.04F, .relief = 0.1F}, .diameter = 0.00042F, .plies = 2U, .ply_twist = 500.0F, .twist = -700.0F, .unevenness = 0.06F, .reach = 0.01F, .shade = 0.03F, .wander = 0.06F},
    .loop = {.gauge = {0.0019F, 0.0014F}, .bulge = 0.15F, .height = 0.92F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.04F, .skew = 0.0F},
    .chart = {.purls = {0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U}, .motif = {0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U, 0x00000000U}, .eyelets = {0x00000001U, 0x00000002U, 0x00000044U, 0x00000028U, 0x00000010U, 0x00000028U, 0x00000044U, 0x00000082U}, .wales = 8U, .courses = 8U},
    .hairs = {.strands = {.length = 0.002F, .length_spread = 1.2F, .width = 0.000015F, .width_spread = 0.4F, .depth = 0.0000075F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.004F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.9F, 0.9F, 0.85F, 0.6F}, .lift = 0.0002F, .fuzz = 0.08F, .lie = 0.5F},
    .ribbing = 0.0F,
    .opening = 0.62F,
    .reverse = 0U,
    .seed = 3U
};

PRESET material_knit material_knit_net = {
    .yarn = {.fiber = {.color = {0.04F, 0.04F, 0.042F, 0.1F}, .diameter = 0.00002F, .roughness = 0.25F, .ior = 1.58F, .disorder = 0.01F, .mottle = 0.02F, .relief = 0.06F}, .diameter = 0.00012F, .plies = 1U, .ply_twist = 0.0F, .twist = 100.0F, .unevenness = 0.02F, .reach = 0.01F, .shade = 0.02F, .wander = 0.0F},
    .loop = {.gauge = {0.0011F, 0.0011F}, .bulge = 0.05F, .height = 0.75F, .depth = 0.45F, .compression = 0.2F, .unevenness = 0.015F, .skew = 0.0F},
    .chart = {.purls = {0x00000000U, 0x00000000U}, .motif = {0x00000000U, 0x00000000U}, .eyelets = {0x00000001U, 0x00000002U}, .wales = 2U, .courses = 2U},
    .hairs = {.strands = {.length = 0.003F, .length_spread = 1.2F, .width = 0.000018F, .width_spread = 0.4F, .depth = 0.000009F, .curvature_spread = 900.0F, .orientation_spread = 3.1416F, .density = 0.0F, .density_spread = 1.0F, .taper = 0.1F, .seed = 9U}, .color = {0.1F, 0.1F, 0.1F, 1.0F}, .lift = 0.0002F, .fuzz = 0.0F, .lie = 0.5F},
    .ribbing = 0.0F,
    .opening = 0.44F,
    .reverse = 0U,
    .seed = 3U
};
