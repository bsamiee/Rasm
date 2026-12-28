#include "library.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdlib>
#include <format>
#include <optional>
#include <ranges>

#include "graphics/materials/interface_digest.h"

namespace test::material {

using metal::Compute_error;
using metal::Compute_failure;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::string_view stall_note = "/tmp/metal-command-stalled";

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const Answer& given) -> std::expected<void, Compute_error> {
    const auto end = [&] -> std::expected<void, Compute_error> {
        note_stall(given.message);
        std::_Exit(EXIT_FAILURE);
    };
    return given.status == material_status_stalled ? end()
                                                   : metal::require(given.status == material_status_done,
                                                         given.status == material_status_unsupported ? Compute_failure::feature : Compute_failure::pipeline,
                                                         std::format("material status {}: {}", std::to_underlying(given.status), given.message));
}

}

// --- [LIBRARY]

auto Library::open(std::span<const std::filesystem::path> beside) -> std::expected<Library, Compute_error> {
    const auto idle = metal::require(
        !std::filesystem::exists(stall_note), Compute_failure::command, std::format("a command that never ended is noted in {} and may still hold the GPU, so restart this Mac first", stall_note));
    return idle.and_then(metal::default_device).and_then([&](id<MTLDevice> device) {
        std::vector<std::filesystem::path> paths{MATERIAL_SHADERS};
        paths.append_range(beside);
        const auto shaders = paths | std::views::transform([](const std::filesystem::path& path) static { return material_shaders{.path = path.c_str()}; }) | std::ranges::to<std::vector>();
        material_library* made = nullptr;
        return metal::present([device newMTL4CommandQueue], Compute_failure::queue, "Cannot create MTL4CommandQueue").and_then([&](id<MTL4CommandQueue> queue) {
            return accepted(answer([&](const material_error** error) {
                return material_library_open(materials_interface_digest, (__bridge void*)queue, shaders.data(), shaders.size(), nullptr, &made, error);
            })).transform([&] { return Library{std::shared_ptr<material_library>{made, material_library_destroy}}; });
        });
    });
}

Library::Library(std::shared_ptr<material_library> library)
    : library_{std::move(library)} {
    stages_.assign_range(records() | std::views::filter([](const material_stage& held) static { return held.role != material_role_part && held.role != material_role_field; }));
}

auto Library::handle() const -> material_library& { return *library_; }

auto Library::stages() const -> std::span<const material_stage> { return stages_; }

auto Library::records() const -> std::span<const material_stage> {
    const material_stage* listed = nullptr;
    const std::size_t count = material_library_stages_read(&handle(), &listed);
    return span_of(listed, count);
}

auto Library::channels() const -> std::span<const material_channel> {
    const material_channel* listed = nullptr;
    const std::size_t count = material_library_channels_read(&handle(), &listed);
    return span_of(listed, count);
}

auto Library::usage() const -> scheduling_usage { return material_library_usage_read(&handle()); }

// --- [PROGRAMS]

auto Library::chain(std::string_view name) const -> std::expected<std::vector<Node>, Compute_error> {
    const auto step = [](auto&& part) static {
        const std::string_view link{part};
        const auto cut = link.find('/');
        return cut == std::string_view::npos ? Node{.text = std::format(R"({{"chain": "{}"}})", link)}
                                             : Node{.stage = std::string{link.substr(0U, cut)}, .text = std::format(R"({{"stage": "{}", "base": "{}"}})", link.substr(0U, cut), link.substr(cut + 1U))};
    };
    auto steps = std::views::split(name, '+') | std::views::transform(step) | std::ranges::to<std::vector>();
    return design(steps).transform([&](const std::shared_ptr<material_design>&) { return std::move(steps); });
}

auto Library::design(std::span<const Node> chain) const -> std::expected<std::shared_ptr<material_design>, Compute_error> {
    const auto text = std::format(R"({{"formed": [{}]}})", chain | std::views::transform(&Node::text) | std::views::join_with(std::string_view{", "}) | std::ranges::to<std::string>());
    material_design* made = nullptr;
    return accepted(answer([&](const material_error** error) { return material_design_read(&handle(), text.data(), text.size(), &made, error); })).transform([&] {
        return std::shared_ptr<material_design>{made, material_design_destroy};
    });
}

auto Library::program(std::span<const Node> chain) const -> std::expected<std::shared_ptr<material_program>, Compute_error> {
    return design(chain).and_then([](const std::shared_ptr<material_design>& made) static { return compiled(*made); });
}

auto edited(const material_design& design, std::span<const material_edit> edits) -> std::expected<std::shared_ptr<material_design>, Compute_error> {
    material_design* made = nullptr;
    return accepted(answer([&](const material_error** error) { return material_design_edit(&design, edits.data(), edits.size(), &made, error); })).transform([&] {
        return std::shared_ptr<material_design>{made, material_design_destroy};
    });
}

auto compiled(const material_design& design) -> std::expected<std::shared_ptr<material_program>, Compute_error> {
    material_program* made = nullptr;
    return accepted(answer([&](const material_error** error) { return material_design_compile(&design, nullptr, 0U, nullptr, &made, error); })).transform([&] {
        return std::shared_ptr<material_program>{made, material_program_destroy};
    });
}

// --- [BAKING]

auto target_for(Region region) -> std::expected<id<MTLTexture>, Compute_error> {
    MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:region.width height:region.height mipmapped:NO];
    descriptor.textureType = MTLTextureType2DArray;
    descriptor.arrayLength = static_cast<NSUInteger>(std::popcount(region.row_mask));
    descriptor.usage = MTLTextureUsageShaderWrite;
    descriptor.storageMode = MTLStorageModeShared;
    return metal::default_device().and_then(
        [&](id<MTLDevice> device) { return metal::present([device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot allocate material rows"); });
}

auto bake(material_program& program, Region region, id<MTLTexture> output, const material_environment& environment) -> std::expected<void, Compute_error> {
    const auto wrap = region.tiles ? metal_wrap_mode_code_periodic : metal_wrap_mode_code_clamp;
    const material_domain domain{
        .placement = {.origin = {.x = region.origin[0], .y = region.origin[1], .z = 0.0F}, .texel = region.texel / static_cast<float>(region.reduction)},
        .width = region.source_width == 0U ? region.width * region.reduction : region.source_width,
        .height = region.source_height == 0U ? region.height * region.reduction : region.source_height,
        .across = wrap,
        .down = wrap,
        .overlap = region.overlap,
        .feather = 0.25F * region.overlap,
        .stretch = 1.0F
    };
    const material_window window{.rows = (__bridge void*)output, .row_mask = region.row_mask, .first = region.first, .reduction = region.reduction};
    std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>> made;
    return accepted(answer([&](const material_error** error) { return material_bake_create(&program, nullptr, &domain, &environment, 0.0F, region.pace, std::out_ptr(made), error); })).and_then([&] {
        return accepted(answer([&](const material_error** error) { return material_bake_write(made.get(), &window, nullptr, 0U, nullptr, nullptr, error); }));
    });
}

auto bake(material_program& program, Region region, const material_environment& environment) -> std::expected<Baked, Compute_error> {
    @autoreleasepool {
        return target_for(region).and_then([&](id<MTLTexture> texture) {
            return bake(program, region, texture, environment).transform([&] {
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

auto sample(material_program& program, std::size_t count) -> std::expected<std::vector<packed_float4>, Compute_error> {
    @autoreleasepool {
        constexpr std::size_t side = 512U;
        constexpr float step = 0x1p-9F;
        const auto points = std::views::indices(count) | std::views::transform([](std::size_t at) static {
            const auto row = at / side;
            return packed_float3{.x = static_cast<float>(at % side) * step, .y = static_cast<float>(row) * step, .z = 0.0F};
        }) | std::ranges::to<std::vector>();
        std::vector<packed_float4> values(count);
        return accepted(answer([&](const material_error** error) {
            return material_program_sample(&program, points.data(), count, step, material_property_color, values.data(), error);
        })).transform([&] { return std::move(values); });
    }
}

auto Library::appearance(std::span<const Node> chain) const -> std::expected<appearance::Appearance, Compute_error> {
    constexpr std::uint32_t side = 1024U;
    constexpr auto rows = material_stored_rows(material_property_base,
        material_property_conductor,
        material_property_conductor_weight,
        material_property_base_metalness,
        material_property_specular_roughness,
        material_property_slope_variance,
        material_property_coat_height);
    const auto window = [&](material_program& source, int texel) {
        return bake(source, {.origin = {}, .texel = std::exp2(static_cast<float>(texel)), .width = side, .height = side, .row_mask = rows, .pace = scheduling_pace_frame})
            .and_then([&](const Baked& baked) {
                const auto over = [&](auto read) {
                    return std::views::indices(std::size_t{side} * side)
                           | std::views::transform([&, read](std::size_t at) { return read(baked, at % side, at / side); })
                           | std::ranges::to<std::vector>();
                };
                const auto level = [](const Baked& from, std::size_t x, std::size_t y) static { return from.at(material_property_coat_height, x, y); };
                constexpr auto sound = [](float value) static { return std::isfinite(value); };
                appearance::Window made{.texel = texel, .side = side, .color = over(color_and_roughness), .height = over(level)};
                const auto pixels = std::views::indices(made.height.size());
                const auto bad = std::ranges::find_if_not(pixels, [&](std::size_t at) { return sound(made.height[at]) && std::ranges::all_of(made.color[at], sound); });
                return bad == pixels.end()
                           ? std::expected<appearance::Window, Compute_error>{std::move(made)}
                           : metal::failure(Compute_failure::readback,
                                 std::format("At ({}, {}) with 2^{} m texels, color and roughness are {} and coat height is {}", *bad % side, *bad / side, texel, made.color[*bad], made.height[*bad]));
            });
    };
    return program(chain).and_then([&](const auto& made) {
        return window(*made, -12).and_then([&](appearance::Window grain) {
            return window(*made, -9).transform([&](appearance::Window wall) { return appearance::measured(std::array{std::move(grain), std::move(wall)}); });
        });
    });
}

// --- [READING]

auto note_stall(std::string_view message) -> void {
    const auto line = std::format("{}\n", message);
    metal::report(line);
    [metal::ns_string(line) writeToFile:metal::ns_string(stall_note) atomically:NO encoding:NSUTF8StringEncoding error:nil];
}

auto node_of(const material_stage& stage, const material_preset& preset, std::string_view rest) -> Node {
    return {.stage = stage.name, .text = std::format(R"({{"stage": "{}", "base": "{}"{}}})", stage.name, preset.name, rest)};
}

auto color_and_roughness(const Baked& baked, std::size_t x, std::size_t y) -> std::array<float, 4> {
    const auto lane = [&](std::size_t property) { return baked.at(property, x, y); };
    const auto color = [&](std::size_t band) {
        const float body = lane(material_property_base + band) * lane(material_property_base + 3U);
        const float metal = lane(material_property_conductor + band) * lane(material_property_conductor_weight);
        return std::lerp(body, metal, lane(material_property_base_metalness));
    };
    const float variance = std::pow(lane(material_property_specular_roughness), 4.0F) + lane(material_property_slope_variance);
    return {color(0U), color(1U), color(2U), std::sqrt(std::sqrt(std::clamp(variance, 0.0F, 1.0F)))};
}

}
