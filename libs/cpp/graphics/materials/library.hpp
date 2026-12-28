#pragma once

#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLTexture.h>
#include <objc/NSObjCRuntime.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <limits>
#include <map>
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
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "materials.h"
#include "preview.h"
#include "program.h"
#include "stage.h"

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

    auto rows(id<MTLTexture> _Nullable texture, std::uint64_t mask, MTLTextureUsage usage) const -> bool;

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
    std::shared_ptr<const graphics::materials::Library> state;
};

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

template <typename Visit>
constexpr auto with_scalar(material_scalar scalar, Visit visit) {
    switch (scalar) {
#define MATERIAL_VISIT(name, type) \
    case material_scalar_##name: \
        return visit.template operator()<type>();
        MATERIAL_SCALARS(MATERIAL_VISIT)
#undef MATERIAL_VISIT
    }
    __builtin_verbose_trap("material_scalar", "the scalar is no enumerator");
}

inline auto end_of(const auto& control) -> std::size_t { return control.offset + std::size_t{control.lanes} * material_scalar_size(control.scalar); }

constexpr auto limits_of(material_scalar scalar) -> Scalar_limits {
    return with_scalar(scalar,
        []<typename Number> static { return Scalar_limits{.least = static_cast<double>(std::numeric_limits<Number>::lowest()), .most = static_cast<double>(std::numeric_limits<Number>::max())}; });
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

inline constexpr std::string_view weathering_stage = "material_weathering";

inline auto stage_kernel(const std::string& stage, bool varied) -> scheduling::Kernel {
    return {.name = stage, .constants = {{.index = 0U, .value = static_cast<std::uint32_t>(varied), .type = MTLDataTypeBool}}};
}

struct Program {
    Program(const Library& held, std::vector<Node> nodes, std::size_t formed, id _Nullable owner)
        : library{held.shared_from_this()}, backing{owner}, surfaces{std::move(nodes), formed} {}

    std::shared_ptr<const Library> library;
    id _Nullable backing;
    Graph surfaces;
    std::vector<std::shared_ptr<scheduling::Timing>> timings{
        surfaces.nodes | std::views::transform([](const Node&) static { return std::make_shared<scheduling::Timing>(); }) | std::ranges::to<std::vector>()
    };
    std::vector<id<MTLTexture>> images{surfaces.nodes | std::views::transform(&Node::varying) | std::views::join | std::views::transform([](const material_varying& control) static {
        return scheduling::filled(borrowed(control.field.image));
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

    auto fields(auto... kinds) const {
        return surfaces.nodes | std::views::transform(&Node::varying) | std::views::join | std::views::transform(&material_varying::field) | std::views::filter([=](const material_field& field) {
            return (... || (field.kind == kinds));
        });
    }
};

auto library_of(const material_program& program [[clang::lifetimebound]]) -> const Library&;

auto compile_program(const Library& library, std::vector<Node> nodes, std::size_t formed, id _Nullable backing = nil)
    -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, graphics::scheduling::Failure>;

auto baked(const material_program& program, const material_bake& bake, float footprint = 0.0F) -> std::expected<void, graphics::scheduling::Failure>;

auto encoded(const material_program& program, const material_bake& bake, id<MTLCommandBuffer> commands) -> std::expected<void, graphics::scheduling::Failure>;

auto rasterized(const material_program& program, const material_domain& domain, scheduling_pace pace, std::uint64_t wanted) -> std::expected<Baked_maps, graphics::scheduling::Failure>;

// --- [DIAGNOSTICS]

inline auto answered(std::optional<const material_error* _Nullable&> error, std::expected<void, graphics::scheduling::Failure> outcome) noexcept -> material_status {
    constexpr std::array statuses{
        material_status_done, material_status_failed, material_status_invalid, material_status_missing, material_status_unsupported, material_status_out_of_memory, material_status_stalled
    };
    return graphics::scheduling::answered(error, std::move(outcome), statuses);
}

}

struct material_program {
    std::shared_ptr<const graphics::materials::Program> state;
};

#pragma clang assume_nonnull end
