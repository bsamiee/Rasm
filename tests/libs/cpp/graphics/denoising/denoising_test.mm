#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <OpenImageDenoise/oidn.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <latch>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/denoising/denoising.h"
#include "graphics/scheduling/errors.hxx"
#include "metal/buffer.hxx"
#include "metal/compute.hxx"
#include "metal/compute_harness.hxx"
#include "metal/operation.hxx"
#include "testing/string_makers.hxx"
#include "testing/tolerance.hxx"

namespace {

using test::metal::checked;
using test::metal::Compute_failure;
using test::metal::default_device;
using test::metal::present;
using test::metal::supporting;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Storage : std::uint8_t { buffer, half, texture, display };

enum class Target : std::uint8_t { image, apart, albedo };

struct Cleaning {
    denoising_request request{};
    double tolerance{1.0e-5};
    const char* family{"RT"};
    const char* input{"color"};
    std::vector<const char*> flags{"hdr"};
    oidn::Quality stock{oidn::Quality::Fast};
    Storage storage{Storage::buffer};
    Target target{Target::image};
    bool albedo{};
    bool normal{};
    bool followed{};
};

struct Report {
    std::latch ended;
    std::atomic<std::uint32_t> calls{};
    std::atomic<std::uint32_t> completed{};
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto finished = [](void* context, scheduling_status status, void* error) static noexcept {
    static_cast<void>(CFBridgingRelease(error));
    auto& report = *static_cast<Report*>(context);
    report.calls.fetch_add(1U, std::memory_order_relaxed);
    report.completed.fetch_add(static_cast<std::uint32_t>(status == scheduling_status_done), std::memory_order_relaxed);
    report.ended.count_down();
};

constexpr NSUInteger columns = 61U;
constexpr NSUInteger rows = 37U;
constexpr std::uint32_t stop = 1U;

constexpr auto noisy = [](std::size_t at) static -> std::array<float, 4> {
    const float noise = at % 2U == 0U ? 0.2F : -0.2F;
    return {0.4F + noise, 0.6F - noise, 0.8F, static_cast<float>(at % 7U) / 7.0F};
};

constexpr auto painted = [](std::size_t at) static -> std::array<float, 4> {
    const float noise = at % 3U == 0U ? 0.1F : 0.0F;
    return {at % columns < columns / 2U ? 0.2F + noise : 0.7F, 0.5F, 0.4F, 1.0F};
};

constexpr auto facing = [](std::size_t at) static -> std::array<float, 4> {
    const float tilt = at % 5U == 0U ? 0.2F : 0.0F;
    return {tilt, 0.0F, std::sqrt(1.0F - tilt * tilt), 1.0F};
};

constexpr auto pixels_of = [](id<MTLTexture> texture, std::optional<MTLRegion> area = {}) static -> std::vector<std::array<float, 4>> {
    const auto widen = [&]<typename Channel>(Channel, float unit) {
        return test::metal::texels<std::array<Channel, 4>>(texture, 0U, area)
               | std::views::transform([unit](const auto& level) { return std::apply([unit](auto... lane) { return std::array{static_cast<float>(lane) / unit...}; }, level); })
               | std::ranges::to<std::vector>();
    };
    return texture.pixelFormat == MTLPixelFormatRGBA8Unorm    ? widen(std::uint8_t{}, 255.0F)
           : texture.pixelFormat == MTLPixelFormatRGBA16Float ? widen(_Float16{}, 1.0F)
                                                              : test::metal::texels(texture, 0U, area);
};

struct Fixture {
    id<MTLDevice> device = checked(default_device());
    id<MTLCommandQueue> queue = checked(present([device newCommandQueue], Compute_failure::queue, "Cannot create a command queue"));
    std::unique_ptr<denoising_filter, std::constant_wrapper<denoising_filter_destroy>> filter;

    Fixture() {
        checked(supporting(device, "OpenImageDenoise Metal devices", oidn::isMetalDeviceSupported(device)));
        test::metal::done(denoising_filter_create, queue, std::out_ptr(filter));
    }

    auto texture(auto sample, Storage storage = Storage::buffer, NSUInteger width = columns, NSUInteger height = rows, MTLResourceOptions options = MTLResourceStorageModeShared) const
        -> id<MTLTexture> {
        const auto placed = [&](MTLPixelFormat format, bool linear, auto level) {
            const auto texels = std::views::indices(width * height)
                                | std::views::transform([&](std::size_t at) { return std::apply([&](auto... lane) { return std::array{level(lane)...}; }, sample(at)); })
                                | std::ranges::to<std::vector>();
            MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
            descriptor.resourceOptions = options;
            descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            const auto over = [&] {
                const auto alignment = [device minimumLinearTextureAlignmentForPixelFormat:format];
                const auto row = (width * sizeof(texels.front()) / alignment + 2U) * alignment;
                return [[device newBufferWithLength:alignment + row * height options:options] newTextureWithDescriptor:descriptor offset:alignment bytesPerRow:row];
            };
            const id<MTLTexture> made = linear ? over() : [device newTextureWithDescriptor:descriptor];
            REQUIRE(made != nil);
            test::metal::write_texels(made, texels);
            return made;
        };
        switch (storage) {
        case Storage::buffer:
            return placed(MTLPixelFormatRGBA32Float, true, std::identity{});
        case Storage::half:
            return placed(MTLPixelFormatRGBA16Float, true, [](float lane) static { return static_cast<_Float16>(lane); });
        case Storage::texture:
            return placed(MTLPixelFormatRGBA32Float, false, std::identity{});
        case Storage::display:
            return placed(MTLPixelFormatRGBA8Unorm, false, [](float lane) static { return static_cast<std::uint8_t>(std::lround(255.0F * lane)); });
        }
    }

    auto execute(const denoising_request& request) const -> test::metal::Answer { return test::metal::answered(denoising_filter_execute, filter.get(), &request); }

    auto done(const denoising_request& request) const -> void { test::metal::done(denoising_filter_execute, filter.get(), &request); }

    auto stock(const Cleaning& cleaning,
        std::span<const std::array<float, 4>> image,
        std::span<const std::array<float, 4>> albedo = {},
        std::span<const std::array<float, 4>> normal = {},
        NSUInteger width = columns) const -> std::vector<std::array<float, 4>> {
        struct Binding {
            const char* name;
            oidn::BufferRef buffer;
        };

        constexpr auto measured = std::numeric_limits<float>::quiet_NaN();
        constexpr auto pixel = sizeof(std::array<float, 4>);
        auto reference = oidn::newMetalDevice(queue);
        reference.commit();
        const auto stored = [&](std::span<const std::array<float, 4>> pixels) {
            auto held = reference.newBuffer(pixels.size_bytes());
            held.write(0U, held.getSize(), pixels.data());
            return held;
        };
        const auto run = [&](const char* family, auto&& inputs, std::span<const char* const> flags, float scale) -> oidn::BufferRef {
            auto output = reference.newBuffer(image.size_bytes());
            auto network = reference.newFilter(family);
            const auto bind = [&](const Binding& slot) { network.setImage(slot.name, slot.buffer, oidn::Format::Float3, width, image.size() / width, 0U, pixel, width * pixel); };
            std::ranges::for_each(inputs, bind);
            bind({.name = "output", .buffer = output});
            std::ranges::for_each(flags, [&](const char* flag) { network.set(flag, true); });
            network.set("quality", cleaning.stock);
            network.set("inputScale", scale);
            network.commit();
            network.execute();
            return output;
        };
        const auto guide = [&](const char* name, bool used, std::span<const std::array<float, 4>> pixels) {
            const auto build = [&] {
                const auto raw = stored(pixels);
                return Binding{.name = name, .buffer = cleaning.request.guides == denoising_guides_filtered ? run("RT", std::array{Binding{.name = name, .buffer = raw}}, {}, measured) : raw};
            };
            return used ? std::optional{build()} : std::nullopt;
        };
        const std::array slots{std::optional{Binding{.name = cleaning.input, .buffer = stored(image)}}, guide("albedo", cleaning.albedo, albedo), guide("normal", cleaning.normal, normal)};
        const auto output = run(cleaning.family, slots | std::views::join, cleaning.flags, cleaning.request.input_scale > 0.0F ? cleaning.request.input_scale : measured);
        const char* message = nullptr;
        const auto refused = reference.getError(message);
        INFO((message != nullptr ? message : ""));
        REQUIRE(refused == oidn::Error::None);
        std::vector<std::array<float, 4>> cleaned(image.size());
        output.read(0U, output.getSize(), cleaned.data());
        return cleaned;
    }
};

auto check_cleaned(std::span<const std::array<float, 4>> actual, std::span<const std::array<float, 4>> expected, std::span<const std::array<float, 4>> image, double tolerance = 1.0e-5) -> void {
    std::ranges::for_each(std::views::zip(actual, expected, image), [&](const auto& row) {
        const auto& [mine, theirs, drawn] = row;
        CHECK_THAT(mine, Catch::Matchers::RangeEquals(std::array{theirs[0], theirs[1], theirs[2], drawn[3]}, test::Tolerance{tolerance, 1.0e-5}));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture is cleaned as Open Image Denoise cleans it, in place, apart or over its own guide, and keeps its alpha", "[gpu][denoising]") {
    @autoreleasepool {
        const Cleaning cleaning = GENERATE(values<Cleaning>(
            {{},
                {.request = {.quality = denoising_quality_high, .encoding = denoising_encoding_srgb},
                    .flags = {"srgb"},
                    .stock = oidn::Quality::High,
                    .storage = Storage::texture,
                    .target = Target::apart},
                {.request = {.encoding = denoising_encoding_linear, .input_scale = 0.35F}, .tolerance = 1.0e-3, .flags = {}, .storage = Storage::half, .target = Target::apart},
                {.request = {.encoding = denoising_encoding_srgb}, .tolerance = 1.0 / 255.0, .flags = {"srgb"}, .storage = Storage::display, .albedo = true},
                {.request = {.memory = 1U}, .storage = Storage::texture, .albedo = true, .normal = true},
                {.request = {.guides = denoising_guides_clean}, .flags = {"hdr", "cleanAux"}, .target = Target::apart, .albedo = true, .normal = true},
                {.request = {.guides = denoising_guides_clean}, .flags = {"hdr", "cleanAux"}, .target = Target::albedo, .albedo = true},
                {.request = {.guides = denoising_guides_filtered}, .flags = {"hdr", "cleanAux"}, .albedo = true, .normal = true, .followed = true},
                {.request = {.guides = denoising_guides_filtered}, .flags = {"hdr", "cleanAux"}, .storage = Storage::texture, .albedo = true, .normal = true},
                {.request = {.kind = denoising_kind_lightmap}, .family = "RTLightmap", .flags = {}},
                {.request = {.kind = denoising_kind_directional_lightmap}, .family = "RTLightmap", .flags = {"directional"}},
                {.request = {.kind = denoising_kind_albedo}, .input = "albedo", .flags = {}},
                {.request = {.kind = denoising_kind_normal, .quality = denoising_quality_balanced}, .input = "normal", .flags = {}, .stock = oidn::Quality::Balanced}}));
        CAPTURE(cleaning.request.kind, cleaning.request.quality, cleaning.request.encoding, cleaning.request.guides, cleaning.albedo, cleaning.normal, cleaning.storage, cleaning.target);
        const Fixture fixture;
        const auto image = fixture.texture(noisy, cleaning.storage);
        const auto albedo = fixture.texture(painted, cleaning.storage);
        const auto normal = fixture.texture(facing, cleaning.storage);
        const auto drawn = pixels_of(image);
        const auto colors = pixels_of(albedo);
        const auto directions = pixels_of(normal);
        const auto output = [&] {
            switch (cleaning.target) {
            case Target::image:
                return image;
            case Target::apart:
                return fixture.texture(facing, cleaning.storage);
            case Target::albedo:
                return albedo;
            }
        }();
        double share = 0.0;
        auto request = cleaning.request;
        request.image = image;
        request.output = cleaning.target == Target::image ? nil : output;
        request.albedo = cleaning.albedo ? albedo : nil;
        request.normal = cleaning.normal ? normal : nil;
        request.share = cleaning.followed ? &share : nullptr;
        fixture.done(request);
        check_cleaned(pixels_of(output), fixture.stock(cleaning, drawn, colors, directions), drawn, cleaning.tolerance);
        CHECK(share >= (cleaning.followed ? 1.0 : 0.0));
        CHECK((output == image || pixels_of(image) == drawn));
        CHECK((output == albedo || pixels_of(albedo) == colors));
        CHECK(pixels_of(normal) == directions);
    }
}

TEST_CASE("Requests of any thread queue without waiting, work committed after them sees their pictures, and each reports once after the filter is gone", "[gpu][denoising][concurrency]") {
    @autoreleasepool {
        const std::array queued{
            Cleaning{.albedo = true, .normal = true},
            Cleaning{},
            Cleaning{.request = {.kind = denoising_kind_albedo}, .input = "albedo", .flags = {}},
            Cleaning{.request = {.quality = denoising_quality_balanced}, .stock = oidn::Quality::Balanced}
        };
        const auto each = std::views::indices(queued.size());
        Fixture fixture;
        const auto images = each | std::views::transform([&](std::size_t phase) {
            return fixture.texture([phase](std::size_t at) { return noisy(at + phase); }, Storage::buffer, phase == 1U ? 24U : columns, 40U);
        }) | std::ranges::to<std::vector>();
        const auto seen = images | std::views::transform([&](id<MTLTexture> image) { return fixture.texture(facing, Storage::texture, image.width, image.height); }) | std::ranges::to<std::vector>();
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> albedo = fixture.texture(painted, Storage::buffer, columns, 40U);
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> normal = fixture.texture(facing, Storage::buffer, columns, 40U);
        const auto drawn = images | std::views::transform(pixels_of) | std::ranges::to<std::vector>();
        const auto colors = pixels_of(albedo);
        const auto directions = pixels_of(normal);
        const auto expected = each | std::views::transform([&](std::size_t at) { return fixture.stock(queued[at], drawn[at], colors, directions, images[at].width); }) | std::ranges::to<std::vector>();
        Report report{.ended = std::latch{std::ssize(queued)}};
        std::array<scheduling_status, queued.size()> taken{};
        {
            std::array<std::jthread, queued.size()> workers;
            std::ranges::transform(each, workers.begin(), [&](std::size_t at) {
                return std::jthread{[&, at] {
                    @autoreleasepool {
                        auto request = queued[at].request;
                        request.image = images[at];
                        request.albedo = queued[at].albedo ? albedo : nil;
                        request.normal = queued[at].normal ? normal : nil;
                        request.finished = finished;
                        request.context = &report;
                        taken[at] = fixture.execute(request).status;
                    }
                }};
            });
        }
        const auto accepted = std::ranges::count(taken, scheduling_status_done);
        const id<MTLCommandBuffer> after = [fixture.queue commandBuffer];
        const id<MTLBlitCommandEncoder> encoder = [after blitCommandEncoder];
        std::ranges::for_each(each, [&](std::size_t at) { [encoder copyFromTexture:images[at] toTexture:seen[at]]; });
        [encoder endEncoding];
        [after commit];
        fixture.filter.reset();
        [after waitUntilCompleted];
        report.ended.arrive_and_wait(std::ssize(queued) - accepted);
        REQUIRE(accepted == std::ssize(queued));
        std::ranges::for_each(each, [&](std::size_t at) { check_cleaned(pixels_of(seen[at]), expected[at], drawn[at]); });
        CHECK(report.calls.load(std::memory_order_relaxed) == queued.size());
        CHECK(report.completed.load(std::memory_order_relaxed) == queued.size());
    }
}

TEST_CASE("A window that starts on the grid and goes on for the reach cleans the part kept of it as the whole picture does", "[gpu][denoising]") {
    @autoreleasepool {
        const auto guides = GENERATE(denoising_guides_clean, denoising_guides_filtered);
        CAPTURE(guides);
        const Fixture fixture;
        denoising_reach reach{};
        REQUIRE(denoising_filter_reach_read(fixture.filter.get(), guides, &reach, nullptr) == scheduling_status_done);
        REQUIRE(reach.grid > 0U);
        REQUIRE(reach.pixels > 0U);
        const NSUInteger kept = NSUInteger{2} * reach.grid;
        const NSUInteger window = NSUInteger{2} * reach.pixels + kept;
        const NSUInteger whole = window + kept;
        const auto cleaned = [&](NSUInteger start, NSUInteger width) {
            const auto cut = [&](auto sample) { return fixture.texture([=](std::size_t at) { return sample(at / width * whole + start + at % width); }, Storage::buffer, width, 48U); };
            const auto image = cut(noisy);
            NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> albedo = cut(painted);
            NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> normal = cut(facing);
            fixture.done({.image = image, .albedo = albedo, .normal = normal, .quality = denoising_quality_high, .guides = guides, .input_scale = 0.5F});
            return pixels_of(image, MTLRegionMake2D(reach.grid + reach.pixels - start, 0U, kept, 48U));
        };
        std::ranges::for_each(std::views::zip(cleaned(reach.grid, window), cleaned(0U, whole)), [](const auto& pair) static {
            const auto& [mine, theirs] = pair;
            CHECK_THAT(mine, Catch::Matchers::RangeEquals(theirs, test::Tolerance{1.0e-4, 1.0e-4}));
        });
    }
}

TEST_CASE("A request the filter cannot take, or one already stopped, is refused by its field, without a report or a changed picture", "[abi][denoising]") {
    @autoreleasepool {
        struct Refusal {
            denoising_request request{};
            std::string_view control{};
            scheduling_status status{scheduling_status_invalid};
            std::array<std::optional<decltype(&denoising_request::image)>, 2> inputs{&denoising_request::image};
            decltype(&denoising_request::image) replace{&denoising_request::image};
            std::optional<id<MTLTexture> (*)(const Fixture&)> texture{};
        };

        const Refusal refused = GENERATE(values<Refusal>(
            {{.request = {.cancelled = &stop}, .status = scheduling_status_cancelled},
                {.control = "image", .status = scheduling_status_missing, .inputs = {}},
                {.control = "albedo", .status = scheduling_status_missing, .inputs = {&denoising_request::image, &denoising_request::normal}},
                {.request = {.kind = denoising_kind_lightmap}, .control = "albedo", .inputs = {&denoising_request::image, &denoising_request::albedo}},
                {.request = {.kind = denoising_kind_normal, .encoding = denoising_encoding_srgb}, .control = "encoding"},
                {.request = {.kind = std::bit_cast<denoising_kind>(5U)}, .control = "kind"},
                {.request = {.quality = std::bit_cast<denoising_quality>(3U)}, .control = "quality"},
                {.request = {.encoding = std::bit_cast<denoising_encoding>(3U)}, .control = "encoding"},
                {.request = {.guides = std::bit_cast<denoising_guides>(3U)}, .control = "guides"},
                {.request = {.input_scale = std::numeric_limits<float>::quiet_NaN()}, .control = "input_scale"},
                {.request = {.input_scale = std::numeric_limits<float>::infinity()}, .control = "input_scale"},
                {.request = {.input_scale = -0.01F}, .control = "input_scale"},
                {.request = {.kind = denoising_kind_albedo, .input_scale = 0.5F}, .control = "input_scale"},
                {.control = "image",
                    .texture =
                        [](const Fixture& fixture) static {
                            MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:columns height:rows mipmapped:NO];
                            return checked(present([fixture.device newTextureWithDescriptor:descriptor], Compute_failure::texture, "Cannot create monochrome texture"));
                        }},
                {.control = "albedo", .replace = &denoising_request::albedo, .texture = [](const Fixture& fixture) static { return fixture.texture(painted, Storage::buffer, rows, columns); }},
                {.control = "normal",
                    .inputs = {&denoising_request::image, &denoising_request::albedo},
                    .replace = &denoising_request::normal,
                    .texture = [](const Fixture& fixture) static { return fixture.texture(facing, Storage::buffer, rows, columns); }},
                {.control = "output", .replace = &denoising_request::output, .texture = [](const Fixture& fixture) static { return fixture.texture(noisy, Storage::buffer, rows, columns); }},
                {.control = "output", .replace = &denoising_request::output, .texture = [](const Fixture& fixture) static {
                     return fixture.texture(noisy, Storage::texture, columns, rows, MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked);
                 }}}));
        CAPTURE(refused.control, refused.status);
        const Fixture fixture;
        const auto image = fixture.texture(noisy);
        const auto drawn = pixels_of(image);
        Report report{.ended = std::latch{1}};
        auto request = refused.request;
        std::ranges::for_each(refused.inputs | std::views::join, [&](auto field) { request.*field = image; });
        const auto held = refused.texture.transform([&](auto make) { return make(fixture); });
        std::ranges::for_each(held, [&](id<MTLTexture> texture) { request.*refused.replace = texture; });
        request.finished = finished;
        request.context = &report;
        const auto outcome = fixture.execute(request);
        report.ended.arrive_and_wait(static_cast<std::ptrdiff_t>(outcome.status != scheduling_status_done));
        CHECK(outcome.status == refused.status);
        CHECK(graphics::scheduling::text(outcome.error.userInfo[@SCHEDULING_ERROR_CONTROL_KEY]) == refused.control);
        CHECK(report.calls.load(std::memory_order_relaxed) == 0U);
        CHECK(pixels_of(image) == drawn);
    }
}

TEST_CASE("A request short of memory is refused with the least that cleans its picture", "[gpu][denoising]") {
    @autoreleasepool {
        constexpr NSUInteger side = 512U;
        constexpr auto mebibyte = std::uint64_t{1} << 20U;
        const Fixture fixture;
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> image = fixture.texture(noisy, Storage::texture, side, side);
        const auto drawn = pixels_of(image);
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> albedo = fixture.texture(painted, Storage::texture, side, side);
        denoising_request request{.image = image, .albedo = albedo, .memory = mebibyte};
        const auto outcome = fixture.execute(request);
        CHECK(outcome.status == scheduling_status_out_of_memory);
        CHECK(graphics::scheduling::text(outcome.error.userInfo[@SCHEDULING_ERROR_CONTROL_KEY]) == "memory");
        NSNumber* const required = outcome.error.userInfo[@SCHEDULING_ERROR_LEAST_KEY];
        const auto least = required.unsignedLongLongValue;
        CAPTURE(least);
        request.memory = least - mebibyte;
        CHECK(fixture.execute(request).status == scheduling_status_out_of_memory);
        CHECK(pixels_of(image) == drawn);
        request.memory = least;
        fixture.done(request);
    }
}
