#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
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

typedef struct ROLE(substance, 0.05F) material_knit {
    material_yarn yarn;
    packed_float3 contrast COLOR("Color of the second yarn, linear Rec.709");
    material_loop loop;
    material_chart chart;
    material_cable cable;
    material_hairs hairs;
    float ribbing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height knitted wales stand over purled ones, in yarn diameters") USUAL(0.0F, 1.5F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Radius of an eyelet, in wales") USUAL(0.3F, 0.7F);
    float easing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance around an eyelet over which its stitches crowd aside, in its radii") USUAL(0.3F, 1.0F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
    uint32_t seed MEANING("Draw of the fabric");
    STAGE
} material_knit;

#ifdef __METAL_VERSION__

struct Knit_place {
    float2 at;
    float lift;
    bool open;
};

struct Knit_fabric {
    material_knit knit;
    Lattice_repeat stitches;
    float2 repeat;

    auto marked(const uint word, const float wale) const -> bool { return metal::extract_bits(word, uint(wale - repeat.x * metal::floor(wale / repeat.x)) % uint(material_chart_side), 1U) != 0U; }

    auto row(const float course) const -> uint { return uint(course - repeat.y * metal::floor(course / repeat.y)) % uint(material_chart_side); }

    auto face(const uint purls, const float wale) const -> float { return marked(purls, wale) != (knit.reverse != 0U) ? -1.0F : 1.0F; }

    template <typename Rows>
    auto share(const Rows rows, const float2 at, const float width) const -> float {
        const float2 cell = metal::floor(at - 0.5F);
        const float reach = 0.5F * metal::min(width, 1.0F);
        const float2 part = metal::smoothstep(0.5F - reach, 0.5F + reach, at - 0.5F - cell);
        const float2 weights[2] = {1.0F - part, part};
        const float here = fold(Steps<4U>(), 0.0F, [&](const uint index, const float sum) {
            const uint2 corner(index & 1U, index >> 1U);
            return sum + weights[corner.x].x * weights[corner.y].y * float(marked(rows[row(cell.y + float(corner.y))], cell.x + float(corner.x)));
        });
        const uint count =
            fold(Steps<material_chart_side>(repeat.y), 0U, [&](const uint index, const uint sum) { return sum + metal::popcount(metal::extract_bits(rows[index], 0U, uint(repeat.x))); });
        const float2 lost = metal::smoothstep(0.25F * repeat, repeat, float2(width));
        return metal::mix(here, float(count) / (repeat.x * repeat.y), metal::max(lost.x, lost.y));
    }

    auto loop(const float at, const uint purls, const float course) const -> float4 {
        constexpr float deviation = 3.4641F;
        const float whole = metal::floor(at);
        const float turn = at - whole - 0.5F;
        const float2 swing = bearing(math_tau * turn);
        const float side = metal::mix(face(purls, whole), face(purls, whole + (turn < 0.0F ? -1.0F : 1.0F)), 0.5F * metal::smoothstep(0.32F, 0.5F, metal::abs(turn)));
        const float3 stray = deviation * knit.loop.unevenness * (0.5F + 0.5F * swing.x) * (unit_draws(stitches.key(float2(whole, course), knit.seed, 3U)).xyz - 0.5F);
        const float2 place(at + 2.0F * knit.loop.bulge * swing.x * swing.y + stray.x, course + 0.5F + knit.loop.height * (swing.x + stray.z) + stray.y);
        return float4(place * stitches.pitch, knit.yarn.diameter * side * (knit.loop.depth * (1.0F - 2.0F * swing.x * swing.x) + 0.5F * knit.ribbing), 0.5F * knit.yarn.diameter);
    }

    auto opened(const float2 at) const -> Knit_place {
        const float2 first = metal::floor(at - 0.5F);
        const float3 hole = fold(Steps<4U>(), float3(0.0F, 0.0F, INFINITY), [&](const uint index, const float3 held) {
            const float2 cell = first + float2(float(index & 1U), float(index >> 1U));
            const float2 offset = at - cell - 0.5F;
            const float reach = metal::length(offset);
            return marked(knit.chart.eyelets[row(cell.y)], cell.x) && reach < held.z ? float3(offset, reach) : held;
        });
        const float past = (1.0F + knit.easing) * safe_div(metal::max(hole.z - knit.opening, 0.0F), knit.easing);
        return {hole.z < (1.0F + knit.easing) * knit.opening ? at + hole.xy * (past / metal::max(hole.z, FLT_MIN) - 1.0F) : at, 0.0F, hole.z > knit.opening};
    }

    auto crossed(const float2 at, const float strand) const -> Knit_place {
        const float width = float(knit.cable.wales);
        const float inside = at.x - float(knit.cable.first);
        const float local = inside - repeat.x * metal::floor(inside / repeat.x);
        const float2 phase = bearing(M_PI_F * (at.y / knit.cable.courses + strand));
        const float across = local - width * (1.0F + 0.5F * phase.x);
        const float edge = 2.0F * metal::abs(across) / width;
        return {
            float2(at.x - local + width * (1.5F - strand) + across, at.y), knit.yarn.diameter * (knit.cable.lift * phase.y + 1.0F - edge * edge * edge * edge), local < 2.0F * width && edge < 1.0F
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_knit::operator()(const Surface_state held) const -> Surface_state {
    constexpr float loop_length = 4.0F;
    const float2 repeat = metal::clamp(float2(chart.wales, chart.courses), 1.0F, float(material_chart_side));
    const Knit_fabric fabric{*this, Lattice_repeat::fitted(held.period, loop.gauge, repeat), repeat};
    const float2 gauge = fabric.stitches.pitch;
    const float flatness = 1.0F - loop.compression;
    const auto stitched = [&](const float2 point) { return float2(point.x + loop.skew * point.y, point.y) / gauge; };

    const auto near = [&](const float2 point, const float pixel) {
        const auto looped = [&](const Knit_place place) {
            const auto traced = [&](const float step) {
                const float course = metal::floor(place.at.y) + step;
                const uint purls = chart.purls[fabric.row(course)];
                Yarn_section section = yarn_section(yarn,
                    yarn_highest<12U>([&](const float t) { return fabric.loop(t, purls, course); },
                        place.at * gauge,
                        place.at.x + float2(-0.72F, 0.72F),
                        loop_length * gauge.x,
                        flatness,
                        fabric.stitches.key(float2(0.0F, course), seed, 0U).x),
                    pixel);
                section.height += place.lift;
                return section;
            };
            const metal::array<Yarn_section, 3> sections{{traced(-1.0F), traced(0.0F), traced(1.0F)}};
            return yarn_layered(sections, [&](const uint index) {
                const float course = metal::floor(place.at.y) + float(index) - 1.0F;
                const bool second = fabric.marked(chart.motif[fabric.row(course)], metal::floor(sections[index].path.along / (loop_length * gauge.x)));
                return yarn_shaded(yarn, sections[index], second ? float3(contrast) : float3(yarn.color), pixel);
            });
        };
        const float2 at = stitched(point);
        const metal::array<Knit_place, 2> strands{{fabric.crossed(at, 0.0F), fabric.crossed(at, 1.0F)}};
        const auto plain = [&] {
            const Knit_place place = fabric.opened(at);
            return place.open ? looped(place) : Cloth_sample{};
        };
        const auto cabled = [&] {
            return fold(Steps<2U>(), Cloth_sample{}, [&](const uint index, const Cloth_sample below) {
                const Cloth_sample next = strands[index].open ? looped(strands[index]) : Cloth_sample{};
                return next.height * below.cover > below.height * next.cover || below.cover <= 0.0F ? next + below * (1.0F - next.cover) : below + next * (1.0F - below.cover);
            });
        };
        return cable.wales > 0U && (strands[0].open || strands[1].open) ? cabled() : plain();
    };
    const auto far = [&](const float width) {
        const float2 at = stitched(held.stock.point.xy);
        const float reach = width / metal::min(gauge.x, gauge.y);
        const float3 dyed = metal::mix(float3(yarn.color), float3(contrast), fabric.share(chart.motif, at, reach));
        const float hole = metal::min(M_PI_F * opening * opening, 1.0F) * fabric.share(chart.eyelets, at, reach);
        const Cloth_sample mean = fold(Steps<8U>(), Cloth_sample{}, [&](const uint index, const Cloth_sample sum) {
            const auto curve = [&](const float t) { return fabric.loop(t, chart.purls[0], 0.0F).xyz; };
            const float t = (float(index) + 0.5F) / 8.0F;
            const float3 way = (curve(t + 0.0625F) - curve(t - 0.0625F)) * 8.0F;
            const float run = metal::max(metal::length(way.xy), FLT_MIN);
            const float covered = metal::min(run * yarn.diameter * metal::rsqrt(flatness) / (gauge.x * gauge.y), 1.0F);
            return sum + yarn_averaged(yarn, dyed, way.xy / run, way.z / run, loop.compression) * (0.125F * covered);
        });
        return mean * (1.0F - hole);
    };
    return hairs(cloth_sampled<3U>(held.stock, metal::min(metal::min(gauge.x, gauge.y), yarn.diameter), near, far).over(held, yarn.diameter * (loop.depth + 0.5F * ribbing + 0.5F)));
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_knit material_knit_jersey = {
    .yarn = {.color = {0.36F, 0.37F, 0.38F}, .blend = {0.11F, 0.115F, 0.12F}, .blend_share = 0.35F, .fiber = material_fiber_cotton, .diameter = 0.00021F, .reach = 0.012F, .drift = 5.3F, .shade = 0.04F, .wander = 0.06F, .twist = 800.0F, .unevenness = 0.065F, .looseness = 0.2F},
    .loop = {.gauge = {0.000714F, 0.000476F}, .bulge = 0.21F, .height = 0.94F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.03F, .skew = 0.03F},
    .chart = {.wales = 1U, .courses = 1U},
    .hairs = material_hairs_cotton,
    .seed = 3U
};

PRESET material_knit material_knit_jersey_back = {
    .yarn = {.color = {0.36F, 0.37F, 0.38F}, .blend = {0.11F, 0.115F, 0.12F}, .blend_share = 0.35F, .fiber = material_fiber_cotton, .diameter = 0.00021F, .reach = 0.012F, .drift = 5.3F, .shade = 0.04F, .wander = 0.06F, .twist = 800.0F, .unevenness = 0.065F, .looseness = 0.2F},
    .loop = {.gauge = {0.000714F, 0.000476F}, .bulge = 0.21F, .height = 0.94F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.03F},
    .chart = {.wales = 1U, .courses = 1U},
    .hairs = material_hairs_cotton,
    .reverse = 1U,
    .seed = 3U
};

PRESET material_knit material_knit_rib = {
    .yarn = {.color = {0.3F, 0.05F, 0.035F}, .fiber = material_fiber_wool, .diameter = 0.0021F, .plies = 4U, .ply_press = 0.35F, .ply_twist = -90.0F, .reach = 0.03F, .drift = 5.3F, .shade = 0.05F, .wander = 0.06F, .twist = 135.0F, .unevenness = 0.07F, .looseness = 0.3F},
    .loop = {.gauge = {0.0056F, 0.0043F}, .bulge = 0.21F, .height = 0.94F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.03F},
    .chart = {.purls = {0xCU}, .wales = 4U, .courses = 1U},
    .hairs = material_hairs_wool,
    .ribbing = 1.1F,
    .seed = 3U
};

PRESET material_knit material_knit_purl = {
    .yarn = material_yarn_aran,
    .loop = {.gauge = {0.0056F, 0.0043F}, .bulge = 0.21F, .height = 0.94F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.03F},
    .chart = {.purls = {0x1U}, .wales = 1U, .courses = 1U},
    .hairs = material_hairs_wool,
    .seed = 3U
};

PRESET material_knit material_knit_cable = {
    .yarn = material_yarn_aran,
    .loop = {.gauge = {0.0056F, 0.0043F}, .bulge = 0.21F, .height = 0.94F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.03F},
    .chart = {.purls = {0xE07U}, .wales = 12U, .courses = 1U},
    .cable = {.wales = 3U, .first = 3U, .courses = 14.0F, .lift = 1.1F},
    .hairs = material_hairs_wool,
    .ribbing = 0.7F,
    .seed = 3U
};

PRESET material_knit material_knit_fair_isle = {
    .yarn = {.color = {0.035F, 0.055F, 0.1F}, .fiber = material_fiber_wool, .diameter = 0.0021F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -90.0F, .reach = 0.03F, .drift = 5.3F, .shade = 0.05F, .wander = 0.06F, .twist = 135.0F, .unevenness = 0.07F, .looseness = 0.4F},
    .contrast = {0.62F, 0.58F, 0.48F},
    .loop = {.gauge = {0.0056F, 0.005F}, .bulge = 0.21F, .height = 0.94F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.03F},
    .chart = {.motif = {0x0U, 0xAAAU, 0x0U, 0x444U, 0x248U, 0x150U, 0xE0U, 0x249U, 0xE0U, 0x150U, 0x248U, 0x444U, 0x0U, 0x0U, 0xAAAU, 0x0U}, .wales = 12U, .courses = 16U},
    .hairs = material_hairs_wool,
    .seed = 3U
};

PRESET material_knit material_knit_lace = {
    .yarn = {.color = {0.76F, 0.73F, 0.66F}, .fiber = material_fiber_cotton, .diameter = 0.0007F, .plies = 2U, .ply_press = 0.35F, .ply_twist = -300.0F, .reach = 0.012F, .drift = 5.3F, .shade = 0.03F, .wander = 0.06F, .twist = 450.0F, .unevenness = 0.05F, .looseness = 0.12F},
    .loop = {.gauge = {0.0028F, 0.0021F}, .bulge = 0.21F, .height = 0.94F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.03F},
    .chart = {.eyelets = {0x1U, 0x2U, 0x44U, 0x28U, 0x10U, 0x28U, 0x44U, 0x82U}, .wales = 8U, .courses = 8U},
    .opening = 0.55F, .easing = 0.6F,
    .seed = 3U
};

PRESET material_knit material_knit_net = {
    .yarn = {.color = {0.04F, 0.04F, 0.042F}, .fiber = material_fiber_polyester, .diameter = 0.00012F, .reach = 0.012F, .drift = 5.3F, .shade = 0.02F, .wander = 0.06F, .twist = 100.0F},
    .loop = {.gauge = {0.0011F, 0.0011F}, .bulge = 0.05F, .height = 0.75F, .depth = 0.58F, .compression = 0.25F, .unevenness = 0.01F},
    .chart = {.eyelets = {0x1U, 0x2U}, .wales = 2U, .courses = 2U},
    .opening = 0.44F, .easing = 0.6F,
    .seed = 3U
};
