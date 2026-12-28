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
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "fitting.h"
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

struct Limit {
    std::string_view control;
    float value;
    double least;
    double most;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto totals(std::span<const Value> values) -> std::vector<Value> {
    std::vector<Value> sums(values.size() + 1U);
    std::partial_sum(values.begin(), values.end(), std::next(sums.begin()));
    return sums;
}

auto heading_of(const Cubic& curve, double t) -> simd_double2 {
    constexpr auto step = 1e-3;
    const auto way = curve.velocity(t);
    return unit(simd_length(way) > 0 ? way : curve.at(std::min(t + step, 1.0)) - curve.at(std::max(t - step, 0.0)));
}

auto turn_between(simd_double2 before, simd_double2 after) -> double { return std::abs(std::atan2(before.x * after.y - before.y * after.x, simd_dot(before, after))); }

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
        return {.curves = curves, .hand = hand, .stations = std::move(stations), .lengths = totals(std::span<const double>{lengths}), .costs = totals(std::span<const double>{spent})};
    }

    auto duration() const -> double { return costs.back(); }

    auto length() const -> double { return lengths.back(); }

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
            return Station{.curve = index, .from = from, .to = to, .length = curve.length(from, to) * unit, .turn = turn_between(before, heading_of(curve, to))};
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
        const auto pace = [&](std::size_t index) { return double{hand.pace[std::min<std::size_t>(index, fifths)]}; };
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
                          | std::views::chunk_by([&](std::size_t before, std::size_t after) { return turn_between(heading_of(curves[before], 1), heading_of(curves[after], 0)) < corner; })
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
    const std::span ringed{places.data(), places.size() - (contour.closed && places.size() > 3U ? 1U : 0U)};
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
        record.points.assign_range(scheduling::listed(paths.points, paths.point_count));
        record.weights.assign_range(scheduling::listed(paths.weights, paths.weight_count));
        return record;
    };
    return strays ? std::move(made) : kept(std::move(made));
}

// --- [REFUSALS]

auto drawable(const vector_paths& paths, const vector_hand& hand) -> std::expected<void, scheduling_refusal> {
    constexpr auto widest = double{std::numeric_limits<float>::max()};
    constexpr auto least = double{std::numeric_limits<float>::min()};
    const std::array limits{
        Limit{.control = "hand.unit", .value = hand.unit, .least = least, .most = widest},
        Limit{.control = "hand.duration", .value = hand.duration, .least = least, .most = 600},
        Limit{.control = "hand.lengthening", .value = hand.lengthening, .least = 0, .most = 1},
        Limit{.control = "hand.bending", .value = hand.bending, .least = 0, .most = 10},
        Limit{.control = "hand.pace", .value = std::ranges::min(hand.pace), .least = 0.01, .most = 1},
        Limit{.control = "hand.pressure", .value = hand.pressure, .least = 0, .most = 1},
        Limit{.control = "hand.pressure_spread", .value = hand.pressure_spread, .least = 0, .most = 1},
        Limit{.control = "hand.landing", .value = hand.landing, .least = 0, .most = 1},
        Limit{.control = "hand.settling", .value = hand.settling, .least = 0, .most = 10},
        Limit{.control = "hand.lifting", .value = hand.lifting, .least = 0, .most = 1},
        Limit{.control = "hand.release", .value = hand.release, .least = 0, .most = 10},
        Limit{.control = "hand.wavering", .value = hand.wavering, .least = 0, .most = 1},
        Limit{.control = "hand.memory", .value = hand.memory, .least = 0, .most = 10},
        Limit{.control = "hand.bow", .value = hand.bow, .least = 0, .most = 0.5},
        Limit{.control = "hand.wobble", .value = hand.wobble, .least = 0, .most = 0.1},
        Limit{.control = "hand.altitude", .value = hand.altitude, .least = 0, .most = double{0.5F * std::numbers::pi_v<float>}},
        Limit{.control = "hand.azimuth", .value = hand.azimuth, .least = double{-std::numbers::pi_v<float>}, .most = double{std::numbers::pi_v<float>}},
        Limit{.control = "hand.azimuth_drift", .value = hand.azimuth_drift, .least = -100, .most = 100},
        Limit{.control = "hand.sway", .value = hand.sway, .least = 0, .most = 1},
        Limit{.control = "hand.roll", .value = hand.roll, .least = double{-std::numbers::pi_v<float>}, .most = double{std::numbers::pi_v<float>}},
        Limit{.control = "hand.twist", .value = hand.twist, .least = 0, .most = double{std::numbers::pi_v<float>}}
    };
    const auto held = [](const Limit& limit) static { return within(limit.control, limit.value, limit.least, limit.most); };
    const auto refused = std::ranges::find_if(limits, [&](const Limit& limit) { return !held(limit); });
    return (refused == limits.end() ? std::expected<void, scheduling_refusal>{} : held(*refused)).and_then([&] {
        return within("paths.verbs", vector_paths_outline(paths, nullptr, nullptr, nullptr).curve_count, paths.verb_count > 0U ? 1.0 : 0.0, vector_curve_limit);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto vector_paths_draw_by_hand(const vector_paths* paths, const vector_hand* hand, void* _Nullable storage, std::size_t size, scheduling_refusal* _Nullable refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::vector::drawable(*paths, *hand).transform([&] { return graphics::vector::drawn_by_hand(*paths, *hand); }); }, storage, size, refusal);
}

#pragma clang assume_nonnull end
