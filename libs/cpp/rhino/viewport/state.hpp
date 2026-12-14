#pragma once

#include <magic_enum/magic_enum.hpp>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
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

struct Frame_change {
    std::optional<const ON_Viewport&> projection{};
    std::optional<std::span<const std::reference_wrapper<const ON_Light>>> lights{};
    Depth_buffer depth{Depth_buffer::unchanged};
    bool saves_back_buffer{};
    std::optional<bool> writes_color{};
};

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

static_assert(magic_enum::enum_count<CRhinoDisplayEngine::PixelFormat>() == 4U);

constexpr auto bytes_per_pixel(CRhinoDisplayEngine::PixelFormat format) noexcept -> std::size_t {
    return format == CRhinoDisplayEngine::PixelFormat::RGBA32F ? 16U : format == CRhinoDisplayEngine::PixelFormat::RGBA16F ? 8U : 4U;
}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<std::reference_wrapper<const ON_Light>>, Refusal>;

auto push(CRhinoDisplayPipeline& pipeline, const Frame_change& change) -> std::expected<Pushed, Refusal>;

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) noexcept -> std::expected<void, Refusal>;

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto define_image(State& state, const rasm_rhino_image_definition& spec) -> std::expected<rasm_rhino_handle, Refusal>;

auto draw(State& state, CRhinoDisplayPipeline& pipeline, rasm_rhino_handle image, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

}
