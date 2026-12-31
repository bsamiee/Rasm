#pragma once

// IWYU pragma: begin_exports
#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include <glaze/core/meta.hpp>

#include "data/parameters/parameter.h"
#include "graphics/materials/processor/layouts.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/pictures.h"

#include "catalog.hxx"
#include "design.h"
#include "design.hxx"
#include "following.hxx"
#include "library.h"
#include "spacings.h"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::materials {

struct Library : std::enable_shared_from_this<Library> {
    Library(const std::shared_ptr<Catalog>& listed, std::shared_ptr<scheduling::Queue> opened);

    std::shared_ptr<const Catalog> catalog;
    std::shared_ptr<scheduling::Queue> queue;
    material_layouts layouts{layouts_of(*queue)};

    auto device() const -> id<MTLDevice> { return queue->device(); }

    auto room() const -> std::uint64_t { return queue->memory().room(0U); }

private:
    static auto layouts_of(const scheduling::Queue& queue) -> material_layouts;
};

struct Stage_parts {
    std::uint32_t absent{};
    std::optional<std::uint32_t> join{};
    float span{};
};

struct Uploaded {
    id<MTLBuffer> buffer;
    std::vector<std::size_t> starts;

    auto offset(const Address& at) const -> std::size_t { return (at.list == 0U ? 0UZ : starts[at.list - 1U]) + at.offset; }
};

struct Question {
    Question(const std::string& name [[clang::lifetimebound]], const Record_bytes& bytes [[clang::lifetimebound]], Address place)
        : kernel{name}, record{bytes}, at{place} {}

    std::reference_wrapper<const std::string> kernel;
    std::reference_wrapper<const Record_bytes> record;
    Address at;
};

struct Program {
    Program(const Library& held, Built made, std::vector<field_node> described, Field_plan plan, std::vector<Stage_parts> stages, id<NSObject> _Nullable owner, std::vector<id<MTLTexture>> textures);

    std::shared_ptr<const Library> library;
    id<NSObject> _Nullable backing;
    std::vector<id<MTLTexture>> images;
    Graph surfaces;
    std::vector<field_node> fields MEANING("Fields of surfaces as the lowering reads them");
    Field_plan following MEANING("What is evaluated for each stage, and which of its controls still change over a surface");
    std::vector<Stage_parts> parts;
    bool losing;
    mutable std::mutex spacings_guard{};
    mutable std::shared_ptr<const std::vector<material_spacing>> spacings{};

    static auto make(const Library& held, Built made, id<NSObject> _Nullable owner, std::optional<std::span<const Stage_parts>> previous = {})
        -> std::expected<std::shared_ptr<const Program>, scheduling::Failure>;

    auto kernel(std::size_t index, bool loss) const -> scheduling::Kernel;

    auto width() const -> float {
        const auto widest = std::ranges::fold_left(surfaces.nodes, 0.0F, [](float held, const Node& node) static { return std::max(held, node.stage().width); });
        return widest > 0.0F ? widest : 1.0F;
    }

    template <typename... Stages>
    auto measures() const -> bool {
        return std::ranges::any_of(std::views::concat(surfaces.nodes, surfaces.fields), [](const Node& node) static { return (... || (node.stage().name == glz::name_v<Stages>)); });
    }

private:
    auto prepare() const -> std::expected<void, scheduling::Failure>;
};

}

struct material_program {
    std::shared_ptr<const graphics::materials::Program> state;
};

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARIES]

auto opened(Catalog& catalog, id<MTL4CommandQueue> _Nullable queue, std::span<const material_source> sources, scheduling::Opening opening)
    -> std::expected<std::shared_ptr<scheduling::Queue>, scheduling::Failure>;

auto on_device(const material_library& library [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Library>, scheduling::Failure>;

// --- [RESOURCES]

auto longest_side(const Library& library) -> std::uint32_t;

auto accepts(const Library& library, id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value = MTLDataTypeFloat, MTLTextureType type = MTLTextureType2D) -> bool;

auto accepts_rows(const Library& library, id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) -> bool;

auto pixel_type(MTLPixelFormat format) -> MTLDataType;

auto texel_bytes(MTLPixelFormat format) -> std::size_t;

MEANING("Levels from a longest side down to one texel") constexpr auto full_levels(std::size_t longest) -> std::size_t { return static_cast<std::size_t>(std::bit_width(longest)); }

MEANING("What a shader reads a texture by, 0 for none") inline auto handle_of(id<MTLTexture> _Nullable image) -> std::uint64_t {
    return scheduling::filled(image).transform([](id<MTLTexture> held) static { return std::bit_cast<std::uint64_t>(held.gpuResourceID); }).value_or(0U);
}

inline auto texture_of(const field_picture_slot& slot) -> id<MTLTexture> _Nullable {
#ifdef __OBJC__
    return (__bridge id<MTLTexture>)slot.texture;
#else
    return id<MTLTexture>{slot.texture};
#endif
}

inline auto independent(const std::ranges::random_access_range auto& outputs, const std::ranges::input_range auto&... inputs) -> bool {
    return std::ranges::all_of(std::views::enumerate(outputs), [&](const auto& entry) {
        const auto& [index, output] = entry;
        const auto separate = [&](id<MTLAllocation> _Nullable other) { return !graphics::scheduling::aliases(output, other); };
        return std::ranges::all_of(outputs | std::views::take(index), separate) && (... && std::ranges::all_of(inputs, separate));
    });
}

auto levels_of(id<MTLTexture> _Nullable texture, std::size_t first, std::size_t count = 1U, MTLTextureSwizzleChannels channels = MTLTextureSwizzleChannelsDefault) -> id<MTLTexture> _Nullable;

MEANING("Writes whole rows of a texture, from the one named on") auto fill(id<MTLTexture> texture, std::span<const std::byte> texels, std::size_t from = 0U) -> void;

auto read(id<MTLTexture> texture, std::span<std::byte> texels) -> void;

// --- [PROGRAMS]

auto stage_kernel(std::string name, bool varied, bool losing, const Stage_parts& parts = {}) -> scheduling::Kernel;

auto uploaded(const scheduling::Memory& memory, const Record_bytes& record) -> std::expected<Uploaded, scheduling::Failure>;

auto asked(const Library& library, std::span<const Question> questions, std::size_t size) -> std::expected<id<MTLBuffer> _Nullable, scheduling::Failure>;

}

#pragma clang assume_nonnull end
