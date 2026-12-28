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
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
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
using graphics::materials::facts;
using graphics::materials::handle;
using graphics::materials::Leveled_texture;
using graphics::materials::levels_of;
using graphics::materials::Library;
using graphics::materials::Lighting;
using graphics::materials::refused;
using graphics::materials::square;
using graphics::materials::Surrounding_maps;
using graphics::scheduling::bytes;
using graphics::scheduling::Command;
using graphics::scheduling::contain;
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
constexpr std::array maps_of_light{&metal_light::picture, &metal_light::profile};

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

auto alike(const Lighting& standing, const material_light_rig& rig) -> bool {
    const auto same = [](const auto& held, const auto& stated) static { return std::ranges::equal(std::as_bytes(std::span{held}), std::as_bytes(stated)); };
    const auto beside = [](const material_light_rig& held) static { return facts(held.panorama, held.backdrop, held.turn, held.gain, held.size, held.side, held.filtered_side); };
    return beside(standing.rig) == beside(rig) && same(standing.stated, viewed(rig.lights, rig.light_count)) && same(standing.stated_masks, viewed(rig.masks, rig.mask_count))
           && same(standing.emitters, viewed(rig.emitters, rig.emitter_count));
}

auto accepted(const Library& library, const material_light_rig& rig) -> std::expected<void, Failure> {
    static constexpr std::string_view unreadable = "must be a readable texture on the device of the library";
    const auto lights = viewed(rig.lights, rig.light_count);
    const auto masks = viewed(rig.masks, rig.mask_count);
    const auto emitters = viewed(rig.emitters, rig.emitter_count);
    const auto readable = [&](id<MTLTexture> _Nullable image) { return image == nil || library.accepts(image, MTLTextureUsageShaderRead); };
    const auto lit = [&](const auto& entry) -> std::expected<void, Failure> {
        const auto& [index, light] = entry;
        const auto at = [&](std::string_view member) { return std::format("lights[{}].{}", index, member); };
        const auto reaches = [&] { return light.mask_count <= masks.size() && light.masks <= masks.size() - light.mask_count; };
        return !readable(supplied(light.picture))    ? refused(at("picture"), std::string{unreadable})
               : !readable(supplied(light.profile))  ? refused(at("profile"), std::string{unreadable})
               : light.emitter > emitters.size()     ? refused(at("emitter"), std::format("names a spectrum past the {} of the rig", emitters.size()))
               : light.mask_count > light_most_masks ? refused(at("mask_count"), std::format("is more than the {} masks a light takes", std::to_underlying(light_most_masks)))
               : light.mask_count > 0U && !reaches() ? refused(at("masks"), std::format("reaches past the {} masks of the rig", masks.size()))
                                                     : std::expected<void, Failure>{};
    };
    const auto pictured = [&](const auto& entry) -> std::expected<void, Failure> {
        const auto& [index, mask] = entry;
        return library.accepts(supplied(mask.picture), MTLTextureUsageShaderRead) ? std::expected<void, Failure>{} : refused(std::format("masks[{}].picture", index), std::string{unreadable});
    };
    const auto sided = [&](std::string place, std::uint32_t side, std::uint32_t least) -> std::expected<void, Failure> {
        const auto most = std::bit_floor(library.longest_side());
        return std::has_single_bit(side) && side >= least && side <= most ? std::expected<void, Failure>{} : refused(std::move(place), std::format("takes a power of 2 from {} to {}", least, most));
    };
    const auto listed = [&]() -> std::expected<void, Failure> {
        return lights.size() != rig.light_count || lights.size() > metal_most_lamps ? refused("lights", std::format("takes a list of up to {}", std::to_underlying(metal_most_lamps)))
               : masks.size() != rig.mask_count                                     ? refused("masks", "counts masks and gives none")
               : emitters.size() != rig.emitter_count                               ? refused("emitters", "counts spectra and gives none")
               : !(rig.size >= 0.0F) || !std::isfinite(rig.size)                    ? refused("size", "takes a finite length, or 0 for that of the scene")
               : !readable(borrowed(rig.panorama))                                  ? refused("panorama", std::string{unreadable})
                                                                                    : std::expected<void, Failure>{};
    };
    return sided("side", rig.side, 1U)
        .and_then([&] { return sided("filtered_side", rig.filtered_side, 1U << filtered_levels); })
        .and_then(listed)
        .and_then([&] { return each(std::views::enumerate(lights), lit); })
        .and_then([&] { return each(std::views::enumerate(masks), pictured); });
}

auto surround(const Library& library, Schedule& schedule, const material_light_rig& rig, const Surrounding_maps& maps, id<MTLTexture> _Nullable panorama) -> std::expected<void, Failure> {
    const metal_environment measured{.radiance = {handle(maps.radiance)}, .filtered = {handle(maps.filtered)}, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
    const auto seen = [&](id<MTLTexture> _Nullable image) {
        return schedule.run(Pass{
            .kernel = {.name = "material_environment_map"}, .grid = square(rig.side), .textures = {levels_of(maps.radiance, 0U), image}, .arguments = {{.slot = 0U, .value = bytes(rig.backdrop)}}
        });
    };
    const auto softened = [&](std::size_t level) {
        const std::array place{static_cast<std::uint32_t>(level), static_cast<std::uint32_t>(filtered_levels)};
        return schedule.run(Pass{
            .kernel = {.name = "material_environment_filter"},
            .grid = square(rig.filtered_side >> level),
            .textures = {levels_of(maps.filtered, level)},
            .arguments = {{.slot = 0U, .value = bytes(measured)}, {.slot = 1U, .value = bytes(place)}},
            .reached = {maps.radiance}
        });
    };
    return (panorama == nil ? seen(nil) : leveled(library, schedule, panorama).and_then(seen)).and_then([&] { return schedule.run(halved(maps.radiance)); }).and_then([&] {
        return each(std::views::indices(filtered_levels), softened);
    });
}

}

// --- [LIGHTING]

auto graphics::materials::make_lighting(const Library& library, const material_light_rig& wanted, std::shared_ptr<const Lighting> former) -> std::expected<std::shared_ptr<const Lighting>, Failure> {
    static constinit std::atomic<std::uint64_t> made{};
    auto rig = wanted;
    rig.side = wanted.side != 0U ? wanted.side : usual_side;
    rig.filtered_side = wanted.filtered_side != 0U ? wanted.filtered_side : usual_filtered_side;
    const auto key = facts(rig.panorama, rig.backdrop, rig.side, rig.filtered_side);
    const bool surrounded = former != nullptr && former->maps.key == key;
    const auto map = [&](std::uint32_t side, std::size_t levels) { return texture(library.device(), {.format = MTLPixelFormatRGBA32Float, .extent = square(side), .levels = levels}); };
    const auto opened = [&] {
        return map(rig.side, static_cast<std::size_t>(std::bit_width(rig.side))).and_then([&](id<MTLTexture> radiance) {
            return map(rig.filtered_side, filtered_levels).transform([&](id<MTLTexture> filtered) {
                return Surrounding_maps{.key = key, .panorama = borrowed(rig.panorama), .radiance = radiance, .filtered = filtered};
            });
        });
    };
    const auto lit = [&](Surrounding_maps maps) {
        const auto lights = viewed(rig.lights, rig.light_count);
        const auto masks = viewed(rig.masks, rig.mask_count);
        auto lighting = std::make_shared<Lighting>(Lighting{
            .identity = made.fetch_add(1U, std::memory_order_relaxed) + 1U,
            .rig = rig,
            .stated = lights | std::ranges::to<std::vector>(),
            .lights = lights | std::ranges::to<std::vector>(),
            .stated_masks = masks | std::ranges::to<std::vector>(),
            .masks = masks | std::ranges::to<std::vector>(),
            .emitters = viewed(rig.emitters, rig.emitter_count) | std::ranges::to<std::vector>(),
            .textures = {},
            .reached = {maps.radiance, maps.filtered},
            .maps = maps,
            .environment = {.radiance = {handle(maps.radiance)}, .filtered = {handle(maps.filtered)}, .turn = rig.turn, .gain = rig.gain}
        });
        lighting->rig.lights = lighting->stated.data();
        lighting->rig.masks = lighting->stated_masks.data();
        lighting->rig.emitters = lighting->emitters.data();
        const auto known = former != nullptr ? std::span<const Leveled_texture>{former->textures} : std::span<const Leveled_texture>{};
        const auto held = [&](Schedule& schedule, id<MTLTexture> image) -> std::expected<id<MTLTexture>, Failure> {
            const auto among = [&](std::span<const Leveled_texture> textures) {
                const auto found = std::ranges::find(textures, image, &Leveled_texture::given);
                return found != textures.end() ? std::optional{*found} : std::nullopt;
            };
            const auto here = among(lighting->textures);
            const auto kept = [&](const Leveled_texture& texture) {
                lighting->textures.push_back(texture);
                return texture.ready;
            };
            const auto before = here ? std::nullopt : among(known);
            return here     ? std::expected<id<MTLTexture>, Failure>{here->ready}
                   : before ? std::expected<id<MTLTexture>, Failure>{kept(*before)}
                            : leveled(library, schedule, image).transform([&](id<MTLTexture> ready) { return kept({.given = image, .ready = ready}); });
        };
        const auto linked = [&](Schedule& schedule, metal_filtered_texture& map) {
            return each(filled(supplied(map)), [&](id<MTLTexture> image) {
                return held(schedule, image).transform([&](id<MTLTexture> ready) {
                    map = {handle(ready)};
                    lighting->reached.push_back(ready);
                });
            });
        };
        const auto encoded = [&](Schedule& schedule) {
            const auto mapped = [&](metal_light& light) { return each(maps_of_light, [&](auto slot) { return linked(schedule, light.*slot); }); };
            const auto masked = [&](light_mask& mask) { return linked(schedule, mask.picture); };
            const auto around = [&] { return surrounded ? std::expected<void, Failure>{} : surround(library, schedule, rig, maps, maps.panorama); };
            return each(lighting->lights, mapped).and_then([&] { return each(lighting->masks, masked); }).and_then(around);
        };
        return library.queue->submit(encoded).transform([&] { return std::shared_ptr<const Lighting>{std::move(lighting)}; });
    };
    const auto relit = [&] { return (surrounded ? std::expected<Surrounding_maps, Failure>{former->maps} : opened()).and_then(lit); };
    return former != nullptr && alike(*former, rig) ? std::expected<std::shared_ptr<const Lighting>, Failure>{former} : accepted(library, rig).and_then(relit);
}

auto material_lighting::edit(const material_light_rig& rig) -> std::expected<void, Failure> {
    const std::unique_lock changing{editing};
    return graphics::materials::make_lighting(*library, rig, standing()).transform([&](std::shared_ptr<const Lighting> made) {
        const std::unique_lock held{turn};
        lit = std::move(made);
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto material_lighting_create(
    material_library* library, const material_light_rig* _Nullable rig, material_lighting* _Nullable* _Nonnull lighting, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        return graphics::materials::on_device(*library).and_then([&](const Library& opened) {
            auto made = std::make_unique<material_lighting>(opened.shared_from_this());
            return made->edit(rig != nullptr ? *rig : material_light_rig_photographic).transform([&] { *lighting = made.release(); });
        });
    }));
}

auto material_lighting_edit(material_lighting* lighting, const material_light_rig* _Nullable rig, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] { return lighting->edit(rig != nullptr ? *rig : material_light_rig_photographic); }));
}

auto material_lighting_rig_read(const material_lighting* _Nullable lighting) noexcept -> material_light_rig {
    return lighting != nullptr ? lighting->standing()->rig : material_light_rig_photographic;
}

auto material_lighting_environment_read(const material_lighting* lighting, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered) noexcept -> metal_environment {
    const auto lit = lighting->standing();
    std::ranges::for_each(data::outcomes::borrowed(radiance), [&](void* _Nullable& into) { into = (__bridge void*)lit->maps.radiance; });
    std::ranges::for_each(data::outcomes::borrowed(filtered), [&](void* _Nullable& into) { into = (__bridge void*)lit->maps.filtered; });
    return lit->environment;
}

auto material_lighting_destroy(material_lighting* _Nullable lighting) noexcept -> void { const std::unique_ptr<material_lighting> ended{lighting}; }

#pragma clang assume_nonnull end
