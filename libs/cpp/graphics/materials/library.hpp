#pragma once

#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLTexture.h>
#include <objc/NSObjCRuntime.h>
#include <objc/objc.h>

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "bake.h"
#include "catalog.hpp"
#include "design.hpp"
#include "graphics/imaging/pixel_format.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "materials.h"
#include "preview.h"
#include "program.h"
#include "records.hpp"
#include "stage.h"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

namespace graphics::materials {

struct Library : std::enable_shared_from_this<Library> {
    Library(std::shared_ptr<const Catalog> listed, std::unique_ptr<scheduling::Machine> owner, id<MTL4CommandQueue> commands)
        : catalog{std::move(listed)}, machine{std::move(owner)}, queue{commands}, state_size{stride("material_placed", 4U)}, share_size{stride("material_varied", 6U)} {}

    std::shared_ptr<const Catalog> catalog;
    std::unique_ptr<scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    std::size_t state_size;
    std::size_t share_size;

    auto device() const -> id<MTLDevice> { return machine->device(); }

    auto longest_side() const -> std::uint32_t { return [device() supportsFamily:MTLGPUFamilyApple10] ? 32768U : 16384U; }

    auto accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value = MTLDataTypeFloat, MTLTextureType type = MTLTextureType2D) const -> bool;

    auto rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool;

    auto stride(const std::string& kernel, NSUInteger slot) const -> std::size_t;
};

struct Baked_maps {
    material_maps maps{};
    id<MTLTexture> _Nullable rows;
};

}

struct material_library {
    std::shared_ptr<const graphics::materials::Catalog> catalog;
    std::shared_ptr<const graphics::materials::Library> state;
};

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARIES]

auto opened(id<MTLDevice> _Nullable device, std::span<const material_shaders> sources, const std::string& archives, std::uint64_t digest)
    -> std::expected<std::unique_ptr<material_library>, scheduling::Failure>;

auto on_device(const material_library& library [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Library>, scheduling::Failure>;

// --- [RESOURCES]

inline auto pixel_type(MTLPixelFormat format) -> MTLDataType { return pixel_format_layout(format, MTLBlitOptionNone).sampled; }

inline auto file_at(const std::string& path) -> NSURL* {
    NSString* const located = @(path.c_str());
    return [NSURL fileURLWithPath:located];
}

inline constexpr auto borrowed = [](void* _Nullable texture) static->id<MTLTexture> _Nullable { return (__bridge id<MTLTexture>)texture; };

inline auto available(id<MTLDevice> device) -> std::uint64_t { return std::saturating_sub<std::uint64_t>(device.recommendedMaxWorkingSetSize, device.currentAllocatedSize); }

inline auto independent(const std::ranges::random_access_range auto& outputs, const std::ranges::input_range auto&... inputs) -> bool {
    return std::ranges::all_of(std::views::enumerate(outputs), [&](const auto& entry) {
        const auto& [index, output] = entry;
        const auto separate = [&](id<MTLAllocation> _Nullable other) { return !graphics::scheduling::aliases(output, other); };
        return std::ranges::all_of(outputs | std::views::take(index), separate) && (... && std::ranges::all_of(inputs, separate));
    });
}

inline auto levels_of(id<MTLTexture> _Nullable texture, std::size_t first, std::size_t count = 1U, MTLTextureSwizzleChannels channels = MTLTextureSwizzleChannelsDefault) -> id<MTLTexture> _Nullable {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(first, count) slices:NSMakeRange(0U, 1U) swizzle:channels];
}

// --- [PROGRAMS]

inline constexpr std::string_view weathering_stage = "material_weathering";

inline auto stage_kernel(const std::string& stage, bool varied, bool losing = false) -> scheduling::Kernel {
    return {
        .name = stage,
        .constants = {{.index = 0U, .value = static_cast<std::uint32_t>(varied), .type = MTLDataTypeBool}, {.index = 3U, .value = static_cast<std::uint32_t>(losing), .type = MTLDataTypeBool}}
    };
}

struct Program {
    Program(const Library& held, Built made, id _Nullable owner)
        : library{held.shared_from_this()}, backing{owner}, surfaces{std::move(made.nodes), std::move(made.fields), made.formed} {}

    std::shared_ptr<const Library> library;
    id _Nullable backing;
    Graph surfaces;
    std::vector<id<MTLTexture>> images{std::views::concat(surfaces.nodes, surfaces.fields) | std::views::transform([](const Node& node) static {
        return node.made.pictures | std::views::transform([&node](const Picture_slot& slot) { return borrowed(got<field_picture_slot>(node.made.at(slot.at)).texture); });
    }) | std::views::join | std::ranges::to<std::vector>()};
    std::vector<std::vector<std::size_t>> upstream{std::views::indices(surfaces.nodes.size() + 1U) | std::views::transform([this](std::size_t surface) {
        std::vector<bool> used(surface + 1U);
        used[surface] = true;
        std::ranges::for_each(std::views::indices(surface) | std::views::reverse, [&](std::size_t index) {
            const auto& node = surfaces.nodes[index];
            used[node.before] = used[node.before] || used[index + 1U];
            used[node.second] = used[node.second] || used[index + 1U];
        });
        return std::views::indices(surface) | std::views::filter([&](std::size_t index) { return used[index + 1U]; }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>()};
    std::vector<std::size_t> slots{[this] {
        const auto count = surfaces.nodes.size();
        auto last = std::views::indices(count + 1U) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::enumerate(surfaces.nodes), [&](const auto& stage) {
            const auto& [index, node] = stage;
            const auto use = static_cast<std::size_t>(index) + 1U;
            last[node.before] = use;
            last[node.second] = node.second != 0U ? use : last[node.second];
        });
        std::vector<std::size_t> used{};
        std::vector<std::size_t> planned{};
        planned.reserve(last.size());
        std::ranges::for_each(std::views::enumerate(last), [&](const auto& life) {
            const auto& [index, until] = life;
            const auto free = std::ranges::find_if(used, [&](std::size_t end) { return end < static_cast<std::size_t>(index); });
            planned.push_back(static_cast<std::size_t>(free - used.begin()));
            auto& slot = free != used.end() ? *free : used.emplace_back();
            slot = until;
        });
        return planned;
    }()};

    auto measures(std::same_as<const char*> auto... stages) const -> bool {
        return std::ranges::any_of(std::views::concat(surfaces.nodes, surfaces.fields), [=](const Node& node) { return (... || (node.stage == stages)); });
    }
};

auto library_of(const material_program& program [[clang::lifetimebound]]) -> const Library&;

auto compile_program(const Library& library, Built made, id _Nullable backing = nil)
    -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, scheduling::Failure>;

auto baked(const material_program& program, const material_bake& bake, float footprint = 0.0F) -> std::expected<void, graphics::scheduling::Failure>;

auto encoded(const material_program& program, const material_bake& bake, id<MTLCommandBuffer> commands) -> std::expected<void, graphics::scheduling::Failure>;

auto rasterized(const material_program& program, const material_domain& domain, scheduling_pace pace, std::uint64_t wanted) -> std::expected<Baked_maps, graphics::scheduling::Failure>;

}

struct material_program {
    std::shared_ptr<const graphics::materials::Program> state;
};

#pragma clang assume_nonnull end
