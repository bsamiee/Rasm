#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <numbers>
#include <numeric>
#include <span>
#include <string_view>
#include <vector>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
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

// --- [TYPES] ---------------------------------------------------------------------------

struct Path_record {
    std::vector<vector_path> paths{};
    std::vector<vector_verb> verbs{};
    std::vector<packed_float2> points{};
    std::vector<float> weights{};
    std::vector<vector_pen_sample> samples{};

    auto write(std::span<std::byte> room) const -> std::size_t {
        auto used = sizeof(vector_paths);
        const auto stored = [&]<typename Item>(const std::vector<Item>& items)->const Item* _Nullable {
            const auto bytes = std::as_bytes(std::span{items});
            const auto place = used + bytes.size() <= room.size() ? room.subspan(used, bytes.size()) : std::span<std::byte>{};
            used += bytes.size();
            std::ranges::copy(bytes.first(place.size()), place.begin());
            return place.empty() ? nullptr : static_cast<const Item*>(__builtin_assume_aligned(place.data(), alignof(Item)));
        };
        const auto* const held_paths = stored(paths);
        const auto* const held_points = stored(points);
        const auto* const held_weights = stored(weights);
        const auto* const held_samples = stored(samples);
        const auto* const held_verbs = stored(verbs);
        const vector_paths record{
            .paths = held_paths,
            .path_count = paths.size(),
            .verbs = held_verbs,
            .verb_count = verbs.size(),
            .points = held_points,
            .point_count = points.size(),
            .weights = held_weights,
            .weight_count = weights.size(),
            .samples = held_samples,
            .sample_count = samples.size()
        };
        std::ranges::copy(std::as_bytes(std::span{&record, 1UZ}).first(used <= room.size() ? sizeof(record) : 0UZ), room.begin());
        return used;
    }
};

struct Cubic {
    std::array<simd_double2, 4> controls;
    double weight{1};

    static auto of(const vector_curve& curve) -> Cubic {
        const auto wide = [](packed_float2 point) static { return simd_double(simd_float2(point)); };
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
};

struct Draws {
    std::uint32_t seed;

    auto word(std::uint32_t index, std::uint32_t lane) const -> std::uint32_t { return mixed_word(mixed_word(seed ^ mixed_word(lane + 1U)) + index); }

    auto unit(std::uint32_t index, std::uint32_t lane) const -> double { return word(index, lane) * 0x1p-32; }

    auto normal(std::uint32_t index, std::uint32_t lane) const -> double {
        const auto angle = 2 * std::numbers::pi * word(word(index, lane), lane) * 0x1p-32;
        return std::sqrt(-2 * std::log1p(-unit(index, lane))) * std::cos(angle);
    }

    auto drift(double place, std::uint32_t lane) const -> double {
        const auto before = std::floor(place);
        const auto turn = 0.5 * std::numbers::pi * (place - before);
        const auto index = static_cast<std::uint32_t>(static_cast<std::int64_t>(before));
        return std::cos(turn) * normal(index, lane) + std::sin(turn) * normal(index + 1U, lane);
    }
};

struct Limit {
    std::string_view control;
    double value;
    double least;
    double most;

    Limit(std::string_view named, auto stated, auto low, auto high)
        : control{named}, value{static_cast<double>(stated)}, least{static_cast<double>(low)}, most{static_cast<double>(high)} {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto packed(simd_double2 at) -> packed_float2 { return {static_cast<float>(at.x), static_cast<float>(at.y)}; }

inline auto limited(std::span<const Limit> limits, std::uint32_t row = 0U) -> std::expected<void, scheduling_refusal> {
    return data::outcomes::each(limits, [row](const Limit& limit) { return scheduling::within(limit.control, limit.value, limit.least, limit.most, row); });
}

inline auto unit(simd_double2 way) -> simd_double2 {
    const auto length = simd_length(way);
    return length > 0 ? way / length : simd_double2{0, 0};
}

}

#pragma clang assume_nonnull end
