#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <OpenImageDenoise/oidn.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <latch>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <thread>
#include <type_traits>
#include <utility>
#include <vector>

#include "graphics/denoising/denoising.h"
#include "graphics/denoising/interface_digest.h"
#include "metal/compute_harness.hpp"
#include "testing/string_makers.hpp"
#include "testing/tolerance.hpp"

namespace {

using test::metal::buffer_span;
using test::metal::checked;
using test::metal::default_device;
using test::metal::supporting;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Storage : std::uint8_t { buffer, texture };

struct Shape {
    denoising_kind kind{denoising_kind_beauty};
    denoising_quality quality{denoising_quality_fast};
    denoising_encoding encoding{denoising_encoding_hdr};
    denoising_guides guides{denoising_guides_noisy};
    bool albedo{};
    bool normal{};
    float input_scale{};
    std::uint64_t memory{};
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

constexpr auto alpha = [](const std::array<float, 4>& pixel) static { return pixel[3]; };

auto picture_of(auto sample, NSUInteger width = columns, NSUInteger height = rows) -> std::vector<std::array<float, 4>> {
    return std::views::indices(width * height) | std::views::transform(sample) | std::ranges::to<std::vector>();
}

auto outcome_of(scheduling_status status, const void* error) -> Outcome {
    const NSError* const held = (__bridge_transfer NSError*)error;
    const auto words = [](NSString* text) static { return text != nil ? std::string{text.UTF8String} : std::string{}; };
    return {
        .status = status, .message = words(held.localizedDescription), .control = words(held.userInfo[@SCHEDULING_ERROR_CONTROL_KEY]), .least = [held.userInfo[@SCHEDULING_ERROR_LEAST_KEY] doubleValue]
    };
}

auto request_of(const Shape& shape, id<MTLTexture> image, id<MTLTexture> output = nil) -> denoising_request {
    return {
        .image = image,
        .output = output,
        .albedo = nil,
        .normal = nil,
        .cancelled = nullptr,
        .share = nullptr,
        .finished = nullptr,
        .context = nullptr,
        .memory = shape.memory,
        .kind = shape.kind,
        .quality = shape.quality,
        .encoding = shape.encoding,
        .guides = shape.guides,
        .input_scale = shape.input_scale
    };
}

struct Fixture {
    id<MTLDevice> device = checked(default_device());
    id<MTLCommandQueue> queue = [device newCommandQueue];
    std::unique_ptr<denoising_filter, std::constant_wrapper<denoising_filter_destroy>> filter;

    Fixture() {
        checked(supporting(device, "OpenImageDenoise Metal devices", oidn::isMetalDeviceSupported(device)));
        void* error = nullptr;
        const auto made = outcome_of(denoising_filter_create(queue, std::out_ptr(filter), &error), error);
        INFO(made.message);
        REQUIRE(made.status == scheduling_status_done);
    }

    auto texture(const std::vector<std::array<float, 4>>& content, Storage storage, NSUInteger width = columns, MTLResourceOptions options = MTLResourceStorageModeShared) const -> id<MTLTexture> {
        const auto height = content.size() / width;
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:width height:height mipmapped:NO];
        descriptor.resourceOptions = options;
        const auto alignment = [device minimumLinearTextureAlignmentForPixelFormat:descriptor.pixelFormat];
        const auto row = (width * sizeof(std::array<float, 4>) + alignment - 1U) / alignment * alignment;
        const id<MTLTexture> made = storage == Storage::buffer ? [[device newBufferWithLength:row * height options:options] newTextureWithDescriptor:descriptor offset:0U bytesPerRow:row]
                                                               : [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        [made replaceRegion:MTLRegionMake2D(0U, 0U, width, height) mipmapLevel:0U withBytes:content.data() bytesPerRow:width * sizeof(std::array<float, 4>)];
        return made;
    }

    auto display(MTLPixelFormat format, const std::vector<std::array<std::uint8_t, 4>>& content) const -> id<MTLTexture> {
        MTLTextureDescriptor* const descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:columns height:content.size() / columns mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        const id<MTLTexture> made = [device newTextureWithDescriptor:descriptor];
        REQUIRE(made != nil);
        [made replaceRegion:MTLRegionMake2D(0U, 0U, made.width, made.height) mipmapLevel:0U withBytes:content.data() bytesPerRow:columns * sizeof(std::array<std::uint8_t, 4>)];
        return made;
    }

    auto execute(const denoising_request& request) const -> Outcome {
        void* error = nullptr;
        const auto status = denoising_filter_execute(filter.get(), &request, &error);
        return outcome_of(status, error);
    }

    auto expected(const Shape& shape,
        const std::vector<std::array<float, 4>>& image,
        const std::vector<std::array<float, 4>>& albedo,
        const std::vector<std::array<float, 4>>& normal,
        NSUInteger width = columns) const -> std::vector<std::array<float, 4>>;
};

auto pixels_of(id<MTLTexture> texture) -> std::vector<std::array<float, 4>> {
    std::vector<std::array<float, 4>> content(texture.width * texture.height);
    [texture getBytes:content.data() bytesPerRow:texture.width * sizeof(std::array<float, 4>) fromRegion:MTLRegionMake2D(0U, 0U, texture.width, texture.height) mipmapLevel:0U];
    return content;
}

struct Network {
    std::string kind;
    std::string input;
};

auto network_of(denoising_kind kind) -> Network {
    switch (kind) {
    case denoising_kind_beauty:
        return {.kind = "RT", .input = "color"};
    case denoising_kind_lightmap:
    case denoising_kind_directional_lightmap:
        return {.kind = "RTLightmap", .input = "color"};
    case denoising_kind_albedo:
        return {.kind = "RT", .input = "albedo"};
    case denoising_kind_normal:
        return {.kind = "RT", .input = "normal"};
    }
}

auto quality_of(denoising_quality quality) -> oidn::Quality {
    switch (quality) {
    case denoising_quality_fast:
        return oidn::Quality::Fast;
    case denoising_quality_balanced:
        return oidn::Quality::Balanced;
    case denoising_quality_high:
        return oidn::Quality::High;
    }
}

struct Setting {
    std::string name;
    bool value;
};

auto settings_of(const Shape& shape) -> std::vector<Setting> {
    switch (shape.kind) {
    case denoising_kind_beauty:
        return {
            {.name = "hdr", .value = shape.encoding == denoising_encoding_hdr},
            {.name = "srgb", .value = shape.encoding == denoising_encoding_srgb},
            {.name = "cleanAux", .value = shape.guides != denoising_guides_noisy}
        };
    case denoising_kind_directional_lightmap:
        return {{.name = "directional", .value = true}};
    case denoising_kind_lightmap:
    case denoising_kind_albedo:
    case denoising_kind_normal:
        return {};
    }
}

auto Fixture::expected(
    const Shape& shape, const std::vector<std::array<float, 4>>& image, const std::vector<std::array<float, 4>>& albedo, const std::vector<std::array<float, 4>>& normal, NSUInteger width) const
    -> std::vector<std::array<float, 4>> {
    const auto [kind, input] = network_of(shape.kind);
    auto reference = oidn::newMetalDevice(queue);
    reference.commit();
    const auto stored = [&](const std::vector<std::array<float, 4>>& content) {
        const auto bytes = std::as_bytes(std::span{content});
        return [device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
    };
    const auto filtered = [&](const std::string& family, const std::string& picture, id<MTLBuffer> source, auto arrange) {
        const id<MTLBuffer> output = [device newBufferWithLength:source.length options:MTLResourceStorageModeShared];
        auto network = reference.newFilter(family.c_str());
        const auto attach = [&](const std::string& name, id<MTLBuffer> buffer) {
            network.setImage(name.c_str(), reference.newBuffer(buffer), oidn::Format::Float3, width, image.size() / width, 0U, sizeof(std::array<float, 4>), width * sizeof(std::array<float, 4>));
        };
        attach(picture, source);
        attach("output", output);
        network.set("quality", quality_of(shape.quality));
        arrange(network, attach);
        network.commit();
        network.execute();
        const char* message = nullptr;
        const auto refused = reference.getError(message);
        INFO((message != nullptr ? message : ""));
        REQUIRE(refused == oidn::Error::None);
        return output;
    };
    const auto cleaned = [&](const std::string& name, const std::vector<std::array<float, 4>>& guide) {
        return shape.guides == denoising_guides_filtered ? filtered("RT", name, stored(guide), [](auto&, const auto&) static {}) : stored(guide);
    };
    const auto output = filtered(kind, input, stored(image), [&](oidn::FilterRef& network, const auto& attach) {
        const auto guides = std::array{std::pair{"albedo", shape.albedo ? std::optional{albedo} : std::nullopt}, std::pair{"normal", shape.normal ? std::optional{normal} : std::nullopt}};
        std::ranges::for_each(
            guides, [&](const auto& guide) { std::ranges::for_each(guide.second, [&](const std::vector<std::array<float, 4>>& content) { attach(guide.first, cleaned(guide.first, content)); }); });
        network.set("inputScale", shape.input_scale > 0.0F ? shape.input_scale : std::numeric_limits<float>::quiet_NaN());
        std::ranges::for_each(settings_of(shape), [&](const Setting& setting) { network.set(setting.name.c_str(), setting.value); });
    });
    const auto bytes = buffer_span<const std::array<float, 4>>(output);
    return {bytes.begin(), bytes.end()};
}

auto check_cleaned(const std::vector<std::array<float, 4>>& actual, const std::vector<std::array<float, 4>>& expected, const std::vector<std::array<float, 4>>& image) -> void {
    constexpr auto color = [](const std::array<float, 4>& pixel) static { return std::array{pixel[0], pixel[1], pixel[2]}; };
    CHECK(std::ranges::equal(actual, image, {}, alpha, alpha));
    CHECK_FALSE(std::ranges::equal(actual, image, {}, color, color));
    std::ranges::for_each(std::views::zip(actual, expected), [&](const auto& pair) {
        const auto& [mine, theirs] = pair;
        CHECK_THAT(color(mine), Catch::Matchers::RangeEquals(color(theirs), test::Tolerance{1.0e-5, 1.0e-5}));
    });
}

constexpr auto reported = [](void* context, scheduling_status status, void* error) static {
    auto& report = *static_cast<Report*>(context);
    report.outcomes[report.calls.fetch_add(1U, std::memory_order_relaxed)] = outcome_of(status, error);
    report.ended.count_down();
};

constexpr auto shapes = std::to_array<Shape>(
    {{},
        {.quality = denoising_quality_high, .encoding = denoising_encoding_srgb},
        {.encoding = denoising_encoding_linear, .input_scale = 0.35F},
        {.albedo = true, .memory = 1U},
        {.guides = denoising_guides_clean, .albedo = true, .normal = true},
        {.guides = denoising_guides_filtered, .albedo = true, .normal = true},
        {.kind = denoising_kind_lightmap},
        {.kind = denoising_kind_directional_lightmap},
        {.kind = denoising_kind_albedo},
        {.kind = denoising_kind_normal, .quality = denoising_quality_balanced}});

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A picture is cleaned as Open Image Denoise cleans it, whether its texture lies in a buffer or not, and its guides stay as they were", "[gpu][denoising]") {
    @autoreleasepool {
        const Shape shape = GENERATE(from_range(shapes));
        const auto storage = GENERATE(Storage::buffer, Storage::texture);
        const bool apart = GENERATE(false, true);
        CAPTURE(shape.kind, shape.quality, shape.encoding, shape.guides, shape.albedo, shape.normal, storage, apart);
        const Fixture fixture;
        const auto content = picture_of(noisy);
        const auto albedo = picture_of(painted);
        const auto normal = picture_of(facing);
        const auto image = fixture.texture(content, storage);
        const auto output = apart ? fixture.texture(picture_of([](std::size_t) static { return std::array<float, 4>{-1.0F, -1.0F, -1.0F, -1.0F}; }), storage) : nil;
        const auto surface = fixture.texture(albedo, storage);
        const auto direction = fixture.texture(normal, storage);
        auto request = request_of(shape, image, output);
        request.albedo = shape.albedo ? surface : nil;
        request.normal = shape.normal ? direction : nil;
        const auto outcome = fixture.execute(request);
        INFO(outcome.message);
        REQUIRE(outcome.status == scheduling_status_done);
        check_cleaned(pixels_of(apart ? output : image), fixture.expected(shape, content, albedo, normal), content);
        CHECK((!apart || pixels_of(image) == content));
        CHECK(pixels_of(surface) == albedo);
        CHECK(pixels_of(direction) == normal);
    }
}

TEST_CASE("A guide that shares its memory with the output is read before the picture covers it", "[gpu][denoising]") {
    @autoreleasepool {
        constexpr Shape shape{.guides = denoising_guides_clean, .albedo = true};
        const Fixture fixture;
        const auto content = picture_of(noisy);
        const auto albedo = picture_of(painted);
        const auto image = fixture.texture(content, Storage::buffer);
        const auto both = fixture.texture(albedo, Storage::buffer);
        auto request = request_of(shape, image, both);
        request.albedo = both;
        REQUIRE(fixture.execute(request).status == scheduling_status_done);
        check_cleaned(pixels_of(both), fixture.expected(shape, content, albedo, {}), content);
    }
}

TEST_CASE("Requests queue without waiting, work committed after them sees their pictures, and each reports once after the filter is gone", "[gpu][denoising]") {
    @autoreleasepool {
        constexpr std::array queued{Shape{}, Shape{}, Shape{.kind = denoising_kind_albedo}, Shape{.quality = denoising_quality_balanced}};
        Fixture fixture;
        const auto contents = std::views::indices(queued.size()) | std::views::transform([](std::size_t phase) static {
            const auto width = phase == 1U ? 24U : columns;
            return std::pair{width, picture_of([phase](std::size_t at) { return noisy(at + phase); }, width, 40U)};
        }) | std::ranges::to<std::vector>();
        const auto images = contents | std::views::transform([&](const auto& content) { return fixture.texture(content.second, Storage::buffer, content.first); }) | std::ranges::to<std::vector>();
        const auto references = std::views::zip_transform([&](const Shape& shape, const auto& content) { return fixture.expected(shape, content.second, {}, {}, content.first); }, queued, contents)
                                | std::ranges::to<std::vector>();
        const auto seen = contents | std::views::transform([&](const auto& content) { return fixture.texture(content.second, Storage::texture, content.first); }) | std::ranges::to<std::vector>();
        Report report{.ended = std::latch{std::ssize(queued)}};
        std::ranges::for_each(std::views::zip(queued, images), [&](const auto& entry) {
            const auto& [shape, image] = entry;
            auto request = request_of(shape, image);
            request.finished = reported;
            request.context = &report;
            REQUIRE(fixture.execute(request).status == scheduling_status_done);
        });
        const id<MTLCommandBuffer> after = [fixture.queue commandBuffer];
        const id<MTLBlitCommandEncoder> encoder = [after blitCommandEncoder];
        std::ranges::for_each(std::views::zip(images, seen), [&](const auto& entry) { [encoder copyFromTexture:std::get<0>(entry) toTexture:std::get<1>(entry)]; });
        [encoder endEncoding];
        [after commit];
        fixture.filter.reset();
        [after waitUntilCompleted];
        std::ranges::for_each(std::views::zip(seen, references, contents), [](const auto& entry) static {
            const auto& [texture, reference, content] = entry;
            check_cleaned(pixels_of(texture), reference, content.second);
        });
        report.ended.wait();
        CHECK(report.calls.load(std::memory_order_relaxed) == queued.size());
        CHECK(std::ranges::all_of(report.outcomes, [](const Outcome& outcome) static { return outcome.status == scheduling_status_done && outcome.message.empty(); }));
    }
}

TEST_CASE("Two threads that wait for their own requests each get their own picture", "[gpu][denoising][concurrency]") {
    @autoreleasepool {
        const Fixture fixture;
        const std::array contents{picture_of(noisy), picture_of([](std::size_t at) static { return noisy(at + 3U); })};
        const std::array images{fixture.texture(contents[0], Storage::buffer), fixture.texture(contents[1], Storage::texture)};
        std::array<scheduling_status, 2> statuses{};
        const auto run = [&](std::size_t at) {
            @autoreleasepool {
                statuses[at] = fixture.execute(request_of({}, images[at])).status;
            }
        };
        {
            const std::jthread worker{[&] { run(0U); }};
            run(1U);
        }
        std::ranges::for_each(std::views::indices(images.size()), [&](std::size_t at) {
            CHECK(statuses[at] == scheduling_status_done);
            check_cleaned(pixels_of(images[at]), fixture.expected({}, contents[at], {}, {}), contents[at]);
        });
    }
}

TEST_CASE("A stopped request answers as cancelled without a report, and the next one is cleaned with its share counted to 1", "[gpu][denoising]") {
    @autoreleasepool {
        const Fixture fixture;
        const auto content = picture_of(noisy);
        const auto image = fixture.texture(content, Storage::buffer);
        std::uint32_t cancelled = 1U;
        double share = 0.0;
        Report report{.ended = std::latch{1}};
        auto request = request_of({}, image);
        request.cancelled = &cancelled;
        request.share = &share;
        request.finished = reported;
        request.context = &report;
        CHECK(fixture.execute(request).status == scheduling_status_cancelled);
        CHECK(report.calls.load(std::memory_order_relaxed) == 0U);
        CHECK(pixels_of(image) == content);
        cancelled = 0U;
        REQUIRE(fixture.execute(request).status == scheduling_status_done);
        CHECK(share >= 1.0);
        report.ended.wait();
        CHECK(report.calls.load(std::memory_order_relaxed) == 1U);
        check_cleaned(pixels_of(image), fixture.expected({}, content, {}, {}), content);
    }
}

TEST_CASE("A picture and its guides in the formats of a display are converted both ways", "[gpu][denoising]") {
    @autoreleasepool {
        constexpr Shape shape{.encoding = denoising_encoding_srgb, .albedo = true};
        constexpr auto unit = [](std::uint8_t level) static { return static_cast<float>(static_cast<_Float16>(static_cast<float>(level) / 255.0F)); };
        const auto units = [&](const std::array<std::uint8_t, 4>& texel) { return std::array{unit(texel[0]), unit(texel[1]), unit(texel[2]), unit(texel[3])}; };
        const auto levels = [](auto sample) {
            return picture_of(sample) | std::views::transform([](const std::array<float, 4>& texel) static {
                const auto level = [&](std::size_t channel) { return static_cast<std::uint8_t>(std::lround(255.0F * texel[channel])); };
                return std::array{level(0U), level(1U), level(2U), level(3U)};
            }) | std::ranges::to<std::vector>();
        };
        const auto content = levels(noisy);
        const auto albedo = levels(painted);
        const Fixture fixture;
        const auto image = fixture.display(MTLPixelFormatRGBA8Unorm, content);
        const auto surface = fixture.display(MTLPixelFormatRGBA8Unorm, albedo);
        auto request = request_of(shape, image);
        request.albedo = surface;
        const auto outcome = fixture.execute(request);
        INFO(outcome.message);
        REQUIRE(outcome.status == scheduling_status_done);
        std::vector<std::array<std::uint8_t, 4>> cleaned(content.size());
        [image getBytes:cleaned.data() bytesPerRow:columns * sizeof(std::array<std::uint8_t, 4>) fromRegion:MTLRegionMake2D(0U, 0U, columns, rows) mipmapLevel:0U];
        const auto expected =
            fixture.expected(shape, content | std::views::transform(units) | std::ranges::to<std::vector>(), albedo | std::views::transform(units) | std::ranges::to<std::vector>(), {});
        CHECK(std::ranges::equal(cleaned, content, {}, [](const auto& texel) static { return texel[3]; }, [](const auto& texel) static { return texel[3]; }));
        CHECK(std::ranges::all_of(std::views::zip(cleaned, expected), [&](const auto& pair) {
            const auto& [mine, theirs] = pair;
            return std::ranges::all_of(
                std::views::indices(3UZ), [&](std::size_t channel) { return std::abs(static_cast<float>(mine[channel]) - 255.0F * std::clamp(theirs[channel], 0.0F, 1.0F)) <= 1.0F; });
        }));
    }
}

TEST_CASE("A window that starts on the grid and goes on for the reach cleans the part kept of it as the whole picture does", "[gpu][denoising]") {
    @autoreleasepool {
        constexpr NSUInteger height = 48U;
        const auto guides = GENERATE(denoising_guides_clean, denoising_guides_filtered);
        CAPTURE(guides);
        const Shape shape{.quality = denoising_quality_high, .guides = guides, .input_scale = 0.5F};
        const Fixture fixture;
        denoising_reach reach{};
        void* error = nullptr;
        const auto answered = outcome_of(denoising_filter_reach_read(fixture.filter.get(), guides, &reach, &error), error);
        INFO(answered.message);
        REQUIRE(answered.status == scheduling_status_done);
        REQUIRE(reach.grid > 0U);
        REQUIRE(reach.pixels > 0U);
        const NSUInteger kept = 2U * reach.grid;
        const NSUInteger window = 2U * reach.pixels + kept;
        const NSUInteger whole = window + 2U * reach.grid;
        const auto cleaned = [&](NSUInteger start, NSUInteger width) {
            const auto cut = [&](auto sample) {
                return fixture.texture(picture_of([&](std::size_t at) { return sample(at / width * whole + start + at % width); }, width, height), Storage::buffer, width);
            };
            const auto image = cut(noisy);
            const auto albedo = cut(painted);
            const auto normal = cut(facing);
            auto request = request_of(shape, image);
            request.albedo = albedo;
            request.normal = normal;
            const auto outcome = fixture.execute(request);
            INFO(outcome.message);
            REQUIRE(outcome.status == scheduling_status_done);
            const auto content = pixels_of(image);
            const auto first = reach.grid + reach.pixels - start;
            return content
                   | std::views::chunk(width)
                   | std::views::transform([&](auto row) { return row | std::views::drop(first) | std::views::take(kept); })
                   | std::views::join
                   | std::ranges::to<std::vector>();
        };
        std::ranges::for_each(std::views::zip(cleaned(reach.grid, window), cleaned(0U, whole)), [](const auto& pair) static {
            const auto& [mine, theirs] = pair;
            CHECK_THAT(mine, Catch::Matchers::RangeEquals(theirs, test::Tolerance{1.0e-4, 1.0e-4}));
        });
    }
}

TEST_CASE("A request the filter cannot take is refused by the name of its field, without a report or a changed picture", "[abi][denoising]") {
    @autoreleasepool {
        const auto [change, control, status] = GENERATE(table<void (*)(const Fixture&, denoising_request&), std::string, scheduling_status>(
            {{[](const Fixture&, denoising_request& request) static { request.image = nil; }, "image", scheduling_status_missing},
                {[](const Fixture&, denoising_request& request) static { request.kind = static_cast<denoising_kind>(9U); }, "kind", scheduling_status_invalid},
                {[](const Fixture&, denoising_request& request) static { request.normal = request.image; }, "albedo", scheduling_status_missing},
                {[](const Fixture&, denoising_request& request) static {
                     request.kind = denoising_kind_lightmap;
                     request.albedo = request.image;
                 },
                    "albedo",
                    scheduling_status_invalid},
                {[](const Fixture&, denoising_request& request) static {
                     request.kind = denoising_kind_normal;
                     request.encoding = denoising_encoding_srgb;
                 },
                    "encoding",
                    scheduling_status_invalid},
                {[](const Fixture&, denoising_request& request) static { request.input_scale = std::numeric_limits<float>::quiet_NaN(); }, "input_scale", scheduling_status_invalid}}));
        const Fixture fixture;
        const auto content = picture_of(noisy);
        const auto image = fixture.texture(content, Storage::buffer);
        Report report{.ended = std::latch{0}};
        auto request = request_of({}, image);
        request.finished = reported;
        request.context = &report;
        change(fixture, request);
        const auto outcome = fixture.execute(request);
        CHECK(outcome.status == status);
        CHECK(outcome.control == control);
        CHECK(report.calls.load(std::memory_order_relaxed) == 0U);
        CHECK(pixels_of(image) == content);
    }
}

TEST_CASE("A texture of another size, or one Metal does not track, is refused by name", "[abi][denoising]") {
    @autoreleasepool {
        const Fixture fixture;
        const auto content = picture_of(noisy);
        const auto image = fixture.texture(content, Storage::buffer);
        const auto smaller = fixture.texture(picture_of(noisy, 24U, 17U), Storage::buffer, 24U);
        const auto untracked = fixture.texture(content, Storage::texture, columns, MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked);
        CHECK(fixture.execute(request_of({}, image, smaller)).control == "output");
        CHECK(fixture.execute(request_of({}, image, untracked)).control == "output");
    }
}

TEST_CASE("Memory too small for the copies is refused with the least that holds them, guides counted in half precision", "[abi][denoising]") {
    @autoreleasepool {
        constexpr NSUInteger side = 512U;
        constexpr double mebibyte = 1024.0 * 1024.0;
        const Fixture fixture;
        const auto content = picture_of(noisy, side, side);
        const auto image = fixture.texture(content, Storage::texture, side);
        const auto albedo = fixture.texture(content, Storage::texture, side);
        auto request = request_of({.memory = 1U << 20U}, image);
        request.albedo = albedo;
        const auto outcome = fixture.execute(request);
        CHECK(outcome.status == scheduling_status_out_of_memory);
        CHECK(outcome.control == "memory");
        CHECK(outcome.least == 4.0 * mebibyte + 2.0 * mebibyte + mebibyte);
        CHECK(pixels_of(image) == content);
    }
}

TEST_CASE("The interface resolves for its own headers alone", "[abi][denoising]") {
    CHECK(denoising_interface_resolve(denoising_interface_digest) != nullptr);
    CHECK(denoising_interface_resolve(denoising_interface_digest ^ 1ULL) == nullptr);
}
