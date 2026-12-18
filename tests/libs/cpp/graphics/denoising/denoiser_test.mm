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
#include <functional>
#include <latch>
#include <iterator>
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
    std::uint32_t reserved{};
    bool albedo{};
    bool normal{};
};

struct Submission {
    Request_shape shape;
    bool out_of_place{};
};

struct Execution_statuses {
    metal_status executed{};
    metal_status synced{};

    auto operator==(const Execution_statuses&) const -> bool = default;
};

struct Refusal {
    Request_shape shape;
    std::string_view reason;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr std::array refusals{
    Refusal{.shape = {.width = 0U}, .reason = "empty image"},
    Refusal{.shape = {.height = 0U}, .reason = "empty image"},
    Refusal{.shape = {.width = std::numeric_limits<std::uint32_t>::max(), .height = std::numeric_limits<std::uint32_t>::max()}, .reason = "smaller"},
    Refusal{.shape = {.input_scale = -0.01F}, .reason = "input scale"},
    Refusal{.shape = {.input_scale = std::numeric_limits<float>::quiet_NaN()}, .reason = "input scale"},
    Refusal{.shape = {.input_scale = std::numeric_limits<float>::infinity()}, .reason = "input scale"},
    Refusal{.shape = {.format = std::bit_cast<metal_pixel_format>(2U)}, .reason = "format"},
    Refusal{.shape = {.kind = std::bit_cast<metal_denoise_kind>(4U)}, .reason = "filter kind"},
    Refusal{.shape = {.quality = std::bit_cast<metal_denoise_quality>(3U)}, .reason = "quality"},
    Refusal{.shape = {.flags = std::bit_cast<metal_denoise_flags>(8U)}, .reason = "flags"},
    Refusal{.shape = {.reserved = 1U}, .reason = "reserved"},
    Refusal{.shape = {.flags = metal_denoise_flags_directional}, .reason = "flags"},
    Refusal{.shape = {.flags = metal_denoise_flags_clean_aux}, .reason = "require albedo"},
    Refusal{.shape = {.normal = true}, .reason = "requires albedo"},
    Refusal{.shape = {.kind = metal_denoise_kind_lightmap, .flags = metal_denoise_flags_ldr_srgb}, .reason = "flags"},
    Refusal{.shape = {.kind = metal_denoise_kind_lightmap, .albedo = true}, .reason = "only beauty"},
    Refusal{.shape = {.input_scale = 0.5F, .kind = metal_denoise_kind_albedo}, .reason = "input scale"},
    Refusal{.shape = {.kind = metal_denoise_kind_albedo, .flags = metal_denoise_flags_directional}, .reason = "flags"},
    Refusal{.shape = {.kind = metal_denoise_kind_albedo, .albedo = true}, .reason = "only beauty"},
    Refusal{.shape = {.input_scale = 0.5F, .kind = metal_denoise_kind_normal}, .reason = "input scale"},
    Refusal{.shape = {.kind = metal_denoise_kind_normal, .flags = metal_denoise_flags_directional}, .reason = "flags"},
    Refusal{.shape = {.kind = metal_denoise_kind_normal, .albedo = true}, .reason = "only beauty"}
};

constexpr std::array accepted{
    Submission{.shape = {}},
    Submission{.shape = {.albedo = true}},
    Submission{.shape = {.albedo = true, .normal = true}},
    Submission{.shape = {.flags = metal_denoise_flags_clean_aux, .albedo = true}},
    Submission{.shape = {.flags = metal_denoise_flags_clean_aux, .albedo = true, .normal = true}},
    Submission{.shape = {.kind = metal_denoise_kind_lightmap}},
    Submission{.shape = {.kind = metal_denoise_kind_lightmap, .flags = metal_denoise_flags_directional}},
    Submission{.shape = {.kind = metal_denoise_kind_albedo}},
    Submission{.shape = {.kind = metal_denoise_kind_normal}},
    Submission{.shape = {.quality = metal_denoise_quality_fast}},
    Submission{.shape = {.quality = metal_denoise_quality_high}},
    Submission{.shape = {.format = metal_pixel_format_half4}, .out_of_place = true},
    Submission{.shape = {.input_scale = 0.35F, .format = metal_pixel_format_half4}, .out_of_place = true},
    Submission{.shape = {.format = metal_pixel_format_half4, .flags = metal_denoise_flags_ldr_srgb}, .out_of_place = true}
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Error_slot {
    const metal_error* held{};

    Error_slot() = default;
    Error_slot(Error_slot&&) = delete;
    auto operator=(Error_slot&&) -> Error_slot& = delete;

    ~Error_slot() { metal_error_destroy(held); }

    auto message() const -> std::string_view { return metal_error_message_read(held); }
};

struct Destroy_denoiser {
    static auto operator()(metal_denoiser* denoiser) noexcept -> void { metal_denoiser_destroy(denoiser); }
};

struct Denoiser {
    // --- [LIFECYCLE]

    id<MTLDevice> device = checked(select_device());
    id<MTLCommandQueue> queue = [device newCommandQueue];
    std::unique_ptr<metal_denoiser, Destroy_denoiser> denoiser;
    id<MTLBuffer> albedo = buffer(std::vector(pixels, albedo_pixel));
    id<MTLBuffer> normal = buffer(std::vector(pixels, normal_pixel));

    Denoiser() {
        checked(supporting(device, "OpenImageDenoise Metal devices", oidn::isMetalDeviceSupported(device)));
        REQUIRE(queue != nil);
        Error_slot error;
        const auto status = metal_denoiser_create(DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, std::out_ptr(denoiser), &error.held);
        INFO(error.message());
        REQUIRE(status == metal_status_done);
        REQUIRE(denoiser != nullptr);
        REQUIRE(error.held == nullptr);
    }

    // --- [INPUT]

    auto buffer(const std::ranges::contiguous_range auto& input) const -> id<MTLBuffer> {
        const auto bytes = std::as_bytes(std::span{input});
        const id<MTLBuffer> result = [device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
        REQUIRE(result != nil);
        return result;
    }

    auto request(const Request_shape& shape, id<MTLBuffer> image, id<MTLBuffer> output = nil) const -> metal_denoise_request {
        return {
            .image_buffer = (__bridge void*)image,
            .output_buffer = (__bridge void*)output,
            .albedo_buffer = shape.albedo ? (__bridge void*)albedo : nullptr,
            .normal_buffer = shape.normal ? (__bridge void*)normal : nullptr,
            .width = shape.width,
            .height = shape.height,
            .input_scale = shape.input_scale,
            .format = shape.format,
            .kind = shape.kind,
            .quality = shape.quality,
            .flags = shape.flags,
            .reserved = shape.reserved
        };
    }

    // --- [EXECUTION]

    auto execute(const metal_denoise_request& request) const -> metal_status {
        Error_slot error;
        const auto status = metal_denoiser_execute(denoiser.get(), &request, &error.held);
        UNSCOPED_INFO(error.message());
        CHECK((error.held == nullptr) == (status == metal_status_done));
        return status;
    }

    auto sync() const -> void {
        Error_slot error;
        const auto status = metal_denoiser_sync(denoiser.get(), &error.held);
        INFO(error.message());
        REQUIRE(status == metal_status_done);
        REQUIRE(error.held == nullptr);
    }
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
    std::ranges::copy(buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer)).first(destination.size()), destination.begin());
    return output;
}

// --- [REFERENCE]

constexpr auto input_name(metal_denoise_kind kind) noexcept -> std::string_view {
    switch (kind) {
    case metal_denoise_kind_beauty:
    case metal_denoise_kind_lightmap:
        return "color";
    case metal_denoise_kind_albedo:
        return "albedo";
    case metal_denoise_kind_normal:
        return "normal";
    }
    std::unreachable();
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
    std::unreachable();
}

template <typename Channel>
auto reference_denoise(const Denoiser& fixture, const Request_shape& shape, const std::vector<std::array<Channel, 4>>& content) -> std::vector<std::array<Channel, 4>> {
    const auto input = fixture.buffer(content);
    const auto output = fixture.buffer(content);
    const auto flagged = [&shape](metal_denoise_flags flag) { return (shape.flags & flag) != 0U; };
    auto device = oidn::newMetalDevice(fixture.queue);
    REQUIRE(device);
    device.commit();
    auto filter = device.newFilter(shape.kind == metal_denoise_kind_lightmap ? "RTLightmap" : "RT");
    REQUIRE(filter);
    const auto bind = [&](std::string_view name, id<MTLBuffer> buffer) {
        auto mapped = device.newBuffer(buffer);
        REQUIRE(mapped);
        filter.setImage(std::string{name}.c_str(), mapped, std::same_as<Channel, float> ? oidn::Format::Float3 : oidn::Format::Half3, shape.width, shape.height, 0U, sizeof(std::array<Channel, 4>));
    };
    bind(input_name(shape.kind), input);
    bind("output", output);
    const std::array guides{std::tuple{shape.albedo, "albedo", fixture.albedo}, std::tuple{shape.normal, "normal", fixture.normal}};
    std::ranges::for_each(guides | std::views::filter([](const auto& guide) static { return std::get<0>(guide); }), [&](const auto& guide) { bind(std::get<1>(guide), std::get<2>(guide)); });
    const std::array options{
        std::tuple{metal_denoise_kind_beauty, "hdr", !flagged(metal_denoise_flags_ldr_srgb)},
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
    const char* const message = diagnostic != nullptr ? diagnostic : "";
    INFO(message);
    REQUIRE(status == oidn::Error::None);
    return read_pixels<std::array<Channel, 4>>(output, content.size());
}

template <typename Channel>
auto matches_reference(const Submission& row) -> void {
    constexpr double tolerance = std::same_as<Channel, float> ? 1.0e-5 : 1.0e-3;
    const Denoiser fixture;
    const std::array unwritten{static_cast<Channel>(-17.0F), static_cast<Channel>(-19.0F), static_cast<Channel>(-23.0F), static_cast<Channel>(0.75F)};
    const auto input = image_of(pixels, [](std::size_t index) static { return std::apply([](auto... lane) static { return std::array{static_cast<Channel>(lane)...}; }, noisy(index)); });
    const auto initial = std::vector(pixels, unwritten);
    const auto image = fixture.buffer(input);
    const auto output = fixture.buffer(initial);
    const auto expected = reference_denoise(fixture, row.shape, input);
    REQUIRE(fixture.execute(fixture.request(row.shape, image, row.out_of_place ? output : nil)) == metal_status_done);
    fixture.sync();
    const auto actual = read_pixels<std::array<Channel, 4>>(row.out_of_place ? output : image, pixels);
    const bool input_kept = !row.out_of_place || read_pixels<std::array<Channel, 4>>(image, pixels) == input;
    CHECK(input_kept);
    CHECK(std::ranges::equal(actual, row.out_of_place ? initial : input, std::ranges::equal_to{}, alpha_bits, alpha_bits));
    std::ranges::for_each(std::views::indices(pixels), [&](std::size_t index) {
        CAPTURE(index % columns, index / columns);
        CHECK_THAT(rgb(actual[index]), Catch::Matchers::RangeEquals(rgb(expected[index]), test::Tolerance{tolerance, tolerance}));
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Denoiser creation refuses a missing queue, handle slot, or foreign digest and clears the caller's handle", "[abi]") {
    @autoreleasepool {
        const auto [queued, digest, stored, reason] = GENERATE(table<bool, std::uint64_t, bool, std::string_view>(
            {{false, DENOISING_INTERFACE_DIGEST, true, "queue"},
                {true, DENOISING_INTERFACE_DIGEST ^ 1ULL, true, "interface"},
                {true, DENOISING_INTERFACE_DIGEST, false, "output"}}));
        CAPTURE(queued, digest, stored);
        const Denoiser fixture;
        Error_slot error;
        metal_denoiser* handle = fixture.denoiser.get();
        const auto status = metal_denoiser_create(digest, queued ? (__bridge void*)fixture.queue : nullptr, stored ? &handle : nullptr, &error.held);
        const std::unique_ptr<metal_denoiser, Destroy_denoiser> created{handle != fixture.denoiser.get() ? handle : nullptr};
        CHECK(status == metal_status_invalid);
        CHECK(handle == (stored ? nullptr : fixture.denoiser.get()));
        CHECK_THAT(std::string{error.message()}, Catch::Matchers::ContainsSubstring(std::string{reason}));
    }
}

TEST_CASE("Denoiser execution and synchronization refuse an absent receiver, request, or image without writing", "[abi]") {
    @autoreleasepool {
        const Denoiser fixture;
        const auto input = image_of(pixels, noisy);
        const auto image = fixture.buffer(input);
        const auto request = fixture.request({}, image);
        const auto imageless = fixture.request({}, nil);
        Error_slot error;
        SECTION("missing receiver") {
            CHECK(metal_denoiser_execute(nullptr, &request, &error.held) == metal_status_invalid);
            CHECK(error.message().contains("denoiser"));
        }
        SECTION("missing request") {
            CHECK(metal_denoiser_execute(fixture.denoiser.get(), nullptr, &error.held) == metal_status_invalid);
            CHECK(error.message().contains("request"));
        }
        SECTION("missing input") {
            CHECK(metal_denoiser_execute(fixture.denoiser.get(), &imageless, &error.held) == metal_status_invalid);
            CHECK(error.message().contains("image"));
        }
        SECTION("missing synchronization target") {
            CHECK(metal_denoiser_sync(nullptr, &error.held) == metal_status_invalid);
            CHECK(error.message().contains("denoiser"));
        }
        const std::string message{error.message()};
        const auto* next = error.held;
        REQUIRE(metal_denoiser_sync(fixture.denoiser.get(), &next) == metal_status_done);
        CHECK(next == nullptr);
        CHECK(error.message() == message);
        CHECK(read_pixels(image, pixels) == input);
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
        const auto request = fixture.request(shape, image, output);
        Error_slot error;
        REQUIRE(metal_denoiser_execute(fixture.denoiser.get(), &request, &error.held) == metal_status_invalid);
        CHECK_THAT(std::string{error.message()}, Catch::Matchers::ContainsSubstring(std::string{reason}));
        fixture.sync();
        CHECK(read_pixels(image, pixels) == input);
        CHECK(read_pixels(output, pixels) == untouched);
    }
}

TEST_CASE("Each supplied image and guide must span the full RGBA extent", "[abi][gpu]") {
    @autoreleasepool {
        const auto [member, sample] = GENERATE(table<void* metal_denoise_request::*, std::array<float, 4>>(
            {{&metal_denoise_request::image_buffer, albedo_pixel},
                {&metal_denoise_request::output_buffer, albedo_pixel},
                {&metal_denoise_request::albedo_buffer, albedo_pixel},
                {&metal_denoise_request::normal_buffer, normal_pixel}}));
        const auto delta = GENERATE(-1, 0, 1);
        const bool destination = member == &metal_denoise_request::image_buffer || member == &metal_denoise_request::output_buffer;
        CAPTURE(delta, destination, sample);
        const Denoiser fixture;
        const auto input = std::vector(pixels, std::array{0.4F, 0.6F, 0.8F, 0.25F});
        const auto image = fixture.buffer(input);
        const auto content = std::vector(pixels, sample);
        const auto bytes = std::as_bytes(std::span{content});
        const std::size_t size = delta < 0 ? bytes.size() - 1U : bytes.size() + static_cast<std::size_t>(delta);
        const auto filled = std::views::indices(size) | std::views::transform([bytes](std::size_t at) { return at < bytes.size() ? bytes[at] : std::byte{0xA5}; }) | std::ranges::to<std::vector>();
        const auto candidate = fixture.buffer(filled);
        auto request = fixture.request({.albedo = true, .normal = true}, image);
        request.*member = (__bridge void*)candidate;
        Error_slot error;
        const auto status = metal_denoiser_execute(fixture.denoiser.get(), &request, &error.held);
        REQUIRE(status == (delta < 0 ? metal_status_invalid : metal_status_done));
        CHECK(error.message().contains("smaller") == (delta < 0));
        fixture.sync();
        const auto stored = buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(candidate));
        const bool written = delta >= 0 && destination;
        const auto extent = written ? bytes.size() : 0UZ;
        CHECK(std::ranges::equal(stored.subspan(extent), std::span{filled}.subspan(extent)));
        const auto result = read_pixels(written ? candidate : image, pixels);
        CHECK(std::ranges::equal(result, written ? content : input, std::ranges::equal_to{}, alpha_bits, alpha_bits));
        CHECK((delta >= 0 || result == input));
    }
}

TEST_CASE("Denoise matches OIDN configured from the request without writing alpha or an out-of-place input", "[gpu][abi]") {
    @autoreleasepool {
        const Submission row = GENERATE(from_range(accepted));
        CAPTURE(row.shape.kind, row.shape.quality, row.shape.format, row.shape.flags, row.shape.input_scale, row.shape.albedo, row.shape.normal, row.out_of_place);
        row.shape.format == metal_pixel_format_half4 ? matches_reference<_Float16>(row) : matches_reference<float>(row);
    }
}

TEST_CASE("A size change and a guide removal preserve queued pixels through the final drain", "[gpu]") {
    @autoreleasepool {
        constexpr std::array jobs{Request_shape{.albedo = true, .normal = true}, Request_shape{.width = 24U, .height = 17U}, Request_shape{.kind = metal_denoise_kind_albedo}};
        const auto contents = jobs | std::views::transform([](const Request_shape& job) static { return image_of(std::size_t{job.width} * job.height, noisy); }) | std::ranges::to<std::vector>();
        Denoiser shared;
        std::vector<std::vector<std::array<float, 4>>> expected;
        std::ranges::transform(jobs, contents, std::back_inserter(expected), [&](const auto& job, const auto& input) { return reference_denoise(shared, job, input); });
        std::vector<id<MTLBuffer>> images;
        std::ranges::transform(contents, std::back_inserter(images), [&](const auto& content) { return shared.buffer(content); });
        std::ranges::for_each(std::views::zip(jobs, images), [&](const auto& entry) {
            const auto& [job, image] = entry;
            REQUIRE(shared.execute(shared.request(job, image)) == metal_status_done);
        });
        SECTION("explicit synchronization") { shared.sync(); }
        SECTION("destruction with requests in flight") { shared.denoiser.reset(); }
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
        constexpr Execution_statuses completed{.executed = metal_status_done, .synced = metal_status_done};
        const Denoiser fixture;
        const std::array contents{image_of(pixels, noisy), image_of(pixels, [](std::size_t index) static -> std::array<float, 4> {
                                      const auto [red, green, blue, alpha] = noisy(index);
                                      return {blue, red, green, alpha};
                                  })};
        const std::array expected{reference_denoise(fixture, {}, contents[0]), reference_denoise(fixture, {}, contents[1])};
        const std::array images{fixture.buffer(contents[0]), fixture.buffer(contents[1])};
        std::array<Execution_statuses, 2> statuses{};
        std::latch start{2};
        const auto run = [&](std::size_t index) {
            @autoreleasepool {
                const auto request = fixture.request({}, images[index]);
                start.arrive_and_wait();
                statuses[index] = {.executed = metal_denoiser_execute(fixture.denoiser.get(), &request, nullptr), .synced = metal_denoiser_sync(fixture.denoiser.get(), nullptr)};
            }
        };
        std::ranges::for_each(std::array{std::jthread{run, 0UZ}, std::jthread{run, 1UZ}}, &std::jthread::join);
        CHECK(statuses == std::array{completed, completed});
        std::ranges::for_each(std::views::zip(std::views::indices(images.size()), expected, images), [](const auto& submitted) static {
            const auto& [index, content, image] = submitted;
            CAPTURE(index);
            const auto actual = read_pixels(image, pixels);
            CHECK_THAT(actual | std::views::join, Catch::Matchers::RangeEquals(content | std::views::join, test::Tolerance{1.0e-5, 1.0e-5}));
        });
    }
}
