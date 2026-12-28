#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/coatings/paint.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"
#include "motif.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GLAZE]

typedef struct SUBJECT(light) material_glaze {
    material_coating melt MEANING("The glass as a coat: its thickness, oxides and opacifiers, the brush or the dip that laid it, its runs, crazes and blisters, and what has come away since");
    material_roughness pour MEANING("Departure of its thickness from even, as the dip, the jug or a wavering hand left it");
    material_spots spots MEANING("Crystals that gathered where bubbles rose to its face");
    material_spots pinholes MEANING("Bubbles that broke as it set");
    material_fronts crawling MEANING("Bare patches the melt drew back from, over dust or grease, in one unit of dose");
    field_response flow PARAMETER(parameter_unit_one, -8.0F, 8.0F, "Doublings of its flow by the heat it reached over its maturity, 0 where it heals level and smooth")
        FOLLOWS(parameter_unit_kelvin, -600.0F, 600.0F);
    field_response staining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of their stain its crazes have taken by the years since the piece was laid, all of it where it holds no point")
        FOLLOWS(parameter_unit_year, 0.0F, 1000.0F);
    float maturity PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Heat it was mixed to heal level at") USUAL(1100.0F, 1600.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 0.0F, 2000.0F, "Peak of its own firing, 0 where it was fired once with its clay, at the heat each piece reached") USUAL(1100.0F, 1600.0F);
    float spread PARAMETER(parameter_unit_kelvin, 0.0F, 200.0F, "Standard deviation of that heat between pieces") USUAL(0.0F, 30.0F);
    float reduction PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that firing starved of air");
    float reoxidized PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth air turned back as the kiln cooled, which bleaches a copper red where it lies thin") USUAL(0.0F, 0.0003F);
    float stray PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the weight of its oxides between pieces") USUAL(0.0F, 0.3F);
#ifdef __METAL_VERSION__
    auto fired(const uint piece, const float heat, const float years) const -> struct Fired_glaze;

    template <typename Overglaze>
    auto over(const Surface_state bare, const struct Fired_glaze fired, const Film_laying laying, const struct Glaze_mixture glass, const Overglaze overglaze) const -> Surface_state;
#endif
} material_glaze;

// --- [DECORATION]

typedef enum __attribute__((enum_extensibility(closed))) material_decoration_step : uint32_t {
    material_decoration_step_under MEANING("On the clay, the glaze lying over it. A slip and a carving belong to the clay, before its fire"),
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
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Mean width of the line, 0 for none") USUAL(0.0F, 0.003F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the natural logarithm of that width along a stroke, over the distance its drawing wanders") USUAL(0.0F, 0.5F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of its color, or height of a ridge of the clay itself where it has none, rounded off toward both sides")
        USUAL(0.00001F, 0.0002F);
} material_decoration_line;

typedef struct SUBJECT(pattern) material_decoration {
    material_pigmentation color MEANING("What it was painted with");
    material_decoration_line outline MEANING("Line along its edge, done in the same step, or in grease where it parts one glaze from the next");
    material_motif motif;
    material_guide wiped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its color missing, where a brush ran dry, a wash was wiped away or a dip ran down to the foot");
    material_decoration_step step;
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Thickness of its color, where it is a glaze of its own 0 for the thickness of the one around it") USUAL(0.00001F, 0.0015F);
    float shoulder PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance in from its edge at which it stands full") USUAL(0.0002F, 0.002F);
    float bleeding PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width its edge spread to as the glaze ran") USUAL(0.0F, 0.002F);
    float spreading PARAMETER(
        parameter_unit_meter, 0.0F, 0.01F, "Distance past its edge at which the melted glaze still holds half of the metals dissolved from it, its grains staying where they were painted")
        USUAL(0.0F, 0.002F);
    material_luster luster MEANING("Shine of a color fixed on the fired glaze");
#ifdef __METAL_VERSION__
    auto lined() const -> material_decoration;
    auto laid(const struct Dressed_clay before, const Motif_trace mark, const material_film film) const -> struct Dressed_clay;
    auto fixed(const Surface_state glazed, const Dual<2> kept, const Motif_trace mark, const float ior, const float reduction) const -> Surface_state;

private:
    auto loaded(const Motif_trace& mark) const -> float { return 1.0F - metal::saturate(wiped(mark.place).value); }

    auto section(const Dual<2> edge) const -> Dual<2>;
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
    material_decoration_rows decorations MEANING("What was painted and dipped on and what kept the glaze off, in the order it was done");
    material_cut_tile tile MEANING("Tile the pieces were cut from once it was glazed");
    material_motif_panel panel MEANING("Where a drawing laid over the whole panel lies on it");
    float chipped PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces whose arrises broke after the glaze was fired, the rest glazed over their breaks");
    uint32_t seed SEED("Draw of the cuts and the breaks");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{grid_steps(float2(panel.repeat))}}; }
#endif
    STAGE
} material_ceramic_glazing;

#ifdef __METAL_VERSION__

struct Glaze_mixture {
    float reduction = 0.0F;
    float reoxidized = 0.0F;
    float strength MEANING("Weight of the oxides of this piece over those stated") = 1.0F;
    Pigment oxidized MEANING("A meter of the glass where air reached it"){};
    Pigment reduced{};
    Pigment under MEANING("What the melt took up from the clay below"){};
    Pigment upper MEANING("What was laid on the raw glaze"){};
    float laid MEANING("Meters of that") = 0.0F;

    [[gnu::always_inline]] auto holding(const material_pigmentation color, const float ior, const float share = 1.0F) const -> Glaze_mixture {
        const Pigment solid = color.dispersed(ior);
        const auto poured = [&](const Pigment held, const float starved) { return mix(held, color.dissolved(starved) * strength + solid, share); };
        return with<&Glaze_mixture::oxidized, &Glaze_mixture::reduced>(*this, poured(oxidized, 0.0F), poured(reduced, 1.0F));
    }

    [[gnu::always_inline]] auto operator()(const Dual<2> thickness) const -> Film_mixture {
        const Dual<2> depth = max(thickness - laid, 0.0F);
        const float starved = reduction * metal::max(1.0F - safe_div(reoxidized, depth.value, 1.0F), 0.0F);
        const Pigment glass = mix(oxidized, reduced, starved);
        return {.pigment = glass * depth.value + under, .scattering = depth * glass.scattering.longer.x, .upper = upper};
    }
};

struct Fired_glaze {
    material_coating coat MEANING("As the heat of this piece let it flow and the years since stained it");
    float fluid MEANING("Its flow over that at its maturity");
    Glaze_mixture mixture;
};

struct Dressed_clay {
    Surface_state clay;
    Glaze_mixture mixture;
    Dual<2> load = 1.0F;
    Dual<2> margin = INFINITY;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GLAZE]

[[gnu::always_inline]] inline auto material_glaze::fired(const uint piece, const float heat, const float years) const -> Fired_glaze {
    return by_reference([&]() __attribute__((always_inline)) -> Fired_glaze {
        constexpr float oldest = 1.0e+6F;
        constexpr uint firing = 8U;
        const float2 departure = normal_draws(int4(as_type<int>(piece), 0, 0, 0), branch(melt.seed, firing)).xy;
        const float once = heat > 0.0F ? heat : maturity;
        const float kelvin = temperature > 0.0F ? temperature + spread * departure.x : once;
        const float doublings = flow.knots.count > 0U ? flow(kelvin - maturity).x : 0.0F;
        const float marked = staining.knots.count > 0U ? metal::saturate(staining(metal::min(years, oldest)).x) : 1.0F;
        const material_fracture_filling stain = melt.cracks.pattern.filling;
        const auto taken = with<&material_fracture_filling::opacity, &material_fracture_filling::alteration_strength>(stain, stain.opacity * marked, stain.alteration_strength * marked);
        const auto crazes = with<&material_shrinkage::pattern>(melt.cracks, with<&material_fractures::filling>(melt.cracks.pattern, taken));
        const auto standing = with<&material_detachment::age>(melt.loss, metal::min(melt.loss.age, years));
        const Glaze_mixture raw{.reduction = reduction, .reoxidized = reoxidized, .strength = metal::exp(stray * (departure.y - 0.5F * stray))};
        return {with<&material_coating::cracks, &material_coating::loss>(melt, crazes, standing).flowing(doublings), metal::exp2(doublings), raw.holding(melt.pigments, melt.film.ior)};
    });
}

template <typename Overglaze>
[[gnu::always_inline]] inline auto material_glaze::over(const Surface_state bare, const Fired_glaze fired, const Film_laying laying, const Glaze_mixture glass, const Overglaze overglaze) const
    -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto topped = [&](const Surface_state& set, const Dual<2> kept) __attribute__((always_inline)) {
            const Dual<2> thickness = max(set.coat - bare.coat, 0.0F);
            const auto gathered = [&](const material_spots& feature, const Surface_state& ground, const float left) __attribute__((always_inline)) {
                const float deepest = feature.marks.depth * feature.marks.size * metal::exp2(-feature.marks.stretch);
                return feature.settled(ground, kept * left, deepest > 0.0F ? min(1.0F, thickness * (1.0F / deepest)) : Dual<2>(1.0F), thickness);
            };
            return overglaze(gathered(pinholes, gathered(spots, set, metal::min(1.0F, fired.fluid)), metal::min(1.0F, 1.0F / fired.fluid)), kept);
        };
        const bool crawled = metal::min(crawling.sites.spacing, crawling.sites.speed) > 0.0F;
        const Film_laying drawn_back = crawled ? with<&Film_laying::margin>(laying, min(laying.margin, -crawling(bare.with<&Surface_state::site>(bare.stock), 1.0F).depth)) : laying;
        return melt.film.thickness > 0.0F ? fired.coat.applied(bare, drawn_back, glass, topped).shown() : bare;
    });
}

// --- [PAINTING]

inline auto material_decoration::section(const Dual<2> edge) const -> Dual<2> { return shoulder > 0.0F ? crowned(2.0F, true)(edge * (1.0F / shoulder) + 1.0F) : shape_coverage(edge); }

[[gnu::always_inline]] inline auto material_decoration::lined() const -> material_decoration {
    const material_decoration_step drawn = step == material_decoration_step_filled ? material_decoration_step_resist : step;
    return with<&material_decoration::color, &material_decoration::step, &material_decoration::thickness, &material_decoration::shoulder, &material_decoration::wiped, &material_decoration::luster>(
        *this, outline.color, drawn, outline.thickness, 0.5F * outline.width, material_guide{}, material_luster{.roughness = luster.roughness});
}

[[gnu::always_inline]] inline auto material_decoration::laid(const Dressed_clay before, const Motif_trace mark, const material_film film) const -> Dressed_clay {
    return by_reference([&]() __attribute__((always_inline)) -> Dressed_clay {
        const Glaze_mixture mixture = before.mixture;
        const bool glazed = film.thickness > 0.0F;
        const Dual<2> share = shape_coverage(mark.edge, bleeding);
        const float carried = spreading > 0.0F ? metal::max(share.value, metal::exp(metal::max(mark.edge.value, 0.0F) * (-M_LN2_F / spreading))) : share.value;
        const float depth = loaded(mark) * (step == material_decoration_step_filled && thickness <= 0.0F ? film.total() : thickness);
        const Pigment soaked = color.dissolved(mixture.reduction) * depth;
        const auto painted = [&](const bool dry) __attribute__((always_inline)) {
            const Surface_state clay = before.clay;
            const Pigment coat = color.dispersed(1.0F) * depth;
            const auto surface = recolored(clay.surface, mix(clay.bands(), (dry ? coat + soaked : coat).over(clay.bands()), share.value));
            return with<&Dressed_clay::clay, &Dressed_clay::mixture>(
                before, clay.with<&Surface_state::surface>(surface).raised(section(mark.edge) * thickness), dry ? mixture : with<&Glaze_mixture::under>(mixture, mixture.under + soaked * carried));
        };
        const auto filled = [&]() __attribute__((always_inline)) {
            const Glaze_mixture held = mixture.holding(color, film.ior, share.value);
            const auto tinged = with<&Glaze_mixture::under>(held, held.under + soaked * ((carried - share.value) * mixture.strength));
            return with<&Dressed_clay::mixture, &Dressed_clay::load>(before, tinged, mix(before.load, section(mark.edge) * (depth / film.total()), share));
        };
        const auto sunk = [&]() __attribute__((always_inline)) {
            const Dual<2> laid = share * depth;
            const Pigment coat = soaked * carried + color.dispersed(film.ior) * laid.value;
            const auto dipped = with<&Glaze_mixture::upper, &Glaze_mixture::laid>(mixture, mixture.upper + coat, mixture.laid + laid.value);
            return with<&Dressed_clay::mixture, &Dressed_clay::load>(before, dipped, before.load + laid * (1.0F / film.total()));
        };
        switch (step) {
        case material_decoration_step_under:
            return painted(!glazed);
        case material_decoration_step_resist:
            return with<&Dressed_clay::margin>(painted(true), min(before.margin, mark.edge));
        case material_decoration_step_filled:
            return glazed ? filled() : before;
        case material_decoration_step_in:
            return glazed ? sunk() : before;
        case material_decoration_step_over:
            return before;
        }
    });
}

[[gnu::always_inline]] inline auto material_decoration::fixed(const Surface_state glazed, const Dual<2> kept, const Motif_trace mark, const float ior, const float reduction) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const float load = loaded(mark);
        const Dual<2> raised = section(mark.edge) * thickness * kept;
        const shading_surface_properties under = glazed.surface;
        const float3 seen = metal::saturate(shading_surface_color(under) * metal::mix(float3(1.0F), under.coat.rgb, under.coat.a));
        const Band_spectrum ground = glazed.entered(Band_spectrum::reflecting(seen, under.metamerism), ior);
        const Band_spectrum body =
            ((color.dissolved(reduction) + color.dispersed(ior)) * (raised.value * load)).over(ground).mapped([&](const float4 within) { return saunderson_external(within, ior); });
        const auto enamel = with<&shading_surface_properties::metamerism,
            &shading_surface_properties::ior,
            &shading_surface_properties::conductor,
            &shading_surface_properties::film_weight,
            &shading_surface_properties::film_thickness,
            &shading_surface_properties::film_ior>(dielectric_surface(metal::saturate(body.color()), luster.roughness),
            body.metamerism(),
            ior,
            float4(float3(luster.metal), luster.metalness),
            float(luster.metalness * luster.cover > 0.0F),
            luster.cover,
            ior);
        const float covered = shape_coverage(mark.edge, bleeding).value * kept.value * (luster.metalness > 0.0F ? load : 1.0F);
        return glazed
            .with<&Surface_state::surface, &Surface_state::color_ior, &Surface_state::soaked>(
                phase_mixed(under, enamel, covered), glazed.color_ior_beside(ior, 0.0F, covered), glazed.soaked_beside(enamel, {}, 0.0F, glazed.pores.value, covered))
            .raised(raised);
    });
}

// --- [GLAZING]

[[gnu::always_inline]] inline auto material_ceramic_glazing::operator()(const Surface_state held) const -> Surface_state {
    enum Stream : uint { breaking = 1U, lining, covering = 16U };

    constexpr float flux = 1.5F;
    const Tile_frame frame = Tile_frame::of(held.unit, tile, seed, panel);
    const uint chosen = row_where(glazes, [&](const uint index) {
        const material_piece_selection pieces = glazes.first[index].pieces;
        return pieces.holds(held.unit, branch(seed, covering + index));
    });
    const Surface_state piece = held.with<&Surface_state::element, &Surface_state::stock>(frame.key, frame.fired_at(held));
    const auto decorated = [&](const Surface_state& traced, const bool fired, const auto start, const auto step) __attribute__((always_inline)) {
        return fold(Steps<field_rows_limit>(decorations.count), start, [&](const uint index, const auto before) __attribute__((always_inline)) {
            const material_decoration figure = decorations.first[index];
            const auto drawn = [&]() __attribute__((always_inline)) {
                const Motif_trace mark = figure.motif.traced(traced, frame);
                const auto painted = step(before, figure, mark);
                const Dual<2> width = uneven(traced.stock, figure.motif.reach, figure.outline.swelling, branch(figure.motif.seed, lining)) * figure.outline.width;
                return figure.outline.width > 0.0F ? step(painted, figure.lined(), Motif_trace{abs(mark.edge) - 0.5F * width, mark.place}) : painted;
            };
            return fired == (figure.step == material_decoration_step_over) && figure.motif.pieces.holds(held.unit, figure.motif.seed) ? drawn() : before;
        });
    };
    const auto dressed = [&](const Glaze_mixture& mixture, const material_film film) __attribute__((always_inline)) {
        return decorated(piece, false, Dressed_clay{piece, mixture}, [&](const Dressed_clay before, const material_decoration figure, const Motif_trace mark) __attribute__((always_inline)) {
            return figure.laid(before, mark, film);
        });
    };
    const auto enameled = [&](const Surface_state& ground, const Dual<2> kept, const float ior, const float reduction) __attribute__((always_inline)) {
        return decorated(ground, true, ground, [&](const Surface_state before, const material_decoration figure, const Motif_trace mark) __attribute__((always_inline)) {
            return figure.fixed(before, kept, mark, ior, reduction);
        });
    };
    const auto glazed = [&](const material_piece_glaze own) __attribute__((always_inline)) {
        const material_glaze glaze = own.glaze;
        const Fired_glaze fired = glaze.fired(frame.key, held.heat, held.age);
        const material_film film = fired.coat.film;
        const Dressed_clay bare = dressed(fired.mixture, film);
        const Dual<2> poured = max(bare.load + glaze.pour(piece.stock, glaze.melt.seed) * safe_div(1.0F, film.total()), 0.0F);
        const Film_laying laying = with<&Film_laying::place, &Film_laying::load, &Film_laying::margin, &Film_laying::fused>(
            laid_over(bare.clay, film), piece.stock, poured * (1.0F - own.bare(piece.stock)), bare.margin, 1.0F);
        const Surface_state coated =
            glaze.over(bare.clay.with<&Surface_state::edge>(frame.rim(held)), fired, laying, bare.mixture, [&](const Surface_state& glass, const Dual<2> kept) __attribute__((always_inline)) {
                return enameled(glass, kept, film.ior, fired.mixture.reduction);
            });
        const bool late = unit_draws(int4(as_type<int>(held.element), 0, 0, 0), branch(seed, breaking)).x < chipped;
        const Dual<2> broken = late ? held.unit.broken.field() : Dual<2>();
        return broken.value > 0.0F ? covered(coated, bare.clay, broken) : coated;
    };
    const Surface_state finished = chosen < glazes.count ? glazed(glazes.first[chosen]) : enameled(dressed({}, {}).clay, 1.0F, flux, 0.0F);
    const Surface_state face = finished.with<&Surface_state::element, &Surface_state::stock, &Surface_state::edge>(held.element, held.stock, held.edge);
    const Dual<2> open = unit_coverage(-held.edge);
    return open.value > 0.0F ? covered(face, held, open) : face;
}

#endif
