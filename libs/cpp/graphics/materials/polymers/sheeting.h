#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/folding.h"
#include "graphics/materials/structure/interlacing.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/impressions.h"
#include "graphics/materials/structure/ridges.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(form) material_strip {
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the strip");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it runs in");
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the strip, 0 for a sheet over the whole face") USUAL(0.012F, 0.05F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the strip, 0 for one that runs on");
    float tear PARAMETER(
        parameter_unit_meter, 0.0F, 0.05F, "Deviation of a torn end from a straight cut. Over a scrim of two ways it keeps to one crosswise thread and jumps to another at a lengthwise one")
        USUAL(0.0F, 0.003F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of that end, 1 for smooth bays, 0.4 for ragged ones and 4 for one size alone") USUAL(0.4F, 1.0F);
    float fray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Longest thread of the scrim left standing past a torn end") USUAL(0.0F, 0.006F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance in from a torn end over which the pull that tore it falls to 0.37, the sheet drawn down over its scrim there, 0 for none")
        USUAL(0.0F, 0.002F);
    float paling PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Light that stretched lip scatters over what the sheet does") USUAL(0.0F, 4.0F);
#ifdef __METAL_VERSION__
    auto met(const Surface_location own, const material_interlacing scrim, const uint seed) const -> struct Strip_edge;
#endif
} material_strip;

typedef struct SUBJECT(joints) material_lapping {
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the web a load is wound in, 0 for a sheet without laps") USUAL(0.1F, 0.75F);
    float advance PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance each turn climbs over the one before") USUAL(0.05F, 0.4F);
    float lean PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction a turn runs in");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Farthest an edge lies from its even place") USUAL(0.0F, 0.03F);
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the thick edge a stretched web draws into") USUAL(0.0F, 0.0003F);
    float cling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a lap that lies on the one below with no pocket between, so that light meets no face there") USUAL(0.0F, 0.9F);
#ifdef __METAL_VERSION__
    auto wound(const Surface_location at, const Pattern_period period, const uint seed) const -> struct Lapped_sheet;
#endif
} material_lapping;

ROWS(material_patches);

typedef struct ROLE(finish, 0.1F) SUBJECT(form) material_sheeting {
    material_constituent body MEANING("Plastic, resin or paper of the sheet");
    material_strip strip;
    material_interlacing scrim MEANING("Threads or tapes woven between its skins. Those along a strip stand past its torn ends");
    float print_through PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the height of that weave that shows in the face") USUAL(0.0F, 0.8F);
    material_strands pulls MEANING("Fine ripples along the tension, or the crepe across a paper tape, none at a density of 0");
    material_lapping laps;
    material_folding folding;
    packed_float3 metal REFLECTANCE("Color of the metal evaporated behind the sheet, linear Rec.709");
    float metallizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet that metal covers");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, 0 for none") USUAL(0.00001F, 0.0005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below that the press irons out") USUAL(0.0F, 0.7F);
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the hollows left below that a sheet pressed on them sinks into");
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss the pores of what lies below cost the face");
    material_patches_rows air MEANING("Places it does not touch what it lies on, of any number of kinds. It stands over those of the first, which also part one lap from the next, and later ones are "
                                      "too fine to lift it, as "
                                      "where an adhesive never wetted the face");
    float pressure PARAMETER(parameter_unit_one, -4.0F, 4.0F, "How much harder than usual it was rubbed down, in standard deviations, which closes every kind of them at once") USUAL(-1.0F, 2.0F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the sheet stands over a pocket, reached over the border of those pockets: a pale rim where that is narrow, a dome where it is wide")
        USUAL(0.0F, 0.0005F);
    float drawing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the edges it is drawn tight over and of the hollows it bridges, 0 for a sheet laid without a pull") USUAL(0.0F, 0.1F);
    material_marks grains MEANING("Dust and grit caught beneath it, a depth below 0 standing the sheet up in a tent around each");
    packed_float3 dirt COLOR("Color of the dust its adhesive and laps caught, linear Rec.709");
    float soiling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that dust stops along an edge") USUAL(0.0F, 0.6F);
    float soiled PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from an edge over which it thins out") USUAL(0.0002F, 0.003F);
    uint32_t loose PARAMETER(parameter_unit_one, 0, 1, "Stuck to the surface at 0, a sheet of its own seen from both sides at 1");
    uint32_t behind PARAMETER(parameter_unit_one, 0, 16, "Films lying behind a loose one with air between, as the second skin of a bag, 0 for a single one");
    uint32_t seed SEED("Draw of the sheet");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{strip.width > 0.0F ? Pattern_steps{} : scrim.step()}}; }
#endif
    STAGE
} material_sheeting;

#ifdef __METAL_VERSION__

struct Strip_edge {
    Dual<2> distance MEANING("Meters past its border, below 0 on it");
    Dual<2> pulled MEANING("Pull the sheet keeps here over that at its torn end");
};

struct Lapped_sheet {
    Dual<2> layers = 1.0F;
    Dual<2> ridge = 0.0F;
    Dual<2> edge = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRIPS]

inline auto material_strip::met(const Surface_location own, const material_interlacing scrim, const uint seed) const -> Strip_edge {
    const Dual<2> along = plane_axis(own, float2(1.0F, 0.0F));
    const Dual<2> across = plane_axis(own, float2(0.0F, 1.0F));
    const auto strayed = [&](const Surface_location at) { return rough(at, metal::max(width, tear), hurst, seed) * tear; };
    const auto stepped = [&] {
        const float2 pitch(scrim.ways.first[1].pitch, scrim.ways.first[0].pitch);
        const float middle = (metal::floor(across.value / pitch.y) + 0.5F) * pitch.y;
        return Dual<2>(pitch.x * metal::rint(strayed(own.shifted(float3(0.0F, middle - across.value, 0.0F))).value / pitch.x));
    };
    const Dual<2> torn = tear <= 0.0F ? Dual<2>() : scrim.ways.count > 1U ? stepped() : strayed(own);
    const Dual<2> beside = width > 0.0F ? abs(across) - 0.5F * width : Dual<2>(-FLT_MAX);
    const Dual<2> end = abs(along) - 0.5F * length + torn;
    const auto frayed = [&](const uint way, const Dual<2> nearest) {
        const Strand_way threads = scrim.strand(way);
        const auto standing = [&] {
            const auto turn = threads.turn();
            const Dual<2> place = plane_axis(own, turn[1]);
            const float lower = threads.below(place.value);
            const float number = 2.0F * place.value < threads.center(lower) + threads.center(lower + 1.0F) ? lower : lower + 1.0F;
            const float left = fray * turn[0].x * turn[0].x * unit_draws(as_type<uint>(int(number)), 2U * way + uint(along.value > 0.0F), seed, 7U).x;
            return min(nearest, max(abs(place - threads.center(number)) - 0.5F * scrim.ways.first[way].width, end - left));
        };
        return threads.laid() ? standing() : nearest;
    };
    const auto ended = [&]() -> Strip_edge {
        return {max(beside, fold(Steps<interlaced_ways_limit>(fray > 0.0F ? scrim.ways.count : 0U), end, frayed)), lip * tear > 0.0F ? exp(min(end, 0.0F) / lip) : Dual<2>()};
    };
    return length > 0.0F ? ended() : Strip_edge{beside, Dual<2>()};
}

// --- [LAPS]

inline auto material_lapping::wound(const Surface_location at, const Pattern_period period, const uint seed) const -> Lapped_sheet {
    constexpr uint most = 12U;
    const auto turned = [&] {
        const Repeating_guide turns = straight_guide(at, lean, float2(0.0F, advance), period);
        const Dual<2> climb = turns.path.across;
        const float first = metal::floor((climb.value - width - stray) / turns.step.y);
        const Lapped_sheet found = fold(Steps<most>(metal::ceil((width + 2.0F * stray) / turns.step.y) + 1.0F), Lapped_sheet{0.0F}, [&](const uint index, const Lapped_sheet held) -> Lapped_sheet {
            const float number = first + float(index);
            const float2 draw = stray * (2.0F * unit_draws(as_type<uint>(turns.row(number)), seed).xy - 1.0F);
            const Dual<2> above = climb - (number * turns.step.y + draw.x);
            const Dual<2> inside = min(above, width + draw.y - draw.x - above);
            return {held.layers + shape_coverage(-inside), held.ridge + mound(inside, Dual<2>(3.0F * bead), Dual<2>(at.footprint())) * bead, min(held.edge, abs(inside))};
        });
        return with<&Lapped_sheet::layers>(found, max(found.layers, 1.0F));
    };
    return metal::min(width, advance) > 0.0F ? turned() : Lapped_sheet{};
}

// --- [SHEETING]

static inline auto stacked_index(const float ior, const float sheets) -> float {
    const float face = surface_index_reflect(ior);
    const float returned = metal::sqrt(sheets * face / (1.0F + (sheets - 1.0F) * face));
    return (1.0F + returned) / (1.0F - returned);
}

inline auto material_sheeting::operator()(const Surface_state held) const -> Surface_state {
    const auto laid_on = [&] {
        const Surface_location at = held.site;
        const float2 nearest = float2(strip.place) + held.period.length * metal::rint(safe_div(at.point.xy - float2(strip.place), held.period.length));
        const Surface_location own = lay_axes(strip.direction, 1.0F) * at.shifted(float3(-nearest, 0.0F));
        const Pattern_period tile = strip.width > 0.0F ? Pattern_period{} : held.period;
        const Lapped_sheet wound = laps.wound(at, held.period, branch(seed, 4U));
        const Strip_edge border = strip.met(own, scrim, branch(seed, 1U));
        const Dual<2> edge = border.distance;
        const Dual<2> left = max(thickness - held.surroundings.worn, 0.0F);
        const Dual<2> unworn = shape_coverage(held.surroundings.worn - thickness);
        const Dual<2> cover = shape_coverage(edge) * unworn;
        const Dual<2> woven = scrim(own, tile).height;
        const float mass = left.value * wound.layers.value + woven.value;

        // --- [CONTACT]

        constexpr float parting = 2.0e-5F;
        constexpr float surest = 4.0F;
        const bool spans = loose == 0U && drawing * held.surroundings.finest > 0.0F;
        const Dual<2> bridge = spans ? max(-local_relief(held, drawing).without_unresolved_variance(), 0.0F) : Dual<2>();
        const float tight = spans ? metal::saturate(held.shape(drawing).convexity.x * drawing) : 0.0F;
        const float parted = surest * (metal::saturate(bridge.value / parting) - tight) - pressure;
        const Impression tents = grains.active() ? grains.landed(at) : Impression{};
        const float speck = metal::saturate(2.0F * safe_div(tents.rise.value, -grains.depth * grains.size) - 1.0F);
        const auto apart = [&](const uint index) {
            const material_patches kind = air.first[index];
            return with<&material_patches::seed>(kind, branch(branch(seed, 2U), index) + kind.seed);
        };
        const Dual<2> pocket = air.count > 0U ? apart(0U)(own, parted) : Dual<2>();
        const Dual<2> pockets =
            1.0F - fold(Steps<field_rows_limit>(metal::subsat(air.count, 1U)), 1.0F - pocket, [&](const uint index, const Dual<2> closed) { return closed * (1.0F - apart(index + 1U)(own, parted)); });
        const Dual<2> lifted = pockets + (1.0F - pockets) * tents.pressed;
        const float between = laps.width > 0.0F && air.count > 0U ? with<&material_patches::share, &material_patches::seed>(apart(0U), 1.0F - laps.cling, branch(seed, 3U))(own).value : 0.0F;
        const float gaps = (wound.layers.value - 1.0F) * between;

        // --- [BODY]

        const auto dusted = [&](const metal_surface_properties faced, const float share) { return phase_mixed(faced, dielectric_surface(float3(dirt), 1.0F), share); };
        const auto freed = [&] {
            const auto film = sheeted(body.filling(dielectric_surface(float3(1.0F), roughness), mass));
            return dusted(with<&metal_surface_properties::ior>(film, stacked_index(body.index(), 1.0F + gaps + float(behind))), speck);
        };
        const auto stuck = [&] {
            const auto ground = dusted(held.surface, speck);
            const auto faced = [&](const float faces) { return faces > 0.0F ? with<&metal_surface_properties::ior>(ground, body.index() * stacked_index(body.index(), faces)) : ground; };
            return submerged(phase_mixed(faced(2.0F * gaps), faced(2.0F * gaps + 2.0F), lifted.value), body, metal::mix(roughness, 1.0F, matting * held.pores.value), mass);
        };
        const auto clear = loose > 0U ? freed() : stuck();
        const auto silvered = [&] { return phase_mixed(clear, submerged(metallic_beneath(dielectric_surface(), float3(metal), roughness, 0.0F), body, roughness, mass), metallizing); };
        const auto drawn = turbid(metallizing > 0.0F ? silvered() : clear, float3(0.0F), strip.paling * border.pulled.value);

        // --- [FACE]

        const Dual<2> rise = pulls.relief(straight_guide(own, 0.0F).closing(tile, rotation(strip.direction))) + woven * mix(print_through, 1.0F, border.pulled) + left * wound.layers + wound.ridge
                             + pocket * lift + bridge + tents.rise;
        const Dual<2> bed = loose > 0U ? rise : held.height * (1.0F - flattening);
        const Dual<2> face = loose > 0U ? rise : max(held.coat * ((1.0F - flattening) * following), bed) + rise;
        const Surface_state flat = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge>(drawn, bed, face, max(held.edge, edge)) >> folding;
        const auto covered = phase_mixed(held.surface, flat.surface, cover.value);
        const auto seen = with<&metal_surface_properties::opacity>(loose > 0U ? flat.surface : covered, loose > 0U ? held.surface.opacity * cover.value : covered.opacity);
        const auto caught = [&] { return soiling * metal::exp(-min(abs(edge), wound.edge).value / soiled) * metal::saturate(1.0F + undulation(at, float3(soiled), branch(seed, 5U)).value); };
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::wear, &Surface_state::constituent>(
            soiling * soiled > 0.0F ? dusted(seen, caught()) : seen,
            mix(held.height, flat.height, cover),
            mix(held.coat, flat.coat, cover),
            flat.edge,
            metal::max(held.wear, 1.0F - unworn.value),
            held.constituent + uint(cover.value > 0.5F));
    };
    return thickness > 0.0F ? laid_on() : held;
}

#endif
