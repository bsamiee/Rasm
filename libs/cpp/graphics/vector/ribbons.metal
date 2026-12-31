#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "chains.hxx"
#include "media.h"
#include "paints.h"
#include "paths.h"
#include "ribbons.h"
#include "strokes.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant bool colored_stated [[function_constant(vector_ribbon_constant_colored)]];
constant bool gathers_stated [[function_constant(vector_ribbon_constant_gathers)]];
constant bool identified_stated [[function_constant(vector_ribbon_constant_identified)]];
constant bool inked_stated [[function_constant(vector_ribbon_constant_inked)]];
constant bool moves_stated [[function_constant(vector_ribbon_constant_moves)]];
constant bool ranged_stated [[function_constant(vector_ribbon_constant_ranged)]];
constant bool sketched_stated [[function_constant(vector_ribbon_constant_sketched)]];

const device vector_ribbon* constant counted_ribbons [[buffer(vector_ribbon_slot_ribbons)]];
const device vector_stroke* constant counted_strokes [[buffer(vector_ribbon_slot_strokes)]];
const device vector_sketch* constant counted_sketches [[buffer(vector_ribbon_slot_sketches), function_constant(sketched_stated)]];
constant uint* constant row_capacity [[buffer(vector_ribbon_slot_capacity)]];
const device uint* constant range_sums [[buffer(vector_ribbon_slot_range_sums)]];

constexpr constant uint ribbon_beneath = 1U << 0U;
constexpr constant uint ribbon_resolves = 1U << 1U;
constexpr constant uint ribbon_opens = 1U << 2U;
constexpr constant uint ribbon_closes = 1U << 3U;
constexpr constant uint ribbon_tip = 1U << 4U;
constexpr constant uint ribbon_first = 1U << 5U;
constexpr constant uint ribbon_ringed = 1U << 6U;
constexpr constant uint ribbon_pass = 7U;
constexpr constant float farthest_stray = 3.0F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [STAGES]

struct Ribbon_payload {
    ulong pieces;
    uint tips;
    uint groups;
    uint ribbon;
    uint first_group;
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
    half4 first_ink [[flat]];
    half4 last_ink [[flat]];
    float2 depths [[flat]];
    float whole [[flat]];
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
    half mark [[color(1), function_constant(gathers_stated)]];
    uint identity [[color(2), function_constant(identified_stated)]];
};

namespace {

// --- [RUNS]

struct Ribbon_spot {
    float4 clip;
    float3 position;
    float width;
    float along;
    float4 values;

    auto toward(const Ribbon_spot other, const float share) const -> Ribbon_spot {
        return {
            metal::mix(clip, other.clip, share),
            metal::mix(position, other.position, share),
            metal::mix(width, other.width, share),
            metal::mix(along, other.along, share),
            metal::mix(values, other.values, share)
        };
    }

    auto ahead(const Ribbon_spot other, const float nearest) const -> Ribbon_spot {
        return clip.w < nearest && other.clip.w > nearest ? toward(other, (nearest - clip.w) / (other.clip.w - clip.w)) : *this;
    }

    auto pixel(const float2 extent) const -> float2 { return graphics::shading::ndc_to_pixel(clip.xy / clip.w, extent); }
};

struct Ribbon_run {
    vector_ribbon ribbon;
    vector_ribbon_path path;
    metal::float4x4 transform;
    const device vector_joint* joints;
    const device float* distances;

    auto index(const ulong place) const -> size_t {
        return path.first_joint + (path.closed != 0U ? place % path.joint_count : metal::min(place, ulong(path.joint_count - 1U)));
    }

    auto joint(const ulong place) const -> Ribbon_spot {
        const ulong laps = path.closed != 0U ? place / path.joint_count : 0UL;
        const size_t at = index(place);
        const vector_joint held = joints[at];
        const float3 position(held.position);
        return {transform * float4(position, 1.0F), position, metal::abs(held.width), distances[at] + (laps > 0UL ? float(laps) * whole() : 0.0F), float4(held.values)};
    }

    auto whole() const -> float {
        const size_t last = size_t(path.first_joint) + path.joint_count - 1U;
        return distances[last] + (path.closed != 0U && !metal::signbit(joints[last].width) ? Path_length::distance(float3(joints[last].position), float3(joints[path.first_joint].position)) : 0.0F);
    }

    auto end(const vector_ribbon_end at) const -> Ribbon_spot {
        const ulong place = at.piece;
        const Ribbon_spot spot = at.share <= 0.0F ? joint(place) : at.share >= 1.0F ? joint(place + 1UL) : joint(place).toward(joint(place + 1UL), at.share);
        return with<&Ribbon_spot::values>(spot, float4(at.values));
    }

    auto lifts(const ulong piece) const -> bool { return metal::signbit(joints[index(piece)].width); }

    auto opens() const -> bool {
        const ulong first = ribbon.start.piece;
        return ribbon.start.share == 0.0F && (first > 0UL ? lifts(first - 1UL) : path.closed == 0U || lifts(path.joint_count - 1U));
    }

    auto closes() const -> bool {
        const ulong last = ulong(ribbon.end.piece) + 1UL;
        return ribbon.end.share == 1.0F && ((path.closed == 0U && last + 1UL == path.joint_count) || lifts(last));
    }

    auto rings() const -> bool { return path.closed != 0U && ribbon.start.share <= 0.0F && ribbon.end.share >= 1.0F && ulong(ribbon.end.piece) + 1UL == ulong(ribbon.start.piece) + path.joint_count; }

    auto at(const ulong place, const ulong pieces) const -> Ribbon_spot { return place == 0UL ? end(ribbon.start) : place >= pieces ? end(ribbon.end) : joint(ribbon.start.piece + place); }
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

struct Ribbon_work {
    ulong pieces = 0UL;
    uint tips = 0U;
    uint groups MEANING("Mesh groups of one layer") = 0U;
    uint layers = 1U;

    static auto of(const vector_ribbon ribbon, const device vector_stroke* const strokes, const device vector_sketch* const sketches) -> Ribbon_work;
    static auto of(const uint row) -> Ribbon_work;

    auto fits() const -> bool { return groups <= uint(vector_ribbon_group_limit) / layers; }

    MEANING("Ranges of one layer") auto spans() const -> uint { return (groups + vector_ribbon_group_limit - 1U) / vector_ribbon_group_limit; }

    auto ranges() const -> uint { return groups == 0U ? 0U : fits() ? 1U : layers * spans(); }

    auto first_group(const uint range) const -> uint { return range / spans() * groups + range % spans() * vector_ribbon_group_limit; }

    auto launched(const uint first) const -> uint { return fits() ? layers * groups : metal::min(groups - first % groups, uint(vector_ribbon_group_limit)); }
};

// --- [STROKES]

struct Ribbon_hand {
    vector_sketch sketch;
    uint key;
    float4 draws;

    static auto of(const device vector_sketch* const sketches, const uint stroke, const uint path, const uint flags) -> Ribbon_hand {
        const vector_sketch sketch = sketches[stroke];
        const uint key = branch(branch(sketch.seed, path), flags >> ribbon_pass);
        return {sketch, key, unit_draws(key)};
    }

    auto stray(const float along) const -> float {
        const float wander = sketch.wavelength > 0.0F ? gradient_noise(float2(along / sketch.wavelength, draws.x), key) : 0.0F;
        return sketch.wobble * metal::clamp(M_SQRT1_2_F * (wander + 3.4641016F * (draws.y - 0.5F)), -farthest_stray, farthest_stray);
    }

    auto pressed(const float share) const -> float { return metal::mix(sketch.end_pressure, 1.0F, metal::powr(metal::saturate(metal::sinpi(metal::saturate(share))), sketch.pressing)); }

    auto shown(const float depth) const -> float { return 1.0F - sketch.fading * (sketch.fading_reach > 0.0F ? metal::smoothstep(0.0F, sketch.fading_reach, depth) : 0.0F); }
};

struct Ribbon_line {
    Ribbon_piece piece;
    vector_stroke stroke;
    metal::float2x2 nib MEANING("Round pen to the one that draws");
    metal::float2x2 inverse;
    float2 heading;
    float share;
    float rate;
    float half_width;
    float pressure;
    float along;
    float2 offset;
    float2 passed;
    float2 bristles;
    float pixels;

    auto drawn(const Shape_contour held) const -> float {
        const float2 slope = held.slope * inverse;
        const float steepness = metal::max(metal::length(slope), FLT_MIN);
        return Shape_contour{held.distance / steepness, slope / steepness, held.width / steepness}.area();
    }

    auto way() const -> float2 {
        const float2 direction = piece.end.xy - piece.start.xy;
        return metal::any(direction != 0.0F) ? metal::normalize(direction) : float2(1.0F, 0.0F);
    }

    auto beside() const -> float2 { return nib * offset; }

    auto ended(const vector_cap cap, const float before) const -> float {
        const auto brushed = [&] {
            const float across = wedge(heading, offset) + half_width;
            const uint index = uint(metal::max(0.0F, metal::floor(across / bristles.x)));
            const float draw = unit_draws(piece.ribbon, index).x;
            return bristles.y * draw * draw;
        };
        const float reach = cap == vector_cap_square ? half_width : cap == vector_cap_brushed && bristles.x > 0.0F ? brushed() : 0.0F;
        return drawn(Shape_contour{-(before + reach), heading});
    }

    auto body(const float gap = 0.0F) const -> float { return half_width > 0.0F ? drawn(Shape_contour::around(offset + gap * (inverse * way()), half_width)) : 0.0F; }

    auto dashed(const Dash_pattern stated, const float scale) const -> float;

    auto covered(const Dash_pattern dashes, const bool moving) const -> float {
        const auto patterned = [&] {
            const auto halved = [&] {
                const float level = metal::log2(rate);
                const float whole = metal::floor(level);
                return metal::mix(dashed(dashes, pixels * metal::exp2(whole)), dashed(dashes, pixels * metal::exp2(whole + 1.0F)), level - whole);
            };
            return (stroke.unit == vector_unit_user || stroke.unit == vector_unit_drawing) ? dashed(dashes, 1.0F) : moving && rate > 0.0F ? halved() : dashed(dashes, rate * pixels);
        };
        const float opened = (piece.flags & ribbon_opens) != 0U && stroke.start.cap != vector_cap_round ? ended(stroke.start.cap, passed.x) : 1.0F;
        const float closed = (piece.flags & ribbon_closes) != 0U && stroke.end.cap != vector_cap_round ? ended(stroke.end.cap, passed.y) : 1.0F;
        return (dashes.period > 0.0F ? patterned() : body()) * opened * closed;
    }

    auto pen(const vector_page page, const float speed, const float2 lean) const -> Pen_place {
        const float step = page.unit * rate;
        const float2 forward = way();
        return {
            {step * beside(), metal::float2x2(step)},
            page.unit * along,
            page.unit * (piece.whole - along),
            step * wedge(forward, beside()),
            step * half_width / metal::length(float2(-heading.y, heading.x) * inverse),
            metal::precise::atan2(forward.y, forward.x),
            pressure,
            lean,
            speed
        };
    }

    auto flat(const vector_page page, const float2 pixel) const -> Page_place {
        const auto viewed = [&] { return page.at(float3(pixel, 0.0F), float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F)); };
        const auto drawn = [&] {
            const float3 ahead = safe_normalize(piece.to - piece.from);
            const float2 forward = way();
            const float3 point = metal::mix(piece.from, piece.to, share) + rate * wedge(forward, beside()) * piece.right;
            return page.at(point, rate * (forward.x * ahead - forward.y * piece.right), rate * (forward.y * ahead + forward.x * piece.right));
        };
        return page.space == vector_page_space_view ? viewed() : drawn();
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto gathers() -> bool { return is_function_constant_defined(gathers_stated) && gathers_stated; }

auto sketched() -> bool { return is_function_constant_defined(sketched_stated) && sketched_stated; }

inline auto Ribbon_work::of(const vector_ribbon ribbon, const device vector_stroke* const strokes, const device vector_sketch* const sketches) -> Ribbon_work {
    constexpr uint most_passes = 8U;
    const bool halo = ribbon.beneath != vector_none;
    const auto tipped = [&](const uint stroke) { return vector_end_pointed(strokes[stroke].start) ? 2U : uint(vector_end_pointed(strokes[stroke].end)); };
    const auto counted = [&] {
        const ulong run = ulong(ribbon.end.piece - ribbon.start.piece) + 1UL;
        const uint pointed = metal::max(tipped(ribbon.stroke), halo ? tipped(ribbon.beneath) : 0U);
        const uint passes = sketched() ? metal::clamp(sketches[ribbon.stroke].passes, 1U, most_passes) : 1U;
        return Ribbon_work{run, pointed, uint((run + pointed + vector_ribbon_group_pieces - 1U) / vector_ribbon_group_pieces), (passes + uint(halo)) * (gathers() ? 2U : 1U)};
    };
    return ribbon.end.piece < ribbon.start.piece ? Ribbon_work{} : counted();
}

inline auto Ribbon_work::of(const uint row) -> Ribbon_work { return of(counted_ribbons[row], counted_strokes, counted_sketches); }

auto tip_share(const thread Ribbon_piece& piece, const float lean, const float2 pixel) -> float {
    const float2 along = piece.end.xy;
    const metal::float2x2 frame(float2(-along.y, along.x), along);
    const float2 size(piece.start.z, piece.end.z);
    const float2 local = (pixel - piece.start.xy) * frame + size * float2(lean, 1.0F);
    return Shape_contour::of(triangle(size, lean, 0.0F), local).turned(frame).area();
}

template <typename State, typename Step>
[[gnu::always_inline]] auto each_dash(const Dash_pattern pattern, const State start, const Step step) -> State {
    struct Walked {
        Dash_pattern::Walk at;
        State state;
    };

    return fold(Steps<vector_dash_limit>(pattern.pairs), Walked{{0.0F, 0U, 0.0F}, start}, [&](const uint, const Walked held) {
        return Walked{pattern.next(held.at), step(pattern.span(held.at), held.state)};
    }).state;
}

auto dash_share(const Dash_pattern pattern, const float along, const float footprint, const float grown) -> float {
    return metal::saturate(each_dash(pattern, 0.0F, [&](const float2 dash, const float sum) {
        const float length = metal::min(dash.y - dash.x + 2.0F * grown, pattern.period);
        return sum + periodic_area((dash.x - grown) / pattern.period, length / pattern.period, along / pattern.period, footprint / pattern.period);
    }));
}

auto dash_gap(const Dash_pattern pattern, const float along) -> float {
    return each_dash(pattern, INFINITY, [&](const float2 dash, const float held) {
        const float away = along - 0.5F * (dash.x + dash.y);
        const float apart = away - pattern.period * metal::rint(away / pattern.period);
        const float gap = metal::copysign(metal::max(metal::abs(apart) - 0.5F * (dash.y - dash.x), 0.0F), apart);
        return metal::abs(gap) < metal::abs(held) ? gap : held;
    });
}

inline auto Ribbon_line::dashed(const Dash_pattern stated, const float scale) const -> float {
    constexpr float2 resolved(2.0F, 4.0F);
    const Dash_pattern dashes = stroke.dash_fit != 0U ? stated.fitted(piece.whole / scale, (piece.flags & ribbon_ringed) != 0U) : stated;
    const float footprint = rate / scale;
    const float faded = metal::max(footprint, stroke.dash_fade / scale);
    const float across = half_width * footprint;
    const vector_cap cap = stroke.start.cap;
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
    const float even = body() * dash_share(dashes, along / scale, faded, grown());
    const float round = cap == vector_cap_round && faded <= footprint ? metal::smoothstep(resolved.x, resolved.y, dashes.period / footprint) : 0.0F;
    return round > 0.0F ? metal::mix(even, body(dash_gap(dashes, along / scale) / footprint), round) : even;
}

[[gnu::always_inline]] static inline auto ribbon_line(
    const Ribbon_piece& piece, const vector_stroke stroke, const device vector_station* const stations, const Ribbon_hand hand, constant vector_ribbon_view& view, const float2 pixel) -> Ribbon_line {
    return by_reference([&]() __attribute__((always_inline)) -> Ribbon_line {
        const float2 segment = piece.end.xy - piece.start.xy;
        const float projected = metal::saturate(safe_div(metal::dot(pixel - piece.start.xy, segment), metal::length_squared(segment)));
        const float factor = projected * piece.nearness.y / metal::mix(piece.nearness.x, piece.nearness.y, projected);
        const auto varied = [&] {
            const float distance = metal::mix(piece.start.w, piece.end.w, factor);
            return Pen_stations{stations, stroke, piece.whole}.profile(safe_div(distance, piece.whole)).tip.nib;
        };
        const metal::float2x3 axes = nib_axes(stroke.station_count > 0U ? varied() : stroke.tip.nib);
        const metal::float2x2 inverse = Pen_frame::symmetric(axes[1]);
        const float2 chord = inverse * segment;
        const float2 reached = inverse * (pixel - piece.start.xy);
        const float length = metal::length(chord);
        const float2 unit = safe_normalize(chord);
        const float2 heading = metal::any(unit != 0.0F) ? unit : float2(1.0F, 0.0F);
        const float raw = metal::dot(reached, heading);
        const bool2 square((piece.flags & ribbon_opens) != 0U && stroke.start.cap != vector_cap_round, (piece.flags & ribbon_closes) != 0U && stroke.end.cap != vector_cap_round);
        const float foot = metal::clamp(raw, square.x ? -INFINITY : 0.0F, square.y ? INFINITY : length);
        const float seen = metal::saturate(safe_div(raw, length));
        const float nearness = metal::mix(piece.nearness.x, piece.nearness.y, seen);
        const float share = seen * piece.nearness.y / nearness;
        const float along = metal::mix(piece.start.w, piece.end.w, share);
        const float rate = safe_div((piece.end.w - piece.start.w) * piece.nearness.x * piece.nearness.y, metal::length(segment) * nearness * nearness, 1.0F / (view.scale * nearness));
        const bool scaled = (stroke.unit == vector_unit_user || stroke.unit == vector_unit_drawing);
        const float pixels = vector_length_in_pixels({1.0F, stroke.unit}, view.extent);
        const float2 placed = safe_div(float2(along, piece.whole), float2(scaled ? 1.0F : rate * pixels));
        const Band band = Pen_stations{stations, stroke, placed.y}.at(placed.x);
        const float widened = scaled ? view.scale * nearness : pixels;
        const float pressed = metal::mix(piece.start.z, piece.end.z, seen) * (sketched() ? hand.pressed(safe_div(along, piece.whole)) : 1.0F);
        const float half_width = pressed * safe_div(band.left - band.right, stroke.width);
        const float aside = (band.tip.offset + (sketched() ? hand.stray(along) : 0.0F)) * widened + pressed * safe_div(band.left + band.right - 2.0F * band.tip.offset, stroke.width);
        const float2 offset = reached - foot * heading - aside * float2(-heading.y, heading.x);
        return {
            piece,
            stroke,
            Pen_frame::symmetric(axes[0]),
            inverse,
            heading,
            share,
            rate,
            half_width,
            metal::saturate(safe_div(half_width, 0.5F * stroke.width * widened)),
            along,
            offset,
            float2(raw, length - raw),
            float2(band.tip.bristles) * widened,
            pixels
        };
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RANGES]

[[kernel]] void vector_ribbon_counts(
    device uint* const counts [[buffer(vector_ribbon_slot_counts)]], device uint* const flags [[buffer(vector_ribbon_slot_flags)]], constant uint& drawn [[buffer(vector_ribbon_slot_drawn)]]) {
    const uint row = grid_index().x;
    const Ribbon_work work = row < drawn ? Ribbon_work::of(row) : Ribbon_work{};
    counts[row] = work.ranges();
    flags[row] = uint(!work.fits());
}

[[kernel]] void vector_ribbon_ranges(device vector_ribbon_range* const ranges [[buffer(vector_ribbon_slot_ranges)]]) {
    const uint place = grid_index().x;
    const auto stated = [&] {
        const uint row = partition_point(0U, *row_capacity, [&](const uint at) { return range_sums[at + 1U] <= place; });
        const uint offset = place - range_sums[row];
        ranges[place] = {row, offset == 0U ? 0U : Ribbon_work::of(row).first_group(offset)};
    };
    place < range_sums[*row_capacity] ? stated() : void();
}

[[kernel]] void vector_ribbon_dispatches(device vector_ribbon_dispatch* const dispatches [[buffer(vector_ribbon_slot_dispatch)]],
    const device uint* const flag_sums [[buffer(vector_ribbon_slot_flag_sums)]],
    const device uint* const places [[buffer(vector_ribbon_slot_places)]],
    constant uint& layers [[buffer(vector_ribbon_slot_layers)]]) {
    const uint slot = grid_index().x;
    const uint number = slot / (layers + 1U);
    const uint turn = slot % (layers + 1U);
    const uint count = flag_sums[*row_capacity];
    const auto between = [&] {
        const uint first = number > 0U ? range_sums[places[number - 1U] + 1U] : 0U;
        return uint2(first, range_sums[number < count ? places[number] : *row_capacity] - first);
    };
    const auto layered = [&] {
        const uint row = places[number];
        const Ribbon_work work = Ribbon_work::of(row);
        return turn <= work.layers ? uint2(range_sums[row] + (turn - 1U) * work.spans(), work.spans()) : uint2(0U);
    };
    const uint2 span = turn == 0U && number <= count ? between() : turn > 0U && number < count ? layered() : uint2(0U);
    dispatches[slot] = {span.y, 1U, 1U, span.y > 0U ? span.x : 0U};
}

// --- [DRAWS]

[[object, max_total_threadgroups_per_mesh_grid(vector_ribbon_group_limit)]] void vector_ribbon_object(object_data Ribbon_payload& payload [[payload]],
    metal::mesh_grid_properties grid,
    const device vector_ribbon* const ribbons [[buffer(vector_ribbon_slot_ribbons)]],
    const device vector_stroke* const strokes [[buffer(vector_ribbon_slot_strokes)]],
    const device vector_sketch* const sketches [[buffer(vector_ribbon_slot_sketches), function_constant(sketched_stated)]],
    const device vector_ribbon_range* const ranges [[buffer(vector_ribbon_slot_ranges), function_constant(ranged_stated)]],
    constant vector_ribbon_dispatch& dispatch [[buffer(vector_ribbon_slot_dispatch), function_constant(ranged_stated)]],
    const uint index [[threadgroup_position_in_grid]]) {
    const bool ranged = is_function_constant_defined(ranged_stated) && ranged_stated;
    const auto stated = [&]() -> vector_ribbon_range { return ranges[dispatch.first_range + index]; };
    const vector_ribbon_range range = ranged ? stated() : vector_ribbon_range{index, 0U};
    const Ribbon_work work = Ribbon_work::of(ribbons[range.ribbon], strokes, sketches);
    payload = {work.pieces, work.tips, work.groups, range.ribbon, range.first_group};
    work.groups > 0U ? grid.set_threadgroups_per_grid(uint3(work.launched(range.first_group), 1U, 1U)) : void();
}

[[mesh, max_total_threads_per_threadgroup(vector_ribbon_group_pieces)]] void vector_ribbon_mesh(
    metal::mesh<Ribbon_corner, Ribbon_piece, 4U * vector_ribbon_group_pieces, 2U * vector_ribbon_group_pieces, metal::topology::triangle> output,
    const object_data Ribbon_payload& payload [[payload]],
    const device vector_ribbon* const ribbons [[buffer(vector_ribbon_slot_ribbons)]],
    const device vector_ribbon_path* const paths [[buffer(vector_ribbon_slot_paths)]],
    const device vector_joint* const joints [[buffer(vector_ribbon_slot_joints)]],
    const device float* const distances [[buffer(vector_ribbon_slot_distances)]],
    const device vector_stroke* const strokes [[buffer(vector_ribbon_slot_strokes)]],
    const device vector_sketch* const sketches [[buffer(vector_ribbon_slot_sketches), function_constant(sketched_stated)]],
    constant vector_ribbon_view& view [[buffer(vector_ribbon_slot_view)]],
    const uint group [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    const vector_ribbon ribbon = ribbons[payload.ribbon];
    const Ribbon_run run{ribbon, paths[ribbon.path], transform(view.transform), joints, distances};
    const uint layer = (payload.first_group + group) / payload.groups;
    const ulong opening_piece = ulong((payload.first_group + group) % payload.groups) * vector_ribbon_group_pieces;
    const uint count = run.path.joint_count > 0U ? uint(metal::min(payload.pieces + payload.tips - opening_piece, ulong(vector_ribbon_group_pieces))) : 0U;
    const ulong place = opening_piece + lane;
    const bool inked = is_function_constant_defined(inked_stated) && inked_stated;
    const uint turn = layer / (gathers() ? 2U : 1U);
    const bool halo = ribbon.beneath != vector_none && turn == 0U;
    const uint pass = turn - uint(ribbon.beneath != vector_none && !halo);
    const bool resolves = gathers() && (layer & 1U) != 0U;
    const uint number = halo ? ribbon.beneath : ribbon.stroke;
    const vector_stroke stroke = strokes[number];
    const float2 extent(view.extent);
    const Ribbon_hand hand = sketched() ? Ribbon_hand::of(sketches, number, ribbon.path, pass << ribbon_pass) : Ribbon_hand{};
    const uint layered = (halo ? ribbon_beneath : 0U) | (resolves ? ribbon_resolves : 0U) | pass << ribbon_pass;
    const float pixels = vector_length_in_pixels({1.0F, stroke.unit}, view.extent);
    const auto widened = [&](const Ribbon_spot at) { return (stroke.unit == vector_unit_user || stroke.unit == vector_unit_drawing) ? view.scale / at.clip.w : pixels; };
    const auto corner = [&](const bool seen, const float2 pixel, const Ribbon_spot at) {
        return seen ? float4(graphics::shading::clip_to_ndc(pixel, extent), at.clip.z / at.clip.w, 1.0F) : float4(2.0F, 2.0F, 0.0F, 1.0F);
    };
    const auto covered = [&](const thread metal::array<float4, 4>& corners, const thread Ribbon_piece& piece) {
        const metal::array<uint, 6> order{{0U, 1U, 2U, 2U, 1U, 3U}};
        each(Steps<4U>(), [&](const uint at) { output.set_vertex(4U * lane + at, Ribbon_corner{corners[at]}); });
        each(Steps<6U>(), [&](const uint at) { output.set_index(6U * lane + at, uchar(4U * lane + order[at])); });
        each(Steps<2U>(), [&](const uint at) { output.set_primitive(2U * lane + at, piece); });
    };
    const auto beyond = [&](const Ribbon_spot at, const Ribbon_spot other, const bool first) {
        const float past = end_beyond(first ? stroke.start : stroke.end, branch(ribbon.path, uint(!first))) + (sketched() ? hand.sketch.overshoot * (first ? hand.draws.z : hand.draws.w) : 0.0F);
        const float length = past * ((stroke.unit == vector_unit_user || stroke.unit == vector_unit_drawing) ? 1.0F : pixels * at.clip.w / view.scale);
        return length > 0.0F ? at.toward(other, -safe_div(length, metal::abs(other.along - at.along))) : at;
    };
    const auto drawn = [&] {
        const bool rings = run.rings();
        const bool opens = place == 0UL ? !rings || run.lifts(ribbon.end.piece) : run.lifts(ribbon.start.piece + place - 1UL);
        const bool closes = place + 1UL == payload.pieces ? !rings || run.lifts(ribbon.start.piece) : run.lifts(ribbon.start.piece + place + 1UL);
        const Ribbon_spot from = run.at(place, payload.pieces);
        const Ribbon_spot to = run.at(place + 1UL, payload.pieces);
        const Ribbon_spot held = opens && (place > 0UL || run.opens()) ? beyond(from, to, true) : from;
        const Ribbon_spot next = closes && (place + 1UL < payload.pieces || run.closes()) ? beyond(to, from, false) : to;
        const Ribbon_spot start = held.ahead(next, view.nearest);
        const Ribbon_spot end = next.ahead(held, view.nearest);
        const bool singleton = payload.pieces == 1UL && ribbon.start.share == ribbon.end.share;
        const bool seen = (singleton || !run.lifts(ribbon.start.piece + place)) && metal::min(start.clip.w, end.clip.w) >= view.nearest;
        const float2 a = start.pixel(extent);
        const float2 b = end.pixel(extent);
        const auto turned = [&](const Ribbon_spot other, const Ribbon_spot at, const float2 pixel) { return other.ahead(at, view.nearest).pixel(extent) - pixel; };
        const float2 arriving = opens ? float2(0.0F) : -safe_normalize(turned(place > 0UL ? run.at(place - 1UL, payload.pieces) : run.joint(ribbon.end.piece), start, a));
        const float2 leaving = closes ? float2(0.0F) : safe_normalize(turned(place + 1UL < payload.pieces ? run.at(place + 2UL, payload.pieces) : run.joint(ulong(ribbon.start.piece) + 1UL), end, b));
        const float2 unit = safe_normalize(b - a);
        const float2 own = metal::any(unit != 0.0F) ? unit : float2(1.0F, 0.0F);
        const float2 scales(widened(start), widened(end));
        const float2 half_width = 0.5F * stroke.width * float2(start.width, end.width) * scales;
        const float2 varied = stroke.excursion * metal::max(float2(start.width, end.width), 1.0F) * scales;
        const float2 plain = half_width + (metal::abs(stroke.tip.offset) + stroke.tip.bristles.y) * scales;
        const float2 reach = metal::max(plain, varied) + (sketched() ? farthest_stray * hand.sketch.wobble : 0.0F) * scales + 1.0F;
        const Ribbon_section opening = Ribbon_section::of(arriving, a, own, own, -1.0F, reach.x);
        const Ribbon_section closing = Ribbon_section::of(own, b, leaving, own, 1.0F, reach.y);
        const auto sided = [&] {
            const float3 ahead = safe_normalize(end.position - start.position);
            const float3 beside(-ahead.y, ahead.x, 0.0F);
            const float4 moved = run.transform * float4(beside, 0.0F);
            return wedge(own, (moved.xy - start.clip.xy / start.clip.w * moved.w) * float2(extent.x, -extent.y)) < 0.0F ? -beside : beside;
        };
        covered({{corner(seen, opening.left, start), corner(seen, opening.right, start), corner(seen, closing.left, end), corner(seen, closing.right, end)}},
            {float4(a, half_width.x, start.along),
                float4(b, half_width.y, end.along),
                1.0F / float2(start.clip.w, end.clip.w),
                opening.owned,
                closing.owned,
                half4(start.values),
                half4(end.values),
                float2(start.values.z, end.values.z),
                singleton ? start.along : run.whole(),
                start.position,
                end.position,
                inked ? sided() : float3(0.0F),
                payload.ribbon,
                layered | (opens ? ribbon_opens : 0U) | (closes ? ribbon_closes : 0U) | (run.path.closed != 0U ? ribbon_ringed : 0U)});
    };
    const auto pointed = [&] {
        const bool first_end = place > payload.pieces;
        const vector_end pointing = first_end ? stroke.start : stroke.end;
        const Ribbon_spot last = run.at(first_end ? 0UL : payload.pieces, payload.pieces);
        const Ribbon_spot before = run.at(first_end ? 1UL : payload.pieces - 1UL, payload.pieces);
        const Ribbon_spot at = beyond(last, before, first_end);
        const Ribbon_spot from = before.ahead(at, view.nearest);
        const float2 tip = at.pixel(extent);
        const float2 along = safe_normalize(tip - from.pixel(extent));
        const bool seen = vector_end_pointed(pointing) && at.clip.w >= view.nearest && metal::any(along != 0.0F)
                          && (first_end ? run.opens() && !run.lifts(ribbon.start.piece) : run.closes() && !run.lifts(ribbon.end.piece));
        const float2 size = float2(pointing.arrow) * widened(at);
        const float2 aside(-along.y, along.x);
        const float2 across = (size.x + 1.0F) * aside;
        const float2 middle = tip - pointing.arrow_lean * size.x * aside;
        const float2 foot = middle - (2.0F * size.y + 1.0F) * along;
        const float2 front = middle + along;
        covered({{corner(seen, foot + across, at), corner(seen, foot - across, at), corner(seen, front + across, at), corner(seen, front - across, at)}},
            {float4(tip, size.x, at.along),
                float4(along, size.y, at.along),
                float2(1.0F / at.clip.w),
                float2(0.0F),
                float2(0.0F),
                half4(at.values),
                half4(at.values),
                float2(at.values.z),
                seen ? run.whole() : 0.0F,
                at.position,
                at.position,
                float3(0.0F),
                payload.ribbon,
                layered | ribbon_tip | (first_end ? ribbon_first : 0U)});
    };
    lane == 0U ? output.set_primitive_count(2U * count) : void();
    lane < count ? (place < payload.pieces ? drawn() : pointed()) : void();
}

[[fragment]] auto vector_ribbon_fragment(const Ribbon_fragment input [[stage_in]],
    const device float* const softness [[buffer(vector_ribbon_slot_softness), function_constant(colored_stated)]],
    const float4 color [[color(0)]],
    const half mark [[color(1), function_constant(gathers_stated)]],
    const uint identity [[color(2), function_constant(identified_stated)]],
    const device vector_ribbon* const ribbons [[buffer(vector_ribbon_slot_ribbons)]],
    const device vector_stroke* const strokes [[buffer(vector_ribbon_slot_strokes)]],
    constant vector_ribbon_view& view [[buffer(vector_ribbon_slot_view)]],
    const device vector_sketch* const sketches [[buffer(vector_ribbon_slot_sketches), function_constant(sketched_stated)]],
    const device float* const dashes [[buffer(vector_ribbon_slot_dashes)]],
    const device vector_station* const stations [[buffer(vector_ribbon_slot_stations)]],
    const device vector_paint* const paints [[buffer(vector_ribbon_slot_paints)]],
    const device vector_medium* const media [[buffer(vector_ribbon_slot_media), function_constant(inked_stated)]],
    constant vector_page& page [[buffer(vector_ribbon_slot_page), function_constant(inked_stated)]],
    const metal::texture2d<float> heights [[texture(0), function_constant(inked_stated)]]) -> Ribbon_ink {
    const bool identified = is_function_constant_defined(identified_stated) && identified_stated;
    const bool inked = is_function_constant_defined(inked_stated) && inked_stated;
    const bool moves = is_function_constant_defined(moves_stated) && moves_stated;
    const Ribbon_piece piece = input.piece;
    const vector_ribbon ribbon = ribbons[piece.ribbon];
    const float2 pixel = input.corner.position.xy;
    const bool halo = (piece.flags & ribbon_beneath) != 0U;
    const uint paint = halo ? ribbon.beneath_paint : ribbon.paint;
    const uint named = identified ? identity : 0U;
    const uint number = halo ? ribbon.beneath : ribbon.stroke;
    const vector_stroke stroke = strokes[number];
    const bool colored = is_function_constant_defined(colored_stated) && colored_stated;
    const auto lined = [&] {
        const Ribbon_hand hand = sketched() ? Ribbon_hand::of(sketches, number, ribbon.path, piece.flags) : Ribbon_hand{};
        const Ribbon_line line = ribbon_line(piece, stroke, stations, hand, view, pixel);
        const float covered = line.covered(Dash_pattern::of(dashes + stroke.first_dash, stroke.dash_count, stroke.dash_phase), view.moving != 0U);
        const auto hidden = [&] {
            const vector_page sheet = page;
            const vector_medium medium = media[number];
            return medium.hidden(medium.laid(sheet, line.pen(sheet, medium.speed, float2(ribbon.lean)), line.flat(sheet, pixel), sketched() ? hand.key : ribbon.path, heights));
        };
        const float fade = colored && softness[number] > 0.0F ? 1.0F - metal::smoothstep(1.0F - softness[number], 1.0F, safe_div(metal::length(line.offset), line.half_width)) : 1.0F;
        const float shown = covered * fade * (sketched() ? hand.shown(metal::mix(piece.depths.x, piece.depths.y, line.share)) : 1.0F);
        return float4(line.way(), line.pressure, inked && !halo && shown > 0.0F ? shown * hidden() : shown);
    };
    const auto laid = [&] {
        return (piece.flags & ribbon_tip) != 0U ? float4(piece.end.xy, 1.0F, tip_share(piece, ((piece.flags & ribbon_first) != 0U ? stroke.start : stroke.end).arrow_lean, pixel)) : lined();
    };
    const auto tint = [&] {
        const float2 segment = piece.end.xy - piece.start.xy;
        const float t = metal::saturate(safe_div(metal::dot(pixel - piece.start.xy, segment), metal::length_squared(segment)));
        const float share = t * piece.nearness.y / metal::mix(piece.nearness.x, piece.nearness.y, t);
        return metal::mix(float4(piece.first_ink), float4(piece.last_ink), share);
    };
    const auto shown = [&](const float share) { return paint != vector_none ? premultiply(float4(paints[paint].tint) * (colored && !halo ? tint() : float4(1.0F)), share) : float4(0.0F); };
    const auto answered = [&](const float share) { return !halo && share >= 0.5F ? ribbon.identity : named; };
    const bool owned = gathers() || (metal::dot(pixel - piece.end.xy, piece.after) <= 0.0F && (metal::all(piece.before == 0.0F) || metal::dot(pixel - piece.start.xy, piece.before) > 0.0F));
    const auto resolved = [&] {
        const float share = float(mark);
        return Ribbon_ink{paint != vector_none ? source_over(color, shown(share)) : color * (1.0F - share), 0.0H, answered(share)};
    };
    const auto gathered = [&] { return Ribbon_ink{color, metal::max(mark, half(laid().w)), named}; };
    const auto direct = [&] {
        const float share = owned ? laid().w : 0.0F;
        return Ribbon_ink{shown(share), 0.0H, answered(share)};
    };
    const auto pushed = [&] {
        const float4 way = owned && !halo ? laid() : float4(0.0F);
        const float sure = way.z * way.w;
        return Ribbon_ink{sure > color.z ? float4(way.xy, sure, 0.0F) : color, 0.0H, answered(way.w)};
    };
    return moves ? pushed() : !gathers() ? direct() : (piece.flags & ribbon_resolves) != 0U ? resolved() : gathered();
}
