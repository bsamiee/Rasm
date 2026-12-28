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
#include <numeric>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using scheduling::each_row;

// --- [TYPES] ---------------------------------------------------------------------------

enum Lane : std::uint32_t { lane_contour, lane_pressure, lane_waver, lane_bow, lane_altitude, lane_azimuth, lane_roll, lane_frequency, lane_phase };

struct Station {
    std::size_t curve;
    double from;
    double to;
    double length;
    double turn;
};

struct Moment {
    double time;
    double way;
    simd_double2 place;
    bool corner;
};

struct Reached {
    double way;
    simd_double2 place;
};

struct Hold {
    const vector_hand& hand;
    Draws draws;
    double level;
    double started;
};

struct Passed_places {
    std::span<const simd_double2> places;
    std::span<const std::size_t> corners;
    double tolerance;
    double corner;
    bool closed;
};

struct Fitted_contour {
    std::vector<vector_verb> verbs;
    std::vector<packed_float2> points;
    std::vector<double> distances;
    double length;
};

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

auto totals(std::span<const double> values) -> std::vector<double> {
    std::vector<double> sums(values.size() + 1U);
    std::partial_sum(values.begin(), values.end(), std::next(sums.begin()));
    return sums;
}

auto traveled(std::span<const simd_double2> places) -> std::vector<double> {
    return totals(places | std::views::adjacent_transform<2>([](simd_double2 from, simd_double2 to) static { return simd_distance(from, to); }) | std::ranges::to<std::vector>());
}

auto shares_of(std::span<const double> distances) -> std::vector<double> {
    return distances | std::views::transform([&](double distance) { return distances.back() > 0 ? distance / distances.back() : 0.0; }) | std::ranges::to<std::vector>();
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
    auto shares = shares_of(traveled(places));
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

auto strays_from_line(std::span<const simd_double2> places) -> double {
    const auto chord = places.back() - places.front();
    const auto squared = simd_length_squared(chord);
    return std::ranges::fold_left(places, 0.0, [&](double held, simd_double2 place) {
        const auto share = squared > 0 ? std::clamp(simd_dot(place - places.front(), chord) / squared, 0.0, 1.0) : 0.0;
        return std::max(held, simd_distance(place, places.front() + share * chord));
    });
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
        const auto distances = traveled(own);
        const auto chord = own.back() - own.front();
        const Cubic line{.controls = {own.front(), own.front() + chord / 3, own.back() - chord / 3, own.back()}};
        const bool straight = distances.back() <= 0 || (strays_from_line(own) <= passed.tolerance && !(joined && pieces.size() == 1U));
        const auto found = straight ? std::vector{Fitted_curve{.curve = line, .shares = shares_of(distances)}} : fit(own, own_ends, passed.tolerance);
        std::ranges::for_each(found, [&](const Fitted_curve& each) { drawn(each.curve, each.shares, straight); });
    });
    made.verbs.append_range(std::views::repeat(vector_verb_close, passed.closed ? 1 : 0));
    made.length = made.distances.back();
    made.distances.resize(passed.places.size());
    return made;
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

// --- [A_HAND]

auto heading_of(const Cubic& curve, double t) -> simd_double2 {
    constexpr auto step = 1e-3;
    const auto way = curve.velocity(t);
    return unit(simd_length(way) > 0 ? way : curve.at(std::min(t + step, 1.0)) - curve.at(std::max(t - step, 0.0)));
}

// --- [SPEED]

struct Run {
    std::span<const Cubic> curves;
    const vector_hand& hand;
    std::vector<Station> stations;
    std::vector<double> lengths;
    std::vector<double> costs;

    static auto of(std::span<const Cubic> curves, const vector_hand& hand) -> Run {
        auto stations = stationed(curves, double{hand.unit});
        const auto lengths = stations | std::views::transform(&Station::length) | std::ranges::to<std::vector>();
        const auto whole = std::reduce(lengths.begin(), lengths.end());
        const auto straight = double{hand.duration} * std::pow(std::max(whole, shortest) / stated, double{hand.lengthening});
        const auto bent = hand.bending > 0.0F ? slownesses(stations, whole) : std::vector<double>(stations.size(), 0.0);
        const auto spent =
            std::views::zip_transform(
                [&](double length, double slowness) {
                    return std::hypot(straight * (whole > 0 ? length / whole : 1.0 / static_cast<double>(stations.size())), length * slowness / std::max(double{hand.bending}, least_speed));
                },
                lengths,
                bent)
            | std::ranges::to<std::vector>();
        return {.curves = curves, .hand = hand, .stations = std::move(stations), .lengths = totals(lengths), .costs = totals(spent)};
    }

    auto duration() const -> double { return costs.back(); }

    auto at(double share) const -> Reached {
        const auto cost = duration() * way_at(share);
        const auto after = std::clamp(std::ranges::upper_bound(costs, cost) - costs.begin(), std::ptrdiff_t{1}, std::ssize(costs) - 1);
        const auto index = static_cast<std::size_t>(after - 1);
        const auto spent = costs[index + 1U] - costs[index];
        const auto part = spent > 0 ? std::clamp((cost - costs[index]) / spent, 0.0, 1.0) : 0.0;
        const auto& station = stations[index];
        return {.way = std::lerp(lengths[index], lengths[index + 1U], part), .place = curves[station.curve].at(std::lerp(station.from, station.to, part))};
    }

private:
    static constexpr auto stated = 0.1;
    static constexpr auto shortest = 1e-3;
    static constexpr auto least_speed = 1e-6;

    static auto stationed(std::span<const Cubic> curves, double unit) -> std::vector<Station> {
        constexpr auto steps = 24U;
        return std::views::indices(curves.size() * steps) | std::views::transform([&](std::size_t place) {
            const auto index = place / steps;
            const auto step = place % steps;
            const auto& curve = curves[index];
            const auto from = static_cast<double>(step) / steps;
            const auto to = static_cast<double>(step + 1) / steps;
            const auto before = step == 0U && index > 0U ? heading_of(curves[index - 1U], 1) : heading_of(curve, from);
            return Station{.curve = index, .from = from, .to = to, .length = curve.length(from, to) * unit, .turn = angle_between(before, heading_of(curve, to))};
        }) | std::ranges::to<std::vector>();
    }

    static auto slownesses(std::span<const Station> stations, double whole) -> std::vector<double> {
        constexpr std::array<std::array<double, 2>, 2> sights{{{0.622, 3.73}, {0.173, 1.04}}};
        constexpr auto known_radius = 1e-3;
        constexpr auto least_turn = 0.5;
        const auto turns =
            stations | std::views::transform([&](const Station& station) { return std::max(station.turn, whole > 0 ? least_turn * station.length / whole : 0.0); }) | std::ranges::to<std::vector>();
        const auto bends =
            std::views::zip_transform([](const Station& station, double turn) static { return station.length > 0 && turn > 0 ? std::log(turn / station.length * known_radius) : 0.0; }, stations, turns)
            | std::ranges::to<std::vector>();
        std::vector<double> sums(stations.size());
        const auto walked = [&](auto order) {
            std::ranges::for_each(sights, [&](const auto& sight) {
                const auto weight = sight[0] / sight[1];
                static_cast<void>(std::ranges::fold_left(order, weight * bends[*std::ranges::begin(order)], [&](double held, std::size_t index) {
                    const auto half = std::exp(-0.5 * sight[1] * turns[index]);
                    const auto middle = held * half + weight * bends[index] * (1 - half);
                    sums[index] += middle;
                    return middle * half + weight * bends[index] * (1 - half);
                }));
            });
        };
        const auto places = std::views::indices(stations.size());
        walked(places);
        walked(places | std::views::reverse);
        return sums | std::views::transform([](double sum) static { return std::exp(sum); }) | std::ranges::to<std::vector>();
    }

    auto way_at(double share) const -> double {
        constexpr auto fifths = 5U;
        const auto pace = [&](std::size_t index) { return double{std::span{hand.pace}[std::min<std::size_t>(index, fifths)]}; };
        const auto grown = [&](std::size_t index, double part) { return part * (pace(index) + 0.5 * part * (pace(index + 1U) - pace(index))); };
        const auto before = [&](std::size_t count) { return std::ranges::fold_left(std::views::indices(count), 0.0, [&](double sum, std::size_t index) { return sum + grown(index, 1); }); };
        const auto place = share * fifths;
        const auto index = std::min(static_cast<std::size_t>(place), std::size_t{fifths - 1U});
        return (before(index) + grown(index, place - static_cast<double>(index))) / before(fifths);
    }
};

struct Drawn_contour {
    bool closed;
    Hold hold;
    const vector_hand& hand;
    double unit;
    std::vector<Moment> moments;

    static auto of(std::span<const Cubic> curves, bool closed, const Hold& hold) -> Drawn_contour {
        constexpr auto corner = 0.6;
        constexpr auto finest = 0.01;
        const auto runs = std::views::indices(curves.size())
                          | std::views::chunk_by([&](std::size_t before, std::size_t after) { return angle_between(heading_of(curves[before], 1), heading_of(curves[after], 0)) < corner; })
                          | std::views::transform([&](auto run) { return Run::of(curves.subspan(*std::ranges::begin(run), static_cast<std::size_t>(std::ranges::distance(run))), hold.hand); })
                          | std::ranges::to<std::vector>();
        std::vector<Moment> moments{{.time = 0, .way = 0, .place = curves.front().at(0), .corner = false}};
        std::ranges::for_each(std::views::enumerate(runs), [&](const auto& entry) {
            const auto& [index, run] = entry;
            const auto start = moments.back();
            const auto steps = std::max(static_cast<int>(std::ceil(run.duration() / finest)), 1);
            moments.append_range(std::views::iota(1, steps + 1) | std::views::transform([&](int step) {
                const auto share = static_cast<double>(step) / steps;
                const auto reached = run.at(share);
                return Moment{.time = start.time + share * run.duration(), .way = start.way + reached.way, .place = reached.place, .corner = step == steps && index + 1 < std::ssize(runs)};
            }));
        });
        return {.closed = closed, .hold = hold, .hand = hold.hand, .unit = double{hold.hand.unit}, .moments = std::move(moments)};
    }

    auto duration() const -> double { return moments.back().time; }

    auto length() const -> double { return moments.back().way / unit; }

    // --- [STRAYING]

    auto wobble(double time, std::uint32_t axis) const -> double {
        struct Band {
            double low;
            double high;
            double share;
        };

        constexpr std::array<Band, 4> bands{
            {{.low = 2, .high = 4, .share = 0.876}, {.low = 4, .high = 8, .share = 0.365}, {.low = 8, .high = 12, .share = 0.292}, {.low = 12, .high = 20, .share = 0.146}}
        };
        constexpr std::uint32_t waves = 4;
        return std::ranges::fold_left(std::views::indices(waves * static_cast<std::uint32_t>(bands.size())), 0.0, [&](double sum, std::uint32_t wave) {
            const auto& band = bands[wave / waves];
            const auto index = 2U * wave + axis;
            const auto frequency = std::lerp(band.low, band.high, hold.draws.unit(index, lane_frequency));
            return sum + band.share * std::sqrt(2.0 / waves) * std::sin(2 * std::numbers::pi * (frequency * time + hold.draws.unit(index, lane_phase)));
        });
    }

    auto strayed() const -> std::vector<simd_double2> {
        const auto places = moments | std::views::transform(&Moment::place) | std::ranges::to<std::vector>();
        const auto shaken = [&](double time) { return double{hand.wobble} / unit * simd_double2{wobble(time, 0U), wobble(time, 1U)}; };
        const auto apart = closed ? shaken(duration()) - shaken(0) : simd_double2{0, 0};
        auto runs = std::views::enumerate(moments) | std::views::chunk_by([](const auto&, const auto& after) static { return !std::get<1>(after).corner; });
        auto made = places;
        std::ranges::for_each(std::views::enumerate(runs), [&](const auto& entry) {
            const auto& [number, run] = entry;
            const auto low = static_cast<std::size_t>(std::get<0>(*std::ranges::begin(run)));
            const auto high = std::min(low + static_cast<std::size_t>(std::ranges::distance(run)), places.size() - 1U);
            const auto chord = places[high] - places[low];
            const auto length = (moments[high].way - moments[low].way) / unit;
            const auto side = hold.draws.unit(static_cast<std::uint32_t>(number), lane_bow) < 0.5 ? -1.0 : 1.0;
            const auto height = length > 0 ? side * double{hand.bow} * simd_length(chord) * simd_length(chord) / length : 0.0;
            const auto across = height * graphics::vector::unit(simd_double2{-chord.y, chord.x});
            std::ranges::for_each(std::views::iota(low + 1U, std::max(low + 1U, high)), [&](std::size_t index) {
                const auto share = (moments[index].way - moments[low].way) / (length * unit);
                made[index] += 4 * share * (1 - share) * across;
            });
        });
        std::ranges::transform(made, moments, made.begin(), [&](simd_double2 at, const Moment& moment) { return at + shaken(moment.time) - moment.time / duration() * apart; });
        return made;
    }

    // --- [SAMPLES]

    auto sample(const Moment& moment, simd_double2 at) const -> vector_pen_sample {
        constexpr auto rising = 2.63;
        constexpr auto swaying = 0.5;
        const auto left = duration() - moment.time;
        const auto settled = hand.settling > 0.0F ? std::min(moment.time / double{hand.settling}, 1.0) : 1.0;
        const auto landed = 1 - (1 - double{hand.landing}) * std::pow(1 - settled, rising);
        const auto lifted = hand.release > 0.0F && left < double{hand.release} ? std::lerp(double{hand.lifting}, 1.0, left / double{hand.release}) : 1.0;
        const auto now = hold.started + moment.time;
        const auto waver = hand.memory > 0.0F ? 1 + double{hand.wavering} * hold.draws.drift(now * 0.75 / double{hand.memory}, lane_waver) : 1.0;
        const auto swayed = [&](Lane lane, float spread) { return double{spread} * hold.draws.drift(now / swaying, lane); };
        return {
            .distance = static_cast<float>(moment.way / unit),
            .pressure = static_cast<float>(std::clamp(hold.level * landed * lifted * waver, 0.0, 1.0)),
            .altitude = static_cast<float>(std::clamp(double{hand.altitude} + swayed(lane_altitude, hand.sway), 0.0, 0.5 * std::numbers::pi)),
            .azimuth = static_cast<float>(std::remainder(double{hand.azimuth} + double{hand.azimuth_drift} * at.x * unit + swayed(lane_azimuth, hand.sway), 2 * std::numbers::pi)),
            .roll = static_cast<float>(std::remainder(double{hand.roll} + swayed(lane_roll, hand.twist), 2 * std::numbers::pi)),
            .time = static_cast<float>(now),
            .values = {0, 0, 0, 0}
        };
    }
};

// --- [PATHS]

struct Written_path {
    Path_record made;
    double distance;
    double time;
};

auto redrawn(Written_path held, const Drawn_contour& contour) -> Written_path {
    const auto& moments = contour.moments;
    const auto places = contour.strayed();
    const auto corners = std::views::indices(moments.size()) | std::views::filter([&](std::size_t index) { return moments[index].corner; }) | std::ranges::to<std::vector>();
    const auto& hand = contour.hand;
    const bool strays = hand.bow > 0.0F || hand.wobble > 0.0F;
    constexpr auto followed = 0.1;
    const auto length = contour.length();
    const auto tolerance = std::max({followed * double{hand.wobble} / contour.unit, followed * double{hand.bow} * length, 1e-6 * length, double{std::numeric_limits<float>::min()}});
    const auto ringed = std::span{places}.first(places.size() - (contour.closed && places.size() > 3U ? 1U : 0U));
    auto fitted = strays ? fitted_through({.places = ringed, .corners = corners, .tolerance = tolerance, .corner = 0.5, .closed = contour.closed}) : Fitted_contour{};
    fitted.distances.append_range(std::views::repeat(fitted.length, strays && ringed.size() < places.size() ? 1 : 0));
    held.made.samples.append_range(std::views::indices(moments.size()) | std::views::transform([&](std::size_t index) {
        auto sample = contour.sample(moments[index], places[index]);
        sample.distance = static_cast<float>(held.distance + (strays ? fitted.distances[index] : double{sample.distance}));
        return sample;
    }));
    held.made.verbs.append_range(fitted.verbs);
    held.made.points.append_range(fitted.points);
    return {.made = std::move(held.made), .distance = held.distance + (strays ? fitted.length : length), .time = held.time + contour.duration()};
}

auto drawn_by_hand(const vector_paths& paths, const vector_hand& hand) -> Path_record {
    const auto needs = vector_paths_outline(paths, nullptr, nullptr, nullptr);
    std::vector<vector_curve> curves(needs.curve_count);
    std::vector<vector_contour> contours(needs.contour_count);
    std::vector<std::uint32_t> before(paths.path_count + 1U);
    vector_paths_outline(paths, curves.data(), contours.data(), before.data());
    const bool strays = hand.bow > 0.0F || hand.wobble > 0.0F;
    Path_record made{};
    std::ranges::for_each(std::views::enumerate(scheduling::listed(paths.paths, paths.path_count)), [&](const auto& entry) {
        const auto& [index, path] = entry;
        const auto place = static_cast<std::size_t>(index);
        const Draws draws{.seed = path.seed ^ mixed_word(hand.seed)};
        const auto level = double{hand.pressure} * std::max(1 + double{hand.pressure_spread} * draws.normal(0U, lane_pressure), 0.1);
        const auto verbs = made.verbs.size();
        const auto samples = made.samples.size();
        const auto own = std::span{contours}.subspan(before[place], before[place + 1U] - before[place]);
        auto written = std::ranges::fold_left(std::views::enumerate(own), Written_path{.made = std::move(made), .distance = 0, .time = 0}, [&](Written_path held, const auto& row) {
            const auto& [number, contour] = row;
            const Hold hold{.hand = hand, .draws = {.seed = draws.word(static_cast<std::uint32_t>(number), lane_contour)}, .level = level, .started = held.time};
            const auto drawn = std::span{curves}.subspan(contour.first_curve, contour.curve_count) | std::views::transform(Cubic::of) | std::ranges::to<std::vector>();
            return redrawn(std::move(held), Drawn_contour::of(drawn, contour.closed != 0U, hold));
        });
        made = std::move(written.made);
        const auto drawn = strays ? static_cast<std::uint32_t>(made.verbs.size() - verbs) : path.verb_count;
        made.paths.push_back({.verb_count = drawn, .sample_count = static_cast<std::uint32_t>(made.samples.size() - samples), .seed = path.seed, .revision = path.revision});
    });
    const auto kept = [&](Path_record record) {
        record.verbs.assign_range(scheduling::listed(paths.verbs, paths.verb_count));
        record.points.assign_range(std::views::counted(paths.points, static_cast<std::ptrdiff_t>(paths.point_count)));
        record.weights.assign_range(scheduling::listed(paths.weights, paths.weight_count));
        return record;
    };
    return strays ? std::move(made) : kept(std::move(made));
}

// --- [REFUSALS]

auto seen(std::span<const packed_float2> points, std::span<const vector_pen_sample> samples, const vector_smoothing& smoothing) -> std::expected<void, scheduling_refusal> {
    constexpr auto widest = std::numeric_limits<float>::max();
    const std::array limits{
        Limit{"count", points.size(), 1, vector_curve_limit},
        Limit{"smoothing.window", smoothing.window, 0, samples.empty() ? 0 : 10},
        Limit{"smoothing.trimmed", smoothing.trimmed, 0, 0.9F},
        Limit{"smoothing.returned", smoothing.returned, 0, 1},
        Limit{"smoothing.corner", smoothing.corner, 0, std::numbers::pi_v<float>},
        Limit{"smoothing.tolerance", smoothing.tolerance, std::numeric_limits<float>::min(), widest}
    };
    return limited(limits).and_then([&] {
        return each_row(points, [&](packed_float2 point, std::uint32_t row) {
            const auto before = row > 1U && !samples.empty() ? samples[row - 2U].time : 0.0F;
            const auto time = samples.empty() ? 0.0F : samples[row - 1U].time;
            return limited(std::array{Limit{"points.x", point.x, -widest, widest}, Limit{"points.y", point.y, -widest, widest}, Limit{"samples.time", time, before, widest}}, row);
        });
    });
}

auto drawable(const vector_paths& paths, const vector_hand& hand) -> std::expected<void, scheduling_refusal> {
    constexpr auto widest = std::numeric_limits<float>::max();
    constexpr auto least = std::numeric_limits<float>::min();
    constexpr auto half_turn = std::numbers::pi_v<float>;
    const std::array limits{
        Limit{"hand.unit", hand.unit, least, widest},
        Limit{"hand.duration", hand.duration, least, 600},
        Limit{"hand.lengthening", hand.lengthening, 0, 1},
        Limit{"hand.bending", hand.bending, 0, 10},
        Limit{"hand.pace", std::ranges::min(hand.pace), 0.01F, 1},
        Limit{"hand.pressure", hand.pressure, 0, 1},
        Limit{"hand.pressure_spread", hand.pressure_spread, 0, 1},
        Limit{"hand.landing", hand.landing, 0, 1},
        Limit{"hand.settling", hand.settling, 0, 10},
        Limit{"hand.lifting", hand.lifting, 0, 1},
        Limit{"hand.release", hand.release, 0, 10},
        Limit{"hand.wavering", hand.wavering, 0, 1},
        Limit{"hand.memory", hand.memory, 0, 10},
        Limit{"hand.bow", hand.bow, 0, 0.5},
        Limit{"hand.wobble", hand.wobble, 0, 0.1F},
        Limit{"hand.altitude", hand.altitude, 0, 0.5F * half_turn},
        Limit{"hand.azimuth", hand.azimuth, -half_turn, half_turn},
        Limit{"hand.azimuth_drift", hand.azimuth_drift, -100, 100},
        Limit{"hand.sway", hand.sway, 0, 1},
        Limit{"hand.roll", hand.roll, -half_turn, half_turn},
        Limit{"hand.twist", hand.twist, 0, half_turn},
        Limit{"paths.verbs", vector_paths_outline(paths, nullptr, nullptr, nullptr).curve_count, paths.verb_count > 0U ? 1 : 0, vector_curve_limit}
    };
    return limited(limits);
}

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
    const auto places = std::views::counted(points, static_cast<std::ptrdiff_t>(count));
    const auto held = graphics::scheduling::listed(samples, count);
    return graphics::scheduling::stated(
        [&] { return graphics::vector::seen(places, held, *smoothing).transform([&] { return graphics::vector::fitted(places, held, *smoothing); }); }, storage, size, refusal);
}

extern "C" auto vector_paths_draw_by_hand(const vector_paths* paths, const vector_hand* hand, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::vector::drawable(*paths, *hand).transform([&] { return graphics::vector::drawn_by_hand(*paths, *hand); }); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
