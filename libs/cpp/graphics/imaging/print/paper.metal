#include <metal_stdlib>

#include "controls.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/sheets.h"
#include "graphics/shading/textures.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "processes.h"
#include "sheet_light.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float3 tar_absorption(0.04F, 0.16F, 1.0F);
constexpr constant float3 char_absorption(1.0F, 1.0F, 1.5F);

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ROWS]

struct Paper_rows {
    const device uchar* bytes;

    auto sheet() const -> const device imaging_whole_sheet& { return *reinterpret_cast<const device imaging_whole_sheet*>(bytes); }

    auto folds() const -> const device shading_sheet_crease* { return reinterpret_cast<const device shading_sheet_crease*>(bytes + sizeof(imaging_whole_sheet)); }

    auto curls() const -> const device imaging_paper_curl* { return reinterpret_cast<const device imaging_paper_curl*>(folds() + sheet().folds.count); }

    auto rips() const -> const device imaging_paper_rip* { return reinterpret_cast<const device imaging_paper_rip*>(curls() + sheet().curls.count); }

    auto points() const -> const device imaging_rip_point* { return reinterpret_cast<const device imaging_rip_point*>(rips() + sheet().rips.count); }

    auto fasteners() const -> const device imaging_paper_fastener* { return reinterpret_cast<const device imaging_paper_fastener*>(points() + sheet().points.count); }

    auto waves() const -> const device imaging_paper_waves* { return reinterpret_cast<const device imaging_paper_waves*>(fasteners() + sheet().fasteners.count); }

    auto marks() const -> const device imaging_paper_marks* { return reinterpret_cast<const device imaging_paper_marks*>(waves() + sheet().waves.count); }
};

// --- [RIPS]

struct Line_place {
    float2 point;
    float2 heading;
};

struct Drawn_line {
    const device imaging_rip_point* points;
    uint edges;

    auto place(const uint index) const -> float2 { return float2(points[index].place); }

    auto edge(const uint index) const -> metal::float2x2 { return metal::float2x2(place(index), place(index + 1U) - place(index)); }

    auto measured() const -> float2 {
        return fold(Steps<imaging_paper_limit_rip_points>(edges), float2(0.0F), [&](const uint index, const float2 held) {
            const metal::float2x2 along = edge(index);
            return held + float2(metal::length(along[1]), wedge(along[0], along[0] + along[1]));
        });
    }

    auto at(const float walked) const -> Line_place {
        struct Reached {
            float passed;
            Line_place place;
        };

        return fold(Steps<imaging_paper_limit_rip_points>(edges), Reached{0.0F, {place(0U), float2(1.0F, 0.0F)}}, [&](const uint index, const Reached held) {
            const metal::float2x2 along = edge(index);
            const float span = metal::length(along[1]);
            const float inside = walked - held.passed;
            return Reached{held.passed + span, inside >= 0.0F && span > 0.0F ? Line_place{along[0] + along[1] * metal::saturate(inside / span), along[1] / span} : held.place};
        }).place;
    }
};

struct Rip_place {
    float inside;
    float bare;
    float left;
    float3 lip;
};

struct Fastened {
    float held;
    float4 color;
    float roughness;
    float height;
    float2 slope;
    float metal;
};

struct Rip_tip {
    float2 point;
    float walked;
    bool stopped;
    float2 low;
    float2 high;
};

// --- [FORM]

struct Sheet_cut {
    float inside MEANING("Distance into the sheet from its nearest edge, below 0 where it is gone");
    float bare = 0.0F;
    float left MEANING("Share of the sheet's weight left where it split") = 1.0F;
    float3 lip MEANING("Height of the lip of a rip, then its slope") = 0.0F;
    float front MEANING("Distance behind the front of a burn, infinite without one") = INFINITY;
    float along MEANING("Distance along that front") = 0.0F;
    float2 heading MEANING("Direction in which that grows") = 0.0F;
};

struct Marked_sheet {
    float3 relief = 0.0F;
    float browning = 0.0F;
    float charred = 0.0F;
    float water = 0.0F;
};

struct Curled_place {
    float2 point MEANING("Place on the sheet laid flat");
    float3 relief MEANING("Height, then its slope") = 0.0F;
    float2 heading = float2(1.0F, 0.0F);
    float stretch MEANING("Rate at which that place moves with the pixel along the heading, below 0 on a flap that came back") = 1.0F;
    float face MEANING("1 for the front and -1 for the back, 0 past the bend where nothing lies") = 1.0F;
};

// --- [SURFACE]

struct Sheet_face {
    float4 color MEANING("Straight, with its coverage");
    float3 emitted MEANING("Part of that color its inks give off");
    float3 relief MEANING("Height, then its slope");
    float4 specular MEANING("Light it mirrors, then its roughness");
    float4 through MEANING("Light it passes, then the metal in it");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WAVES]

static inline auto waved(const imaging_paper_waves waves, const float grain, const float2 point, const uint field) -> float3 {
    const float angle = grain + waves.angle;
    const auto fluted = [&] {
        const float2 across(-metal::sin(angle), metal::cos(angle));
        const float rate = math_tau / waves.width;
        const float2 turn = bearing(metal::dot(point, across) * rate);
        return waves.height * float3(turn.x, -rate * turn.y * across);
    };
    const auto drawn = [&] {
        const Dual<2> swelling = swell(point, float2(waves.length, waves.width), angle, field);
        const auto wrinkle = [&] {
            const Dual<2> crest = exp(-(swelling * swelling) * Dual<2>(waves.sharpness * waves.sharpness));
            return crest * saturate(swell(point, float2(waves.length), 0.0F, branch(field, 1U)) - Dual<2>(0.25F));
        };
        const Dual<2> level = waves.sharpness > 0.0F ? wrinkle() : swelling;
        return waves.height * float3(level.value, level.slope);
    };
    return waves.height <= 0.0F ? float3(0.0F) : waves.length > 0.0F ? drawn() : fluted();
}

// --- [PRESSING]

static inline auto plate_marked(const imaging_paper_plate_mark mark, const float2 point) -> float4 {
    const auto pressed = [&] {
        const metal::float2x2 frame = rotation(-mark.turn);
        const auto place = Dual_vector<2, 2>::variables(frame * (point - float2(mark.center)));
        const Dual<2> distance = rounded_box(0.5F * float2(mark.size), mark.corner)(place[0], place[1]).distance;
        const Dual<2> down = smoothstep(0.0F, 1.0F, -distance / Dual<2>(mark.bevel));
        const float bulge = distance.value > 0.0F ? 0.12F * mark.depth * metal::exp(-distance.value / mark.bevel) : 0.0F;
        const float2 slope = -mark.depth * down.slope - bulge / mark.bevel * distance.slope;
        return float4(bulge - mark.depth * down.value, metal::transpose(frame) * slope, 1.0F - mark.flattening * down.value);
    };
    return mark.size[0] > 0.0F && mark.depth > 0.0F ? pressed() : float4(0.0F, 0.0F, 0.0F, 1.0F);
}

static inline auto rubbed(const imaging_paper_rubbing rubbing, const float2 point, const float texel, const uint field) -> float4 {
    const auto tracked = [&] {
        const float2 at = point / rubbing.swing;
        const int2 home = int2(metal::floor(at));
        const float4 nearest = fold(Steps<9U>(), float4(0.0F, 0.0F, INFINITY, 0.0F), [&](const uint index, const float4 held) {
            const int2 owner = home + int2(int(index % 3U), int(index / 3U)) - 1;
            const float2 offset = at - float2(owner) - unit_draws(owner, field).xy;
            const float squared = metal::length_squared(offset);
            return squared < held.z ? float4(offset, squared, 0.0F) : held;
        });
        const float distance = metal::sqrt(nearest.z) * rubbing.swing;
        const float rate = math_tau / rubbing.pitch;
        const float seen = frequency_clamp(texel / rubbing.pitch);
        const float2 turn = bearing(distance * rate) * seen;
        return float4(-0.5F * rubbing.depth * (1.0F + turn.x), 0.5F * rubbing.depth * rate * turn.y * safe_normalize(nearest.xy), 1.0F - rubbing.flattening * (0.5F + 0.5F * turn.x));
    };
    return rubbing.pitch > 0.0F ? tracked() : float4(0.0F, 0.0F, 0.0F, 1.0F);
}

// --- [MARKS]

static inline auto stained(const imaging_paper_marks& marks, const float2 point, const float texel, const uint field, const Marked_sheet held) -> Marked_sheet {
    const Mark_cover found = scattered(marks.scattered, point, texel, field, Dried_rim{marks.rim_width, marks.rim_inset});
    const float water = marks.water * found.covered;
    return {
        held.relief + marks.height * float3(found.level, found.slope),
        held.browning + marks.browning * found.covered + marks.rim * found.rim,
        held.charred + marks.charring * found.covered,
        water < 0.0F ? held.water * (1.0F + water) : metal::max(held.water, water)
    };
}

static inline auto carried_away(const Paper_rows rows, const float2 point, const float texel, const uint field) -> float3 {
    return fold(Steps<imaging_paper_limit_marks>(rows.sheet().marks.count), float3(0.0F), [&](const uint index, const float3 held) {
        const imaging_paper_marks marks = rows.marks()[index];
        const auto washed = [&] { return float3(marks.carrying * bearing(marks.scattered.angle), scattered(marks.scattered, point, texel, branch(field, index)).covered); };
        const float3 found = marks.carrying > 0.0F ? washed() : float3(0.0F);
        return found.z > held.z ? found : held;
    });
}

// --- [SIDES]

static inline auto edge_depths(const float2 size, const float2 point) -> float4 { return float4(point + 0.5F * size, 0.5F * size - point); }

static inline auto least(const float4 values) -> float { return metal::min(metal::min(values.x, values.y), metal::min(values.z, values.w)); }

static inline auto ragged_depths(const float4 reach, const float2 point, const float wander, const float texel, const uint field) -> float4 {
    constexpr float crisp = 1.15F;
    constexpr float extreme_deviations = 2.3F;
    const auto depth = [&](const uint side) __attribute__((always_inline)) {
        const float along = side % 2U == 0U ? point.y : point.x;
        return reach[side] > 0.0F ? reach[side] * metal::saturate(0.5F + 0.5F / extreme_deviations * roughened(float2(along, 0.5F * wander), wander, texel, branch(field, side), crisp)) : 0.0F;
    };
    return float4(depth(0U), depth(1U), depth(2U), depth(3U));
}

// --- [FASTENERS]

template <typename Fastener>
static inline auto fastener_axes(const Fastener fastener, const float2 point) -> float2 {
    return rotation(-fastener.turn) * (point - float2(fastener.center));
}

template <typename Fastener>
static inline auto fastener_distance(const Fastener fastener, const float2 point) -> float {
    const float2 at = fastener_axes(fastener, point);
    const float2 extent = 0.5F * float2(fastener.size);
    const auto tape = [&] {
        constexpr float pitch = 1.6e-3F;
        const float tooth = 0.5F * metal::abs(at.y - pitch * metal::rint(at.y / pitch));
        return corner_distance(metal::abs(at.x) - extent.x + tooth, metal::abs(at.y) - extent.y);
    };
    const auto rounded = [&](const float radius) { return corner_distance(metal::abs(at.x) - extent.x + radius, metal::abs(at.y) - extent.y + radius) - radius; };
    return fastener.kind == imaging_fastener_kind_tape ? tape() : rounded(metal::min(extent.x, extent.y));
}

template <typename Fastener>
static inline auto fastened(const Fastener fastener, const float2 point, const float texel, const uint field) -> Fastened {
    const float distance = fastener_distance(fastener, point);
    const float held = fastener.kind == imaging_fastener_kind_paste ? 0.0F : shape_coverage(distance, texel);
    const float4 color(fastener.color);
    const auto laid = [&] {
        const bool strip = fastener.kind == imaging_fastener_kind_tape;
        const float2 at = fastener_axes(fastener, point);
        const float radius = 0.5F * metal::min(fastener.size[0], fastener.size[1]);
        const float across = metal::clamp(1.0F + distance / radius, 0.0F, 0.98F);
        const float crown = metal::sqrt(1.0F - across * across);
        const float2 outward = fastener.kind == imaging_fastener_kind_pin ? safe_normalize(at) : float2(0.0F, metal::sign(at.y));
        const float bubbles = strip ? metal::smoothstep(1.1F, 1.6F, roughened(at, 5.0e-3F, texel, field)) * (1.0F - color.a) : 0.0F;
        const float2 slope = strip ? float2(0.0F) : rotation(fastener.turn) * outward * metal::min(across / crown, 4.0F) * (-fastener.thickness / radius);
        return Fastened{
            held,
            float4(metal::mix(color.rgb, 1.0F, 0.35F * bubbles), metal::max(color.a, 0.12F * bubbles)),
            fastener.roughness,
            fastener.thickness * (strip ? 1.0F + 0.6F * bubbles : crown),
            slope,
            strip ? 0.0F : 1.0F
        };
    };
    return held > 0.0F ? laid() : Fastened{0.0F, float4(0.0F), 1.0F, 0.0F, float2(0.0F), 0.0F};
}

static inline auto laid_on(const Sheet_face& face, const Fastened held) -> Sheet_face {
    const float hides = held.color.a * held.held;
    const float3 tint = metal::mix(float3(1.0F), held.color.rgb, held.held);
    const float wire = held.metal * held.held;
    return {
        float4(metal::mix(face.color.rgb * tint, held.color.rgb, hides) * (1.0F - wire), metal::max(face.color.a, held.held)),
        face.emitted * tint * ((1.0F - hides) * (1.0F - wire)),
        float3(face.relief.x + held.height * held.held, metal::mix(face.relief.yz, 0.4F * face.relief.yz + held.slope, held.held)),
        float4(metal::mix(face.specular.rgb, held.color.rgb, wire), metal::mix(face.specular.a, held.roughness, held.held)),
        float4(face.through.rgb * tint * (1.0F - hides), metal::mix(face.through.a, 1.0F, wire))
    };
}

// --- [RIPS]

template <typename Rip, typename Path>
static inline auto ripped(const Rip rip, const uint row, const Path path, const float2 point, const float2 grain, const float fastened_by, const float fiber, const float texel, const uint field)
    -> Rip_place {
    const float4 whole = path.read(uint2(imaging_rip_table_steps + imaging_rip_table_runs, row));
    const auto searched = [&](const uint run, const Polyline_nearest held) {
        const float4 bound = path.read(uint2(imaging_rip_table_steps + run, row));
        const float apart = metal::max(metal::distance(point, bound.xy) - bound.z, 0.0F);
        const uint first = run * imaging_rip_table_run;
        const auto walked = [&] {
            struct Walking {
                float3 last;
                Polyline_nearest touch;
            };

            return fold(Steps<imaging_rip_table_run>(metal::min(uint(imaging_rip_table_run), imaging_rip_table_steps - 1U - first)),
                Walking{path.read(uint2(first, row)).xyz, held},
                [&](const uint index, const Walking walking) {
                    const float3 next = path.read(uint2(first + index + 1U, row)).xyz;
                    return Walking{next, walking.touch.against(point, walking.last, next, first + index)};
                })
                .touch;
        };
        return apart * apart <= held.squared ? walked() : held;
    };
    const Polyline_nearest found = fold(Steps<imaging_rip_table_runs>(), Polyline_nearest{}, searched);

    const bool opened = rip.action == imaging_rip_action_opened;
    const float distance = metal::sqrt(found.squared);
    const float passed = metal::saturate(safe_div(found.run, whole.x));
    const float gap = opened ? 0.5F * rip.opening * metal::sqrt((1.0F - passed) * (whole.z > 0.0F ? 4.0F * passed : 1.0F)) : 0.0F;
    const float inward = found.side * whole.y;
    const float pinned = opened ? -INFINITY : 2.0F * rip.core - fastened_by;
    const float edge = metal::max(opened ? distance - gap : -inward * distance, pinned) - fiber;
    const float uneven = metal::exp2(1.2F * roughened(point, 6.0F * metal::max(rip.core, texel), texel, branch(field, 0U)));
    const float slant = opened ? 0.5F + 0.5F * found.side : 1.0F;
    const float core = rip.core * uneven * slant + metal::abs(fiber);
    const auto split = [&] {
        const float2 along(metal::dot(point, grain), wedge(grain, point));
        const float patches = roughened(along / float2(4.0F, 1.0F), 2.0F * metal::max(rip.straying, rip.core), texel, branch(field, 1U));
        return texel * (share_below(rip.splitting, patches, texel / metal::max(rip.straying, rip.core)) - 0.5F);
    };
    const auto followed = [&] { return edge + rip.ply * metal::exp2(1.2F * roughened(point, 3.0F * metal::max(rip.ply, texel), texel, branch(field, 2U))); };
    const float2 toward = safe_normalize(found.offset) * (opened ? 1.0F : -inward);
    const float reach = metal::max(4.0F * rip.core, 8.0F * texel);
    const float lifted = edge > 0.0F ? rip.lift * (0.4F + 0.6F * slant) * uneven * metal::saturate(-pinned / reach) * metal::exp(-edge / reach) : 0.0F;
    return {
        !opened && edge < 0.5F * texel ? metal::max3(edge, rip.splitting > 0.0F ? split() : edge, rip.ply > 0.0F ? followed() : edge) : edge,
        1.0F - shape_coverage(core - edge, metal::max(texel, metal::abs(fiber))),
        metal::mix(!opened && (edge < 0.0F || rip.ply > 0.0F) ? 0.45F : 0.35F, 1.0F, metal::smoothstep(0.0F, metal::max(core, texel), edge)),
        lifted * float3(1.0F, -toward / reach)
    };
}

// --- [LOSS]

template <typename Paths>
[[gnu::always_inline]] static inline auto sheet_cut(const Paper_rows rows, const Paths paths, const float2 grain, const float2 point, const float fray, const float texel, const uint field)
    -> Sheet_cut {
    const device imaging_paper_sheet& sheet = rows.sheet().paper;
    const float4 sides = edge_depths(float2(sheet.size), point);

    const float4 torn(sheet.tear.sides);
    const auto ragged = [&]() -> Sheet_cut {
        const float4 depths = sides - ragged_depths(torn, point, sheet.tear.wander, texel, branch(field, 0U));
        const float4 cores = ragged_depths(metal::select(float4(0.0F), float4(2.0F * sheet.tear.core), torn > 0.0F), point, 0.3F * sheet.tear.wander, texel, branch(field, 1U));
        const float4 frayed = metal::select(float4(0.0F), float4(fray), torn > 0.0F);
        const float printed = least(depths - cores - frayed);
        const float edge = least(depths - 0.5F * frayed);
        return {edge, shape_coverage(printed, texel), printed < 0.0F ? metal::mix(0.35F, 1.0F, metal::saturate(safe_div(edge, edge - printed, 1.0F))) : 1.0F};
    };
    const Sheet_cut trimmed = metal::any(torn > 0.0F) ? ragged() : Sheet_cut{least(sides)};

    const float fastened_by = fold(Steps<imaging_paper_limit_fasteners>(rows.sheet().rips.count > 0U ? rows.sheet().fasteners.count : 0U), INFINITY, [&](const uint index, const float held) {
        const imaging_paper_fastener fastener = rows.fasteners()[index];
        return metal::min(held, fastener_distance(fastener, point));
    });
    const Sheet_cut parted = fold(Steps<imaging_paper_limit_rips>(rows.sheet().rips.count), trimmed, [&](const uint index, const Sheet_cut held) {
        const imaging_paper_rip rip = rows.rips()[index];
        const Rip_place place = ripped(rip, index, paths, point, grain, fastened_by, 0.5F * fray, texel, branch(field, 8U + index));
        return with<&Sheet_cut::inside, &Sheet_cut::bare, &Sheet_cut::left, &Sheet_cut::lip>(
            held, metal::min(held.inside, place.inside), metal::max(held.bare, place.bare), metal::min(held.left, place.left), held.lip + place.lip);
    });

    const float gaps = float(metal::max(sheet.punches.count, 1U) - 1U);
    const float row = metal::clamp(metal::rint(point.y / sheet.punches.spacing + 0.5F * gaps), 0.0F, gaps) - 0.5F * gaps;
    const float punched = sheet.punches.radius > 0.0F ? metal::distance(float2(sides.x, point.y), float2(sheet.punches.inset, row * sheet.punches.spacing)) - sheet.punches.radius : INFINITY;

    const float4 fire(sheet.burn.sides);
    const bool holed = sheet.burn.radius > 0.0F;
    const auto burning = [&] {
        const float2 around = point - float2(sheet.burn.center);
        const float wander = sheet.burn.wander;
        const float4 fronts = metal::select(float4(INFINITY), sides - ragged_depths(fire, point, wander, texel, branch(field, 2U)), fire > 0.0F);
        const float hole = holed ? metal::length(around) - sheet.burn.radius * (1.0F + 0.22F * roughened(point, wander, texel, branch(field, 3U), 1.15F)) : INFINITY;
        const float front = least(fronts);
        const float2 side = front == fronts.x || front == fronts.z ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
        const bool round = hole < front;
        const float reached = metal::min(front, hole) + 0.4F * fray;
        return with<&Sheet_cut::inside, &Sheet_cut::front, &Sheet_cut::along, &Sheet_cut::heading>(parted,
            metal::min3(parted.inside, punched, reached),
            reached,
            round ? sheet.burn.radius * metal::precise::atan2(around.y, around.x) : metal::dot(point, side),
            round ? safe_normalize(float2(-around.y, around.x)) : side);
    };
    return holed || metal::any(fire > 0.0F) ? burning() : with<&Sheet_cut::inside>(parted, metal::min(parted.inside, punched));
}

// --- [CURLS]

template <typename Reached>
[[gnu::always_inline]] static inline auto curled(const Paper_rows rows, const float2 point, const Reached reached) -> Curled_place {
    const auto bent = [&](const uint index, const Curled_place held) -> Curled_place {
        constexpr float steepest = 8.0F;
        const imaging_paper_curl curl = rows.curls()[index];
        const float2 from(curl.from);
        const float2 span = float2(curl.to) - from;
        const float extent = metal::length(span);
        const float2 along = span / extent;
        const float2 outward(along.y, -along.x);
        const float2 offset = point - from;
        const float past = metal::dot(offset, outward);
        const float radius = metal::max(metal::mix(curl.radius[0], curl.radius[1], metal::saturate(metal::dot(offset, along) / extent)), FLT_EPSILON);
        const float2 end = bearing(curl.turn);
        const float ratio = past / radius;
        const auto moved = [&](const float run) { return point + (run - past) * outward; };

        const auto flap = [&] {
            const float beyond = (past - radius * end.y) / end.x;
            const float3 relief(radius * (1.0F - end.x) + beyond * end.y, metal::clamp(end.y / end.x, -steepest, steepest) * outward);
            return Curled_place{moved(radius * curl.turn + beyond), relief, outward, 1.0F / end.x, metal::sign(end.x)};
        };
        const auto rolled = [&](const float side) {
            const float rise = metal::sqrt(metal::max(1.0F - ratio * ratio, 0.0F));
            const float turned = side > 0.0F ? metal::asin(ratio) : M_PI_F - metal::asin(ratio);
            const float3 relief(radius * (1.0F - side * rise), side * metal::min(ratio / metal::max(rise, FLT_EPSILON), steepest) * outward);
            return Curled_place{moved(radius * turned), relief, outward, side / metal::max(rise, 1.0F / steepest), side};
        };
        const bool returns = curl.turn > M_PI_2_F;
        const bool over = returns && past <= radius;
        const Curled_place upper = over ? past > radius * end.y ? rolled(-1.0F) : flap() : held;
        const Curled_place lower = past <= 0.0F ? held : past <= radius * (returns ? 1.0F : end.y) ? rolled(1.0F) : returns ? with<&Curled_place::face>(held, 0.0F) : flap();
        return over && reached(upper.point) ? upper : lower;
    };
    return fold(Steps<imaging_paper_limit_curls>(rows.sheet().curls.count), Curled_place{point}, bent);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RIPS]

[[kernel]] void imaging_rip_paths(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device imaging_print_process& process [[buffer(0)]], const device uchar* const given [[buffer(2)]]) {
    constexpr float ahead = 6.0F;
    constexpr float closing = 16.0F;
    const uint row = grid_position().y;
    const Paper_rows rows{given};
    const device imaging_paper_sheet& sheet = rows.sheet().paper;
    const imaging_paper_rip rip = rows.rips()[row];
    const float2 grain = bearing(process.stock.grade.grain);
    const float fiber = process.stock.fiber;
    const uint field = branch(seeded(sheet.seed), 32U + row);
    const Drawn_line line{rows.points() + rip.first, metal::max(rip.count, 1U) - 1U};
    const float2 measure = line.measured();
    const float stride = measure.x / float(imaging_rip_table_steps - 1U);
    const float2 first = line.place(0U);
    const bool closed = metal::distance(first, line.place(line.edges)) <= 0.02F * measure.x;

    const auto fastened_at = [&](const float2 point) {
        return fold(Steps<imaging_paper_limit_fasteners>(rows.sheet().fasteners.count), false, [&](const uint index, const bool held) {
            const imaging_paper_fastener fastener = rows.fasteners()[index];
            return held || fastener_distance(fastener, point) < 0.0F;
        });
    };
    const auto stepped = [&](const uint index, const Rip_tip tip) {
        const float walked = stride * float(index + 1U);
        const Line_place drawn = line.at(walked);
        const float2 pull = drawn.point + ahead * stride * drawn.heading - tip.point;
        const float2 aim = safe_normalize(pull);
        const float2 toward = metal::dot(aim, grain) < 0.0F ? -grain : grain;
        const float flocs = gradient_noise(tip.point / rip.straying, branch(field, 0U));
        const float strands = gradient_noise(tip.point / metal::max(4.0F * fiber, stride), branch(field, 1U));
        const float strayed = metal::saturate(metal::distance(tip.point, drawn.point) / rip.straying);
        const float caught = metal::saturate(rip.following * (1.0F + 0.5F * flocs) * (1.0F - strayed * strayed));
        const float2 heading = safe_normalize(metal::mix(aim, toward, caught) + 0.35F * strands * float2(-aim.y, aim.x));
        const float pace = metal::clamp(metal::length(pull) / (ahead * stride), 0.5F, 2.0F);
        const float2 moved = tip.point + stride * pace * heading;
        const float eased = closed ? metal::saturate(float(imaging_rip_table_steps - 2U - index) / closing) : 1.0F;
        const float2 next = metal::mix(drawn.point, moved, eased);
        const bool stopped = tip.stopped || (rip.action == imaging_rip_action_opened && fastened_at(next));
        const float2 point = stopped ? tip.point : next;
        const float length = stopped ? tip.walked : walked;
        const float2 low = metal::min(tip.low, point);
        const float2 high = metal::max(tip.high, point);
        const uint place = index + 1U;
        output.write(float4(point, length, 0.0F), uint2(place, row));

        const bool last = place + 1U == imaging_rip_table_steps;
        const bool turned = place % imaging_rip_table_run == 0U;
        turned || last ? output.write(float4(0.5F * (low + high), 0.5F * metal::distance(low, high), 0.0F), uint2(imaging_rip_table_steps + (place - 1U) / imaging_rip_table_run, row)) : void();
        return Rip_tip{point, length, stopped, turned ? point : low, turned ? point : high};
    };
    output.write(float4(first, 0.0F, 0.0F), uint2(0U, row));
    const Rip_tip end = fold(Steps<imaging_rip_table_steps - 1U>(), Rip_tip{first, 0.0F, false, first, first}, stepped);
    output.write(float4(end.walked, closed ? metal::copysign(1.0F, measure.y) : -1.0F, float(least(edge_depths(float2(sheet.size), first)) > rip.straying), 0.0F),
        uint2(imaging_rip_table_steps + imaging_rip_table_runs, row));
}

// --- [FORM]

[[kernel]] void imaging_sheet_form(metal::texture2d<float, metal::access::write> form [[texture(0)]],
    metal::texture2d<float, metal::access::write> place [[texture(1)]],
    metal::texture2d<float, metal::access::write> stain [[texture(2)]],
    metal::texture2d<float, metal::access::read> paths [[texture(3)]],
    const device imaging_print_process& process [[buffer(0)]],
    const device uchar* const given [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const imaging_paper_stock stock = process.stock;
    const float2 pixel = sheet_window(process, texture_extent(form)).place(position, texel);
    const Paper_rows rows{given};
    const device imaging_paper_sheet& sheet = rows.sheet().paper;
    const uint field = seeded(sheet.seed);
    const float fiber = stock.fiber;
    const float2 grain = bearing(stock.grade.grain);
    const auto strands_at = [&](const float2 point) { return roughened(point, 12.0F * fiber, texel, branch(field, 1U)); };
    const auto torn_at = [&](const float2 point) { return gradient_noise(branch(field, 0U))(point / fiber, texel / fiber).value + strands_at(point); };
    const auto cut_at = [&](const float2 point) { return sheet_cut(rows, paths, grain, point, fiber * torn_at(point), texel, branch(field, 2U)); };

    const Curled_place bent = curled(rows, pixel, [&](const float2 point) { return cut_at(point).inside > 0.0F; });
    const float2 point = bent.point;
    const float strands = strands_at(point);
    const float torn_strands = torn_at(point);
    const Sheet_cut cut = cut_at(point);

    const shading_sheet_stiffness stiffness{stock.grade.caliper(), stock.relaxation, stock.softness, stock.crossing};
    const Creased_sheet folded = fold(Steps<imaging_paper_limit_folds>(rows.sheet().folds.count),
        Creased_sheet::laid(Dual_vector<2, 2>::variables(point)),
        [&](const uint index, const thread Creased_sheet& held) __attribute__((always_inline)) { return creased(held, rows.folds()[index], stiffness); });
    const Creased_sheet crushed_sheet = crushed(folded, sheet.crushing, stiffness);
    const float crossed = metal::saturate(crushed_sheet.crossing);
    const float broken = 1.0F - metal::powr(1.0F - metal::saturate(crushed_sheet.strain), 1.0F + 3.5F * crossed);
    const float worn = broken > 0.0F ? share_below(broken, -torn_strands * M_SQRT1_2_F, texel / fiber) : 0.0F;
    const float hole = crossed > 0.0F ? (0.85F - crossed * crushed_sheet.strain) * stock.crossing + fiber * torn_strands : INFINITY;

    const uint strewn = branch(field, 5U);
    const Marked_sheet marks = fold(Steps<imaging_paper_limit_marks>(rows.sheet().marks.count),
        stained(stock.flecks, point, texel, branch(field, 4U), Marked_sheet{}),
        [&](const uint index, const Marked_sheet held) { return stained(rows.marks()[index], point, texel, branch(strewn, index), held); });

    const imaging_paper_burn burn = sheet.burn;
    const bool burns = metal::isfinite(cut.front);
    const float behind = metal::max(cut.front, 0.0F);
    const auto charred = [&] {
        const auto toothed = [&] {
            const float2 along(metal::dot(point, grain), wedge(grain, point));
            const float line = burn.plateau_reach + burn.tooth * gradient_noise(along / float2(metal::max(burn.tooth, fiber), 2.0F * fiber), branch(field, 6U));
            return burn.plateau * (shape_coverage(behind - line, metal::max(texel, fiber)) + 1.2F * tide_mark(behind - line, fiber));
        };
        const float tar = burn.tar * metal::exp(-behind / burn.tar_reach) + (burn.plateau > 0.0F ? toothed() : 0.0F);
        return float2(tar, burn.charring * metal::exp(-behind / burn.char_reach * (1.0F + 0.3F * strands)));
    };
    const auto flaked = [&] {
        const float turn = cut.along / burn.flake + 0.35F * gradient_noise(float2(cut.along / burn.flake, 0.5F), branch(field, 7U));
        const float split = metal::fract(turn) - 0.5F;
        const float deep = metal::exp(-behind / (2.0F * burn.char_reach));
        return float3(4.0F * split * split * deep, 8.0F * split / burn.flake * deep, (0.5F - metal::abs(split)) * burn.flake - 0.12F * burn.flake * deep * deep);
    };
    const float2 fire = burns ? charred() : float2(0.0F);
    const float3 flake = burns && burn.flake > 0.0F ? flaked() : float3(0.0F, 0.0F, INFINITY);

    const float3 laid = float3(crushed_sheet.height.value, crushed_sheet.height.slope) + plate_marked(sheet.plate_mark, point).xyz + rubbed(sheet.rubbing, point, texel, branch(field, 3U)).xyz
                        + cut.lip + burn.flake_lift * float3(flake.x, flake.y * cut.heading) + marks.relief;
    const uint swelling = branch(field, 8U);
    const float3 relief = fold(Steps<imaging_paper_limit_waves>(rows.sheet().waves.count), laid, [&](const uint index, const float3 held) {
        return held + waved(rows.waves()[index], stock.grade.grain, point, branch(swelling, index));
    });
    const float2 slope = relief.yz + (bent.stretch - 1.0F) * metal::dot(relief.yz, bent.heading) * bent.heading;
    const float inside = bent.face == 0.0F ? -texel : metal::min3(cut.inside, hole, flake.z);
    const auto edged = [&] { return sheet.age.edge * metal::exp(-metal::max(least(edge_depths(float2(sheet.size), point)), 0.0F) / sheet.age.edge_reach * (1.0F + 0.25F * strands)); };
    const float browning = sheet.age.yellowing + (sheet.age.edge > 0.0F ? edged() : 0.0F) + sheet.age.crease * crushed_sheet.strain + marks.browning;
    form.write(float4(bent.relief + bent.face * float3(relief.x, slope), shape_coverage(-inside, texel)), position);
    write_bound(place, float4(point + crushed_sheet.drawn - pixel, metal::max(worn, cut.bare), metal::copysign(metal::max(cut.left * metal::mix(1.0F, 0.6F, worn), 0x1p-8F), bent.face)), position);
    write_bound(stain, float4(browning, fire.x, fire.y + sheet.age.grime * crushed_sheet.strain + marks.charred, marks.water), position);
}

// --- [SURFACE]

[[kernel]] void imaging_sheet_surface(metal::texture2d<float, metal::access::write> reflectance [[texture(0)]],
    metal::texture2d<float, metal::access::write> relief [[texture(1)]],
    metal::texture2d<float, metal::access::write> specular [[texture(2)]],
    metal::texture2d<float, metal::access::write> transmission [[texture(3)]],
    metal::texture2d<float, metal::access::write> passed [[texture(4)]],
    metal::texture2d<float, metal::access::write> emission [[texture(5)]],
    metal::texture2d<float, metal::access::read> form [[texture(6)]],
    metal::texture2d<float, metal::access::read> place [[texture(7)]],
    metal::texture2d<float, metal::access::read> stain [[texture(8)]],
    metal::texture2d_array<float, metal::access::read> impressions [[texture(9)]],
    metal::texture2d_array<float, metal::access::sample> surroundings [[texture(10)]],
    metal::texture2d<float, metal::access::read> inks [[texture(11)]],
    metal::texture2d<float, metal::access::sample> tooth_relief [[texture(12)]],
    metal::texture2d<float, metal::access::read> ink_relief [[texture(13)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(14)]],
    metal::texture2d<float, metal::access::read> beneath [[texture(15)]],
    metal::texture2d<float, metal::access::read> beneath_relief [[texture(16)]],
    metal::texture2d<float, metal::access::sample> back [[texture(17)]],
    metal::texture2d<float, metal::access::sample> stock_face [[texture(18)]],
    metal::texture2d<float, metal::access::sample> stock_light [[texture(19)]],
    const device uchar* const printing [[buffer(0)]],
    const device imaging_print_process& around [[buffer(1)]],
    const device uchar* const given [[buffer(2)]],
    const device uchar* fields [[buffer(3)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint2 position = grid_position();
    const imaging_paper_stock stock = process.stock;
    const Paper_rows rows{given};
    const device imaging_paper_sheet& sheet = rows.sheet().paper;
    const float texel = process.texel_size;
    const uint groups = print_groups(process);
    const uint field = seeded(sheet.seed);
    const float2 pixel = sheet_window(process, texture_extent(reflectance)).place(position, texel);

    const float4 shape = form.read(position);
    const float4 origin = place.read(position);
    const float4 dose = stain.read(position);
    const float2 point = pixel + origin.xy;
    const float2 turned = float2(-1.0F, 1.0F);
    const bool front = origin.w > 0.0F;
    const float2 facing = front ? float2(1.0F) : turned;
    const float kept = (1.0F - origin.z) * (front ? 1.0F : sheet.duplex);

    const auto films_at = [&](const float2 at, const uint group) { return plate_films(surroundings, smooth, sheet_window(around, texture_extent(surroundings))(at), group, groups); };
    const auto strayed = [&](const uint group) {
        const float2 films_extent = float2(texture_extent(surroundings));
        const float2 at = sheet_window(around, texture_extent(surroundings))(facing * point) * films_extent;
        return cubic_bspline_taps([&](const float2 tap, const float weight) { return plate_films(surroundings, smooth, tap / films_extent, group, groups) * weight; }, at - 0.5F, bool2(true));
    };
    const float3 washed = carried_away(rows, point, texel, branch(field, 5U));
    const auto bled = [&](const Plate_films own, const uint group) {
        constexpr uint most = 24U;
        const float4 lifted = washed.z * plate_lanes(process, group, 0.0F, [&](const uint index, const uint) { return print_plates(process)[index].ink.solubility; });
        const Steps<most> taps(metal::max(metal::ceil(0.5F * metal::length(washed.xy) / around.texel_size), 1.0F));
        const Plate_films carried = fold(taps, Plate_films{}, [&](const uint tap, const Plate_films held) {
            const float share = (float(tap) + 0.5F) / float(taps.count);
            return held + films_at(facing * point - share * washed.xy, group) * (2.0F * (1.0F - share) / float(taps.count));
        });
        return Plate_films{metal::max(own.share * (1.0F - 0.3F * lifted), lifted * carried.share), own.film * (1.0F - lifted) + lifted * carried.film};
    };
    const auto looked = [&](const Plate_films own, const uint group) { return (washed.z > 0.0F ? bled(own, group) : own) * kept; };
    const auto films = [&](const uint group) { return looked(plate_films(impressions, position, group, groups), group); };
    const bool scatters = !metal::is_null_texture(surroundings) && around.texel_size > texel;
    const auto look = [&](const uint group) {
        const Plate_films near = films(group);
        return Print_place{near, scatters ? looked(strayed(group), group) : near};
    };

    const auto raised_at = [&](const int2 step) { return metal::is_null_texture(ink_relief) ? 0.0F : kept * clamped(ink_relief, int2(position), step).r; };
    const float pressed = plate_marked(sheet.plate_mark, point).w * rubbed(sheet.rubbing, point, texel, branch(field, 3U)).w;
    const Dual<2> tooth = sheet_tooth(process, tooth_relief, facing * point).seen;
    const float2 span = metal::max(float2(metal::min(position + 2U, texture_extent(reflectance)) - metal::max(position, 1U)), 1.0F);
    const float2 rise = float2(raised_at(int2(1, 0)) - raised_at(int2(-1, 0)), raised_at(int2(0, 1)) - raised_at(int2(0, -1))) / (texel * span);
    const bool stacked = !metal::is_null_texture(beneath);
    const float4 below = stacked ? unpremultiply(beneath.read(position)) : float4(0.0F);
    const float4 under = metal::is_null_texture(beneath_relief) ? float4(0.0F) : beneath_relief.read(position);

    const shading_paper_grade grade = stock.grade;
    const auto milled = [&] {
        const Surface_location at{float3(point, 0.0F), float3(texel, 0.0F, 0.0F), float3(0.0F, texel, 0.0F)};
        const auto wires = with<&imaging_paper_stock::tooth>(stock, with<&shading_paper_tooth::height>(stock.tooth, 0.0F));
        const float gathered = stock.tooth.mark > 0.0F ? safe_div(tooth_of(wires, tooth_relief, point, texel, process.paper).seen.value, grade.caliper() * (1.0F - grade.pressed)) : 0.0F;
        return Pigment::from(sheet_bands(stock), grade.scattering * grade.weight) * metal::max(1.0F + grade.formation * grade.clouds(at, branch(field, 13U)).value + gathered, 0.0F);
    };
    const auto handed = [&] {
        const auto at = [&](const metal::texture2d<float, metal::access::sample> plane) { return plane.sample(smooth, sheet_window(process, texture_extent(plane))(point)); };
        const float4 base = at(stock_face);
        const float4 within = at(stock_light);
        return graphics::shading::layer_of({base.rgb * (base.a * (1.0F - within.a)), within.rgb * within.a});
    };
    const Pigment sheeted = metal::is_null_texture(stock_face) || metal::is_null_texture(stock_light) ? milled() : handed();
    const Pigment whole = sheeted * metal::abs(origin.w);
    const Band_spectrum pile = sheeted.opaque();
    const Band_spectrum stains = Pigment::from(float3(sheet.age.color)).absorption * dose.x + Band_spectrum::reflecting(tar_absorption) * dose.y + Band_spectrum::reflecting(char_absorption) * dose.z;
    constexpr float cellulose_index = 1.53F;
    constexpr float water_index = 1.333F;
    const Pigment body{whole.absorption + whole.scattering * stains, whole.scattering * graphics::shading::imbibed_scattering(cellulose_index, dose.w, water_index)};
    const auto repeated = [&] {
        return 1.0F - sheet.duplex * metal::saturate(fold(Steps<(imaging_plate_limit_count + 3U) / 4U>(groups), 0.0F, [&](const uint group, const float held) {
            return held + metal::dot(films_at(turned * point, group).share, float4(1.0F));
        }));
    };
    const auto printed_behind = [&] { return Band_spectrum::reflecting(back.sample(smooth, Sheet_window{turned * float2(process.center), float2(texture_extent(back)) * texel}(turned * point)).rgb); };
    const Band_spectrum behind = !metal::is_null_texture(back) ? printed_behind() : Band_spectrum(sheet.duplex > 0.0F && front ? repeated() : 1.0F);
    const Band_spectrum twice = behind * behind;
    const Band_spectrum ground = (stacked ? Band_spectrum::reflecting(below.rgb) * Band_spectrum(below.a) : pile) * Band_spectrum(sheet.contact) * (front ? twice : Band_spectrum(1.0F));

    const auto choice = [&](const uint index) {
        const auto selected = [&] { return Plate_fields{process, fields}.at(index, plate_place(process, index, facing * point), texel).choice; };
        return process.alternatives > 0U ? screen_index(process, index, selected()) : index;
    };
    const Print_face face = print_face(process, inks, look, choice);
    const Lamp_response seen{lamp, inks, process.count};
    const Lamp_light light = seen(
        printed_reflectance(body.over(ground) * (front ? Band_spectrum(1.0F) : twice), face.inks.light),
        [&](const uint plate) { return films(plate / 4U)[plate % 4U]; },
        !metal::is_null_texture(emission));
    const Band_spectrum once = face.inks.light.passed.mapped([](const float4 returned) { return metal::sqrt(metal::saturate(returned)); });
    const float binder = dielectric_fresnel(1.0F, print_binder_index);
    const Band_spectrum through = graphics::shading::Stacked_light{}.under(body).transmitted * once * behind * Band_spectrum(1.0F - sheet.contact);
    const float3 raised(raised_at(int2(0)) + grade.caliper() * metal::abs(origin.w), rise);
    const Sheet_face own{
        float4(light.color * (1.0F - face.mirrored), shape.w),
        light.emission.rgb * (1.0F - face.mirrored),
        shape.xyz + raised + pressed * float3(tooth.value, facing * tooth.slope) + sheet.contact * under.xyz,
        float4(binder * (1.0F - face.mirrored) + face.facing, metal::max(metal::mix(face.roughness, face.scatter, face.mirrored) * metal::mix(0.65F, 1.0F, pressed), 0.02F)),
        float4(through.color(), face.mirrored)
    };
    const float covered = shape.w + below.a * (1.0F - shape.w);
    const float share = safe_div(shape.w, covered);
    const Sheet_face laid{
        float4(metal::mix(below.rgb, own.color.rgb, share), covered),
        own.emitted * share,
        metal::mix(under.xyz, own.relief, share),
        metal::mix(float4(float3(binder), stock.roughness), own.specular, share),
        own.through * share
    };
    const Sheet_face finished = fold(Steps<imaging_paper_limit_fasteners>(rows.sheet().fasteners.count), laid, [&](const uint index, const Sheet_face held) {
        const imaging_paper_fastener fastener = rows.fasteners()[index];
        const Fastened over = fastened(fastener, pixel, texel, branch(field, 64U + index));
        return over.held > 0.0F ? laid_on(held, over) : held;
    });
    reflectance.write(premultiply(finished.color), position);
    write_bound(relief, float4(finished.relief, finished.color.a), position);
    write_bound(specular, finished.specular, position);
    write_bound(transmission, finished.through, position);
    write_bound(passed, float4(once.color(), 1.0F), position);
    write_bound(emission, float4(finished.emitted * finished.color.a, light.emission.a), position);
}

// --- [LIGHT]

[[host_name("imaging_sheet_light")]] [[kernel]] void sheet_light_kernel(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> reflectance [[texture(1)]],
    metal::texture2d<float, metal::access::read> relief [[texture(2)]],
    metal::texture2d<float, metal::access::read> specular [[texture(3)]],
    metal::texture2d<float, metal::access::read> transmission [[texture(4)]],
    metal::texture2d<float, metal::access::sample> surroundings [[texture(5)]],
    const device imaging_print_process& process [[buffer(0)]],
    const device imaging_print_process& around [[buffer(1)]],
    constant imaging_sheet_light& lamp [[buffer(2)]],
    constant float& highest [[buffer(3)]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(relief));
    const float texel = process.texel_size;
    const imaging_sheet_light light = lamp;
    const float4 color = unpremultiply(reflectance.read(position));
    const float4 shape = relief.read(position);
    const float2 own = sheet_window(process, texture_extent(relief)).place(position, texel);
    const auto beyond = [&](const float2 at) { return surroundings.sample(smooth, sheet_window(around, texture_extent(surroundings))(at)); };
    const bool surrounded = !metal::is_null_texture(surroundings);
    const float level = surrounded ? beyond(own).x : 0.0F;
    const auto rise = [&](const float2 step) {
        const float2 at = graphics::shading::sample_position(position) + step;
        const bool seen = !surrounded || metal::all(at >= 0.0F && at < extent);
        const float4 there = seen ? bilinear(relief, at) : beyond(own + step * texel);
        return there.w * (there.x - (seen ? shape.x : level));
    };
    const float lit = light.reaching(rise, highest, texel);
    output.write(premultiply(float4(light(color.rgb, shape.yz, specular.read(position), transmission.read(position), lit), color.a)), position);
}
