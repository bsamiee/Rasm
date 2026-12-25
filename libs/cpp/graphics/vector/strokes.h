#pragma once

#ifdef __METAL_VERSION__

#include "../shading/fields.h"
#include "../shading/hash.h"
#include "bezier.h"
#include "paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [CURVES]

struct Boundary {
    float2 point;
    float2 heading;

    static auto beside(const float2 center, const float2 along, const float reach) -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        return center + reach * float2(-along.y, along.x);
    }
};

struct Cubic_curve {
    float2 start;
    float2 start_control;
    float2 end_control;
    float2 end;

    auto extended() const -> bool { return metal::any(start != end) || metal::any(start != start_control) || metal::any(end != end_control); }

    auto straight() const -> bool {
        const float2 chord = end - start;
        const float limit = metal::length_squared(chord) * 0x1p-20F;
        return metal::abs(wedge(chord, start_control - start)) <= limit && metal::abs(wedge(chord, end_control - start)) <= limit && metal::dot(start_control - start, chord) >= 0.0F
               && metal::dot(end - end_control, chord) >= 0.0F && metal::dot(end_control - start_control, chord) >= 0.0F;
    }

    auto at(const float t) const -> float2 {
        const float2 a = metal::mix(start, start_control, t);
        const float2 b = metal::mix(start_control, end_control, t);
        const float2 c = metal::mix(end_control, end, t);
        return t <= 0.0F ? start : t >= 1.0F ? end : metal::mix(metal::mix(a, b, t), metal::mix(b, c, t), t);
    }

    auto velocity(const float t) const -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float2 a = start_control - start;
        const float2 b = end_control - start_control;
        const float2 c = end - end_control;
        return 3.0F * metal::mix(metal::mix(a, b, t), metal::mix(b, c, t), t);
    }

    auto acceleration(const float t) const -> float2 { return 6.0F * metal::mix((end_control - start_control) - (start_control - start), (end - end_control) - (end_control - start_control), t); }

    auto direction(const float t) const -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float2 along = velocity(t);
        const float2 chord = end - start;
        const float least = FLT_EPSILON * metal::max3(metal::length_squared(chord), metal::length_squared(start_control - start), metal::length_squared(end_control - end));
        const auto limiting = [&] {
            const float2 near = t < 0.5F ? end_control - start : end - start_control;
            return safe_normalize(metal::length_squared(near) > least ? near : chord);
        };
        const float2 unit = metal::length_squared(along) > least ? metal::normalize(along) : limiting();
        return metal::any(unit != 0.0F) ? unit : float2(1.0F, 0.0F);
    }

    auto parallel(const float t, const float reach, const float slope = 0.0F) const -> Boundary {
#pragma METAL fp math_mode(safe)
        const float2 along = direction(t);
        const float2 moving = velocity(t);
        const float speed = metal::length(moving);
        const float bend = straight() || speed == 0.0F ? 0.0F : wedge(moving, acceleration(t)) / (speed * speed * speed);
        const float progress = 1.0F - bend * reach;
        const float2 moved = present(progress) ? progress * along + slope * float2(-along.y, along.x) : along;
        return {Boundary::beside(at(t), along, reach), metal::any(moved != 0.0F) ? moved : along};
    }

    auto between(const float2 range) const -> Cubic_curve {
        const float third = (range.y - range.x) / 3.0F;
        const float2 from = at(range.x);
        const float2 to = at(range.y);
        return {from, from + third * velocity(range.x), to - third * velocity(range.y), to};
    }

    auto length(const float t) const -> float {
        constexpr metal::array<float2, 4> gauss{
            {float2(0.1834346425F, 0.3626837834F), float2(0.5255324099F, 0.3137066459F), float2(0.7966664774F, 0.2223810345F), float2(0.9602898565F, 0.1012285363F)}
        };
        const auto part = [&](const float from, const float to) {
            const float half_width = 0.5F * (to - from);
            const float middle = 0.5F * (from + to);
            return fold(Steps<4U>(), 0.0F, [&](const uint index, const float sum) {
                const float reach = half_width * gauss[index].x;
                return sum + half_width * gauss[index].y * (metal::length(velocity(middle - reach)) + metal::length(velocity(middle + reach)));
            });
        };
        return straight() ? metal::length(at(t) - start) : part(0.0F, 0.5F * t) + part(0.5F * t, t);
    }

    auto lengths(const float whole) const -> metal::array<float, 9> {
        const auto until = [&](const uint eighth) { return length(float(eighth) / 8.0F); };
        return {{0.0F, until(1U), until(2U), until(3U), until(4U), until(5U), until(6U), until(7U), whole}};
    }

    auto parameter(const float share, const metal::array<float, 9> traveled) const -> float {
        constexpr float settled = 0x1p-18F;
        constexpr uint pieces = 8U;
        const float wanted = share * traveled[pieces];
        const auto solved = [&] {
            const uint piece = partition_point(0U, pieces - 1U, [&](const uint index) { return traveled[index + 1U] <= wanted; });
            const float inside = safe_div(wanted - traveled[piece], traveled[piece + 1U] - traveled[piece]);
            return fold(
                Steps<6U>(),
                float2((float(piece) + inside) / float(pieces), 1.0F),
                [&](const uint, const float2 held) {
                    const float next = metal::saturate(held.x - safe_div(length(held.x) - wanted, metal::length(velocity(held.x))));
                    return float2(next, metal::abs(next - held.x));
                },
                [](const float2 held) { return held.y > settled; })
                .x;
        };
        return share <= 0.0F ? 0.0F : share >= 1.0F ? 1.0F : straight() ? share : solved();
    }
};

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

    auto point(const float2 at) const -> float2 {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const float3 scaled = matrix * float3(fronted(at), 1.0F);
        return scaled.xy / scaled.z;
    }

    auto boundary(const Boundary at) const -> Boundary {
        const float2 rise = depths().xy;
        const float2 heading = ahead(at.point) ? at.heading : at.heading - rise * safe_div(metal::dot(at.heading, rise), metal::length_squared(rise));
        const float2 projected = point(at.point);
        const float3 along = matrix * float3(heading, 0.0F);
        return {projected, safe_normalize((along.xy - projected * along.z) / metal::dot(depths(), float3(fronted(at.point), 1.0F)))};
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
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto cubic_curve(const vector_curve curve) -> Cubic_curve { return {float2(curve.start), float2(curve.start_control), float2(curve.end_control), float2(curve.end)}; }

// --- [APPROXIMATION]

static inline auto reversed(const Quadratic_arc arc) -> Quadratic_arc { return {arc.end, arc.control, arc.start}; }

static inline auto arc_between(const Boundary from, const Boundary to) -> Quadratic_arc {
#pragma METAL fp math_mode(safe)
    constexpr float longest = 4.0F;
    const float2 chord = to.point - from.point;
    const float turn = wedge(from.heading, to.heading);
    const float leaving = wedge(chord, to.heading) / turn;
    const float arriving = wedge(from.heading, chord) / turn;
    const bool meets = leaving > 0.0F && arriving > 0.0F && leaving + arriving < longest * metal::length(chord);
    return {from.point, meets ? from.point + leaving * from.heading : 0.5F * (from.point + to.point), to.point};
}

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
    using Value = decltype(sample(0.0F));

    struct Traversal {
        Dyadic_interval interval;
        Value from;
        State state;
    };

    const auto at = [&](const float share) { return share >= 1.0F ? range.y : metal::mix(range.x, range.y, share); };
    return fold(
        Steps<(2U << deepest)>(),
        Traversal{{0U, 0U}, sample(range.x), state},
        [&](const uint, const Traversal held) {
            const auto interval = held.interval;
            const float2 part(at(interval.low()), at(interval.high()));
            const Value to = sample(part.y);
            const bool accepted = interval.level == deepest || error(part, held.from, to) <= tolerance;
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
[[gnu::always_inline]] static inline auto round_outline(
    const float2 center, const float2 first, const float2 last, const float sweep, const Projection projection, const float tolerance, const Emit emit) -> void {
    const auto rim = [&](const float share) {
        const float2 spoke = rotation(share * sweep) * (first - center);
        return Boundary{share <= 0.0F ? first : share >= 1.0F ? last : center + spoke, metal::copysign(1.0F, sweep) * float2(-spoke.y, spoke.x)};
    };
    smooth_outline(rim, projection, tolerance, emit);
}

template <typename Emit>
[[gnu::always_inline]] static inline auto cap_outline(
    const vector_stroke stroke, const vector_cap cap, const float2 from, const float2 to, const uint seed, const Projection projection, const float tolerance, const Emit emit) -> void {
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
            const float draw = unit_draws(pcg(uint3(seed, index, 0U))).x;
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
    cap == vector_cap_round&& metal::any(across != 0.0F) ? round_outline(0.5F * (from + to), from, to, M_PI_F, projection, tolerance, emit) : bristled();
}

template <typename Emit>
[[gnu::always_inline]] static inline auto join_outline(
    const vector_stroke stroke, const Corner corner, const Band band, const bool continuous, const Projection projection, const float tolerance, const Emit emit) -> void {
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
[[gnu::always_inline]] static inline auto run_outline(
    const vector_stroke stroke, const Cubic_curve curve, const Stroke_run run, const Banding banding, const uint seed, const Projection projection, const float tolerance, const Emit emit) -> void {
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
    const auto ended = [&](const vector_cap cap, const float2 from, const float2 to, const float2 center, const bool pivoted, const uint end) {
        const auto about_center = [&] {
            emit_line(projection.point(from), projection.point(center), emit);
            emit_line(projection.point(center), projection.point(to), emit);
        };
        pivoted ? about_center() : cap_outline(stroke, cap, from, to, branch(seed, end), projection, tolerance, emit);
    };
    const bool start_pivoted = run.range.x <= 0.0F && (run.left_trim.x > 0.0F) != (run.right_trim.x > 0.0F);
    const bool end_pivoted = run.range.y >= 1.0F && (run.left_trim.y < 1.0F) != (run.right_trim.y < 1.0F);
    run.start_joined ? void() : ended(run.start_cap, opening.left.point, opening.right.point, opening.center, start_pivoted, 0U);
    const bool last_regular = run.range.x < run.range.y ? subdivided(run.range, tolerance, true, sample, error, step) : true;
    run.end_joined ? void() : ended(run.end_cap, closing.right.point, closing.left.point, closing.center, end_pivoted, 1U);
    last_regular ? void() : emit_line(projection.point(closing.left.point), projection.point(closing.right.point), emit);
}

// --- [PATHS]

struct Outline_source {
    const device vector_curve* curves;
    const device vector_contour* contours;
    const device vector_station* stations;
    const device float* dashes;
    const device vector_width* widths;

    auto neighbor(const vector_contour contour, const uint index, const bool ahead) const -> uint {
        const uint own = index - contour.first_curve;
        const uint others = contour.closed != 0U ? contour.curve_count : ahead ? contour.curve_count - own - 1U : own;
        return fold(
            Steps<vector_contour_limit / 2U>(others),
            uint(vector_none),
            [&](const uint step, const uint) {
                const uint at = contour.first_curve + (ahead ? own + step + 1U : own + contour.curve_count - step - 1U) % contour.curve_count;
                return cubic_curve(curves[at]).extended() ? at : uint(vector_none);
            },
            [](const uint found) { return found == vector_none; });
    }

    auto width_at(const vector_stroke stroke, const float share) const -> float4 {
        const auto entry = [&](const uint index) { return widths[stroke.first_width + index]; };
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
};

template <typename Emit>
static inline auto stroke_outline(
    const Outline_source source, const vector_stroke stroke, const uint index, const uint shape, const Projection projection, const Region region, const float tolerance, const Emit emit) -> void {
    constexpr uint most_dashes = 4096U;
    const vector_station station = source.stations[index];
    const vector_contour contour = source.contours[station.contour];
    const bool on_path = stroke.space == vector_width_space_path;
    const Projection placed{on_path ? metal::float3x3(1.0F) : projection.matrix};
    const Projection shown{on_path ? projection.matrix : metal::float3x3(1.0F)};
    const auto moved = [&](const uint at) {
        const Cubic_curve held = cubic_curve(source.curves[at]);
        return on_path ? held : Cubic_curve{placed.point(held.start), placed.point(held.start_control), placed.point(held.end_control), placed.point(held.end)};
    };
    const Cubic_curve curve = moved(index);
    const float reach = vector_stroke_reach(stroke);
    const bool extended = cubic_curve(source.curves[index]).extended();
    const bool dot = !extended && contour.length == 0.0F && index == contour.first_curve;
    const auto drawn = [&] {
        const uint next = extended ? source.neighbor(contour, index, true) : uint(vector_none);
        const uint previous = extended ? source.neighbor(contour, index, false) : uint(vector_none);
        const bool last = next == vector_none || (contour.closed != 0U && next <= index);
        const float unit = metal::sqrt(metal::abs(metal::determinant(placed.matrix)));
        const float whole = unit * contour.length;
        const float before = unit * station.distance;
        const float after = last ? whole : unit * source.stations[next].distance;
        const uint entries = metal::min(stroke.dash_count, uint(vector_dash_limit));
        const uint pairs = (entries & 1U) != 0U ? entries : entries / 2U;
        const auto entry = [&](const uint at) { return metal::max(source.dashes[stroke.first_dash + at % entries], 0.0F); };
        const auto until = [&](const uint limit) { return fold(Steps<2U * vector_dash_limit>(limit), 0.0F, [&](const uint at, const float sum) { return sum + entry(at); }); };
        const float period = until(2U * pairs);
        const bool dashed = period > 0.0F;
        const float2 tapers = metal::max(float2(stroke.start_taper, stroke.end_taper), 0.0F);
        const bool varying = metal::any(tapers > 0.0F) || stroke.width_count != 0U;
        const float length = dashed || varying ? curve.length(1.0F) : 0.0F;
        const auto traveled = [&](const float t) { return t <= 0.0F ? before : t >= 1.0F ? after : metal::mix(before, after, safe_div(curve.length(t), length)); };
        const auto band_at = [&](const float distance) {
            const float4 profile = stroke.width_count != 0U ? source.width_at(stroke, safe_div(distance, whole)) : float4(1.0F, 1.0F, 0.0F, 0.0F);
            const float2 rise = safe_div(float2(distance, whole - distance), tapers, float2(1.0F));
            const float2 rate = metal::select(float2(0.0F), safe_div(float2(1.0F, -1.0F), tapers), rise < 1.0F);
            const float2 share = metal::saturate(rise);
            const float2 half_width = 0.5F * stroke.width * profile.xy;
            const float2 half_slope = 0.5F * stroke.width * safe_div(profile.zw, float2(whole));
            const float2 spread = half_width * (share.x * share.y);
            const float2 slope = half_slope * (share.x * share.y) + half_width * (rate.x * share.y + share.x * rate.y);
            return Band{stroke.offset + spread.x, stroke.offset - spread.y, slope.x, -slope.y};
        };
        const auto banding = [&](const float t) { return varying ? band_at(traveled(t)) : Band{stroke.offset + 0.5F * stroke.width, stroke.offset - 0.5F * stroke.width, 0.0F, 0.0F}; };
        const auto trims = [&](const uint beside, const bool ahead) {
            const Band band = banding(ahead ? 1.0F : 0.0F);
            const Cubic_curve other = moved(beside);
            const auto met = [&](const float offset) { return ahead ? parallels_met(curve, other, offset).x : parallels_met(other, curve, offset).y; };
            return float2(met(band.left), met(band.right));
        };
        const auto ordered = [](const float start, const float end) { return start <= end ? float2(start, end) : float2(0.5F * (start + end)); };
        const bool lopsided = stroke.offset != 0.0F || stroke.width_count != 0U;
        const float2 start_trims = lopsided && previous != vector_none ? trims(previous, false) : float2(0.0F);
        const float2 end_trims = lopsided && next != vector_none ? trims(next, true) : float2(1.0F);
        const float2 shown_range = dashed ? region.visible(curve, reach, shown) : float2(0.0F, 1.0F);
        const float phase = stroke.dash_phase - period * metal::floor(safe_div(stroke.dash_phase, period));
        const auto cycle_at = [&](const float2 at) { return metal::floor(safe_div(at + phase, float2(period))); };
        const float2 cycles = cycle_at(float2(traveled(shown_range.x), traveled(shown_range.y)) + reach * float2(-1.0F, 1.0F)) + float2(-1.0F, 0.0F);
        const float count = float(pairs) * metal::max(cycles.y - cycles.x + 1.0F, 0.0F);
        const bool broken = dashed && count <= float(most_dashes);
        const auto dash = [&](const float cycle, const uint pair) {
            const float start = metal::fma(cycle, period, until(2U * pair) - phase);
            return float2(start, start + entry(2U * pair));
        };
        const auto covered = [&](const float at, const auto within) {
            const float cycle = cycle_at(float2(at)).x;
            return fold(Steps<2U * vector_dash_limit>(2U * pairs), false, [&](const uint slot, const bool held) { return held || within(dash(cycle - float(slot / pairs), slot % pairs)); });
        };
        const bool wraps = broken && contour.closed != 0U && covered(0.0F, [](const float2 span) { return span.x <= 0.0F && span.y > 0.0F; })
                           && covered(whole, [&](const float2 span) { return span.x < whole && span.y >= whole; });
        const auto seen = [&](const uint at) { return at != vector_none && region.meets(moved(at), reach, shown); };
        const bool continuous = !dashed && !varying && stroke.offset == 0.0F;
        const bool2 joined = continuous ? bool2(seen(previous), seen(next)) : bool2(false);
        const uint seed = pcg(uint3(shape, index, 0U)).x;
        const metal::array<float, 9> lengths = broken && !curve.straight() ? curve.lengths(length) : metal::array<float, 9>{};
        const auto parameter_at = [&](const float distance) { return distance <= before ? 0.0F : distance >= after ? 1.0F : curve.parameter((distance - before) / (after - before), lengths); };
        each(Steps<most_dashes>(broken ? count : 1.0F), [&](const uint slot) {
            const float2 span = broken ? dash(cycles.x + float(slot / pairs), slot % pairs) : float2(-INFINITY, INFINITY);
            const float2 kept(metal::max(span.x, 0.0F), metal::min(span.y, whole));
            const float2 own(metal::max(kept.x, before), metal::min(kept.y, after));
            const bool dotted = dot || span.x == span.y;
            const bool starts = broken ? kept.x >= before && (kept.x < after || last) && !(wraps && kept.x <= 0.0F) : previous == vector_none;
            const bool ends = dotted ? starts : broken ? kept.y > before && kept.y <= after && !(wraps && span.y >= whole) : next == vector_none;
            const bool through = !broken || (span.x < after && (last ? wraps && span.y >= after : span.y > after));
            const auto body = [&] {
                const Stroke_run run{
                    broken ? float2(parameter_at(own.x), parameter_at(own.y)) : float2(0.0F, float(extended)),
                    ordered(start_trims.x, end_trims.x),
                    ordered(start_trims.y, end_trims.y),
                    starts ? stroke.start_cap : vector_cap_butt,
                    ends ? stroke.end_cap : vector_cap_butt,
                    joined.x,
                    joined.y
                };
                const uint key = broken ? as_type<uint>(int(cycles.x)) * pairs + slot : 0U;
                run_outline(stroke, curve, run, banding, branch(seed, key), shown, tolerance, emit);
            };
            const auto join = [&] {
                const Cubic_curve following = moved(next);
                join_outline(stroke, Corner{curve.end, curve.direction(1.0F), following.start, following.direction(0.0F)}, banding(1.0F), continuous, shown, tolerance, emit);
            };
            !broken || own.x < own.y || (dotted && starts && kept.x <= kept.y) ? body() : void();
            next != vector_none && through && (!continuous || joined.y) ? join() : void();
        });
    };
    (extended || dot) && region.meets(curve, reach, shown) ? drawn() : void();
}

#endif
