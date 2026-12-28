#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "growth.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_vine_forks = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_vine_paths {
    float foot PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the line the stems start from, from the origin of the material along gravity, where no object states what it stands on");
    float start PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance to the right of the origin at which the wall of the first plant begins");
    uint32_t plants PARAMETER(parameter_unit_one, 0U, 65536U, "Plants side by side from there, as one at the corner of a house, 0 where they follow one another all along") USUAL(0U, 12U);
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 100.0F, "Distance between two plants, each branching out over that width of wall") USUAL(0.1F, 3.0F) PER_SURFACE;
    float forking PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a stem climbs before it forks, 0 for stems that never do") USUAL(0.2F, 1.5F) PER_SURFACE;
    uint32_t forks PARAMETER(parameter_unit_one, 0U, material_vine_forks, "Times a stem forks on its way up, its branches standing half as far apart after each");
    float branching PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the forks where both branches live") USUAL(0.4F, 1.0F);
    float speed PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance a tip climbs in a good year") USUAL(0.1F, 2.0F);
    float speed_spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Octaves from the median speed to the fastest and slowest branch, which lets single shoots lead") USUAL(0.0F, 1.0F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a stem lies from the middle of its strip of wall, over the width of the strip") USUAL(0.2F, 0.9F);
    float pull PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance a stem turns aside toward a hollow whose sides fall at 45 degrees, as a raked joint") USUAL(0.0F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of the relief it feels") USUAL(0.005F, 0.1F);
    material_growing_years years MEANING("Time since it was planted, and how good its years were");
    material_needs needs MEANING("What makes a year good for it. What a wall keeps wet or dark changes nothing, as its roots drink from the ground");
    float cut PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time since they were cut back, new shoots having climbed from there, 0 where nobody did") USUAL(0.0F, 20.0F);
    float stump PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Height above the line they start from at which they were cut") USUAL(0.0F, 2.0F);
    float tip PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of a tip") USUAL(0.001F, 0.004F);
    float thickening PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width a stem gains in a year") USUAL(0.0005F, 0.003F);
    uint32_t seed SEED("Draw of the stems");
#ifdef __METAL_VERSION__
    auto nearest(const Surface_state held) const -> struct Vine_stems;
#endif
} material_vine_paths;

typedef struct ROLE(field, 1.0F) material_vine_reading {
    material_vine_paths paths MEANING("Stems whose age in years, distance in meters, direction in radians and height climbed in meters are read, as leaves along them do. Joints turn none aside here");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} material_vine_reading;

typedef struct ROLE(wear, 2.0F) SUBJECT(pattern) material_vines {
    material_vine_paths paths;
    material_strands body MEANING("Section, shoulders and curl of a stem, and how stiffly old wood bridges a joint. Its width, height and length come from its path and its age");
    material_tone shoot MEANING("Bark of a tip");
    material_tone wood MEANING("Bark of an old stem");
    float ripening PARAMETER(parameter_unit_year, 0.0F, 100.0F, "Time in which a shoot turns to wood") USUAL(1.0F, 5.0F);
    float rise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of a stem off the wall over its width") USUAL(0.5F, 1.0F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between stems") USUAL(0.0F, 0.5F);
    STAGE
} material_vines;

static_assert(sizeof(material_vine_paths) == 124U && sizeof(material_vine_reading) == 124U);

#ifdef __METAL_VERSION__

struct Vine_stem {
    Dual<2> climbed MEANING("Meters from the line it started at");
    Dual<2> across MEANING("Meters to its middle, across it");
    Dual<2> years MEANING("Years since its tip passed");
    float width;
    float lean MEANING("Meters it runs to the right for each meter it climbs");
    float outside MEANING("Meters to its bark") = INFINITY;
    uint name;

    auto present() const -> bool { return metal::isfinite(outside); }
};

struct Vine_stems {
    Vine_stem first MEANING("Nearest stem");
    Vine_stem second MEANING("The next one, which leaves the same middle at a fork");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

[[gnu::always_inline]] inline auto material_vine_paths::nearest(const Surface_state held) const -> Vine_stems {
    struct Climb {
        float years;
        float slowness;
        bool alive;
    };

    const Dual<2> climbed = height_over(held, foot);
    const float planted = metal::min(years.age, held.age);
    const float climbing = speed * years.vigor(needs).value;
    const auto grown = [&] {
        const Ground_frame frame = Ground_frame::of(held);
        const Repeating_lattice strips = repeating(metal::float2x2(float2(spacing, 0.0F), float2(0.0F)), held.period, metal::precise::atan2(-frame.gravity.x, frame.gravity.y));
        const int count = strips.columns();
        const float turned = metal::dot(held.shape(reach).slope, along_gravity(held.surroundings.facing.xy, float2(1.0F, 0.0F)));
        const Dual<2> place = held.site.along(frame.axes * float3(strips.stated[0].x, strips.stated[1].x, 0.0F)) + (pull * turned - start);
        const float times = safe_div(climbed.value, forking);
        const int fork = int(metal::min(uint(times), metal::min(forks, uint(material_vine_forks))));
        const float along = metal::saturate(times - float(fork));
        const float bump = along * (1.0F - along);
        const auto words = [&](const int strip, const int after) {
            const int first = strip >> after;
            return pcg(uint4(as_type<uint>(strip - (first - wrapped_index(first, count)) * (1 << after)), uint(after), seed, 0U));
        };
        const auto middle = [&](const int strip, const int after) { return (float(strip) + 0.5F + wander * (unit_draws(words(strip, after)).x - 0.5F)) * metal::ldexp(spacing, -after); };
        const int parent = int(metal::floor(metal::ldexp(place.value / spacing, metal::max(fork - 1, 0)))) - 1;
        return fold(Steps<6U>(fork > 0 ? 6U : 3U), Vine_stems{}, [&](const uint index, const Vine_stems best) {
            const int strip = fork > 0 ? 2 * (parent + int(index >> 1U)) + int(index & 1U) : parent + int(index);
            const float own = middle(strip, fork);
            const float from = fork > 0 ? middle(strip >> 1, fork - 1) : own;
            const float lean = (own - from) * 30.0F * bump * bump * safe_div(1.0F, forking);
            const bool stands = plants == 0U || uint(strip >> fork) < plants;
            const Climb climb = fold(Steps<material_vine_forks + 1U>(uint(fork) + 1U), Climb{planted, 0.0F, stands}, [&](const uint step, const Climb before) {
                const int after = int(step);
                const int passed = strip >> (fork - after);
                const float4 draws = unit_draws(words(passed, after));
                const float slowness = metal::exp2(-speed_spread * (2.0F * draws.y - 1.0F)) / climbing;
                const float reached = after < fork ? float(step + 1U) * forking : climbed.value;
                const float length = reached - float(step) * forking;
                const float fresh = reached - stump;
                const float left = before.years - length * slowness;
                const bool second = after > 0 && bool(passed & 1) != (unit_draws(words(passed >> 1, metal::max(after, 1) - 1)).z < 0.5F);
                return Climb{cut > 0.0F && fresh > 0.0F && fresh <= length ? metal::min(left, cut - fresh * slowness) : left, slowness, before.alive && (!second || draws.w < branching)};
            });
            const float width = tip + thickening * climb.years;
            const Dual<2> across = (place - climbed.mapped(metal::mix(from, own, smootherstep(along)), lean)) * metal::rsqrt(1.0F + lean * lean);
            const float outside = metal::abs(across.value) - 0.5F * width;
            const auto ranked = [&]() -> Vine_stems {
                const Vine_stem stem{climbed, across, climbed.mapped(climb.years, -climb.slowness), width, lean, outside, words(strip >> fork, 0).x};
                return outside < best.first.outside ? Vine_stems{stem, best.first} : Vine_stems{best.first, stem};
            };
            return climb.alive && climb.years > 0.0F && outside < best.second.outside ? ranked() : best;
        });
    };
    return metal::min3(planted, climbing, spacing) > 0.0F && climbed.value > 0.0F ? grown() : Vine_stems{};
}

template <typename Read>
inline auto material_vine_reading::operator()(const Field_site, const Read read) const -> Field_sample {
    const Vine_stem stem = paths.nearest(read.surface(0U)).first;
    const Dual<2> beside = stem.present() ? max(abs(stem.across) - 0.5F * stem.width, 0.0F) : Dual<2>(paths.spacing);
    return {stem.years, beside, Dual<2>(metal::precise::atan2(-1.0F, stem.lean)), stem.climbed};
}

// --- [STEMS]

[[gnu::always_inline]] inline auto material_vines::operator()(const Surface_state held) const -> Surface_state {
    const Vine_stems stems = paths.nearest(held);
    const auto drawn = [&](const Vine_stem stem) -> Strand_sample {
        const float length = 4.0F * (stem.climbed.value + 1.0F);
        const auto grown = with<&material_strands::density, &material_strands::length, &material_strands::width, &material_strands::depth>(body, 1.0F, length, stem.width, rise * stem.width);
        const Dual<2> breadth = (paths.tip + paths.thickening * stem.years) * (1.0F / stem.width);
        return stem.present() ? grown.placed(Strand_guide{stem.climbed, stem.across, false}, stem.name, breadth) : Strand_sample{};
    };
    const auto climbed = [&] {
        const Strand_sample nearest = drawn(stems.first);
        const Strand_sample beside = drawn(stems.second);
        const bool grafted = !stems.second.present() || stems.first.name == stems.second.name;
        const bool under = stems.first.name < stems.second.name;
        const Strand_sample upper = under && !grafted ? beside : nearest;
        const Strand_sample lower = under && !grafted ? nearest : beside;
        const auto crossed = [&] { return with<&Strand_sample::height>(upper + lower, rested_on(upper.height, lower.height, upper.clear, body.stiffness)); };
        const Strand_sample vine = grafted ? forked(nearest, beside, 0.5F * (stems.first.width + stems.second.width)) : crossed();
        const float years = beside.height.value > nearest.height.value ? stems.second.years.value : stems.first.years.value;
        const Dual<2> share = saturate(vine.area());
        const float ripe = -expm1(-safe_div(years, ripening, INFINITY));
        const material_tone bark = shoot.turned(wood, ripe);
        const float shade = metal::exp(variety * triangular_quantile(unit_draws(uint2(vine.element)).x));
        const auto rind = dielectric_surface(reflectance_scaled(float3(bark.color), float3(shade)), bark.roughness);
        const uint element = held.dominated_by(rind, share.value) ? vine.element : held.element;
        const auto rested = [&](const Dual<2> ground) { return rested_on(vine.height, ground, vine.clear, body.stiffness * ripe); };
        return held.replaced(rind, share, held.constituent + 1U).with<&Surface_state::element, &Surface_state::height, &Surface_state::coat>(element, rested(held.height), rested(held.coat));
    };
    return stems.first.outside < 0.5F * stems.first.width + held.site.footprint() ? climbed() : held;
}

#endif
