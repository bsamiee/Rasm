#include <algorithm>
#include <array>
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
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/scheduling/limits.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"
#include "paths.h"
#include "paths.hpp"

#pragma clang assume_nonnull begin

namespace graphics::vector {

namespace {

using data::outcomes::borrowed;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::within;
using scheduling::within_limits;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Lane : std::uint8_t { contour, pressure, waver, bow, altitude, azimuth, roll, frequency, phase };

struct Arm {
    simd_double2 heading;
    double stray;
};

struct Corner {
    double turn;
    double stray;
    double reach;
};

struct Ends {
    simd_double2 leaving;
    simd_double2 arriving;
};

struct Placed {
    std::size_t before;
    double part;
};

template <std::size_t Unknowns, typename Value = double>
struct Least_squares {
    std::array<std::array<double, Unknowns>, Unknowns> products{};
    std::array<Value, Unknowns> pulls{};

    auto add(const std::array<double, Unknowns>& row, const Value& value, double weight = 1) -> void {
        std::ranges::for_each(std::views::indices(Unknowns), [&](std::size_t one) {
            pulls[one] += weight * row[one] * value;
            std::ranges::for_each(std::views::indices(Unknowns), [&](std::size_t other) { products[one][other] += weight * row[one] * row[other]; });
        });
    }

    auto solved() const -> std::array<Value, Unknowns> {
        constexpr auto independent = 1e-12;
        auto [left, made] = *this;
        std::ranges::for_each(std::views::indices(Unknowns * Unknowns), [&](std::size_t step) {
            const auto pivot = step / Unknowns;
            const auto row = (pivot + step % Unknowns) % Unknowns;
            const auto scale = left[pivot][pivot] > independent * products[pivot][pivot] ? 1 / left[pivot][pivot] : 0.0;
            const auto share = row == pivot ? 1 - scale : left[row][pivot];
            made[row] -= share * made[pivot];
            std::ranges::transform(left[row], left[pivot], left[row].begin(), [share](double held, double taken) { return held - share * taken; });
        });
        return made;
    }
};

struct Fitted_curve {
    Cubic curve;
    std::vector<double> shares;
    std::size_t farthest;
    double stray;
    bool straight;

    static auto of(const Cubic& curve, std::span<const simd_double2> places, std::vector<double> shares, bool straight = false) -> Fitted_curve {
        const auto strays = std::views::zip_transform([&](simd_double2 place, double t) { return simd_distance(curve.at(t), place); }, places, shares) | std::ranges::to<std::vector>();
        const auto farthest = std::ranges::max_element(strays);
        return {.curve = curve, .shares = std::move(shares), .farthest = static_cast<std::size_t>(farthest - strays.begin()), .stray = *farthest, .straight = straight};
    }
};

struct Fitted_contour {
    std::vector<Fitted_curve> curves;
    std::vector<simd_double2> places;
    std::vector<double> distances;
    bool closed;

    auto draw(Path_record& made) const -> void {
        made.verbs.push_back(vector_verb_move);
        made.points.push_back(packed(places.front()));
        std::ranges::for_each(curves, [&](const Fitted_curve& drawn) {
            made.verbs.push_back(drawn.straight ? vector_verb_line : vector_verb_cubic);
            made.points.append_range(drawn.curve.controls | std::views::drop(drawn.straight ? 3 : 1) | std::views::transform(packed));
        });
        made.verbs.append_range(std::views::repeat(vector_verb_close, closed ? 1 : 0));
    }
};

struct Moment {
    double time;
    double distance;
    simd_double2 place;
};

struct Seen_stroke {
    vector_hand hand;
    double length;
    double lasting;
    double usual;
    double bends;
    double across;
    bool turns;
    bool straight;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto share_of(double part, double whole) -> double { return whole > 0 ? std::clamp(part / whole, 0.0, 1.0) : 1.0; }

auto angle_between(simd_double2 one, simd_double2 other) -> double { return std::abs(std::atan2(one.x * other.y - one.y * other.x, simd_dot(one, other))); }

auto placed_in(std::span<const double> rising, double value) -> Placed {
    const auto after = std::clamp(std::ranges::upper_bound(rising, value) - rising.begin(), std::ptrdiff_t{1}, std::ssize(rising) - 1);
    const auto before = static_cast<std::size_t>(after - 1);
    return {.before = before, .part = share_of(value - rising[before], rising[before + 1U] - rising[before])};
}

auto mean(std::span<const double> values) -> double { return values.empty() ? 0 : std::reduce(values.begin(), values.end()) / static_cast<double>(values.size()); }

auto deviation(std::span<const double> values) -> double {
    return std::sqrt(mean(values | std::views::transform([middle = mean(values)](double value) { return (value - middle) * (value - middle); }) | std::ranges::to<std::vector>()));
}

auto between(std::span<const double> values, const Placed& at) -> double { return std::lerp(values[at.before], values[at.before + 1U], at.part); }

auto steps_of(std::span<const simd_double2> places) -> std::vector<double> {
    return places | std::views::adjacent_transform<2>([](simd_double2 from, simd_double2 to) static { return simd_distance(from, to); }) | std::ranges::to<std::vector>();
}

auto median(std::vector<double> values) -> double {
    const auto middle = values.begin() + std::ssize(values) / 2;
    std::ranges::nth_element(values, middle);
    return *middle;
}

// --- [CORNERS]

auto arm(std::ranges::view auto run, double reach) -> Arm {
    auto away = run
                | std::views::transform([corner = *std::ranges::begin(run)](simd_double2 at) { return at - corner; })
                | std::views::drop_while([](simd_double2 at) static { return simd_length_squared(at) <= 0; });
    const auto first = std::ranges::begin(away);
    const auto last = std::ranges::end(away);
    const auto farthest = first != last ? std::max(reach, simd_length(*first)) : reach;
    const auto near = std::ranges::subrange{first, last} | std::views::take_while([farthest](simd_double2 at) { return simd_length(at) <= farthest; });
    const auto heading = unit(std::ranges::fold_left(near, simd_double2{0, 0}, std::plus{}));
    const auto strayed = std::ranges::fold_left(near, simd_double2{0, 0}, [heading](simd_double2 sum, simd_double2 at) {
        const auto beside = heading.x * at.y - heading.y * at.x;
        return sum + simd_double2{beside * beside, 1};
    });
    return {.heading = heading, .stray = strayed.y > 0 ? std::sqrt(strayed.x / strayed.y) : 0};
}

auto corners_of(std::span<const simd_double2> places, const vector_smoothing& smoothing) -> std::vector<std::size_t> {
    constexpr auto straight = 0.1;
    constexpr auto lasting = 0.75;
    const auto steps = steps_of(places);
    const auto distances = totals(steps);
    const auto least = std::max(8 * double{smoothing.tolerance}, steps.empty() ? 0.0 : 4 * median(steps));
    const auto turned = [&](std::size_t index, double reach) {
        const auto before = arm(places | std::views::take(index + 1U) | std::views::reverse, reach);
        const auto after = arm(places | std::views::drop(index), reach);
        return Corner{.turn = angle_between(-before.heading, after.heading), .stray = before.stray + after.stray, .reach = 2 * reach};
    };
    const auto corners = std::views::indices(places.size()) | std::views::transform([&](std::size_t index) {
        const auto room = std::min(distances[index], distances.back() - distances[index]);
        auto reaches = std::views::iota(0) | std::views::transform([&](int power) { return std::ldexp(least, power); }) | std::views::take_while([&](double reach) { return reach <= 2 * room; });
        const auto found = std::ranges::find_if(reaches, [&](double reach) { return turned(index, 0.5 * reach).stray <= straight * 0.5 * reach; });
        const auto measured = [&](double reach) {
            const auto near = turned(index, 0.5 * reach);
            const auto far = turned(index, std::min(reach, room));
            return far.turn >= double{smoothing.corner} && near.turn >= lasting * far.turn ? near : Corner{};
        };
        return found != std::ranges::end(reaches) ? measured(*found) : Corner{};
    }) | std::ranges::to<std::vector>();
    std::vector<std::size_t> bounds{0U};
    bounds.append_range(std::views::indices(places.size())
                        | std::views::filter([&](std::size_t index) { return corners[index].turn > 0; })
                        | std::views::chunk_by([&](std::size_t before, std::size_t after) { return distances[after] - distances[before] < 0.5 * corners[before].reach; })
                        | std::views::transform([&](auto near) { return *std::ranges::max_element(near, {}, [&](std::size_t index) { return corners[index].turn; }); }));
    bounds.push_back(places.size() - 1U);
    return bounds;
}

// --- [SMOOTHING]

auto smoothed(std::span<const simd_double2> places, std::span<const double> times, std::span<const std::size_t> bounds, const vector_smoothing& smoothing) -> std::vector<simd_double2> {
    constexpr std::ptrdiff_t fewest = 4;
    return std::views::indices(places.size()) | std::views::transform([&](std::size_t index) -> simd_double2 {
        const auto first = *std::ranges::prev(std::ranges::upper_bound(bounds, index));
        const auto last = *std::ranges::lower_bound(bounds, index);
        const auto half = std::min({0.5 * double{smoothing.window}, times[index] - times[first], times[last] - times[index]});
        const auto own = times.subspan(first, last - first + 1U);
        const auto low = first + static_cast<std::size_t>(std::ranges::upper_bound(own, times[index] - half) - own.begin());
        const auto high = first + static_cast<std::size_t>(std::ranges::lower_bound(own, times[index] + half) - own.begin());
        const auto window = std::views::iota(low, std::max(low, high));
        const auto powers = [&](std::size_t at) {
            const auto time = (times[at] - times[index]) / half;
            return std::array{1.0, time, time * time};
        };
        const auto parabola = [&](std::span<const double> weights) {
            Least_squares<3, simd_double2> sums{};
            std::ranges::for_each(std::views::zip(window, weights), [&](const auto& row) { sums.add(powers(std::get<0>(row)), places[std::get<0>(row)] - places[index], std::get<1>(row)); });
            return sums.solved();
        };
        const auto averaged = [&]() -> simd_double2 {
            auto weights = window
                           | std::views::transform([&](std::size_t at) { return (1 - powers(at)[2]) * (times[std::min(at + 1U, last)] - times[std::max(at, first + 1U) - 1U]); })
                           | std::ranges::to<std::vector>();
            const auto rough = parabola(weights);
            const auto strays = window | std::views::transform([&](std::size_t at) {
                const auto [one, time, squared] = powers(at);
                return simd_distance(places[at] - places[index], one * rough[0] + time * rough[1] + squared * rough[2]);
            }) | std::ranges::to<std::vector>();
            auto ranked = strays;
            const auto kept = static_cast<std::ptrdiff_t>(std::ceil((1 - double{smoothing.trimmed}) * static_cast<double>(ranked.size())));
            const auto farthest = ranked.begin() + std::clamp(kept, fewest, std::ssize(ranked)) - 1;
            std::ranges::nth_element(ranked, farthest);
            std::ranges::transform(weights, strays, weights.begin(), [&](double weight, double stray) { return stray <= *farthest ? weight : 0.0; });
            return places[index] + (1 - double{smoothing.returned}) * parabola(weights)[0];
        };
        return std::ssize(window) >= fewest ? averaged() : places[index];
    }) | std::ranges::to<std::vector>();
}

// --- [CURVES]

auto projected(const Cubic& curve, std::span<const simd_double2> places, std::span<const double> shares) -> std::vector<double> {
    auto made = std::views::zip_transform(
                    [&](simd_double2 place, double t) {
                        const auto velocity = curve.velocity(t);
                        const auto squared = simd_length_squared(velocity);
                        return squared > 0 ? std::clamp(t - simd_dot(curve.at(t) - place, velocity) / squared, 0.0, 1.0) : t;
                    },
                    places,
                    shares)
                | std::ranges::to<std::vector>();
    made.front() = 0;
    made.back() = 1;
    std::inclusive_scan(made.begin(), made.end(), made.begin(), [](double held, double next) static { return std::max(held, next); });
    return made;
}

auto line_through(std::span<const simd_double2> places) -> Fitted_curve {
    const auto third = (places.back() - places.front()) / 3;
    const Cubic line{.controls = {places.front(), places.front() + third, places.back() - third, places.back()}};
    return Fitted_curve::of(line, places, projected(line, places, std::vector<double>(places.size(), 0.0)), true);
}

auto cubic_through(std::span<const simd_double2> places, std::span<const double> shares, const Ends& ends) -> Cubic {
    const auto start = places.front();
    const auto end = places.back();
    const auto third = simd_distance(start, end) / 3;
    const Cubic bare{.controls = {start, start, end, end}};
    Least_squares<2> sums{};
    std::ranges::for_each(std::views::zip(places, shares), [&](const auto& row) {
        const auto& [place, t] = row;
        const auto leaving = 3 * t * (1 - t) * (1 - t) * ends.leaving;
        const auto arriving = 3 * t * t * (1 - t) * ends.arriving;
        const auto rest = place - bare.at(t);
        sums.add({leaving.x, arriving.x}, rest.x);
        sums.add({leaving.y, arriving.y}, rest.y);
    });
    const auto [leaving, arriving] = sums.solved();
    const bool sound = std::min(leaving, arriving) > 1e-3 * third && std::max(leaving, arriving) < 30 * third;
    return {.controls = {start, start + (sound ? leaving : third) * ends.leaving, end + (sound ? arriving : third) * ends.arriving, end}};
}

auto curves_through(std::span<const simd_double2> places, const Ends& ends, double tolerance) -> std::vector<Fitted_curve> {
    constexpr auto rounds = 8;
    const auto drawn = [&](std::vector<double> shares) {
        const auto curve = cubic_through(places, shares, ends);
        return Fitted_curve::of(curve, places, std::move(shares));
    };
    const auto distances = totals(steps_of(places));
    const auto stated = distances | std::views::transform([&](double distance) { return share_of(distance, distances.back()); }) | std::ranges::to<std::vector>();
    const auto best = std::ranges::fold_left(std::views::indices(rounds), drawn(stated), [&](Fitted_curve held, int) {
        return held.stray > tolerance && held.stray <= 8 * tolerance ? drawn(projected(held.curve, places, held.shares)) : std::move(held);
    });
    const auto split = [&] {
        const auto edge = places.size() / 8U + 1U;
        const auto middle = std::clamp(best.farthest, edge, places.size() - 1U - edge);
        const auto ahead = arm(places | std::views::drop(middle), 4 * tolerance).heading;
        const auto across = unit(ahead - arm(places | std::views::take(middle + 1U) | std::views::reverse, 4 * tolerance).heading);
        const auto heading = simd_length(across) > 0 ? across : ahead;
        auto made = curves_through(places.first(middle + 1U), {.leaving = ends.leaving, .arriving = -heading}, tolerance);
        made.append_range(curves_through(places.subspan(middle), {.leaving = heading, .arriving = ends.arriving}, tolerance));
        return made;
    };
    return best.stray <= tolerance || places.size() < 3U ? std::vector{best} : split();
}

auto contour_through(std::span<const simd_double2> places, std::span<const std::size_t> bounds, const vector_smoothing& smoothing) -> Fitted_contour {
    const auto tolerance = double{smoothing.tolerance};
    const bool closed = smoothing.closed != 0U;
    const auto pieces = bounds | std::views::adjacent_transform<2>([&](std::size_t first, std::size_t last) { return places.subspan(first, last - first + 1U); }) | std::ranges::to<std::vector>();
    auto ends = pieces | std::views::transform([&](std::span<const simd_double2> own) {
        return Ends{.leaving = arm(own, 4 * tolerance).heading, .arriving = arm(own | std::views::reverse, 4 * tolerance).heading};
    }) | std::ranges::to<std::vector>();
    const auto seam = unit(ends.front().leaving - ends.back().arriving);
    const bool joined = closed && angle_between(-ends.back().arriving, ends.front().leaving) < double{smoothing.corner};
    ends.front().leaving = joined ? seam : ends.front().leaving;
    ends.back().arriving = joined ? -seam : ends.back().arriving;

    Fitted_contour made{.curves = {}, .places = {places.front()}, .distances = {0.0}, .closed = closed};
    std::ranges::for_each(std::views::zip(pieces, ends), [&](const auto& row) {
        const auto& [own, leaning] = row;
        const auto line = line_through(own);
        const bool straight = line.stray <= tolerance && !(joined && pieces.size() == 1U);
        made.curves.append_range(straight ? std::vector{line} : curves_through(own, leaning, tolerance));
    });
    std::ranges::for_each(made.curves, [&](const Fitted_curve& drawn) {
        std::ranges::for_each(drawn.shares | std::views::adjacent<2>, [&](const auto& step) {
            const auto [from, to] = step;
            made.places.push_back(drawn.curve.at(to));
            made.distances.push_back(made.distances.back() + drawn.curve.length(from, to));
        });
    });
    return made;
}

auto contour_of(std::span<const vector_pen_sample> hand, const vector_smoothing& smoothing) -> Fitted_contour {
    const auto seen = hand | std::views::transform([](const vector_pen_sample& sample) static { return wide(sample.place); }) | std::ranges::to<std::vector>();
    const auto times = hand | std::views::transform([](const vector_pen_sample& sample) static { return double{sample.time}; }) | std::ranges::to<std::vector>();
    auto bounds = corners_of(seen, smoothing);
    auto places = smoothed(seen, times, bounds, smoothing);
    places.append_range(std::views::repeat(places.front(), smoothing.closed != 0U && places.size() > 2U ? 1 : 0));
    bounds.back() = places.size() - 1U;
    return contour_through(places, bounds, smoothing);
}

auto fitted(std::span<const vector_pen_sample> hand, const vector_smoothing& smoothing) -> Path_record {
    const auto contour = contour_of(hand, smoothing);
    Path_record made{};
    contour.draw(made);
    made.samples.append_range(std::views::zip_transform(
        [](vector_pen_sample sample, simd_double2 place, double distance) static {
            sample.place = packed(place);
            sample.distance = static_cast<float>(distance);
            return sample;
        },
        hand,
        contour.places,
        contour.distances));
    made.paths.push_back({.verb_count = static_cast<std::uint32_t>(made.verbs.size()), .sample_count = static_cast<std::uint32_t>(made.samples.size()), .seed = seed_at(hand.front().place)});
    return made;
}

// --- [PACE]

auto heading_of(const Cubic& curve, double t) -> simd_double2 {
    constexpr auto step = 1e-3;
    const auto velocity = curve.velocity(t);
    return unit(simd_length(velocity) > 0 ? velocity : curve.at(std::min(t + step, 1.0)) - curve.at(std::max(t - step, 0.0)));
}

auto stretches_of(std::span<const Cubic> curves) -> std::vector<std::span<const Cubic>> {
    constexpr auto corner = 0.6;
    return curves
           | std::views::chunk_by([](const Cubic& before, const Cubic& after) static { return angle_between(heading_of(before, 1), heading_of(after, 0)) < corner; })
           | std::views::transform([](auto run) static { return std::span<const Cubic>{run}; })
           | std::ranges::to<std::vector>();
}

auto slowness_of(std::span<const double> lengths, std::span<const double> turns) -> std::vector<double> {
    constexpr std::array<std::array<double, 2>, 2> sight{{{0.622, 3.73}, {0.173, 1.04}}};
    constexpr auto known_radius = 1e-3;
    const auto bends = std::views::zip_transform([](double length, double turn) static { return length > 0 && turn > 0 ? std::log(turn / length * known_radius) : 0.0; }, lengths, turns)
                       | std::ranges::to<std::vector>();
    std::vector<double> sums(bends.size());
    const auto looked = [&](auto order) {
        std::ranges::for_each(sight, [&](const std::array<double, 2>& seen) {
            std::ranges::for_each(order, [&, held = bends[*std::ranges::begin(order)]](std::size_t index) mutable {
                const auto kept = std::exp(-0.5 * seen[1] * turns[index]);
                const auto middle = std::lerp(bends[index], held, kept);
                sums[index] += seen[0] / seen[1] * middle;
                held = std::lerp(bends[index], middle, kept);
            });
        });
    };
    const auto places = std::views::indices(bends.size());
    looked(places);
    looked(places | std::views::reverse);
    return sums | std::views::transform([](double sum) static { return std::exp(sum); }) | std::ranges::to<std::vector>();
}

struct Stretch {
    std::span<const Cubic> curves;
    std::vector<double> distances;
    std::vector<double> times;

    static auto of(std::span<const Cubic> curves, const vector_hand& hand) -> Stretch {
        constexpr auto stated = 0.1;
        constexpr auto shortest = 1e-3;
        constexpr auto least_turn = 0.5;
        constexpr auto least_speed = 1e-6;
        const auto count = curves.size() * steps;
        const auto lengths = std::views::indices(count)
                             | std::views::transform([&](std::size_t step) { return curves[step / steps].length(share(step), share(step) + 1.0 / steps) * double{hand.unit}; })
                             | std::ranges::to<std::vector>();
        const auto whole = std::reduce(lengths.begin(), lengths.end());
        const auto turns = std::views::indices(count) | std::views::transform([&](std::size_t step) {
            const auto& curve = curves[step / steps];
            const auto before = step % steps == 0U && step > 0U ? heading_of(curves[step / steps - 1U], 1) : heading_of(curve, share(step));
            return std::max(angle_between(before, heading_of(curve, share(step) + 1.0 / steps)), whole > 0 ? least_turn * lengths[step] / whole : 0.0);
        }) | std::ranges::to<std::vector>();
        const auto straight = double{hand.duration} * std::pow(std::max(whole, shortest) / stated, double{hand.lengthening});
        const auto slowness = hand.bending > 0.0F ? slowness_of(lengths, turns) : std::vector<double>(count, 0.0);
        const auto times = std::views::zip_transform(
                               [&](double length, double slow) {
                                   return std::hypot(straight * (whole > 0 ? length / whole : 1.0 / static_cast<double>(count)), length * slow / std::max(double{hand.bending}, least_speed));
                               },
                               lengths,
                               slowness)
                           | std::ranges::to<std::vector>();
        return {.curves = curves, .distances = totals(lengths), .times = totals(times)};
    }

    auto moments(const vector_hand& hand, double bow) const -> std::vector<Moment> {
        constexpr auto longest = 0.01;
        constexpr auto fifths = 5U;
        const std::span pace{hand.pace};
        const auto count = fifths * std::max(static_cast<std::size_t>(std::ceil(times.back() / (longest * fifths))), std::size_t{1});
        const auto passed = totals(std::views::indices(count + 1U) | std::views::transform([&](std::size_t step) {
            const auto fifth = std::min(step * fifths / count, std::size_t{fifths - 1U});
            return std::lerp(double{pace[fifth]}, double{pace[fifth + 1U]}, static_cast<double>(step * fifths) / static_cast<double>(count) - static_cast<double>(fifth));
        }) | std::views::adjacent_transform<2>([](double from, double to) static {
            return std::midpoint(from, to);
        }) | std::ranges::to<std::vector>());
        const auto chord = curves.back().at(1) - curves.front().at(0);
        const auto arch = distances.back() > 0 ? bow * simd_length(chord) * double{hand.unit} / distances.back() * simd_double2{-chord.y, chord.x} : simd_double2{0, 0};
        return std::views::indices(count + 1U) | std::views::transform([&](std::size_t step) {
            const auto at = placed_in(times, times.back() * passed[step] / passed.back());
            const auto distance = between(distances, at);
            const auto along = share_of(distance, distances.back());
            return Moment{
                .time = times.back() * static_cast<double>(step) / static_cast<double>(count),
                .distance = distance,
                .place = curves[at.before / steps].at(share(at.before) + at.part / steps) + 4 * along * (1 - along) * arch
            };
        }) | std::ranges::to<std::vector>();
    }

private:
    static constexpr auto steps = 24U;

    static auto share(std::size_t step) -> double { return static_cast<double>(step % steps) / steps; }
};

// --- [DRAWN_HANDS]

auto wobble(const Draws& draws, double time) -> simd_double2 {
    constexpr std::array<std::array<double, 3>, 4> bands{{{2, 4, 0.876}, {4, 8, 0.365}, {8, 12, 0.292}, {12, 20, 0.146}}};
    constexpr std::uint32_t waves = 4;
    return std::ranges::fold_left(std::views::indices(waves * static_cast<std::uint32_t>(bands.size())), simd_double2{0, 0}, [&](simd_double2 sum, std::uint32_t wave) {
        const auto [low, high, share] = bands[wave / waves];
        const auto swing = [&, low, high](std::uint32_t axis) {
            const auto index = 2U * wave + axis;
            return std::sin(2 * std::numbers::pi * (std::lerp(low, high, draws.unit(index, Lane::frequency)) * time + draws.unit(index, Lane::phase)));
        };
        return sum + share * std::sqrt(2.0 / waves) * simd_double2{swing(0U), swing(1U)};
    });
}

struct Drawn_contour {
    std::vector<Moment> moments;
    std::vector<std::size_t> bounds;

    static auto of(std::span<const Cubic> curves, bool closed, const vector_hand& hand, const Draws& draws) -> Drawn_contour {
        Drawn_contour made{.moments = {}, .bounds = {0U}};
        std::ranges::for_each(std::views::enumerate(stretches_of(curves)), [&](const auto& entry) {
            const auto& [number, stretch] = entry;
            const auto side = draws.unit(static_cast<std::uint32_t>(number), Lane::bow) < 0.5 ? -1.0 : 1.0;
            const auto start = made.moments.empty() ? Moment{} : made.moments.back();
            made.moments.append_range(Stretch::of(stretch, hand).moments(hand, side * double{hand.bow}) | std::views::drop(number > 0 ? 1 : 0) | std::views::transform([start](const Moment& at) {
                return Moment{.time = start.time + at.time, .distance = start.distance + at.distance, .place = at.place};
            }));
            made.bounds.push_back(made.moments.size() - 1U);
        });
        const auto lasting = made.moments.back().time;
        const auto shaken = [&](double time) { return double{hand.wobble} / double{hand.unit} * wobble(draws, time); };
        const auto apart = closed ? shaken(lasting) - shaken(0) : simd_double2{0, 0};
        std::ranges::for_each(made.moments, [&](Moment& at) { at.place += shaken(at.time) - at.time / lasting * apart; });
        return made;
    }
};

struct Held_pen {
    vector_hand hand;
    Draws draws;
    double level;
    double started;
    double lasting;

    auto sample(double time, simd_double2 place, double distance) const -> vector_pen_sample {
        constexpr auto rising = 2.63;
        constexpr auto swaying = 0.5;
        const auto now = started + time;
        const auto landed = 1 - (1 - double{hand.landing}) * std::pow(1 - share_of(time, double{hand.settling}), rising);
        const auto lifted = std::lerp(double{hand.lifting}, 1.0, share_of(lasting - time, double{hand.release}));
        const auto waver = hand.memory > 0.0F ? 1 + double{hand.wavering} * draws.drift(now * 0.75 / double{hand.memory}, Lane::waver) : 1.0;
        const auto swayed = [&](Lane lane, float spread) { return double{spread} * draws.drift(now / swaying, lane); };
        const auto turned = [](double angle) static { return static_cast<float>(std::remainder(angle, 2 * std::numbers::pi)); };
        return {
            .place = packed(place),
            .distance = static_cast<float>(distance),
            .pressure = static_cast<float>(std::clamp(level * landed * lifted * waver, 0.0, 1.0)),
            .altitude = static_cast<float>(std::clamp(double{hand.altitude} + swayed(Lane::altitude, hand.sway), 0.0, 0.5 * std::numbers::pi)),
            .azimuth = turned(double{hand.azimuth} + double{hand.azimuth_drift} * place.x * double{hand.unit} + swayed(Lane::azimuth, hand.sway)),
            .roll = turned(double{hand.roll} + swayed(Lane::roll, hand.twist)),
            .time = static_cast<float>(now),
            .values = {0, 0, 0, 0}
        };
    }
};

auto drawn_by_hand(const vector_paths& paths, const vector_hand& hand) -> Path_record {
    constexpr auto followed = 0.1;
    const auto [curves, contours, before] = outlined(paths);
    const auto cubics = curves | std::views::transform(Cubic::of) | std::ranges::to<std::vector>();
    const bool strays = hand.bow > 0.0F || hand.wobble > 0.0F;
    const auto unit = double{hand.unit};
    Path_record made{};
    std::ranges::for_each(std::views::enumerate(borrowed(paths.paths, paths.path_count)), [&](const auto& entry) {
        const auto& [index, path] = entry;
        const auto place = static_cast<std::size_t>(index);
        const auto own = std::span{contours}.subspan(before[place], before[place + 1U] - before[place]);
        const auto seed = seed_of(path, std::span{curves}.subspan(own.empty() ? curves.size() : own.front().first_curve));
        const Draws draws{.seed = seed ^ mixed_word(hand.seed)};
        const auto level = double{hand.pressure} * std::max(1 + double{hand.pressure_spread} * draws.normal(0U, Lane::pressure), 0.1);
        const auto verbs = made.verbs.size();
        const auto samples = made.samples.size();
        std::ranges::for_each(std::views::enumerate(own), [&, distance = 0.0, started = 0.0](const auto& row) mutable {
            const auto& [number, contour] = row;
            const bool closed = contour.closed != 0U;
            const Draws strokes{.seed = draws.word(static_cast<std::uint32_t>(number), Lane::contour)};
            const auto drawn = Drawn_contour::of(std::span{cubics}.subspan(contour.first_curve, contour.curve_count), closed, hand, strokes);
            const auto places = drawn.moments | std::views::transform(&Moment::place) | std::ranges::to<std::vector>();
            const auto length = drawn.moments.back().distance / unit;
            const auto tolerance = std::max({followed * double{hand.wobble} / unit, followed * double{hand.bow} * length, 1e-6 * length, least_normal});
            const auto kept = [&] {
                auto distances = drawn.moments | std::views::transform([unit](const Moment& at) { return at.distance / unit; }) | std::ranges::to<std::vector>();
                return Fitted_contour{.curves = {}, .places = places, .distances = std::move(distances), .closed = closed};
            };
            const auto bent = [&] {
                auto line = contour_through(places, drawn.bounds, {.corner = 0.5F, .tolerance = static_cast<float>(tolerance), .closed = contour.closed});
                line.draw(made);
                return line;
            };
            const auto line = strays ? bent() : kept();
            const Held_pen pen{.hand = hand, .draws = strokes, .level = level, .started = started, .lasting = drawn.moments.back().time};
            made.samples.append_range(
                std::views::zip_transform([&](const Moment& at, simd_double2 on, double along) { return pen.sample(at.time, on, distance + along); }, drawn.moments, line.places, line.distances));
            distance += line.distances.back();
            started += pen.lasting;
        });
        made.paths.push_back(
            {.verb_count = strays ? static_cast<std::uint32_t>(made.verbs.size() - verbs) : path.verb_count, .sample_count = static_cast<std::uint32_t>(made.samples.size() - samples), .seed = seed});
    });
    const auto given = strays ? vector_paths{} : paths;
    made.verbs.append_range(borrowed(given.verbs, given.verb_count));
    made.points.append_range(borrowed(given.points, given.point_count));
    made.weights.append_range(borrowed(given.weights, given.weight_count));
    return made;
}

// --- [REFUSALS]

auto readable(std::span<const vector_pen_sample> samples, const vector_smoothing& smoothing) -> std::expected<void, scheduling_refusal> {
    return every(within("count", samples.size(), 1, vector_curve_limit), within_limits(smoothing), within("tolerance", smoothing.tolerance, least_normal, greatest_finite)).and_then([&] {
        return each_row(samples, [&](const vector_pen_sample& sample, std::uint32_t row) {
            return every(within("samples.place.x", sample.place.x, -greatest_finite, greatest_finite, row),
                within("samples.place.y", sample.place.y, -greatest_finite, greatest_finite, row),
                within("samples.pressure", sample.pressure, 0, 1, row),
                within("samples.time", sample.time, row > 1U ? samples[row - 2U].time : 0.0F, greatest_finite, row));
        });
    });
}

auto drawable(const vector_paths& paths, const vector_hand& hand) -> std::expected<void, scheduling_refusal> {
    const auto curves = vector_paths_outline(paths, nullptr, nullptr, nullptr).curve_count;
    return every(within_limits(hand), within("unit", hand.unit, least_normal, greatest_finite), within("paths.verbs", curves, paths.verb_count > 0U ? 1 : 0, vector_curve_limit));
}

// --- [MEASURED_HANDS]

auto seen_in(std::span<const vector_pen_sample> samples, const vector_smoothing& smoothing, const vector_hand& usual) -> Seen_stroke {
    constexpr auto straight = 0.98;
    constexpr auto half_risen = 0.2317;
    constexpr auto beside = 0.05;
    const auto contour = contour_of(samples, smoothing);
    const auto cubics = contour.curves | std::views::transform(&Fitted_curve::curve) | std::ranges::to<std::vector>();
    const auto whole = contour.distances.back();
    const auto meters = double{usual.unit};
    const auto column = [&](auto value) {
        return samples | std::views::transform([value](const vector_pen_sample& sample) { return double{std::invoke(value, sample)}; }) | std::ranges::to<std::vector>();
    };
    const auto times = column([started = samples.front().time](const vector_pen_sample& sample) { return double{sample.time} - double{started}; });
    const auto pressures = column(&vector_pen_sample::pressure);
    const auto middle = std::span{pressures}.subspan(pressures.size() / 4U, pressures.size() / 2U);
    const auto level = median(middle | std::ranges::to<std::vector>());
    const auto pressed = [level](double end) { return [least = std::midpoint(end, level)](double pressure) { return pressure >= least; }; };
    const auto risen = std::ranges::find_if(pressures, pressed(pressures.front())) - pressures.begin();
    const auto fallen = std::ranges::find_last_if(pressures, pressed(pressures.back())).begin() - pressures.begin();
    const auto waver = middle | std::views::transform([usually = mean(middle)](double pressure) { return pressure - usually; }) | std::ranges::to<std::vector>();
    const auto lags = std::views::iota(std::size_t{1}, waver.size());
    const auto forgotten = std::ranges::find_if(lags, [&](std::size_t lag) { return std::inner_product(waver.begin() + static_cast<std::ptrdiff_t>(lag), waver.end(), waver.begin(), 0.0) <= 0; });

    const auto start = contour.places.front();
    const auto chord = contour.places.back() - start;
    const auto aside = column([&](const vector_pen_sample& sample) { return simd_dot(unit(simd_double2{-chord.y, chord.x}), wide(sample.place) - start); });
    const auto arch = contour.distances | std::views::transform([whole](double distance) { return 4 * share_of(distance, whole) * (1 - share_of(distance, whole)); });
    Least_squares<1> sums{};
    std::ranges::for_each(std::views::zip(arch, aside), [&](const auto& row) { sums.add({std::get<0>(row)}, std::get<1>(row)); });
    const auto [height] = sums.solved();
    const auto strays = std::views::zip_transform([height](double along, double away) { return away - height * along; }, arch, aside) | std::ranges::to<std::vector>();
    const auto speeds = std::views::indices(std::size(usual.pace)) | std::views::transform([&](std::size_t fifth) {
        const auto place = static_cast<double>(fifth) / static_cast<double>(std::size(usual.pace) - 1U);
        const auto reached = [&](double share) { return between(contour.distances, placed_in(times, share * times.back())); };
        return (reached(place + beside) - reached(place - beside)) / (std::min(place + beside, 1.0) - std::max(place - beside, 0.0));
    }) | std::ranges::to<std::vector>();
    const auto turned = [&](auto angle) {
        return std::atan2(mean(column([angle](const vector_pen_sample& sample) { return std::sin(double{sample.*angle}); })),
            mean(column([angle](const vector_pen_sample& sample) { return std::cos(double{sample.*angle}); })));
    };

    auto hand = usual;
    std::ranges::transform(speeds, std::begin(hand.pace), [&](double speed) { return static_cast<float>(std::max(share_of(speed, std::ranges::max(speeds)), 0.01)); });
    hand.pressure = static_cast<float>(level);
    hand.landing = static_cast<float>(share_of(pressures.front(), level));
    hand.settling = static_cast<float>(times[static_cast<std::size_t>(risen)] / half_risen);
    hand.lifting = static_cast<float>(share_of(pressures.back(), level));
    hand.release = static_cast<float>(2 * (times.back() - times[static_cast<std::size_t>(fallen)]));
    hand.wavering = static_cast<float>(share_of(deviation(middle), level));
    hand.memory = forgotten != std::ranges::end(lags) ? static_cast<float>(times[*forgotten]) : usual.memory;
    hand.bow = static_cast<float>(share_of(std::abs(height), whole));
    hand.wobble = static_cast<float>(meters * deviation(strays));
    hand.altitude = static_cast<float>(mean(column(&vector_pen_sample::altitude)));
    hand.sway = static_cast<float>(deviation(column(&vector_pen_sample::altitude)));
    hand.azimuth = static_cast<float>(turned(&vector_pen_sample::azimuth));
    hand.roll = static_cast<float>(turned(&vector_pen_sample::roll));
    hand.twist = static_cast<float>(deviation(column(&vector_pen_sample::roll)));

    auto bent = usual;
    bent.duration = std::numeric_limits<float>::min();
    bent.bending = 1;
    const bool cornered = stretches_of(cubics).size() > 1U;
    const bool runs_straight = simd_length(chord) >= straight * whole;
    return {
        .hand = hand,
        .length = meters * whole,
        .lasting = times.back(),
        .usual = Stretch::of(cubics, usual).times.back(),
        .bends = Stretch::of(cubics, bent).times.back(),
        .across = meters * mean(column([](const vector_pen_sample& sample) static { return sample.place.x; })),
        .turns = !cornered && !runs_straight,
        .straight = !cornered && runs_straight
    };
}

auto corrected(std::span<const double> places, std::span<const double> misses) -> std::array<double, 2> {
    constexpr auto trust = 0.01;
    Least_squares<2> sums{.products = {{{trust, 0}, {0, trust}}}};
    std::ranges::for_each(std::views::zip(places, misses), [&](const auto& row) { sums.add({1, std::get<0>(row)}, std::get<1>(row)); });
    return sums.solved();
}

auto measured(const vector_hand& usual, const vector_paths& strokes, const vector_smoothing& smoothing) -> vector_hand {
    constexpr std::size_t fewest = 8U;
    constexpr auto stated = 0.1;
    std::vector<Seen_stroke> seen{};
    std::ranges::for_each(borrowed(strokes.paths, strokes.path_count), [&, rest = borrowed(strokes.samples, strokes.sample_count)](const vector_path& path) mutable {
        const auto own = rest.first(std::min(std::size_t{path.sample_count}, rest.size()));
        rest = rest.subspan(own.size());
        const bool shows = own.size() >= fewest && readable(own, smoothing) && own.back().time > own.front().time;
        seen.append_range(std::views::repeat(own, shows ? 1 : 0) | std::views::transform([&](std::span<const vector_pen_sample> samples) { return seen_in(samples, smoothing, usual); }));
    });
    std::erase_if(seen, [](const Seen_stroke& stroke) static { return !(stroke.length > 0); });
    const auto among = [&](auto keeps, auto value) { return seen | std::views::filter(keeps) | std::views::transform(value) | std::ranges::to<std::vector>(); };
    const auto any = [](const Seen_stroke&) static { return true; };
    const auto of = [](auto member) { return [member](const Seen_stroke& stroke) { return double{stroke.hand.*member}; }; };
    const auto usually = [&](auto keeps, auto value, float otherwise) {
        auto values = among(keeps, value);
        return values.empty() ? otherwise : static_cast<float>(median(std::move(values)));
    };
    auto hand = usual;
    const auto take = [&](auto keeps, auto... members) { ((hand.*members = usually(keeps, of(members), usual.*members)), ...); };
    take(any, &vector_hand::pressure, &vector_hand::landing, &vector_hand::settling, &vector_hand::lifting, &vector_hand::release, &vector_hand::wavering, &vector_hand::memory);
    take(any, &vector_hand::altitude, &vector_hand::sway, &vector_hand::roll, &vector_hand::twist);
    take(&Seen_stroke::straight, &vector_hand::bow, &vector_hand::wobble);
    std::ranges::for_each(std::views::indices(std::size(usual.pace)), [&](std::size_t fifth) {
        const auto speed = [fifth](const Seen_stroke& stroke) { return double{std::span{stroke.hand.pace}[fifth]}; };
        std::span{hand.pace}[fifth] = usually(&Seen_stroke::straight, speed, std::span{usual.pace}[fifth]);
    });
    hand.pressure_spread = seen.size() > 2U ? static_cast<float>(share_of(deviation(among(any, of(&vector_hand::pressure))), double{hand.pressure})) : usual.pressure_spread;
    hand.sway = static_cast<float>(std::hypot(double{hand.sway}, deviation(among(any, of(&vector_hand::altitude)))));
    hand.twist = static_cast<float>(std::hypot(double{hand.twist}, deviation(among(any, of(&vector_hand::roll)))));

    const auto [slower, longer] = corrected(among(&Seen_stroke::straight, [](const Seen_stroke& stroke) static { return std::log(stroke.length / stated); }),
        among(&Seen_stroke::straight, [](const Seen_stroke& stroke) static { return std::log(stroke.lasting / stroke.usual); }));
    hand.duration = static_cast<float>(double{usual.duration} * std::exp(slower));
    hand.lengthening = static_cast<float>(std::clamp(double{usual.lengthening} + longer, 0.0, 1.0));
    const auto slowed = [&](const Seen_stroke& stroke) {
        const auto straight = double{hand.duration} * std::pow(stroke.length / stated, double{hand.lengthening});
        return (stroke.lasting - straight) * (stroke.lasting + straight);
    };
    hand.bending = std::min(
        usually([&](const Seen_stroke& stroke) { return stroke.turns && slowed(stroke) > 0; }, [&](const Seen_stroke& stroke) { return stroke.bends / std::sqrt(slowed(stroke)); }, usual.bending),
        10.0F);
    const auto [turned, drifted] = corrected(among(any, [](const Seen_stroke& stroke) static { return stroke.across / stated; }),
        among(any, [&](const Seen_stroke& stroke) { return std::remainder(double{stroke.hand.azimuth} - double{usual.azimuth} - double{usual.azimuth_drift} * stroke.across, 2 * std::numbers::pi); }));
    hand.azimuth = static_cast<float>(std::remainder(double{usual.azimuth} + turned, 2 * std::numbers::pi));
    hand.azimuth_drift = static_cast<float>(double{usual.azimuth_drift} + drifted / stated);
    return hand;
}

}

// --- [INTERFACE]

extern "C" auto vector_paths_fit(
    const vector_pen_sample* samples, std::size_t count, const vector_smoothing* smoothing, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept -> std::size_t {
    const auto hand = borrowed(samples, count);
    return scheduling::stated([&] { return readable(hand, *smoothing).transform([&] { return fitted(hand, *smoothing); }); }, storage, size, refusal);
}

extern "C" auto vector_paths_draw_by_hand(const vector_paths* paths, const vector_hand* hand, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return drawable(*paths, *hand).transform([&] { return drawn_by_hand(*paths, *hand); }); }, storage, size, refusal);
}

extern "C" auto vector_hand_measured(const vector_hand usual, const vector_paths strokes, const vector_smoothing smoothing) noexcept -> vector_hand { return measured(usual, strokes, smoothing); }

}

#pragma clang assume_nonnull end
