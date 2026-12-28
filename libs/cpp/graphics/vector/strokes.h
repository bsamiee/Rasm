#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLACEMENT]

struct Projection {
    metal::float3x3 matrix;

    auto depths() const -> float3 { return float3(matrix[0].z, matrix[1].z, matrix[2].z); }

    auto horizon() const -> float { return 0x1p-12F * metal::length(depths()); }

    auto ahead(const float2 at) const -> bool { return metal::dot(depths(), float3(at, 1.0F)) > horizon(); }

    auto fronted(const float2 at) const -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float3 rise = depths();
        const float short_of = horizon() - metal::fma(rise.x, at.x, metal::fma(rise.y, at.y, rise.z));
        return short_of > 0.0F ? at + rise.xy * safe_div(short_of, metal::length_squared(rise.xy)) : at;
    }

    auto depth(const float2 at) const -> float { return metal::dot(depths(), float3(fronted(at), 1.0F)); }

    auto point(const float2 at) const -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float3 scaled = matrix * float3(fronted(at), 1.0F);
        return scaled.xy / scaled.z;
    }

    auto curve(const Cubic_curve held) const -> Cubic_curve {
        return Cubic_curve{
            point(held.start),
            point(held.start_control),
            point(held.end_control),
            point(held.end),
            held.weights * float4(depth(held.start), depth(held.start_control), depth(held.end_control), depth(held.end))
        }
            .evened();
    }

    auto boundary(const Boundary at) const -> Boundary {
        const float2 rise = depths().xy;
        const float2 heading = ahead(at.point) ? at.heading : at.heading - rise * safe_div(metal::dot(at.heading, rise), metal::length_squared(rise));
        const float2 projected = point(at.point);
        const float3 along = matrix * float3(heading, 0.0F);
        return {projected, safe_normalize((along.xy - projected * along.z) / depth(at.point))};
    }
};

struct Region {
    float2 low;
    float2 high;

    auto meets(const Cubic_curve curve, const float reach, const Projection projection) const -> bool {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float2 least = metal::min(metal::min(curve.start, curve.start_control), metal::min(curve.end_control, curve.end)) - reach;
        const float2 most = metal::max(metal::max(curve.start, curve.start_control), metal::max(curve.end_control, curve.end)) + reach;

        struct Hull {
            float2 low;
            float2 high;
            bool ahead;
        };

        const auto hull = fold(Steps<4U>(), Hull{float2(INFINITY), float2(-INFINITY), true}, [&](const uint corner, const Hull held) {
            const float2 local = metal::select(least, most, bool2(corner & 1U, corner >> 1U));
            const float2 at = projection.point(local);
            return Hull{metal::min(held.low, at), metal::max(held.high, at), held.ahead && projection.ahead(local)};
        });
        return !hull.ahead || (metal::all(hull.high >= low) && metal::all(hull.low <= high));
    }

    auto visible(const Cubic_curve curve, const float reach, const Projection projection) const -> float2 {
        constexpr uint rounds = 3U;
        constexpr uint slices = 16U;
        return fold(
            Steps<rounds>(),
            float2(0.0F, 1.0F),
            [&](const uint, const float2 range) {
                const auto at = [&](const uint slice) { return metal::mix(range.x, range.y, float(slice) / float(slices)); };
                return fold(Steps<slices>(), float2(1.0F, 0.0F), [&](const uint slice, const float2 held) {
                    const float2 part(at(slice), at(slice + 1U));
                    return meets(curve.between(part), reach, projection) ? float2(metal::min(held.x, part.x), metal::max(held.y, part.y)) : held;
                });
            },
            [](const float2 range) { return range.x < range.y; });
    }
};

// --- [STROKES]

struct Band {
    float left;
    float right;
    float left_slope;
    float right_slope;
};

struct Section {
    float2 center;
    Boundary left;
    Boundary right;
};

struct Corner {
    float2 end;
    float2 arriving;
    float2 start;
    float2 leaving;
};

struct Stroke_run {
    float2 range;
    float2 left_trim;
    float2 right_trim;
    vector_cap start_cap;
    vector_cap end_cap;
    float2 start_beyond MEANING("Way the line runs on past the start of its path");
    float2 end_beyond;
    bool start_joined;
    bool end_joined;
};

struct Dyadic_interval {
    uint index;
    uint level;

    auto width() const -> float { return metal::ldexp(1.0F, -int(level)); }

    auto low() const -> float { return float(index) * width(); }

    auto high() const -> float { return float(index + 1U) * width(); }

    auto halved() const -> Dyadic_interval { return {2U * index, level + 1U}; }

    auto next() const -> Dyadic_interval {
        const uint climb = metal::min(metal::ctz(index + 1U), level);
        return {(index + 1U) >> climb, level - climb};
    }

    auto pending() const -> bool { return index >> level == 0U; }

    auto beyond() const -> uint { return level - metal::popcount(index); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cubic_curve(const vector_curve curve) -> Cubic_curve {
    return {float2(curve.start), float2(curve.start_control), float2(curve.end_control), float2(curve.end), float4(1.0F, curve.weight, curve.weight, 1.0F)};
}

static inline auto nib_axes(const vector_nib nib) -> metal::float2x3 {
    constexpr float thinnest = 0x1p-6F;
    const float2 broad = bearing(nib.angle);
    const float narrow = metal::max(1.0F - nib.flattening, thinnest);
    const float3 along(broad.x * broad.x, broad.x * broad.y, broad.y * broad.y);
    const float3 across(along.z, -along.y, along.x);
    return metal::float2x3(along + narrow * across, along + across / narrow);
}

static inline auto end_beyond(const vector_end end, const uint seed) -> float { return end.reach * (1.0F - end.stray * unit_draws(seed).x); }

static inline auto end_pointed(const vector_end end) -> bool { return metal::all(float2(end.arrow) > 0.0F); }

// --- [APPROXIMATION]

static inline auto reversed(const Quadratic_arc arc) -> Quadratic_arc { return {arc.end, arc.control, arc.start}; }

static inline auto arc_gap(const Quadratic_arc arc, const float t, const float2 point) -> float {
    const float2 miss = point - arc.at(t);
    const float2 along = safe_normalize(arc.velocity(t));
    return metal::any(along != 0.0F) ? metal::abs(wedge(along, miss)) : metal::length(miss);
}

template <typename Gap>
static inline auto widest_gap(const Gap gap) -> float {
    return metal::max3(gap(0.25F), gap(0.5F), gap(0.75F));
}

template <typename State, typename Sample, typename Error, typename Step>
[[gnu::always_inline]] static inline auto subdivided(const float2 range, const float tolerance, const State state, const Sample sample, const Error error, const Step step) -> State {
    constexpr uint deepest = 9U;
    constexpr uint nodes = 1U << 8U;

    struct Traversal {
        Dyadic_interval interval;
        decltype(sample(0.0F)) from;
        State state;
    };

    const auto at = [&](const float share) { return share >= 1.0F ? range.y : metal::mix(range.x, range.y, share); };
    return fold(
        Steps<nodes>(),
        Traversal{{0U, 0U}, sample(range.x), state},
        [&](const uint node, const Traversal held) {
            const auto interval = held.interval;
            const float2 part(at(interval.low()), at(interval.high()));
            const decltype(sample(0.0F)) to = sample(part.y);
            const bool spent = nodes - node <= interval.beyond() + 2U;
            const bool accepted = spent || interval.level == deepest || error(part, held.from, to) <= tolerance;
            return accepted ? Traversal{interval.next(), to, step(held.from, to, held.state)} : Traversal{interval.halved(), held.from, held.state};
        },
        [](const Traversal held) { return held.interval.pending(); })
        .state;
}

template <typename Path, typename Emit>
[[gnu::always_inline]] static inline auto smooth_outline(const Path path, const Projection projection, const float tolerance, const Emit emit) -> void {
    const auto sample = [&](const float t) { return projection.boundary(path(t)); };
    const auto error = [&](const float2 part, const Boundary from, const Boundary to) {
        const auto arc = arc_between(from, to);
        return widest_gap([&](const float share) { return arc_gap(arc, share, projection.point(path(metal::mix(part.x, part.y, share)).point)); });
    };
    subdivided(float2(0.0F, 1.0F), tolerance, 0U, sample, error, [&](const Boundary from, const Boundary to, const uint) { return (emit(arc_between(from, to)), 0U); });
}

template <typename Emit>
[[gnu::always_inline]] static inline auto emit_line(const float2 from, const float2 to, const Emit emit) -> void {
    metal::any(from != to) ? emit(Quadratic_arc{from, 0.5F * (from + to), to}) : void();
}

// --- [FILLS]

template <typename Emit>
[[gnu::always_inline]] static inline auto fill_outline(const Cubic_curve curve, const Projection projection, const Region region, const float tolerance, const Emit emit) -> void {
    curve.straight() || !region.meets(curve, 0.0F, projection) ? emit_line(projection.point(curve.start), projection.point(curve.end), emit)
                                                               : smooth_outline([&](const float t) { return Boundary{curve.at(t), curve.direction(t)}; }, projection, tolerance, emit);
}

// --- [CORNERS]

template <typename Emit>
[[gnu::noinline]] static inline auto round_outline(
    const float2 center, const float2 first, const float2 last, const float sweep, const thread Projection& projection, const float tolerance, const thread Emit& emit) -> void {
    const auto rim = [&](const float share) {
        const float2 spoke = rotation(share * sweep) * (first - center);
        return Boundary{share <= 0.0F ? first : share >= 1.0F ? last : center + spoke, metal::copysign(1.0F, sweep) * float2(-spoke.y, spoke.x)};
    };
    smooth_outline(rim, projection, tolerance, emit);
}

template <typename Emit>
[[gnu::noinline]] static inline auto cap_outline(
    const thread vector_stroke& stroke, const vector_cap cap, const float2 from, const float2 to, const uint seed, const thread Projection& projection, const float tolerance, const thread Emit& emit)
    -> void {
    const float2 across = to - from;
    const float2 outward = 0.5F * float2(across.y, -across.x);
    const auto line = [&](const float2 a, const float2 b) { emit_line(projection.point(a), projection.point(b), emit); };
    const auto bristled = [&] {
        constexpr uint most_bristles = 256U;
        const bool brushed = cap == vector_cap_brushed;
        const uint bristles = Steps<most_bristles>(brushed ? metal::max(metal::round(metal::length(across) / stroke.bristle_width), 1.0F) : 1.0F).count;
        const float2 tuft = stroke.bristle_length * safe_normalize(outward);
        const auto edge = [&](const uint index) { return index == bristles ? to : metal::mix(from, to, float(index) / float(bristles)); };
        const auto tip = [&](const uint index) {
            const float draw = unit_draws(seed, index).x;
            return brushed ? draw * draw * tuft : cap == vector_cap_square ? outward : float2(0.0F);
        };
        const float2 reached = fold(Steps<most_bristles>(bristles), from, [&](const uint index, const float2 held) {
            const float2 out = tip(index);
            const float2 next = edge(index + 1U) + out;
            line(held, edge(index) + out);
            line(edge(index) + out, next);
            return next;
        });
        line(reached, to);
    };
    (cap == vector_cap_round && metal::any(across != 0.0F)) ? round_outline(0.5F * (from + to), from, to, M_PI_F, projection, tolerance, emit) : bristled();
}

template <typename Emit>
[[gnu::noinline]] static inline auto join_outline(
    const thread vector_stroke& stroke, const Corner corner, const Band band, const bool continuous, const thread Projection& projection, const float tolerance, const thread Emit& emit) -> void {
    const float cosine = metal::dot(corner.arriving, corner.leaving);
    const float turn = metal::precise::atan2(wedge(corner.arriving, corner.leaving), cosine);
    const bool to_left = turn >= 0.0F;
    const float side = to_left ? -1.0F : 1.0F;
    const float outer = to_left ? -band.right : band.left;
    const float inner = metal::max(to_left ? -band.left : band.right, 0.0F);
    const bool mitered = stroke.join == vector_join_miter && stroke.miter_limit * stroke.miter_limit * (1.0F + cosine) >= 2.0F;
    const auto before = [&](const float radius) { return Boundary::beside(corner.end, corner.arriving, side * radius); };
    const auto after = [&](const float radius) { return Boundary::beside(corner.start, corner.leaving, side * radius); };
    const auto directed = [&](const Quadratic_arc arc) { emit(to_left ? arc : reversed(arc)); };
    const auto line = [&](const float2 from, const float2 to) { emit_line(projection.point(from), projection.point(to), directed); };
    const auto edge = [&](const float radius, const bool forward) {
        const auto along = [&](const Quadratic_arc arc) { directed(forward ? arc : reversed(arc)); };
        const float2 first = before(radius);
        const float2 last = after(radius);
        const auto pointed = [&] {
            const float2 tip = projection.point(0.5F * (corner.end + corner.start) + ((first - corner.end) + (last - corner.start)) / (1.0F + cosine));
            emit_line(projection.point(first), tip, along);
            emit_line(tip, projection.point(last), along);
        };
        radius > 0.0F && stroke.join == vector_join_round ? round_outline(corner.end, first, last, turn, projection, tolerance, along)
        : radius > 0.0F && mitered                        ? pointed()
                                                          : emit_line(projection.point(first), projection.point(last), along);
    };
    const auto separate = [&] {
        line(before(inner), before(outer));
        edge(outer, true);
        line(after(outer), after(inner));
        edge(inner, false);
    };
    const auto continued = [&] {
        const auto inside = [&] {
            line(after(-outer), corner.end);
            line(corner.end, before(-outer));
        };
        edge(outer, true);
        metal::any(before(-outer) != after(-outer)) ? inside() : void();
    };
    continuous ? continued() : metal::abs(turn) > FLT_EPSILON && outer > inner ? separate() : void();
}

[[gnu::noinline]] static inline auto parallels_met(const Cubic_curve arriving, const Cubic_curve leaving, const float reach) -> float2 {
    constexpr float2 untrimmed(1.0F, 0.0F);
    constexpr float2 inset(-0x1p-4F, 0x1p-4F);
    constexpr float smooth = 0x1p-6F;
    const auto solved = [&] {
        const float2 at = fold(Steps<8U>(), untrimmed + inset, [&](const uint, const float2 held) {
            const Boundary from = arriving.parallel(held.x, reach);
            const Boundary to = leaving.parallel(held.y, reach);
            const float2 gap = to.point - from.point;
            const float2 travel = safe_div(float2(wedge(gap, to.heading), wedge(gap, from.heading)), float2(wedge(from.heading, to.heading)));
            return metal::saturate(held + safe_div(travel, float2(metal::length(arriving.velocity(held.x)), metal::length(leaving.velocity(held.y)))));
        });
        const float rounding = metal::max(0x1p-14F * metal::abs(reach), 8.0F * FLT_EPSILON * metal::length(arriving.end));
        return metal::distance(arriving.parallel(at.x, reach).point, leaving.parallel(at.y, reach).point) <= rounding ? at : untrimmed;
    };
    return metal::sign(reach) * wedge(arriving.direction(1.0F), leaving.direction(0.0F)) > smooth ? solved() : untrimmed;
}

// --- [BODIES]

template <typename Banding, typename Emit>
[[gnu::noinline]] static inline auto run_outline(const thread vector_stroke& stroke,
    const thread Cubic_curve& curve,
    const Stroke_run run,
    const thread Banding& banding,
    const uint seed,
    const thread Projection& projection,
    const float tolerance,
    const thread Emit& emit) -> void {
    const auto cut = [&](const float t) {
        const Band band = banding(t);
        return Section{
            curve.at(t),
            curve.parallel(metal::clamp(t, run.left_trim.x, run.left_trim.y), band.left, band.left_slope),
            curve.parallel(metal::clamp(t, run.right_trim.x, run.right_trim.y), band.right, band.right_slope)
        };
    };
    const Section opening = cut(run.range.x);
    const Section closing = cut(run.range.y);
    const auto sides = [&](const float t) { return t <= run.range.x ? opening : t >= run.range.y ? closing : cut(t); };
    const auto sample = [&](const float t) {
        const Section section = sides(t);
        return Section{projection.point(section.center), projection.boundary(section.left), projection.boundary(section.right)};
    };
    const auto error = [&](const float2 part, const Section from, const Section to) {
        const auto left = arc_between(from.left, to.left);
        const auto right = arc_between(from.right, to.right);
        return widest_gap([&](const float share) {
            const Section exact = sides(metal::mix(part.x, part.y, share));
            return metal::max(arc_gap(left, share, projection.point(exact.left.point)), arc_gap(right, share, projection.point(exact.right.point)));
        });
    };
    const auto step = [&](const Section from, const Section to, const bool regular) {
        const float2 chord = to.center - from.center;
        const bool left_ahead = metal::dot(to.left.point - from.left.point, chord) >= 0.0F;
        const bool right_ahead = metal::dot(to.right.point - from.right.point, chord) >= 0.0F;
        const auto left = reversed(arc_between(from.left, to.left));
        const auto right = arc_between(from.right, to.right);
        const auto banded = [&] {
            regular ? void() : emit_line(from.left.point, from.right.point, emit);
            emit(right);
            emit(left);
            return true;
        };
        const auto folded = [&] {
            const float2 first = from.left.point - from.right.point;
            const float2 last = to.left.point - to.right.point;
            const float2 pivot = from.right.point + metal::saturate(safe_div(wedge(to.right.point - from.right.point, last), wedge(first, last), 0.5F)) * first;
            const auto closed = [&](const Quadratic_arc arc) {
                emit(arc);
                emit_line(arc.end, pivot, emit);
                emit_line(pivot, arc.start, emit);
            };
            closed(left_ahead ? left : reversed(left));
            closed(right_ahead ? right : reversed(right));
        };
        const auto interrupted = [&] {
            regular ? emit_line(from.right.point, from.left.point, emit) : void();
            left_ahead || right_ahead ? folded() : void();
            return false;
        };
        return left_ahead && right_ahead ? banded() : interrupted();
    };
    const auto ended = [&](const vector_cap cap, const float2 from, const float2 to, const float2 center, const float2 beyond, const bool pivoted, const uint end) {
        const auto side = [&](const float2 near, const float2 far) { emit_line(projection.point(near), projection.point(far), emit); };
        const auto about_center = [&] {
            side(from, center);
            side(center, to);
        };
        const auto run_on = [&] {
            side(from, from + beyond);
            cap_outline(stroke, cap, from + beyond, to + beyond, branch(seed, end), projection, tolerance, emit);
            side(to + beyond, to);
        };
        pivoted ? about_center() : run_on();
    };
    const bool start_pivoted = run.range.x <= 0.0F && (run.left_trim.x > 0.0F) != (run.right_trim.x > 0.0F);
    const bool end_pivoted = run.range.y >= 1.0F && (run.left_trim.y < 1.0F) != (run.right_trim.y < 1.0F);
    run.start_joined ? void() : ended(run.start_cap, opening.left.point, opening.right.point, opening.center, run.start_beyond, start_pivoted, 0U);
    const bool last_regular = run.range.x < run.range.y ? subdivided(run.range, tolerance, true, sample, error, step) : true;
    run.end_joined ? void() : ended(run.end_cap, closing.right.point, closing.left.point, closing.center, run.end_beyond, end_pivoted, 1U);
    last_regular ? void() : emit_line(projection.point(closing.left.point), projection.point(closing.right.point), emit);
}

// --- [PATHS]

struct Pen_frame {
    Projection paced MEANING("Path to the space its lengths are measured in");
    Projection plain MEANING("That space to pixels");
    metal::float2x2 nib MEANING("Round pen to the one that draws");
    metal::float2x2 inverse;
    bool flat;

    static auto of(const vector_stroke stroke, const Projection projection) -> Pen_frame {
        const Projection unchanged{metal::float3x3(1.0F)};
        const metal::float2x3 nib = nib_axes(stroke.nib);
        const bool along_path = stroke.space == vector_width_space_path;
        return {along_path ? unchanged : projection, along_path ? projection : unchanged, symmetric(nib[0]), symmetric(nib[1]), stroke.nib.flattening > 0.0F};
    }

    static auto symmetric(const float3 held) -> metal::float2x2 { return metal::float2x2(held.xy, held.yz); }

    auto pressed(const Cubic_curve curve) const -> Cubic_curve {
        return flat ? Cubic_curve{inverse * curve.start, inverse * curve.start_control, inverse * curve.end_control, inverse * curve.end, curve.weights} : curve;
    }

    auto shown() const -> Projection { return flat ? Projection{plain.matrix * metal::float3x3(float3(nib[0], 0.0F), float3(nib[1], 0.0F), float3(0.0F, 0.0F, 1.0F))} : plain; }
};

struct Curve_place {
    float before;
    float after;
    float whole;
    uint contour;
    uint previous;
    uint next;

    auto opens() const -> bool { return previous == vector_none; }

    auto closes() const -> bool { return next == vector_none; }
};

struct Outline_source {
    const device vector_curve* curves;
    const device vector_span* spans;
    uint first;
    float unit;

    auto place(const uint index) const -> Curve_place {
        const vector_span span = spans[index - first];
        const bool last = span.next == vector_none || span.next <= index;
        return {unit * span.distance, unit * (last ? span.whole : spans[span.next - first].distance), unit * span.whole, span.contour, span.previous, span.next};
    }
};

struct Dash_run {
    float2 own;
    bool covering;
    bool starts;
    bool ends;
    bool through;

    static auto of(const float2 span, const Curve_place place) -> Dash_run {
        const bool last = place.after >= place.whole;
        const bool starts = span.x >= place.before && (span.x < place.after || last);
        return {
            float2(metal::max(span.x, place.before), metal::min(span.y, place.after)),
            span.x <= place.before && span.y >= place.after,
            starts,
            span.x == span.y ? starts : span.y > place.before && span.y <= place.after,
            span.x < place.after && span.y > place.after
        };
    }

    auto drawn() const -> bool { return covering || own.x < own.y || (own.x == own.y && starts && ends); }
};

struct Dash_pattern {
    struct Walk {
        float cycle;
        uint pair;
        float start;
    };

    const device float* lengths;
    uint entries;
    uint pairs;
    float period;
    float phase;
    float stretch = 1.0F;
    float landing MEANING("Length its last dash ends at, 0 for none") = 0.0F;

    static auto length(const device float* const lengths, const uint entries, const uint at) -> float { return metal::max(lengths[at % entries], 0.0F); }

    static auto of(const device float* const lengths, const uint count, const float phase) -> Dash_pattern {
        const uint entries = Steps<vector_dash_limit>(count).count;
        const uint pairs = (entries & 1U) != 0U ? entries : entries / 2U;
        const float period = fold(Steps<2U * vector_dash_limit>(2U * pairs), 0.0F, [&](const uint at, const float sum) { return sum + length(lengths, entries, at); });
        return {lengths, entries, pairs, period, phase - period * metal::floor(safe_div(phase, period))};
    }

    auto fitted(const float path, const bool closed) const -> Dash_pattern {
        const float first = closed ? 0.0F : length(lengths, entries, 0U);
        const float rounds = metal::max(metal::round((path - first) / period), first > 0.0F ? 0.0F : 1.0F);
        const float share = path / metal::fma(rounds, period, first);
        return period > 0.0F && path > 0.0F ? Dash_pattern{lengths, entries, pairs, period * share, closed ? phase * share : 0.0F, share, path} : *this;
    }

    auto length(const uint at) const -> float { return stretch * length(lengths, entries, at); }

    auto cycle(const float distance) const -> float { return metal::floor(safe_div(distance + phase, period)); }

    auto span(const Walk at) const -> float2 {
        constexpr float settled = 0x1p-18F;
        const float2 held = metal::fma(float2(at.cycle), float2(period), float2(at.start, at.start + length(2U * at.pair)) - phase);
        return metal::select(held, float2(landing), metal::abs(held - landing) <= settled * landing);
    }

    auto next(const Walk at) const -> Walk {
        const float following = at.start + length(2U * at.pair) + length(2U * at.pair + 1U);
        return at.pair + 1U < pairs ? Walk{at.cycle, at.pair + 1U, following} : Walk{at.cycle + 1.0F, 0U, 0.0F};
    }

    template <typename Within>
    auto covered(const float distance, const Within within) const -> bool {
        struct Search {
            Walk at;
            bool found;
        };

        return fold(
            Steps<4U * vector_dash_limit>(2U * pairs),
            Search{{cycle(distance) - 1.0F, 0U, 0.0F}, false},
            [&](const uint, const Search held) { return Search{next(held.at), within(span(held.at))}; },
            [](const Search held) { return !held.found; })
            .found;
    }

    template <typename Emit>
    auto dashes(const float2 range, const float whole, const bool closed, const Emit emit) const -> bool {
        const bool wraps =
            closed && covered(0.0F, [](const float2 held) { return held.x <= 0.0F && held.y > 0.0F; }) && covered(whole, [&](const float2 held) { return held.x < whole && held.y >= whole; });
        const float first = cycle(range.x) - 1.0F;
        const float count = float(pairs) * metal::max(cycle(range.y) - first + 1.0F, 0.0F);
        const bool held_whole = count <= float(vector_curve_pieces);
        fold(Steps<vector_curve_pieces>(held_whole ? count : 0.0F), Walk{first, 0U, 0.0F}, [&](const uint, const Walk at) {
            const float2 held = span(at);
            const float2 kept(wraps && held.x <= 0.0F ? -INFINITY : metal::max(held.x, 0.0F), wraps && held.y >= whole ? INFINITY : metal::min(held.y, whole));
            const uint number = (as_type<uint>(int(at.cycle)) * pairs + at.pair) & (vector_none >> 1U);
            const bool lasting = held.x < held.y && whole > 0.0F;
            kept.x < kept.y || (kept.x == kept.y && !lasting) ? emit(kept, number) : void();
            return next(at);
        });
        return held_whole;
    }
};

struct Curve_lengths {
    Curve_place place;
    Cubic_lengths inside;

    auto traveled(const float t) const -> float { return t <= 0.0F ? place.before : t >= 1.0F ? place.after : metal::mix(place.before, place.after, safe_div(inside.until(t), inside.whole())); }

    auto parameter(const float distance) const -> float {
        return distance <= place.before ? 0.0F : distance >= place.after ? 1.0F : inside.parameter((distance - place.before) / (place.after - place.before));
    }
};

struct Pen_widths {
    const device vector_width* entries;
    vector_stroke stroke;
    float whole;

    auto varying() const -> bool { return stroke.width_count != 0U || stroke.start.taper > 0.0F || stroke.end.taper > 0.0F; }

    auto profile(const float share) const -> float4 {
        const auto entry = [&](const uint index) { return entries[stroke.first_width + index]; };
        const uint beyond = partition_point(0U, stroke.width_count, [&](const uint index) { return entry(index).position <= share; });
        const uint first = metal::min(metal::subsat(beyond, 1U), metal::subsat(stroke.width_count, 2U));
        const vector_width from = entry(first);
        const vector_width to = entry(metal::min(first + 1U, stroke.width_count - 1U));
        const float span = to.position - from.position;
        const float amount = safe_div(share - from.position, span);
        const float2 start(from.left, from.right);
        const float2 end(to.left, to.right);
        return float4(metal::mix(start, end, metal::saturate(amount)), amount >= 0.0F && amount <= 1.0F ? safe_div(end - start, float2(span)) : float2(0.0F));
    }

    auto at(const float distance) const -> Band {
        const float4 shape = stroke.width_count != 0U ? profile(safe_div(distance, whole)) : float4(1.0F, 1.0F, 0.0F, 0.0F);
        const float2 tapers = metal::max(float2(stroke.start.taper, stroke.end.taper), 0.0F);
        const float2 rise = safe_div(float2(distance, whole - distance), tapers, float2(1.0F));
        const float2 rate = metal::select(float2(0.0F), safe_div(float2(1.0F, -1.0F), tapers), rise < 1.0F);
        const float2 share = metal::saturate(rise);
        const float2 half_width = 0.5F * stroke.width * shape.xy;
        const float2 half_slope = 0.5F * stroke.width * safe_div(shape.zw, float2(whole));
        const float2 spread = half_width * (share.x * share.y);
        const float2 slope = half_slope * (share.x * share.y) + half_width * (rate.x * share.y + share.x * rate.y);
        return {stroke.offset + spread.x, stroke.offset - spread.y, slope.x, -slope.y};
    }
};

template <typename Emit>
[[gnu::always_inline]] static inline auto stroke_pieces(const Outline_source source,
    const vector_stroke stroke,
    const device float* const dashes,
    const vector_contour contour,
    const uint index,
    const Projection projection,
    const Region region,
    const Emit emit) -> bool {
    const Curve_place place = source.place(index);
    const Pen_frame frame = Pen_frame::of(stroke, projection);
    const Cubic_curve path = cubic_curve(source.curves[index]);
    const Cubic_curve curve = frame.paced.curve(path);
    const float reach = vector_stroke_reach(stroke);
    const bool extended = path.extended();
    const bool dot = !extended && place.whole == 0.0F && index == contour.first_curve;
    const bool closed = contour.closed != 0U && !dot;
    const auto kept = [&](const float2 span, const uint number) { Dash_run::of(span, place).drawn() ? emit(span, number) : void(); };
    const auto drawn = [&] {
        const Dash_pattern stated = Dash_pattern::of(dashes + stroke.first_dash, stroke.dash_count, stroke.dash_phase);
        const Dash_pattern pattern = stroke.dash_fit != 0U ? stated.fitted(place.whole, closed) : stated;
        const auto dashed = [&] {
            const Curve_lengths lengths{place, Cubic_lengths::of(curve)};
            const float2 range = region.visible(curve, reach, frame.plain);
            return pattern.dashes(float2(lengths.traveled(range.x), lengths.traveled(range.y)) + reach * float2(-1.0F, 1.0F), place.whole, closed, kept);
        };
        const auto solid = [&] {
            emit(closed ? float2(-INFINITY, INFINITY) : float2(0.0F, place.whole), 0U);
            return true;
        };
        const auto pointed = [&](const vector_end end, const bool here, const float at) { (here && !closed && place.whole > 0.0F && end_pointed(end)) ? emit(float2(at), uint(vector_none)) : void(); };
        pointed(stroke.start, place.opens(), 0.0F);
        pointed(stroke.end, place.closes(), place.whole);
        return pattern.period > 0.0F ? dashed() : solid();
    };
    return (extended || dot) && region.meets(curve, reach, frame.plain) ? drawn() : true;
}

template <typename Emit>
[[gnu::noinline]] static inline auto arrow_outline(const thread vector_end& end, const float2 tip, const float2 along, const thread Projection& projection, const thread Emit& emit) -> void {
    const float2 size(end.arrow);
    const float2 across = size.x * float2(-along.y, along.x);
    const float2 base = tip - 2.0F * size.y * along - end.arrow_lean * across;
    const auto side = [&](const float2 from, const float2 to) { emit_line(projection.point(from), projection.point(to), emit); };
    side(base - across, tip);
    side(tip, base + across);
    side(base + across, base - across);
}

template <typename Emit>
[[gnu::always_inline]] static inline auto stroke_outline(const Outline_source source,
    const vector_stroke stroke,
    const device vector_width* const widths,
    const vector_piece piece,
    const uint seed,
    const Projection projection,
    const Region region,
    const float tolerance,
    const Emit emit) -> void {
    const uint index = piece.curve;
    const Curve_place place = source.place(index);
    const Pen_frame frame = Pen_frame::of(stroke, projection);
    const Projection shown = frame.shown();
    const auto paced = [&](const uint at) { return frame.paced.curve(cubic_curve(source.curves[at])); };
    const auto moved = [&](const uint at) { return frame.pressed(paced(at)); };
    const Cubic_curve path = paced(index);
    const Cubic_curve curve = frame.pressed(path);
    const Dash_run run = Dash_run::of(float2(piece.start, piece.end), place);
    const Pen_widths pen{widths, stroke, place.whole};
    const bool varying = pen.varying();
    const Curve_lengths lengths{place, varying || !run.covering ? Cubic_lengths::of(path) : Cubic_lengths{path, {}}};
    const auto banding = [&](const float t) { return varying ? pen.at(lengths.traveled(t)) : Band{stroke.offset + 0.5F * stroke.width, stroke.offset - 0.5F * stroke.width, 0.0F, 0.0F}; };
    const auto trims = [&](const uint beside, const bool ahead) {
        const Band band = banding(ahead ? 1.0F : 0.0F);
        const Cubic_curve other = moved(beside);
        const auto met = [&](const float offset) { return ahead ? parallels_met(curve, other, offset).x : parallels_met(other, curve, offset).y; };
        return float2(met(band.left), met(band.right));
    };
    const auto ordered = [](const float start, const float end) { return start <= end ? float2(start, end) : float2(0.5F * (start + end)); };
    const bool lopsided = stroke.offset != 0.0F || stroke.width_count != 0U;
    const float2 start_trims = lopsided && !place.opens() ? trims(place.previous, false) : float2(0.0F);
    const float2 end_trims = lopsided && !place.closes() ? trims(place.next, true) : float2(1.0F);
    const auto seen = [&](const uint at) { return at != vector_none && region.meets(paced(at), vector_stroke_reach(stroke), frame.plain); };
    const bool continuous = stroke.dash_count == 0U && !varying && stroke.offset == 0.0F;
    const bool2 joined = continuous ? bool2(seen(place.previous), seen(place.next)) : bool2(false);
    const uint own = branch(seed, place.contour);
    const float2 back = place.opens() ? -end_beyond(stroke.start, branch(own, 0U)) * path.direction(0.0F) : float2(0.0F);
    const float2 ahead = place.closes() ? end_beyond(stroke.end, branch(own, 1U)) * path.direction(1.0F) : float2(0.0F);
    const auto drawn = [&] {
        const Stroke_run body{
            run.covering ? float2(0.0F, float(curve.extended())) : float2(lengths.parameter(run.own.x), lengths.parameter(run.own.y)),
            ordered(start_trims.x, end_trims.x),
            ordered(start_trims.y, end_trims.y),
            run.starts ? stroke.start.cap : vector_cap_butt,
            run.ends ? stroke.end.cap : vector_cap_butt,
            run.starts && piece.start <= 0.0F ? frame.inverse * back : float2(0.0F),
            run.ends && piece.end >= place.whole ? frame.inverse * ahead : float2(0.0F),
            joined.x,
            joined.y
        };
        run_outline(stroke, curve, body, banding, branch(branch(seed, index), piece.dash), shown, tolerance, emit);
    };
    const auto pointed = [&] {
        const bool first = piece.start <= 0.0F;
        const vector_end end = first ? stroke.start : stroke.end;
        arrow_outline(end, first ? path.start + back : path.end + ahead, first ? -path.direction(0.0F) : path.direction(1.0F), frame.plain, emit);
    };
    piece.dash == vector_none ? pointed() : drawn();
    const auto join = [&] {
        const Cubic_curve following = moved(place.next);
        join_outline(stroke, Corner{curve.end, curve.direction(1.0F), following.start, following.direction(0.0F)}, banding(1.0F), continuous, shown, tolerance, emit);
    };
    (!place.closes() && piece.dash != vector_none && run.through && (!continuous || joined.y)) ? join() : void();
}

// --- [MIDDLES]

template <typename Emit>
[[gnu::always_inline]] static inline auto stroke_middle(
    const Outline_source source, const vector_stroke stroke, const device vector_width* const widths, const vector_piece piece, const Projection projection, const float tolerance, const Emit emit)
    -> void {
    struct Station {
        Boundary middle;
        float along;
        float half_width;
        float pressure;
    };

    const Curve_place place = source.place(piece.curve);
    const Pen_frame frame = Pen_frame::of(stroke, projection);
    const Projection shown = frame.shown();
    const Cubic_curve path = frame.paced.curve(cubic_curve(source.curves[piece.curve]));
    const Cubic_curve curve = frame.pressed(path);
    const Curve_lengths lengths{place, Cubic_lengths::of(path)};
    const Pen_widths pen{widths, stroke, place.whole};
    const Dash_run run = Dash_run::of(float2(piece.start, piece.end), place);
    const float2 range = run.covering ? float2(0.0F, float(curve.extended())) : float2(lengths.parameter(run.own.x), lengths.parameter(run.own.y));
    const auto station = [&](const float t) {
        const float along = lengths.traveled(t);
        const Band band = pen.at(along);
        const auto edge = [&](const float reach, const float slope) { return shown.point(curve.parallel(t, reach, slope).point); };
        const Boundary middle = shown.boundary(curve.parallel(t, 0.5F * (band.left + band.right), 0.5F * (band.left_slope + band.right_slope)));
        const float girth = wedge(middle.heading, edge(band.left, band.left_slope) - edge(band.right, band.right_slope));
        return Station{middle, along, 0.5F * girth, safe_div(band.left - band.right, stroke.width)};
    };
    const auto error = [&](const float2 part, const Station from, const Station to) {
        const auto arc = arc_between(from.middle, to.middle);
        return widest_gap([&](const float share) {
            const Station exact = station(metal::mix(part.x, part.y, share));
            return metal::max(arc_gap(arc, share, exact.middle.point), metal::abs(exact.half_width - metal::mix(from.half_width, to.half_width, share)));
        });
    };
    const auto traced = [&] {
        subdivided(range, tolerance, 0U, station, error, [&](const Station from, const Station to, const uint) {
            const vector_run held{place.contour, packed_float2(from.along, to.along), packed_float2(from.half_width, to.half_width), packed_float2(from.pressure, to.pressure)};
            return (emit(arc_between(from.middle, to.middle), held), 0U);
        });
    };
    piece.dash != vector_none ? traced() : void();
}

struct Stroke_place {
    float away MEANING("Pixels to the nearest place of the middle");
    float along MEANING("Distance along the contour there");
    float aside MEANING("Pixels from the middle, positive on the left of the way it was drawn");
    float half_width;
    float pressure;
    float2 heading;

    static auto of(const vector_arc held, const vector_run run, const float2 pixel) -> Stroke_place {
        const Quadratic_arc arc{float2(held.start), float2(held.control), float2(held.end)};
        const Quadratic_nearest nearest = arc.closest(pixel);
        const float share = safe_div(arc.length(float2(0.0F, nearest.parameter)), arc.length(float2(0.0F, 1.0F)));
        const auto between = [&](const float2 ends) { return metal::mix(ends.x, ends.y, share); };
        const float2 heading = safe_normalize(arc.velocity(nearest.parameter));
        const float away = metal::length(nearest.offset);
        const float half_width = between(float2(run.half_width));
        return {
            away,
            between(float2(run.along)),
            wedge(heading, nearest.offset) * half_width > 0.0F ? -away : away,
            metal::abs(half_width),
            between(float2(run.pressure)),
            metal::any(heading != 0.0F) ? heading : float2(1.0F, 0.0F)
        };
    }
};

#endif
