#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/interlacing.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/sheets/folding.h"
#include "graphics/materials/sheets/mounting.h"
#include "graphics/materials/sheets/tension.h"
#include "graphics/materials/slots.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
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
    auto met(const Surface_location& own, const material_interlacing& scrim, const uint seed) const -> struct Strip_edge;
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

typedef struct ROLE(finish, 0.1F) SUBJECT(form) material_sheeting {
    material_constituent body MEANING("Plastic, resin or paper of the sheet");
    material_strip strip;
    material_guide holes PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of the holes in it, below 0 inside, as the vents of a shrunk pack. None for a whole sheet");
    float print_through PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the height of its weave that shows in the face") USUAL(0.0F, 0.8F);
    material_interlacing scrim MEANING("Threads or tapes woven between its skins. Those along a strip stand past its torn ends");
    material_strands pulls MEANING("Fine ripples along the tension, or the crepe across a paper tape, none at a density of 0");
    material_lapping laps;
    material_folding folding;
    material_tension tension MEANING("What holds it and draws it. A wrinkle parts a stuck sheet from what lies beneath, and stretch thins and whitens it");
    packed_float3 metal REFLECTANCE("Color of the metal evaporated behind the sheet, linear Rec.709");
    float metallizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet that metal covers");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, 0 for none") USUAL(0.00001F, 0.0005F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief below that the press irons out") USUAL(0.0F, 0.7F);
    float matting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Gloss the pores of what lies below cost the face");
    material_sheet_contact contact MEANING("Where it touches what it lies on. Pockets of the first kind also part one lap from the next");
    packed_float3 dirt COLOR("Color of the dust its adhesive and laps caught, linear Rec.709");
    float soiling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light that dust stops along an edge") USUAL(0.0F, 0.6F);
    float soiled PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance from an edge over which it thins out") USUAL(0.0002F, 0.003F);
    uint32_t loose PARAMETER(parameter_unit_one, 0, 1, "Stuck to the surface at 0, a sheet of its own seen from both sides at 1");
    uint32_t behind PARAMETER(parameter_unit_one, 0, 16, "Films lying behind a loose one with air between, as the second skin of a bag, 0 for a single one");
    uint32_t seed SEED("Draw of the sheet");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{strip.width > 0.0F ? shading_pattern_steps{} : scrim.step()}}; }
#endif
    STAGE
} material_sheeting;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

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

inline auto material_strip::met(const Surface_location& own, const material_interlacing& scrim, const uint seed) const -> Strip_edge {
    const auto place_on_strip = in_plane(own);
    const Dual<2>& across = place_on_strip[1];
    const auto strayed = [&](const Surface_location at) { return rough(at, metal::max(width, tear), hurst, seed) * tear; };
    const auto stepped = [&] {
        const float2 pitch(scrim.ways.first[1].pitch, scrim.ways.first[0].pitch);
        const float middle = (metal::floor(across.value / pitch.y) + 0.5F) * pitch.y;
        return Dual<2>(pitch.x * metal::rint(strayed(own.shifted(float3(0.0F, middle - across.value, 0.0F))).value / pitch.x));
    };
    const bool woven = scrim.ways.count > 1U && scrim.ways.first[0].laid() && scrim.ways.first[1].laid();
    const Dual<2> torn = tear <= 0.0F ? Dual<2>() : woven ? stepped() : strayed(own);
    const Dual<2> beside = width > 0.0F ? abs(across) - 0.5F * width : Dual<2>(-FLT_MAX);
    const Dual<2> end = abs(place_on_strip[0]) - 0.5F * length + torn;
    const auto frayed = [&](const uint way, const Dual<2> nearest) {
        const Strand_way threads = scrim.strand(way);
        const auto standing = [&] {
            const auto turn = threads.turn();
            const Dual<2> aside = plane_axis(own, turn[1]);
            const float lower = threads.below(aside.value);
            const float number = 2.0F * aside.value < threads.center(lower) + threads.center(lower + 1.0F) ? lower : lower + 1.0F;
            const float left = fray * turn[0].x * turn[0].x * unit_draws(as_type<uint>(int(number)), 2U * way + uint(own.point.x > 0.0F), seed, 7U).x;
            return min(nearest, max(abs(aside - threads.center(number)) - 0.5F * scrim.ways.first[way].width, end - left));
        };
        return threads.laid() ? standing() : nearest;
    };
    const auto ended = [&]() -> Strip_edge {
        return {max(beside, fold(Steps<interlaced_ways_limit>(fray > 0.0F ? scrim.ways.count : 0U), end, frayed)), lip * tear > 0.0F ? exp(min(end, 0.0F) / lip) : Dual<2>()};
    };
    return length > 0.0F ? ended() : Strip_edge{beside, Dual<2>()};
}

// --- [LAPS]

[[gnu::always_inline]] inline auto material_lapping::wound(const Surface_location at, const Pattern_period period, const uint seed) const -> Lapped_sheet {
    const auto turned = [&]() __attribute__((always_inline)) -> Lapped_sheet {
        const Repeating_guide turns = straight_guide(at, lean, float2(0.0F, advance), period);
        const Dual<2> climb = turns.path.across;
        const float pitch = turns.step.y;
        const float pixel = at.footprint();
        const float reach = stray + metal::max(pitch, bead > 0.0F ? 8.0F * metal::length(float2(3.0F * bead, pixel)) : pixel);
        const float2 edges = float2(climb.value - width, climb.value) / pitch;
        const float2 first = metal::ceil(edges - reach / pitch);
        const float2 last = metal::floor(edges + reach / pitch);
        const float whole = metal::max(first.y - last.x - 1.0F, 0.0F);
        const float count = last.y - first.x + 1.0F - whole;
        return count > float(field_rows_limit)
                   ? Lapped_sheet{width / pitch}
                   : fold(Steps<field_rows_limit>(count), Lapped_sheet{whole}, [&](const uint index, const Lapped_sheet& held) __attribute__((always_inline)) -> Lapped_sheet {
                         const float row = first.x + float(index);
                         const float number = row > last.x ? row + whole : row;
                         const float2 draw = stray * (2.0F * unit_draws(as_type<uint>(turns.row(number)), seed).xy - 1.0F);
                         const Dual<2> above = climb - number * pitch;
                         const Dual<2> inside = min(above - draw.x, width + draw.y - above);
                         return {held.layers + shape_coverage(-inside), held.ridge + mound(inside, 3.0F * bead, pixel) * bead, min(held.edge, abs(inside))};
                     });
    };
    return metal::min(width, advance) > 0.0F ? by_reference(turned) : Lapped_sheet{};
}

// --- [SHEETING]

static inline auto stacked_index(const float ior, const float sheets, const float incident = 1.0F) -> float {
    const float face = shading_surface_index_reflect(ior);
    return metal::min(incident * shading_surface_reflectance_index(sheets * face / (1.0F + (sheets - 1.0F) * face)), 5.0F);
}

[[gnu::always_inline]] inline auto material_sheeting::operator()(const Surface_state held) const -> Surface_state {
    const auto laid_on = [&]() __attribute__((always_inline)) {
        const Surface_location at = held.site;
        const auto from = from_nearest(in_plane(at) - float2(strip.place), held.period.length);
        const Surface_location own = lay_axes(strip.direction, 1.0F) * with<&Surface_location::point>(at, float3(from.value(), at.point.z));
        const Pattern_period tile = strip.width > 0.0F ? Pattern_period{} : held.period;
        const Lapped_sheet wound = laps.wound(at, held.period, branch(seed, 4U));
        const Strip_edge border = strip.met(own, scrim, branch(seed, 1U));
        const Dual<2> edge = holes.stated() ? max(border.distance, -holes.edge(at)) : border.distance;
        const Taut_sheet pulled = tension.laid(at, held.period, thickness);
        const material_constituent film = tension.drawn(body, pulled.strain.value);
        const Dual<2> left = max(thickness - held.surroundings.worn, 0.0F) * tension.thinned(pulled.strain.value);
        const Dual<2> unworn = 1.0F - held.surroundings.pierced(thickness);
        const Dual<2> layers = max(wound.layers, 1.0F);
        const Dual<2> cover = shape_coverage(edge) * unworn * (1.0F - pulled.hole) * min(wound.layers, 1.0F);
        const Dual<2> woven = scrim(own, tile).height;
        const float mass = left.value * layers.value + woven.value;

        const bool stuck = loose == 0U;
        const Dual<2> made =
            pulls.relief(straight_guide(own, 0.0F, tile)) + woven * mix(print_through, 1.0F, border.pulled) + left * layers + wound.ridge + (stuck ? positive_part(pulled.rise) : pulled.rise);
        const Dual<2> ironed = held.height * (1.0F - flattening);
        const auto bare =
            with<&shading_surface_properties::thin_wall, &shading_surface_properties::thickness>(held.surface, stuck ? held.surface.thin_wall : 1.0F, stuck ? held.surface.thickness : mass);
        const Folded_sheet creases = folding.laid(held.with<&Surface_state::surface, &Surface_state::height>(bare, stuck ? ironed : made));
        const Sheet_rest rest = contact.met(held, own, seed, pulled.rise + creases.tented(), stuck);
        const float between =
            laps.width > 0.0F && contact.air.count > 0U ? with<&material_patches::share, &material_patches::seed>(contact.air.first[0], 1.0F - laps.cling, branch(seed, 3U))(own).value : 0.0F;
        const float gaps = (layers.value - 1.0F) * between;

        const auto dusted = [&](const shading_surface_properties& faced, const float share)
                                __attribute__((always_inline)) { return phase_mixed(faced, dielectric_surface(float3(dirt), 1.0F), share); };
        const auto freed = [&]() __attribute__((always_inline)) {
            const auto sheet = sheeted(film.filling(dielectric_surface(float3(1.0F), roughness), mass));
            return dusted(with<&shading_surface_properties::ior>(sheet, stacked_index(film.index(), 1.0F + gaps + float(behind))), rest.speck);
        };
        const auto adhered = [&]() __attribute__((always_inline)) {
            const auto ground = dusted(held.surface, rest.speck);
            const auto fronted = [&](const float faces) { return faces > 0.0F ? stacked_index(film.index(), faces, film.index()) : ground.ior; };
            const auto lying = with<&shading_surface_properties::ior>(ground, fronted(2.0F * gaps));
            const auto parted = with<&shading_surface_properties::ior>(ground, fronted(2.0F * gaps + 2.0F));
            return film.over(phase_mixed(lying, parted, rest.parted.value), mass, metal::mix(roughness, 1.0F, matting * held.pores.value));
        };
        const auto clear = stuck ? adhered() : freed();
        const auto silvered = [&]() __attribute__((always_inline)) {
            return phase_mixed(clear, film.over(material_constituent{.color = metal, .metalness = 1.0F, .roughness = roughness}.surface(), mass, roughness), metallizing);
        };
        const auto drawn = phase_mixed(turbid(metallizing > 0.0F ? silvered() : clear, strip.paling * border.pulled.value), tension.eyelet(), pulled.ring.value);

        const Dual<2> rise = made + rest.rise;
        const Dual<2> bed = stuck ? ironed : rise;
        const Dual<2> face = stuck ? max(held.coat * ((1.0F - flattening) * contact.following), ironed) + rise : rise;
        const Surface_state flat =
            folding.over(held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge>(drawn, bed, face, max(held.edge, edge)), creases);
        const Dual<2> left_on = cover * (1.0F - creases.torn.share);
        const auto caught = [&]() __attribute__((always_inline)) {
            return soiling * metal::exp(-min(abs(edge), wound.edge).value / soiled) * metal::saturate(1.0F + undulation(at, float3(soiled), branch(seed, 5U)).value);
        };
        const auto soiled_face = soiling * soiled > 0.0F ? dusted(flat.surface, caught()) : flat.surface;
        return held.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::edge, &Surface_state::wear, &Surface_state::constituent, &Surface_state::fold>(
            stuck ? phase_mixed(held.surface, with<&shading_surface_properties::opacity>(soiled_face, drawn.opacity), left_on.value)
                  : with<&shading_surface_properties::opacity>(soiled_face, held.surface.opacity * left_on.value),
            mix(held.height, flat.height, left_on),
            mix(held.coat, flat.coat, left_on),
            flat.edge,
            metal::max(held.wear, 1.0F - unworn.value),
            held.constituent + uint(left_on.value > 0.5F),
            left_on.value > 0.5F ? flat.fold : held.fold);
    };
    return thickness > 0.0F ? laid_on() : held;
}

#endif
