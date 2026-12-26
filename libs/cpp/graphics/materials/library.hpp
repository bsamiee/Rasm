#pragma once

#include <objc/NSObjCRuntime.h>
#include <objc/objc.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <map>
#include <memory>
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

struct Listed {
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
    std::vector<material_entry> entries{
        names | std::views::transform([](const auto& named) static { return material_entry{.place = named.first.c_str(), .name = named.second.c_str()}; }) | std::ranges::to<std::vector>()
    };
};

struct Graph {
    Graph(std::vector<Node> held, std::size_t relieved)
        : nodes{std::move(held)}, formed{relieved} {}

    Graph(Graph&&) = delete;

    std::vector<Node> nodes;
    std::size_t formed;
    std::vector<material_node> described{nodes | std::views::transform([](const Node& node) static {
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
            .entries = node.entries.data(),
            .entry_count = node.entries.size(),
        };
    }) | std::ranges::to<std::vector>()};
    material_graph graph{.nodes = described.data(), .count = described.size(), .formed = formed};
};

}

struct material_library {
    std::unique_ptr<graphics::scheduling::Machine> machine;
    id<MTL4CommandQueue> queue;
    std::vector<std::unique_ptr<graphics::materials::Listed>> listings{};
    std::vector<std::unique_ptr<graphics::materials::Listed>> components{};
    std::vector<material_stage> stages{};
    std::vector<material_stage> parts{};
    std::vector<material_channel> channels{};
    std::deque<std::string> names{};
    std::map<std::string, material_field_kind> kinds{};

    auto device() const -> id<MTLDevice> { return machine->device(); }

    auto open(const material_shaders& source) -> std::expected<void, graphics::scheduling::Failure>;

    auto describe() -> void;

    auto listing(std::string_view name) const [[clang::lifetimebound]] -> std::optional<const graphics::materials::Listed&>;

    auto record(std::string_view name) const [[clang::lifetimebound]] -> std::optional<const graphics::materials::Listed&>;

    auto lanes(std::uint32_t property) const -> std::uint32_t;

    auto binding(const std::string& kernel, NSUInteger slot) const -> id<MTLBufferBinding> _Nullable;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace graphics::materials {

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

constexpr auto scalar_size(material_scalar scalar) -> std::size_t {
    return with_scalar(scalar, [](auto number) static { return sizeof number; });
}

auto named(std::span<const material_entry> entries) -> std::map<std::string, std::string>;

auto kept(const material_node& node) -> Node;

auto loaded(std::span<const std::byte> record, const material_parameter& parameter, std::size_t lane) -> double;

auto store(std::span<std::byte> record, material_scalar scalar, double value) -> void;

auto broken(const Listed& stage [[clang::lifetimebound]], std::span<const std::byte> record, std::span<const material_varying> varying) -> std::optional<const material_parameter&>;

inline auto file_at(const std::string& path) -> NSURL* {
    NSString* const located = @(path.c_str());
    return [NSURL fileURLWithPath:located];
}

inline constexpr auto borrowed = [](void* _Nullable texture) static->id<MTLTexture> _Nullable { return (__bridge id<MTLTexture>)texture; };

inline auto levels_of(id<MTLTexture> _Nullable texture, std::size_t first, std::size_t count = 1U) -> id<MTLTexture> _Nullable {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(first, count) slices:NSMakeRange(0U, 1U)];
}

auto library_of(const material_program& program) -> material_library&;

inline auto answered(std::optional<const material_error* _Nullable&> error, std::expected<void, graphics::scheduling::Failure> outcome) noexcept -> material_status {
    constexpr std::array statuses{
        material_status_done, material_status_failed, material_status_invalid, material_status_missing, material_status_unsupported, material_status_out_of_memory, material_status_stalled
    };
    return graphics::scheduling::answered(error, std::move(outcome), statuses);
}

}

#pragma clang assume_nonnull end
