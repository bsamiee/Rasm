#pragma once

#include <Metal/Metal.h>
#include <objc/NSObjCRuntime.h>
#include <objc/objc.h>

#include <algorithm>
#include <concepts>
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

#include "bake.h"
#include "catalog.hxx"
#include "design.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/fields/pictures.h"
#include "loss.h"
#include "records.hxx"
#include "spacings.h"
#include "stage.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::materials {

struct Library : std::enable_shared_from_this<Library> {
    Library(std::shared_ptr<const Catalog> listed, std::shared_ptr<scheduling::Queue> opened)
        : catalog{std::move(listed)}, queue{std::move(opened)}, state_size{stride("material_placed", 4U)}, losses{found_losses()} {}

    std::shared_ptr<const Catalog> catalog;
    std::shared_ptr<scheduling::Queue> queue;
    std::size_t state_size;
    std::map<std::string, material_loss, std::less<>> losses;

    auto device() const -> id<MTLDevice> { return queue->device(); }

    auto room() const -> std::uint64_t { return queue->memory().room(0U); }

    auto longest_side() const -> std::uint32_t;

    auto accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value = MTLDataTypeFloat, MTLTextureType type = MTLTextureType2D) const -> bool;

    auto rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool;

    auto stride(const std::string& kernel, NSUInteger slot) const -> std::size_t;

    auto loss_of(std::string_view stage) const -> material_loss;

private:
    auto measured_loss(const std::string& stage) const -> material_loss;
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

inline constexpr std::string_view weathering_stage = "material_weathering";
inline constexpr std::string_view contribution_record = "material_contribution";
inline constexpr std::string_view adjustment_stage = "material_adjustment";

inline auto lost_kernel(const std::string& stage) -> std::string { return stage + "_lost"; }

inline constexpr auto absent_constant = 2U;

struct Stage_parts {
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

auto pictured(std::vector<Node> nodes) -> std::vector<Node>;

auto shows(const Library& library, const Node& node) -> std::expected<void, scheduling::Failure>;

auto states(const Library& library, const Node& node) -> std::expected<void, scheduling::Failure>;

auto uploaded(const scheduling::Memory& memory, const Record_bytes& record) -> std::expected<id<MTLBuffer>, scheduling::Failure>;

struct Question {
    std::string kernel;
    Record_bytes record;
    Address at;
};

auto asked(const Library& library, std::span<const Question> questions, std::size_t size) -> std::expected<id<MTLBuffer> _Nullable, scheduling::Failure>;

auto spans_of(const Library& library, std::span<const Node> nodes) -> std::expected<std::vector<float>, scheduling::Failure>;

auto remembers(const Library& library, std::span<const Node> nodes, std::span<const float> spans) -> bool;

auto prepare(const Library& library, std::span<const Node> nodes, std::span<const float> spans) -> std::expected<void, scheduling::Failure>;

struct Program {
    Program(const Library& held, Built made, std::vector<float> stated, id<NSObject> _Nullable owner)
        : library{held.shared_from_this()}, backing{std::move(owner)}, surfaces{pictured(std::move(made.nodes)), pictured(std::move(made.fields)), made.formed, made.seed}, spans{std::move(stated)} {}

    std::shared_ptr<const Library> library;
    id<NSObject> _Nullable backing;
    Graph surfaces;
    std::vector<float> spans;
    std::vector<id<MTLTexture>> images{std::views::concat(surfaces.nodes, surfaces.fields) | std::views::transform([](const Node& node) static {
        return node.made.pictures | std::views::transform([&node](const Picture_slot& slot) { return texture_of(got<field_picture_slot>(node.made.at(slot.at))); });
    }) | std::views::join | std::ranges::to<std::vector>()};
    std::vector<Stage_parts> parts{surfaces.nodes | std::views::transform([this](const Node& node) { return stage_parts(*library, node); }) | std::ranges::to<std::vector>()};
    mutable std::mutex spacings_guard{};
    mutable std::shared_ptr<const std::vector<material_spacing>> spacings{};

    auto width() const -> float {
        constexpr auto unstated = 1.0F;
        const auto widest = std::ranges::fold_left(surfaces.nodes, 0.0F, [this](float held, const Node& node) {
            const auto definition = library->catalog->record(node.stage);
            return definition ? std::max(held, definition->width) : held;
        });
        return widest > 0.0F ? widest : unstated;
    }

    auto measures(std::same_as<const char*> auto... stages) const -> bool {
        return std::ranges::any_of(std::views::concat(surfaces.nodes, surfaces.fields), [=](const Node& node) { return (... || (node.stage == stages)); });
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
