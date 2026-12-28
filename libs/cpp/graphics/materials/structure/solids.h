#pragma once

#include "constituents.h"
#include "fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/primitives.h"
#include "layering.h"
#include "roughness.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_solid_figures = 3, material_solid_inclusions = 2, material_solid_clefts = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_solid_constituent : uint32_t {
    material_solid_constituent_matrix,
    material_solid_constituent_inclusion,
    material_solid_constituent_crack,
    material_solid_constituent_count
} material_solid_constituent;

typedef struct SUBJECT(light) material_figure {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width and length of one cut, 0 wide for none and 0 long for one that runs on without end") USUAL(0.0F, 0.03F);
    float depth PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Rise of a crest above its seams, negative for hollows that meet in ridges") USUAL(-0.002F, 0.002F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across the cuts");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of every other row over the width of a cut");
    float flattening PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Straight flanks of a prism at -1, a lens at 0, flat tops above");
    float rounding PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Share of a cut that heat or wear rounds off at its seams") USUAL(0.0F, 0.5F);
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cuts in ranks at 0, strewn at 1");
    float spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of size, large cuts overrunning small ones");
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const uint field) const -> Dual<2>;
#endif
} material_figure;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_face {
    material_figure figures MEANING("Cuts of a roller, a hammer, an acid or a blast, added to each other")[material_solid_figures];
    material_roughness swell MEANING("Waves left where the face set, stretched the way it was drawn");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness between the cuts");
    uint32_t seed SEED("Draw of the face");
    STAGE
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location at, const uint field) const -> Dual<2>;
#endif
} material_face;

typedef struct ROLE(finish, 0.2F) SUBJECT(color) material_zoning {
    material_layering layers MEANING("Layers the body grew or was poured in");
    material_dispersion content MEANING("How the second substance gathers in layers, clouds, veils and strained places");
    material_constituent second MEANING("Substance dispersed in the body, or the body once it holds air");
    float share PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Mean load of that substance, 1 filling two thirds of the body");
    float skin PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth grown before the first of it came");
    float onset PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance over which it came");
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the thickness where growth from both faces met, 0 for growth from the near face alone");
    float apart PARAMETER(parameter_unit_one,
        0.0F,
        1.0F,
        "Share of the contrast between clouds drawn for each piece the cracks parted, 0 for clouds that run on through the cracks and 1 for pieces each clouded evenly");
    uint32_t seed SEED("Draw of the clouds");
#ifdef __METAL_VERSION__
    auto active(const float thickness) const -> bool { return share > 0.0F && thickness > 0.0F && second.stated(); }

    auto dispersed(const Surface_state held, const material_constituent first, const float thickness) const -> material_constituent;
#endif
    STAGE
} material_zoning;

typedef struct ROLE(finish, 0.1F) SUBJECT(light) material_inclusions {
    packed_float3 color COLOR("Color of a solid, linear Rec.709");
    float matter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of it that is matter, 0 for gas");
    float content PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the volume they take") USUAL(0.0F, 0.02F);
    float diameter PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Median breadth") USUAL(0.0001F, 0.01F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Octaves from the median breadth to the finest and coarsest") USUAL(0.0F, 2.0F);
    float elongation PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length over breadth, 0 for round ones");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction they are drawn out in");
    float disorder PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn from that direction");
    float shallowest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the first over the thickness");
    float deepest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the last over the thickness");
    float clustering PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Spread of the logarithm of the content between rich and poor places");
    float cluster PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Size of a rich place");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of an outline over its radius");
    uint32_t seed SEED("Draw of the melt");
    STAGE
} material_inclusions;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_clefts {
    material_fractures cracks;
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth the cracks reach below the face, 0 for none, a set that states its own depth ending there where it is less");
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crack that stayed open and turns light back");
    float hackle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the largest steps a crack leaves as it runs");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length of a step along the run over its width");
    float fraying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth over which a crack ends in tongues");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of that share between open and healed places");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the cut where a crack meets the face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of its walls, 0 for a clean break that mirrors what stands behind it") USUAL(0.0F, 0.3F);
#ifdef __METAL_VERSION__
    template <typename Older>
    auto over(const Surface_state held, const material_constituent host, const Older older) const -> Surface_state;
#endif
    STAGE
} material_clefts;

typedef struct ROLE(finish, 0.5F) SUBJECT(form) material_backing {
    packed_float3 color COLOR("Color of what lies in a clear body or against its far face, as a gnat in amber, water under ice or paint behind glass, linear Rec.709");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light through the body that lands on it, 0 leaving the body clear to see through");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth it lies at below the near face, 0 against the far one") USUAL(0.0F, 0.05F);
    STAGE
} material_backing;

typedef struct ROLE(substance, 0.2F) SUBJECT(light) material_solid {
    material_constituent matrix;
    metal_colorant_rows pigments MEANING("Pigments stirred into it, each by its share of the volume");
    material_zoning zoning;
    material_inclusions inclusions MEANING("What hangs in it: bubbles, stones, matter it swallowed")[material_solid_inclusions];
    material_clefts clefts MEANING("Cracks seen through it")[material_solid_clefts];
    material_face faces MEANING("Near face and far face")[2];
    material_roughness cords MEANING("Streaks of unequal melt, their height the path they add through the body");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness between the faces") USUAL(0.002F, 0.1F);
#ifdef __METAL_VERSION__
    auto formed(const Surface_state held, const Dual<2> relief = 0.0F) const -> Surface_state;

    template <uint Count = material_solid_clefts, typename Body>
    auto cleaved(const Surface_state held, const Body body) const -> Surface_state;
#endif
    STAGE
} material_solid;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Stage, uint Count>
static inline auto operator>>(const Surface_state held, const Stage (&stages)[Count]) -> Surface_state {
    return fold(Steps<Count>(), held, [&](const uint index, const Surface_state before) { return stages[index](before); });
}

// --- [GROWTH]

static inline auto grown_over(const Surface_state held, const Dual<2> rise) -> Surface_state {
    const float thickness = held.surface.thickness;
    return held.with<&Surface_state::surface>(with<&metal_surface_properties::thickness>(held.surface, metal::max(thickness + rise.value, 0.0F) * float(thickness > 0.0F))).raised(rise);
}

// --- [SURFACE_TEXTURE]

inline auto material_figure::operator()(const Surface_location at, const uint field) const -> Dual<2> {
    constexpr float sharpest = 0x1p-6F;
    constexpr float fading = 4.0F;
    const float window = 1.5F - 0.5F * scatter;
    const float2 heading = bearing(direction);
    const float2 rate = safe_div(float2(1.0F), float2(pitch));
    const Dual<2> across = plane_axis(at, heading) * rate.x;
    const Dual<2> along = plane_axis(at, float2(-heading.y, heading.x)) * rate.y;
    const auto impressed = [&] {
        const float ended = float(rate.y > 0.0F);
        const float crest = 2.0F + flattening;
        const float softness = metal::max(0.25F * rounding, sharpest);
        const float unmet = -1.0F - 0.5F * spread;
        const auto joined = [&](const Dual<2> a, const Dual<2> b) { return max(a, b) + log(exp(abs(a - b) * (-1.0F / softness)) + 1.0F) * softness; };
        const auto near = [&](const Dual<2> offset) {
            const Dual<2> inside = saturate((1.0F - abs(offset) * (1.0F / window)) * fading);
            return inside * inside * (3.0F - inside * 2.0F);
        };
        const Dual<2> met = fold(Steps<9U>(ended > 0.0F ? 9U : 3U), Dual<2>(unmet), [&](const uint index, const Dual<2> held) {
            const float row = metal::floor(along.value) + ended * (float(index / 3U) - 1.0F);
            const float shift = stagger * (row - 2.0F * metal::floor(0.5F * row));
            const float column = metal::floor(across.value - shift) + float(index % 3U) - 1.0F;
            const float4 draw = unit_draws(int4(int(column), int(row), 0, 0), field) - 0.5F;
            const Dual<2> x = across - (column + 0.5F + shift + scatter * draw.x);
            const Dual<2> y = (along - (row + 0.5F + scatter * draw.y)) * ended;
            return joined(held, (spread * draw.z - powr(x * x + y * y, 0.5F * crest) - unmet) * near(x) * near(y) + unmet);
        });
        const float seen = frequency_clamp(metal::max(metal::length(across.slope), metal::length(along.slope)));
        const float power = depth * depth * 4.0F * crest * crest / (2.0F * crest - 1.0F);
        return (met * metal::exp2(crest) + 1.0F) * (seen * depth) + hidden(across, power, seen) + hidden(along, power, seen);
    };
    return depth != 0.0F && rate.x > 0.0F ? impressed() : Dual<2>();
}

inline auto material_face::operator()(const Surface_location at, const uint field) const -> Dual<2> {
    return fold(Steps<material_solid_figures>(), swell(at, field), [&](const uint index, const Dual<2> held) { return held + figures[index](at, branch(field, index + 1U)); });
}

inline auto material_face::operator()(const Surface_state held) const -> Surface_state {
    return grown_over(held.with<&Surface_state::surface>(with<&metal_surface_properties::roughness>(held.surface, roughness)), (*this)(held.site, seed));
}

// --- [INTERNAL_STRUCTURE]

inline auto material_zoning::dispersed(const Surface_state held, const material_constituent first, const float thickness) const -> material_constituent {
    const float side = metal::max(-held.edge.value, 0.0F);
    const float3 inward = -held.stock.normal();
    const uint piece = held.pieces.finest().key;
    const float contrast = content.clouds.contrast;
    const float parted = piece != 0U ? apart : 0.0F;
    const auto within = with<&material_dispersion::clouds>(content, with<&material_cloud::contrast>(content.clouds, contrast * metal::sqrt(1.0F - parted)));
    const float amount = parted > 0.0F ? share * lognormal(contrast * metal::sqrt(parted), normal_quantile(unit_draws(piece, seed, 9U).x)) : share;
    const auto laden = [&](const float load) { return mixed<Mixing::intimate>(first, second, -expm1(-amount * load)); };
    const auto layered = [&](const float3 step, const float depth, const float width) {
        const float near = metal::min(depth, side);
        const float front = closing > 0.0F && closing < 1.0F ? metal::min(near, (thickness - depth) * closing / (1.0F - closing)) : near;
        const auto block = with<&Strata_point::passed>(Strata_point::framed(layers.attitude, held.stock.shifted(step)), inward * width);
        return laden(smootherstep(skin, skin + onset, front) * within.content(layers, layers.restored(block), held.strain.field(), seed).value);
    };
    return read_through(laden(1.0F), inward, thickness, 0.0F, layered);
}

inline auto material_zoning::operator()(const Surface_state held) const -> Surface_state {
    const float thickness = held.surface.thickness;
    return active(thickness) ? held.with<&Surface_state::surface>(dispersed(held, material_constituent::of(held.surface), thickness).filling(held.surface, thickness)) : held;
}

inline auto material_inclusions::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint grades = 3U;
    constexpr float ripened_area = 2.0F / 3.0F;
    constexpr float ripened_volume = 3.0F / 16.0F * M_PI_F;
    constexpr float shadow_of_ball = 1.5F;

    struct Suspension {
        Embedded_body seen;
        float displaced MEANING("Meters of the body that gas stands in place of") = 0.0F;
        float3 absorption = 0.0F;
        float3 scattering = 0.0F;
    };

    const Surface_location at = held.stock;
    const Clear_matter host = Clear_matter::of(held.surface);
    const Gas_wall wall{host.medium.index()};
    const float body = host.thickness;
    const float bounded = 1.0F + farthest_deviation * raggedness;
    const float drawn_out = 1.0F + elongation;
    const auto suspended = [&] {
        const float falloff = metal::exp2(spread);
        const float largest = diameter * falloff;
        const float filling = content / float(grades) * metal::max(deepest - shallowest, 0.0F) * uneven(at, cluster, clustering, branch(seed, 2U)).value;
        const float share = shadow_of_ball * filling * body * drawn_out * bounded * bounded / (ripened_volume * largest) * (1.0F + falloff + falloff * falloff);
        const auto stray = [&](const uint lane) { return raggedness > 0.0F ? raggedness * rough(at, diameter, brownian, branch(branch(seed, 3U), lane)).value : 0.0F; };
        const float2 strayed(stray(0U), stray(1U));
        const float3 shown = metal::mix(float3(1.0F), float3(color), matter);
        const float stopping = metal::mix(wall.turned(), 1.0F, matter);
        const auto swallowed = [&](const Suspension over, const Boolean_element<2> place) {
            const auto lying = rotation(-direction - disorder * (2.0F * place.draw.y - 1.0F)) * place.local;
            const float ripe = bounded * metal::rsqrt(metal::max(1.0F - place.draw.x * place.draw.x, FLT_EPSILON));
            const Dual<2> rim = length(lying[0] * ripe + strayed.x, lying[1] * (ripe * drawn_out) + strayed.y);
            const float covered = shape_coverage(rim - 1.0F).value;
            const float turned = wall.turned(rim);
            const float below = body * metal::mix(shallowest, deepest, place.draw.z);
            const float chord = 2.0F * place.radius / (ripe * drawn_out) * metal::sqrt(metal::max(1.0F - rim.value * rim.value, 0.0F));
            return with<&Suspension::seen, &Suspension::displaced>(
                over, over.seen.behind(float3(color), matter * covered, below).behind(float3(1.0F), (1.0F - matter) * turned, below), over.displaced + (1.0F - matter) * (covered - turned) * chord);
        };
        const auto sifted = [&](const Suspension over, const Suspension drawn_in, const Boolean_level sieve) -> Suspension {
            const float met = (1.0F - sieve.seen) * sieve.share * ripened_area / (drawn_out * bounded * bounded);
            const Embedded_body found = over.seen.over(drawn_in.seen, sieve.seen);
            return {
                host.laid ? found.behind(shown, -expm1(-met) * stopping, 0.5F * (shallowest + deepest) * body) : found,
                over.displaced + sieve.seen * drawn_in.displaced,
                over.absorption + met / body * matter * (1.0F - float3(color)),
                over.scattering + met / body * stopping * shown
            };
        };
        const Suspension found = boolean_fold<2>(
            Boolean_model{.share = share, .size = largest * drawn_out * bounded, .ratio = 1.0F / falloff, .falloff = falloff, .levels = grades}, at, branch(seed, 4U), Suspension{}, swallowed, sifted);
        const auto clouded = [&] {
            const material_constituent clean = host.medium.solved();
            const auto mixture = clean.attenuating(float3(clean.absorption) + found.absorption, (1.0F - clean.asymmetry) * float3(clean.scattering) + found.scattering, 0.0F);
            return mixture.filling(held.surface, metal::max(body - found.displaced, 0.0F));
        };
        const bool changes = !host.laid && (found.displaced > 0.0F || metal::any(found.absorption + found.scattering > 0.0F));
        return found.seen.seen_in(changes ? held.with<&Surface_state::surface>(clouded()) : held, material_solid_constituent_inclusion);
    };
    return content > 0.0F && diameter > 0.0F && body > 0.0F ? suspended() : held;
}

template <typename Older>
inline auto material_clefts::over(const Surface_state held, const material_constituent host, const Older older) const -> Surface_state {
    struct Veiled {
        Fractured face;
        Embedded_body seen;
        Dual<2> cut;
    };

    const bool active = depth > 0.0F && cracks.network.active();
    const auto cracked = [&] {
        const float ragged = fraying / farthest_deviation;
        const float reach = depth * (1.0F + fraying);
        const Fracture_frame frame = framed(cracks, held, reach);
        const float3 pole = -held.stock.normal();
        const Fractured sound{.edge = INFINITY, .stock = held.stock, .gathering = frame.gathering, .gap = frame.gap};
        const auto veiled = [&](const Fracture_approach near, const float radius, const Veiled before) {
            const Fractured found = opened(cracks, frame, near, radius, before.face);
            const Fractured face = before.face.joined(found, radius);
            const float facing = -metal::dot(found.normal, pole);
            const float run = (found.edge.value + found.opening.value) / metal::max(facing, FLT_EPSILON);
            const float deep = metal::min(depth, found.deep);
            const auto sheet = [&] {
                const float3 strike = safe_normalize(metal::cross(found.normal, pole));
                const float3 dip = metal::cross(found.normal, strike);
                const auto sheet_axes = metal::transpose(metal::float3x3(strike, dip * (1.0F / (1.0F + stretch)), float3(0.0F)));
                const Surface_location place = sheet_axes * held.stock.moved(pole, (found.edge + found.opening) * (1.0F / metal::max(facing, FLT_EPSILON)));
                const auto stepped = [&](const uint lane) { return rough(place, hackle, cracks.network.walls.hurst, branch(branch(cracks.network.seed, 60U + lane), found.name)).value; };
                const float ended = 1.0F - smootherstep(1.0F - fraying, 1.0F, run / deep + ragged * stepped(0U));
                return ended * air_gap_reflectance(metal::sqrt(1.0F - facing * facing) / facing, host.index()) * metal::saturate(air * (1.0F + contrast * stepped(1U)));
            };
            const auto seen = [&] {
                const Dual<2> line = shape_coverage(found.edge) * found.presence;
                const Dual<2> sharp = max(before.cut, line);
                const Dual<2> cut = radius > 0.0F ? max(sharp, shape_coverage(face.edge) * face.presence) : sharp;
                const float share = facing > 0.0F && run < deep * (1.0F + fraying) ? found.presence.value * sheet() : 0.0F;
                return Veiled{face, before.seen.behind(float3(1.0F), air * (line.value + (cut.value - sharp.value)), 0.0F).behind(float3(1.0F), share, run), cut};
            };
            return found.presence.value > 0.0F ? seen() : Veiled{face, before.seen, before.cut};
        };
        const auto all = fractures(cracks.network, frame, Veiled{sound, {}, {}}, veiled);
        return Veiled{displaced(cracks, frame, all.piece, all.state.face), all.state.seen, all.state.cut};
    };
    const Veiled split = active ? cracked() : Veiled{.face = {.stock = held.stock}};
    const Surface_pieces pieces = active ? parted_by(cracks, held.pieces, split.face, depth, roughness) : held.pieces;
    const Surface_state body = older(held.with<&Surface_state::stock, &Surface_state::pieces>(split.face.stock, pieces));
    const auto exposed = [&] {
        const auto& filling = cracks.filling;
        const bool treated = filling.body.stated() || filling.core.stated() || filling.margin.stated() || filling.alteration_strength * filling.alteration_reach > 0.0F || filling.open > 0.0F
                             || cracks.chips.active() || cracks.motion.curl * cracks.motion.curl_reach != 0.0F;
        const auto sealed = [&] { return mineralized(body, filled(cracks, split.face), uint2(material_solid_constituent_crack)); };
        return grown_over(split.seen.seen_in(treated ? sealed() : body, material_solid_constituent_crack), split.cut * -groove);
    };
    return active ? exposed() : body;
}

inline auto material_clefts::operator()(const Surface_state held) const -> Surface_state {
    return over(held, material_constituent::of(held.surface), [](const Surface_state body) { return body; });
}

// --- [LAYERING]

[[gnu::always_inline]] inline auto material_backing::operator()(const Surface_state held) const -> Surface_state {
    const auto laid = [&] {
        const auto& body = held.surface;
        const float landed = body.transmission.a * share;
        const float below = depth > 0.0F ? metal::min(depth, body.thickness) : body.thickness;
        const auto clear = with<&metal_surface_properties::transmission>(body, float4(body.transmission.rgb, safe_div(body.transmission.a - landed, 1.0F - landed)));
        return held.with<&Surface_state::surface>(clear)
            .replaced(immersed(body, float3(color), Clear_matter::of(body), below), landed, held.constituent)
            .with<&Surface_state::height>(select(held.height, held.coat - below, landed > 0.5F));
    };
    return share * held.surface.transmission.a * held.surface.thickness > 0.0F ? laid() : held;
}

inline auto material_solid::formed(const Surface_state held, const Dual<2> relief) const -> Surface_state {
    const Dual<2> front = faces[0](held.stock, faces[0].seed);
    const Dual<2> back = faces[1](held.stock, branch(faces[1].seed, uint(material_solid_figures) + 1U));
    const float streak = cords(held.stock, branch(faces[1].seed, uint(material_solid_figures) + 2U)).value;
    const float whole = metal::max(thickness + relief.value + front.value + back.value + streak, 0.0F);
    const material_constituent stirred = matrix.pigmented(pigments);
    const material_constituent medium = zoning.active(whole) ? zoning.dispersed(held, stirred, whole) : stirred.solved();
    const auto through = [&] {
        const float3 passed = metal::exp(-whole * medium.extinction());
        const auto sheet = shading::Sheet::clear(float3(surface_index_reflect(medium.ior)), passed);
        const float returned = luminance(sheet.transmitted * passed);
        return returned / (1.0F + returned);
    };
    const auto apart = [&](const int axis) { return metal::any(front.slope_covariance[axis] != back.slope_covariance[axis]); };
    const float rear = whole > 0.0F && (faces[0].roughness != faces[1].roughness || apart(0) || apart(1)) ? through() : 0.0F;
    const auto face = dielectric_surface(float3(1.0F), mixed_roughness(faces[0].roughness, faces[1].roughness, rear));
    const Dual<2> seen = with<&Dual<2>::slope_covariance>(front, front.slope_covariance * (1.0F - rear) + back.slope_covariance * rear);
    return held.raised(relief + seen).with<&Surface_state::surface, &Surface_state::constituent>(medium.filling(face, whole), uint(material_solid_constituent_matrix)) >> inclusions;
}

template <uint Count, typename Body>
inline auto material_solid::cleaved(const Surface_state held, const Body body) const -> Surface_state {
    if constexpr (Count == 0U) {
        return body(held);
    } else {
        const auto older = [&](const Surface_state before) { return cleaved<Count - 1U>(before, body); };
        const Surface_state cut = clefts[Count - 1U].over(held, matrix, older);
        return cut.with<&Surface_state::stock>(held.stock);
    }
}

inline auto material_solid::operator()(const Surface_state held) const -> Surface_state {
    const float left = thickness > 0.0F ? metal::max(thickness - held.surroundings.worn.value, FLT_EPSILON) : 0.0F;
    return cleaved(held, [&, body = with<&material_solid::thickness>(*this, left)](const Surface_state stock) { return body.formed(stock); });
}

#endif
