#pragma once

#include "glaze.h"
#include "graphics/materials/coatings/films.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/rows.h"
#include "graphics/shading/primitives.h"
#include "motif.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/section.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DECORATION]

typedef enum material_decoration_step : uint32_t {
    material_decoration_step_under MEANING("On the clay, the glaze lying over it"),
    material_decoration_step_resist MEANING("On the clay, in wax or a greased line the glaze draws back from"),
    material_decoration_step_filled MEANING("As a glaze of its own, in place of the one around it"),
    material_decoration_step_in MEANING("On the raw glaze, sinking into it as it melts"),
    material_decoration_step_over MEANING("On the fired glaze, fixed by a cooler fire of its own")
} material_decoration_step;

typedef struct material_luster {
    packed_float3 metal REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its highlight that is metal, 1 for leaf, less for the scattered grains of a luster, 0 for an enamel");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    float cover PARAMETER(parameter_unit_micrometer, 0.0F, 2.0F, "Clear glass over the metal, whose interference turns the color of its highlight") USUAL(0.0F, 0.5F);
} material_luster;

typedef struct material_decoration {
    material_glaze_recipe color MEANING("What it was painted with");
    material_motif motif;
    material_guide wiped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color missing, where a brush ran dry or a wash was wiped away");
    material_decoration_step step;
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Thickness of its color, where it is a glaze of its own 0 for the thickness of the one around it") USUAL(0.00001F, 0.0005F);
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height it was trailed or pressed above the clay, a cut that bares the clay below 0") USUAL(-0.002F, 0.002F);
    float shoulder PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance in from its edge at which it stands full") USUAL(0.0002F, 0.002F);
    float bleeding PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width its edge spread to as the glaze ran") USUAL(0.0F, 0.002F);
    material_luster luster MEANING("Shine of a color fixed on the fired glaze");
#ifdef __METAL_VERSION__
    auto section(const Dual<2> edge) const -> Dual<2>;
    auto laid(const struct Dressed_clay before, const Surface_state bare, const Tile_frame tile, const material_film film) const -> struct Dressed_clay;
    auto fixed(const Surface_state glazed, const Tile_frame tile, const float ior, const float reduction) const -> Surface_state;
#endif
} material_decoration;

ROWS(material_decoration);

// --- [GLAZING]

typedef struct material_piece_glaze {
    uint32_t kind WORD("Kind of piece it covers, every kind where none is stated");
    uint32_t lot WORD("Lot of pieces it covers, every lot where none is stated");
    material_glaze glaze;
} material_piece_glaze;

ROWS(material_piece_glaze);

typedef struct ROLE(finish, 0.6F) material_ceramic_glazing {
    material_piece_glaze_rows glazes MEANING("Glazes by kind and lot, the first that fits a piece covering it. A piece none fits stays bare clay");
    material_decoration_rows decorations MEANING("What was cut, trailed and painted on, in the order it was done");
    packed_float2 slab PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and height of the glazed tile each piece was cut from, another for every piece, 0 for pieces glazed whole")
        USUAL(0.0F, 0.3F);
    float chipped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces whose arrises broke after the glaze was fired, the rest glazed over their breaks");
    uint32_t seed SEED("Draw of the cuts and the breaks");
    STAGE
} material_ceramic_glazing;

#ifdef __METAL_VERSION__

struct Dressed_clay {
    Surface_state clay;
    Glaze_melt melt;
    Dual<2> load = 1.0F;
    Dual<2> margin = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAINTING]

inline auto material_decoration::section(const Dual<2> edge) const -> Dual<2> { return shoulder > 0.0F ? crowned(2.0F, true)(edge * (1.0F / shoulder) + 1.0F) : shape_coverage(edge); }

[[gnu::always_inline]] inline auto material_decoration::laid(const Dressed_clay before, const Surface_state bare, const Tile_frame tile, const material_film film) const -> Dressed_clay {
    const Motif_trace mark = motif.traced(before.clay, tile);
    const float load = 1.0F - metal::saturate(wiped(mark.place).value);
    const Dual<2> share = shape_coverage(mark.edge, bleeding);
    const Glaze_melt melt = before.melt;
    const auto painted = [&](const bool dry) {
        const Pigment soaked = color.dissolved(melt.reduction) * (thickness * load);
        const Pigment coat = color.suspended(1.0F) * (thickness * load);
        const float3 ground = metal::saturate((relief < 0.0F ? bare : before.clay).surface.base.rgb);
        const float3 body = (dry ? coat + soaked : coat).over(Band_spectrum::reflecting(ground)).color();
        const auto surface = recolored(before.clay.surface, metal::mix(before.clay.surface.base.rgb, body, share.value));
        const Surface_state clay = before.clay.with<&Surface_state::surface>(surface).raised(section(mark.edge) * (relief + thickness));
        return with<&Dressed_clay::clay, &Dressed_clay::melt>(before, clay, dry ? melt : with<&Glaze_melt::stained>(melt, melt.stained + soaked * share.value));
    };
    const auto filled = [&] {
        const Dual<2> stands = section(mark.edge) * (load * (thickness > 0.0F ? thickness / film.thickness : 1.0F));
        return with<&Dressed_clay::melt, &Dressed_clay::load>(before, melt.holding(color, film.ior, share.value), mix(before.load, stands, share));
    };
    const auto sunk = [&] {
        const Pigment coat = (color.dissolved(melt.reduction) + color.suspended(film.ior)) * (thickness * load * share.value);
        return with<&Dressed_clay::melt>(before, with<&Glaze_melt::upper>(melt, melt.upper + coat));
    };
    switch (step) {
    case material_decoration_step_under:
        return painted(film.thickness <= 0.0F);
    case material_decoration_step_resist:
        return with<&Dressed_clay::margin>(painted(true), min(before.margin, mark.edge));
    case material_decoration_step_filled:
        return film.thickness > 0.0F ? filled() : before;
    case material_decoration_step_in:
        return sunk();
    case material_decoration_step_over:
        return before;
    }
}

[[gnu::always_inline]] inline auto material_decoration::fixed(const Surface_state glazed, const Tile_frame tile, const float ior, const float reduction) const -> Surface_state {
    const Motif_trace mark = motif.traced(glazed, tile);
    const float load = 1.0F - metal::saturate(wiped(mark.place).value);
    const Dual<2> raised = section(mark.edge) * thickness;
    const metal_surface_properties under = glazed.surface;
    const Pigment coat = (color.dissolved(reduction) + color.suspended(ior)) * (raised.value * load);
    const float3 seen = metal::saturate(surface_color(under) * metal::mix(float3(1.0F), under.coat.rgb, under.coat.a));
    const auto enamel = with<&metal_surface_properties::base,
        &metal_surface_properties::conductor,
        &metal_surface_properties::roughness,
        &metal_surface_properties::coat,
        &metal_surface_properties::coat_roughness,
        &metal_surface_properties::film_weight,
        &metal_surface_properties::film_thickness,
        &metal_surface_properties::film_ior>(under,
        float4(metal::saturate(coat.over(Band_spectrum::reflecting(seen)).color()), 1.0F),
        float4(float3(luster.metal), luster.metalness),
        luster.roughness,
        float4(float3(1.0F), under.coat.a * (1.0F - luster.metalness)),
        luster.roughness,
        float(luster.metalness * luster.cover > 0.0F),
        luster.cover,
        ior);
    const float covered = shape_coverage(mark.edge, bleeding).value * (luster.metalness > 0.0F ? load : 1.0F);
    return glazed.with<&Surface_state::surface>(phase_mixed(under, enamel, covered)).raised(raised);
}

// --- [GLAZING]

inline auto material_ceramic_glazing::operator()(const Surface_state held) const -> Surface_state {
    const Tile_frame tile = Tile_frame::of(held.unit, float2(slab), seed);
    const Surface_state piece = held.with<&Surface_state::site>(held.stock);
    const uint covering = fold(Steps<field_rows_limit>(glazes.count), glazes.count, [&](const uint index, const uint found) {
        return found == glazes.count && tile.holds(glazes.first[index].kind, glazes.first[index].lot) ? index : found;
    });
    const auto decorated = [&](const auto start, const auto step) {
        return fold(Steps<field_rows_limit>(decorations.count), start, [&](const uint index, const auto before) {
            const material_decoration mark = decorations.first[index];
            return tile.holds(mark.motif.kind, mark.motif.lot) ? step(before, mark) : before;
        });
    };
    const auto dressed = [&](const Surface_state at, const Glaze_melt melt, const material_film film) {
        return decorated(Dressed_clay{at, melt}, [&](const Dressed_clay before, const thread material_decoration& mark) { return mark.laid(before, at, tile, film); });
    };
    const auto glazed = [&](const material_glaze glaze) {
        const Glaze_melt melt = glaze.melt(held.element);
        const float kelvin = glaze.reached(held);
        const material_film film = glaze.melted(kelvin).film;
        const Dressed_clay bare = dressed(piece, melt, film);
        const Film_laying settled = laid_over(piece, film);
        const Surface_state level = piece.with<&Surface_state::coat>(settled.level);
        const bool late = unit_draws(int4(as_type<int>(held.element), 1, 0, 0), seed).x < chipped;
        const Film_laying flowed = laid_over(level, film, bare.clay, [&](const Surface_state at) { return dressed(at, melt, film).clay; });
        const Film_laying laying = with<&Film_laying::crest, &Film_laying::load, &Film_laying::margin, &Film_laying::broken>(
            flowed, metal::max(settled.crest, flowed.crest), bare.load, bare.margin, late ? held.unit.broken.field() : Dual<2>());
        const Surface_state coated = glaze.over(bare.clay.with<&Surface_state::edge>(tile.rim(piece)), kelvin, laying, bare.melt);
        return decorated(coated, [&](const Surface_state before, const thread material_decoration& mark) {
            return mark.step == material_decoration_step_over ? mark.fixed(before, tile, film.ior, bare.melt.reduction) : before;
        });
    };
    const Surface_state finished = covering < glazes.count ? glazed(glazes.first[covering].glaze) : dressed(piece, {}, {}).clay;
    const Surface_state face = finished.with<&Surface_state::site, &Surface_state::edge>(held.site, held.edge);
    const Dual<2> open = unit_coverage(-held.edge);
    return open.value > 0.0F ? covered(face, held, open) : face;
}

#endif
