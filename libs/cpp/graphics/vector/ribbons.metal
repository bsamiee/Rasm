#include <metal_stdlib>

#include "graphics/scheduling/ordering.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "media.h"
#include "paints.h"
#include "paths.h"
#include "ribbons.h"
#include "ribbons.hpp"

// --- [VALUES] --------------------------------------------------------------------------

constant bool gathers [[function_constant(vector_ribbon_constant_gathers)]];
constant bool identified [[function_constant(vector_ribbon_constant_identified)]];
constant bool inked [[function_constant(vector_ribbon_constant_inked)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Ribbon_payload {
    uint ribbon;
    uint pieces;
    uint groups;
};

struct Ribbon_corner {
    float4 position [[position, invariant]];
};

struct Ribbon_piece {
    float4 start [[flat]];
    float4 end [[flat]];
    float2 nearness [[flat]];
    float2 before [[flat]];
    float2 after [[flat]];
    float2 limits [[flat]];
    float3 from [[flat]];
    float3 to [[flat]];
    float3 right [[flat]];
    uint ribbon [[flat]];
    uint flags [[flat]];
};

struct Ribbon_fragment {
    Ribbon_corner corner;
    Ribbon_piece piece;
};

struct Ribbon_ink {
    float4 color [[color(0)]];
    half mark [[color(1), function_constant(gathers)]];
    uint identity [[color(2), function_constant(identified)]];
};

namespace {

// --- [FLAGS]

constexpr constant uint ribbon_beneath = 1U << 0U;
constexpr constant uint ribbon_resolves = 1U << 1U;
constexpr constant uint ribbon_opens = 1U << 2U;
constexpr constant uint ribbon_closes = 1U << 3U;

// --- [DISTANCES]

struct Ribbon_sum {
    float length;
    bool restarted;

    static auto of(const uint stored) -> Ribbon_sum { return {as_type<float>(stored & ~uint(vector_ribbon_restart)), (stored & vector_ribbon_restart) != 0U}; }

    auto stored() const -> uint { return as_type<uint>(length) | (restarted ? uint(vector_ribbon_restart) : 0U); }

    auto then(const Ribbon_sum next) const -> Ribbon_sum { return {next.restarted ? next.length : length + next.length, restarted || next.restarted}; }
};

// --- [RUNS]

struct Ribbon_spot {
    float4 clip;
    float3 position;
    float width;
    float along;

    auto toward(const Ribbon_spot other, const float share) const -> Ribbon_spot {
        return {metal::mix(clip, other.clip, share), metal::mix(position, other.position, share), metal::mix(width, other.width, share), metal::mix(along, other.along, share)};
    }

    auto ahead(const Ribbon_spot other, const float nearest) const -> Ribbon_spot {
        return clip.w < nearest && other.clip.w > nearest ? toward(other, (nearest - clip.w) / (other.clip.w - clip.w)) : *this;
    }

    auto pixel(const float2 extent) const -> float2 { return shading::ndc_to_pixel(clip.xy / clip.w, extent); }
};

struct Ribbon_run {
    vector_ribbon ribbon;
    vector_ribbon_path path;
    metal::float4x4 transform;
    const device vector_joint* joints;
    const device float* distances;

    auto joint(const uint place) const -> Ribbon_spot {
        const uint last = path.joint_count - 1U;
        const uint laps = path.closed != 0U ? place / path.joint_count : 0U;
        const uint at = path.first_joint + (path.closed != 0U ? place % path.joint_count : metal::min(place, last));
        const vector_joint held = joints[at];
        const float3 position(held.position);
        const auto lapped = [&] {
            return float(laps) * (distances[path.first_joint + last] + metal::distance(float3(joints[path.first_joint + last].position), float3(joints[path.first_joint].position)));
        };
        return {transform * float4(position, 1.0F), position, held.width, distances[at] + (laps > 0U ? lapped() : 0.0F)};
    }

    auto end(const vector_ribbon_end at) const -> Ribbon_spot { return joint(at.piece).toward(joint(at.piece + 1U), at.share); }

    auto rings() const -> bool { return path.closed != 0U && ribbon.start.share <= 0.0F && ribbon.end.share >= 1.0F && ribbon.end.piece + 1U == ribbon.start.piece + path.joint_count; }

    auto at(const uint place, const uint pieces) const -> Ribbon_spot { return place == 0U ? end(ribbon.start) : place >= pieces ? end(ribbon.end) : joint(ribbon.start.piece + place); }
};

struct Ribbon_section {
    float2 left;
    float2 right;
    float2 owned;

    static auto of(const float2 arriving, const float2 at, const float2 leaving, const float2 own, const float outward, const float reach) -> Ribbon_section {
        constexpr float sharpest = 1.0F;
        const float2 middle = arriving + leaving;
        const float opened = metal::length(middle);
        const bool shared = metal::any(arriving != 0.0F) && metal::any(leaving != 0.0F);
        const auto joined = [&] {
            const float2 across = (2.0F * reach / (opened * opened)) * float2(-middle.y, middle.x);
            return Ribbon_section{at - across, at + across, float2(0.0F)};
        };
        const auto parted = [&] {
            const float2 across = reach * float2(-own.y, own.x);
            const float2 tip = at + outward * reach * own;
            return Ribbon_section{tip - across, tip + across, shared ? (opened > 0x1p-10F ? middle : arriving) : float2(0.0F)};
        };
        return shared && opened >= sharpest ? joined() : parted();
    }
};

// --- [DASHES]

struct Ribbon_dashes {
    const device float* lengths;
    uint entries;
    uint pairs;
    float period;
    float phase;

    static auto of(const device float* const dashes, const vector_stroke stroke) -> Ribbon_dashes {
        const device float* const own = dashes + stroke.first_dash;
        const uint entries = Steps<vector_dash_limit>(stroke.dash_count).count;
        const uint pairs = (entries & 1U) != 0U ? entries : entries / 2U;
        const float period = fold(Steps<2U * vector_dash_limit>(2U * pairs), 0.0F, [&](const uint at, const float sum) { return sum + metal::max(own[at % entries], 0.0F); });
        return {own, entries, pairs, period, stroke.dash_phase};
    }

    template <typename State, typename Step>
    auto each_drawn(const State start, const Step step) const -> State {
        struct Walk {
            float at;
            State state;
        };

        return fold(Steps<vector_dash_limit>(pairs), Walk{0.0F, start}, [&](const uint pair, const Walk held) {
            const float2 own(metal::max(lengths[2U * pair % entries], 0.0F), metal::max(lengths[(2U * pair + 1U) % entries], 0.0F));
            return Walk{held.at + own.x + own.y, step(float2(held.at, held.at + own.x), held.state)};
        }).state;
    }

    auto inked(const float along, const float footprint, const float grown) const -> float {
        return metal::saturate(each_drawn(0.0F, [&](const float2 dash, const float sum) {
            const float length = metal::min(dash.y - dash.x + 2.0F * grown, period);
            return sum + shading::periodic_area((dash.x - grown) / period, length / period, (along + phase) / period, footprint / period);
        }));
    }

    auto beyond(const float along) const -> float {
        const float within = along + phase - period * metal::floor((along + phase) / period);
        return each_drawn(INFINITY, [&](const float2 dash, const float held) {
            const float middle = 0.5F * (dash.x + dash.y);
            const float apart = within - middle - period * metal::rint((within - middle) / period);
            const float gap = metal::copysign(metal::max(metal::abs(apart) - 0.5F * (dash.y - dash.x), 0.0F), apart);
            return metal::abs(gap) < metal::abs(held) ? gap : held;
        });
    }
};

// --- [LINES]

struct Ribbon_line {
    Ribbon_piece piece;
    vector_stroke stroke;
    float2 heading;
    float length;
    float share;
    float rate;
    float half_width;
    float pressure;
    float along;
    float2 offset;
    float2 passed;

    static auto of(const Ribbon_piece piece, const vector_stroke stroke, constant vector_ribbon_view& view, const float2 pixel) -> Ribbon_line {
        const float2 chord = piece.end.xy - piece.start.xy;
        const float length = metal::length(chord);
        const float2 unit = safe_normalize(chord);
        const float2 heading = metal::any(unit != 0.0F) ? unit : float2(1.0F, 0.0F);
        const float raw = metal::dot(pixel - piece.start.xy, heading);
        const bool2 square((piece.flags & ribbon_opens) != 0U && stroke.start_cap != vector_cap_round, (piece.flags & ribbon_closes) != 0U && stroke.end_cap != vector_cap_round);
        const float foot = metal::clamp(raw, square.x ? -INFINITY : 0.0F, square.y ? INFINITY : length);
        const float seen = metal::saturate(safe_div(raw, length));
        const float nearness = metal::mix(piece.nearness.x, piece.nearness.y, seen);
        const float share = seen * piece.nearness.y / nearness;
        const float along = metal::mix(piece.start.w, piece.end.w, share);
        const float rate = safe_div((piece.end.w - piece.start.w) * piece.nearness.x * piece.nearness.y, length * nearness * nearness, 1.0F / (view.scale * nearness));
        const float unit_length = stroke.space == vector_width_space_path ? 1.0F : rate;
        const float2 tapers = safe_div(float2(along - piece.limits.x, piece.limits.y - along), unit_length * metal::max(float2(stroke.start_taper, stroke.end_taper), 0.0F), float2(1.0F));
        const float2 tapered = metal::saturate(tapers);
        const float widened = stroke.space == vector_width_space_path ? view.scale * nearness : 1.0F;
        const float half_width = metal::mix(piece.start.z, piece.end.z, seen) * tapered.x * tapered.y;
        const float2 offset = pixel - (piece.start.xy + foot * heading + stroke.offset * widened * float2(-heading.y, heading.x));
        return {piece, stroke, heading, length, share, rate, half_width, metal::saturate(safe_div(half_width, 0.5F * stroke.width * widened)), along, offset, float2(raw, length - raw)};
    }

    auto ended(const vector_cap cap, const float before) const -> float {
        const float reach = cap == vector_cap_square ? half_width : 0.0F;
        return Shape_contour{-(before + reach), heading}.area();
    }

    auto body(const float2 gap) const -> float { return half_width > 0.0F ? Shape_contour::around(offset + gap, half_width).area() : 0.0F; }

    auto dashed(const Ribbon_dashes dashes, const float scale) const -> float {
        constexpr float2 resolved(2.0F, 4.0F);
        const float footprint = rate / scale;
        const float across = half_width * footprint;
        const vector_cap cap = stroke.start_cap;
        const auto grown = [&] {
            switch (cap) {
            case vector_cap_butt:
            case vector_cap_brushed:
                return 0.0F;
            case vector_cap_square:
                return across;
            case vector_cap_round:
                return 0.25F * M_PI_F * across;
            }
        };
        const float even = body(float2(0.0F)) * dashes.inked(along / scale, footprint, grown());
        const float round = cap == vector_cap_round ? metal::smoothstep(resolved.x, resolved.y, dashes.period / footprint) : 0.0F;
        return round > 0.0F ? metal::mix(even, body(heading * (dashes.beyond(along / scale) / footprint)), round) : even;
    }

    auto covered(const Ribbon_dashes dashes, const bool moving) const -> float {
        const auto patterned = [&] {
            const auto halved = [&] {
                const float level = metal::log2(rate);
                const float whole = metal::floor(level);
                return metal::mix(dashed(dashes, metal::exp2(whole)), dashed(dashes, metal::exp2(whole + 1.0F)), level - whole);
            };
            return stroke.space == vector_width_space_path ? dashed(dashes, 1.0F) : moving && rate > 0.0F ? halved() : dashed(dashes, rate);
        };
        const float opened = (piece.flags & ribbon_opens) != 0U && stroke.start_cap != vector_cap_round ? ended(stroke.start_cap, passed.x) : 1.0F;
        const float closed = (piece.flags & ribbon_closes) != 0U && stroke.end_cap != vector_cap_round ? ended(stroke.end_cap, passed.y) : 1.0F;
        return (dashes.period > 0.0F ? patterned() : body(float2(0.0F))) * opened * closed;
    }

    auto pen(const vector_page page, const float speed) const -> Pen_place {
        const float step = page.unit * rate;
        return {
            {step * offset, metal::float2x2(step)},
            page.unit * (along - piece.limits.x),
            page.unit * (piece.limits.y - along),
            step * wedge(heading, offset),
            step * half_width,
            metal::precise::atan2(heading.y, heading.x),
            pressure,
            float2(0.0F),
            speed
        };
    }

    auto flat(const vector_page page, const float2 pixel) const -> Page_place {
        const auto viewed = [&] { return page.at(float3(pixel, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)); };
        const auto drawn = [&] {
            const float3 ahead = safe_normalize(piece.to - piece.from);
            const float3 point = metal::mix(piece.from, piece.to, share) + rate * wedge(heading, offset) * piece.right;
            return page.at(point, rate * (heading.x * ahead - heading.y * piece.right), rate * (heading.y * ahead + heading.x * piece.right));
        };
        return page.space == vector_page_space_view ? viewed() : drawn();
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [DISTANCES]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_ribbon_steps(
    device uint* const steps [[buffer(0)]], const device vector_joint* const joints [[buffer(1)]], constant uint& count [[buffer(2)]], const uint joint [[thread_position_in_grid]]) {
    const auto stepped = [&] {
        const float length = joint > 0U ? metal::distance(float3(joints[joint - 1U].position), float3(joints[joint].position)) : 0.0F;
        steps[joint] = Ribbon_sum{length, false}.stored();
    };
    joint < count ? stepped() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_ribbon_starts(
    device uint* const steps [[buffer(0)]], const device vector_ribbon_path* const paths [[buffer(1)]], constant uint& count [[buffer(2)]], const uint path [[thread_position_in_grid]]) {
    (path < count && paths[path].joint_count > 0U) ? void(steps[paths[path].first_joint] = Ribbon_sum{0.0F, true}.stored()) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_ribbon_totals(
    device uint* const totals [[buffer(0)]], const device uint* const steps [[buffer(1)]], constant uint& count [[buffer(2)]], const uint block [[thread_position_in_grid]]) {
    const uint first = block * vector_ribbon_block;
    const auto summed = [&] {
        totals[block] =
            fold(Steps<vector_ribbon_block>(count - first), Ribbon_sum{0.0F, false}, [&](const uint at, const Ribbon_sum held) { return held.then(Ribbon_sum::of(steps[first + at])); }).stored();
    };
    first <= count ? summed() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_ribbon_sums(device float* const sums [[buffer(0)]],
    const device uint* const steps [[buffer(1)]],
    const device float* const carries [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint block [[thread_position_in_grid]]) {
    const uint first = block * vector_ribbon_block;
    const auto summed = [&] {
        fold(Steps<vector_ribbon_block>(count - first), Ribbon_sum{block > 0U ? carries[block - 1U] : 0.0F, false}, [&](const uint at, const Ribbon_sum held) {
            const Ribbon_sum next = held.then(Ribbon_sum::of(steps[first + at]));
            sums[first + at] = next.length;
            return next;
        });
    };
    first < count ? summed() : void();
}

// --- [LINES]

[[object, max_total_threadgroups_per_mesh_grid(vector_ribbon_group_limit)]] void vector_ribbon_object(object_data Ribbon_payload& payload [[payload]],
    metal::mesh_grid_properties grid,
    const device vector_ribbon* const ribbons [[buffer(vector_ribbon_slot_ribbons)]],
    const uint index [[threadgroup_position_in_grid]]) {
    const vector_ribbon ribbon = ribbons[index];
    const uint layers = (ribbon.beneath != vector_none ? 2U : 1U) * (gathers ? 2U : 1U);
    const uint pieces = metal::subsat(ribbon.end.piece + 1U, ribbon.start.piece);
    const uint groups = metal::min((pieces + vector_ribbon_group_pieces - 1U) / vector_ribbon_group_pieces, uint(vector_ribbon_group_limit) / layers);
    payload = {index, metal::min(pieces, groups * vector_ribbon_group_pieces), groups};
    grid.set_threadgroups_per_grid(uint3(layers * groups, 1U, 1U));
}

[[mesh, max_total_threads_per_threadgroup(vector_ribbon_group_pieces)]] void vector_ribbon_mesh(
    metal::mesh<Ribbon_corner, Ribbon_piece, 4U * vector_ribbon_group_pieces, 2U * vector_ribbon_group_pieces, metal::topology::triangle> output,
    const object_data Ribbon_payload& payload [[payload]],
    const device vector_ribbon* const ribbons [[buffer(vector_ribbon_slot_ribbons)]],
    const device vector_ribbon_path* const paths [[buffer(vector_ribbon_slot_paths)]],
    const device vector_joint* const joints [[buffer(vector_ribbon_slot_joints)]],
    const device float* const distances [[buffer(vector_ribbon_slot_distances)]],
    const device vector_stroke* const strokes [[buffer(vector_ribbon_slot_strokes)]],
    constant vector_ribbon_view& view [[buffer(vector_ribbon_slot_view)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint thread [[thread_index_in_threadgroup]]) {
    const vector_ribbon ribbon = ribbons[payload.ribbon];
    const Ribbon_run run{ribbon, paths[ribbon.path], transform(view.transform), joints, distances};
    const uint layer = group / payload.groups;
    const uint first = (group % payload.groups) * vector_ribbon_group_pieces;
    const uint count = metal::min(metal::subsat(payload.pieces, first), uint(vector_ribbon_group_pieces));
    const uint place = first + thread;
    const bool halo = ribbon.beneath != vector_none && layer < (gathers ? 2U : 1U);
    const bool resolves = gathers && (layer & 1U) != 0U;
    const auto drawn = [&] {
        const vector_stroke stroke = strokes[halo ? ribbon.beneath : ribbon.stroke];
        const float2 extent(view.extent);
        const bool rings = run.rings();
        const bool opens = place == 0U && !rings;
        const bool closes = place + 1U == payload.pieces && !rings;
        const Ribbon_spot held = run.at(place, payload.pieces);
        const Ribbon_spot next = run.at(place + 1U, payload.pieces);
        const Ribbon_spot start = held.ahead(next, view.nearest);
        const Ribbon_spot end = next.ahead(held, view.nearest);
        const bool seen = metal::min(start.clip.w, end.clip.w) >= view.nearest;
        const float2 a = start.pixel(extent);
        const float2 b = end.pixel(extent);
        const auto turned = [&](const Ribbon_spot other, const Ribbon_spot at, const float2 pixel) { return other.ahead(at, view.nearest).pixel(extent) - pixel; };
        const float2 arriving = opens ? float2(0.0F) : -safe_normalize(turned(place > 0U ? run.at(place - 1U, payload.pieces) : run.joint(ribbon.end.piece), start, a));
        const float2 leaving = closes ? float2(0.0F) : safe_normalize(turned(place + 1U < payload.pieces ? run.at(place + 2U, payload.pieces) : run.joint(ribbon.start.piece + 1U), end, b));
        const float2 unit = safe_normalize(b - a);
        const float2 own = metal::any(unit != 0.0F) ? unit : float2(1.0F, 0.0F);
        const auto widened = [&](const Ribbon_spot at) { return stroke.space == vector_width_space_path ? view.scale / at.clip.w : 1.0F; };
        const float2 half_width = 0.5F * stroke.width * float2(start.width * widened(start), end.width * widened(end));
        const float2 reach = half_width + metal::abs(stroke.offset) * float2(widened(start), widened(end)) + 1.0F;
        const Ribbon_section opening = Ribbon_section::of(arriving, a, own, own, -1.0F, reach.x);
        const Ribbon_section closing = Ribbon_section::of(own, b, leaving, own, 1.0F, reach.y);
        const auto corner = [&](const float2 pixel, const Ribbon_spot at) {
            return Ribbon_corner{seen ? float4(shading::clip_to_ndc(pixel, extent), at.clip.z / at.clip.w, 1.0F) : float4(2.0F, 2.0F, 0.0F, 1.0F)};
        };
        const uint base = 4U * thread;
        output.set_vertex(base, corner(opening.left, start));
        output.set_vertex(base + 1U, corner(opening.right, start));
        output.set_vertex(base + 2U, corner(closing.left, end));
        output.set_vertex(base + 3U, corner(closing.right, end));
        const auto sided = [&] {
            const float3 ahead = safe_normalize(end.position - start.position);
            const float3 beside(-ahead.y, ahead.x, 0.0F);
            const float4 moved = run.transform * float4(beside, 0.0F);
            return wedge(own, (moved.xy - start.clip.xy / start.clip.w * moved.w) * float2(extent.x, -extent.y)) < 0.0F ? -beside : beside;
        };
        const Ribbon_piece piece{
            float4(a, half_width.x, start.along),
            float4(b, half_width.y, end.along),
            1.0F / float2(start.clip.w, end.clip.w),
            opening.owned,
            closing.owned,
            float2(run.at(0U, payload.pieces).along, run.at(payload.pieces, payload.pieces).along),
            start.position,
            end.position,
            inked ? sided() : float3(0.0F),
            payload.ribbon,
            (halo ? ribbon_beneath : 0U) | (resolves ? ribbon_resolves : 0U) | (opens ? ribbon_opens : 0U) | (closes ? ribbon_closes : 0U)
        };
        const metal::array<uint, 6> corners{{0U, 1U, 2U, 2U, 1U, 3U}};
        each(Steps<6U>(), [&](const uint at) { output.set_index(6U * thread + at, uchar(base + corners[at])); });
        each(Steps<2U>(), [&](const uint at) { output.set_primitive(2U * thread + at, piece); });
    };
    thread == 0U ? output.set_primitive_count(2U * count) : void();
    thread < count ? drawn() : void();
}

[[fragment]] auto vector_ribbon_fragment(const Ribbon_fragment input [[stage_in]],
    const float4 color [[color(0), function_constant(gathers)]],
    const half mark [[color(1), function_constant(gathers)]],
    const uint identity [[color(2), function_constant(identified)]],
    const device vector_ribbon* const ribbons [[buffer(vector_ribbon_slot_ribbons)]],
    const device vector_stroke* const strokes [[buffer(vector_ribbon_slot_strokes)]],
    constant vector_ribbon_view& view [[buffer(vector_ribbon_slot_view)]],
    const device float* const dashes [[buffer(vector_ribbon_slot_dashes)]],
    const device vector_paint* const paints [[buffer(vector_ribbon_slot_paints)]],
    const device vector_medium* const media [[buffer(vector_ribbon_slot_media), function_constant(inked)]],
    constant vector_page& page [[buffer(vector_ribbon_slot_page), function_constant(inked)]],
    const metal::texture2d<float> heights [[texture(0), function_constant(inked)]]) -> Ribbon_ink {
    const Ribbon_piece piece = input.piece;
    const vector_ribbon ribbon = ribbons[piece.ribbon];
    const float2 pixel = input.corner.position.xy;
    const bool halo = (piece.flags & ribbon_beneath) != 0U;
    const uint paint = halo ? ribbon.beneath_paint : ribbon.paint;
    const uint named = identified ? identity : 0U;
    const auto laid = [&] {
        const uint number = halo ? ribbon.beneath : ribbon.stroke;
        const vector_stroke stroke = strokes[number];
        const Ribbon_line line = Ribbon_line::of(piece, stroke, view, pixel);
        const float covered = line.covered(Ribbon_dashes::of(dashes, stroke), view.moving != 0U);
        const auto hidden = [&] {
            const vector_page sheet = page;
            const vector_medium medium = media[number];
            return medium.hidden(medium.laid(sheet, line.pen(sheet, medium.speed), line.flat(sheet, pixel), ribbon.path, heights));
        };
        return inked && !halo && covered > 0.0F ? covered * hidden() : covered;
    };
    const auto shown = [&](const float share) { return paint != vector_none ? premultiply(float4(paints[paint].tint), share) : float4(0.0F); };
    const auto answered = [&](const float share) { return !halo && share >= 0.5F ? ribbon.identity : named; };
    const bool owned = gathers || (metal::dot(pixel - piece.end.xy, piece.after) <= 0.0F && (metal::all(piece.before == 0.0F) || metal::dot(pixel - piece.start.xy, piece.before) > 0.0F));
    const auto resolved = [&] {
        const float share = float(mark);
        return Ribbon_ink{paint != vector_none ? source_over(color, shown(share)) : color * (1.0F - share), 0.0H, answered(share)};
    };
    const auto gathered = [&] { return Ribbon_ink{color, metal::max(mark, half(laid())), named}; };
    const auto direct = [&] {
        const float share = owned ? laid() : 0.0F;
        return Ribbon_ink{shown(share), 0.0H, answered(share)};
    };
    return !gathers ? direct() : (piece.flags & ribbon_resolves) != 0U ? resolved() : gathered();
}
