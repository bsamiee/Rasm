#pragma once

#if !__has_feature(objc_arc)
#error "Material baking requires Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <memory>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "appearance.hpp"
#include "graphics/materials/interface.h"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/kernel.h"
#include "metal/compute.hpp"

namespace test::material {

// --- [TYPES] ---------------------------------------------------------------------------

struct Region {
    std::array<float, 2> origin{};
    float texel{};
    std::uint32_t width{};
    std::uint32_t height{};
    float overlap{};
    bool tiles{};
    shading_kernel_origin first{};
    std::uint32_t source_width{};
    std::uint32_t source_height{};
    std::uint32_t reduction{1U};
    std::uint64_t row_mask{(std::uint64_t{1} << material_texel_rows) - 1U};
    scheduling_pace pace{};
};

struct Node {
    std::string stage;
    std::string text;
};

struct Baked {
    static constexpr std::size_t lanes = sizeof(material_texel) / sizeof(float);
    static constexpr std::size_t row = sizeof(packed_float4) / sizeof(float);

    Region region;
    std::vector<float> values;

    auto at(std::size_t property, std::size_t x, std::size_t y) const -> float {
        const std::size_t slice = material_row_slice(region.row_mask, static_cast<std::uint32_t>(property / row));
        return values[((slice * region.height + y) * region.width + x) * row + property % row];
    }
};

struct Answer {
    material_status status;
    std::string message;
};

class Library {
public:
    static auto open(std::span<const std::filesystem::path> beside = {}) -> std::expected<Library, metal::Compute_error>;

    auto handle() const [[clang::lifetimebound]] -> material_library&;
    auto stages() const [[clang::lifetimebound]] -> std::span<const material_stage>;
    auto channels() const [[clang::lifetimebound]] -> std::span<const material_channel>;
    auto usage() const -> scheduling_usage;
    auto chain(std::string_view name) const -> std::expected<std::vector<Node>, metal::Compute_error>;
    auto design(std::span<const Node> chain) const -> std::expected<std::shared_ptr<material_design>, metal::Compute_error>;
    auto program(std::span<const Node> chain) const -> std::expected<std::shared_ptr<material_program>, metal::Compute_error>;
    auto appearance(std::span<const Node> chain) const -> std::expected<appearance::Appearance, metal::Compute_error>;

private:
    explicit Library(std::shared_ptr<material_library> library);

    std::shared_ptr<material_library> library_;
    std::vector<material_stage> stages_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Item>
auto span_of(const Item* _Nullable first, std::size_t count) -> std::span<const Item> {
#pragma clang unsafe_buffer_usage begin
    return {first, count};
#pragma clang unsafe_buffer_usage end
}

auto answer(std::invocable<const material_error* _Nullable* _Nonnull> auto call) -> Answer {
    const material_error* error = nullptr;
    const material_status status = std::invoke(call, &error);
    const std::unique_ptr<const material_error, std::constant_wrapper<material_error_destroy>> held{error};
    return {.status = status, .message = held ? held->message : ""};
}

auto accepted(const Answer& given) -> std::expected<void, metal::Compute_error>;

template <typename Made, auto Destroy>
auto made(auto create) -> std::expected<std::shared_ptr<Made>, metal::Compute_error> {
    Made* value = nullptr;
    return accepted(answer([&](const material_error* _Nullable* _Nonnull error) { return create(&value, error); })).transform([&] { return std::shared_ptr<Made>{value, Destroy}; });
}

auto node_of(const material_stage& stage, const material_preset& preset, std::string_view rest = {}) -> Node;

auto target_for(Region region) -> std::expected<id<MTLTexture>, metal::Compute_error>;

auto bake(material_program& program, Region region, id<MTLTexture> _Nonnull output, const material_environment& environment = {}) -> std::expected<void, metal::Compute_error>;

auto bake(material_program& program, Region region, const material_environment& environment = {}) -> std::expected<Baked, metal::Compute_error>;

auto sample(material_program& program, std::size_t count) -> std::expected<std::vector<packed_float4>, metal::Compute_error>;

auto color_and_roughness(const Baked& baked, std::size_t x, std::size_t y) -> std::array<float, 4>;

}
