#pragma once

#include <array>
#include <bit>
#include <cstdint>
#include <memory>

namespace rasm::rhino::scene {

// --- [MODELS] --------------------------------------------------------------------------

struct Pen_key {
    std::int32_t color;
    std::int32_t halo;
    std::array<float, 2> pattern;
    float thickness;
    float halo_thickness;

    auto dashed() const noexcept -> bool { return pattern[0] > 0.0F && pattern[1] > 0.0F; }

    auto operator==(const Pen_key& other) const noexcept -> bool {
        return color == other.color && halo == other.halo && std::bit_cast<std::array<std::uint32_t, 2>>(pattern) == std::bit_cast<std::array<std::uint32_t, 2>>(other.pattern)
               && std::bit_cast<std::uint32_t>(thickness) == std::bit_cast<std::uint32_t>(other.thickness)
               && std::bit_cast<std::uint32_t>(halo_thickness) == std::bit_cast<std::uint32_t>(other.halo_thickness);
    }
};

struct Release_pen {
    auto operator()(CRhinoDisplayPen* pen) const noexcept -> void;
};

struct Pen {
    Pen_key key{};
    std::unique_ptr<CRhinoDisplayPen, Release_pen> native;
};

}
