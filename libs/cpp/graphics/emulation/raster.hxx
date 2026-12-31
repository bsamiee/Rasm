#pragma once

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#include "graphics/emulation/memory/bytes.hxx"

#include "image.hxx"

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Raster_shape {
    Image_scalar scalar{Image_scalar::float32};
    bool volume{};
    std::uint32_t lanes{4U};
    std::uint32_t width{1U};
    std::uint32_t height{1U};
    std::uint32_t depth{1U};
    std::uint32_t levels{1U};

    auto level(std::uint32_t at) const -> Image_level;
    auto bytes() const -> std::size_t;
};

class Raster {
public:
    explicit Raster(const Raster_shape& shape);

    Raster(Raster&&) = delete;

    auto image() const [[clang::lifetimebound]] -> const Image& { return image_; }

    auto levels() const [[clang::lifetimebound]] -> std::span<const Image_level> { return levels_; }

private:
    Bytes pixels_;
    std::vector<Image_level> levels_;
    Image image_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto selected_levels(const Image& image, std::size_t first, std::size_t count, std::optional<std::size_t> plane) -> std::vector<Image_level>;
auto smaller_levels(const Image& picture, bool volume) -> std::unique_ptr<const Raster>;

}
