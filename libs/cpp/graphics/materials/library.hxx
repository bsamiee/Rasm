#pragma once

#include <Metal/Metal.h>
#include <glaze/core/meta.hpp>
#include <objc/NSObjCRuntime.h>
#include <objc/objc.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "catalog.hxx"
#include "data/parameters/parameter.h"
#include "design.h"
#include "design.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/fields/pictures.h"
#include "library.h"
#include "loss.h"
#include "processor/layouts.hxx"
#include "spacings.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::materials {

struct Library : std::enable_shared_from_this<Library> {
    Library(std::shared_ptr<const Catalog> listed, std::shared_ptr<scheduling::Queue> opened)
        : catalog{std::move(listed)}, queue{std::move(opened)} {}

    std::shared_ptr<const Catalog> catalog;
    std::shared_ptr<scheduling::Queue> queue;
    material_layouts layouts{layouts_of(*queue)};
    std::map<std::string, material_loss, std::less<>> losses{found_losses()};

    auto device() const -> id<MTLDevice> { return queue->device(); }

    auto room() const -> std::uint64_t { return queue->memory().room(0U); }

#ifdef __OBJC__
    auto longest_side() const -> std::uint32_t;
    auto accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value = MTLDataTypeFloat, MTLTextureType type = MTLTextureType2D) const -> bool;
#else
    static auto longest_side() -> std::uint32_t;
    static auto accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value = MTLDataTypeFloat, MTLTextureType type = MTLTextureType2D) -> bool;
#endif

    auto rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool;

    auto loss_of(std::string_view stage) const -> material_loss;

private:
    static auto layouts_of(const scheduling::Queue& queue) -> material_layouts;
    auto found_losses() const -> std::map<std::string, material_loss, std::less<>>;
};

}

struct material_library {
    std::shared_ptr<const graphics::materials::Catalog> catalog;
    std::shared_ptr<const graphics::materials::Library> state;
};

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARIES]

auto opened(id<MTL4CommandQueue> _Nullable queue, std::span<const material_source> sources, scheduling::Opening opening) -> std::expected<std::unique_ptr<material_library>, scheduling::Failure>;

auto on_device(const material_library& library [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Library>, scheduling::Failure>;

// --- [RESOURCES]

auto pixel_type(MTLPixelFormat format) -> MTLDataType;

auto texel_bytes(MTLPixelFormat format) -> std::size_t;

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

inline auto lost_kernel(const std::string& stage, material_loss kind) -> std::string { return stage + (kind == material_loss_broken ? "_moved" : "_lost"); }

inline constexpr auto absent_constant = 2U;

struct Stage_parts {
    material_loss loss{material_loss_none};
    std::uint32_t absent{};
    std::optional<scheduling::Constant> join{};
};

inline auto stage_kernel(std::string name, bool varied, bool losing, Stage_parts parts = {}) -> scheduling::Kernel {
    const auto stated = [](std::uint32_t index, bool holds) static { return scheduling::Constant{.index = index, .value = static_cast<std::uint32_t>(holds), .type = scheduling_constant_type_bool}; };
    const auto constants = [&](bool fields, std::uint32_t mask, bool history) {
        std::vector<scheduling::Constant> values{stated(0U, fields), stated(1U, fields), {.index = absent_constant, .value = mask}, stated(3U, history)};
        values.append_range(parts.join);
        return values;
    };
    return {.name = std::move(name), .constants = constants(varied, parts.absent, losing), .omitted = absent_constant, .general = constants(true, 0U, true)};
}

auto stage_parts(const Library& library, const Node& node) -> Stage_parts;

auto parts_in(const Library& library, const Node& node) -> std::vector<Part>;

auto pictured(std::vector<Node> nodes, std::vector<id<MTLTexture>>& images) -> std::vector<Node>;

auto shows(const Library& library, const Node& node) -> std::expected<void, scheduling::Failure>;

auto states(const Library& library, const Node& node) -> std::expected<void, scheduling::Failure>;

struct Uploaded {
    id<MTLBuffer> buffer;
    std::vector<std::size_t> starts;

    auto offset(const Address& at) const -> std::size_t { return (at.list == 0U ? 0UZ : starts[at.list - 1U]) + at.offset; }
};

auto uploaded(const scheduling::Memory& memory, const Record_bytes& record) -> std::expected<Uploaded, scheduling::Failure>;

struct Question {
    std::string kernel;
    std::reference_wrapper<const Record_bytes> record;
    Address at;
};

auto asked(const Library& library, std::span<const Question> questions, std::size_t size) -> std::expected<id<MTLBuffer> _Nullable, scheduling::Failure>;

auto spans_of(const Library& library, std::span<const Node> nodes) -> std::expected<std::vector<float>, scheduling::Failure>;

struct Program {
    Program(const Library& held, Built made, std::vector<float> stated, id<NSObject> _Nullable owner)
        : library{held.shared_from_this()},
          backing{std::move(owner)},
          surfaces{pictured(std::move(made.nodes), images), pictured(std::move(made.fields), images), made.formed, made.seed},
          spans{std::move(stated)} {}

    std::shared_ptr<const Library> library;
    id<NSObject> _Nullable backing;
    std::vector<id<MTLTexture>> images{};
    Graph surfaces;
    std::vector<float> spans;
    std::vector<Stage_parts> parts{surfaces.nodes | std::views::transform([this](const Node& node) { return stage_parts(*library, node); }) | std::ranges::to<std::vector>()};
    bool losing{
        std::ranges::any_of(parts, [](const Stage_parts& stage) static { return stage.loss != material_loss_none; }) || std::ranges::any_of(spans, [](float span) static { return span > 0.0F; })
    };
    mutable std::mutex spacings_guard{};
    mutable std::shared_ptr<const std::vector<material_spacing>> spacings{};

    auto prepare() const -> std::expected<void, scheduling::Failure>;

    auto kernel(std::size_t index, bool varied, bool loss) const -> scheduling::Kernel {
        const auto& stage = surfaces.nodes[index].stage;
        return stage_kernel(loss ? lost_kernel(stage, parts[index].loss) : stage, varied, losing, parts[index]);
    }

    auto width() const -> float {
        constexpr auto unstated = 1.0F;
        const auto widest = std::ranges::fold_left(surfaces.nodes, 0.0F, [this](float held, const Node& node) {
            const auto definition = library->catalog->record(node.stage);
            return definition ? std::max(held, definition->width) : held;
        });
        return widest > 0.0F ? widest : unstated;
    }

    template <typename... Stages>
    auto measures() const -> bool {
        return std::ranges::any_of(std::views::concat(surfaces.nodes, surfaces.fields), [](const Node& node) static { return (... || (node.stage == glz::name_v<Stages>)); });
    }
};

auto library_of(const material_program& program [[clang::lifetimebound]]) -> const Library&;

auto compile_program(const Library& library, Built made, id<NSObject> _Nullable backing = nil)
    -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, scheduling::Failure>;

}

struct material_program {
    std::shared_ptr<const graphics::materials::Program> state;
};

#pragma clang assume_nonnull end
