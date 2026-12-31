#pragma once

#ifdef __METAL_VERSION__
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#include "drawings.hxx"
#include "paths.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLACEMENTS]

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
    vector_tip tip;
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

// --- [PATHS]

struct Pen_frame {
    Projection paced MEANING("Path to the space its lengths are measured in");
    Projection plain MEANING("That space to pixels");
    metal::float2x2 nib MEANING("Round pen to the one that draws");
    metal::float2x2 inverse;
    bool flat;

    [[gnu::always_inline]] static auto of(const vector_nib tip, const Projection paced, const Projection plain) -> Pen_frame;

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
    float pooled MEANING("Length of the one dash that stands for all of a pattern too fine to see, below 0 where each is drawn") = -1.0F;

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

    MEANING("The mean of a pattern far finer than a pixel, as one dash that repeats sixteen times a pixel, or as often as a curve has room for") auto seen(const float pixels, const float shown) const
        -> Dash_pattern {
        constexpr float finest = 0x1p-4F;
        constexpr float most = 0.25F * float(vector_curve_pieces);
        const float least = metal::max(safe_div(finest, pixels), shown / most);
        const auto averaged = [&] {
            const float drawn = fold(Steps<vector_dash_limit>(pairs), 0.0F, [&](const uint at, const float sum) { return sum + length(2U * at); });
            return with<&Dash_pattern::pairs, &Dash_pattern::period, &Dash_pattern::phase, &Dash_pattern::pooled>(
                *this, 1U, least, phase - least * metal::floor(phase / least), least * drawn / period);
        };
        return period < float(pairs) * least ? averaged() : *this;
    }

    auto length(const uint at) const -> float { return pooled < 0.0F ? stretch * length(lengths, entries, at) : (at & 1U) == 0U ? pooled : period - pooled; }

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
    auto dashes(const float2 range, const float whole, const bool closed, const Emit emit) const -> void {
        const bool wraps =
            closed && covered(0.0F, [](const float2 held) { return held.x <= 0.0F && held.y > 0.0F; }) && covered(whole, [&](const float2 held) { return held.x < whole && held.y >= whole; });
        const float first = cycle(range.x) - 1.0F;
        const float count = float(pairs) * metal::max(cycle(range.y) - first + 1.0F, 0.0F);
        fold(Steps<vector_curve_pieces>(count), Walk{first, 0U, 0.0F}, [&](const uint, const Walk at) {
            const float2 held = span(at);
            const float2 kept(wraps && held.x <= 0.0F ? -INFINITY : metal::max(held.x, 0.0F), wraps && held.y >= whole ? INFINITY : metal::min(held.y, whole));
            const uint number = (wrap_hash_cell<uint>(at.cycle) * pairs + at.pair) & (vector_none >> 1U);
            const bool lasting = held.x < held.y && whole > 0.0F;
            kept.x < kept.y || (kept.x == kept.y && !lasting) ? emit(kept, number) : void();
            return next(at);
        });
    }
};

struct Curve_lengths {
    Curve_place place;
    bool linear;
    Cubic_lengths inside;

    Curve_lengths(const Curve_place at, const Cubic_curve curve, const bool measured = true)
        : place(at), linear(curve.straight()), inside(measured && !linear ? Cubic_lengths::of(curve) : Cubic_lengths{curve, {}}) {}

    auto traveled(const float t) const -> float {
        return t <= 0.0F ? place.before : t >= 1.0F ? place.after : metal::mix(place.before, place.after, linear ? t : safe_div(inside.until(t), inside.whole()));
    }

    auto parameter(const float distance) const -> float {
        const float share = distance <= place.before ? 0.0F : distance >= place.after ? 1.0F : (distance - place.before) / (place.after - place.before);
        return linear ? share : inside.parameter(share);
    }
};

struct Pen_stations {
    struct Profile {
        float2 sides;
        float2 slopes;
        vector_tip tip;
        float offset_rate;
        float2 taper_rate;
    };

    const device vector_station* entries;
    vector_stroke stroke;
    float whole;

    auto varying() const -> bool { return stroke.station_count != 0U || stroke.tip.taper.x > 0.0F || stroke.tip.taper.y > 0.0F; }

    auto profile(const float share) const -> Profile {
        const auto entry = [&](const uint index) { return entries[stroke.first_station + index]; };
        const uint beyond = partition_point(0U, stroke.station_count, [&](const uint index) { return entry(index).position <= share; });
        const uint first = metal::min(metal::subsat(beyond, 1U), metal::subsat(stroke.station_count, 2U));
        const vector_station from = entry(first);
        const vector_station to = entry(metal::min(first + 1U, stroke.station_count - 1U));
        const float span = to.position - from.position;
        const float amount = safe_div(share - from.position, span);
        const float t = metal::saturate(amount);
        const float rate = amount >= 0.0F && amount <= 1.0F ? safe_div(1.0F, span * whole) : 0.0F;
        const float2 start(from.left, from.right);
        const float2 end(to.left, to.right);
        const vector_tip a = from.tip;
        const vector_tip b = to.tip;
        const float turns = (b.nib.angle - a.nib.angle) / (2.0F * M_PI_F);
        const float angle = a.nib.angle + t * (2.0F * M_PI_F) * (turns - metal::round(turns));
        const vector_tip tip{
            metal::mix(a.offset, b.offset, t),
            {metal::mix(a.nib.flattening, b.nib.flattening, t), angle},
            packed_float2(metal::mix(float2(a.taper), float2(b.taper), t)),
            packed_float2(metal::mix(float2(a.bristles), float2(b.bristles), t))
        };
        return {metal::mix(start, end, t), (end - start) * rate, tip, (b.offset - a.offset) * rate, (float2(b.taper) - float2(a.taper)) * rate};
    }

    auto at(const float distance) const -> Band {
        const Profile shape = stroke.station_count != 0U ? profile(safe_div(distance, whole)) : Profile{float2(1.0F), float2(0.0F), stroke.tip, 0.0F, float2(0.0F)};
        const float2 tapers = metal::max(float2(shape.tip.taper), 0.0F);
        const float2 rise = safe_div(float2(distance, whole - distance), tapers, float2(1.0F));
        const float2 rate = metal::select(float2(0.0F), safe_div(float2(1.0F, -1.0F) - rise * shape.taper_rate, tapers), rise < 1.0F);
        const float2 share = metal::saturate(rise);
        const float2 half_width = 0.5F * stroke.width * shape.sides;
        const float2 half_slope = 0.5F * stroke.width * shape.slopes;
        const float2 spread = half_width * (share.x * share.y);
        const float2 slope = half_slope * (share.x * share.y) + half_width * (rate.x * share.y + share.x * rate.y);
        return {shape.tip.offset + spread.x, shape.tip.offset - spread.y, shape.offset_rate + slope.x, shape.offset_rate - slope.y, shape.tip};
    }
};

struct Placed_stroke {
    Outline_source source;
    vector_piece piece;
    vector_stroke stroke;
    Curve_place place;
    Pen_frame frame;
    Cubic_curve path MEANING("Curve in the space its lengths are measured in");
    Cubic_curve curve MEANING("The same curve under a round pen");
    Dash_run run;
    Pen_stations stations;
    Curve_lengths lengths;

    [[gnu::always_inline]] static auto of(
        const Outline_source source, const vector_stroke stroke, const device vector_station* const stations, const vector_piece piece, const Pen_frame& frame, const bool measured = false)
        -> Placed_stroke;

    auto paced(const uint index) const -> Cubic_curve;

    auto moved(const uint index) const -> Cubic_curve { return frame.pressed(paced(index)); }

    auto range() const -> float2 { return run.covering ? float2(0.0F, float(curve.extended())) : float2(lengths.parameter(run.own.x), lengths.parameter(run.own.y)); }

    auto band(const float t) const -> Band {
        return stations.varying() ? stations.at(lengths.traveled(t)) : Band{stroke.tip.offset + 0.5F * stroke.width, stroke.tip.offset - 0.5F * stroke.width, 0.0F, 0.0F, stroke.tip};
    }

    [[gnu::always_inline]] auto local(const Band band) const -> Pen_frame {
        const Projection identity{metal::float3x3(1.0F)};
        return Pen_frame::of(stroke.station_count == 0U ? vector_nib{} : band.tip.nib, identity, identity);
    }

    auto edge(const float t, const Band band, const float reach, const float slope) const -> Boundary {
        const auto flat = [&] {
            const Pen_frame nib = local(band);
            const Boundary edge = nib.pressed(curve).parallel(t, reach, slope * safe_div(1.0F, metal::length(nib.inverse * curve.direction(t))));
            return Boundary{nib.nib * edge.point, nib.nib * edge.heading};
        };
        return stroke.station_count > 0U && band.tip.nib.flattening > 0.0F ? flat() : curve.parallel(t, reach, slope);
    }

    template <typename Draw>
    [[gnu::always_inline]] auto intervals(const float2 part, const Draw draw) const -> bool {
        const auto station = [&](const uint index) { return stations.entries[stroke.first_station + index].position * place.whole; };
        const auto varying = [&] {
            const float2 limits(lengths.traveled(part.x), lengths.traveled(part.y));
            const uint first = partition_point(0U, stroke.station_count, [&](const uint index) { return station(index) <= limits.x; });
            const uint end = partition_point(first, stroke.station_count, [&](const uint index) { return station(index) < limits.y; });

            struct Progress {
                float at;
                bool regular;
            };

            const auto through = [&](const Progress held, const float next) {
                return Progress{next, next > held.at ? draw(float2(held.at, next), held.regular) : held.regular};
            };
            const auto chunk = [&](const uint offset, const Steps<vector_curve_limit> rows, const Progress start) {
                return fold(rows, start, [&](const uint index, const Progress held) {
                    return through(held, metal::clamp(lengths.parameter(station(first + offset + index)), held.at, part.y));
                });
            };
            return through(fold_chunks<vector_curve_limit>(end - first, Progress{part.x, true}, chunk), part.y).regular;
        };
        return stroke.station_count > 0U ? varying() : draw(part, true);
    }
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

// --- [APPROXIMATIONS]

static inline auto reversed(const Quadratic_curve arc) -> Quadratic_curve { return {arc.end, arc.control, arc.start}; }

static inline auto arc_gap(const Quadratic_curve arc, const float t, const float2 point) -> float {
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

// --- [PATHS]

[[gnu::always_inline]] inline auto Pen_frame::of(const vector_nib tip, const Projection paced, const Projection plain) -> Pen_frame {
    const metal::float2x3 nib = nib_axes(tip);
    return by_reference([&]() __attribute__((always_inline)) -> Pen_frame { return {paced, plain, symmetric(nib[0]), symmetric(nib[1]), tip.flattening > 0.0F}; });
}

template <typename Emit>
[[gnu::always_inline]] static inline auto stroke_pieces(const Outline_source source,
    const vector_stroke stroke,
    const device float* const dashes,
    const vector_contour contour,
    const uint index,
    const Pen_frame& frame,
    const Region region,
    const Emit emit) -> void {
    const Curve_place place = source.place(index);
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
            const Curve_lengths lengths{place, curve};
            const float2 range = region.visible(curve, reach, frame.plain);
            const float2 shown = float2(lengths.traveled(range.x), lengths.traveled(range.y)) + reach * float2(-1.0F, 1.0F);
            const Cubic_curve drawn_there = frame.plain.curve(curve);
            const float pixels = metal::distance(drawn_there.start, drawn_there.start_control) + metal::distance(drawn_there.start_control, drawn_there.end_control)
                                 + metal::distance(drawn_there.end_control, drawn_there.end);
            pattern.seen(safe_div(pixels, place.after - place.before, 1.0F), shown.y - shown.x).dashes(shown, place.whole, closed, kept);
        };
        const auto solid = [&] { emit(closed ? float2(-INFINITY, INFINITY) : float2(0.0F, place.whole), 0U); };
        const auto pointed = [&](const vector_end end, const bool here, const float at) {
            (here && !closed && place.whole > 0.0F && vector_end_pointed(end)) ? emit(float2(at), uint(vector_none)) : void();
        };
        pointed(stroke.start, place.opens(), 0.0F);
        pointed(stroke.end, place.closes(), place.whole);
        pattern.period > 0.0F ? dashed() : solid();
    };
    (extended || dot) && region.meets(curve, reach, frame.plain) ? drawn() : void();
}

[[gnu::always_inline]] inline auto Placed_stroke::of(
    const Outline_source source, const vector_stroke stroke, const device vector_station* const stations, const vector_piece piece, const Pen_frame& frame, const bool measured) -> Placed_stroke {
    const Curve_place place = source.place(piece.curve);
    const Cubic_curve path = frame.paced.curve(cubic_curve(source.curves[piece.curve]));
    const Dash_run run = Dash_run::of(float2(piece.start, piece.end), place);
    const Pen_stations pen{stations, stroke, place.whole};
    const bool lengthy = measured || pen.varying() || !run.covering;
    return by_reference([&]() __attribute__((always_inline)) -> Placed_stroke { return {source, piece, stroke, place, frame, path, frame.pressed(path), run, pen, {place, path, lengthy}}; });
}

inline auto Placed_stroke::paced(const uint index) const -> Cubic_curve { return frame.paced.curve(cubic_curve(source.curves[index])); }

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
    const float2 before = arriving.direction(1.0F);
    const float2 after = leaving.direction(0.0F);
    const float turn = wedge(before, after);
    return metal::sign(reach) * turn > smooth ? solved() : untrimmed;
}

// --- [TRACERS]

template <typename Emit>
struct Outline_tracer {
    Projection projection;
    float tolerance;
    Emit emit;
    bool turned MEANING("Whether arcs are handed on from their end to their start") = false;

    [[gnu::always_inline]] auto facing(const bool ahead) const -> Outline_tracer { return {projection, tolerance, emit, ahead ? turned : !turned}; }

    auto drawn(const Quadratic_curve arc) const -> void { emit(turned ? reversed(arc) : arc); }

    auto line(const float2 from, const float2 to) const -> void { metal::any(from != to) ? drawn({from, 0.5F * (from + to), to}) : void(); }

    auto side(const float2 from, const float2 to) const -> void { line(projection.point(from), projection.point(to)); }

    template <typename Path>
    [[gnu::always_inline]] auto smooth(const Path path) const -> void {
        const auto sample = [&](const float t) { return projection.boundary(path(t)); };
        const auto error = [&](const float2 part, const Boundary from, const Boundary to) {
            const auto arc = arc_between(from, to);
            return widest_gap([&](const float share) { return arc_gap(arc, share, projection.point(path(metal::mix(part.x, part.y, share)).point)); });
        };
        subdivided(float2(0.0F, 1.0F), tolerance, 0U, sample, error, [&](const Boundary from, const Boundary to, const uint) { return (drawn(arc_between(from, to)), 0U); });
    }

    [[gnu::noinline]] auto round(const float2 center, const float2 first, const float2 last, const float sweep) const -> void {
        smooth([&](const float share) {
            const float2 spoke = rotation(share * sweep) * (first - center);
            return Boundary{share <= 0.0F ? first : share >= 1.0F ? last : center + spoke, metal::copysign(1.0F, sweep) * float2(-spoke.y, spoke.x)};
        });
    }

    auto fill(const Cubic_curve curve, const Region region) const -> void {
        curve.straight() || !region.meets(curve, 0.0F, projection) ? side(curve.start, curve.end) : smooth([&](const float t) { return Boundary{curve.at(t), curve.direction(t)}; });
    }

    [[gnu::noinline]] auto cap(const vector_tip tip_settings, const vector_cap shape, const float2 from, const float2 to, const uint seed) const -> void {
        const float2 across = to - from;
        const float2 outward = 0.5F * float2(across.y, -across.x);
        const auto bristled = [&] {
            constexpr uint most_bristles = 256U;
            const bool brushed = shape == vector_cap_brushed && tip_settings.bristles.x > 0.0F;
            const uint bristles = Steps<most_bristles>(brushed ? metal::max(metal::round(metal::length(across) / tip_settings.bristles.x), 1.0F) : 1.0F).count;
            const float2 tuft = tip_settings.bristles.y * safe_normalize(outward);
            const auto edge = [&](const uint index) { return index == bristles ? to : metal::mix(from, to, float(index) / float(bristles)); };
            const auto tip = [&](const uint index) {
                const float draw = unit_draws(seed, index).x;
                return brushed ? draw * draw * tuft : shape == vector_cap_square ? outward : float2(0.0F);
            };
            const float2 reached = fold(Steps<most_bristles>(bristles), from, [&](const uint index, const float2 held) {
                const float2 out = tip(index);
                const float2 next = edge(index + 1U) + out;
                side(held, edge(index) + out);
                side(edge(index) + out, next);
                return next;
            });
            side(reached, to);
        };
        (shape == vector_cap_round && metal::any(across != 0.0F)) ? round(0.5F * (from + to), from, to, M_PI_F) : bristled();
    }

    [[gnu::noinline]] auto arrow(const thread vector_end& end, const float2 tip, const float2 along) const -> void {
        const float2 size(end.arrow);
        const float2 across = size.x * float2(-along.y, along.x);
        const float2 base = tip - 2.0F * size.y * along - end.arrow_lean * across;
        side(base - across, tip);
        side(tip, base + across);
        side(base + across, base - across);
    }

    [[gnu::noinline]] auto join(const vector_stroke& stroke, const Corner corner, const Band band, const bool continuous) const -> void {
        const float cosine = metal::dot(corner.arriving, corner.leaving);
        const float turn = metal::precise::atan2(wedge(corner.arriving, corner.leaving), cosine);
        const bool to_left = turn >= 0.0F;
        const float way = to_left ? -1.0F : 1.0F;
        const float outer = to_left ? -band.right : band.left;
        const float inner = metal::max(to_left ? -band.left : band.right, 0.0F);
        const bool mitered = stroke.join == vector_join_miter && stroke.miter_limit * stroke.miter_limit * (1.0F + cosine) >= 2.0F;
        const auto before = [&](const float radius) { return Boundary::beside(corner.end, corner.arriving, way * radius); };
        const auto after = [&](const float radius) { return Boundary::beside(corner.start, corner.leaving, way * radius); };
        const auto rim = [&](const float radius, const bool forward) {
            const Outline_tracer along = facing(to_left == forward);
            const float2 first = before(radius);
            const float2 last = after(radius);
            const auto pointed = [&] {
                const float2 tip = projection.point(0.5F * (corner.end + corner.start) + ((first - corner.end) + (last - corner.start)) / (1.0F + cosine));
                along.line(projection.point(first), tip);
                along.line(tip, projection.point(last));
            };
            radius > 0.0F && stroke.join == vector_join_round ? along.round(corner.end, first, last, turn) : radius > 0.0F && mitered ? pointed() : along.side(first, last);
        };
        const Outline_tracer around = facing(to_left);
        const auto separate = [&] {
            around.side(before(inner), before(outer));
            rim(outer, true);
            around.side(after(outer), after(inner));
            rim(inner, false);
        };
        const auto continued = [&] {
            const auto inside = [&] {
                around.side(after(-outer), corner.end);
                around.side(corner.end, before(-outer));
            };
            rim(outer, true);
            metal::any(before(-outer) != after(-outer)) ? inside() : void();
        };
        continuous ? continued() : metal::abs(turn) > FLT_EPSILON && outer > inner ? separate() : void();
    }

    [[gnu::noinline]] auto body(const Placed_stroke& held, const Stroke_run run, const uint seed) const -> void {
        const auto cut = [&](const float t) {
            const Band band = held.band(t);
            return Section{
                held.curve.at(t),
                held.edge(metal::clamp(t, run.left_trim.x, run.left_trim.y), band, band.left, band.left_slope),
                held.edge(metal::clamp(t, run.right_trim.x, run.right_trim.y), band, band.right, band.right_slope)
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
                regular ? void() : line(from.left.point, from.right.point);
                drawn(right);
                drawn(left);
                return true;
            };
            const auto folded = [&] {
                const float2 first = from.left.point - from.right.point;
                const float2 last = to.left.point - to.right.point;
                const float2 pivot = from.right.point + metal::saturate(safe_div(wedge(to.right.point - from.right.point, last), wedge(first, last), 0.5F)) * first;
                const auto closed = [&](const Quadratic_curve arc) {
                    drawn(arc);
                    line(arc.end, pivot);
                    line(pivot, arc.start);
                };
                closed(left_ahead ? left : reversed(left));
                closed(right_ahead ? right : reversed(right));
            };
            const auto interrupted = [&] {
                regular ? line(from.right.point, from.left.point) : void();
                left_ahead || right_ahead ? folded() : void();
                return false;
            };
            return left_ahead && right_ahead ? banded() : interrupted();
        };
        const auto ended = [&](const vector_cap shape, const float2 from, const float2 to, const float2 center, const float2 beyond, const bool pivoted, const uint end) {
            const auto about_center = [&] {
                side(from, center);
                side(center, to);
            };
            const auto run_on = [&] {
                side(from, from + beyond);
                const Band band = held.band(run.range[end]);
                const Pen_frame nib = held.local(band);
                const Projection placed{projection.matrix * nib.shown().matrix};
                Outline_tracer{placed, tolerance, emit}.cap(band.tip, shape, nib.inverse * (from + beyond), nib.inverse * (to + beyond), branch(seed, end));
                side(to + beyond, to);
            };
            pivoted ? about_center() : run_on();
        };
        const bool start_pivoted = run.range.x <= 0.0F && (run.left_trim.x > 0.0F) != (run.right_trim.x > 0.0F);
        const bool end_pivoted = run.range.y >= 1.0F && (run.left_trim.y < 1.0F) != (run.right_trim.y < 1.0F);
        run.start_joined ? void() : ended(run.start_cap, opening.left.point, opening.right.point, opening.center, run.start_beyond, start_pivoted, 0U);
        const bool last_regular =
            run.range.x < run.range.y ? held.intervals(run.range, [&](const float2 part, const bool regular) { return subdivided(part, tolerance, regular, sample, error, step); }) : true;
        run.end_joined ? void() : ended(run.end_cap, closing.right.point, closing.left.point, closing.center, run.end_beyond, end_pivoted, 1U);
        last_regular ? void() : side(closing.left.point, closing.right.point);
    }

    auto stroke(const Placed_stroke& held, const uint seed, const Region region) const -> void {
        const vector_stroke pen = held.stroke;
        const vector_piece piece = held.piece;
        const Curve_place place = held.place;
        const auto trims = [&](const uint beside, const bool ahead) {
            const Band band = held.band(ahead ? 1.0F : 0.0F);
            const Cubic_curve other = held.moved(beside);
            const Pen_frame nib = held.local(band);
            const Cubic_curve here = nib.pressed(held.curve);
            const Cubic_curve beside_curve = nib.pressed(other);
            const auto met = [&](const float offset) { return ahead ? parallels_met(here, beside_curve, offset).x : parallels_met(beside_curve, here, offset).y; };
            return float2(met(band.left), met(band.right));
        };
        const auto ordered = [](const float start, const float end) { return start <= end ? float2(start, end) : float2(0.5F * (start + end)); };
        const auto seen = [&](const uint at) { return at != vector_none && region.meets(held.paced(at), vector_stroke_reach(pen), held.frame.plain); };
        const bool continuous = pen.dash_count == 0U && !held.stations.varying() && pen.tip.offset == 0.0F;
        const bool2 joined = continuous ? bool2(seen(place.previous), seen(place.next)) : bool2(false);
        const uint own = branch(seed, place.contour - held.source.spans[0U].contour);
        const float2 back = place.opens() ? -end_beyond(pen.start, branch(own, 0U)) * held.path.direction(0.0F) : float2(0.0F);
        const float2 ahead = place.closes() ? end_beyond(pen.end, branch(own, 1U)) * held.path.direction(1.0F) : float2(0.0F);
        const auto straight = [&] {
            const Band band = held.band(0.0F);
            const float2 chord = held.curve.end - held.curve.start;
            const float2 along = metal::normalize(chord);
            const auto corner = [&](const Cubic_curve next, const float sign) {
                const float2 other = metal::normalize(next.end - next.start);
                const float turn = sign * wedge(along, other);
                const float2 widths(band.left, band.right);
                const float2 inset = safe_div(metal::max(widths * turn, 0.0F), float2(1.0F + metal::dot(along, other)));
                return metal::select(float2(0.0F), inset, inset <= metal::min(metal::length(chord), metal::length(next.end - next.start)));
            };
            const float2 start = corner(held.moved(place.previous), -1.0F);
            const float2 end = corner(held.moved(place.next), 1.0F);
            const auto edge = [&](const float offset, const uint axis) {
                const float2 range = ordered(start[axis], metal::length(chord) - end[axis]);
                const float2 origin = Boundary::beside(held.curve.start, along, offset);
                const float2 from = origin + range.x * along;
                const float2 to = origin + range.y * along;
                const Outline_tracer trace = facing(axis == 1U);
                trace.side(held.curve.start, from);
                trace.side(from, to);
                trace.side(to, held.curve.end);
            };
            edge(band.left, 0U);
            edge(band.right, 1U);
        };
        const auto drawn_along = [&] {
            const bool lopsided = pen.tip.offset != 0.0F || pen.station_count != 0U;
            const float2 start_trims = lopsided && !place.opens() ? trims(place.previous, false) : float2(0.0F);
            const float2 end_trims = lopsided && !place.closes() ? trims(place.next, true) : float2(1.0F);
            const Stroke_run part{
                held.range(),
                ordered(start_trims.x, end_trims.x),
                ordered(start_trims.y, end_trims.y),
                held.run.starts ? pen.start.cap : vector_cap_butt,
                held.run.ends ? pen.end.cap : vector_cap_butt,
                held.run.starts && piece.start <= 0.0F ? held.frame.inverse * back : float2(0.0F),
                held.run.ends && piece.end >= place.whole ? held.frame.inverse * ahead : float2(0.0F),
                joined.x,
                joined.y
            };
            body(held, part, branch(branch(seed, piece.curve - held.source.first), piece.dash));
        };
        const auto pointed = [&] {
            const Outline_tracer round_pen{held.frame.plain, tolerance, emit};
            piece.start <= 0.0F ? round_pen.arrow(pen.start, held.path.start + back, -held.path.direction(0.0F)) : round_pen.arrow(pen.end, held.path.end + ahead, held.path.direction(1.0F));
        };
        const auto joining = [&] {
            const Band band = held.band(1.0F);
            const Pen_frame nib = held.local(band);
            const Cubic_curve here = nib.pressed(held.curve);
            const Cubic_curve following = nib.pressed(held.moved(place.next));
            const Projection placed{projection.matrix * nib.shown().matrix};
            Outline_tracer{placed, tolerance, emit}.join(pen, Corner{here.end, here.direction(1.0F), following.start, following.direction(0.0F)}, band, continuous);
        };
        const bool polygon = pen.tip.offset != 0.0F && pen.station_count == 0U && pen.dash_count == 0U && !place.opens() && !place.closes() && held.curve.straight()
                             && held.moved(place.previous).straight() && held.moved(place.next).straight();
        piece.dash == vector_none ? pointed() : polygon ? straight() : drawn_along();
        (!place.closes() && piece.dash != vector_none && held.run.through && (!continuous || joined.y)) ? joining() : void();
    }

    MEANING("Hands on the arcs of the middle of a stroke, each with the vector_run along it") auto middle(const Placed_stroke& held) const -> void {
        struct Station {
            Boundary middle;
            float along;
            float half_width;
            float pressure;
        };

        const auto station = [&](const float t) {
            const Band band = held.band(t);
            const auto edge = [&](const float reach, const float slope) { return projection.point(held.edge(t, band, reach, slope).point); };
            const Boundary middle = projection.boundary(held.edge(t, band, 0.5F * (band.left + band.right), 0.5F * (band.left_slope + band.right_slope)));
            const float girth = wedge(middle.heading, edge(band.left, band.left_slope) - edge(band.right, band.right_slope));
            return Station{middle, held.lengths.traveled(t), 0.5F * girth, safe_div(band.left - band.right, held.stroke.width)};
        };
        const auto error = [&](const float2 part, const Station from, const Station to) {
            const auto arc = arc_between(from.middle, to.middle);
            return widest_gap([&](const float share) {
                const Station exact = station(metal::mix(part.x, part.y, share));
                return metal::max(arc_gap(arc, share, exact.middle.point), metal::abs(exact.half_width - metal::mix(from.half_width, to.half_width, share)));
            });
        };
        const auto traced = [&] {
            held.intervals(held.range(), [&](const float2 part, const bool regular) {
                return subdivided(part, tolerance, regular, station, error, [&](const Station from, const Station to, const bool good) {
                    const vector_run run{held.place.contour, packed_float2(from.along, to.along), packed_float2(from.half_width, to.half_width), packed_float2(from.pressure, to.pressure)};
                    return (emit(arc_between(from.middle, to.middle), run), good);
                });
            });
        };
        held.piece.dash != vector_none ? traced() : void();
    }
};

template <typename Emit>
Outline_tracer(Projection, float, Emit) -> Outline_tracer<Emit>;

#endif
