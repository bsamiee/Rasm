#import <Metal/MTL4ComputeCommandEncoder.h>
#import <Metal/MTLTexture.h>

#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <map>
#include <ranges>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"
#include "scene.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::handle;
using graphics::materials::levels_of;
using graphics::materials::Library;
using graphics::materials::square;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Pass;
using graphics::scheduling::Schedule;
using graphics::scheduling::texture;
using graphics::scheduling::viewed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto filtered_levels = 5UZ;
constexpr auto usual_side = 512U;
constexpr auto usual_filtered_side = 128U;
constexpr std::array maps{&metal_light::picture, &metal_light::profile};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto supplied(metal_filtered_texture map) -> id<MTLTexture> _Nullable { return borrowed(std::bit_cast<void*>(static_cast<std::uintptr_t>(map.handle))); }

auto halved(id<MTLTexture> image) -> Command {
    return {.touched = {{.resource = image, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder generateMipmapsForTexture:image]; }};
}

auto leveled(const Library& library, Schedule& schedule, id<MTLTexture> image) -> std::expected<id<MTLTexture>, Failure> {
    const auto longest = static_cast<std::size_t>(std::max(image.width, image.height));
    const auto copied = [&](id<MTLTexture> made) {
        const auto copy = [=](id<MTL4ComputeCommandEncoder> encoder) {
            [encoder copyFromTexture:image sourceSlice:0U sourceLevel:0U toTexture:made destinationSlice:0U destinationLevel:0U sliceCount:1U levelCount:1U];
        };
        return schedule.run(Command{.touched = {{.resource = image}, {.resource = made, .written = true}}, .encode = copy}).and_then([&] { return schedule.run(halved(made)); }).transform([&] {
            return made;
        });
    };
    const auto shape = graphics::scheduling::Shape{
        .format = image.pixelFormat,
        .extent = MTLSizeMake(image.width, image.height, 1U),
        .levels = static_cast<std::size_t>(std::bit_width(longest)),
        .usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget
    };
    return image.mipmapLevelCount > 1U || longest == 1U ? std::expected<id<MTLTexture>, Failure>{image} : texture(library.device(), shape).and_then(copied);
}

auto accepted(const Library& library, const material_light_rig& rig, std::span<const metal_light> lights) -> std::expected<void, Failure> {
    const auto readable = [&](id<MTLTexture> _Nullable image) { return image == nil || library.accepts(image, MTLTextureUsageShaderRead); };
    const auto lit = [&](const metal_light& light) { return std::ranges::all_of(maps, [&](auto map) { return readable(supplied(light.*map)); }); };
    const auto masks = viewed(rig.masks, rig.mask_count);
    const auto standing = [&](const metal_light& light) { return light.mask_count <= light_most_masks && light.mask_count <= masks.size() && light.masks <= masks.size() - light.mask_count; };
    const auto pictured = [&](const light_mask& mask) { return library.accepts(supplied(mask.picture), MTLTextureUsageShaderRead); };
    const bool halves = std::has_single_bit(rig.side) && std::has_single_bit(rig.filtered_side) && rig.filtered_side >> filtered_levels > 0U;
    return !halves ? failure(Cause::invalid, std::format("maps of the surroundings take sides that are powers of 2, the filtered one at least {}", 1U << filtered_levels))
           : std::max(rig.side, rig.filtered_side) > library.longest_side()       ? failure(Cause::invalid, "the lighting map exceeds this device's texture dimensions")
           : !(rig.size >= 0.0F) || !std::isfinite(rig.size)                      ? failure(Cause::invalid, "the lights state a negative or endless size")
           : lights.size() != rig.light_count || lights.size() > metal_most_lamps ? failure(Cause::invalid, std::format("a rig takes a list of up to {} lights", std::to_underlying(metal_most_lamps)))
           : viewed(rig.emitters, rig.emitter_count).size() != rig.emitter_count
                   || !std::ranges::all_of(
                       lights, [&](std::uint32_t emitter) { return emitter <= rig.emitter_count; }, &metal_light::emitter)
               ? failure(Cause::invalid, "a light names a spectrum past the list of the rig")
           : masks.size() != rig.mask_count || !std::ranges::all_of(lights, standing) || !std::ranges::all_of(masks, pictured)
               ? failure(Cause::invalid, std::format("a mask needs a readable picture, and a light takes up to {} masks of the list", std::to_underlying(light_most_masks)))
           : !readable(borrowed(rig.panorama)) || !std::ranges::all_of(lights, lit) ? failure(Cause::invalid, "the panorama and light maps must be readable on the device of the library")
                                                                                    : std::expected<void, Failure>{};
}

}

// --- [LIGHTING]

auto graphics::materials::make_lighting(const Library& library, const material_light_rig& wanted) -> std::expected<material_lighting, Failure> {
    static constinit std::atomic<std::uint64_t> made{};
    auto rig = wanted;
    rig.side = wanted.side != 0U ? wanted.side : usual_side;
    rig.filtered_side = wanted.filtered_side != 0U ? wanted.filtered_side : usual_filtered_side;
    const auto lights = viewed(rig.lights, rig.light_count);
    const auto map = [&](std::uint32_t side, std::size_t levels) { return texture(library.device(), {.format = MTLPixelFormatRGBA32Float, .extent = square(side), .levels = levels}); };
    const auto lit = [&](id<MTLTexture> radiance, id<MTLTexture> filtered) {
        material_lighting lighting{
            .library = library.shared_from_this(),
            .identity = made.fetch_add(1U, std::memory_order_relaxed) + 1U,
            .rig = rig,
            .stated = lights | std::ranges::to<std::vector>(),
            .lights = lights | std::ranges::to<std::vector>(),
            .stated_masks = viewed(rig.masks, rig.mask_count) | std::ranges::to<std::vector>(),
            .masks = viewed(rig.masks, rig.mask_count) | std::ranges::to<std::vector>(),
            .emitters = viewed(rig.emitters, rig.emitter_count) | std::ranges::to<std::vector>(),
            .retained = {},
            .reached = {radiance, filtered},
            .radiance = radiance,
            .filtered = filtered,
            .environment = {.radiance = {handle(radiance)}, .filtered = {handle(filtered)}, .turn = rig.turn, .gain = rig.gain}
        };
        lighting.rig.lights = lighting.stated.data();
        lighting.rig.masks = lighting.stated_masks.data();
        lighting.rig.emitters = lighting.emitters.data();
        const metal_environment measured{.radiance = lighting.environment.radiance, .filtered = lighting.environment.filtered, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
        const auto shade = [&](Schedule& schedule) {
            std::map<std::uint64_t, id<MTLTexture>> levels{};
            const auto held = [&](id<MTLTexture> image) -> std::expected<id<MTLTexture>, Failure> {
                const auto key = handle(image);
                const auto found = levels.find(key);
                return found != levels.end() ? std::expected<id<MTLTexture>, Failure>{found->second} : leveled(library, schedule, image).transform([&](id<MTLTexture> ready) {
                    lighting.retained.append_range(std::array{image, ready});
                    return levels.emplace(key, ready).first->second;
                });
            };
            const auto surrounded = [&](id<MTLTexture> _Nullable panorama) {
                const Pass seen{
                    .kernel = {.name = "material_environment_map"}, .grid = square(rig.side), .textures = {levels_of(radiance, 0U), panorama}, .arguments = {{.slot = 0U, .value = bytes(rig.backdrop)}}
                };
                const auto softened = [&](std::size_t level) {
                    const std::array place{static_cast<std::uint32_t>(level), static_cast<std::uint32_t>(filtered_levels)};
                    return Pass{
                        .kernel = {.name = "material_environment_filter"},
                        .grid = square(rig.filtered_side >> level),
                        .textures = {levels_of(filtered, level)},
                        .arguments = {{.slot = 0U, .value = bytes(measured)}, {.slot = 1U, .value = bytes(place)}},
                        .reached = {radiance}
                    };
                };
                return schedule.run(seen).and_then([&] { return schedule.run(halved(radiance)); }).and_then([&] {
                    return each(std::views::indices(filtered_levels) | std::views::transform(softened), [&](const Pass& pass) { return schedule.run(pass); });
                });
            };
            const auto linked = [&](metal_filtered_texture& map) {
                return each(filled(supplied(map)), [&](id<MTLTexture> image) {
                    return held(image).transform([&](id<MTLTexture> ready) {
                        map = {handle(ready)};
                        lighting.reached.push_back(ready);
                    });
                });
            };
            const auto mapped = [&](metal_light& light) { return each(maps, [&](auto slot) { return linked(light.*slot); }); };
            const auto masked = [&](light_mask& mask) { return linked(mask.picture); };
            const auto panoramic = [&] -> std::expected<void, Failure> {
                const auto panorama = borrowed(rig.panorama);
                return panorama == nil ? surrounded(nil) : held(panorama).and_then(surrounded);
            };
            return each(lighting.lights, mapped).and_then([&] { return each(lighting.masks, masked); }).and_then(panoramic);
        };
        return library.queue->submit(shade).transform([&] { return std::move(lighting); });
    };
    return accepted(library, rig, lights).and_then([&] { return map(rig.side, static_cast<std::size_t>(std::bit_width(rig.side))); }).and_then([&](id<MTLTexture> radiance) {
        return map(rig.filtered_side, filtered_levels).and_then([&](id<MTLTexture> filtered) { return lit(radiance, filtered); });
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto material_lighting_create(
    material_library* library, const material_light_rig* _Nullable rig, material_lighting* _Nullable* _Nonnull lighting, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        return graphics::materials::on_device(*library)
            .and_then([&](const Library& opened) { return graphics::materials::make_lighting(opened, rig != nullptr ? *rig : material_light_rig_photographic); })
            .transform([&](material_lighting made) { *lighting = std::make_unique<material_lighting>(std::move(made)).release(); });
    }));
}

auto material_lighting_rig_read(const material_lighting* _Nullable lighting) noexcept -> material_light_rig { return lighting != nullptr ? lighting->rig : material_light_rig_photographic; }

auto material_lighting_environment_read(const material_lighting* lighting, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered) noexcept -> metal_environment {
    std::ranges::for_each(data::outcomes::borrowed(radiance), [&](void* _Nullable& into) { into = (__bridge void*)lighting->radiance; });
    std::ranges::for_each(data::outcomes::borrowed(filtered), [&](void* _Nullable& into) { into = (__bridge void*)lighting->filtered; });
    return lighting->environment;
}

auto material_lighting_destroy(material_lighting* _Nullable lighting) noexcept -> void { const std::unique_ptr<material_lighting> ended{lighting}; }

#pragma clang assume_nonnull end
