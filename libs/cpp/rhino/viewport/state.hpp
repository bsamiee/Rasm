#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "data/handles/pool.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"

namespace rasm::rhino::viewport {

// --- [TYPES] ----------------------------------------------------------------------------

enum class Depth_buffer : std::uint8_t {
    unchanged,
    clear_and_restore,
    clear_in_place,
};

// --- [MODELS] ---------------------------------------------------------------------------

// --- [FRAMES]

struct Pushed {
    std::optional<std::vector<ON_Light>> lights;
    bool projection{};
    bool depth{};
    bool back_buffer{};
    bool color_write{};
};

// --- [IMAGES]

struct Bitmap {
    std::vector<std::byte> pixels;
    CRhinoCacheHandle cache{};
    std::array<std::array<CRhinoCacheHandle, 3>, 3> slices{};
    CRhinoDisplayEngine::PixelFormat format;
    int width;
    int height;
    int row_stride;
    bool bottom_up;
};

static_assert(sizeof(Bitmap) == 608U);

struct Raster {
    unsigned int viewport;
    unsigned int frame;
    std::unique_ptr<CRhinoDib> dib;
};

struct Svg {
    ON_wString text;
    std::vector<Raster> rasters{};
};

struct Image : std::variant<Bitmap, Svg> {
    using variant::variant;
};

struct State {
    explicit State(std::uint32_t serial) noexcept
        : images{serial} {}

    data::handles::Pool<Image, rasm_rhino_handle, Refusal> images;
};

// --- [OPERATIONS] -----------------------------------------------------------------------

constexpr auto bytes_per_pixel(CRhinoDisplayEngine::PixelFormat format) noexcept -> std::size_t {
    switch (format) {
    case CRhinoDisplayEngine::PixelFormat::RGBA32F:
        return 16U;
    case CRhinoDisplayEngine::PixelFormat::RGBA16F:
        return 8U;
    case CRhinoDisplayEngine::PixelFormat::RGBA8:
    case CRhinoDisplayEngine::PixelFormat::BGRA8:
        return 4U;
    }
    unreachable_enumerator();
}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<ON_Light>, Refusal>;

auto push(CRhinoDisplayPipeline& pipeline,
    std::optional<const ON_Viewport&> projection,
    std::optional<std::span<const ON_Light>> lights,
    Depth_buffer depth,
    bool saves_back_buffer = false,
    std::optional<bool> color_writing = std::nullopt) -> std::expected<Pushed, Refusal>;

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) noexcept -> std::expected<void, Refusal>;

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto define_image(State& state, const rasm_rhino_image_definition& spec) -> std::expected<rasm_rhino_handle, Refusal>;

auto draw(State& state, CRhinoDisplayPipeline& pipeline, rasm_rhino_handle image, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

}
