#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "skin.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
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
    float lag PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Distance the group stands behind its place along the spine, as the fine hairs of a goat do behind its coarse ones") USUAL(0.0F, 0.0003F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a hair from its place in the group, over the distance to the next");
    float bald PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the regions of the body that grow none");
    float thinning PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Border over which hairs thin out toward such a region, over the deviation between regions") USUAL(0.2F, 1.0F);
    float closed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hairs that left no open mouth");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Median radius of a mouth") USUAL(0.00002F, 0.001F);
    float radius_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the logarithm of that radius");
    float slant PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Length a mouth gains along the spine over its width, as hairs leave the skin at an angle");
    float depth PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Depth of the middle of a mouth over its radius") USUAL(0.4F, 5.0F);
    float lid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a mouth the skin behind it covers, leaving a crescent");
    float nodule PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the raised skin around a mouth, which turns creases aside, 0 for none");
    float rise PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Height of that skin over its radius");
    float oval PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Length that skin gains along the spine over its width");
    float lean PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Distance of the mouth from the middle of it, over its radius, along the spine");
    float stain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the raised skin loses against the field");
    material_regions regions MEANING("Size of a mouth and the skin around it on the belly and the neck");
} material_follicles;

typedef struct SUBJECT(color) material_corium {
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the grain layer that lies over it, 0 for a hide no wear bares") USUAL(0.0001F, 0.0005F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of that thickness between places, over it, which frays the border of a worn one") USUAL(0.1F, 0.4F);
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between places where it is thick and where it is thin") USUAL(0.002F, 0.03F);
    packed_float3 color COLOR("Color of its fiber before any dye, linear Rec.709");
    float fuzz PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the bared fiber that stands in a fine fuzz") USUAL(0.0F, 0.6F);
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one");
} material_corium;

typedef struct ROLE(substance, 0.1F) SUBJECT(relief) material_hide {
    material_constituent body MEANING("Tanned fiber before any dye");
    material_anatomy anatomy MEANING("Cut of the animal the piece came from");
    material_grain_pattern grain MEANING("Creases the skin grew with");
    material_creases folds MEANING("Creases bending, milling and the animal's own movement left");
    material_creases veins MEANING("Vessels that show through the grain, ridges at a steepness below 0");
    material_follicles follicles MEANING("Coarse hairs, then fine ones, which join their groups where both stand in the same rows")[material_follicle_kinds];
    material_strands scars MEANING("Healed cuts, where no grain grew back");
    material_corium corium MEANING("Fiber under the grain, which any wear past it shows");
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
        return Crease_relief{held.depth + depth * left + skin.at.hidden(mean.y * gain.value * gain.value, seen.value), max(held.edge, found.edge), 1.0F - left * (1.0F - exposed)};
    });
}

// --- [FOLLICLES]

static inline auto sample_follicles(const material_follicles& set, const Skin_place& skin, const Follicle_relief before, const uint seed, const uint kind) -> Follicle_relief {
    constexpr float largest = 3.0F;
    constexpr float faded = 2.5F;
    const auto thinned = [&] {
        const Dual<2> grown = rough<3U>(skin.at, patch_wavelength * skin.body.region, skin.body.softness, branch(seed, 1U)).without_unresolved_variance();
        return smoothstep(0.0F, metal::max(set.thinning, FLT_EPSILON), grown - normal_quantile(set.bald));
    };
    const Dual<2> living = (set.bald >= 1.0F ? Dual<2>() : set.bald > 0.0F ? thinned() : Dual<2>(1.0F)) * set.regions(skin);
    const float count = float(set.members);
    const float2 stretch = 1.0F + float2(set.slant, set.oval);
    const float2 cell(set.groups.pitch.x / set.groups.parts(skin.width.value), set.groups.pitch.y * skin.width.value);
    const float seen = living.value > 0.0F ? frequency_clamp(skin.pixel.value / metal::min(cell.x, cell.y)) : 0.0F;
    const auto grown = [&](const Follicle_relief held, const Dual_vector<2, 2> place, const Dual<2> size) -> Follicle_relief {
        const Dual<2> radius = size * set.radius;
        const Dual<2> nodule = size * set.nodule;
        const auto opened = [&] {
            const Dual<2> along = (place[0] + nodule * set.lean) / (radius * stretch.x);
            const Dual<2> across = place[1] / radius;
            const Disc_moments mouth = disc_moments(along, across);
            const Dual<2> bare = (1.0F - held.openness) * (set.lid > 0.0F ? 1.0F - disc_moments(along - 2.0F * (1.0F - set.lid), across).covered() : Dual<2>(1.0F));
            return with<&Follicle_relief::sunk, &Follicle_relief::openness>(held, held.sunk + mouth.bowl() * bare * (radius * set.depth), held.openness + mouth.covered() * bare);
        };
        const Follicle_relief open = radius.value > 0.0F ? opened() : held;
        const auto swollen = [&] {
            const Dual<2> mounded = mound<2>(length(place[0] / stretch.y, place[1]), nodule, skin.pixel);
            const Dual<2> spared = mounded.without_unresolved_variance();
            return with<&Follicle_relief::along, &Follicle_relief::across, &Follicle_relief::height, &Follicle_relief::raised>(
                open, held.along - place[0] * spared, held.across - place[1] * spared, held.height + mounded * nodule * set.rise, max(held.raised, spared * set.stain));
        };
        return nodule.value > 0.0F ? swollen() : open;
    };
    const auto stood = [&] {
        const float ring = 0.5F / metal::sin(M_PI_F / metal::max(count, 2.0F)) * float(set.members > 1U);
        const float gathered = set.spacing * (metal::mix(0.5F * (count - 1.0F) * (1.0F + metal::abs(set.arch)), ring, set.gathering) + M_SQRT1_2_F * set.scatter) + metal::abs(set.lag);
        const float extent = metal::max(set.radius * stretch.x + set.lean * set.nodule, faded * set.nodule * stretch.y);
        const float reach = living.value * lognormal(set.radius_spread, largest) * extent + skin.pixel.value;
        const auto groups = set.groups.around(skin, seed);
        return fold(Steps<row_neighbors * material_follicle_members>(row_neighbors * set.members), Follicle_relief{skin.along, skin.across}, [&](const uint index, const Follicle_relief held) {
            const Row_member group = groups[index / set.members];
            const float2 way = group.offset * float2(1.0F, 0.5F * (skin.width.value + group.width));
            const auto met = [&] {
                const uint member = index % set.members;
                const float4 own = unit_draws(pcg(group.words + 1U + member + kind * material_follicle_members));
                const float rank = float(member) - 0.5F * (count - 1.0F);
                const float2 ringed = bearing(math_tau * (unit_draws(group.words).z + float(member) / count)) * ring;
                const float2 center = float2(set.lag, 0.0F) + set.spacing * (metal::mix(float2(-set.arch * metal::abs(rank), rank), ringed, set.gathering) + set.scatter * (own.xy - 0.5F));
                return own.w >= set.closed && metal::distance(way, center) < reach
                           ? grown(held, group.apart(skin) - center, living * lognormal(set.radius_spread, metal::min(normal_quantile(own.z), largest)))
                           : held;
            };
            return metal::length(way) < gathered + reach ? met() : held;
        });
    };
    const Follicle_relief near = seen > 0.0F ? stood() : Follicle_relief{skin.along, skin.across};
    const float2 radii = living.value * float2(set.radius, set.nodule);
    const float crowd = M_PI_F * metal::exp(set.radius_spread * set.radius_spread) * count * (1.0F - set.closed) / (cell.x * cell.y);
    const float2 covered = metal::min(crowd * radii * radii * stretch, 1.0F);
    const float2 steep = covered * (1.0F + 1.0F / (stretch * stretch)) * float2(set.depth * set.depth, 0.5F * set.rise * set.rise);
    const float mouths = covered.x * (1.0F - set.lid);
    const auto averaged = [&](const Dual<2> close, const float mean) { return mix(Dual<2>(mean), close, seen); };
    const Dual<2> clear = 1.0F - before.openness;
    return {
        before.along + (near.along - skin.along) * seen,
        before.across + (near.across - skin.across) * seen,
        before.height + averaged(near.height, covered.y * set.rise * radii.y) + skin.at.hidden(steep.y, seen),
        before.sunk + (averaged(near.sunk, 0.5F * mouths * set.depth * radii.x) + skin.at.hidden(steep.x, seen)) * clear,
        before.openness + averaged(near.openness, mouths) * clear,
        max(before.raised, averaged(near.raised, covered.y * set.stain))
    };
}

// --- [HIDE]

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    const Skin_place skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Follicle_relief hairs = fold(Steps<material_follicle_kinds>(), Follicle_relief{skin.along, skin.across}, [&](const uint kind, const Follicle_relief before) {
        return follicles[kind].members > 0U && follicles[kind].groups.laid() ? sample_follicles(follicles[kind], skin, before, branch(seed, 1U), kind) : before;
    });
    const Skin_place turned = skin.drawn(hairs.along, hairs.across);
    const Crease_relief cells = grain.formed() ? sample_grain_pattern(grain, turned) : Crease_relief{};
    const Crease_relief bent = folds.formed() ? sample_creases(folds, turned) : Crease_relief{};
    const Crease_relief vessels = veins.formed() ? sample_creases(veins, skin) : Crease_relief{};
    const Strand_sample healed = scars.sampled<4U * material_strand_visits>(Strand_guide{skin.along, skin.across, false, 1.0F, skin.at.tile()});
    const Dual<2> creased = max(bent.openness, cells.openness);
    const Dual<2> mouths = mix(1.0F - plating, 1.0F, creased);
    const Dual<2> clear = 1.0F - healed.area();
    const Dual<2> open = max(creased, hairs.openness * mouths) * clear;
    const Dual<2> sunk = hairs.sunk * mouths + (bent.depth + cells.depth) * (1.0F - hairs.raised);
    const auto surface =
        with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(body.surface(held.surface), metal::mix(body.roughness, 1.0F, matting * open.value), diffuse_roughness);
    const Surface_state grown =
        held.raised((hairs.height - sunk - vessels.depth) * clear + healed.height)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::wear, &Surface_state::edge, &Surface_state::local_visibility>(surface,
                mix(1.0F - uptake, 1.0F, open),
                safe_div(sunk, open),
                (max(folds.strain * bent.openness, grain.strain * cells.openness) * clear).value,
                max(cells.edge, bent.edge),
                held.local_visibility * (1.0F - hairs.raised.value * clear.value));
    const Dual<2> worn = held.surroundings.worn;
    const auto bared = [&] {
        const Dual<2> layer = (1.0F + rough(held.stock, corium.reach, brownian, branch(seed, 3U)) * corium.spread) * corium.depth;
        const Dual<2> gone = positive_share(worn - layer);
        const Strand_sample bundles = corium.fibers.sampled<4U * material_strand_visits>(straight_guide(held.stock, 0.0F, held.period));
        const float3 color(corium.color);
        const auto fiber = with<&metal_surface_properties::diffuse_roughness, &metal_surface_properties::fuzz>(dielectric_surface(color, 1.0F), 1.0F, float4(metal::sqrt(color), corium.fuzz));
        return grown.replaced(fiber, gone, grown.constituent)
            .raised(bundles.height * gone)
            .with<&Surface_state::pores, &Surface_state::wear, &Surface_state::local_visibility>(
                mix(grown.pores, 1.0F, gone), grown.wear * (1.0F - gone.value), grown.local_visibility * metal::mix(1.0F, 0.5F + 0.5F * bundles.coverage(), gone.value));
    };
    return corium.depth > 0.0F && worn.value > 0.0F ? bared() : grown;
}

// --- [FINISHING]

inline auto material_buffing::operator()(const Surface_state held) const -> Surface_state {
    const float kept = 1.0F - sanding;
    const Surface_state napped = nap(
        held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::wear>(held.height * kept, held.coat * kept, mix(held.pores, 1.0F, sanding), held.wear * kept));
    const auto raised = [&] {
        constexpr float returning = 1.0F;
        const Strand_guide laid = straight_guide(held.stock, nap.direction, held.period);
        const float2 toward = nap.closing(held.period.on(held.stock)).lying({held.stock}).lean * rotation(nap.direction);
        const auto swung = with<&material_strands::orientation, &material_strands::repeat>(
            fibers, fibers.orientation + (metal::any(toward != 0.0F) ? metal::precise::atan2(toward.y, toward.x) : 0.0F), fibers.repeat > 0.0F ? fibers.repeat : returning);
        const Strand_sample found =
            swung.sampled<4U * material_strand_visits>(matting * nap.clump > 0.0F ? laid.steered(undulation(held.stock, float3(nap.clump), branch(nap.seed, 3U)) * matting) : laid);
        const float lit = 1.0F - gap * (1.0F - found.coverage() * (found.order > 0.0F ? found.order : 0.5F));
        return napped.raised(found.height).with<&Surface_state::local_visibility>(napped.local_visibility * lit);
    };
    return fibers.density > 0.0F ? raised() : napped;
}

#endif
