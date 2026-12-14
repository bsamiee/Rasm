#pragma once

#include <ankerl/unordered_dense.h>

#include <array>
#include <bit>
#include <cstdint>
#include <tuple>

namespace rasm::rhino::scene {

// --- [MODELS] --------------------------------------------------------------------------

struct Pen_key {
    std::int32_t color;
    std::int32_t halo;
    std::array<float, 2> pattern;
    float thickness;
    float halo_thickness;

    auto dashed() const noexcept -> bool { return pattern[0] > 0.0F && pattern[1] > 0.0F; }

    auto words() const noexcept -> std::array<std::uint64_t, 3> { return std::bit_cast<std::array<std::uint64_t, 3>>(*this); }

    auto operator==(const Pen_key& other) const noexcept -> bool { return words() == other.words(); }
};

struct Pen_hash {
    auto operator()(const Pen_key& key) const noexcept -> std::uint64_t {
        return ankerl::unordered_dense::hash<std::tuple<std::uint64_t, std::uint64_t, std::uint64_t>>{}(std::tuple_cat(key.words()));
    }
};

struct Release_pen {
    auto operator()(CRhinoDisplayPen* pen) const noexcept -> void;
};

}
