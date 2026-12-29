#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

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
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <latch>
#include <limits>
#include <memory>
#include <ranges>
#include <string>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "graphics/denoising/denoising.h"
#include "graphics/scheduling/errors.hxx"
#include "metal/compute_harness.hxx"
#include "testing/string_makers.hxx"
#include "testing/tolerance.hxx"

namespace {

using test::metal::checked;
using test::metal::default_device;
using test::metal::supporting;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Storage : std::uint8_t { buffer, half, texture, display };

enum class Target : std::uint8_t { image, apart, albedo };

struct Cleaning {
    denoising_kind kind{denoising_kind_beauty};
    denoising_quality quality{denoising_quality_fast};
    denoising_encoding encoding{denoising_encoding_hdr};
    denoising_guides guides{denoising_guides_noisy};
    float input_scale{};
    bool albedo{};
    bool normal{};
    bool followed{};
    Storage storage{Storage::buffer};
    std::uint64_t memory{};
    Target target{Target::image};
    oidn::Quality stock{oidn::Quality::Fast};
    double tolerance{1.0e-5};
    std::string family{"RT"};
    std::string input{"color"};
    std::vector<std::string> flags{"hdr"};

    auto request(id<MTLTexture> image, id<MTLTexture> output = nil) const -> denoising_request {
        return {.image = image, .output = output, .memory = memory, .kind = kind, .quality = quality, .encoding = encoding, .guides = guides, .input_scale = input_scale};
    }
};

struct Outcome {
    scheduling_status status;
    std::string message;
    std::string control;
    double least;
};

struct Report {
    std::latch ended;
    std::atomic<std::uint32_t> calls{};
    std::array<Outcome, 4> outcomes{};
};

// --- [FIXTURES] ------------------------------------------------------------------------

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

auto outcome_of(scheduling_status status, NSError* _Nullable held) -> Outcome {
    NSString* const control = held.userInfo[@SCHEDULING_ERROR_CONTROL_KEY];
    NSNumber* const least = held.userInfo[@SCHEDULING_ERROR_LEAST_KEY];
    return {.status = status, .message = std::string{graphics::scheduling::text(held.localizedDescription)}, .control = std::string{graphics::scheduling::text(control)}, .least = least.doubleValue};
}

constexpr auto reported = [](void* context, scheduling_status status, void* error) static {
    auto& report = *static_cast<Report*>(context);
    report.outcomes[report.calls.fetch_add(1U, std::memory_order_relaxed)] = outcome_of(status, (__bridge_transfer NSError*)error);
    report.ended.count_down();
};

auto pixels_of(id<MTLTexture> texture) -> std::vector<std::array<float, 4>> {
    const auto read = [&]<typename Channel>(Channel) {
        std::vector<std::array<Channel, 4>> texels(texture.width * texture.height);
        [texture getBytes:texels.data() bytesPerRow:texture.width * sizeof(texels.front()) fromRegion:MTLRegionMake2D(0U, 0U, texture.width, texture.height) mipmapLevel:0U];
        constexpr float unit = std::same_as<Channel, std::uint8_t> ? 255.0F : 1.0F;
        return texels
               | std::views::transform([](const std::array<Channel, 4>& level) static { return std::apply([](auto... lane) static { return std::array{static_cast<float>(lane) / unit...}; }, level); })
               | std::ranges::to<std::vector>();
    };
    return texture.pixelFormat == MTLPixelFormatRGBA8Unorm ? read(std::uint8_t{}) : texture.pixelFormat == MTLPixelFormatRGBA16Float ? read(_Float16{}) : read(float{});
}

struct Fixture {
    id<MTLDevice> device = checked(default_device());
    id<MTLCommandQueue> queue = [device newCommandQueue];
    std::unique_ptr<denoising_filter, std::constant_wrapper<denoising_filter_destroy>> filter;

    Fixture() {
        checked(supporting(device, "OpenImageDenoise Metal devices", oidn::isMetalDeviceSupported(device)));
        void* error = nullptr;
        const auto status = denoising_filter_create(queue, std::out_ptr(filter), &error);
        const auto made = outcome_of(status, (__bridge_transfer NSError*)error);
        INFO(made.message);
        REQUIRE(made.status == scheduling_status_done);
    }

    auto texture(auto sample, Storage storage = Storage::buffer, NSUInteger width = columns, NSUInteger height = rows, MTLResourceOptions options = MTLResourceStorageModeShared) const
        -> id<MTLTexture> {
        const auto content = std::views::indices(width * height) | std::views::transform(sample) | std::ranges::to<std::vector>();
        const auto placed = [&](MTLPixelFormat format, bool linear, auto level) {
            MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
            descriptor.resourceOptions = options;
            descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            const auto over = [&] {
                const auto alignment = [device minimumLinearTextureAlignmentForPixelFormat:format];
                const auto row = (width * sizeof(content.front()) / alignment + 2U) * alignment;
                return [[device newBufferWithLength:alignment + row * height options:options] newTextureWithDescriptor:descriptor offset:alignment bytesPerRow:row];
            };
            const id<MTLTexture> made = linear ? over() : [device newTextureWithDescriptor:descriptor];
            REQUIRE(made != nil);
            const auto texels = content
                                | std::views::transform([&](const std::array<float, 4>& texel) { return std::apply([&](auto... lane) { return std::array{level(lane)...}; }, texel); })
                                | std::ranges::to<std::vector>();
            [made replaceRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U withBytes:texels.data() bytesPerRow:width * sizeof(texels.front())];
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

    auto execute(const denoising_request& request) const -> Outcome {
        void* error = nullptr;
        const auto status = denoising_filter_execute(filter.get(), &request, &error);
        return outcome_of(status, (__bridge_transfer NSError*)error);
    }

    auto done(const denoising_request& request) const -> void {
        const auto outcome = execute(request);
        INFO(outcome.message);
        REQUIRE(outcome.status == scheduling_status_done);
    }

    auto stock(const Cleaning& cleaning,
        const std::vector<std::array<float, 4>>& image,
        const std::vector<std::array<float, 4>>& albedo = {},
        const std::vector<std::array<float, 4>>& normal = {},
        NSUInteger width = columns) const -> std::vector<std::array<float, 4>> {
        constexpr auto measured = std::numeric_limits<float>::quiet_NaN();
        constexpr auto pixel = sizeof(std::array<float, 4>);
        auto reference = oidn::newMetalDevice(queue);
        reference.commit();
        const auto stored = [&](const std::vector<std::array<float, 4>>& pixels) {
            auto held = reference.newBuffer(pixels.size() * pixel);
            held.write(0U, held.getSize(), pixels.data());
            return held;
        };
        const auto run = [&](const std::string& family, std::vector<std::pair<std::string, oidn::BufferRef>> pictures, const std::vector<std::string>& flags, float scale) {
            const auto output = reference.newBuffer(image.size() * pixel);
            auto network = reference.newFilter(family.c_str());
            pictures.emplace_back("output", output);
            std::ranges::for_each(
                pictures, [&](const auto& picture) { network.setImage(picture.first.c_str(), picture.second, oidn::Format::Float3, width, image.size() / width, 0U, pixel, width * pixel); });
            std::ranges::for_each(flags, [&](const std::string& flag) { network.set(flag.c_str(), true); });
            network.set("quality", cleaning.stock);
            network.set("inputScale", scale);
            network.commit();
            network.execute();
            return output;
        };
        std::vector pictures{std::pair{cleaning.input, stored(image)}};
        const auto guide = [&](const std::string& name, const std::vector<std::array<float, 4>>& pixels) {
            pictures.emplace_back(name, cleaning.guides == denoising_guides_filtered ? run("RT", {{name, stored(pixels)}}, {}, measured) : stored(pixels));
        };
        std::ranges::for_each(std::views::repeat(albedo, cleaning.albedo ? 1 : 0), [&](const auto& pixels) { guide("albedo", pixels); });
        std::ranges::for_each(std::views::repeat(normal, cleaning.normal ? 1 : 0), [&](const auto& pixels) { guide("normal", pixels); });
        const auto output = run(cleaning.family, pictures, cleaning.flags, cleaning.input_scale > 0.0F ? cleaning.input_scale : measured);
        const char* message = nullptr;
        const auto refused = reference.getError(message);
        INFO((message != nullptr ? message : ""));
        REQUIRE(refused == oidn::Error::None);
        std::vector<std::array<float, 4>> cleaned(image.size());
        output.read(0U, output.getSize(), cleaned.data());
        return cleaned;
    }
};

auto check_cleaned(const std::vector<std::array<float, 4>>& actual, const std::vector<std::array<float, 4>>& expected, const std::vector<std::array<float, 4>>& image, double tolerance = 1.0e-5)
    -> void {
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
                {.quality = denoising_quality_high, .encoding = denoising_encoding_srgb, .storage = Storage::texture, .target = Target::apart, .stock = oidn::Quality::High, .flags = {"srgb"}},
                {.encoding = denoising_encoding_linear, .input_scale = 0.35F, .storage = Storage::half, .target = Target::apart, .tolerance = 1.0e-3, .flags = {}},
                {.encoding = denoising_encoding_srgb, .albedo = true, .storage = Storage::display, .tolerance = 1.0 / 255.0, .flags = {"srgb"}},
                {.albedo = true, .normal = true, .storage = Storage::texture, .memory = 1U},
                {.guides = denoising_guides_clean, .albedo = true, .normal = true, .target = Target::apart, .flags = {"hdr", "cleanAux"}},
                {.guides = denoising_guides_clean, .albedo = true, .target = Target::albedo, .flags = {"hdr", "cleanAux"}},
                {.guides = denoising_guides_filtered, .albedo = true, .normal = true, .followed = true, .flags = {"hdr", "cleanAux"}},
                {.guides = denoising_guides_filtered, .albedo = true, .normal = true, .storage = Storage::texture, .flags = {"hdr", "cleanAux"}},
                {.kind = denoising_kind_lightmap, .family = "RTLightmap", .flags = {}},
                {.kind = denoising_kind_directional_lightmap, .family = "RTLightmap", .flags = {"directional"}},
                {.kind = denoising_kind_albedo, .input = "albedo", .flags = {}},
                {.kind = denoising_kind_normal, .quality = denoising_quality_balanced, .stock = oidn::Quality::Balanced, .input = "normal", .flags = {}}}));
        CAPTURE(cleaning.kind, cleaning.quality, cleaning.encoding, cleaning.guides, cleaning.albedo, cleaning.normal, cleaning.storage, cleaning.target);
        const Fixture fixture;
        const auto image = fixture.texture(noisy, cleaning.storage);
        const auto albedo = fixture.texture(painted, cleaning.storage);
        const auto normal = fixture.texture(facing, cleaning.storage);
        const auto drawn = pixels_of(image);
        const auto colors = pixels_of(albedo);
        const auto directions = pixels_of(normal);
        const auto output = std::array{image, fixture.texture(facing, cleaning.storage), albedo}[std::to_underlying(cleaning.target)];
        double share = 0.0;
        auto request = cleaning.request(image, cleaning.target == Target::image ? nil : output);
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
            Cleaning{.kind = denoising_kind_albedo, .input = "albedo", .flags = {}},
            Cleaning{.quality = denoising_quality_balanced, .stock = oidn::Quality::Balanced}
        };
        const auto each = std::views::indices(queued.size());
        Fixture fixture;
        const auto images = each | std::views::transform([&](std::size_t phase) {
            return fixture.texture([phase](std::size_t at) { return noisy(at + phase); }, Storage::buffer, phase == 1U ? 24U : columns, 40U);
        }) | std::ranges::to<std::vector>();
        const auto seen = images | std::views::transform([&](id<MTLTexture> image) { return fixture.texture(facing, Storage::texture, image.width, image.height); }) | std::ranges::to<std::vector>();
        const auto albedo = fixture.texture(painted, Storage::buffer, columns, 40U);
        const auto normal = fixture.texture(facing, Storage::buffer, columns, 40U);
        const auto drawn = images | std::views::transform(pixels_of) | std::ranges::to<std::vector>();
        const auto expected =
            each | std::views::transform([&](std::size_t at) { return fixture.stock(queued[at], drawn[at], pixels_of(albedo), pixels_of(normal), images[at].width); }) | std::ranges::to<std::vector>();
        Report report{.ended = std::latch{std::ssize(queued)}};
        std::array<scheduling_status, queued.size()> taken{};
        {
            std::array<std::jthread, queued.size()> workers;
            std::ranges::transform(each, workers.begin(), [&](std::size_t at) {
                return std::jthread{[&, at] {
                    @autoreleasepool {
                        auto request = queued[at].request(images[at]);
                        request.albedo = queued[at].albedo ? albedo : nil;
                        request.normal = queued[at].normal ? normal : nil;
                        request.finished = reported;
                        request.context = &report;
                        taken[at] = fixture.execute(request).status;
                    }
                }};
            });
        }
        REQUIRE(std::ranges::count(taken, scheduling_status_done) == std::ssize(queued));
        const id<MTLCommandBuffer> after = [fixture.queue commandBuffer];
        const id<MTLBlitCommandEncoder> encoder = [after blitCommandEncoder];
        std::ranges::for_each(each, [&](std::size_t at) { [encoder copyFromTexture:images[at] toTexture:seen[at]]; });
        [encoder endEncoding];
        [after commit];
        fixture.filter.reset();
        [after waitUntilCompleted];
        std::ranges::for_each(each, [&](std::size_t at) { check_cleaned(pixels_of(seen[at]), expected[at], drawn[at]); });
        report.ended.wait();
        CHECK(report.calls.load(std::memory_order_relaxed) == queued.size());
        CHECK(std::ranges::count(report.outcomes, scheduling_status_done, &Outcome::status) == std::ssize(queued));
    }
}

TEST_CASE("A window that starts on the grid and goes on for the reach cleans the part kept of it as the whole picture does", "[gpu][denoising]") {
    @autoreleasepool {
        const auto guides = GENERATE(denoising_guides_clean, denoising_guides_filtered);
        CAPTURE(guides);
        const Cleaning cleaning{.quality = denoising_quality_high, .guides = guides, .input_scale = 0.5F};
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
            auto request = cleaning.request(image);
            const id<MTLTexture> albedo __attribute__((objc_precise_lifetime)) = cut(painted);
            const id<MTLTexture> normal __attribute__((objc_precise_lifetime)) = cut(facing);
            request.albedo = albedo;
            request.normal = normal;
            fixture.done(request);
            const auto first = reach.grid + reach.pixels - start;
            return pixels_of(image)
                   | std::views::enumerate
                   | std::views::filter([=](const auto& entry) {
                         const auto column = static_cast<NSUInteger>(std::get<0>(entry)) % width;
                         return column >= first && column < first + kept;
                     })
                   | std::views::values
                   | std::ranges::to<std::vector>();
        };
        std::ranges::for_each(std::views::zip(cleaned(reach.grid, window), cleaned(0U, whole)), [](const auto& pair) static {
            const auto& [mine, theirs] = pair;
            CHECK_THAT(mine, Catch::Matchers::RangeEquals(theirs, test::Tolerance{1.0e-4, 1.0e-4}));
        });
    }
}

TEST_CASE("A request the filter cannot take, or one already stopped, is refused by its field, without a report or a changed picture", "[abi][denoising]") {
    @autoreleasepool {
        struct Refusal : Fixture {
            id<MTLTexture> alternative{};

            auto keep(id<MTLTexture> _Nullable supplied) -> id<MTLTexture> _Nonnull {
                alternative = supplied;
                REQUIRE(alternative != nil);
                return alternative;
            }
        };

        const auto [change, control, status] = GENERATE(table<void (*)(Refusal&, denoising_request&), std::string, scheduling_status>(
            {{[](Refusal&, denoising_request& request) static { request.cancelled = &stop; }, "", scheduling_status_cancelled},
                {[](Refusal&, denoising_request& request) static { request = {}; }, "image", scheduling_status_missing},
                {[](Refusal&, denoising_request& request) static { request.normal = request.image; }, "albedo", scheduling_status_missing},
                {[](Refusal&, denoising_request& request) static {
                     request.kind = denoising_kind_lightmap;
                     request.albedo = request.image;
                 },
                    "albedo",
                    scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static {
                     request.kind = denoising_kind_normal;
                     request.encoding = denoising_encoding_srgb;
                 },
                    "encoding",
                    scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static { request.kind = std::bit_cast<denoising_kind>(5U); }, "kind", scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static { request.quality = std::bit_cast<denoising_quality>(3U); }, "quality", scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static { request.encoding = std::bit_cast<denoising_encoding>(3U); }, "encoding", scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static { request.guides = std::bit_cast<denoising_guides>(3U); }, "guides", scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static { request.input_scale = std::numeric_limits<float>::quiet_NaN(); }, "input_scale", scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static { request.input_scale = std::numeric_limits<float>::infinity(); }, "input_scale", scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static { request.input_scale = -0.01F; }, "input_scale", scheduling_status_invalid},
                {[](Refusal&, denoising_request& request) static {
                     request.kind = denoising_kind_albedo;
                     request.input_scale = 0.5F;
                 },
                    "input_scale",
                    scheduling_status_invalid},
                {[](Refusal& fixture, denoising_request& request) static {
                     request.image = fixture.keep([fixture.device newTextureWithDescriptor:[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                                                                              width:columns
                                                                                                                                             height:rows
                                                                                                                                          mipmapped:NO]]);
                 },
                    "image",
                    scheduling_status_invalid},
                {[](Refusal& fixture, denoising_request& request) static { request.albedo = fixture.keep(fixture.texture(painted, Storage::buffer, rows, columns)); },
                    "albedo",
                    scheduling_status_invalid},
                {[](Refusal& fixture, denoising_request& request) static {
                     request.albedo = request.image;
                     request.normal = fixture.keep(fixture.texture(facing, Storage::buffer, rows, columns));
                 },
                    "normal",
                    scheduling_status_invalid},
                {[](Refusal& fixture, denoising_request& request) static { request.output = fixture.keep(fixture.texture(noisy, Storage::buffer, rows, columns)); },
                    "output",
                    scheduling_status_invalid},
                {[](Refusal& fixture, denoising_request& request) static {
                     request.output = fixture.keep(fixture.texture(noisy, Storage::texture, columns, rows, MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked));
                 },
                    "output",
                    scheduling_status_invalid}}));
        Refusal fixture;
        const auto image = fixture.texture(noisy);
        const auto drawn = pixels_of(image);
        Report report{.ended = std::latch{0}};
        auto request = Cleaning{}.request(image);
        change(fixture, request);
        request.finished = reported;
        request.context = &report;
        const auto outcome = fixture.execute(request);
        CHECK(outcome.status == status);
        CHECK(outcome.control == control);
        CHECK(report.calls.load(std::memory_order_relaxed) == 0U);
        CHECK(pixels_of(image) == drawn);
    }
}

TEST_CASE("A request short of memory is refused with the least that cleans its picture", "[gpu][denoising]") {
    @autoreleasepool {
        constexpr NSUInteger side = 512U;
        constexpr auto mebibyte = std::uint64_t{1} << 20U;
        const Fixture fixture;
        const auto image = fixture.texture(noisy, Storage::texture, side, side);
        const auto drawn = pixels_of(image);
        auto request = Cleaning{.memory = mebibyte}.request(image);
        const id<MTLTexture> albedo __attribute__((objc_precise_lifetime)) = fixture.texture(painted, Storage::texture, side, side);
        request.albedo = albedo;
        const auto outcome = fixture.execute(request);
        CHECK(outcome.status == scheduling_status_out_of_memory);
        CHECK(outcome.control == "memory");
        const auto least = static_cast<std::uint64_t>(outcome.least);
        CAPTURE(least);
        request.memory = least - mebibyte;
        CHECK(fixture.execute(request).status == scheduling_status_out_of_memory);
        CHECK(pixels_of(image) == drawn);
        request.memory = least;
        fixture.done(request);
    }
}
