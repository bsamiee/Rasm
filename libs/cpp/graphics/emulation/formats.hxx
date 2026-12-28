#pragma once

#include <cstdint>
#include <optional>

#include "image.hxx"

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Texel_layout {
    Image_scalar scalar{Image_scalar::float32};
    std::uint32_t lanes{4U};

    auto operator==(const Texel_layout&) const -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layout_of(std::uint32_t format) -> std::optional<Texel_layout>;

auto format_of(const Texel_layout& layout) -> std::uint32_t;

}
