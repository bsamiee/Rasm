#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/folding.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/impressions.h"
#include "graphics/materials/structure/ridges.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_scrim {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between ribbons across and along, 0 for none") USUAL(0.001F, 0.01F);
    float width PARAMETER(parameter_unit_one, 0.05F, 1.0F, "Breadth of a ribbon over that distance") USUAL(0.2F, 0.95F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height a ribbon shows through its skin") USUAL(0.00001F, 0.0003F);
    float crossing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that height a ribbon loses where it dives below another");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at) const -> Dual<2>;
#endif
} material_scrim;

typedef struct material_strip {
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the strip");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it runs in");
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the strip, 0 for a sheet over the whole face") USUAL(0.012F, 0.05F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the strip, 0 for one that runs on");
    float tear PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Deviation of a torn end from a straight cut") USUAL(0.0F, 0.003F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Deviation each halving of the width keeps along that end") USUAL(0.3F, 0.7F);
    float fray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Longest thread of the scrim left standing past a torn end") USUAL(0.0F, 0.006F);
#ifdef __METAL_VERSION__
    auto edge(const Surface_location own, const material_scrim scrim, const uint seed) const -> Dual<2>;
#endif
} material_strip;

typedef struct material_lapping {
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Width of the web a load is wound in, 0 for a sheet without laps") USUAL(0.1F, 0.75F);
    float advance PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance each turn climbs over the one before") USUAL(0.05F, 0.4F);
    float lean PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction a turn runs in");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Farthest an edge lies from its even place") USUAL(0.0F, 0.03F);
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the thick edge a stretched web draws into") USUAL(0.0F, 0.0003F);
    float cling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a lap that lies on the one below with no air between, so that light meets no face there") USUAL(0.0F, 0.9F);
#ifdef __METAL_VERSION__
    auto wound(const Surface_location at, const uint seed) const -> struct Lapped_sheet;
#endif
} material_lapping;

typedef struct ROLE(finish, 0.1F) material_sheeting {
    material_constituent body MEANING("Plastic, resin or paper of the sheet");
    material_strip strip;
    material_scrim scrim MEANING("Woven ribbons between its skins");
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
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face where it does not touch what it lies on") USUAL(0.0F, 0.4F);
    float pocket PARAMETER(parameter_unit_meter, 0.00001F, 1.0F, "Size of the largest pocket of that air") USUAL(0.001F, 0.03F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height the sheet stands over a pocket") USUAL(0.0F, 0.0005F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Departure of the outline of a pocket each halving of that size keeps") USUAL(0.2F, 0.6F);
    float drawing PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the edges it is drawn tight over and of the hollows it bridges, 0 for a sheet laid without a pull") USUAL(0.0F, 0.1F);
    material_marks grains MEANING("Dust and grit caught beneath it, a depth below 0 standing the sheet up in a tent around each");
    packed_float3 dirt COLOR("Color of the dust its adhesive and laps caught, linear Rec.709");
    float soiling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that dust stops along an edge") USUAL(0.0F, 0.6F);
    float soiled PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from an edge over which it thins out") USUAL(0.0002F, 0.003F);
    uint32_t loose PARAMETER(parameter_unit_one, 0, 1, "Stuck to the surface at 0, a sheet of its own seen from both sides at 1");
    uint32_t behind PARAMETER(parameter_unit_one, 0, 16, "Films lying behind a loose one with air between, as the second skin of a bag, 0 for a single one");
    uint32_t seed MEANING("Draw of the sheet");
    STAGE
} material_sheeting;

typedef struct ROLE(finish, 0.3F) material_register {
    packed_float2 offset PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Distance a later pass lies off the first, along and across") USUAL(-0.003F, 0.003F);
    float stretch PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Share the web grew between the two passes, which adds up along it") USUAL(-0.005F, 0.005F);
    float skew PARAMETER(parameter_unit_radian, -0.2F, 0.2F, "Turn of the later pass against the first") USUAL(-0.01F, 0.01F);
    STAGE
} material_register;

typedef struct ROLE(join, 0.3F) material_press_plate {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the plate pressed, whose relief the second surface gives");
    float depth PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Relief the first surface took over that of the plate") USUAL(0.0F, 1.0F);
    float keeping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the first surface's own relief left where it was pressed");
    JOIN
} material_press_plate;

#ifdef __METAL_VERSION__

struct Lapped_sheet {
    Dual<2> layers = 1.0F;
    Dual<2> ridge = 0.0F;
    Dual<2> edge = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REINFORCEMENT]

inline auto material_scrim::operator()(const Surface_location at) const -> Dual<2> {
    const auto woven = [&] {
        const Dual<2> across = plane_axis(at, float2(1.0F, 0.0F)) * (1.0F / pitch.x);
        const Dual<2> along = plane_axis(at, float2(0.0F, 1.0F)) * (1.0F / pitch.y);
        const float over = 0.5F - 0.5F * metal::cospi(metal::floor(across.value) + metal::floor(along.value));
        const auto ribbon = [&](const Dual<2> place, const float gap) {
            const Dual<2> from = (place - metal::floor(place.value) - 0.5F) * gap;
            const Dual<2> fall = from * (2.0F / (width * gap));
            return sqrt(max(1.0F - squared(fall), 0.0F) + FLT_EPSILON);
        };
        const Dual<2> upright = ribbon(across, pitch.x) * (1.0F - crossing * over);
        const Dual<2> level = ribbon(along, pitch.y) * (1.0F - crossing * (1.0F - over));
        const float narrow = metal::min(pitch.x, pitch.y);
        const float seen = frequency_clamp(at.footprint() / narrow);
        return max(upright, level) * (relief * seen) + at.hidden(4.0F * relief * relief / (width * narrow * narrow), seen);
    };
    return relief > 0.0F && metal::min(pitch.x, pitch.y) > 0.0F ? woven() : Dual<2>(0.0F);
}

// --- [STRIPS]

static inline auto aligned(const Surface_location at, const float direction, const float2 origin = float2(0.0F)) -> Surface_location {
    const auto axis = rotation(-direction);
    const auto into = [&](const float3 value) { return float3(axis * value.xy, value.z); };
    return {into(at.point - float3(origin, 0.0F)), into(at.dx), into(at.dy)};
}

inline auto material_strip::edge(const Surface_location own, const material_scrim scrim, const uint seed) const -> Dual<2> {
    const Dual<2> along = plane_axis(own, float2(1.0F, 0.0F));
    const Dual<2> across = plane_axis(own, float2(0.0F, 1.0F));
    const Dual<2> torn = tear > 0.0F ? ruggedness(own, float3(metal::max(width, tear)), raggedness, seed) * tear : Dual<2>(0.0F);
    const Dual<2> beside = width > 0.0F ? abs(across) - 0.5F * width : Dual<2>(-FLT_MAX);
    const Dual<2> end = abs(along) - 0.5F * length + torn;
    const auto frayed = [&] {
        const float gap = scrim.pitch.y;
        const float number = metal::floor(across.value / gap);
        const float left = fray * unit_draws(as_type<uint>(int(number)), uint(along.value > 0.0F), seed, 7U).x;
        return min(end, max(abs(across - (number + 0.5F) * gap) - 0.5F * scrim.width * gap, end - left));
    };
    return length > 0.0F ? max(beside, fray * scrim.pitch.y > 0.0F ? frayed() : end) : beside;
}

// --- [LAPS]

inline auto material_lapping::wound(const Surface_location at, const uint seed) const -> Lapped_sheet {
    constexpr uint most = 12U;
    const auto turned = [&] {
        const float2 heading = bearing(lean);
        const Dual<2> climb = plane_axis(at, float2(-heading.y, heading.x));
        const float first = metal::floor((climb.value - width - stray) / advance);
        const Steps<most> turns(metal::ceil((width + 2.0F * stray) / advance) + 1.0F);
        const Lapped_sheet found = fold(turns, Lapped_sheet{0.0F}, [&](const uint index, const Lapped_sheet held) -> Lapped_sheet {
            const float number = first + float(index);
            const float2 draw = stray * (2.0F * unit_draws(as_type<uint>(int(number)), seed).xy - 1.0F);
            const Dual<2> above = climb - (number * advance + draw.x);
            const Dual<2> inside = min(above, width + draw.y - draw.x - above);
            return {held.layers + shape_coverage(-inside), held.ridge + mound(inside, Dual<2>(3.0F * bead), Dual<2>(at.footprint())) * bead, min(held.edge, abs(inside))};
        });
        return with<&Lapped_sheet::layers>(found, max(found.layers, 1.0F));
    };
    return metal::min(width, advance) > 0.0F ? turned() : Lapped_sheet{};
}

// --- [SHEETING]

static inline auto stacked_index(const float ior, const float sheets) -> float {
    const float face = normal_reflectance(ior);
    const float returned = metal::sqrt(sheets * face / (1.0F + (sheets - 1.0F) * face));
    return (1.0F + returned) / (1.0F - returned);
}

static inline auto bridged(const Surface_state held, const float radius) -> Dual<2> {
    const float finest = held.surroundings.finest;
    const auto spanned = [&] {
        const Surface_shape shape = held.shape(radius);
        const float2 broad = held.site.differential(surface_axes(held.site) * float3(shape.slope, 0.0F));
        const float weight = metal::min(radius / finest, 1.0F);
        return max(Dual<2>(-0.5F * radius * radius * (shape.convexity.x + shape.convexity.y), (broad - held.coat.slope) * (weight * weight)), 0.0F);
    };
    return radius * finest > 0.0F ? spanned() : Dual<2>();
}

inline auto material_sheeting::operator()(const Surface_state held) const -> Surface_state {
    const auto laid_on = [&] {
        const Surface_location at = held.site;
        const Surface_location own = aligned(at, strip.direction, float2(strip.place));
        const Lapped_sheet wound = laps.wound(at, branch(seed, 4U));
        const Dual<2> edge = strip.edge(own, scrim, branch(seed, 1U));
        const Dual<2> left = max(thickness - held.surroundings.worn, 0.0F);
        const Dual<2> unworn = shape_coverage(held.surroundings.worn - thickness);
        const Dual<2> cover = strip.width > 0.0F ? shape_coverage(edge) * unworn : unworn;
        const Dual<2> threads = scrim(own);
        const float mass = left.value * wound.layers.value + metal::max(threads.value, 0.0F);

        constexpr float parting = 2.0e-5F;
        constexpr float surest = 4.0F;
        const Impression tents = grains.active() ? grains.landed(at) : Impression{};
        const float speck = metal::saturate(2.0F * safe_div(tents.rise.value, -grains.depth * grains.size) - 1.0F);
        const Dual<2> bridge = loose > 0U ? Dual<2>() : bridged(held, drawing);
        const float tight = drawing > 0.0F ? metal::saturate(held.shape(drawing).convexity.x * drawing) : 0.0F;
        const float lean = normal_quantile(metal::clamp(air, FLT_EPSILON, 1.0F - FLT_EPSILON)) + surest * (metal::saturate(bridge.value / parting) - tight);
        const float resolved = frequency_clamp(at.footprint() / pocket);
        const Dual<2> trapped = air > 0.0F ? ruggedness(at, float3(pocket), raggedness, branch(seed, 2U)) + lean : Dual<2>(lean);
        const Dual<2> pockets = air > 0.0F ? mix(Dual<2>(normal_survival(-lean)), shape_coverage(-trapped), resolved) : Dual<2>(float(lean > 0.0F));
        const Dual<2> lifted = pockets + (1.0F - pockets) * tents.pressed;
        const Dual<2> pillow = lift * air > 0.0F ? -expm1(max(trapped, 0.0F) * -2.0F) * (lift * resolved) : Dual<2>();

        const float gaps = (wound.layers.value - 1.0F) * (1.0F - laps.cling);
        const auto dusted = [&](const metal_surface_properties faced) { return speck > 0.0F ? phase_mixed(faced, dielectric_surface(float3(dirt), 1.0F), speck) : faced; };
        const auto freed = [&] {
            return dusted(with<&metal_surface_properties::thin_wall, &metal_surface_properties::ior>(
                body.filling(dielectric_surface(float3(1.0F), roughness), mass), 1.0F, stacked_index(body.index(), 1.0F + gaps + float(behind))));
        };
        const float gloss = metal::mix(roughness, 1.0F, matting * held.pores.value);
        const auto stuck = [&] {
            const auto ground = dusted(held.surface);
            const auto parted = [&](const float faces) { return faces > 0.0F ? with<&metal_surface_properties::ior>(ground, body.index() * stacked_index(body.index(), faces)) : ground; };
            return submerged(phase_mixed(parted(2.0F * gaps), parted(2.0F * gaps + 2.0F), lifted.value), body, gloss, mass);
        };
        const auto clear = loose > 0U ? freed() : stuck();
        const auto silvered = [&] { return phase_mixed(clear, submerged(metallic_beneath(dielectric_surface(), float3(metal), roughness, 0.0F), body, roughness, mass), metallizing); };
        const auto sheet = metallizing > 0.0F ? silvered() : clear;

        const Dual<2> rise = pulls.relief(straight_guide(own, 0.0F)) + threads + left * wound.layers + wound.ridge + pillow + bridge + tents.rise;
        const Dual<2> bed = loose > 0U ? rise : held.height * (1.0F - flattening);
        const Dual<2> face = loose > 0U ? rise : max(held.coat * ((1.0F - flattening) * following), bed) + rise;
        const Surface_state flat = held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge>(sheet, bed, face, max(held.edge, edge)) >> folding;

        const Dual<2> border = strip.width > 0.0F ? min(abs(edge), wound.edge) : wound.edge;
        const auto dusty = [&](const metal_surface_properties faced) {
            const float caught = soiling * metal::exp(-border.value / soiled) * metal::saturate(1.0F + undulation(at, float3(soiled), branch(seed, 5U)).value);
            return phase_mixed(faced, dielectric_surface(float3(dirt), 1.0F), metal::saturate(caught));
        };
        const auto covered = phase_mixed(held.surface, flat.surface, cover.value);
        const auto seen = with<&metal_surface_properties::opacity>(loose > 0U ? flat.surface : covered, loose > 0U ? held.surface.opacity * cover.value : covered.opacity);
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::wear, &Surface_state::constituent>(
            soiling * soiled > 0.0F ? dusty(seen) : seen,
            mix(held.height, flat.height, cover),
            mix(held.coat, flat.coat, cover),
            flat.edge,
            metal::max(held.wear, 1.0F - unworn.value),
            held.constituent + uint(cover.value > 0.5F));
    };
    return thickness > 0.0F ? laid_on() : held;
}

// --- [REGISTER]

inline auto material_register::operator()(const Surface_state held) const -> Surface_state {
    const auto axes = rotation(skew) * (1.0F + stretch);
    const auto into = [&](const float3 value) { return float3(axes * value.xy, value.z); };
    const Surface_location at = held.stock;
    return held.with<&Surface_state::stock>(Surface_location{into(at.point) + float3(float2(offset), 0.0F), into(at.dx), into(at.dy)});
}

inline auto material_press_plate::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    const Dual<2> pressed = mix(held.height, held.height * keeping + second.height * depth, area);
    return held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pores, &Surface_state::pore_depth>(
        pressed, pressed + max(held.coat - held.height, 0.0F), mix(held.pores, second.pores, area), mix(held.pore_depth, second.pore_depth * depth, area));
}

#endif
