#pragma once

#include "anatomy.h"
#include "creases.h"
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_follicle_kinds = 2, material_follicle_members = 8, material_grain_pattern_sets = 4 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(relief) material_grain_pattern {
    material_rows rows MEANING("Rows the cells between creases stand in");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the rows against the lie of the skin, as a board rolls them across it");
    float crossing PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of each finer net against the one before, so that long creases of one cross those of the next") USUAL(0.0F, 1.2F);
    float bend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Bow of a crease between two junctions, over the size of a cell") USUAL(0.0F, 0.3F);
    packed_float2 joined PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Cells that run together along the lie and across it because the creases between them stayed shut, up to 1 where every one opened")
        USUAL(1.0F, 6.0F);
    float width PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Width of a crease at half its depth, over the narrow side of a cell") USUAL(0.1F, 0.6F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a crease over half that width") USUAL(0.05F, 0.8F);
    float fullness PARAMETER(parameter_unit_one, 0.5F, 8.0F, "Section of a cell, a dome with sharp creases below 1 and a plate with steep sides above it") USUAL(0.7F, 2.5F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of depth between creases") USUAL(0.1F, 0.7F);
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Corners of a cell from sharp to round, which opens a pocket where creases meet") USUAL(0.2F, 0.8F);
    uint32_t sets PARAMETER(parameter_unit_one, 0, material_grain_pattern_sets, "Nets within each other, each finer one lost inside the creases of the last, 0 for smooth skin");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Size of a cell of each net over the one before") USUAL(0.25F, 0.6F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Steepness of each net over the one before") USUAL(0.3F, 1.0F);
    float patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a patch of tight or loose skin, 0 for skin alike all over") USUAL(0.01F, 0.2F);
    float patching PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of depth between those patches, finer nets fading first where the skin lies tight") USUAL(0.0F, 0.8F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far milling or bending opened the skin along these creases");
    material_regions regions MEANING("Depth of the creases on the belly and the neck");
    uint32_t seed MEANING("Draw of the cells");
#ifdef __METAL_VERSION__
    auto formed() const -> bool { return sets > 0U && metal::min(steepness, width) > 0.0F && rows.laid(); }
#endif
} material_grain_pattern;

typedef struct SUBJECT(relief) material_follicles {
    material_rows groups MEANING("Rows the groups of hairs stand in");
    uint32_t members PARAMETER(parameter_unit_one, 0, material_follicle_members, "Hairs in a group, 0 for bare skin");
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between hairs of a group");
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "A group stands in a row across the spine at 0 and in a ring at 1");
    float arch PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Lag of the outer hairs of such a row behind the middle one, over the distance to the next");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a hair from its place in the group, over the distance to the next");
    float bald PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the regions of the body that grow none");
    float thinning PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Border over which hairs thin out toward such a region, over the deviation between regions") USUAL(0.2F, 1.0F);
    float closed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that left no open mouth");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Median radius of a mouth") USUAL(0.00002F, 0.001F);
    float radius_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that radius");
    float slant PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Length a mouth gains along the spine over its width, as hairs leave the skin at an angle");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a mouth over its radius");
    float lid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a mouth the skin behind it covers, leaving a crescent");
    float nodule PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the raised skin around a mouth, which turns creases aside, 0 for none");
    float rise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of that skin over its radius");
    float oval PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Length that skin gains along the spine over its width");
    float lean PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of the mouth from the middle of it, over its radius, along the spine");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the raised skin loses against the field");
    material_regions regions MEANING("Size of a mouth and the skin around it on the belly and the neck");
} material_follicles;

typedef struct ROLE(substance, 0.1F) SUBJECT(relief) material_hide {
    material_constituent body MEANING("Tanned fiber before any dye");
    material_anatomy anatomy MEANING("Cut of the animal the piece came from");
    material_grain_pattern grain MEANING("Creases the skin grew with");
    material_creases folds MEANING("Creases bending, milling and the animal's own movement left");
    material_regions folding MEANING("Depth of those folds on the belly and the neck");
    material_creases veins MEANING("Vessels that show through the grain, ridges at a steepness below 0");
    material_regions veining MEANING("How far they show on the belly and the neck");
    material_follicles follicles MEANING("Coarse hairs, then fine ones")[material_follicle_kinds];
    material_strands scars MEANING("Healed cuts, where no grain grew back");
    float plating PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a hair mouth that staking and plating pressed shut on top of a cell, leaving pores in the creases alone at 1") USUAL(0.0F, 0.9F);
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of open creases and follicles above that of the domes");
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss creases and follicles lose against the domes");
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as open fiber turns light back") USUAL(0.2F, 1.0F);
    uint32_t seed MEANING("Draw of the hide");
    STAGE
} material_hide;

typedef struct ROLE(finish, 0.05F) SUBJECT(light) material_buffing {
    material_nap nap MEANING("How the raised fibers lie");
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one, each lying as the nap does at its place");
    float matting PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance bundles stray from the lie of the nap over one clump") USUAL(0.0F, 0.0003F);
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost between bundles and on the ones that lie lowest");
    float sanding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain ground away before the fibers rise, all of it on a split");
    STAGE
} material_buffing;

typedef struct ROLE(finish, 0.1F) SUBJECT(light) material_currying {
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores between fibers that wax or oil fills, which deepens the color");
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Index of refraction of the wax or oil");
    float pull PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it bending drives out of strained creases, which pales them");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness polishing took from the domes");
    float haze PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the reflection a wider lobe takes, as fibers stand in the wax") USUAL(0.0F, 0.6F);
    float haze_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Width of that lobe between the roughness and 1");
    STAGE
} material_currying;

typedef struct ROLE(wear, 0.1F) SUBJECT(age) material_scuffing {
    float share PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the face worn through the grain, 0 for sound leather") USUAL(0.0F, 0.3F);
    float patch PARAMETER(parameter_unit_meter, 0.001F, 1.0F, "Size of a worn place") USUAL(0.005F, 0.1F);
    float fraying PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Border over which the grain thins out, over the deviation between places") USUAL(0.05F, 0.6F);
    float bending PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner a strained crease wears through, in deviations between places") USUAL(0.0F, 3.0F);
    float crests PARAMETER(parameter_unit_one, 0.0F, 8.0F, "How much sooner a dome does") USUAL(0.0F, 2.0F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of the grain lost") USUAL(0.00005F, 0.0004F);
    packed_float3 corium COLOR("Color of the fiber below, linear Rec.709");
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bared fiber that stands in a fine fuzz") USUAL(0.0F, 0.6F);
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one where the grain is gone");
    uint32_t seed MEANING("Draw of the worn places");
    STAGE
} material_scuffing;

typedef struct ROLE(wear, 0.1F) SUBJECT(age) material_leather_wear {
    float bending PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye that opened creases lost, which pales them") USUAL(0.0F, 0.8F);
    float rubbing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dye hands and cloth wore from high domes") USUAL(0.0F, 0.7F);
    float abrasion PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Thickness of the finish worn from both") USUAL(0.0F, 0.00005F);
#ifdef __METAL_VERSION__
    auto dome(const Surface_state held) const -> Dual<2> { return squared(1.0F - held.pores.without_unresolved_variance()); }
#endif
    WEAR
} material_leather_wear;

#ifdef __METAL_VERSION__

struct Follicle_relief {
    Dual<2> along;
    Dual<2> across;
    Dual<2> height MEANING("Meters the skin around the mouths stands up") = 0.0F;
    Dual<2> sunk MEANING("Meters the mouths go down") = 0.0F;
    Dual<2> openness = 0.0F;
    Dual<2> raised = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRAIN]

static inline auto crease_moments(const float power) -> float2 {
    constexpr float sharpest = 0.6F;
    const float fullness = metal::max(power, sharpest);
    const float inverse = 1.0F / fullness;
    const float scale = metal::powr(M_LN2_F, inverse);
    return {2.0F * metal::exp(log_gamma(1.0F + inverse)) / scale, 2.0F * fullness * metal::exp2(inverse - 2.0F) * metal::exp(log_gamma(2.0F - inverse)) * scale};
}

static inline auto sample_grain_pattern(const material_grain_pattern& grain, const Skin_place& skin) -> Crease_relief {
    struct Cell {
        float2 offset;
        float level;
        int2 run MEANING("Cells of one run have no crease between them");
    };

    struct Borders {
        Dual<2> near = 0.0F;
        Dual<2> depth = 0.0F;
    };

    const float2 joined = metal::max(float2(grain.joined), 1.0F);
    const bool lengthwise = joined.x >= joined.y;
    const float falling = metal::exp2(3.0F - 2.0F * grain.rounding);
    const float2 moments = crease_moments(grain.fullness);
    const auto patched = [&] { return rough<3U>(skin.at, patch_wavelength * grain.patch, brownian, branch(grain.seed, material_grain_pattern_sets)).without_unresolved_variance() * grain.patching; };
    const Dual<2> loosened = M_LN2_F * (grain.regions.belly * skin.belly + grain.regions.neck * skin.neck) + (grain.patch * grain.patching > 0.0F ? patched() : Dual<2>());
    return fold(Steps<material_grain_pattern_sets>(grain.sets), Crease_relief{}, [&](const uint order, const Crease_relief held) {
        const float scale = metal::powr(grain.ratio, float(order));
        const float2 pitch = scale * float2(grain.rows.pitch);
        const float narrow = metal::min(pitch.x, pitch.y);
        const float reach = 0.5F * grain.width * narrow;
        const float peak = grain.steepness * metal::powr(grain.persistence, float(order)) * reach;
        const uint seed = branch(grain.seed, order);
        const Dual<2> gain = exp(loosened * (1.0F + float(order)));
        const Dual<2> seen = frequency_clamp(skin.pixel / narrow);
        const auto parted = [&]() -> Crease_relief {
            const auto bowed = [&](const Dual<2>& place, const uint axis) { return place + undulation(skin.at, float3(1.5F * narrow), branch(seed, 2U + axis)) * (grain.bend * narrow); };
            const Skin_place bent = grain.bend > 0.0F ? skin.drawn(bowed(skin.along, 0U), bowed(skin.across, 1U)) : skin;
            const Dual_vector<2, 2> place{{{bent.along, bent.counted}}};
            const auto members = grain.rows.around(bent, seed, scale, grain.turn + grain.crossing * float(order));
            const float2 metric(1.0F, skin.width.value * skin.width.value);
            const auto cells = collected<row_neighbors>([&](const uint index) {
                const Row_member own = members[index];
                const float2 lines(float(own.site.y), metal::floor(float(own.site.x) + grain.rows.stagger * float(own.site.y)));
                const float2 runs = lengthwise ? (lines / joined).yx : lines / joined;
                const int beside = int(metal::floor(runs.x));
                return Cell{own.offset, 0.5F * metal::dot(own.offset * metric, own.offset), int2(beside, int(metal::floor(runs.y + unit_draws(int2(beside, 0), seed).x)))};
            });
            const Cell home = unrolled<1, int(row_neighbors)>(cells[0], [&](const int index, const Cell held) { return cells[uint(index)].level < held.level ? cells[uint(index)] : held; });
            const Dual<2> pixel = 0.5F * skin.pixel / narrow;
            const auto across = [&](const Cell next) {
                const float2 way = (next.offset - home.offset) * metric;
                return length((place[0].mapped(next.level - home.level, way.x) + place[1].mapped(0.0F, way.y)) / (narrow * narrow), pixel);
            };
            const float least = unrolled<0, int(row_neighbors)>(INFINITY, [&](const int index, const float before) {
                const Cell next = cells[uint(index)];
                return metal::any(next.run != home.run) ? metal::min(before, next.level - home.level) : before;
            });
            const float nearest = metal::length(float2(least / (narrow * narrow), pixel.value));
            const auto bordered = [&]() -> Crease_relief {
                const Borders found = unrolled<0, int(row_neighbors)>(Borders{}, [&](const int index, const Borders before) {
                    const Cell next = cells[uint(index)];
                    const auto opened = [&] {
                        const Dual<2> weight = powr(across(next) / nearest, -falling);
                        const float draw = unit_draws(pcg(uint4(as_type<uint2>(next.run + home.run), seed, 1U))).x;
                        return Borders{before.near + weight, before.depth + weight * lognormal(grain.spread, normal_quantile(draw))};
                    };
                    return metal::any(next.run != home.run) ? opened() : before;
                });
                const Dual<2> away = powr(found.near, -1.0F / falling) * (nearest * narrow);
                const Dual<2> profile = crease_profile(away, reach, grain.fullness, 0.0F);
                const Dual<2> depth = found.depth / found.near;
                return {profile * depth, -away, profile * min(depth, 1.0F)};
            };
            return metal::isfinite(least) ? bordered() : Crease_relief{};
        };
        const auto averaged = [&] {
            const float crowd = metal::dot(1.0F / joined, 1.0F / (pitch * float2(1.0F, skin.width.value)));
            return float2(metal::min(crowd * reach * moments.x, 1.0F), crowd * peak * peak * moments.y / reach);
        };
        const Crease_relief found = seen.value > 0.0F ? parted() : Crease_relief{};
        const float2 mean = seen.value < 1.0F ? averaged() : float2(0.0F);
        const Dual<2> left = 1.0F - held.openness;
        const Dual<2> depth = mix(Dual<2>(mean.x), found.depth, seen) * gain * peak;
        const Dual<2> exposed = mix(Dual<2>(mean.x), found.openness, seen) * min(gain, 1.0F);
        return Crease_relief{
            held.depth + depth * left + skin.at.hidden(mean.y * gain.value * gain.value, seen.value),
            max(held.edge, found.edge),
            1.0F - left * (1.0F - exposed),
            metal::min(held.seen, seen.value),
            held.element
        };
    });
}

// --- [FOLLICLES]

static inline auto sample_follicles(const material_follicles& set, const Skin_place& skin, const Follicle_relief before, const uint seed) -> Follicle_relief {
    const auto thinned = [&] {
        const Dual<2> grown = rough<3U>(skin.at, patch_wavelength * skin.body.region, skin.body.softness, branch(seed, 1U)).without_unresolved_variance();
        return smoothstep(0.0F, metal::max(set.thinning, FLT_EPSILON), grown - normal_quantile(set.bald));
    };
    const Dual<2> living = (set.bald >= 1.0F ? Dual<2>() : set.bald > 0.0F ? thinned() : Dual<2>(1.0F)) * set.regions(skin);
    const float2 radii(set.radius, set.nodule);
    const float2 stretch = 1.0F + float2(set.slant, set.oval);
    const auto visibility = [&](const Dual<2> extent) { return extent.value > 0.5F * skin.pixel.value ? frequency_clamp(0.5F * skin.pixel / extent) : Dual<2>(); };
    const float pitch = set.groups.pitch.x / set.groups.parts(skin.width.value);
    const Dual<2> width = set.groups.pitch.y * skin.width;
    const Dual<2> groups = visibility(0.5F * min(width, pitch));
    const float count = float(set.members);
    const auto stood = [&] {
        const Row_element group = set.groups.nearest(skin, seed);
        const uint4 words = pcg(uint4(group.element, seed, 0U, 0U));
        return fold(Steps<material_follicle_members>(set.members), before, [&](const uint member, const Follicle_relief held) {
            const float4 own = unit_draws(pcg(words + member));
            const float rank = float(member) - 0.5F * (count - 1.0F);
            const float2 lined(-set.arch * metal::abs(rank), rank);
            const float2 ringed = bearing(math_tau * (group.draw.z + float(member) / count)) * (0.5F / metal::sin(M_PI_F / metal::max(count, 2.0F)) * float(set.members > 1U));
            const float2 center = set.spacing * (metal::mix(lined, ringed, set.gathering) + set.scatter * (own.xy - 0.5F));
            const Dual<2> size = living * lognormal(set.radius_spread, normal_quantile(own.z));
            const Dual<2> radius = size * set.radius;
            const Dual<2> nodule = size * set.nodule;
            const Dual<2> x = group.along - center.x;
            const Dual<2> y = group.across - center.y;
            const auto grown = [&] {
                const Dual<2> visible = visibility(radius * stretch.x);
                const Dual<2> raised = visibility(nodule * stretch.y);
                const auto mound = [&](const Dual<2> along, const Dual<2> extent, const float aspect) { return exp(-squared(squared(along / (extent * aspect)) + squared(y / extent))); };
                const auto opened = [&]() -> Follicle_relief {
                    const Dual<2> from = x + set.lean * nodule;
                    const Dual<2> lengthwise = radius * stretch.x;
                    const auto mouth = [&] {
                        const Dual<2> lid = set.lid > 0.0F ? mound(from - 2.0F * (1.0F - set.lid) * lengthwise, radius, stretch.x) : Dual<2>();
                        return mound(from, radius, stretch.x) * (1.0F - lid) * visible;
                    };
                    const Dual<2> hole = visible.value > 0.0F ? mouth() : Dual<2>();
                    const Dual<2> fine = groups * (1.0F - visible) * (1.0F - set.lid);
                    const Dual<2> area = fine.value > 0.0F ? fine * disc_moments(from / lengthwise, y / radius).covered() : Dual<2>();
                    return {held.along, held.across, held.height, held.sunk + hole * (set.depth * radius), max(held.openness, hole + area), held.raised};
                };
                const Follicle_relief open = radius.value > 0.0F ? opened() : held;
                const auto swollen = [&] {
                    const Dual<2> within = -expm1(-squared(2.0F * group.edge / nodule)) * raised;
                    const Dual<2> mounded = mound(x, nodule, stretch.y) * within;
                    const Dual<2> spared = exp(-(squared(x / nodule) + squared(y / nodule))) * within;
                    return Follicle_relief{
                        held.along - x * spared, held.across - y * spared, open.height + mounded * (set.rise * nodule), open.sunk, open.openness, max(held.raised, mounded * set.stain)
                    };
                };
                return raised.value > 0.0F ? swollen() : open;
            };
            return own.w >= set.closed && metal::max(radius.value, nodule.value) > 0.0F ? grown() : held;
        });
    };
    const Follicle_relief found = living.value * groups.value > 0.0F ? stood() : before;
    const float2 seen(visibility(living * (radii.x * stretch.x)).value, visibility(living * (radii.y * stretch.y)).value);
    const float area = M_PI_F * metal::exp(set.radius_spread * set.radius_spread);
    const Dual<2> crowd = count * (1.0F - set.closed) * area * squared(living) / (pitch * width);
    const float2 unresolved = metal::min(crowd.value * radii * radii * stretch, 1.0F) * (1.0F - seen * seen);
    const Dual<2> mouths = min(crowd * (radii.x * radii.x * stretch.x), 1.0F) * ((1.0F - set.lid) * (1.0F - groups));
    return with<&Follicle_relief::height, &Follicle_relief::openness>(
        found, found.height + skin.at.hidden(metal::dot(unresolved, float2(set.depth * set.depth, set.rise * set.rise))), mix(found.openness, 1.0F, mouths));
}

// --- [HIDE]

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    const Skin_place skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Follicle_relief hairs = fold(Steps<material_follicle_kinds>(), Follicle_relief{skin.along, skin.across}, [&](const uint kind, const Follicle_relief before) {
        return follicles[kind].members > 0U && follicles[kind].groups.laid() ? sample_follicles(follicles[kind], skin, before, branch(seed, 1U + kind)) : before;
    });
    const Skin_place turned = skin.drawn(hairs.along, hairs.across);
    const Crease_relief cells = grain.formed() ? sample_grain_pattern(grain, turned) : Crease_relief{};
    const Crease_relief bent = folds.formed() ? sample_creases(folds, turned.at) : Crease_relief{};
    const Crease_relief vessels = veins.formed() ? sample_creases(veins, skin.at) : Crease_relief{};
    const Strand_sample healed = scars.sampled<4U * material_strand_visits>(Strand_guide{skin.along, skin.across, false, 1.0F, skin.at.tile()});
    const Dual<2> deepened = folding(skin);
    const Dual<2> folded = bent.openness * min(deepened, 1.0F);
    const Dual<2> creased = max(folded, cells.openness);
    const Dual<2> mouths = mix(1.0F - plating, 1.0F, creased);
    const Dual<2> clear = 1.0F - healed.area();
    const Dual<2> open = max(creased, hairs.openness * mouths) * clear;
    const Dual<2> sunk = hairs.sunk * mouths + (bent.depth * deepened + cells.depth) * (1.0F - hairs.raised);
    const auto surface =
        with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(body.surface(held.surface), metal::mix(body.roughness, 1.0F, matting * open.value), diffuse_roughness);
    return held.raised((hairs.height - sunk - vessels.depth * veining(skin)) * clear + healed.height)
        .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::wear, &Surface_state::edge, &Surface_state::local_visibility>(surface,
            mix(1.0F - uptake, 1.0F, open),
            safe_div(sunk, open),
            (max(folds.strain * folded, grain.strain * cells.openness) * clear).value,
            max(cells.edge, bent.edge),
            held.local_visibility * (1.0F - hairs.raised.value * clear.value));
}

// --- [FINISHING]

inline auto material_buffing::operator()(const Surface_state held) const -> Surface_state {
    const float kept = 1.0F - sanding;
    const Surface_state napped = nap(
        held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::wear>(held.height * kept, held.coat * kept, mix(held.pores, 1.0F, sanding), held.wear * kept));
    const auto raised = [&] {
        constexpr float returning = 1.0F;
        const Strand_guide laid = straight_guide(held.stock, nap.direction, held.period);
        const float2 toward = nap.closing(held.period).lying(held.stock, Nap_ground::flat(held.stock)).lean * rotation(nap.direction);
        const auto swung = with<&material_strands::orientation, &material_strands::repeat>(
            fibers, fibers.orientation + (metal::any(toward != 0.0F) ? metal::precise::atan2(toward.y, toward.x) : 0.0F), fibers.repeat > 0.0F ? fibers.repeat : returning);
        const Strand_sample found =
            swung.sampled<4U * material_strand_visits>(matting * nap.clump > 0.0F ? laid.steered(undulation(held.stock, float3(nap.clump), branch(nap.seed, 3U)) * matting) : laid);
        const float lit = 1.0F - gap * (1.0F - found.coverage() * (found.order > 0.0F ? found.order : 0.5F));
        return napped.raised(found.height).with<&Surface_state::local_visibility>(napped.local_visibility * lit);
    };
    return fibers.density > 0.0F ? raised() : napped;
}

inline auto material_currying::operator()(const Surface_state held) const -> Surface_state {
    const float dome = 1.0F - held.pores.value;
    const auto filled = load > 0.0F ? shading::imbibed(held.surface, load * (1.0F - pull * held.wear), ior) : held.surface;
    const auto polished = with<&metal_surface_properties::roughness>(filled, held.surface.roughness * (1.0F - burnish * dome));
    return held.with<&Surface_state::surface>(hazed(polished, haze, haze_spread));
}

// --- [WEAR]

inline auto material_scuffing::operator()(const Surface_state held) const -> Surface_state {
    const auto torn = [&] {
        const Surface_location at = held.stock;
        const Dual<2> loaded = rough(at, patch_wavelength * patch, brownian, branch(seed, 0U)) + bending * held.wear + crests * (1.0F - held.pores.without_unresolved_variance());
        const Dual<2> gone = patches(loaded, share, fraying);
        const auto frayed = [&] {
            const Strand_sample bundles = fibers.sampled<4U * material_strand_visits>(straight_guide(at, 0.0F, held.period));
            const float3 color(corium);
            const auto fiber = with<&metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz, &metal_surface_properties::fuzz_lean>(
                dielectric_surface(color, 1.0F), 1.0F, float4(metal::sqrt(color), fuzz), held.surface.fuzz_lean);
            const float lit = metal::mix(1.0F, 0.5F + 0.5F * bundles.coverage(), gone.value);
            return held.replaced(fiber, gone, held.constituent)
                .raised((bundles.height - thickness) * gone)
                .with<&Surface_state::pores, &Surface_state::local_visibility>(mix(held.pores, 1.0F, gone), held.local_visibility * lit);
        };
        return gone.value > 0.0F ? frayed() : held;
    };
    return share > 0.0F ? torn() : held;
}

inline auto material_leather_wear::lost(const Surface_state held) const -> Dual<2> { return abrasion > 0.0F ? min(held.wear + dome(held), 1.0F) * abrasion : Dual<2>(); }

inline auto material_leather_wear::operator()(const Surface_state held, const Dual<2>) const -> Surface_state {
    const float gone = metal::min(bending * held.wear + rubbing * dome(held).value, 1.0F);
    return gone > 0.0F ? redyed(held, [&](const Band_spectrum dye) { return dye * (1.0F - gone); }) : held;
}

#endif
