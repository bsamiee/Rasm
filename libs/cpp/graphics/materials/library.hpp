#pragma once

#import <Metal/MTLTexture.h>
#include <objc/NSObjCRuntime.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/materials/bake.h"
#include "graphics/materials/materials.h"
#include "graphics/materials/preview.h"
#include "graphics/materials/program.h"
#include "graphics/materials/stage.h"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

struct material_error {
    material_status status;
    std::string message{};
    std::string place{};
};

namespace graphics::materials {

struct Scalar_limits {
    double least;
    double most;
};

struct Record_definition {
    NSDictionary<NSString*, id>* _Nullable definition;
    std::string name;
    std::size_t size;
    std::uint32_t surfaces;
    material_role role;
    float width;
    std::deque<std::string> text{};
    std::deque<std::vector<material_case>> cases{};
    std::deque<std::vector<std::byte>> records{};
    std::deque<std::vector<material_entry>> entries{};
    std::vector<material_parameter> parameters{};
    std::vector<std::string> enumerations{};
    std::vector<material_preset> presets{};
    std::vector<material_member> members{};

    auto preset(std::string_view wanted) const [[clang::lifetimebound]] -> std::optional<const material_preset&>;
};

struct Node {
    std::string stage;
    std::vector<std::byte> record;
    std::vector<material_varying> varying{};
    std::uint32_t before{};
    std::uint32_t second{};
    std::string base{};
    std::string name{};
    std::map<std::string, std::string> names{};
};

struct Graph {
    Graph(std::vector<Node> held, std::size_t relieved)
        : nodes{std::move(held)}, formed{relieved} {}

    Graph(Graph&&) = delete;

    std::vector<Node> nodes;
    std::size_t formed;
    std::vector<std::vector<material_entry>> entries{nodes | std::views::transform([](const Node& node) static {
        return node.names | std::views::transform([](const auto& row) static { return material_entry{.place = row.first.c_str(), .name = row.second.c_str()}; }) | std::ranges::to<std::vector>();
    }) | std::ranges::to<std::vector>()};
    std::vector<material_node> described{std::views::zip(nodes, entries) | std::views::transform([](const auto& pair) static {
        const auto& [node, row] = pair;
        return material_node{
            .stage = node.stage.c_str(),
            .record = node.record.data(),
            .size = node.record.size(),
            .varying = node.varying.data(),
            .varying_count = node.varying.size(),
            .before = node.before,
            .second = node.second,
            .base = node.base.empty() ? nullptr : node.base.c_str(),
            .name = node.name.empty() ? nullptr : node.name.c_str(),
            .entries = row.data(),
            .entry_count = row.size(),
        };
    }) | std::ranges::to<std::vector>()};
    material_graph graph{.nodes = described.data(), .count = described.size(), .formed = formed};
};

struct Library : std::enable_shared_from_this<Library> {
    Library(std::unique_ptr<graphics::scheduling::Machine> owner, id<MTL4CommandQueue> commands)
        : machine{std::move(owner)}, queue{commands} {}

    std::unique_ptr<graphics::scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    std::vector<std::unique_ptr<graphics::materials::Record_definition>> listings{};
    std::vector<std::unique_ptr<graphics::materials::Record_definition>> components{};
    std::map<std::string_view, const Record_definition*> records{};
    std::vector<material_stage> stages{};
    std::vector<material_stage> parts{};
    NSArray<NSDictionary<NSString*, id>*>* _Nullable channel_definition{};
    std::vector<material_channel> channels{};
    std::deque<std::string> names{};
    std::map<std::string, material_field_kind> kinds{};
    std::size_t state_size{};
    std::size_t share_size{};

    auto device() const -> id<MTLDevice> { return machine->device(); }

    auto longest_side() const -> std::uint32_t { return [device() supportsFamily:MTLGPUFamilyApple10] ? 32768U : 16384U; }

    auto accepts(id<MTLTexture> _Nullable texture, MTLTextureUsage usage, MTLDataType value = MTLDataTypeFloat, MTLTextureType type = MTLTextureType2D) const -> bool;

    auto rows(id<MTLTexture> _Nullable texture, std::uint32_t mask, MTLTextureUsage usage) const -> bool;

    auto open(const material_shaders& source) -> std::expected<void, graphics::scheduling::Failure>;

    auto describe() -> std::expected<void, graphics::scheduling::Failure>;

    auto listing(std::string_view name) const [[clang::lifetimebound]] -> std::optional<const graphics::materials::Record_definition&>;

    auto record(std::string_view name) const [[clang::lifetimebound]] -> std::optional<const graphics::materials::Record_definition&>;

    auto lanes(std::uint32_t property) const -> std::uint32_t;

    auto controls(const graphics::materials::Record_definition& stage, std::span<const material_varying> varying) const -> std::expected<void, graphics::scheduling::Failure>;

    auto stride(const std::string& kernel, NSUInteger slot) const -> std::size_t;
};

struct Baked_maps {
    material_maps maps{};
    id<MTLTexture> _Nullable rows;
};

}

struct material_library {
    std::shared_ptr<graphics::materials::Library> state;
};

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

template <typename Visit>
constexpr auto with_scalar(material_scalar scalar, Visit visit) -> std::invoke_result_t<Visit, float> {
    switch (scalar) {
    case material_scalar_float32:
        return std::invoke(visit, float{});
    case material_scalar_uint32:
        return std::invoke(visit, std::uint32_t{});
    case material_scalar_int32:
        return std::invoke(visit, std::int32_t{});
    case material_scalar_uint16:
        return std::invoke(visit, std::uint16_t{});
    case material_scalar_uint8:
        return std::invoke(visit, std::uint8_t{});
    }
    __builtin_verbose_trap("material_scalar", "the scalar is no enumerator");
}

inline auto end_of(const auto& control) -> std::size_t { return control.offset + std::size_t{control.lanes} * material_scalar_size(control.scalar); }

constexpr auto limits_of(material_scalar scalar) -> Scalar_limits {
    return with_scalar(scalar, [](auto number) static {
        return Scalar_limits{.least = static_cast<double>(std::numeric_limits<decltype(number)>::lowest()), .most = static_cast<double>(std::numeric_limits<decltype(number)>::max())};
    });
}

auto named(std::span<const material_entry> entries) -> std::map<std::string, std::string>;

auto kept(const material_node& node) -> Node;

auto loaded(std::span<const std::byte> record, const material_parameter& parameter, std::size_t lane) -> double;

auto store(std::span<std::byte> record, material_scalar scalar, double value) -> void;

auto broken(const Record_definition& stage [[clang::lifetimebound]], std::span<const std::byte> record, std::span<const material_varying> varying) -> std::optional<const material_parameter&>;

// --- [RESOURCES]

auto pixel_type(MTLPixelFormat format) -> MTLDataType;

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

auto library_of(const material_program& program) -> Library&;

auto compile_program(Library& library, std::vector<Node> nodes, std::size_t formed)
    -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, graphics::scheduling::Failure>;

auto rasterized(const material_program& program, const material_domain& domain, scheduling_pace pace, std::uint32_t wanted) -> std::expected<Baked_maps, graphics::scheduling::Failure>;

// --- [DIAGNOSTICS]

inline auto answered(std::optional<const material_error* _Nullable&> error, std::expected<void, graphics::scheduling::Failure> outcome) noexcept -> material_status {
    constexpr std::array statuses{
        material_status_done, material_status_failed, material_status_invalid, material_status_missing, material_status_unsupported, material_status_out_of_memory, material_status_stalled
    };
    return graphics::scheduling::answered(error, std::move(outcome), statuses);
}

}

#pragma clang assume_nonnull end
