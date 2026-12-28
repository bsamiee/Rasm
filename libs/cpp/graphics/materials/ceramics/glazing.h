#pragma once

#include "glaze.h"
#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "motif.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DECORATION]

typedef enum __attribute__((enum_extensibility(closed))) material_decoration_step : uint32_t {
    material_decoration_step_under MEANING("On the clay, the glaze lying over it"),
    material_decoration_step_resist MEANING("On the clay, in wax or a greased line the glaze draws back from"),
    material_decoration_step_filled MEANING("As a glaze of its own, in place of the one around it"),
    material_decoration_step_in MEANING("On the raw glaze, a color or a second dip that sinks into it as both melt"),
    material_decoration_step_over MEANING("On the fired glaze, fixed by a cooler fire of its own")
} material_decoration_step;

typedef struct SUBJECT(light) material_luster {
    packed_float3 metal REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its highlight that is metal, 1 for leaf, less for the scattered grains of a luster, 0 for an enamel");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its face");
    float cover PARAMETER(parameter_unit_micrometer, 0.0F, 2.0F, "Clear glass over the metal, whose interference turns the color of its highlight") USUAL(0.0F, 0.5F);
} material_luster;

typedef struct SUBJECT(pattern) material_decoration_line {
    material_pigmentation color MEANING("What it was drawn with");
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the line, 0 for none") USUAL(0.0F, 0.003F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of its color") USUAL(0.00001F, 0.0002F);
} material_decoration_line;

typedef struct SUBJECT(pattern) material_decoration {
    material_pigmentation color MEANING("What it was painted with");
    material_decoration_line outline MEANING("Line along its edge, done in the same step, or in grease where it parts one glaze from the next");
    material_motif motif;
    material_guide wiped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color missing, where a brush ran dry, a wash was wiped away or a dip ran down to the foot");
    material_decoration_step step;
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Thickness of its color, where it is a glaze of its own 0 for the thickness of the one around it") USUAL(0.00001F, 0.0015F);
    float relief PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Height it was trailed or pressed above the clay, a cut that bares the clay below 0") USUAL(-0.002F, 0.002F);
    float shoulder PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance in from its edge at which it stands full") USUAL(0.0002F, 0.002F);
    float bleeding PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width its edge spread to as the glaze ran") USUAL(0.0F, 0.002F);
    float spreading PARAMETER(
        parameter_unit_meter, 0.0F, 0.01F, "Distance past its edge at which the melted glaze still holds half of the metals dissolved from it, its grains staying where they were painted")
        USUAL(0.0F, 0.002F);
    material_luster luster MEANING("Shine of a color fixed on the fired glaze");
#ifdef __METAL_VERSION__
    auto section(const Dual<2> edge) const -> Dual<2>;
    auto drawn_line() const -> material_decoration;
    auto laid(const struct Dressed_clay before, const Surface_state bare, const Motif_trace mark, const material_film film) const -> struct Dressed_clay;
    auto fixed(const Surface_state glazed, const Dual<2> kept, const Motif_trace mark, const float ior, const float reduction) const -> Surface_state;
#endif
} material_decoration;

ROWS(material_decoration);

// --- [GLAZING]

typedef struct material_piece_glaze {
    material_piece_selection pieces MEANING("Pieces it covers");
    material_patches bare MEANING("Places of such a piece it never covered or that wore off, where a brush, a hand or the flame left them");
    material_glaze glaze;
} material_piece_glaze;

ROWS(material_piece_glaze);

typedef struct ROLE(finish, 0.6F) SUBJECT(light) material_ceramic_glazing {
    material_piece_glaze_rows glazes MEANING("Glazes by piece, the first that holds a piece covering it. A piece none holds stays bare clay");
    material_decoration_rows decorations MEANING("What was cut, trailed, dipped and painted on, in the order it was done");
    material_cut_tile tile MEANING("Tile the pieces were cut from once it was glazed");
    float chipped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces whose arrises broke after the glaze was fired, the rest glazed over their breaks");
    uint32_t seed SEED("Draw of the cuts and the breaks");
    STAGE
} material_ceramic_glazing;

#ifdef __METAL_VERSION__

struct Dressed_clay {
    Surface_state clay;
    Glaze_mixture mixture;
    Dual<2> load = 1.0F;
    Dual<2> margin = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PAINTING]

inline auto material_decoration::section(const Dual<2> edge) const -> Dual<2> { return shoulder > 0.0F ? crowned(2.0F, true)(edge * (1.0F / shoulder) + 1.0F) : shape_coverage(edge); }

[[gnu::always_inline]] inline auto material_decoration::drawn_line() const -> material_decoration {
    return {
        .color = outline.color,
        .step = step == material_decoration_step_filled ? material_decoration_step_resist : step,
        .thickness = outline.thickness,
        .bleeding = bleeding,
        .spreading = spreading,
        .luster = {.roughness = luster.roughness}
    };
}

[[gnu::always_inline]] inline auto material_decoration::laid(const Dressed_clay before, const Surface_state bare, const Motif_trace mark, const material_film film) const -> Dressed_clay {
    const float load = 1.0F - metal::saturate(wiped(mark.place).value);
    const Dual<2> share = shape_coverage(mark.edge, bleeding);
    const Dual<2> carried = spreading > 0.0F ? max(share, exp(max(mark.edge, 0.0F) * (-M_LN2_F / spreading))) : share;
    const Glaze_mixture mixture = before.mixture;
    const auto painted = [&](const bool dry) {
        const Pigment soaked = color.dissolved(mixture.reduction) * (thickness * load);
        const Pigment coat = color.dispersed(1.0F) * (thickness * load);
        const Band_spectrum body = (dry ? coat + soaked : coat).over((relief < 0.0F ? bare : before.clay).bands());
        const auto surface = recolored(before.clay.surface, mix(before.clay.bands(), body, share.value));
        const Surface_state clay = before.clay.with<&Surface_state::surface>(surface).raised(section(mark.edge) * (relief + thickness));
        return with<&Dressed_clay::clay, &Dressed_clay::mixture>(before, clay, dry ? mixture : with<&Glaze_mixture::under>(mixture, mixture.under + soaked * carried.value));
    };
    const auto filled = [&] {
        const Dual<2> stands = section(mark.edge) * (load * (thickness > 0.0F ? thickness / film.total() : 1.0F));
        const Glaze_mixture held = mixture.holding(color, film.ior, share.value);
        const float beyond = (carried.value - share.value) * load * mixture.strength * (thickness > 0.0F ? thickness : film.total());
        const auto tinged = with<&Glaze_mixture::under>(held, held.under + color.dissolved(mixture.reduction) * beyond);
        return with<&Dressed_clay::mixture, &Dressed_clay::load>(before, tinged, mix(before.load, stands, share));
    };
    const auto sunk = [&] {
        const Dual<2> depth = share * (thickness * load);
        const Pigment coat = color.dissolved(mixture.reduction) * (carried.value * thickness * load) + color.dispersed(film.ior) * depth.value;
        const auto dipped = with<&Glaze_mixture::upper, &Glaze_mixture::laid>(mixture, mixture.upper + coat, mixture.laid + depth.value);
        return with<&Dressed_clay::mixture, &Dressed_clay::load>(before, dipped, before.load + depth * (1.0F / film.total()));
    };
    switch (step) {
    case material_decoration_step_under:
        return painted(film.thickness <= 0.0F);
    case material_decoration_step_resist:
        return with<&Dressed_clay::margin>(painted(true), min(before.margin, mark.edge));
    case material_decoration_step_filled:
        return film.thickness > 0.0F ? filled() : before;
    case material_decoration_step_in:
        return film.thickness > 0.0F ? sunk() : before;
    case material_decoration_step_over:
        return before;
    }
}

[[gnu::always_inline]] inline auto material_decoration::fixed(const Surface_state glazed, const Dual<2> kept, const Motif_trace mark, const float ior, const float reduction) const -> Surface_state {
    const float load = 1.0F - metal::saturate(wiped(mark.place).value);
    const Dual<2> raised = section(mark.edge) * thickness * kept;
    const metal_surface_properties under = glazed.surface;
    const Pigment coat = (color.dissolved(reduction) + color.dispersed(ior)) * (raised.value * load);
    const float3 seen = metal::saturate(surface_color(under) * metal::mix(float3(1.0F), under.coat.rgb, under.coat.a));
    const Band_spectrum body = coat.over(Band_spectrum::reflecting(seen, under.metamerism));
    const auto enamel = with<&metal_surface_properties::base,
        &metal_surface_properties::metamerism,
        &metal_surface_properties::conductor,
        &metal_surface_properties::conductor_weight,
        &metal_surface_properties::edge,
        &metal_surface_properties::roughness,
        &metal_surface_properties::coat,
        &metal_surface_properties::coat_roughness,
        &metal_surface_properties::film_weight,
        &metal_surface_properties::film_thickness,
        &metal_surface_properties::film_ior>(under,
        float4(metal::saturate(body.color()), 1.0F),
        body.metamerism(),
        float4(float3(luster.metal), luster.metalness),
        1.0F,
        float3(1.0F),
        luster.roughness,
        float4(float3(1.0F), under.coat.a * (1.0F - luster.metalness)),
        luster.roughness,
        float(luster.metalness * luster.cover > 0.0F),
        luster.cover,
        ior);
    const float covered = shape_coverage(mark.edge, bleeding).value * kept.value * (luster.metalness > 0.0F ? load : 1.0F);
    return glazed.with<&Surface_state::surface>(phase_mixed(under, enamel, covered)).raised(raised);
}

// --- [GLAZING]

[[gnu::always_inline]] inline auto material_ceramic_glazing::operator()(const Surface_state held) const -> Surface_state {
    enum Stream : uint { breaking = 1U, covering = 16U };

    constexpr float flux = 1.5F;
    const Tile_frame frame = Tile_frame::of(held.unit, tile, seed);
    const Steps<field_rows_limit> kinds(glazes.count);
    const uint chosen = fold(
        kinds,
        0U,
        [](const uint, const uint index) { return index + 1U; },
        [&](const uint index) {
            const material_piece_selection pieces = glazes.first[index].pieces;
            return !pieces.holds(held.unit, branch(seed, covering + index));
        });
    const Surface_state piece = held.with<&Surface_state::element, &Surface_state::stock>(frame.key, frame.fired_at(held));
    const auto decorated = [&](const Surface_state traced, const bool fired, const auto start, const auto step) {
        return fold(Steps<field_rows_limit>(decorations.count), start, [&](const uint index, const auto before) {
            const material_decoration figure = decorations.first[index];
            const auto drawn = [&] {
                const Motif_trace mark = figure.motif.traced(traced, frame);
                const auto painted = step(before, figure, mark);
                const Motif_trace line{abs(mark.edge) - 0.5F * figure.outline.width, mark.place};
                return figure.outline.width > 0.0F ? step(painted, figure.drawn_line(), line) : painted;
            };
            return fired == (figure.step == material_decoration_step_over) && figure.motif.pieces.holds(held.unit, figure.motif.seed) ? drawn() : before;
        });
    };
    const auto dressed = [&](const Surface_state at, const Glaze_mixture mixture, const material_film film) {
        return decorated(
            at, false, Dressed_clay{at, mixture}, [&](const Dressed_clay before, const material_decoration figure, const Motif_trace mark) { return figure.laid(before, at, mark, film); });
    };
    const auto enameled = [&](const Surface_state ground, const Dual<2> kept, const float ior, const float reduction) {
        return decorated(ground, true, ground, [&](const Surface_state before, const material_decoration figure, const Motif_trace mark) { return figure.fixed(before, kept, mark, ior, reduction); });
    };
    const auto glazed = [&](const material_piece_glaze own) {
        const material_glaze glaze = own.glaze;
        const Surface_state raw = piece.with<&Surface_state::site>(piece.stock);
        const Glaze_mixture mixture = glaze.mixture(frame.key);
        const float kelvin = glaze.reached(frame.key, held.heat);
        const material_film film = glaze.fired(kelvin, held.age).film;
        const Dressed_clay bare = dressed(piece, mixture, film);
        const Film_laying settled = laid_over(piece, film);
        const Surface_state level = piece.with<&Surface_state::coat>(settled.level);
        const Film_laying flowed = laid_over(level, film, bare.clay, [&](const Surface_state at) { return dressed(at, mixture, film).clay; });
        const bool late = unit_draws(int4(as_type<int>(held.element), 0, 0, 0), branch(seed, breaking)).x < chipped;
        const Dual<2> poured = max(bare.load + glaze.pour(piece.stock, glaze.melt.seed) * (1.0F / film.total()), 0.0F);
        const Film_laying laying = with<&Film_laying::place, &Film_laying::crest, &Film_laying::load, &Film_laying::margin>(
            flowed, piece.stock, metal::max(settled.crest, flowed.crest), poured * (1.0F - own.bare(piece.stock)), bare.margin);
        const Surface_state coated = glaze.over(bare.clay.with<&Surface_state::edge>(frame.rim(held)), raw, kelvin, laying, bare.mixture, [&](const Surface_state glass, const Dual<2> kept) {
            return enameled(glass, kept, film.ior, mixture.reduction);
        });
        const Dual<2> broken = late ? held.unit.broken.field() : Dual<2>();
        return broken.value > 0.0F ? covered(coated, bare.clay, broken) : coated;
    };
    const Surface_state finished = chosen < glazes.count ? glazed(glazes.first[chosen]) : enameled(dressed(piece, {}, {}).clay, 1.0F, flux, 0.0F);
    const Surface_state face = finished.with<&Surface_state::element, &Surface_state::stock, &Surface_state::edge>(held.element, held.stock, held.edge);
    const Dual<2> open = unit_coverage(-held.edge);
    return open.value > 0.0F ? covered(face, held, open) : face;
}

#endif
