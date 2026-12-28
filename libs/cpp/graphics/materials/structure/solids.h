#pragma once

#include "constituents.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/breakage/fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/primitives.h"
#include "layering.h"
#include "roughness.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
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
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_solid_figures = 3, material_solid_inclusions = 2, material_solid_clefts = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_solid_constituent : uint32_t {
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
    auto operator()(const Surface_location& at, const uint field) const -> Dual<2>;
#endif
} material_figure;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_face {
    material_figure figures MEANING("Cuts of a roller, a hammer, an acid or a blast, added to each other")[material_solid_figures];
    material_roughness swell MEANING("Waves left where the face set, stretched the way it was drawn");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness between the cuts");
    uint32_t seed SEED("Draw of the face");
    STAGE
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location& at, const uint field) const -> Dual<2>;

    MEANING("The body with its face that much higher, and thicker by it where light passes through") [[gnu::always_inline]] static auto thickened(const Surface_state held, const Dual<2> rise)
        -> Surface_state {
        const float thickness = held.surface.thickness;
        return held.with<&Surface_state::surface>(with<&shading_surface_properties::thickness>(held.surface, metal::max(thickness + rise.value, 0.0F) * float(thickness > 0.0F))).raised(rise);
    }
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

    auto dispersed(const Surface_state& held, const material_constituent first, const float thickness) const -> material_constituent;
#endif
    STAGE
} material_zoning;

typedef struct ROLE(finish, 0.1F) SUBJECT(light) material_inclusions {
    material_packing bodies MEANING("Their sizes, shape, crowding and share of the volume. A deeper cut and another side of the piece show the same ones");
    material_constituent matter MEANING("Substance of a solid one, gas where it states none");
    float stretch PARAMETER(
        parameter_unit_one, 0.0F, 50.0F, "Length of a body the way the melt was drawn over that of the packing, as packed up to 1. It turns bodies that lie any way toward that one") USUAL(1.0F, 8.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the melt was drawn in");
    float shallowest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the first over the thickness");
    float deepest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the last over the thickness");
    STAGE
} material_inclusions;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_clefts {
    material_fractures cracks;
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth the cracks reach below the face, 0 for none, a set that states its own depth ending there where it is less");
    float air PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a crack that stayed open and mirrors, the rest healed");
    float hackle PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the largest steps a crack leaves as it runs");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 50.0F, "Further length of a step along the run over its width");
    float fraying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth over which a crack ends in tongues");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of that share between open and healed places");
    float groove PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of the cut where a crack meets the face");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of its walls, 0 for a clean break that mirrors what stands behind it") USUAL(0.0F, 0.3F);
#ifdef __METAL_VERSION__
    template <typename Older>
    auto over(const Surface_state held, const Older older) const -> Surface_state;

private:
    auto parted(const Surface_state held, const struct Fractured& found) const -> Surface_state;
    auto opened(const Surface_state body, const struct Fractured& found) const -> Surface_state;

public:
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
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Thickness between the faces") USUAL(0.002F, 0.1F);
    shading_pigment_share_rows pigments MEANING("Pigments stirred into it, each by its share of the volume");
    material_zoning zoning;
    material_inclusions inclusions MEANING("What hangs in it: bubbles, stones, matter it swallowed")[material_solid_inclusions];
    material_clefts clefts MEANING("Cracks seen through it")[material_solid_clefts];
    material_face faces MEANING("Near face and far face")[2];
    material_roughness cords MEANING("Streaks of unequal melt, their height the path they add through the body");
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
[[gnu::always_inline]] static inline auto operator>>(const Surface_state held, const Stage (&stages)[Count]) -> Surface_state {
    return fold(Steps<Count>(), held, [&](const uint index, const Surface_state& before) __attribute__((always_inline)) { return stages[index](before); });
}

// --- [SURFACE_TEXTURE]

inline auto material_figure::operator()(const Surface_location& at, const uint field) const -> Dual<2> {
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
        const float steepness = metal::exp2(crest);
        const float ways = 1.0F + ended;
        const float strewn = metal::exp(0.05F * crest * (crest + 1.0F) * scatter * scatter);
        const float fallen = strewn * ways / (crest + ways) * metal::powr(1.0F + ended / 3.0F, 0.5F * crest);
        const float level = 1.0F - fallen + steepness * ways * (softness * softness + 0.045F * spread * spread);
        return ((met * steepness + 1.0F - level) * seen + level) * depth + unresolved_slopes(across, power, seen) + unresolved_slopes(along, power, seen);
    };
    return depth != 0.0F && rate.x > 0.0F ? impressed() : Dual<2>();
}

inline auto material_face::operator()(const Surface_location& at, const uint field) const -> Dual<2> {
    return fold(Steps<material_solid_figures>(), swell(at, field), [&](const uint index, const Dual<2> held) { return held + figures[index](at, branch(field, index + 1U)); });
}

[[gnu::always_inline]] inline auto material_face::operator()(const Surface_state held) const -> Surface_state {
    return thickened(held.with<&Surface_state::surface>(with<&shading_surface_properties::roughness>(held.surface, roughness)), (*this)(held.site, seed));
}

// --- [INTERNAL_STRUCTURE]

inline auto material_zoning::dispersed(const Surface_state& held, const material_constituent first, const float thickness) const -> material_constituent {
    const float side = metal::max(-held.edge.value, 0.0F);
    const float3 inward = -held.stock.normal();
    const uint piece = held.pieces.finest().key;
    const float contrast = content.clouds.contrast;
    const float parted = piece != 0U ? apart : 0.0F;
    const auto within = with<&material_dispersion::clouds>(content, with<&material_cloud::contrast>(content.clouds, contrast * metal::sqrt(1.0F - parted)));
    const float amount = parted > 0.0F ? share * lognormal(contrast * metal::sqrt(parted), normal_quantile(unit_draws(piece, seed, 9U).x)) : share;
    const auto laden = [&](const float load) { return mixed(first, second, -expm1(-amount * load)); };
    const auto layered = [&](const float3 step, const float depth, const float width) {
        const float near = metal::min(depth, side);
        const float front = closing > 0.0F && closing < 1.0F ? metal::min(near, (thickness - depth) * closing / (1.0F - closing)) : near;
        const auto block = with<&Strata_point::passed>(Strata_point::framed(layers.attitude, held.stock.shifted(step)), inward * width);
        return laden(smootherstep(skin, skin + onset, front) * within.content(layers, layers.restored(block), held.strain.field(), seed).value);
    };
    return read_through(laden(1.0F), inward, thickness, 0.0F, layered);
}

[[gnu::always_inline]] inline auto material_zoning::operator()(const Surface_state held) const -> Surface_state {
    const float thickness = held.surface.thickness;
    return active(thickness) ? held.with<&Surface_state::surface>(dispersed(held, material_constituent::of(held.surface), thickness).filling(held.surface, thickness)) : held;
}

[[gnu::always_inline]] inline auto material_inclusions::operator()(const Surface_state held) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Clear_matter host = Clear_matter::of(held.surface);
        const float body = host.thickness;
        const float3 inward = -held.stock.normal();
        const auto drawn = lay_axes(direction, stretch);
        const float rate = metal::length(drawn * inward);
        const auto suspended = [&]() __attribute__((always_inline)) {
            const float above = shallowest * body;
            const bool solid = matter.stated();
            const float3 color = solid ? float3(matter.solved().color) : float3(1.0F);
            const Gas_wall wall{host.medium.index(), metal::mix(1.0F, bodies.shape.proportions(0.5F).y, bodies.alignment) / rate};
            const auto crossed = [&](const Embedded_body& seen, const Dual<2> edge, const float breadth, const float top, const float visible, const float share) {
                const float below = above + top / rate;
                const auto stone = [&] { return below * seen.light.a < seen.depth ? Embedded_body{}.behind(color, share, below).over(seen, 1.0F) : seen.behind(color, share, below); };
                const auto bubble = [&] {
                    const Dual<2> rim = max(1.0F + edge * (2.0F / breadth), 0.0F);
                    const float chord = wall.steepness * breadth * metal::sqrt(metal::max(1.0F - rim.value * rim.value, 0.0F));
                    return seen.clouded(color, wall.turned(rim) * visible, below, share * metal::min(chord, metal::max(deepest * body - below, 0.0F)));
                };
                const auto cloud = [&] { return seen.clouded(color, solid ? share : 1.0F - metal::powr(1.0F - share, wall.turned()), below); };
                return share <= 0.0F ? seen : breadth <= 0.0F ? cloud() : solid ? stone() : bubble();
            };
            const Surface_location start = drawn * held.stock.shifted(inward * above);
            const Embedded_body seen = bodies.met<true>(start, {.settings = {.recess = rate * (deepest * body - above)}}, Even_content{}, 1.0F, crossed);
            return seen.seen_in(held, material_solid_constituent_inclusion);
        };
        return bodies.volume * bodies.grading.coarsest() * body * rate > 0.0F && deepest > shallowest ? suspended() : held;
    });
}

[[gnu::always_inline]] inline auto material_clefts::parted(const Surface_state held, const Fractured& found) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const auto healed = [&](const Surface_wall wall) {
            const Dual<2> away = wall.distance.field();
            const float3 across = safe_normalize(reciprocal_steps(held.stock) * away.slope);
            const Surface_location place = held.stock.moved(across, away * (1.0F / (1.0F + stretch) - 1.0F));
            const auto stepped = [&](const uint lane) {
                return hackle > 0.0F ? rough(place, patch_wavelength * hackle, cracks.network.walls.hurst, branch(branch(cracks.network.seed, 60U), lane)).value : 0.0F;
            };
            const auto patched = [&] {
                return with<&Surface_wall::roughness, &Surface_wall::depth, &Surface_wall::share>(wall,
                    roughness,
                    wall.from + (metal::min(wall.depth, depth) - wall.from) * metal::saturate(1.0F - fraying * (0.5F + stepped(0U) / farthest_deviation)),
                    wall.share * metal::saturate(air * (1.0F + contrast * stepped(1U))));
            };
            return metal::isfinite(away.value) ? patched() : wall;
        };
        const Surface_wall wall = healed(found.nearest);
        const Fractured face = with<&Fractured::nearest, &Fractured::shape>(found, wall, with<&Surface_piece::wall>(found.shape, healed(found.shape.wall)));
        const Surface_pieces separated = parted_by(cracks, held.pieces, face, depth).cracked(wall);
        const auto& set = cracks.network;
        const auto buried = [&]() __attribute__((always_inline)) {
            const Fracture_frame block = Fracture_frame::of(cracks, held);
            return fold(Steps<material_fracture_sheets>(set.sheets), separated, [&](const uint generation, const Surface_pieces& seen) __attribute__((always_inline)) {
                const Fracture_sheets laid = Fracture_sheets::of(block, set, generation);
                const auto& frame = laid.frame;
                const float3 inward = frame.rate * -held.stock.normal();
                const float3 end = frame.at + depth * inward;
                const float first = metal::ceil(metal::min(frame.at.x, end.x) / laid.size.x - 0.5F - laid.bound);
                const float last = metal::floor(metal::max(frame.at.x, end.x) / laid.size.x - 0.5F + laid.bound);
                const float visible = frequency_clamp(frame.blur / laid.size.x);
                const auto column = [&](const uint index, const Surface_pieces& before) __attribute__((always_inline)) {
                    const int layer = int(first) + int(index);
                    const float2 shift = unit_draws(int4(frame.homed(layer), 0, 0, Fracture_sheets::shift), laid.seed).xy;
                    const float2 start = frame.at.yz / laid.size.yz + shift;
                    const float2 finish = end.yz / laid.size.yz + shift;
                    const int2 low = int2(metal::floor(metal::min(start, finish)));
                    const uint2 count = uint2(int2(metal::floor(metal::max(start, finish))) - low + 1);
                    const auto cell = [&](const uint entry, const Surface_pieces& prior) __attribute__((always_inline)) {
                        const float2 center = float2(low + int2(uint2(entry % count.x, entry / count.x))) + 0.5F;
                        const float2 place = (center - shift) * laid.size.yz;
                        const auto sheet = laid.at(set, layer, place);
                        const auto disc = [&]() __attribute__((always_inline)) {
                            const float2 scale(sheet.inverse(), sheet.shallow);
                            const float2 offset = (sheet.run + (frame.at.yz - place)) * scale - float2(sheet.flaw / sheet.run_out, 0.0F);
                            const float2 travel = inward.yz * scale;
                            const Quadratic_roots ends = quadratic_roots(float3(metal::length_squared(travel), metal::dot(offset, travel), metal::length_squared(offset) - 1.0F));
                            const float2 span = ends.at;
                            const float until = metal::min(span.y, depth);
                            const auto lodged = [&]() __attribute__((always_inline)) {
                                const float middle = 0.5F * (span.x + until);
                                const float2 along = sheet.run + (frame.at.yz - place) + middle * inward.yz;
                                const auto course = [&](const float2 to) { return sheet.course(float2(to.x, along.y)); };
                                const auto here = course(along);
                                const bool reached = !sheet.connected || laid.reaches(set, layer, sheet, float2(place.x, frame.at.z + middle * inward.z), sheet.origin, along.x, sheet.bow, course);
                                const float offside = frame.at.x + middle * inward.x - here.center;
                                const auto near = frame.approached(Fracture_frame::Route::straight(offside), offside, float3(1.0F, -here.climb, -sheet.dip), {});
                                const Surface_wall met = near.wall.standing(held.stock).raised(middle);
                                const Surface_wall inside =
                                    healed(with<&Surface_wall::from, &Surface_wall::depth, &Surface_wall::share>(met, span.x, until, sheet.open.value * visible * metal::saturate(here.closing)));
                                return reached && inside.depth > inside.from ? prior.cracked(inside) : prior;
                            };
                            return ends.discriminant > 0.0F && span.x > 0.0F && until > span.x ? lodged() : prior;
                        };
                        return sheet.open.value * sheet.run_out > 0.0F ? disc() : prior;
                    };
                    return fold(Steps<64U>(count.x * count.y), before, cell);
                };
                return visible > 0.0F && metal::length_squared(inward.yz) > 0.0F ? fold(Steps<32U>(last - first + 1.0F), seen, column) : seen;
            });
        };
        return held.with<&Surface_state::stock, &Surface_state::pieces>(found.stock, set.sized() && set.sheets > 0U && set.ligament < 1.0F && set.size().z * air > 0.0F ? buried() : separated);
    });
}

[[gnu::always_inline]] inline auto material_clefts::opened(const Surface_state body, const Fractured& found) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Dual<2> mouth = found.presence.value > 0.0F ? found.presence * found.within(found.opening) : Dual<2>();
        return material_face::thickened(mineralized(body, filled(cracks, found), uint2(uint(material_solid_constituent_crack))), mouth * -groove);
    });
}

template <typename Older>
[[gnu::always_inline]] inline auto material_clefts::over(const Surface_state held, const Older older) const -> Surface_state {
    const bool splits = depth > 0.0F && cracks.network.active();
    const Fractured found = splits ? fractures(cracks, held) : Fractured{};
    const Surface_state body = older(splits ? parted(held, found) : held);
    return splits ? opened(body, found) : body;
}

[[gnu::always_inline]] inline auto material_clefts::operator()(const Surface_state held) const -> Surface_state {
    return over(held, [](const Surface_state body) __attribute__((always_inline)) { return body; });
}

// --- [LAYERING]

[[gnu::always_inline]] inline auto material_backing::operator()(const Surface_state held) const -> Surface_state {
    const auto& body = held.surface;
    const float below = depth > 0.0F ? metal::min(depth, body.thickness) : body.thickness;
    return share * body.transmission.a * below > 0.0F ? Embedded_body{}.behind(float3(color), share, below).seen_in(held, held.constituent) : held;
}

[[gnu::always_inline]] inline auto material_solid::formed(const Surface_state held, const Dual<2> relief) const -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        const Dual<2> front = faces[0](held.stock, faces[0].seed);
        const Dual<2> back = faces[1](held.stock, branch(faces[1].seed, uint(material_solid_figures) + 1U));
        const float streak = cords(held.stock, branch(faces[1].seed, uint(material_solid_figures) + 2U)).value;
        const float whole = metal::max(thickness + relief.value + front.value + back.value + streak, 0.0F);
        const material_constituent stirred = matrix.pigmented(pigments);
        const material_constituent medium = zoning.active(whole) ? zoning.dispersed(held, stirred, whole) : stirred.solved();
        const auto through = [&] {
            const float3 passed = metal::exp(-whole * (float3(medium.absorption) + float3(medium.scattering)));
            const auto sheet = graphics::shading::Sheet::clear(float3(shading_surface_index_reflect(medium.ior)), passed);
            const float returned = luminance(sheet.transmitted * passed);
            return returned / (1.0F + returned);
        };
        const auto apart = [&](const int axis) { return metal::any(front.slope_covariance[axis] != back.slope_covariance[axis]); };
        const float rear = whole > 0.0F && (faces[0].roughness != faces[1].roughness || apart(0) || apart(1)) ? through() : 0.0F;
        const auto face = dielectric_surface(float3(1.0F), mixed_roughness(faces[0].roughness, faces[1].roughness, rear));
        const Dual<2> seen = with<&Dual<2>::slope_covariance>(front, front.slope_covariance * (1.0F - rear) + back.slope_covariance * rear);
        return held.raised(relief + seen)
                   .with<&Surface_state::surface, &Surface_state::color_ior, &Surface_state::soaked, &Surface_state::constituent>(
                       medium.filling(face, whole), pigments.count > 0U ? medium.index() : 1.0F, graphics::shading::Soaked_face{}, uint(material_solid_constituent_matrix))
               >> inclusions;
    });
}

template <uint Count, typename Body>
[[gnu::always_inline]] inline auto material_solid::cleaved(const Surface_state held, const Body body) const -> Surface_state {
    if constexpr (Count == 0U) {
        return body(held);
    } else {
        const auto older = [&](const Surface_state before) __attribute__((always_inline)) { return cleaved<Count - 1U>(before, body); };
        const Surface_state cut = clefts[Count - 1U].over(held, older);
        return cut.with<&Surface_state::stock>(held.stock);
    }
}

[[gnu::always_inline]] inline auto material_solid::operator()(const Surface_state held) const -> Surface_state {
    const float left = thickness > 0.0F ? metal::max(thickness - held.surroundings.worn.value, FLT_EPSILON) : 0.0F;
    return cleaved(held, [&, body = with<&material_solid::thickness>(*this, left)](const Surface_state& stock) __attribute__((always_inline)) { return body.formed(stock); });
}

#endif
