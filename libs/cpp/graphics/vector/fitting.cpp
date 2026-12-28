#include "fitting.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "fitting.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::within;

// --- [TYPES] ---------------------------------------------------------------------------

struct Piece {
    std::size_t first;
    std::size_t last;
};

struct Arm {
    simd_double2 way;
    double strayed;
};

struct Turn {
    double angle;
    double reach;
};

struct Ends {
    simd_double2 leaving;
    simd_double2 arriving;
};

struct Fitted_curve {
    Cubic curve;
    std::vector<double> shares;
};

struct Worst {
    std::size_t index;
    double distance;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto traveled(std::span<const simd_double2> places) -> std::vector<double> {
    std::vector<double> distances(places.size());
    static_cast<void>(std::ranges::fold_left(std::views::indices(places.size()), 0.0, [&](double sum, std::size_t index) {
        distances[index] = sum + (index > 0U ? simd_distance(places[index], places[index - 1U]) : 0.0);
        return distances[index];
    }));
    return distances;
}

auto angle_between(simd_double2 one, simd_double2 other) -> double { return std::abs(std::atan2(one.x * other.y - one.y * other.x, simd_dot(one, other))); }

auto pieces_between(std::span<const std::size_t> corners, std::size_t count) -> std::vector<Piece> {
    std::vector<std::size_t> ends{0U};
    ends.append_range(corners);
    ends.push_back(count - 1U);
    return ends | std::views::adjacent_transform<2>([](std::size_t first, std::size_t last) static { return Piece{.first = first, .last = last}; }) | std::ranges::to<std::vector>();
}

// --- [CORNERS]

struct Corner_finder {
    std::span<const simd_double2> places;
    std::vector<double> distances;
    double least;
    double turn;

    auto place(double distance) const -> simd_double2 {
        const auto after = std::clamp(std::ranges::upper_bound(distances, distance) - distances.begin(), std::ptrdiff_t{1}, std::ssize(distances) - 1);
        const auto next = static_cast<std::size_t>(after);
        const auto step = distances[next] - distances[next - 1U];
        const auto share = step > 0 ? std::clamp((distance - distances[next - 1U]) / step, 0.0, 1.0) : 1.0;
        return places[next - 1U] + share * (places[next] - places[next - 1U]);
    }

    auto arm(std::size_t index, double reach) const -> Arm {
        const auto from = distances[index];
        const auto end = place(from + reach);
        const auto low = std::ranges::lower_bound(distances, std::min(from, from + reach)) - distances.begin();
        const auto high = std::ranges::upper_bound(distances, std::max(from, from + reach)) - distances.begin();
        auto passed = places.subspan(static_cast<std::size_t>(low), static_cast<std::size_t>(high - low)) | std::ranges::to<std::vector>();
        passed.push_back(end);
        const auto count = static_cast<double>(passed.size());
        const auto middle = std::ranges::fold_left(passed, simd_double2{0, 0}, std::plus{}) / count;
        const auto spread = std::ranges::fold_left(passed, simd_double3{0, 0, 0}, [&](simd_double3 sum, simd_double2 at) {
            const auto away = at - middle;
            return sum + simd_double3{away.x * away.x, away.y * away.y, away.x * away.y} / count;
        });
        const auto turned = 0.5 * std::atan2(2 * spread.z, spread.x - spread.y);
        const auto narrow = 0.5 * (spread.x + spread.y - std::hypot(spread.x - spread.y, 2 * spread.z));
        const simd_double2 axis{std::cos(turned), std::sin(turned)};
        const auto chord = end - places[index];
        return {.way = simd_length(chord) > 0 ? std::copysign(1.0, simd_dot(axis, chord)) * axis : simd_double2{0, 0}, .strayed = std::sqrt(std::max(narrow, 0.0))};
    }

    auto turned_at(std::size_t index) const -> Turn {
        constexpr auto steady = 0.1;
        constexpr auto held = 0.75;
        const auto room = std::min(distances[index], distances.back() - distances[index]);
        const auto turned = [&](double reach) { return angle_between(-arm(index, -reach).way, arm(index, reach).way); };
        const auto strayed = [&](double reach) { return arm(index, -reach).strayed + arm(index, reach).strayed; };
        const auto scales = static_cast<int>(std::ceil(std::log2(std::max(distances.back() / least, 1.0)))) + 1;
        const auto reaches = std::views::indices(scales) | std::views::transform([&](int power) { return std::ldexp(least, power); }) | std::views::take_while([&](double reach) {
            return reach <= 2 * room;
        }) | std::ranges::to<std::vector>();
        const auto found = std::ranges::find_if(reaches, [&](double reach) { return strayed(0.5 * reach) <= steady * 0.5 * reach; });
        const auto measured = [&](double reach) {
            const auto near = turned(0.5 * reach);
            const auto far = turned(std::min(reach, room));
            return Turn{.angle = far >= turn && near >= held * far ? near : 0.0, .reach = reach};
        };
        return found == reaches.end() ? Turn{} : measured(*found);
    }

    auto corners() const -> std::vector<std::size_t> {
        const auto turns = std::views::indices(places.size()) | std::views::transform([&](std::size_t index) { return turned_at(index); }) | std::ranges::to<std::vector>();
        return std::views::indices(places.size()) | std::views::filter([&](std::size_t index) {
            const auto near = [&](std::size_t other) { return std::abs(distances[other] - distances[index]) < turns[index].reach; };
            const auto before = std::views::iota(std::size_t{0}, index) | std::views::reverse | std::views::take_while(near);
            const auto after = std::views::iota(index + 1U, places.size()) | std::views::take_while(near);
            return turns[index].angle > 0 && std::ranges::all_of(before, [&](std::size_t other) { return turns[other].angle < turns[index].angle; })
                   && std::ranges::all_of(after, [&](std::size_t other) { return turns[other].angle <= turns[index].angle; });
        }) | std::ranges::to<std::vector>();
    }
};

auto corners_of(std::span<const simd_double2> places, const vector_smoothing& smoothing) -> std::vector<std::size_t> {
    auto distances = traveled(places);
    auto steps = distances | std::views::adjacent_transform<2>([](double before, double after) static { return after - before; }) | std::ranges::to<std::vector>();
    std::ranges::sort(steps);
    const auto step = steps.empty() ? 0.0 : steps[steps.size() / 2U];
    const auto least = std::max(8 * double{smoothing.tolerance}, 4 * step);
    const bool drawn = places.size() > 2U && distances.back() > 0;
    return drawn ? Corner_finder{.places = places, .distances = std::move(distances), .least = least, .turn = double{smoothing.corner}}.corners() : std::vector<std::size_t>{};
}

// --- [SMOOTHING]

struct Averaged_hand {
    std::span<const simd_double2> places;
    std::span<const double> times;
    const vector_smoothing& smoothing;

    auto fitted(std::ranges::iota_view<std::size_t, std::size_t> window, std::span<const double> weights, std::size_t index, double half) const -> std::array<simd_double2, 3> {
        std::array<double, 5> moments{};
        std::array<simd_double2, 3> pulls{};
        std::ranges::for_each(std::views::zip(window, weights), [&](const auto& row) {
            const auto& [at, weight] = row;
            const auto way = (times[at] - times[index]) / half;
            const auto powers = std::array{1.0, way, way * way, way * way * way, way * way * way * way};
            std::ranges::transform(moments, powers, moments.begin(), [&](double sum, double power) { return sum + weight * power; });
            std::ranges::transform(pulls, powers | std::views::take(3), pulls.begin(), [&](simd_double2 sum, double power) { return sum + weight * power * (places[at] - places[index]); });
        });
        const auto [m0, m1, m2, m3, m4] = moments;
        const std::array first{m2 * m4 - m3 * m3, m2 * m3 - m1 * m4, m1 * m3 - m2 * m2};
        const std::array second{first[1], m0 * m4 - m2 * m2, m1 * m2 - m0 * m3};
        const std::array third{first[2], second[2], m0 * m2 - m1 * m1};
        const auto whole = m0 * first[0] + m1 * first[1] + m2 * first[2];
        const auto solved = [&](const std::array<double, 3>& row) { return (row[0] * pulls[0] + row[1] * pulls[1] + row[2] * pulls[2]) / whole; };
        return whole > 1e-9 * m0 * m0 * m0 ? std::array{solved(first), solved(second), solved(third)} : std::array{m0 > 0 ? pulls[0] / m0 : simd_double2{0, 0}, simd_double2{0, 0}, simd_double2{0, 0}};
    }

    auto settled(const Piece& piece, std::size_t index) const -> simd_double2 {
        const auto half = std::min({0.5 * double{smoothing.window}, times[index] - times[piece.first], times[piece.last] - times[index]});
        const auto own = times.subspan(piece.first, piece.last - piece.first + 1U);
        const auto low = piece.first + static_cast<std::size_t>(std::ranges::upper_bound(own, times[index] - half) - own.begin());
        const auto high = piece.first + static_cast<std::size_t>(std::ranges::lower_bound(own, times[index] + half) - own.begin());
        const auto window = std::views::iota(low, std::max(low, high));
        const auto averaged = [&] {
            auto weights = window | std::views::transform([&](std::size_t at) {
                const auto way = (times[at] - times[index]) / half;
                return (1 - way * way) * (times[std::min(at + 1U, piece.last)] - times[at > piece.first ? at - 1U : at]);
            }) | std::ranges::to<std::vector>();
            const auto rough = fitted(window, weights, index, half);
            const auto away = window | std::views::transform([&](std::size_t at) {
                const auto way = (times[at] - times[index]) / half;
                return simd_distance(places[at] - places[index], rough[0] + way * rough[1] + way * way * rough[2]);
            }) | std::ranges::to<std::vector>();
            auto ranked = away;
            const auto held = std::max(static_cast<std::ptrdiff_t>(std::ceil((1 - double{smoothing.trimmed}) * static_cast<double>(ranked.size()))), std::ptrdiff_t{4});
            const auto last = ranked.begin() + std::min(held, std::ssize(ranked)) - 1;
            std::ranges::nth_element(ranked, last);
            std::ranges::transform(weights, away, weights.begin(), [&](double weight, double distance) { return distance <= *last ? weight : 0.0; });
            const auto moved = smoothing.trimmed > 0.0F ? fitted(window, weights, index, half)[0] : rough[0];
            return places[index] + (1 - double{smoothing.returned}) * moved;
        };
        return window.size() > 3U ? averaged() : places[index];
    }

    auto along(const std::vector<Piece>& pieces) const -> std::vector<simd_double2> {
        std::vector<simd_double2> settled_places{places.front()};
        std::ranges::for_each(pieces, [&](const Piece& piece) {
            settled_places.append_range(std::views::iota(piece.first + 1U, piece.last + 1U) | std::views::transform([&](std::size_t index) { return settled(piece, index); }));
        });
        return settled_places;
    }
};

// --- [CURVES]

auto way_from(std::span<const simd_double2> places, std::size_t index, bool ahead, double reach) -> simd_double2 {
    const auto rest = ahead ? places.subspan(index) : places.first(index + 1U);
    const auto away = [&](std::size_t step) { return (ahead ? rest[step] : rest[rest.size() - 1U - step]) - places[index]; };
    const auto steps = std::views::iota(std::size_t{1}, std::max(rest.size(), std::size_t{1}));
    const auto left = std::ranges::find_if(steps, [&](std::size_t step) { return simd_length(away(step)) > 0; });
    const auto near = std::ranges::subrange{left, steps.end()} | std::views::take_while([&](std::size_t step) { return simd_length(away(step)) <= reach; });
    const auto sum = std::ranges::fold_left(near, simd_double2{0, 0}, [&](simd_double2 held, std::size_t step) { return held + away(step); });
    return unit(simd_length(sum) > 0 ? sum : left != steps.end() ? away(*left) : simd_double2{0, 0});
}

auto solved(std::span<const simd_double2> places, std::span<const double> shares, const Ends& ends) -> Cubic {
    const auto start = places.front();
    const auto end = places.back();
    const auto third = simd_distance(start, end) / 3;
    simd_double3 products{0, 0, 0};
    simd_double2 pulls{0, 0};
    std::ranges::for_each(std::views::zip(places, shares), [&](const auto& row) {
        const auto& [place, t] = row;
        const auto s = 1 - t;
        const auto first = 3 * s * s * t * ends.leaving;
        const auto second = 3 * s * t * t * ends.arriving;
        const auto rest = place - (s * s * (s + 3 * t) * start + t * t * (3 * s + t) * end);
        products += simd_double3{simd_dot(first, first), simd_dot(first, second), simd_dot(second, second)};
        pulls += simd_double2{simd_dot(first, rest), simd_dot(second, rest)};
    });
    const auto whole = products.x * products.z - products.y * products.y;
    const auto leaving = (pulls.x * products.z - pulls.y * products.y) / whole;
    const auto arriving = (products.x * pulls.y - products.y * pulls.x) / whole;
    const bool sound = whole > 1e-12 * products.x * products.z && leaving > 1e-3 * third && arriving > 1e-3 * third && leaving < 30 * third && arriving < 30 * third;
    return {.controls = {start, start + (sound ? leaving : third) * ends.leaving, end + (sound ? arriving : third) * ends.arriving, end}};
}

auto nearer(const Cubic& curve, simd_double2 place, double t) -> double {
    constexpr auto step = 1e-4;
    const auto low = std::max(t - step, 0.0);
    const auto high = std::min(t + step, 1.0);
    const auto away = curve.at(t) - place;
    const auto velocity = curve.velocity(t);
    const auto bend = (curve.velocity(high) - curve.velocity(low)) / (high - low);
    const auto slope = simd_length_squared(velocity) + simd_dot(away, bend);
    return slope > 0 ? std::clamp(t - simd_dot(away, velocity) / slope, 0.0, 1.0) : t;
}

auto worst_of(const Cubic& curve, std::span<const simd_double2> places, std::span<const double> shares) -> Worst {
    return std::ranges::fold_left(std::views::indices(places.size()), Worst{.index = 0U, .distance = 0.0}, [&](const Worst& held, std::size_t index) {
        const auto distance = simd_distance(curve.at(shares[index]), places[index]);
        return distance > held.distance ? Worst{.index = index, .distance = distance} : held;
    });
}

auto fit(std::span<const simd_double2> places, const Ends& ends, double tolerance) -> std::vector<Fitted_curve> {
    constexpr auto rounds = 8;
    const auto distances = traveled(places);
    auto shares = distances | std::views::transform([&](double distance) { return distances.back() > 0 ? distance / distances.back() : 0.0; }) | std::ranges::to<std::vector>();
    auto curve = solved(places, shares, ends);
    auto worst = worst_of(curve, places, shares);
    static_cast<void>(std::ranges::find_if(std::views::indices(rounds), [&](int) {
        const bool done = worst.distance <= tolerance || worst.distance > 8 * tolerance;
        const auto moved = std::views::zip(places, shares) | std::views::transform([&](const auto& row) {
            const auto& [place, t] = row;
            return done ? t : nearer(curve, place, t);
        }) | std::ranges::to<std::vector>();
        std::ranges::transform(std::views::indices(moved.size()), shares.begin(), [&](std::size_t index) { return index > 0U ? std::max(moved[index], shares[index - 1U]) : 0.0; });
        shares.back() = 1;
        curve = solved(places, shares, ends);
        worst = worst_of(curve, places, shares);
        return done;
    }));
    const auto split = [&] {
        const auto edge = places.size() / 8U + 1U;
        const auto middle = std::clamp(worst.index, edge, places.size() - 1U - edge);
        const auto ahead = way_from(places, middle, true, 4 * tolerance);
        const auto behind = way_from(places, middle, false, 4 * tolerance);
        const auto across = unit(ahead - behind);
        const auto way = simd_length(across) > 0 ? across : ahead;
        auto made = fit(places.first(middle + 1U), {.leaving = ends.leaving, .arriving = -way}, tolerance);
        made.append_range(fit(places.subspan(middle), {.leaving = way, .arriving = ends.arriving}, tolerance));
        return made;
    };
    return worst.distance <= tolerance || places.size() < 3U ? std::vector{Fitted_curve{.curve = curve, .shares = shares}} : split();
}

auto shares_of_line(std::span<const simd_double2> places) -> std::vector<double> {
    const auto chord = places.back() - places.front();
    const auto squared = simd_length_squared(chord);
    std::vector<double> shares(places.size());
    static_cast<void>(std::ranges::fold_left(std::views::indices(places.size()), 0.0, [&](double held, std::size_t index) {
        shares[index] = std::clamp(simd_dot(places[index] - places.front(), chord) / squared, held, 1.0);
        return shares[index];
    }));
    return shares;
}

auto strays_from_line(std::span<const simd_double2> places) -> double {
    const auto chord = places.back() - places.front();
    const auto squared = simd_length_squared(chord);
    return std::ranges::fold_left(places, 0.0, [&](double held, simd_double2 place) {
        const auto share = squared > 0 ? std::clamp(simd_dot(place - places.front(), chord) / squared, 0.0, 1.0) : 0.0;
        return std::max(held, simd_distance(place, places.front() + share * chord));
    });
}

// --- [REFUSALS]

auto seen(std::span<const packed_float2> points, std::span<const vector_pen_sample> samples, const vector_smoothing& smoothing) -> std::expected<void, scheduling_refusal> {
    constexpr auto widest = double{std::numeric_limits<float>::max()};
    const auto checked = [&](std::size_t index) {
        const auto row = static_cast<std::uint32_t>(index + 1U);
        const auto before = index > 0U && !samples.empty() ? double{samples[index - 1U].time} : 0.0;
        const auto time = samples.empty() ? 0.0 : double{samples[index].time};
        return within("points.x", points[index].x, -widest, widest, row).and_then([&] { return within("points.y", points[index].y, -widest, widest, row); }).and_then([&] {
            return within("samples.time", time, before, widest, row);
        });
    };
    const auto places = std::views::indices(points.size());
    return within("count", points.size(), 1.0, vector_curve_limit)
        .and_then([&] { return within("smoothing.window", smoothing.window, 0.0, samples.empty() ? 0.0 : 10.0); })
        .and_then([&] { return within("smoothing.trimmed", smoothing.trimmed, 0.0, 0.9); })
        .and_then([&] { return within("smoothing.returned", smoothing.returned, 0.0, 1.0); })
        .and_then([&] { return within("smoothing.corner", smoothing.corner, 0.0, std::numbers::pi_v<float>); })
        .and_then([&] { return within("smoothing.tolerance", smoothing.tolerance, std::numeric_limits<float>::min(), widest); })
        .and_then([&] {
            const auto refused = std::ranges::find_if(places, [&](std::size_t index) { return !checked(index); });
            return refused == places.end() ? std::expected<void, scheduling_refusal>{} : checked(*refused);
        });
}

auto fitted(std::span<const packed_float2> points, std::span<const vector_pen_sample> samples, const vector_smoothing& smoothing) -> Path_record {
    const auto places = points | std::views::transform([](packed_float2 point) static { return simd_double(simd_float2(point)); }) | std::ranges::to<std::vector>();
    const auto times = samples | std::views::transform([](const vector_pen_sample& sample) static { return double{sample.time}; }) | std::ranges::to<std::vector>();
    const auto corners = corners_of(places, smoothing);
    const auto settled = smoothing.window > 0.0F ? Averaged_hand{.places = places, .times = times, .smoothing = smoothing}.along(pieces_between(corners, places.size())) : places;
    auto contour = fitted_through({.places = settled, .corners = corners, .tolerance = double{smoothing.tolerance}, .corner = double{smoothing.corner}, .closed = smoothing.closed != 0U});
    const auto placed = std::views::zip_transform(
        [](vector_pen_sample sample, double distance) static {
            sample.distance = static_cast<float>(distance);
            return sample;
        },
        samples,
        contour.distances);
    const auto start = std::bit_cast<std::array<std::uint32_t, 2>>(points.front());
    return {
        .paths =
            {{.verb_count = static_cast<std::uint32_t>(contour.verbs.size()),
                .sample_count = static_cast<std::uint32_t>(samples.size()),
                .seed = mixed_word(mixed_word(start[0]) ^ start[1]),
                .revision = 0U}},
        .verbs = std::move(contour.verbs),
        .points = std::move(contour.points),
        .weights = {},
        .samples = placed | std::ranges::to<std::vector>()
    };
}

}

// --- [CONTOURS]

auto fitted_through(const Passed_places& passed) -> Fitted_contour {
    auto places = passed.places | std::ranges::to<std::vector>();
    places.append_range(std::views::repeat(passed.places.front(), passed.closed && places.size() > 2U ? 1 : 0));
    const std::span all{places};
    const auto pieces = pieces_between(passed.corners, places.size());
    const auto reach = 4 * passed.tolerance;
    auto ends = pieces | std::views::transform([&](const Piece& piece) {
        const auto own = all.subspan(piece.first, piece.last - piece.first + 1U);
        return Ends{.leaving = way_from(own, 0U, true, reach), .arriving = way_from(own, own.size() - 1U, false, reach)};
    }) | std::ranges::to<std::vector>();
    const auto way = unit(ends.front().leaving - ends.back().arriving);
    const bool joined = passed.closed && angle_between(-ends.back().arriving, ends.front().leaving) < passed.corner;
    ends.front().leaving = joined ? way : ends.front().leaving;
    ends.back().arriving = joined ? -way : ends.back().arriving;

    Fitted_contour made{.verbs = {vector_verb_move}, .points = {packed(places.front())}, .distances = {0.0}, .length = 0.0};
    const auto drawn = [&](const Cubic& curve, std::span<const double> shares, bool straight) {
        const auto steps = shares | std::views::adjacent_transform<2>([&](double from, double to) { return curve.length(from, to); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(steps, [&](double step) { made.distances.push_back(made.distances.back() + step); });
        made.verbs.push_back(straight ? vector_verb_line : vector_verb_cubic);
        made.points.append_range(curve.controls | std::views::drop(straight ? 3 : 1) | std::views::transform(packed));
    };
    std::ranges::for_each(std::views::zip(pieces, ends), [&](const auto& row) {
        const auto& [piece, own_ends] = row;
        const auto own = all.subspan(piece.first, piece.last - piece.first + 1U);
        const auto length = traveled(own).back();
        const auto chord = own.back() - own.front();
        const auto line = [&] {
            const Cubic curve{.controls = {own.front(), own.front() + chord / 3, own.back() - chord / 3, own.back()}};
            drawn(curve, simd_length(chord) > 0 ? shares_of_line(own) : std::vector<double>(own.size(), 0.0), true);
        };
        const bool straight = length <= 0 || (strays_from_line(own) <= passed.tolerance && !(joined && pieces.size() == 1U));
        std::ranges::for_each(std::views::repeat(line, straight ? 1 : 0), [](const auto& draw) static { draw(); });
        std::ranges::for_each(straight ? std::vector<Fitted_curve>{} : fit(own, own_ends, passed.tolerance), [&](const Fitted_curve& found) { drawn(found.curve, found.shares, false); });
    });
    made.verbs.append_range(std::views::repeat(vector_verb_close, passed.closed ? 1 : 0));
    made.length = made.distances.back();
    made.distances.resize(passed.places.size());
    return made;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto vector_paths_fit(const packed_float2* points,
    const vector_pen_sample* _Nullable samples,
    std::size_t count,
    const vector_smoothing* smoothing,
    void* _Nullable storage,
    std::size_t size,
    scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    const auto places = graphics::scheduling::listed(points, count);
    const auto held = graphics::scheduling::listed(samples, count);
    return graphics::scheduling::stated(
        [&] { return graphics::vector::seen(places, held, *smoothing).transform([&] { return graphics::vector::fitted(places, held, *smoothing); }); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
