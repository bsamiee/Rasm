#pragma once

#include <simd/types.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <span>
#include <vector>

#include "graphics/shading/random/hash.h"
#include "paths.h"

#pragma clang assume_nonnull begin

namespace graphics::vector {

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
            return place.empty() ? nullptr : static_cast<const Item*>(static_cast<const void*>(place.data()));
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

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto packed(simd_double2 at) -> packed_float2 { return {static_cast<float>(at.x), static_cast<float>(at.y)}; }

}

#pragma clang assume_nonnull end
