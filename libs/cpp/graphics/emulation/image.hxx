#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>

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

    constexpr auto bytes() const -> std::size_t { return slice * depth; }

    constexpr auto occupied(std::size_t across) const -> std::size_t { return (depth - 1U) * slice + (height - 1U) * row + across; }
};

struct Image {
    const Image_level* level{};
    std::uint32_t levels{1U};
    std::uint32_t lanes{4U};
    Image_scalar scalar{Image_scalar::float32};
    std::array<Image_lane, 4U> swizzle{Image_lane::red, Image_lane::green, Image_lane::blue, Image_lane::alpha};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Visit>
constexpr auto with_image_scalar(const Image_scalar scalar, const Visit visit) {
    switch (scalar) {
    case Image_scalar::float32:
        return visit(float{}, 1.0F);
    case Image_scalar::float16:
        return visit(_Float16{}, 1.0F);
    case Image_scalar::uint32:
        return visit(std::uint32_t{}, 1.0F);
    case Image_scalar::int32:
        return visit(std::int32_t{}, 1.0F);
    case Image_scalar::uint16:
        return visit(std::uint16_t{}, 1.0F);
    case Image_scalar::int16:
        return visit(std::int16_t{}, 1.0F);
    case Image_scalar::uint8:
        return visit(std::uint8_t{}, 1.0F);
    case Image_scalar::int8:
        return visit(std::int8_t{}, 1.0F);
    case Image_scalar::unorm16:
        return visit(std::uint16_t{}, static_cast<float>(std::numeric_limits<std::uint16_t>::max()));
    case Image_scalar::unorm8:
        return visit(std::uint8_t{}, static_cast<float>(std::numeric_limits<std::uint8_t>::max()));
    }
    __builtin_verbose_trap("Metal emulation", "an image holds a scalar of no kind");
}

constexpr auto scalar_size(Image_scalar scalar) -> std::size_t {
    return with_image_scalar(scalar, [](auto stored, float) static { return sizeof(stored); });
}

}
