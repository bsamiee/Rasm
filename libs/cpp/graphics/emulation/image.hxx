#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Image_scalar : std::uint8_t { float32, float16, uint32, int32, uint16, int16, uint8, int8, unorm16, unorm8 };

enum class Image_lane : std::uint8_t { red, green, blue, alpha, zero, one };

struct Image_level {
    void* first{};
    std::size_t row{};
    std::size_t slice{};
    std::uint32_t width{};
    std::uint32_t height{};
    std::uint32_t depth{1U};
};

struct Image {
    const Image_level* level{};
    std::uint32_t levels{1U};
    std::uint32_t lanes{4U};
    Image_scalar scalar{Image_scalar::float32};
    std::array<Image_lane, 4U> swizzle{Image_lane::red, Image_lane::green, Image_lane::blue, Image_lane::alpha};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto scalar_size(Image_scalar scalar) -> std::size_t {
    switch (scalar) {
    case Image_scalar::float32:
    case Image_scalar::uint32:
    case Image_scalar::int32:
        return 4U;
    case Image_scalar::float16:
    case Image_scalar::uint16:
    case Image_scalar::int16:
    case Image_scalar::unorm16:
        return 2U;
    case Image_scalar::uint8:
    case Image_scalar::int8:
    case Image_scalar::unorm8:
        return 1U;
    }
    __builtin_verbose_trap("Metal emulation", "an image holds a scalar of no kind");
}

}
