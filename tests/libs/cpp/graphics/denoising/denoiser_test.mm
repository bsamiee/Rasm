#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <OpenImageDenoise/oidn.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <catch2/matchers/catch_matchers_string.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <latch>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/string_makers.hpp"
#include "catch2/tolerance.hpp"
#include "graphics/denoising/denoiser.h"
#include "metal/compute_harness.hpp"

namespace {

using test::metal::buffer_span;
using test::metal::checked;
using test::metal::select_device;
using test::metal::supporting;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t columns = 61U;
constexpr std::uint32_t rows = 37U;
constexpr std::size_t pixels = std::size_t{columns} * rows;
constexpr std::array albedo_pixel{0.4F, 0.6F, 0.8F, 1.0F};
constexpr std::array normal_pixel{0.0F, 0.0F, 1.0F, 1.0F};

// --- [MODELS] --------------------------------------------------------------------------

struct Request_shape {
    std::uint32_t width{columns};
    std::uint32_t height{rows};
    float input_scale{};
    metal_pixel_format format{metal_pixel_format_float4};
    metal_denoise_kind kind{metal_denoise_kind_beauty};
    metal_denoise_quality quality{metal_denoise_quality_balanced};
    metal_denoise_flags flags{metal_denoise_flags_none};
    std::uint32_t reserved{};
    bool albedo{};
    bool normal{};
};

struct Refusal {
    Request_shape shape;
    std::string_view reason;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr auto refusals = std::to_array<Refusal>(
    {{.shape = {.width = 0U}, .reason = "empty image"},
        {.shape = {.height = 0U}, .reason = "empty image"},
        {.shape = {.width = std::numeric_limits<std::uint32_t>::max(), .height = std::numeric_limits<std::uint32_t>::max()}, .reason = "smaller"},
        {.shape = {.input_scale = -0.01F}, .reason = "input scale"},
        {.shape = {.input_scale = std::numeric_limits<float>::quiet_NaN()}, .reason = "input scale"},
        {.shape = {.input_scale = std::numeric_limits<float>::infinity()}, .reason = "input scale"},
        {.shape = {.format = std::bit_cast<metal_pixel_format>(2U)}, .reason = "format"},
        {.shape = {.kind = std::bit_cast<metal_denoise_kind>(4U)}, .reason = "filter kind"},
        {.shape = {.quality = std::bit_cast<metal_denoise_quality>(3U)}, .reason = "quality"},
        {.shape = {.flags = std::bit_cast<metal_denoise_flags>(16U)}, .reason = "flags"},
        {.shape = {.reserved = 1U}, .reason = "reserved"},
        {.shape = {.flags = metal_denoise_flags_directional}, .reason = "flags"},
        {.shape = {.flags = metal_denoise_flags_clean_aux}, .reason = "require albedo"},
        {.shape = {.normal = true}, .reason = "requires albedo"},
        {.shape = {.kind = metal_denoise_kind_lightmap, .flags = metal_denoise_flags_ldr_srgb}, .reason = "flags"},
        {.shape = {.kind = metal_denoise_kind_lightmap, .albedo = true}, .reason = "only beauty"},
        {.shape = {.input_scale = 0.5F, .kind = metal_denoise_kind_albedo}, .reason = "input scale"},
        {.shape = {.kind = metal_denoise_kind_albedo, .flags = metal_denoise_flags_directional}, .reason = "flags"},
        {.shape = {.kind = metal_denoise_kind_albedo, .albedo = true}, .reason = "only beauty"},
        {.shape = {.input_scale = 0.5F, .kind = metal_denoise_kind_normal}, .reason = "input scale"},
        {.shape = {.kind = metal_denoise_kind_normal, .flags = metal_denoise_flags_directional}, .reason = "flags"},
        {.shape = {.kind = metal_denoise_kind_normal, .albedo = true}, .reason = "only beauty"}});

constexpr auto in_place = std::to_array<Request_shape>(
    {{},
        {.albedo = true},
        {.albedo = true, .normal = true},
        {.flags = metal_denoise_flags_clean_aux, .albedo = true},
        {.flags = metal_denoise_flags_clean_aux, .albedo = true, .normal = true},
        {.kind = metal_denoise_kind_lightmap},
        {.kind = metal_denoise_kind_lightmap, .flags = metal_denoise_flags_directional},
        {.kind = metal_denoise_kind_albedo},
        {.kind = metal_denoise_kind_normal},
        {.quality = metal_denoise_quality_fast},
        {.quality = metal_denoise_quality_high}});

constexpr auto out_of_place = std::to_array<Request_shape>(
    {{.format = metal_pixel_format_half4}, {.input_scale = 0.35F, .format = metal_pixel_format_half4}, {.format = metal_pixel_format_half4, .flags = metal_denoise_flags_ldr_srgb}});

// --- [SERVICES] ------------------------------------------------------------------------

struct Outcome {
    metal_status status{};
    std::unique_ptr<const metal_error, std::constant_wrapper<metal_error_destroy>> error{};

    auto message() const -> std::string { return metal_error_message_read(error.get()); }
};

template <auto Operation>
auto call(auto... arguments) -> Outcome {
    Outcome outcome;
    outcome.status = Operation(arguments..., std::out_ptr(outcome.error));
    return outcome;
}

auto require_done(const Outcome& outcome) -> void {
    INFO(outcome.message());
    REQUIRE(outcome.status == metal_status_done);
    REQUIRE(outcome.error == nullptr);
}

auto check_refusal(const Outcome& outcome, std::string_view reason) -> void {
    CHECK(outcome.status == metal_status_invalid);
    CHECK_THAT(outcome.message(), Catch::Matchers::ContainsSubstring(std::string{reason}));
}

struct Denoiser {
    // --- [LIFECYCLE]

    id<MTLDevice> device = checked(select_device());
    id<MTLCommandQueue> queue = [device newCommandQueue];
    std::unique_ptr<metal_denoiser, std::constant_wrapper<metal_denoiser_destroy>> denoiser;
    id<MTLBuffer> albedo = buffer(std::vector(pixels, albedo_pixel));
    id<MTLBuffer> normal = buffer(std::vector(pixels, normal_pixel));

    Denoiser() {
        checked(supporting(device, "OpenImageDenoise Metal devices", oidn::isMetalDeviceSupported(device)));
        REQUIRE(queue != nil);
        require_done(call<metal_denoiser_create>(DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, std::out_ptr(denoiser)));
        REQUIRE(denoiser != nullptr);
    }

    // --- [INPUT]

    auto buffer(const std::ranges::contiguous_range auto& input) const -> id<MTLBuffer> {
        const auto bytes = std::as_bytes(std::span{input});
        const id<MTLBuffer> result = [device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
        REQUIRE(result != nil);
        return result;
    }

    auto request(const Request_shape& shape, id<MTLBuffer> image, id<MTLBuffer> output = nil) const -> metal_denoise_request {
        const auto plane = [&shape](id<MTLBuffer> _Nullable held) { return metal_denoise_plane{.buffer = (__bridge void*)held, .byte_offset = 0U, .row_bytes = 0U, .format = shape.format}; };
        return {
            .image = plane(image),
            .output = plane(output),
            .albedo = plane(shape.albedo ? albedo : nil),
            .normal = plane(shape.normal ? normal : nil),
            .width = shape.width,
            .height = shape.height,
            .input_scale = shape.input_scale,
            .kind = shape.kind,
            .quality = shape.quality,
            .flags = shape.flags,
            .memory_budget_mib = 0U,
            .reserved = shape.reserved
        };
    }

    // --- [EXECUTION]

    auto execute(const metal_denoise_request& request) const -> Outcome { return call<metal_denoiser_execute>(denoiser.get(), &request); }

    auto sync() const -> void { require_done(call<metal_denoiser_sync>(denoiser.get())); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto noisy = [](std::size_t index) static -> std::array<float, 4> {
    const float noise = index % 2U == 0U ? 0.2F : -0.2F;
    const std::uint32_t alpha = index % 3U == 0U ? 0x80000000U : 0x3F000000U + static_cast<std::uint32_t>(index);
    return {0.4F + noise, 0.6F - noise, 0.8F, std::bit_cast<float>(alpha)};
};

constexpr auto image_of = [](std::size_t count, auto sample) static { return std::views::indices(count) | std::views::transform(sample) | std::ranges::to<std::vector>(); };

constexpr auto alpha_bits = [](const auto& pixel) static { return std::bit_cast<std::array<std::byte, sizeof(pixel[3])>>(pixel[3]); };

constexpr auto rgb = [](const auto& pixel) static { return std::array{static_cast<float>(pixel[0]), static_cast<float>(pixel[1]), static_cast<float>(pixel[2])}; };

template <typename Value = std::array<float, 4>>
auto read_pixels(id<MTLBuffer> buffer, std::size_t count) -> std::vector<Value> {
    std::vector<Value> output(count);
    const auto destination = std::as_writable_bytes(std::span{output});
    std::ranges::copy(buffer_span<const std::byte>(buffer).first(destination.size()), destination.begin());
    return output;
}

// --- [REFERENCE]

auto input_name(metal_denoise_kind kind) -> std::string {
    switch (kind) {
    case metal_denoise_kind_beauty:
    case metal_denoise_kind_lightmap:
        return "color";
    case metal_denoise_kind_albedo:
        return "albedo";
    case metal_denoise_kind_normal:
        return "normal";
    }
    __builtin_verbose_trap("Denoiser reference", "unknown filter kind");
}

constexpr auto quality_of(metal_denoise_quality quality) noexcept -> oidn::Quality {
    switch (quality) {
    case metal_denoise_quality_fast:
        return oidn::Quality::Fast;
    case metal_denoise_quality_balanced:
        return oidn::Quality::Balanced;
    case metal_denoise_quality_high:
        return oidn::Quality::High;
    }
    __builtin_verbose_trap("Denoiser reference", "unknown filter quality");
}

auto reference_device(const Denoiser& fixture) -> oidn::DeviceRef {
    auto device = oidn::newMetalDevice(fixture.queue);
    REQUIRE(device);
    device.commit();
    return device;
}

template <typename Channel>
auto reference_denoise(oidn::DeviceRef& device, const Denoiser& fixture, const Request_shape& shape, const std::vector<std::array<Channel, 4>>& content) -> std::vector<std::array<Channel, 4>> {
    const auto output = fixture.buffer(content);
    auto filter = device.newFilter(shape.kind == metal_denoise_kind_lightmap ? "RTLightmap" : "RT");
    REQUIRE(filter);
    const std::array<std::pair<std::string, id<MTLBuffer>>, 4> images{
        {{input_name(shape.kind), fixture.buffer(content)}, {"output", output}, {"albedo", shape.albedo ? fixture.albedo : nil}, {"normal", shape.normal ? fixture.normal : nil}}
    };
    std::ranges::for_each(images | std::views::filter([](const auto& image) static { return image.second != nil; }), [&](const auto& image) {
        const auto mapped = device.newBuffer(image.second);
        REQUIRE(mapped);
        filter.setImage(image.first.c_str(), mapped, std::same_as<Channel, float> ? oidn::Format::Float3 : oidn::Format::Half3, shape.width, shape.height, 0U, sizeof(std::array<Channel, 4>));
    });
    const auto flagged = [&shape](std::uint32_t flags) { return (shape.flags & flags) != 0U; };
    const std::array options{
        std::tuple{metal_denoise_kind_beauty, "hdr", !flagged(std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_ldr_linear)},
        std::tuple{metal_denoise_kind_beauty, "srgb", flagged(metal_denoise_flags_ldr_srgb)},
        std::tuple{metal_denoise_kind_beauty, "cleanAux", flagged(metal_denoise_flags_clean_aux)},
        std::tuple{metal_denoise_kind_lightmap, "directional", flagged(metal_denoise_flags_directional)}
    };
    std::ranges::for_each(
        options | std::views::filter([&shape](const auto& option) { return std::get<0>(option) == shape.kind; }), [&](const auto& option) { filter.set(std::get<1>(option), std::get<2>(option)); });
    filter.set("inputScale", shape.input_scale > 0.0F ? shape.input_scale : std::numeric_limits<float>::quiet_NaN());
    filter.set("quality", quality_of(shape.quality));
    filter.commit();
    filter.execute();
    const char* diagnostic = nullptr;
    const auto status = device.getError(diagnostic);
    INFO((diagnostic != nullptr ? diagnostic : ""));
    REQUIRE(status == oidn::Error::None);
    return read_pixels<std::array<Channel, 4>>(output, content.size());
}

template <typename Channel>
auto check_rgb(const std::vector<std::array<Channel, 4>>& actual, const std::vector<std::array<Channel, 4>>& reference, double tolerance) -> void {
    std::ranges::for_each(std::views::indices(pixels), [&](std::size_t index) {
        CAPTURE(index % columns, index / columns);
        CHECK_THAT(rgb(actual[index]), Catch::Matchers::RangeEquals(rgb(reference[index]), test::Tolerance{tolerance, tolerance}));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Denoiser creation refuses a missing queue, handle slot, or foreign digest and clears the caller's handle", "[abi]") {
    @autoreleasepool {
        const auto [queued, digest, stored, reason] = GENERATE(table<bool, std::uint64_t, bool, std::string_view>(
            {{false, DENOISING_INTERFACE_DIGEST, true, "queue"}, {true, DENOISING_INTERFACE_DIGEST ^ 1ULL, true, "interface"}, {true, DENOISING_INTERFACE_DIGEST, false, "output"}}));
        CAPTURE(queued, digest, stored);
        const Denoiser fixture;
        metal_denoiser* handle = fixture.denoiser.get();
        const auto refused = call<metal_denoiser_create>(digest, queued ? (__bridge void*)fixture.queue : nullptr, stored ? &handle : nullptr);
        const decltype(fixture.denoiser) created{handle != fixture.denoiser.get() ? handle : nullptr};
        check_refusal(refused, reason);
        CHECK(handle == (stored ? nullptr : fixture.denoiser.get()));
    }
}

TEST_CASE("Denoiser execution and synchronization refuse an absent receiver, request, or image without writing", "[abi]") {
    @autoreleasepool {
        const Denoiser fixture;
        const auto input = image_of(pixels, noisy);
        const auto image = fixture.buffer(input);
        const auto request = fixture.request({}, image);
        const auto imageless = fixture.request({}, nil);
        const auto refuse = [&](const Outcome& refused, std::string_view subject) {
            check_refusal(refused, subject);
            const auto* error = refused.error.get();
            REQUIRE(metal_denoiser_sync(fixture.denoiser.get(), &error) == metal_status_done);
            CHECK(error == nullptr);
            CHECK(read_pixels(image, pixels) == input);
        };
        SECTION("missing receiver") { refuse(call<metal_denoiser_execute>(nullptr, &request), "denoiser"); }
        SECTION("missing request") { refuse(call<metal_denoiser_execute>(fixture.denoiser.get(), nullptr), "request"); }
        SECTION("missing input") { refuse(fixture.execute(imageless), "image"); }
        SECTION("missing synchronization target") { refuse(call<metal_denoiser_sync>(nullptr), "denoiser"); }
    }
}

TEST_CASE("Denoise refuses malformed or unsupported requests without writing either image", "[abi][gpu]") {
    @autoreleasepool {
        const auto [shape, reason] = GENERATE(from_range(refusals));
        CAPTURE(shape.width, shape.height, shape.input_scale, shape.format, shape.kind, shape.quality, shape.flags, shape.reserved, shape.albedo, shape.normal);
        const Denoiser fixture;
        const auto input = image_of(pixels, noisy);
        const auto image = fixture.buffer(input);
        const auto untouched = std::vector(pixels, normal_pixel);
        const auto output = fixture.buffer(untouched);
        check_refusal(fixture.execute(fixture.request(shape, image, output)), reason);
        fixture.sync();
        CHECK(read_pixels(image, pixels) == input);
        CHECK(read_pixels(output, pixels) == untouched);
    }
}

TEST_CASE("Each supplied image and guide must span the full RGBA extent", "[abi][gpu]") {
    @autoreleasepool {
        const auto [member, sample] = GENERATE(table<metal_denoise_plane metal_denoise_request::*, std::array<float, 4>>(
            {{&metal_denoise_request::image, albedo_pixel},
                {&metal_denoise_request::output, albedo_pixel},
                {&metal_denoise_request::albedo, albedo_pixel},
                {&metal_denoise_request::normal, normal_pixel}}));
        const auto delta = GENERATE(-1, 0, 1);
        const bool destination = member == &metal_denoise_request::image || member == &metal_denoise_request::output;
        CAPTURE(delta, destination, sample);
        const Denoiser fixture;
        const auto input = std::vector(pixels, std::array{0.4F, 0.6F, 0.8F, 0.25F});
        const auto image = fixture.buffer(input);
        const auto content = std::vector(pixels, sample);
        const auto bytes = std::as_bytes(std::span{content});
        auto filled = bytes | std::ranges::to<std::vector>();
        filled.resize(static_cast<std::size_t>(std::ssize(bytes) + delta), std::byte{0xA5});
        const auto candidate = fixture.buffer(filled);
        auto request = fixture.request({.albedo = true, .normal = true}, image);
        (request.*member).buffer = (__bridge void*)candidate;
        const auto outcome = fixture.execute(request);
        REQUIRE(outcome.status == (delta < 0 ? metal_status_invalid : metal_status_done));
        CHECK(outcome.message().contains("smaller") == (delta < 0));
        fixture.sync();
        const auto stored = buffer_span<const std::byte>(candidate);
        const bool written = delta >= 0 && destination;
        const auto extent = written ? bytes.size() : 0UZ;
        CHECK(std::ranges::equal(stored.subspan(extent), std::span{filled}.subspan(extent)));
        const auto result = read_pixels(written ? candidate : image, pixels);
        CHECK(std::ranges::equal(result, written ? content : input, {}, alpha_bits, alpha_bits));
    }
}

TEST_CASE("In-place denoise matches OIDN configured from the request and keeps the input's alpha", "[gpu][abi]") {
    @autoreleasepool {
        const Request_shape shape = GENERATE(from_range(in_place));
        CAPTURE(shape.kind, shape.quality, shape.flags, shape.input_scale, shape.albedo, shape.normal);
        const Denoiser fixture;
        const auto input = image_of(pixels, noisy);
        const auto image = fixture.buffer(input);
        auto device = reference_device(fixture);
        const auto reference = reference_denoise(device, fixture, shape, input);
        require_done(fixture.execute(fixture.request(shape, image)));
        fixture.sync();
        const auto actual = read_pixels(image, pixels);
        CHECK(std::ranges::equal(actual, input, {}, alpha_bits, alpha_bits));
        check_rgb(actual, reference, 1.0e-5);
    }
}

TEST_CASE("Out-of-place denoise matches OIDN, keeps the output's alpha, and leaves the input unwritten", "[gpu][abi]") {
    @autoreleasepool {
        const Request_shape shape = GENERATE(from_range(out_of_place));
        CAPTURE(shape.flags, shape.input_scale);
        const Denoiser fixture;
        const auto input = image_of(pixels, [](std::size_t index) static { return std::apply([](auto... lane) static { return std::array{static_cast<_Float16>(lane)...}; }, noisy(index)); });
        const auto initial = std::vector(pixels, std::array<_Float16, 4>{-17.0F, -19.0F, -23.0F, 0.75F});
        const auto image = fixture.buffer(input);
        const auto output = fixture.buffer(initial);
        auto device = reference_device(fixture);
        const auto reference = reference_denoise(device, fixture, shape, input);
        require_done(fixture.execute(fixture.request(shape, image, output)));
        fixture.sync();
        const auto actual = read_pixels<std::array<_Float16, 4>>(output, pixels);
        CHECK(read_pixels<std::array<_Float16, 4>>(image, pixels) == input);
        CHECK(std::ranges::equal(actual, initial, {}, alpha_bits, alpha_bits));
        check_rgb(actual, reference, 1.0e-3);
    }
}

TEST_CASE("Queued requests keep their own pixels through a rebinding, a size change, and a guide removal until the drain", "[gpu]") {
    @autoreleasepool {
        const bool destroyed = GENERATE(false, true);
        CAPTURE(destroyed);
        constexpr std::array jobs{
            Request_shape{.albedo = true, .normal = true}, Request_shape{.albedo = true, .normal = true}, Request_shape{.width = 24U, .height = 17U}, Request_shape{.kind = metal_denoise_kind_albedo}
        };
        const auto contents =
            std::views::zip_transform(
                [](const Request_shape& job, std::size_t phase) static { return image_of(std::size_t{job.width} * job.height, [phase](std::size_t index) { return noisy(index + phase); }); },
                jobs,
                std::views::iota(0UZ))
            | std::ranges::to<std::vector>();
        Denoiser shared;
        auto device = reference_device(shared);
        const auto expected =
            std::views::zip_transform([&](const Request_shape& job, const auto& input) { return reference_denoise(device, shared, job, input); }, jobs, contents) | std::ranges::to<std::vector>();
        const auto images = contents | std::views::transform([&shared](const auto& content) { return shared.buffer(content); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::zip(jobs, images), [&shared](const auto& entry) {
            const auto& [job, image] = entry;
            require_done(shared.execute(shared.request(job, image)));
        });
        destroyed ? shared.denoiser.reset() : shared.sync();
        std::ranges::for_each(std::views::zip(jobs, expected, images), [](const auto& queued) static {
            const auto& [job, reference, image] = queued;
            CAPTURE(job.width, job.height, job.kind);
            const auto actual = read_pixels(image, reference.size());
            CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(reference | std::views::join, test::Tolerance{1.0e-5, 1.0e-5}));
        });
    }
}

TEST_CASE("Concurrent submissions preserve both independent filtered images", "[gpu][concurrency]") {
    @autoreleasepool {
        const Denoiser fixture;
        const std::array contents{image_of(pixels, noisy), image_of(pixels, [](std::size_t index) static -> std::array<float, 4> {
                                      const auto [red, green, blue, alpha] = noisy(index);
                                      return {blue, red, green, alpha};
                                  })};
        auto device = reference_device(fixture);
        const std::array expected{reference_denoise(device, fixture, {}, contents[0]), reference_denoise(device, fixture, {}, contents[1])};
        const std::array images{fixture.buffer(contents[0]), fixture.buffer(contents[1])};
        std::latch start{2};
        const auto run = [&](std::size_t index) {
            @autoreleasepool {
                const auto request = fixture.request({}, images[index]);
                start.arrive_and_wait();
                return std::array{metal_denoiser_execute(fixture.denoiser.get(), &request, nullptr), metal_denoiser_sync(fixture.denoiser.get(), nullptr)};
            }
        };
        constexpr std::array completed{metal_status_done, metal_status_done};
        std::optional<decltype(run(0UZ))> first;
        std::jthread worker{[&] { first = run(0UZ); }};
        const auto second = run(1UZ);
        worker.join();
        CHECK(first == completed);
        CHECK(second == completed);
        std::ranges::for_each(std::views::zip(std::views::indices(images.size()), expected, images), [](const auto& submitted) static {
            const auto& [index, content, image] = submitted;
            CAPTURE(index);
            const auto actual = read_pixels(image, pixels);
            CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(content | std::views::join, test::Tolerance{1.0e-5, 1.0e-5}));
        });
    }
}
