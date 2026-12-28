#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/nap.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/primitives.h"
#include "skin.h"

#ifdef __METAL_VERSION__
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
    uint32_t seed SEED("Draw of the cells");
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
    uint32_t seed SEED("Draw of the hide");
    STAGE
} material_hide;

typedef struct ROLE(finish, 0.05F) SUBJECT(light) material_buffing {
    material_nap nap MEANING("How the raised fibers lie");
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one, each lying as the nap does at its place");
    float matting PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance bundles stray from the lie of the nap over one clump") USUAL(0.0F, 0.0003F);
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost between bundles and on the ones that lie lowest");
    float sheen PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the fibers send back at a grazing look, over what loose ones of their color would") USUAL(0.3F, 1.0F);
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

[[gnu::always_inline]] static inline auto sample_grain_pattern(const material_grain_pattern& grain, const Skin_place& skin) -> Crease_relief {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Crease_relief {
        const float2 joined = metal::max(float2(grain.joined), 1.0F);
        const bool lengthwise = joined.x >= joined.y;
        const float2 moments = crease_moments(grain.fullness);
        const auto patched = [&]() __attribute__((always_inline)) {
            return rough<3U>(skin.at, patch_wavelength * grain.patch, brownian, branch(grain.seed, material_grain_pattern_sets)).without_unresolved_variance() * grain.patching;
        };
        const Dual<2> loosened = grain.regions(skin) * (grain.patch * grain.patching > 0.0F ? exp(patched()) : Dual<2>(1.0F));
        return fold(Steps<material_grain_pattern_sets>(grain.sets), Crease_relief{}, [&](const uint order, const Crease_relief held) __attribute__((always_inline)) {
            const float scale = metal::powr(grain.ratio, float(order));
            const float2 pitch = scale * float2(grain.rows.pitch);
            const float narrow = metal::min(pitch.x, pitch.y);
            const float reach = 0.5F * grain.width * narrow;
            const float steep = grain.steepness * metal::powr(grain.persistence, float(order));
            const float peak = steep * reach;
            const uint seed = branch(grain.seed, order);
            const Dual<2> gain = powr(loosened, 1.0F + float(order));
            const Dual<2> seen = frequency_clamp(skin.pixel / narrow);
            const auto parted = [&]() __attribute__((always_inline)) -> Crease_relief {
                const auto bowed = [&](const Dual<2>& place, const uint axis) { return place + undulation(skin.at, float3(1.5F * narrow), branch(seed, 2U + axis)) * (grain.bend * narrow); };
                const Skin_place bent = grain.bend > 0.0F ? skin.drawn(bowed(skin.along, 0U), bowed(skin.across, 1U)) : skin;
                const auto members = grain.rows.around(bent, seed, scale, grain.turn + grain.crossing * float(order));
                const auto run = [&](const Row_member own) {
                    const float2 lines(float(own.site.y), metal::floor(float(own.site.x) + grain.rows.stagger * float(own.site.y)));
                    const float2 runs = lengthwise ? (lines / joined).yx : lines / joined;
                    const int beside = int(metal::floor(runs.x));
                    return int2(beside, int(metal::floor(runs.y + unit_draws(int2(beside, 0), seed).x)));
                };
                const auto levels = collected<row_neighbors>([&](const uint index) __attribute__((always_inline)) { return length_squared(members[index].apart(bent)); });
                const uint home = least_of(levels);
                const float2 center = members[home].apart(bent).value();
                const int2 own = run(members[home]);
                const Row_borders borders = unrolled<0, int(row_neighbors)>(Row_borders::of(grain.rounding), [&](const int index, const Row_borders before) {
                    const int2 next = run(members[uint(index)]);
                    const auto opened = [&] {
                        const float draw = unit_draws(pcg(uint4(as_type<uint2>(next + own), seed, 1U))).x;
                        const Dual<2> distance = safe_div(levels[uint(index)] - levels[home], 2.0F * metal::distance(center, members[uint(index)].apart(bent).value()));
                        return before.met(max(distance, FLT_EPSILON * narrow), lognormal(grain.spread, normal_quantile(draw)));
                    };
                    return metal::any(next != own) ? opened() : before;
                });
                const auto bordered = [&]() __attribute__((always_inline)) -> Crease_relief {
                    const Dual<2> away = borders.away();
                    const Dual<2> depth = borders.weight();
                    const Dual<2> breadth = length(Dual<2>(reach), 0.5F * skin.pixel);
                    const Dual<2> profile = (reach / breadth) * crease_profile(away, breadth, grain.fullness, 0.0F);
                    return {profile * depth, -away, profile * min(depth, 1.0F)};
                };
                return metal::isfinite(borders.least) ? bordered() : Crease_relief{};
            };
            const auto averaged = [&] {
                const float crowd = metal::dot(1.0F / joined, 1.0F / (pitch * float2(1.0F, skin.width.value)));
                return float2(-expm1(-crowd * reach * moments.x), crowd * peak * peak * moments.y / reach);
            };
            const Crease_relief found = seen.value > 0.0F ? parted() : Crease_relief{};
            const float2 mean = seen.value < 1.0F ? averaged() : float2(0.0F);
            const Dual<2> left = 1.0F - held.openness;
            const Dual<2> fleck = grain_deviation(skin.at, metal::sqrt(narrow * reach), seen.value, mean.x, branch(seed, 4U)) * metal::sqrt(mean.x * (1.0F - mean.x));
            const Dual<2> depth = max(mix(Dual<2>(mean.x), found.depth, seen) + fleck, 0.0F) * gain * peak;
            const Dual<2> exposed = saturate(mix(Dual<2>(mean.x), found.openness, seen) + fleck) * Crease_relief::opening(gain * steep);
            return Crease_relief{held.depth + depth * left + skin.at.unresolved_slopes(mean.y * gain.value * gain.value, seen.value), max(held.edge, found.edge), 1.0F - left * (1.0F - exposed)};
        });
    });
}

// --- [FOLLICLES]

[[gnu::always_inline]] static inline auto sample_follicles(const material_follicles& set, const Skin_place& skin, const Follicle_relief before, const uint seed, const uint kind) -> Follicle_relief {
    return by_reference<true>([&]() __attribute__((always_inline)) -> Follicle_relief {
        constexpr float largest = 3.0F;
        constexpr float faded = 2.5F;
        const auto thinned = [&]() __attribute__((always_inline)) {
            const Dual<2> grown = rough<3U>(skin.at, patch_wavelength * skin.body.region, skin.body.softness, branch(seed, 1U)).without_unresolved_variance();
            return smoothstep(0.0F, metal::max(set.thinning, FLT_EPSILON), grown - normal_quantile(set.bald));
        };
        const Dual<2> living = (set.bald >= 1.0F ? Dual<2>() : set.bald > 0.0F ? thinned() : Dual<2>(1.0F)) * set.regions(skin);
        const float count = float(set.members);
        const float2 stretch = 1.0F + float2(set.slant, set.oval);
        const float2 cell(set.groups.pitch.x / set.groups.parts(skin.width.value), set.groups.pitch.y * skin.width.value);
        const float seen = living.value > 0.0F ? frequency_clamp(skin.pixel.value / metal::min(cell.x, cell.y)) : 0.0F;
        const auto grown = [&](const Follicle_relief held, const Dual_vector<2, 2> place, const Dual<2> size) __attribute__((always_inline)) -> Follicle_relief {
            const Dual<2> radius = size * set.radius;
            const Dual<2> nodule = size * set.nodule;
            const auto opened = [&]() __attribute__((always_inline)) {
                const Dual<2> along = (place[0] + nodule * set.lean) / (radius * stretch.x);
                const Dual<2> across = place[1] / radius;
                const Disc_moments mouth = disc_moments(along, across);
                const Dual<2> bare = (1.0F - held.openness) * (set.lid > 0.0F ? 1.0F - disc_moments(along - 2.0F * (1.0F - set.lid), across).covered() : Dual<2>(1.0F));
                return with<&Follicle_relief::sunk, &Follicle_relief::openness>(held, held.sunk + mouth.bowl() * bare * (radius * set.depth), held.openness + mouth.covered() * bare);
            };
            const Follicle_relief open = radius.value > 0.0F ? opened() : held;
            const auto swollen = [&]() __attribute__((always_inline)) {
                const Dual<2> mounded = mound<2>(length(place[0] / stretch.y, place[1]), nodule, skin.pixel);
                const Dual<2> spared = mounded.without_unresolved_variance();
                return with<&Follicle_relief::along, &Follicle_relief::across, &Follicle_relief::height, &Follicle_relief::raised>(
                    open, held.along - place[0] * spared, held.across - place[1] * spared, held.height + mounded * nodule * set.rise, max(held.raised, spared * set.stain));
            };
            return nodule.value > 0.0F ? swollen() : open;
        };
        const auto stood = [&]() __attribute__((always_inline)) {
            const float ring = 0.5F / metal::sin(M_PI_F / metal::max(count, 2.0F)) * float(set.members > 1U);
            const float gathered = set.spacing * (metal::mix(0.5F * (count - 1.0F) * (1.0F + metal::abs(set.arch)), ring, set.gathering) + M_SQRT1_2_F * set.scatter) + metal::abs(set.lag);
            const float extent = metal::max(set.radius * stretch.x + set.lean * set.nodule, faded * set.nodule * stretch.y);
            const float reach = living.value * lognormal(set.radius_spread, largest) * extent + skin.pixel.value;
            const auto groups = set.groups.around(skin, seed);
            return fold(Steps<row_neighbors * material_follicle_members>(row_neighbors * set.members), before, [&](const uint index, const Follicle_relief held) __attribute__((always_inline)) {
                const Row_member group = groups[index / set.members];
                const auto place = group.apart(skin);
                const float2 way = place.value();
                const auto met = [&]() __attribute__((always_inline)) {
                    const uint member = index % set.members;
                    const float4 own = unit_draws(pcg(group.words + 1U + member + kind * material_follicle_members));
                    const float rank = float(member) - 0.5F * (count - 1.0F);
                    const float2 ringed = bearing(math_tau * (unit_draws(group.words).z + float(member) / count)) * ring;
                    const float2 center = float2(set.lag, 0.0F) + set.spacing * (metal::mix(float2(-set.arch * metal::abs(rank), rank), ringed, set.gathering) + set.scatter * (own.xy - 0.5F));
                    return own.w >= set.closed && metal::distance(way, center) < reach ? grown(held, place - center, living * lognormal(set.radius_spread, metal::min(normal_quantile(own.z), largest)))
                                                                                       : held;
                };
                return metal::length(way) < gathered + reach ? met() : held;
            });
        };
        const Follicle_relief near = seen > 0.0F ? stood() : before;
        const float2 radii = living.value * float2(set.radius, set.nodule);
        const float crowd = M_PI_F * metal::exp(set.radius_spread * set.radius_spread) * count * (1.0F - set.closed) / (cell.x * cell.y);
        const float2 covered = metal::min(crowd * radii * radii * stretch, 1.0F);
        const float2 steep = covered * (1.0F + 1.0F / (stretch * stretch)) * float2(set.depth * set.depth, 0.5F * set.rise * set.rise);
        const Dual<2> draw = grain_deviation(skin.at, radii.x * metal::sqrt(M_PI_F * stretch.x), 0.0F, covered.x, branch(seed, kind + 2U));
        const Dual<2> mouths = saturate(covered.x + draw * metal::sqrt(covered.x * (1.0F - covered.x))) * (1.0F - set.lid) * (1.0F - before.openness);
        const auto added = [&](const auto part, const Dual<2> mean) { return mix(before.*part + mean, near.*part, seen, 1.0F); };
        return {
            added(&Follicle_relief::along, 0.0F),
            added(&Follicle_relief::across, 0.0F),
            added(&Follicle_relief::height, covered.y * set.rise * radii.y) + skin.at.unresolved_slopes(steep.y, seen),
            added(&Follicle_relief::sunk, 0.5F * set.depth * radii.x * mouths) + skin.at.unresolved_slopes(steep.x * (1.0F - before.openness.value), seen),
            added(&Follicle_relief::openness, mouths),
            added(&Follicle_relief::raised, max(covered.y * set.stain - before.raised, 0.0F))
        };
    });
}

// --- [HIDE]

[[gnu::always_inline]] inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    const Skin_place skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Follicle_relief hairs = fold(Steps<material_follicle_kinds>(), Follicle_relief{skin.along, skin.across}, [&](const uint kind, const Follicle_relief before) __attribute__((always_inline)) {
        return follicles[kind].members > 0U && follicles[kind].groups.laid() ? sample_follicles(follicles[kind], skin, before, branch(seed, 1U), kind) : before;
    });
    const Skin_place turned = skin.drawn(hairs.along, hairs.across);
    const Crease_relief cells = grain.formed() ? sample_grain_pattern(grain, turned) : Crease_relief{};
    const Crease_relief bent = folds.formed() ? sample_creases(folds, turned) : Crease_relief{};
    const Crease_relief vessels = veins.formed() ? sample_creases(veins, skin) : Crease_relief{};

    struct Scar {
        Dual<2> height;
        Dual<2> area;
    };

    const auto scar = [&]() __attribute__((noinline)) -> Scar {
        const Strand_sample found = scars.sampled<4U * material_strand_visits>(Strand_guide{skin.along, skin.across, false, 1.0F, skin.at.tile()});
        return {found.height, found.area()};
    };
    const Scar healed = scar();
    const Dual<2> creased = max(bent.openness, cells.openness);
    const Dual<2> mouths = mix(1.0F - plating, 1.0F, creased);
    const Dual<2> clear = 1.0F - healed.area;
    const Dual<2> open = max(creased, hairs.openness * mouths) * clear;
    const Dual<2> sunk = hairs.sunk * mouths + (bent.depth + cells.depth) * (1.0F - hairs.raised);
    const auto surface = with<&shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness>(
        body.surface(held.surface), metal::mix(body.roughness, 1.0F, matting * open.value), diffuse_roughness);
    const Surface_state grown =
        held.raised((hairs.height - sunk - vessels.depth) * clear + healed.height)
            .with<&Surface_state::surface, &Surface_state::pores, &Surface_state::pore_depth, &Surface_state::wear, &Surface_state::edge, &Surface_state::local_visibility>(surface,
                mix(1.0F - uptake, 1.0F, open),
                safe_div(sunk, open),
                (max(folds.strain * bent.openness, grain.strain * cells.openness) * clear).value,
                max(cells.edge, bent.edge),
                held.local_visibility * (1.0F - hairs.raised.value * clear.value));
    return corium.beneath(grown, branch(seed, 3U));
}

// --- [FINISHING]

[[gnu::always_inline]] inline auto material_buffing::operator()(const Surface_state held) const -> Surface_state {
    const float kept = 1.0F - sanding;
    const Nap_tuft tuft = nap.closing(held.stock.tile(), held.period.stretch).tufted(Nap_ground::over(held, held.stock));
    const Surface_state napped = nap.raised(
        held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::wear>(held.height * kept, held.coat * kept, mix(held.pores, 1.0F, sanding), held.wear * kept),
        tuft);
    const Surface_state sleek = napped.with<&Surface_state::surface>(with<&shading_surface_properties::fuzz>(napped.surface, napped.surface.fuzz * float4(float3(sheen), 1.0F)));
    const auto raised = [&]() __attribute__((always_inline)) {
        const auto frame = rotation(nap.direction);
        const Strand_guide laid = straight_guide(held.stock, frame, held.period);
        const Strand_guide tangled = matting * nap.clump > 0.0F ? laid.steered(undulation(held.stock, float3(nap.clump), branch(nap.seed, 3U)) * matting) : laid;
        const Strand_sample found = fibers.sampled<4U * material_strand_visits>(tangled, Strand_texture{}, tuft.lie.course(frame));
        const float lit = 1.0F - gap * (1.0F - found.coverage() * (found.order > 0.0F ? found.order : 0.5F));
        return sleek.raised(found.height).with<&Surface_state::local_visibility>(sleek.local_visibility * lit);
    };
    return fibers.density > 0.0F ? raised() : sleek;
}

#endif
