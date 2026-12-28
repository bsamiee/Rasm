#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "motif.h"
#include "stitching.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_trimming {
    packed_float3 color COLOR("Color of the body, or of its metal, linear Rec.709");
    float metallic PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light it mirrors as metal, plain plastic or glass at 0");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of its polish") USUAL(0.05F, 0.4F);
    float clarity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a clear body lets through") USUAL(0.0F, 0.9F);
    float film PARAMETER(parameter_unit_micrometer, 0.0F, 10.0F, "Thickness of a film that gives colors changing with the view, 0 for none") USUAL(0.0F, 0.6F);
    float film_ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of that film") USUAL(1.3F, 2.4F);
#ifdef __METAL_VERSION__
    auto surface(float tone) const -> metal_surface_properties;
#endif
} material_trimming;

typedef struct ROLE(finish, 0.1F) material_sequins {
    material_trimming face MEANING("Side seen while a piece hangs");
    material_trimming back MEANING("Side seen once it is brushed over");
    material_weave_figure figure MEANING("Area the pieces are sewn in, all over without one");
    material_guide brushed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pieces a hand has turned over, read where each one is sewn. Those at the edge of a stroke stand up");
    float radius PARAMETER(parameter_unit_meter, 0.0002F, 0.1F, "Half the width of a piece") USUAL(0.0015F, 0.01F);
    float elongation PARAMETER(parameter_unit_one, 0.2F, 5.0F, "Length of a piece the way it hangs over its width") USUAL(1.0F, 2.0F);
    float squareness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Outline of a piece from a disc at 0 to a square at 1");
    simd_float2 pitch PARAMETER(parameter_unit_meter, 0.0002F, 0.2F, "Distance between pieces along their thread and from one thread to the next, each piece lying over the thread below")
        USUAL(0.001F, 0.02F);
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Start of each row after the one before, in pieces") USUAL(0.0F, 0.5F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the threads run in. The pieces hang a quarter turn from it");
    float hole PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Radius of the hole over that of the piece") USUAL(0.1F, 0.3F);
    float seat PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of the hole from the middle of the piece at 0 to its top at 1");
    float cup PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Slope of the wall of a cupped piece, 0 for a flat one") USUAL(0.0F, 0.5F);
    uint32_t facets PARAMETER(parameter_unit_one, 0U, 32U, "Flat facets pressed into that wall, 0 for a round one");
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Standard deviation of the lean of a piece, which makes each flash alone") USUAL(0.03F, 0.3F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between pieces") USUAL(0.0F, 0.2F);
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Thickness of a piece") USUAL(0.00005F, 0.0003F);
    packed_float3 thread COLOR("Color of the thread that runs from hole to hole, linear Rec.709");
    float thread_diameter PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Diameter of that thread") USUAL(0.0001F, 0.0003F);
    uint32_t seed MEANING("Draw of the pieces");
    STAGE
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1> { return {{{float2(pitch.x, 0.0F), float2(stagger * pitch.x, pitch.y), direction}}}; }
#endif
} material_sequins;

typedef struct ROLE(finish, 0.1F) material_beadwork {
    material_stitching string MEANING("Lines and paths the beads are strung along, a stitch to a bead. Its couched cord is the string");
    material_trimming bead;
    float length PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Length of a bead along its string") USUAL(0.001F, 0.01F);
    float diameter PARAMETER(parameter_unit_meter, 0.0001F, 0.05F, "Diameter of a bead") USUAL(0.001F, 0.006F);
    float hole PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Diameter of the hole over that of the bead") USUAL(0.2F, 0.5F);
    float rounding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the ends close down to the hole, a cut tube at 0 and a rolled bead at 1");
    uint32_t facets PARAMETER(parameter_unit_one, 0U, 16U, "Flat sides cut around the string, 0 for a round bead");
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of size between beads") USUAL(0.0F, 0.08F);
    float lean PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Standard deviation of the turn of a bead against its string") USUAL(0.0F, 0.15F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between beads") USUAL(0.0F, 0.2F);
    STAGE
} material_beadwork;

#ifdef __METAL_VERSION__

struct Sewn_piece {
    Dual<2> rise = -0x1p20F;
    Dual<2> cover = 0.0F;
    Dual<2> thread = 0.0F;
    uint4 key = 0U;
    bool turned = false;
};

struct Sewn_pieces {
    Sewn_piece upper;
    Sewn_piece lower;

    auto joined(const Sewn_piece next) const -> Sewn_pieces {
        const bool highest = next.rise.value > upper.rise.value;
        return highest ? Sewn_pieces{next, upper} : next.rise.value > lower.rise.value ? Sewn_pieces{upper, next} : *this;
    }

    auto cover() const -> Dual<2> { return upper.cover + (1.0F - upper.cover) * lower.cover; }

    auto rise() const -> Dual<2> {
        const auto stood = [](const thread Sewn_piece& piece) { return piece.cover.value > 0.0F ? piece.rise : Dual<2>(); };
        return mix(lower.cover * stood(lower), stood(upper), upper.cover);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FINISHES]

inline auto material_trimming::surface(const float tone) const -> metal_surface_properties {
    const float3 body = metal::saturate(float3(color) * tone);
    return with<&metal_surface_properties::conductor,
        &metal_surface_properties::film_weight,
        &metal_surface_properties::film_thickness,
        &metal_surface_properties::film_ior,
        &metal_surface_properties::transmission,
        &metal_surface_properties::thin_wall>(
        dielectric_surface(body, roughness), float4(body, metallic), float(film > 0.0F), film, metal::max(film_ior, 1.0F), float4(body, clarity), float(clarity > 0.0F));
}

// --- [SEQUINS]

inline auto material_sequins::operator()(const Surface_state held) const -> Surface_state {
    constexpr uint across_most = 3U;
    constexpr uint rows_most = 11U;
    constexpr float brink = 0.12F;
    constexpr float steepest = 0.12F;
    const Surface_location at = held.site;
    const Laid_rows rows = Laid_rows::fitted(direction, pitch.x, pitch.y, held.period, stagger * pitch.x);
    const metal::float2x2 share(rows.axes[0] * rows.step, rows.axes[1] * rows.pitch);
    const Dual<2> x = plane_axis(at, rows.axes[0]);
    const Dual<2> y = plane_axis(at, rows.axes[1]);
    const float seen = frequency_clamp(at.footprint() / radius);
    const float tall = radius * elongation;
    const float resting = metal::atan(thickness / rows.pitch);
    const uint count = metal::min(2U * uint(metal::ceil(tall * (1.0F + seat) / rows.pitch)) + 1U, rows_most);
    const float middle = metal::rint(y.value / rows.pitch);

    const auto sewn = [&](const uint index, const Sewn_pieces held_pieces) {
        const float number = middle + float(index / across_most) - float(count / 2U);
        const Dual<2> along = x - number * rows.slide;
        const float column = metal::rint(along.value / rows.step) + float(index % across_most) - 1.0F;
        const float2 place = rows.axes[0] * (column * rows.step + number * rows.slide) + rows.axes[1] * (number * rows.pitch);
        const auto hung = [&] {
            const uint4 key = pcg(uint4(as_type<uint2>(rows.repeat.wrapped(int2(int(column), int(number)))), seed, 12U));
            const float2 stray = normal_quantile(unit_draws(pcg(key)).xy) * lean;
            const float stroke = brushed.mean(place, share) * (1.0F + 2.0F * brink) - brink;
            const float over = metal::smoothstep(-brink, brink, stroke - unit_draws(key).x);
            const float2 turned = bearing(metal::mix(resting, M_PI_F - resting, over));
            const float shortened = metal::copysign(metal::max(metal::abs(turned.x), steepest), turned.x);
            const Dual<2> u = along - column * rows.step;
            const Dual<2> beside = y - number * rows.pitch;
            const Dual<2> v = beside / shortened;
            const Dual<2> below = v - seat * tall;
            const Dual<2> reach = length(u, below / elongation);
            const float corner = radius * squareness;
            const Dual<2> wide = abs(u) - corner;
            const Dual<2> high = abs(below) / elongation - corner;
            const Dual<2> outline = length(max(wide, 0.0F), max(high, 0.0F)) + min(max(wide, high), 0.0F) - (radius - corner);
            const Dual<2> cover = shape_coverage(max(outline, hole * radius - length(u, v)));
            const auto hanging = [&]() -> Sewn_piece {
                const auto walled = [&] {
                    const float sector = math_tau / float(facets);
                    const float facing = sector * metal::rint(metal::precise::atan2(below.value, u.value) / sector);
                    return u * metal::cos(facing) + below * (metal::sin(facing) / elongation);
                };
                const bool flipped = turned.x < 0.0F;
                const Dual<2> wall = cup != 0.0F ? (facets > 0U ? walled() : reach) * (flipped ? -cup : cup) : Dual<2>();
                const Dual<2> string = thread_diameter > 0.0F && u.value > 0.0F ? shape_coverage(abs(beside) - 0.5F * thread_diameter) : Dual<2>();
                const Dual<2> bead = 0.5F * thread_diameter * string * (1.0F - squared(min(abs(beside) * (2.0F / metal::max(thread_diameter, FLT_MIN)), 1.0F)));
                return {(v + tall * (1.0F - seat)) * turned.y + u * stray.x + v * stray.y + wall + thickness + bead, cover, string, key, flipped};
            };
            return cover.value > 0.0F ? held_pieces.joined(hanging()) : held_pieces;
        };
        return !figure.drawn() || figure.share(place).value > 0.5F ? hung() : held_pieces;
    };
    const Sewn_pieces pieces = seen > 0.0F ? fold(Steps<across_most * rows_most>(across_most * count), Sewn_pieces{}, sewn) : Sewn_pieces{};

    const auto shown = [&](const Surface_state ground, const Sewn_piece piece) {
        const float tone = shade > 0.0F ? metal::exp(shade * normal_quantile(unit_draws(piece.key).y)) : 1.0F;
        const auto body = piece.turned ? back.surface(tone) : face.surface(tone);
        const auto strung = piece.thread.value > 0.0F ? phase_mixed(body, dielectric_surface(float3(thread), 0.5F), piece.thread.value) : body;
        const Surface_state laid = ground.replaced(strung, piece.cover, held.constituent + 1U);
        const bool seen_first = piece.cover.value > 0.5F;
        return laid.with<&Surface_state::element, &Surface_state::conductor>(seen_first ? piece.key.z : ground.element, seen_first ? Band_spectrum{} : ground.conductor);
    };
    const auto resolved = [&] {
        const Surface_state under = pieces.lower.cover.value > 0.0F ? shown(held, pieces.lower) : held;
        return pieces.upper.cover.value > 0.0F ? shown(under, pieces.upper) : under;
    };
    const auto unresolved = [&] {
        const float turned = brushed.mean(at.point.xy, metal::float2x2(at.dx.xy, at.dy.xy));
        const float filled = (4.0F - (4.0F - M_PI_F) * (1.0F - squareness)) * radius * tall * (1.0F - 0.25F * M_PI_F * hole * hole) / (rows.step * rows.pitch);
        const Dual<2> area = figure.drawn() ? figure.inside(at.point.xy, at.footprint()).pulled_back(metal::float2x2(at.dx.xy, at.dy.xy)) : Dual<2>(1.0F);
        const Surface_state laid = held.replaced(phase_mixed(face.surface(1.0F), back.surface(1.0F), metal::saturate(turned)), area * -expm1(-filled), held.constituent + 1U);
        return laid.with<&Surface_state::conductor>(Band_spectrum{});
    };
    const auto mixed = [&] {
        const Surface_state far = unresolved();
        const Surface_state close = resolved();
        return seen < 1.0F ? close.with<&Surface_state::surface>(phase_mixed(far.surface, close.surface, seen)) : close;
    };
    const float variance = 2.0F * lean * lean + cup * cup;
    const Dual<2> rise = pieces.rise() * seen;
    const float lost = (1.0F - seen * seen) * variance * 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy));
    return (seen > 0.0F ? mixed() : unresolved()).raised({rise.value, rise.slope, rise.curvature, 0.0F, lost});
}

// --- [BEADS]

inline auto material_beadwork::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const float radius = 0.5F * diameter;
    const float seen = frequency_clamp(at.footprint() / radius);
    const auto place = Dual_vector<2, 2>{{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}};
    const Stitch_lines lines = string.lined(held.period);
    const auto strung = [&](const Sewn_piece below, const Stitch_line line) {
        const float number = metal::floor(line.along.value / line.stitch);
        const auto threaded = [&]() -> Sewn_piece {
            const uint4 key = line.way < 2U ? pcg(uint4(as_type<uint2>(lines.rows[line.way].repeat.wrapped(int2(int(number), line.row.y))), string.seed, line.way))
                                            : pcg(uint4(line.key, uint(number), string.seed, 2U));
            const float2 stray = normal_quantile(unit_draws(key).xy);
            const float size = lognormal(size_spread, stray.x);
            const float2 turn = bearing(lean * stray.y);
            const Dual<2> run = line.along - (number + 0.5F) * line.stitch;
            const Dual<2> x = run * turn.x + line.across * turn.y;
            const Dual<2> y = line.across * turn.x - run * turn.y;
            const Dual<2> end = abs(x) * (2.0F / (length * size));
            const Dual<2> girth = radius * size * (1.0F - (rounding * (1.0F - hole)) * squared(squared(min(end, 1.0F))));
            const Dual<2> cover = shape_coverage(max(abs(x) - 0.5F * length * size, abs(y) - girth));
            const auto faceted = [&] {
                const float sector = math_tau / float(facets);
                const float start = sector * (unit_draws(key).z - 0.5F);
                return fold(Steps<9U>(facets / 2U + 1U), Dual<2>(girth), [&](const uint index, const Dual<2> least) {
                    const float2 normal = bearing(start + sector * (float(index) - float(facets / 4U)));
                    return normal.x > 0.1F ? min(least, (girth * metal::cos(0.5F * sector) - y * normal.y) / normal.x) : least;
                });
            };
            const Dual<2> crown = facets > 2U ? faceted() : sqrt(max(squared(girth) - squared(y), squared(0.05F * radius)));
            const Dual<2> rise = radius + crown;
            return cover.value > 0.0F && rise.value > below.rise.value ? Sewn_piece{rise, cover, 0.0F, key, false} : below;
        };
        return line.count == 0.0F || (number >= 0.0F && number < line.count) ? threaded() : below;
    };
    const auto beaded = [&] {
        const Surface_state cloth = string(held);
        const Sewn_piece found = seen > 0.0F ? string.visited(place, lines, radius * 1.5F + at.footprint(), Sewn_piece{}, strung) : Sewn_piece{};
        const float reach = 0.5F * diameter + at.footprint();
        const float filled = seen < 1.0F ? string.visited(
                                               place,
                                               lines,
                                               reach,
                                               0.0F,
                                               [&](const float sum, const Stitch_line line) {
                                                   return metal::min(sum + (length / line.stitch) * line.within(at.footprint()).value * metal::min(diameter / at.footprint(), 1.0F), 1.0F);
                                               })
                                         : 0.0F;
        const float tone = shade > 0.0F ? metal::exp(shade * seen * normal_quantile(unit_draws(pcg(found.key)).x)) : 1.0F;
        const Dual<2> cover = mix(Dual<2>(filled), found.cover, seen);
        const Dual<2> rise = found.cover.value > 0.0F ? found.rise * found.cover * seen : Dual<2>();
        const float lost = (1.0F - seen * seen) * filled * 0.5F * (metal::length_squared(at.dx) + metal::length_squared(at.dy));
        const Surface_state laid = cloth.replaced(bead.surface(tone), cover, cloth.constituent + 1U);
        const bool seen_first = cover.value > 0.5F;
        return laid.with<&Surface_state::element, &Surface_state::conductor>(seen_first ? found.key.z : cloth.element, seen_first ? Band_spectrum{} : cloth.conductor)
            .raised({rise.value, rise.slope, rise.curvature, 0.0F, lost});
    };
    return string.sewn() ? beaded() : held;
}

#endif
