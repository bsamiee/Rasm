#pragma once

#include <array>
#include <bitset>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <memory>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#import <Metal/Metal.h>

#include "graphics/materials/interface.h"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/shading/kernel.h"
#include "metal/compute.hxx"

#include "answers.hxx"
#include "appearance.hxx"

namespace test::material {

// --- [TYPES] ---------------------------------------------------------------------------

struct Region {
    std::array<float, 2> origin{};
    float texel{};
    std::uint32_t width{};
    std::uint32_t height{width};
    float overlap{};
    bool tiles{};
    shading_kernel_origin first{};
    std::uint32_t reduction{1U};
    std::uint32_t source_width{first.x + width * reduction};
    std::uint32_t source_height{first.y + height * reduction};
    std::uint64_t row_mask{std::bitset<material_texel_rows>{}.set().to_ullong()};
    scheduling_pace pace{};
};

struct Baked {
    static constexpr std::size_t lanes = sizeof(material_texel) / sizeof(float);
    static constexpr std::size_t row = sizeof(packed_float4) / sizeof(float);

    Region region;
    std::vector<float> values;

    auto at(std::size_t property, std::size_t index) const -> float {
        const std::size_t slice = material_row_slice(region.row_mask, static_cast<std::uint32_t>(property / row));
        return values[(slice * region.height * region.width + index) * row + property % row];
    }

    auto at(std::size_t property, std::size_t x, std::size_t y) const -> float { return at(property, y * region.width + x); }

    auto color_and_roughness(std::size_t index) const -> std::array<float, 4>;
};

class Library {
public:
    static auto open(std::span<const std::filesystem::path> beside = {}) -> std::expected<Library, metal::Compute_error>;

    auto device() const -> id<MTLDevice> _Nonnull { return device_; }

    auto stages() const [[clang::lifetimebound]] {
        return listed(*library_, material_library_stages_read)
               | std::views::filter([](const material_stage& stage) static { return stage.role != material_role_part && stage.role != material_role_field; });
    }

    auto channels() const [[clang::lifetimebound]] -> std::span<const material_channel> { return listed(*library_, material_library_channels_read); }

    auto usage() const -> scheduling_usage;

    auto compile(std::string_view text) const -> std::expected<std::shared_ptr<material_program>, metal::Compute_error>;
    auto program(std::string_view name) const -> std::expected<std::shared_ptr<material_program>, metal::Compute_error>;
    auto lighting(const material_light_sources& rig) const -> std::expected<std::shared_ptr<material_lighting>, metal::Compute_error>;
    auto scene(std::span<const material_shape> shapes) const -> std::expected<std::shared_ptr<material_scene>, metal::Compute_error>;

    auto target_for(Region region, MTLTextureUsage usage = MTLTextureUsageShaderWrite) const -> std::expected<id<MTLTexture>, metal::Compute_error>;
    auto bake(material_program& program, Region region, const material_environment& environment = {}) const -> std::expected<Baked, metal::Compute_error>;
    auto appearance(std::string_view name) const -> std::expected<appearance::Appearance, metal::Compute_error>;

private:
    id<MTLDevice> _Nonnull device_;
    std::shared_ptr<material_library> library_;

    Library(id<MTLDevice> _Nonnull device, std::shared_ptr<material_library> library)
        : device_{device}, library_{std::move(library)} {}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const Answer& given) -> std::expected<void, metal::Compute_error>;

auto bake(material_program& program, Region region, id<MTLTexture> _Nonnull output, const material_environment& environment = {}) -> std::expected<void, metal::Compute_error>;

}
