#pragma once

#include "anatomy.h"
#include "creases.h"
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/nap.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "rows.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_follicle_kinds = 2, material_follicle_members = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_follicles {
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

typedef struct ROLE(finish, 0.05F) material_buffing {
    material_nap nap MEANING("How the raised fibers lie");
    material_strands fibers MEANING("Bundles of fiber thick enough to see one by one");
    float matting PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance bundles stray from the lie of the nap over one clump") USUAL(0.0F, 0.0003F);
    float gap PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light lost between bundles and on the ones that lie lowest");
    float sanding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the grain ground away before the fibers rise, all of it on a split");
#ifdef __METAL_VERSION__
    auto brushed(const Surface_state held) const -> Surface_state;
#endif
    STAGE
} material_buffing;

typedef struct ROLE(substance, 0.1F) material_hide {
    material_constituent body MEANING("Tanned fiber before any dye");
    material_anatomy anatomy MEANING("Where on the animal the piece was cut");
    material_grain_pattern grain MEANING("Creases the skin grew with");
    material_creases folds MEANING("Creases bending, milling and the animal's own movement left");
    material_regions folding MEANING("Depth of those folds on the belly and the neck");
    material_creases veins MEANING("Vessels that show through the grain, ridges at a steepness below 0");
    material_regions veining MEANING("How far they show on the belly and the neck");
    material_follicles follicles MEANING("Coarse hairs, then fine ones")[material_follicle_kinds];
    material_strands scars MEANING("Healed cuts, where no grain grew back");
    material_dye drum MEANING("Dye the hide takes through the grain before buffing");
    material_buffing buffing;
    float uptake PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of open creases and follicles above that of the domes");
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss creases and follicles lose against the domes");
    float milling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Undyed fiber creases bare where milling opened them after the drum dye") USUAL(0.0F, 0.2F);
    float diffuse_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the body's falloff, as open fiber turns light back") USUAL(0.2F, 1.0F);
    uint32_t seed MEANING("Draw of the hide");
#ifdef __METAL_VERSION__
    template <typename Finish>
    auto over(const Surface_state held, const Finish finish) const -> Surface_state;
#endif
    STAGE
} material_hide;

#ifdef __METAL_VERSION__

struct Follicle_relief {
    Dual<2> along;
    Dual<2> across;
    Dual<2> height = 0.0F;
    Dual<2> openness = 0.0F;
    Dual<2> raised = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FOLLICLES]

static inline auto sample_follicles(const material_follicles& set, const Skin_place& skin, const Follicle_relief before, const uint seed) -> Follicle_relief {
    const auto thinned = [&] { return smoothstep(0.0F, metal::max(set.thinning, FLT_EPSILON), skin.region - normal_quantile(set.bald)); };
    const Dual<2> living = (set.bald >= 1.0F ? Dual<2>() : set.bald > 0.0F ? thinned() : Dual<2>(1.0F)) * set.regions(skin);
    const float2 radii(set.radius, set.nodule);
    const float2 stretch = 1.0F + float2(set.slant, set.oval);
    const auto visibility = [&](const Dual<2> extent) { return extent.value > 0.5F * skin.pixel.value ? frequency_clamp(0.5F * skin.pixel / extent) : Dual<2>(); };
    const Dual<2> pores = visibility(living * (radii.x * stretch.x));
    const Dual<2> nodules = visibility(living * (radii.y * stretch.y));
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
                    return {held.along, held.across, held.height - hole * (set.depth * radius), max(held.openness, hole + area), held.raised};
                };
                const Follicle_relief open = radius.value > 0.0F ? opened() : held;
                const auto swollen = [&] {
                    const Dual<2> within = (1.0F - exp(-squared(2.0F * group.edge / nodule))) * raised;
                    const Dual<2> mounded = mound(x, nodule, stretch.y) * within;
                    const Dual<2> spared = exp(-(squared(x / nodule) + squared(y / nodule))) * within;
                    return Follicle_relief{held.along - x * spared, held.across - y * spared, open.height + mounded * (set.rise * nodule), open.openness, max(held.raised, mounded * set.stain)};
                };
                return raised.value > 0.0F ? swollen() : open;
            };
            return own.w >= set.closed && metal::max(radius.value, nodule.value) > 0.0F ? grown() : held;
        });
    };
    const Follicle_relief found = living.value > 0.0F && metal::max3(groups.value, pores.value, nodules.value) > 0.0F ? stood() : before;
    const float area = M_PI_F * metal::exp(set.radius_spread * set.radius_spread);
    const Dual<2> crowd = count * (1.0F - set.closed) * area * squared(living) / (pitch * width);
    const float2 covered = metal::min(crowd.value * radii * radii * stretch, 1.0F);
    const float2 unresolved = covered * (1.0F - float2(pores.value * pores.value, nodules.value * nodules.value));
    const Dual<2> mouths = min(crowd * (radii.x * radii.x * stretch.x), 1.0F) * (1.0F - set.lid) * (1.0F - pores) * (1.0F - groups);
    return with<&Follicle_relief::height, &Follicle_relief::openness>(
        found, found.height + skin.at.hidden(metal::dot(unresolved, float2(set.depth * set.depth, set.rise * set.rise))), mix(found.openness, 1.0F, mouths));
}

// --- [BUFFING]

inline auto material_buffing::brushed(const Surface_state held) const -> Surface_state {
    const Surface_state napped = nap(held);
    const auto raised = [&] {
        const Strand_guide lie = straight_guide(held.stock, nap.direction);
        const Strand_sample found =
            fibers.sampled<4U * material_strand_visits>(matting * nap.clump > 0.0F ? lie.steered(undulation(held.stock, float3(nap.clump), branch(nap.seed, 3U)) * matting) : lie);
        const float lit = 1.0F - gap * (1.0F - found.coverage() * (found.order > 0.0F ? found.order : 0.5F));
        return napped.raised(found.height).with<&Surface_state::surface, &Surface_state::local_visibility>(napped.surface, napped.local_visibility * lit);
    };
    return fibers.density > 0.0F ? raised() : napped;
}

inline auto material_buffing::operator()(const Surface_state held) const -> Surface_state {
    const float kept = 1.0F - sanding;
    return brushed(
        held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::wear>(held.height * kept, held.coat * kept, mix(held.pores, 1.0F, sanding), held.wear * kept));
}

// --- [HIDE]

template <typename Finish>
inline auto material_hide::over(const Surface_state held, const Finish finish) const -> Surface_state {
    const Skin_place skin = anatomy.mapped(held.stock, branch(seed, 0U));
    const Follicle_relief hairs = fold(Steps<material_follicle_kinds>(), Follicle_relief{skin.along, skin.across}, [&](const uint kind, const Follicle_relief before) {
        return follicles[kind].members > 0U && follicles[kind].groups.laid() ? sample_follicles(follicles[kind], skin, before, branch(seed, 1U + kind)) : before;
    });
    const Surface_location drawn = skin_location(hairs.along, hairs.across, skin.at);
    const Crease_relief cells = grain.formed() ? sample_grain_pattern(grain, skin, drawn) : Crease_relief{};
    const Crease_relief bent = folds.formed() ? sample_creases(folds, drawn) : Crease_relief{};
    const Crease_relief vessels = veins.formed() ? sample_creases(veins, skin.at) : Crease_relief{};
    const Dual<2> deepened = folding(skin);
    const Strand_sample healed = scars.sampled<4U * material_strand_visits>(Strand_guide{skin.along, skin.across, false});
    const Dual<2> clear = 1.0F - healed.area();
    const Dual<2> left = clear * (1.0F - buffing.sanding);
    const Dual<2> folded = bent.openness * min(deepened, 1.0F);
    const Dual<2> creased = max(folded, cells.openness) * clear;
    const Dual<2> exposed = max(creased, hairs.openness * clear);
    const Dual<2> open = exposed * (1.0F - buffing.sanding);
    const Dual<2> wear = max(folds.strain * folded, grain.strain * cells.openness) * left;
    const auto crust = body.surface(held.surface);
    const Surface_state stock = held.with<&Surface_state::stock, &Surface_state::surface, &Surface_state::pores>(skin.at, crust, mix(1.0F - uptake, 1.0F, exposed));
    const auto surface = with<&metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(
        phase_mixed(drum(stock).surface, crust, milling * creased.value), metal::mix(body.roughness, 1.0F, matting * open.value), diffuse_roughness);
    const Dual<2> sunk = (bent.depth * deepened + cells.depth) * (1.0F - hairs.raised);
    const Surface_state shaped = held.raised(body.relief + (hairs.height - sunk) * left - vessels.depth * veining(skin) * clear + healed.height);
    const Surface_state dyed = shaped.with<&Surface_state::surface, &Surface_state::pores, &Surface_state::wear, &Surface_state::edge, &Surface_state::local_visibility>(
        surface, mix(1.0F - uptake, 1.0F, max(open, buffing.sanding)), wear.value, max(cells.edge, bent.edge), held.local_visibility * (1.0F - hairs.raised.value * left.value));
    return finish(buffing.brushed(dyed), wear);
}

inline auto material_hide::operator()(const Surface_state held) const -> Surface_state {
    return over(held, [](const Surface_state tanned, const Dual<2>) { return tanned; });
}

#endif
