#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "yarn.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_chart_side = 32 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CHART_AND_LOOP]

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
    float tension PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the slack removed where the legs bear on their neighbors") USUAL(0.15F, 0.65F);
} material_loop;

typedef struct material_cable {
    uint32_t wales PARAMETER(parameter_unit_one, 0, 16, "Stitches in each of the 2 strands, 0 for none");
    uint32_t first PARAMETER(parameter_unit_one, 0, 31, "Wale the cable starts at in the chart");
    float courses PARAMETER(parameter_unit_one, 2.0F, 200.0F, "Courses from one crossing to the next of the same strand") USUAL(8.0F, 32.0F);
    float lift PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Height the upper strand rises, in yarn diameters") USUAL(0.8F, 2.0F);
} material_cable;

// --- [KNIT]

typedef struct ROLE(substance, 0.05F) material_knit {
    material_yarn yarn;
    packed_float3 contrast COLOR("Color of the second yarn, linear Rec.709");
    uint32_t seed MEANING("Draw of the fabric");
    material_loop loop;
    material_chart chart;
    material_cable cable;
    material_hairs hairs;
    float ribbing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Height knitted wales stand over purled ones, in yarn diameters") USUAL(0.0F, 1.5F);
    float opening PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Radius of an eyelet, in wales") USUAL(0.3F, 0.7F);
    float easing PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Distance around an eyelet over which its stitches crowd aside, in its radii") USUAL(0.3F, 1.0F);
    uint32_t reverse PARAMETER(parameter_unit_one, 0, 1, "1 shows the back");
    STAGE
} material_knit;

#ifdef __METAL_VERSION__

// --- [STITCH_LATTICE]

struct Knit_coordinates {
    float2 at;
    float lift = 0.0F;
    float cover = 1.0F;
    metal::float2x2 deformation = metal::float2x2(1.0F);
    float2 grade = 0.0F;
};

struct Knit_lattice {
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
        const float contact = knit.loop.tension * metal::saturate(knit.yarn.diameter / stitches.pitch.x) * swing.y * swing.y;
        const float2 place(at + (2.0F - contact) * knit.loop.bulge * swing.x * swing.y + stray.x, course + 0.5F + knit.loop.height * (swing.x + stray.z) + stray.y);
        return float4(place * stitches.pitch,
            knit.yarn.diameter * side * (knit.loop.depth * (1.0F - 2.0F * swing.x * swing.x) + 0.5F * knit.ribbing + 0.25F * contact),
            0.5F * knit.yarn.diameter * (1.0F - 0.25F * contact));
    }

    auto opened(const float2 at, const float pixel) const -> Knit_coordinates {
        const float2 first = metal::floor(at - 0.5F);
        const float3 hole = fold(Steps<4U>(), float3(0.0F, 0.0F, INFINITY), [&](const uint index, const float3 held) {
            const float2 cell = first + float2(float(index & 1U), float(index >> 1U));
            const float2 offset = at - cell - 0.5F;
            const float neck = safe_div(0.25F, knit.opening);
            const float taper = 1.0F + neck * offset.y;
            const float reach = metal::length(float2(offset.x * taper, offset.y));
            return marked(knit.chart.eyelets[row(cell.y)], cell.x) && reach < held.z ? float3(offset, reach) : held;
        });
        const float edge = metal::max(pixel / metal::min(stitches.pitch.x, stitches.pitch.y), 0x1p-12F);
        const float visible = metal::smoothstep(knit.opening - edge, knit.opening + edge, hole.z);
        const auto pulled = [&]() -> Knit_coordinates {
            const float neck = 0.25F / knit.opening;
            const float taper = 1.0F + neck * hole.y;
            const float eased = knit.opening * knit.easing;
            const float travel = metal::max(hole.z, knit.opening);
            const float fall = metal::saturate(1.0F - (travel - knit.opening) / eased);
            const float draw = knit.opening * fall * fall / travel;
            const float2 slope = float2(hole.x * taper * taper, hole.y + neck * taper * hole.x * hole.x) / travel;
            const float2 drawing = knit.opening * fall * (2.0F / eased + fall / travel) * slope / travel;
            const auto deformation = (1.0F - draw) * metal::float2x2(1.0F) + Dual<2>::outer(hole.xy, drawing);
            return {at - draw * hole.xy, 0.0F, visible, deformation};
        };
        return knit.easing > 0.0F && visible > 0.0F && hole.z < (1.0F + knit.easing) * knit.opening ? pulled() : Knit_coordinates{at, 0.0F, visible};
    }

    auto crossed(const float2 at, const float strand, const float pixel) const -> Knit_coordinates {
        const float width = float(knit.cable.wales);
        const float inside = at.x - float(knit.cable.first);
        const float local = inside - repeat.x * metal::floor(inside / repeat.x);
        const float frequency = M_PI_F / knit.cable.courses;
        const float2 phase = bearing(frequency * at.y + M_PI_F * strand);
        const float across = local - width * (1.0F + 0.5F * phase.x);
        const float bank = metal::clamp(2.0F * across / width, -1.0F, 1.0F);
        const float slope = 0.5F * width * frequency * phase.y;
        const float2 cross(1.0F, slope);
        const float edge = metal::max(0.5F * pixel / stitches.pitch.x, 0x1p-12F);
        const float border = metal::min3(0.5F * width - metal::abs(across), local, 2.0F * width - local);
        const float cover = metal::smoothstep(-edge, edge, border);
        const float crossing = knit.reverse != 0U ? -knit.cable.lift : knit.cable.lift;
        const float lift = knit.yarn.diameter * (crossing * phase.y + 1.0F - bank * bank * bank * bank);
        const float2 grade = knit.yarn.diameter * (float2(0.0F, crossing * phase.x * frequency) - 8.0F * bank * bank * bank / width * cross);
        return {float2(at.x - local + width * (1.5F - strand) + across, at.y), lift, cover, metal::float2x2(1.0F, 0.0F, slope, 1.0F), grade};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_knit::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint neighbors = 5U;
    const float2 repeat = metal::clamp(float2(chart.wales, chart.courses), 1.0F, float(material_chart_side));
    const Knit_lattice fabric{*this, Lattice_repeat::fitted(held.period, loop.gauge, repeat), repeat};
    const float2 gauge = fabric.stitches.pitch;
    const float flatness = 1.0F - loop.compression;
    const float loop_length = metal::length(float2(gauge.x, 4.0F * gauge.y * loop.height));
    const float radius = 0.5F * yarn.diameter * (1.0F + yarn.looseness) * metal::rsqrt(flatness);
    const metal::float2x2 skewed(1.0F, 0.0F, loop.skew, 1.0F);
    const auto stitch_coordinates = [&](const float2 point) { return float2(point.x + loop.skew * point.y, point.y) / gauge; };

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const auto looped = [&](const Knit_coordinates place) {
            const float start = metal::floor(place.at.y) - float(neighbors / 2U);
            const metal::float2x2 deformation = Dual<2>::diagonal(gauge) * place.deformation * Dual<2>::diagonal(1.0F / gauge) * skewed;
            const metal::float2x2 local = deformation * footprint;
            const auto traced = [&](const uint index) {
                const float course = start + float(index);
                const uint purls = chart.purls[fabric.row(course)];
                const float search = 0.5F + loop.bulge + radius / gauge.x;
                const auto found = [&] {
                    const Yarn_path path = sample_yarn_crest<12U>([&](const float t) { return fabric.loop(t, purls, course); },
                        place.at * gauge,
                        place.at.x + search * float2(-1.0F, 1.0F),
                        loop_length,
                        flatness,
                        fabric.stitches.key(float2(0.0F, course), seed, 0U).x);
                    const Yarn_section section = yarn_section(yarn, path, local);
                    return with<&Yarn_section::height, &Yarn_section::cover>(section, section.height + place.lift, section.cover * place.cover);
                };
                const float span = loop.height * (1.0F + 2.0F * loop.unevenness) + (radius + pixel) / gauge.y;
                return metal::abs(place.at.y - course - 0.5F) <= span ? found() : Yarn_section{};
            };
            const auto sections = collected(traced, metal::make_integer_sequence<uint, neighbors>{});
            const float2 grade = metal::transpose(skewed) * (place.grade / gauge);
            return composite_yarn_sections(sections, [&](const uint index) {
                const Yarn_section section = sections[index];
                const float course = start + float(index);
                const bool second = fabric.marked(chart.motif[fabric.row(course)], metal::floor(section.path.along / loop_length));
                const float depth = metal::max(loop.depth * yarn.diameter + place.lift - section.height, 0.0F);
                const auto seen = shade_yarn_section(yarn, section, second ? float3(contrast) : float3(yarn.color), local);
                return with<&Cloth_sample::open>(seen.warped(deformation, grade), 1.0F - fiber_horizon(depth, gauge.y));
            });
        };
        const float2 at = stitch_coordinates(point);
        const auto yarn_at = [&](const Knit_coordinates place) { return place.cover > 0.0F ? looped(place) : Cloth_sample{}; };
        const auto plain = [&] { return yarn_at(opening > 0.0F ? fabric.opened(at, pixel) : Knit_coordinates{at}); };
        const auto cabled = [&] {
            const Knit_coordinates first = fabric.crossed(at, 0.0F, pixel);
            const Knit_coordinates second = fabric.crossed(at, 1.0F, pixel);
            const Cloth_sample front = yarn_at(first);
            const Cloth_sample back = yarn_at(second);
            const Cloth_sample covered = front.height * back.cover >= back.height * front.cover ? front + back * (1.0F - front.cover) : back + front * (1.0F - back.cover);
            const float outside = 1.0F - metal::max(first.cover, second.cover);
            return outside > 0.0F ? covered + plain() * outside : covered;
        };
        return cable.wales > 0U ? cabled() : plain();
    };
    const auto far = [&](const float width) {
        const float2 at = stitch_coordinates(held.stock.point.xy);
        const float reach = width / metal::min(gauge.x, gauge.y);
        const float3 dyed = metal::mix(float3(yarn.color), float3(contrast), fabric.share(chart.motif, at, reach));
        const float hole = metal::min(M_PI_F * opening * opening, 1.0F) * fabric.share(chart.eyelets, at, reach);
        const float course = metal::floor(at.y);
        const float wale = metal::floor(at.x);
        const float purl = fabric.share(chart.purls, at, reach);
        const float rib = 0.5F * ribbing * yarn.diameter * (1.0F - 2.0F * (reverse != 0U ? 1.0F - purl : purl));
        const auto cable_raised = [&] {
            const Knit_coordinates first = fabric.crossed(at, 0.0F, width);
            const Knit_coordinates second = fabric.crossed(at, 1.0F, width);
            return first.lift * first.cover >= second.lift * second.cover ? first : second;
        };
        const Knit_coordinates raised = cable.wales > 0U ? cable_raised() : Knit_coordinates{at, 0.0F, 0.0F};
        const float rise = rib + raised.lift * raised.cover;
        const Cloth_sample mean = fold(Steps<8U>(), Cloth_sample{}, [&](const uint index, const Cloth_sample sum) {
            const auto curve = [&](const float t) { return fabric.loop(t, chart.purls[fabric.row(course)], course).xyz; };
            const float t = wale + (float(index) + 0.5F) / 8.0F;
            const float3 way = (curve(t + 0.0625F) - curve(t - 0.0625F)) * 8.0F;
            const float run = metal::max(metal::length(way.xy), FLT_MIN);
            const float covered = run * yarn.diameter * metal::rsqrt(flatness) / (gauge.x * gauge.y);
            const auto level = average_yarn_appearance(yarn, dyed, way.xy / run, way.z / run, loop.compression).warped(skewed, raised.grade / gauge * raised.cover);
            return sum + with<&Cloth_sample::height>(level, rise) * (0.125F * covered);
        });
        const float contact = yarn.diameter / metal::min(gauge.x, gauge.y);
        const float area = metal::min(mean.cover, 1.0F) / (1.0F + 0.25F * metal::saturate(contact) * metal::min(mean.cover, 1.0F));
        return mean.resolved() * (area * (1.0F - hole));
    };
    return hairs(sample_filtered_cloth<3U>(held.stock, metal::min(metal::min(gauge.x, gauge.y), yarn.diameter), near, far).over(held, yarn.diameter * (loop.depth + 0.5F * ribbing + 0.5F)));
}

#endif
