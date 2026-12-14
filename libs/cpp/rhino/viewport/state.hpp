#pragma once

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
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
#include "rhino/core/decoding.hpp"
#include "rhino/core/status.hpp"
#include "rhino/viewport/display.h"

namespace rasm::rhino::viewport {

// --- [TABLES] ---------------------------------------------------------------------------

inline constexpr std::array pixel_sizes{
    Row{.encoded = CRhinoDisplayEngine::PixelFormat::RGBA32F, .decoded = std::size_t{16U}},
    Row{.encoded = CRhinoDisplayEngine::PixelFormat::RGBA16F, .decoded = std::size_t{8U}},
    Row{.encoded = CRhinoDisplayEngine::PixelFormat::RGBA8, .decoded = std::size_t{4U}},
    Row{.encoded = CRhinoDisplayEngine::PixelFormat::BGRA8, .decoded = std::size_t{4U}},
};

static_assert(pixel_sizes.size() == magic_enum::enum_count<CRhinoDisplayEngine::PixelFormat>());

// --- [TYPES] ----------------------------------------------------------------------------

enum class Depth_buffer : std::uint8_t {
    unchanged,
    clear_and_restore,
    clear_in_place,
};

enum class Back_buffer : std::uint8_t {
    unchanged,
    save_and_restore,
};

enum class Color_writing : std::uint8_t {
    unchanged,
    disabled,
    enabled,
};

// --- [MODELS] ---------------------------------------------------------------------------

// --- [FRAMES]

struct Frame_change {
    std::optional<const ON_Viewport&> projection{};
    std::optional<std::span<const std::reference_wrapper<const ON_Light>>> lights{};
    Depth_buffer depth{Depth_buffer::unchanged};
    Back_buffer back_buffer{Back_buffer::unchanged};
    Color_writing color_writing{Color_writing::unchanged};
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

constexpr auto bytes_per_pixel(CRhinoDisplayEngine::PixelFormat format) noexcept -> std::size_t { return std::ranges::find(pixel_sizes, format, &decltype(pixel_sizes)::value_type::encoded)->decoded; }

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<std::reference_wrapper<const ON_Light>>, Refusal>;

auto push(CRhinoDisplayPipeline& pipeline, const Frame_change& change) -> std::expected<Pushed, Refusal>;

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) noexcept -> std::expected<void, Refusal>;

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto define_image(State& state, const rasm_rhino_image_definition& spec) -> std::expected<rasm_rhino_handle, Refusal>;

auto draw(State& state, CRhinoDisplayPipeline& pipeline, rasm_rhino_handle image, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

}
