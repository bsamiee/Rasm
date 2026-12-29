#include "library.hxx"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstdlib>
#include <format>
#include <ranges>

#include "data/outcomes/borrowed.hxx"
#include "graphics/materials/interface_digest.h"

namespace test::material {

using metal::Compute_error;
using metal::Compute_failure;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename Made, auto Destroy, typename... Inputs>
auto made(std::invocable<Inputs..., Made**, void**> auto create, Inputs... inputs) -> std::expected<std::shared_ptr<Made>, Compute_error> {
    std::shared_ptr<Made> value;
    return accepted(answer([&](void** error) { return create(inputs..., std::out_ptr(value, Destroy), error); })).transform([&] { return std::move(value); });
}

}

auto accepted(const Answer& given) -> std::expected<void, Compute_error> {
    const auto end = [&] -> std::expected<void, Compute_error> {
        metal::report(std::format("{}\n", given.message));
        std::_Exit(EXIT_FAILURE);
    };
    return given.status == scheduling_status_timed_out ? end()
                                                       : metal::require(given.status == scheduling_status_done,
                                                             given.status == scheduling_status_unsupported ? Compute_failure::feature : Compute_failure::pipeline,
                                                             std::format("material status {}: {}", std::to_underlying(given.status), given.message));
}

// --- [LIBRARY]

auto Library::open(std::span<const std::filesystem::path> beside) -> std::expected<Library, Compute_error> {
    return metal::default_device().and_then([&](id<MTLDevice> device) {
        std::vector<material_source> shaders{{.shaders = {.path = MATERIAL_SHADERS}}};
        shaders.append_range(beside | std::views::transform([](const std::filesystem::path& path) static { return material_source{.shaders = {.path = path.c_str()}}; }));
        return metal::present([device newMTL4CommandQueue], Compute_failure::queue, "Cannot create MTL4CommandQueue").and_then([&](id<MTL4CommandQueue> queue) {
            return made<material_library, material_library_destroy>([&](auto into, auto error) {
                const auto status = material_interface_verify(materials_interface_digest);
                return status == scheduling_status_done ? material_library_open(queue, shaders.data(), shaders.size(), nullptr, into, error) : status;
            }).transform([&](std::shared_ptr<material_library> library) { return Library{device, std::move(library)}; });
        });
    });
}

Library::Library(id<MTLDevice> device, std::shared_ptr<material_library> library)
    : device_{device}, library_{std::move(library)} {
    const material_stage* listed = nullptr;
    const std::size_t count = material_library_stages_read(library_.get(), &listed);
    stages_.assign_range(
        data::outcomes::borrowed(listed, count) | std::views::filter([](const material_stage& held) static { return held.role != material_role_part && held.role != material_role_field; }));
}

auto Library::stages() const -> std::span<const material_stage> { return stages_; }

auto Library::channels() const -> std::span<const material_channel> {
    const material_channel* listed = nullptr;
    const std::size_t count = material_library_channels_read(library_.get(), &listed);
    return data::outcomes::borrowed(listed, count);
}

auto Library::usage() const -> scheduling_usage { return material_library_usage_read(library_.get()); }

// --- [PROGRAMS]

auto Library::program(std::string_view name) const -> std::expected<std::shared_ptr<material_program>, Compute_error> {
    const auto step = [](auto&& part) static {
        const std::string_view link{part};
        const auto cut = link.find('/');
        return cut == std::string_view::npos ? std::format(R"({{"chain": "{}"}})", link) : std::format(R"({{"stage": "{}", "base": "{}"}})", link.substr(0U, cut), link.substr(cut + 1U));
    };
    auto steps = std::views::split(name, '+') | std::views::transform(step) | std::views::join_with(',');
    return compile(std::format(R"({{"formed": [{}]}})", steps | std::ranges::to<std::string>()));
}

auto Library::compile(std::string_view text) const -> std::expected<std::shared_ptr<material_program>, Compute_error> {
    return made<material_design, material_design_destroy>(material_design_read, library_.get(), text.data(), text.size()).and_then([](const auto& held) static {
        return made<material_program, material_program_destroy>(material_design_compile, held.get(), nullptr, 0UZ, nullptr);
    });
}

auto Library::lighting(const material_light_sources& rig) const -> std::expected<std::shared_ptr<material_lighting>, Compute_error> {
    return made<material_lighting, material_lighting_destroy>(material_lighting_create, library_.get(), &rig);
}

auto Library::scene(std::span<const material_shape> shapes) const -> std::expected<std::shared_ptr<material_scene>, Compute_error> {
    return made<material_scene, material_scene_destroy>(material_scene_create, library_.get(), shapes.data(), shapes.size(), nullptr);
}

// --- [BAKING]

auto Library::target_for(Region region, MTLTextureUsage usage) const -> std::expected<id<MTLTexture>, Compute_error> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:region.width height:region.height mipmapped:NO];
    descriptor.textureType = MTLTextureType2DArray;
    descriptor.arrayLength = static_cast<NSUInteger>(std::popcount(region.row_mask));
    descriptor.usage = usage;
    descriptor.storageMode = MTLStorageModeShared;
    return metal::present([device_ newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate material rows");
}

auto bake(material_program& program, Region region, id<MTLTexture> output, const material_environment& environment) -> std::expected<void, Compute_error> {
    const auto wrap = region.tiles ? shading_texture_wrap_periodic : shading_texture_wrap_clamp;
    const material_domain domain{
        .placement = {.origin = {.x = region.origin[0], .y = region.origin[1], .z = 0.0F}, .texel = region.texel / static_cast<float>(region.reduction)},
        .width = region.source_width,
        .height = region.source_height,
        .across = wrap,
        .down = wrap,
        .overlap = region.overlap,
        .feather = 0.25F * region.overlap,
        .stretch = 1.0F
    };
    const material_window window{.rows = output, .row_mask = region.row_mask, .first = region.first, .reduction = region.reduction};
    return made<material_bake, material_bake_destroy>(material_bake_create, &program, nullptr, &domain, &environment, 0.0F, region.pace).and_then([&](const auto& planned) {
        return accepted(answer(material_bake_write, planned.get(), &window, nullptr, 0U, nullptr, nullptr));
    });
}

auto Library::bake(material_program& program, Region region, const material_environment& environment) const -> std::expected<Baked, Compute_error> {
    @autoreleasepool {
        return target_for(region).and_then([&](id<MTLTexture> texture) {
            return material::bake(program, region, texture, environment).transform([&] {
                const std::size_t line = region.width * Baked::row;
                Baked baked{.region = region, .values = std::vector<float>(line * region.height * texture.arrayLength)};
                std::ranges::for_each(std::views::indices(texture.arrayLength), [&](NSUInteger slice) {
                    [texture getBytes:&baked.values[slice * line * region.height]
                          bytesPerRow:line * sizeof(float)
                        bytesPerImage:line * sizeof(float) * region.height
                           fromRegion:MTLRegionMake2D(0U, 0U, region.width, region.height)
                          mipmapLevel:0U
                                slice:slice];
                });
                return baked;
            });
        });
    }
}

auto Library::appearance(std::string_view name) const -> std::expected<appearance::Appearance, Compute_error> {
    constexpr std::uint32_t side = 1024U;
    constexpr auto rows = material_stored_rows(material_property_base,
        material_property_conductor,
        material_property_conductor_weight,
        material_property_base_metalness,
        material_property_specular_roughness,
        material_property_slope_variance,
        material_property_coat_height);
    const auto window = [&](material_program& source, int texel) {
        return bake(source, {.texel = std::exp2(static_cast<float>(texel)), .width = side, .row_mask = rows}).and_then([&](const Baked& baked) {
            const auto pixels = std::views::indices(std::size_t{side} * side);
            appearance::Window made{
                .texel = texel,
                .side = side,
                .color = pixels | std::views::transform([&](std::size_t at) { return baked.color_and_roughness(at); }) | std::ranges::to<std::vector>(),
                .height = pixels | std::views::transform([&](std::size_t at) { return baked.at(material_property_coat_height, at); }) | std::ranges::to<std::vector>()
            };
            constexpr auto sound = [](float value) static { return std::isfinite(value); };
            const auto bad = std::ranges::find_if_not(pixels, [&](std::size_t at) { return sound(made.height[at]) && std::ranges::all_of(made.color[at], sound); });
            return bad == pixels.end()
                       ? std::expected<appearance::Window, Compute_error>{std::move(made)}
                       : metal::failure(Compute_failure::readback,
                             std::format("At ({}, {}) with 2^{} m texels, color and roughness are {} and coat height is {}", *bad % side, *bad / side, texel, made.color[*bad], made.height[*bad]));
        });
    };
    return program(name).and_then([&](const auto& made) {
        return window(*made, -12).and_then([&](appearance::Window grain) {
            return window(*made, -9).transform([&](appearance::Window wall) { return appearance::measured(std::array{std::move(grain), std::move(wall)}); });
        });
    });
}

// --- [READING]

auto Baked::color_and_roughness(std::size_t index) const -> std::array<float, 4> {
    const auto lane = [&](std::size_t property) { return at(property, index); };
    const auto color = [&](std::size_t band) {
        const float body = lane(material_property_base + band) * lane(material_property_base + 3U);
        const float metal = lane(material_property_conductor + band) * lane(material_property_conductor_weight);
        return std::lerp(body, metal, lane(material_property_base_metalness));
    };
    const float variance = std::pow(lane(material_property_specular_roughness), 4.0F) + lane(material_property_slope_variance);
    return {color(0U), color(1U), color(2U), std::sqrt(std::sqrt(std::clamp(variance, 0.0F, 1.0F)))};
}

}
