#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/vectors.h"
#include "paths.h"

#pragma clang assume_nonnull begin

namespace graphics::vector {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto integrated(double from, double to, std::invocable<double> auto rate) {
    constexpr std::array<std::array<double, 2>, 4> nodes{
        {{-0.8611363115940526, 0.3478548451374538}, {-0.3399810435848563, 0.6521451548625461}, {0.3399810435848563, 0.6521451548625461}, {0.8611363115940526, 0.3478548451374538}}
    };
    const auto middle = std::midpoint(from, to);
    const auto half = 0.5 * (to - from);
    const auto part = [&](const std::array<double, 2>& node) { return node[1] * std::invoke(rate, middle + half * node[0]); };
    return half * (part(nodes[0]) + part(nodes[1]) + part(nodes[2]) + part(nodes[3]));
}

inline auto wide(packed_float2 point) -> simd_double2 { return simd_double(simd_float2(point)); }

inline auto seed_at(packed_float2 place) -> std::uint32_t {
    const auto [across, down] = std::bit_cast<std::array<std::uint32_t, 2>>(place);
    return mixed_word(mixed_word(across) ^ down);
}

MEANING("Seed of a path with these curves. One that states none keeps the draws of the place it starts at")
inline auto seed_of(const vector_path& path, std::span<const vector_curve> curves) -> std::uint32_t { return path.seed != 0U || curves.empty() ? path.seed : seed_at(curves.front().start); }

inline auto met(simd_double2 one, simd_double2 other) -> bool { return std::is_eq(one.x <=> other.x) && std::is_eq(one.y <=> other.y); }

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_record {
    std::vector<vector_path> paths{};
    std::vector<vector_verb> verbs{};
    std::vector<packed_float2> points{};
    std::vector<float> weights{};
    std::vector<vector_pen_sample> samples{};

    auto write(std::span<std::byte> room) const -> std::size_t {
        auto used = sizeof(vector_paths);
        const auto store = [&]<typename Item>(const std::vector<Item>& items, const Item* _Nullable& held, std::size_t& count) {
            const auto bytes = std::as_bytes(std::span{items});
            const auto place = used + bytes.size() <= room.size() ? room.subspan(used, bytes.size()) : std::span<std::byte>{};
            used += bytes.size();
            std::ranges::copy(bytes.first(place.size()), place.begin());
            held = place.empty() ? nullptr : static_cast<const Item*>(__builtin_assume_aligned(place.data(), alignof(Item)));
            count = items.size();
        };
        vector_paths record{};
        store(paths, record.paths, record.path_count);
        store(points, record.points, record.point_count);
        store(weights, record.weights, record.weight_count);
        store(samples, record.samples, record.sample_count);
        store(verbs, record.verbs, record.verb_count);
        std::ranges::copy(std::as_bytes(std::span{&record, 1UZ}).first(used <= room.size() ? sizeof(record) : 0UZ), room.begin());
        return used;
    }
};

struct Quadratic {
    simd_double2 start;
    simd_double2 control;
    simd_double2 end;

    auto at(double t) const -> simd_double2 {
        const auto s = 1 - t;
        return s * s * start + 2 * s * t * control + t * t * end;
    }

    auto velocity(double t) const -> simd_double2 { return 2 * ((1 - t) * (control - start) + t * (end - control)); }

    auto part(double from, double to) const -> Quadratic {
        const auto first = start + from * (control - start);
        const auto last = control + from * (end - control);
        return {.start = at(from), .control = first + to * (last - first), .end = at(to)};
    }

    auto reversed() const -> Quadratic { return {.start = end, .control = control, .end = start}; }

    auto low() const -> simd_double2 { return simd_min(start, end); }

    auto high() const -> simd_double2 { return simd_max(start, end); }

    auto extended() const -> bool { return !met(start, end); }

    auto monotone() const -> std::array<Quadratic, 3> {
        const auto slope = start - control;
        const auto bend = slope - (control - end);
        const auto turn = [](double rise, double curve) static {
            const auto t = rise / curve;
            return t > 0 && t < 1 ? t : 0.0;
        };
        std::array cuts{0.0, turn(slope.x, bend.x), turn(slope.y, bend.y), 1.0};
        std::ranges::sort(cuts);
        const auto piece = [&](std::size_t cut) {
            auto made = part(cuts[cut], cuts[cut + 1UZ]);
            made.control = simd_clamp(made.control, made.low(), made.high());
            return made;
        };
        return {piece(0UZ), piece(1UZ), piece(2UZ)};
    }

    auto leaf(std::uint32_t source) const -> field_tree_leaf {
        const auto place = [](simd_double2 at) static { return packed_float3{static_cast<float>(at.x), static_cast<float>(at.y), 0.0F}; };
        return {
            .start = place(start),
            .start_along = 0.0F,
            .control = place(control),
            .end_along = 0.0F,
            .end = place(end),
            .source = source,
            .widths = {0.0F, 0.0F},
            .shares = {0.0F, 1.0F},
            .contour = field_none
        };
    }
};

struct Cubic {
    std::array<simd_double2, 4> controls{};
    double weight{1};

    static auto of(const vector_curve& curve) -> Cubic {
        return {.controls = {wide(curve.start), wide(curve.start_control), wide(curve.end_control), wide(curve.end)}, .weight = double{curve.weight}};
    }

    auto at(double t) const -> simd_double2 {
        const auto s = 1 - t;
        const std::array shares{s * s * s, 3 * weight * s * s * t, 3 * weight * s * t * t, t * t * t};
        return (shares[0] * controls[0] + shares[1] * controls[1] + shares[2] * controls[2] + shares[3] * controls[3]) / (shares[0] + shares[1] + shares[2] + shares[3]);
    }

    auto velocity(double t) const -> simd_double2 {
        const auto s = 1 - t;
        const std::array rates{3 * s * s, 6 * s * t, 3 * t * t};
        const auto depth = 1 + 3 * (weight - 1) * s * t;
        const auto drawn = rates[0] * (weight * controls[1] - controls[0]) + rates[1] * weight * (controls[2] - controls[1]) + rates[2] * (controls[3] - weight * controls[2]);
        return (drawn - (weight - 1) * (rates[0] - rates[2]) * at(t)) / depth;
    }

    auto length(double from, double to) const -> double {
        return integrated(from, to, [this](double t) { return simd_length(velocity(t)); });
    }

    auto flattened(double flatness, double from = 0, double to = 1) const -> std::vector<Quadratic> {
        constexpr std::array farthest{0.2113248654051871, 0.7886751345948129};
        const auto middle = std::midpoint(from, to);
        const auto start = at(from);
        const auto end = at(to);
        const Quadratic whole{.start = start, .control = 2 * at(middle) - 0.5 * (start + end), .end = end};
        const bool near = std::ranges::all_of(farthest, [&](double t) { return simd_distance(at(std::lerp(from, to, t)), whole.at(t)) <= flatness; });
        const auto halves = [&] {
            auto made = flattened(flatness, from, middle);
            made.append_range(flattened(flatness, middle, to));
            return made;
        };
        return near || to - from <= 0x1p-12 ? std::vector{whole} : halves();
    }
};

struct Draws {
    std::uint32_t seed;

    auto word(std::uint32_t index, auto lane) const -> std::uint32_t { return mixed_word(mixed_word(seed ^ mixed_word(std::to_underlying(lane) + 1U)) + index); }

    auto unit(std::uint32_t index, auto lane) const -> double { return word(index, lane) * 0x1p-32; }

    auto normal(std::uint32_t index, auto lane) const -> double {
        const auto angle = 2 * std::numbers::pi * word(word(index, lane), lane) * 0x1p-32;
        return std::sqrt(-2 * std::log1p(-unit(index, lane))) * std::cos(angle);
    }

    auto drift(double place, auto lane) const -> double {
        const auto before = std::floor(place);
        const auto turn = 0.5 * std::numbers::pi * (place - before);
        const auto index = static_cast<std::uint32_t>(static_cast<std::int64_t>(before));
        return std::cos(turn) * normal(index, lane) + std::sin(turn) * normal(index + 1U, lane);
    }
};

struct Outlined_paths {
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;
    std::vector<std::uint32_t> before;
};

struct Limit {
    scheduling::Control_name control;
    double value;
    double least;
    double most;

    Limit(scheduling::Control_name named, auto stated, auto low, auto high)
        : control{named}, value{static_cast<double>(stated)}, least{static_cast<double>(low)}, most{static_cast<double>(high)} {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto packed(simd_double2 at) -> packed_float2 { return {static_cast<float>(at.x), static_cast<float>(at.y)}; }

inline auto totals(std::span<const double> values) -> std::vector<double> {
    std::vector<double> sums(values.size() + 1U);
    std::partial_sum(values.begin(), values.end(), std::next(sums.begin()));
    return sums;
}

inline auto outlined(const vector_paths& paths) -> Outlined_paths {
    const auto needs = vector_paths_outline(paths, nullptr, nullptr, nullptr);
    Outlined_paths made{
        .curves = std::vector<vector_curve>(needs.curve_count), .contours = std::vector<vector_contour>(needs.contour_count), .before = std::vector<std::uint32_t>(paths.path_count + 1U)
    };
    const auto drawn = vector_paths_outline(paths, made.curves.data(), made.contours.data(), made.before.data());
    made.curves.resize(drawn.curve_count);
    return made;
}

inline auto limited(std::span<const Limit> limits, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(limits, [row](const Limit& limit) { return scheduling::within(limit.control, limit.value, limit.least, limit.most, row); });
}

inline auto closed_pieces(std::span<const vector_curve> contour, double flatness) -> std::vector<Quadratic> {
    auto closed = contour | std::ranges::to<std::vector>();
    std::ranges::for_each(contour | std::views::take(1), [&](const vector_curve& first) { closed.push_back(vector_line(contour.back().end, first.start)); });
    return closed
           | std::views::transform([flatness](const vector_curve& curve) { return Cubic::of(curve).flattened(flatness); })
           | std::views::join
           | std::views::transform(&Quadratic::monotone)
           | std::views::join
           | std::views::filter(&Quadratic::extended)
           | std::ranges::to<std::vector>();
}

inline auto unit(simd_double2 way) -> simd_double2 {
    const auto length = simd_length(way);
    return length > 0 ? way / length : simd_double2{0, 0};
}

}

#pragma clang assume_nonnull end
