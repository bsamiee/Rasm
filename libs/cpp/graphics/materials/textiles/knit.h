#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "hairs.h"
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

#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"

// --- [STITCH_LATTICE]

struct Knit_coordinates {
    Dual_vector<2, 2> at;
    Dual<2> lift = 0.0F;
    Dual<2> cover = 1.0F;
};

struct Knit_lattice {
    material_knit knit;
    Lattice_repeat stitches;
    float2 repeat;

    auto marked(const uint word, const float wale) const -> bool { return metal::extract_bits(word, uint(wale - repeat.x * metal::floor(wale / repeat.x)) % uint(material_chart_side), 1U) != 0U; }

    auto row(const float course) const -> uint { return uint(course - repeat.y * metal::floor(course / repeat.y)) % uint(material_chart_side); }

    auto face(const uint purls, const float wale) const -> float { return marked(purls, wale) != (knit.reverse != 0U) ? -1.0F : 1.0F; }

    template <typename Rows>
    auto share(const Rows rows, const float2 at, const float width) const -> Dual<2> {
        const auto local = [&]() -> Dual<2> {
            const float2 cell = metal::floor(at - 0.5F);
            const float span = metal::clamp(width, FLT_EPSILON, 1.0F);
            const float2 t = metal::saturate(0.5F + (at - cell - 1.0F) / span);
            const float2 part = t * t * (3.0F - 2.0F * t);
            const float2 rate = 6.0F * t * (1.0F - t) / span;
            const auto line = [&](const float course) {
                const uint bits = rows[row(course)];
                return float2(marked(bits, cell.x), marked(bits, cell.x + 1.0F));
            };
            const float2 first = line(cell.y);
            const float2 second = line(cell.y + 1.0F);
            const float2 columns = metal::mix(first, second, part.y);
            const float2 courses = metal::mix(float2(first.x, second.x), float2(first.y, second.y), part.x);
            return {metal::mix(columns.x, columns.y, part.x), rate * float2(columns.y - columns.x, courses.y - courses.x)};
        };
        const auto whole = [&] {
            const uint count =
                fold(Steps<material_chart_side>(repeat.y), 0U, [&](const uint index, const uint sum) { return sum + metal::popcount(metal::extract_bits(rows[index], 0U, uint(repeat.x))); });
            return float(count) / (repeat.x * repeat.y);
        };
        const float2 lost = metal::smoothstep(0.25F * repeat, repeat, float2(width));
        const float far = metal::max(lost.x, lost.y);
        return far >= 1.0F ? Dual<2>(whole()) : far > 0.0F ? mix(local(), whole(), far) : local();
    }

    auto loop(const Dual<2> at, const uint purls, const float course) const -> Yarn_crest {
        constexpr float deviation = 3.4641F;
        const float whole = metal::floor(at.value);
        const Dual<2> turn = at - whole - 0.5F;
        const Dual<2> angle = math_tau * turn;
        const float2 swing = bearing(angle.value);
        const Dual<2> cosine = angle.mapped(swing.x, -swing.y, -swing.x);
        const Dual<2> sine = angle.mapped(swing.y, swing.x, -swing.y);
        constexpr float crossing = 0.5F - 0.32F;
        const float front = face(purls, whole);
        const float change = 0.5F * (face(purls, whole + (turn.value < 0.0F ? -1.0F : 1.0F)) - front);
        const Dual<2> passed = saturate((abs(turn) - 0.32F) / crossing);
        const Dual<2> side = front + change * smoothstep(0.0F, 1.0F, passed);
        const Dual<2> turning = (6.0F * change * metal::sign(turn.value) / crossing) * passed * (1.0F - passed);
        const float3 stray = deviation * knit.loop.unevenness * (unit_draws(stitches.key(float2(whole, course), knit.seed, 3U)).xyz - 0.5F);
        const Dual<2> weight = 0.5F + 0.5F * cosine;
        const float tension = knit.loop.tension * metal::saturate(knit.yarn.diameter / stitches.pitch.x);
        const Dual<2> contact = tension * squared(sine);
        const Dual<2> rate = 2.0F * math_tau * tension * sine * cosine;
        const Dual<2> width = (2.0F - contact) * knit.loop.bulge;
        const Dual<2> x = at + width * cosine * sine + weight * stray.x;
        const float height = knit.loop.height * stray.z + stray.y;
        const Dual<2> y = course + 0.5F + knit.loop.height * cosine + weight * height;
        const Dual<2> dx = 1.0F + math_tau * (width * (squared(cosine) - squared(sine)) - 2.0F * knit.loop.bulge * contact * squared(cosine) - 0.5F * stray.x * sine);
        const Dual<2> dy = -math_tau * (knit.loop.height + 0.5F * height) * sine;
        const Dual<2> relief = knit.loop.depth * (1.0F - 2.0F * squared(cosine)) + 0.5F * knit.ribbing + 0.25F * contact;
        const Dual<2> rise = 4.0F * math_tau * knit.loop.depth * sine * cosine + 0.25F * rate;
        return {
            x * stitches.pitch.x,
            y * stitches.pitch.y,
            knit.yarn.diameter * side * relief,
            0.5F * knit.yarn.diameter * (1.0F - 0.25F * contact),
            dx * stitches.pitch.x,
            dy * stitches.pitch.y,
            knit.yarn.diameter * (turning * relief + side * rise),
            -0.125F * knit.yarn.diameter * rate
        };
    }

    auto opened(const Dual_vector<2, 2> at, const float pixel) const -> Knit_coordinates {
        const float2 first = metal::floor(at.value() - 0.5F);
        const float neck = 0.25F / knit.opening;
        const float3 hole = fold(Steps<4U>(), float3(0.0F, 0.0F, INFINITY), [&](const uint index, const float3 held) {
            const float2 cell = first + float2(float(index & 1U), float(index >> 1U));
            const float2 offset = at.value() - cell - 0.5F;
            const float taper = 1.0F + neck * offset.y;
            const float reach = metal::length(float2(offset.x * taper, offset.y));
            return marked(knit.chart.eyelets[row(cell.y)], cell.x) && reach < held.z ? float3(cell, reach) : held;
        });
        const float edge = metal::max(pixel / metal::min(stitches.pitch.x, stitches.pitch.y), 0x1p-12F);
        const float eased = knit.opening * knit.easing;
        const auto nearby = [&]() -> Knit_coordinates {
            const auto offset = at - (hole.xy + 0.5F);
            const Dual<2> reach = length(offset[0] * (1.0F + neck * offset[1]), offset[1]);
            const Dual<2> visible = smoothstep(knit.opening - edge, knit.opening + edge, reach);
            const auto pulled = [&]() -> Knit_coordinates {
                const Dual<2> travel = max(reach, knit.opening);
                const Dual<2> fall = saturate(1.0F - (travel - knit.opening) / eased);
                const Dual<2> draw = knit.opening * squared(fall) / travel;
                return {at - offset * draw, 0.0F, visible};
            };
            return eased > 0.0F && visible.value > 0.0F ? pulled() : Knit_coordinates{at, 0.0F, visible};
        };
        return hole.z < knit.opening + metal::max(eased, edge) ? nearby() : Knit_coordinates{at};
    }

    auto crossed(const Dual_vector<2, 2> at, const float strand, const float pixel) const -> Knit_coordinates {
        const float width = float(knit.cable.wales);
        const Dual<2> inside = at[0] - float(knit.cable.first);
        const Dual<2> local = inside - repeat.x * metal::floor(inside.value / repeat.x);
        const Dual<2> angle = (M_PI_F / knit.cable.courses) * at[1] + M_PI_F * strand;
        const float2 phase = bearing(angle.value);
        const Dual<2> across = local - width * (1.0F + 0.5F * angle.mapped(phase.x, -phase.y, -phase.x));
        const Dual<2> bank = min(max(2.0F * across / width, -1.0F), 1.0F);
        const float edge = metal::max(0.5F * pixel / stitches.pitch.x, 0x1p-12F);
        const Dual<2> border = min(0.5F * width - abs(across), min(local, 2.0F * width - local));
        const Dual<2> cover = smoothstep(-edge, edge, border);
        const float crossing = knit.reverse != 0U ? -knit.cable.lift : knit.cable.lift;
        const Dual<2> lift = knit.yarn.diameter * (crossing * angle.mapped(phase.y, phase.x, -phase.y) + 1.0F - squared(squared(bank)));
        const Dual_vector<2, 2> moved{{{at[0] - local + width * (1.5F - strand) + across, at[1]}}};
        return {moved, lift, cover};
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
    const metal::float2x2 lattice = Dual<2>::diagonal(1.0F / gauge) * skewed;

    const auto near = [&](const float2 point, const metal::float2x2 footprint) {
        const float pixel = metal::max(metal::length(footprint[0]), metal::length(footprint[1]));
        const auto looped = [&](const Knit_coordinates place) {
            const float start = metal::floor(place.at[1].value) - float(neighbors / 2U);
            const auto local = place.at * gauge;
            const auto traced = [&](const uint index) {
                const float course = start + float(index);
                const uint purls = chart.purls[fabric.row(course)];
                const float search = metal::max(1.0F, 0.5F + loop.bulge + radius / gauge.x);
                const float column = metal::round(place.at[0].value * 8.0F / search) * (0.125F * search);
                const auto found = [&] {
                    const Yarn_path path = sample_yarn_crest<16U>([&](const Dual<2> t) { return fabric.loop(t, purls, course); },
                        local[0],
                        local[1],
                        column - search,
                        2.0F * search,
                        loop_length,
                        flatness,
                        footprint,
                        fabric.stitches.key(float2(0.0F, course), seed, 0U).x);
                    return yarn_section(yarn, with<&Yarn_path::lift>(path, path.lift + place.lift), footprint);
                };
                const float span = loop.height * (1.0F + 2.0F * loop.unevenness) + (radius + pixel) / gauge.y;
                return metal::abs(place.at[1].value - course - 0.5F) <= span ? found() : Yarn_section{};
            };
            const auto sections = collected(traced, metal::make_integer_sequence<uint, neighbors>{});
            return composite_yarn_sections(
                sections,
                [&](const uint index) {
                    const Yarn_section section = sections[index];
                    const float course = start + float(index);
                    const bool second = fabric.marked(chart.motif[fabric.row(course)], metal::floor(section.along / loop_length));
                    const float depth = metal::max(loop.depth * yarn.diameter + place.lift.value - section.height.value, 0.0F);
                    const auto seen = shade_yarn_section(yarn, section, second ? float3(contrast) : float3(yarn.color), footprint);
                    return with<&Cloth_sample::open>(seen, 1.0F - fiber_horizon(depth, gauge.y));
                },
                footprint,
                place.cover);
        };
        const auto at = lattice * Dual_vector<2, 2>::variables(point);
        const auto yarn_at = [&](const Knit_coordinates place) { return place.cover.value > 0.0F ? looped(place) : Cloth_sample{}; };
        const auto plain = [&] { return yarn_at(opening > 0.0F ? fabric.opened(at, pixel) : Knit_coordinates{at}); };
        const auto cabled = [&] {
            const Knit_coordinates first = fabric.crossed(at, 0.0F, pixel);
            const Knit_coordinates second = fabric.crossed(at, 1.0F, pixel);
            const Cloth_sample front = yarn_at(first);
            const Cloth_sample back = yarn_at(second);
            const Cloth_sample covered = front.height * back.cover >= back.height * front.cover ? front + back * (1.0F - front.area()) : back + front * (1.0F - back.area());
            const Dual<2> outside = 1.0F - max(first.cover, second.cover);
            return outside.value > 0.0F ? covered + plain() * outside : covered;
        };
        return cable.wales > 0U ? cabled() : plain();
    };
    const auto far = [&](const float width) {
        const float2 at = lattice * held.stock.point.xy;
        const float reach = width / metal::min(gauge.x, gauge.y);
        const float3 dyed = metal::mix(float3(yarn.color), float3(contrast), fabric.share(chart.motif, at, reach).value);
        const Dual<2> hole = opening > 0.0F ? metal::min(M_PI_F * opening * opening, 1.0F) * fabric.share(chart.eyelets, at, reach) : Dual<2>();
        const float course = metal::floor(at.y);
        const float wale = metal::floor(at.x);
        const Dual<2> purl = ribbing > 0.0F ? fabric.share(chart.purls, at, reach) : Dual<2>();
        const Dual<2> rib = 0.5F * ribbing * yarn.diameter * (1.0F - 2.0F * (reverse != 0U ? 1.0F - purl : purl));
        const auto cable_raised = [&] {
            const auto local = Dual_vector<2, 2>::variables(at);
            const Knit_coordinates first = fabric.crossed(local, 0.0F, width);
            const Knit_coordinates second = fabric.crossed(local, 1.0F, width);
            return max(first.lift * first.cover, second.lift * second.cover);
        };
        const Dual<2> rise = (rib + (cable.wales > 0U ? cable_raised() : Dual<2>())).pulled_back(lattice);
        const Cloth_sample average = average_yarn_appearance(yarn, dyed, float2(1.0F, 0.0F), 0.0F, loop.compression);
        const float projected = average_yarn_width(yarn) * metal::rsqrt(flatness) / (gauge.x * gauge.y);
        const uint purls = chart.purls[fabric.row(course)];
        constexpr uint segments = 8U;
        const auto curve = [&](const uint index) {
            const Yarn_crest center = fabric.loop(wale + float(index) / float(segments), purls, course);
            return float3(center.x.value, center.y.value, center.lift.value);
        };
        struct Loop {
            Cloth_sample cloth;
            float3 point;
        };
        const Cloth_sample mean = fold(Steps<segments>(), Loop{{}, curve(0U)}, [&](const uint index, const Loop sum) {
            const float3 point = curve(index + 1U);
            const float3 way = point - sum.point;
            const float run = metal::max(metal::length(way.xy), FLT_MIN);
            const float covered = run * projected;
            const float climb = way.z / run;
            const auto level = with<&Cloth_sample::height, &Cloth_sample::power>(average, rise.value, average.power + float3(climb * climb, 0.0F, 0.0F));
            return Loop{sum.cloth + level.warped(metal::transpose(rotation(way.xy / run)) * skewed, rise.slope) * covered, point};
        }).cloth;
        const float contact = yarn.diameter / metal::min(gauge.x, gauge.y);
        const float filled = metal::min(mean.cover, 1.0F);
        const float area = filled / (1.0F + 0.25F * metal::saturate(contact) * filled);
        return mean.resolved() * (area * (1.0F - hole.pulled_back(lattice)));
    };
    return hairs(sample_filtered_cloth<3U>(held.stock, metal::min(metal::min(gauge.x, gauge.y), yarn.diameter), near, far).over(held, yarn.diameter * (loop.depth + 0.5F * ribbing + 0.5F)));
}

#endif
