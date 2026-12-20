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
    std::int32_t memory_budget_mib{-1};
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
        {.quality = metal_denoise_quality_fast, .memory_budget_mib = 0},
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
        const auto plane = [](id<MTLBuffer> _Nullable held, metal_pixel_format format) static {
            return metal_denoise_plane{.buffer = (__bridge void*)held, .byte_offset = 0U, .row_bytes = 0U, .format = format};
        };
        return {
            .image = plane(image, shape.format),
            .output = plane(output, shape.format),
            .albedo = plane(shape.albedo ? albedo : nil, metal_pixel_format_float4),
            .normal = plane(shape.normal ? normal : nil, metal_pixel_format_float4),
            .width = shape.width,
            .height = shape.height,
            .input_scale = shape.input_scale,
            .kind = shape.kind,
            .quality = shape.quality,
            .flags = shape.flags,
            .memory_budget_mib = static_cast<std::uint32_t>(shape.memory_budget_mib),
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
auto read_pixels(id<MTLBuffer> buffer) -> std::vector<Value> {
    const auto bytes = buffer_span<const std::byte>(buffer);
    std::vector<Value> output(bytes.size() / sizeof(Value));
    const auto destination = std::as_writable_bytes(std::span{output});
    std::ranges::copy(bytes.first(destination.size()), destination.begin());
    return output;
}

// --- [REFERENCE]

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

template <typename Pixel>
auto reference_denoise(oidn::DeviceRef& device, const Denoiser& fixture, const metal_denoise_request& request, const std::vector<Pixel>& content) -> std::vector<Pixel> {
    const auto output = fixture.buffer(content);
    auto filter = device.newFilter(request.kind == metal_denoise_kind_lightmap ? "RTLightmap" : "RT");
    REQUIRE(filter);
    const auto flagged = [&request](std::uint32_t flags) { return (request.flags & flags) != 0U; };
    const std::array settings{
        std::tuple{metal_denoise_kind_beauty, "hdr", !flagged(std::uint32_t{metal_denoise_flags_ldr_srgb} | metal_denoise_flags_ldr_linear)},
        std::tuple{metal_denoise_kind_beauty, "srgb", flagged(metal_denoise_flags_ldr_srgb)},
        std::tuple{metal_denoise_kind_beauty, "cleanAux", flagged(metal_denoise_flags_clean_aux)},
        std::tuple{metal_denoise_kind_lightmap, "directional", flagged(metal_denoise_flags_directional)}
    };
    std::ranges::for_each(settings | std::views::filter([&](const auto& setting) { return std::get<0>(setting) == request.kind; }), [&](const auto& setting) {
        const auto& [_, parameter, enabled] = setting;
        filter.set(parameter, enabled);
    });
    const auto input = [](metal_denoise_kind kind) static -> std::string_view {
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
    }(request.kind);
    const auto format = request.output.buffer == nullptr ? request.image.format : request.output.format;
    const std::array images{
        std::pair{input, request.image},
        std::pair{std::string_view{"albedo"}, request.albedo},
        std::pair{std::string_view{"normal"}, request.normal},
        std::pair{std::string_view{"output"}, metal_denoise_plane{.buffer = (__bridge void*)output, .byte_offset = 0U, .row_bytes = 0U, .format = format}}
    };
    std::ranges::for_each(images | std::views::filter([](const auto& entry) static { return entry.second.buffer != nullptr; }), [&](const auto& entry) {
        const auto& [name, plane] = entry;
        const auto mapped = device.newBuffer((__bridge id<MTLBuffer>)plane.buffer);
        REQUIRE(mapped);
        const bool half = plane.format == metal_pixel_format_half4;
        filter.setImage(name.data(),
            mapped,
            half ? oidn::Format::Half3 : oidn::Format::Float3,
            request.width,
            request.height,
            plane.byte_offset,
            half ? sizeof(std::array<_Float16, 4>) : sizeof(std::array<float, 4>),
            plane.row_bytes);
    });
    filter.set("inputScale", request.input_scale > 0.0F ? request.input_scale : filter.get<float>("inputScale"));
    filter.set("quality", quality_of(request.quality));
    filter.set("maxMemoryMB", request.memory_budget_mib == UINT32_MAX ? filter.get<int>("maxMemoryMB") : static_cast<int>(request.memory_budget_mib));
    filter.commit();
    filter.execute();
    const char* diagnostic = nullptr;
    const auto status = device.getError(diagnostic);
    INFO((diagnostic != nullptr ? diagnostic : ""));
    REQUIRE(status == oidn::Error::None);
    return read_pixels<Pixel>(output);
}

template <typename Pixel>
auto check_output(id<MTLBuffer> buffer, const std::vector<Pixel>& initial, const std::vector<Pixel>& reference, std::size_t width = columns, std::size_t offset = 0U) -> void {
    const auto stored = read_pixels<Pixel>(buffer);
    const auto actual = std::span{stored}.subspan(offset);
    constexpr double tolerance = std::same_as<typename Pixel::value_type, float> ? 1.0e-5 : 1.0e-3;
    CHECK(std::ranges::equal(actual, initial, {}, alpha_bits, alpha_bits));
    std::ranges::for_each(std::views::indices(reference.size()), [&](std::size_t index) {
        CAPTURE(index % width, index / width);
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
            CHECK(read_pixels(image) == input);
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
        CHECK(read_pixels(image) == input);
        CHECK(read_pixels(output) == untouched);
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
        const auto row_stride = columns + 1UZ;
        const auto content = std::vector(row_stride * rows, sample);
        const auto bytes = std::as_bytes(std::span{content});
        auto filled = bytes | std::ranges::to<std::vector>();
        filled.resize(static_cast<std::size_t>(std::ssize(bytes) + delta), std::byte{0xA5});
        const auto candidate = fixture.buffer(filled);
        auto request = fixture.request({.albedo = true, .normal = true}, image);
        request.*member = {.buffer = (__bridge void*)candidate, .byte_offset = sizeof(sample), .row_bytes = row_stride * sizeof(sample), .format = metal_pixel_format_float4};
        const auto outcome = fixture.execute(request);
        REQUIRE(outcome.status == (delta < 0 ? metal_status_invalid : metal_status_done));
        CHECK(outcome.message().contains("smaller") == (delta < 0));
        fixture.sync();
        const auto stored = buffer_span<const std::byte>(candidate);
        const bool written = delta >= 0 && destination;
        auto untouched =
            std::views::indices(stored.size()) | std::views::filter([&](std::size_t byte) { return !written || byte >= bytes.size() || byte % (row_stride * sizeof(sample)) < sizeof(sample); });
        CHECK(std::ranges::all_of(untouched, [&](std::size_t byte) { return stored[byte] == filled[byte]; }));
        const auto result = read_pixels(written ? candidate : image);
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
        const auto request = fixture.request(shape, image);
        auto device = reference_device(fixture);
        const auto reference = reference_denoise(device, fixture, request, input);
        require_done(fixture.execute(request));
        fixture.sync();
        check_output(image, input, reference);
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
        const auto request = fixture.request(shape, image, output);
        auto device = reference_device(fixture);
        const auto reference = reference_denoise(device, fixture, request, input);
        require_done(fixture.execute(request));
        fixture.sync();
        CHECK(read_pixels<std::array<_Float16, 4>>(image) == input);
        check_output(output, initial, reference);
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
        const auto pixel_offset = [destroyed](const Request_shape& shape) { return destroyed && shape.normal ? 1UZ : 0UZ; };
        const auto images = std::views::zip_transform(
                                [&](const Request_shape& job, const auto& content) {
                                    const auto leading = std::span{content}.first(pixel_offset(job));
                                    return leading.empty() ? shared.buffer(content) : shared.buffer(std::views::concat(content, leading) | std::ranges::to<std::vector>());
                                },
                                jobs,
                                contents)
                            | std::ranges::to<std::vector>();
        const auto expected =
            std::views::zip_transform(
                [&](const Request_shape& job, const auto& input, id<MTLBuffer> image) { return reference_denoise(device, shared, shared.request(job, image), input); }, jobs, contents, images)
            | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::zip(jobs, contents, images), [&](const auto& entry) {
            @autoreleasepool {
                const auto& [job, content, image] = entry;
                const id<MTLBuffer> source __attribute__((objc_precise_lifetime)) = destroyed ? image : shared.buffer(content);
                const auto offset = pixel_offset(job);
                auto request = shared.request(job, source, !destroyed || offset != 0U ? image : nil);
                request.output.byte_offset = offset * sizeof(content.front());
                require_done(shared.execute(request));
            }
        });
        destroyed ? shared.denoiser.reset() : shared.sync();
        std::ranges::for_each(std::views::zip(jobs, contents, expected, images), [&](const auto& queued) {
            const auto& [job, content, reference, image] = queued;
            const auto offset = pixel_offset(job);
            const auto source = std::span{content};
            CAPTURE(job.width, job.height, job.kind, offset);
            const auto initial = std::views::concat(source.subspan(offset), source.first(offset)) | std::ranges::to<std::vector>();
            check_output(image, initial, reference, job.width, offset);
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
        const std::array images{fixture.buffer(contents[0]), fixture.buffer(contents[1])};
        const std::array expected{reference_denoise(device, fixture, fixture.request({}, images[0]), contents[0]), reference_denoise(device, fixture, fixture.request({}, images[1]), contents[1])};
        std::latch start{std::ssize(images)};
        const auto run = [&](std::size_t index) {
            @autoreleasepool {
                const auto request = fixture.request({}, images[index]);
                start.arrive_and_wait();
                return std::array{metal_denoiser_execute(fixture.denoiser.get(), &request, nullptr), metal_denoiser_sync(fixture.denoiser.get(), nullptr)};
            }
        };
        constexpr std::array completed{metal_status_done, metal_status_done};
        std::array<std::array<metal_status, completed.size()>, images.size()> outcomes{};
        {
            const std::jthread worker{[&] { outcomes.front() = run(0UZ); }};
            outcomes.back() = run(1UZ);
        }
        CHECK_THAT(outcomes, Catch::Matchers::RangeEquals(std::array{completed, completed}));
        std::ranges::for_each(std::views::indices(images.size()), [&](std::size_t index) {
            CAPTURE(index);
            check_output(images[index], contents[index], expected[index]);
        });
    }
}
