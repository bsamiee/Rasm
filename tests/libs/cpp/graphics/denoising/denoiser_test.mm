#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Foundation/NSException.h>
#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDevice.h>
#include <OpenImageDenoise/oidn.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <functional>
#include <latch>
#include <limits>
#include <memory>
#include <new>
#include <ranges>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "graphics/denoising/errors.hpp"
#include "metal/compute_harness.hpp"

namespace {

using rasm::test::approx_vec;
using rasm::test::metal::buffer_span;
using rasm::test::metal::checked;
using rasm::test::metal::select_device;
using rasm::test::metal::supporting;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t columns = 61U;
constexpr std::uint32_t rows = 37U;
constexpr std::size_t pixels = std::size_t{columns} * rows;
constexpr std::array albedo_pixel{0.4F, 0.6F, 0.8F, 1.0F};
constexpr std::array normal_pixel{0.0F, 0.0F, 1.0F, 1.0F};
constexpr rasm_metal_error stale{.message = "stale", .owned = false};

// --- [MODELS] --------------------------------------------------------------------------

struct Request_shape {
    std::uint32_t width{columns};
    std::uint32_t height{rows};
    float input_scale{};
    rasm_metal_pixel_format format{rasm_metal_pixel_format_float4};
    rasm_metal_denoise_kind kind{rasm_metal_denoise_kind_beauty};
    rasm_metal_denoise_quality quality{rasm_metal_denoise_quality_balanced};
    rasm_metal_denoise_flags flags{rasm_metal_denoise_flags_none};
    std::uint32_t reserved{};
    bool albedo{};
    bool normal{};
};

struct Denoise_case {
    Request_shape shape;
    bool out_of_place{};
};

struct Execution_statuses {
    rasm_metal_status executed{};
    rasm_metal_status synced{};

    auto operator==(const Execution_statuses&) const -> bool = default;
};

constexpr std::array refusals{
    Request_shape{.width = 0U},
    Request_shape{.height = 0U},
    Request_shape{.width = std::numeric_limits<std::uint32_t>::max(), .height = std::numeric_limits<std::uint32_t>::max()},
    Request_shape{.input_scale = -0.01F},
    Request_shape{.input_scale = std::numeric_limits<float>::quiet_NaN()},
    Request_shape{.input_scale = std::numeric_limits<float>::infinity()},
    Request_shape{.format = std::bit_cast<rasm_metal_pixel_format>(2U)},
    Request_shape{.kind = std::bit_cast<rasm_metal_denoise_kind>(4U)},
    Request_shape{.quality = std::bit_cast<rasm_metal_denoise_quality>(3U)},
    Request_shape{.flags = std::bit_cast<rasm_metal_denoise_flags>(8U)},
    Request_shape{.reserved = 1U},
    Request_shape{.flags = rasm_metal_denoise_flags_directional},
    Request_shape{.flags = rasm_metal_denoise_flags_clean_aux},
    Request_shape{.normal = true},
    Request_shape{.kind = rasm_metal_denoise_kind_lightmap, .flags = rasm_metal_denoise_flags_ldr_srgb},
    Request_shape{.kind = rasm_metal_denoise_kind_lightmap, .albedo = true},
    Request_shape{.input_scale = 0.5F, .kind = rasm_metal_denoise_kind_albedo},
    Request_shape{.kind = rasm_metal_denoise_kind_albedo, .flags = rasm_metal_denoise_flags_directional},
    Request_shape{.kind = rasm_metal_denoise_kind_albedo, .albedo = true},
    Request_shape{.input_scale = 0.5F, .kind = rasm_metal_denoise_kind_normal},
    Request_shape{.kind = rasm_metal_denoise_kind_normal, .flags = rasm_metal_denoise_flags_directional},
    Request_shape{.kind = rasm_metal_denoise_kind_normal, .albedo = true},
};

constexpr std::array accepted{
    Denoise_case{.shape = {}},
    Denoise_case{.shape = {.albedo = true}},
    Denoise_case{.shape = {.albedo = true, .normal = true}},
    Denoise_case{.shape = {.flags = rasm_metal_denoise_flags_clean_aux, .albedo = true}},
    Denoise_case{.shape = {.flags = rasm_metal_denoise_flags_clean_aux, .albedo = true, .normal = true}},
    Denoise_case{.shape = {.kind = rasm_metal_denoise_kind_lightmap}},
    Denoise_case{.shape = {.kind = rasm_metal_denoise_kind_lightmap, .flags = rasm_metal_denoise_flags_directional}},
    Denoise_case{.shape = {.kind = rasm_metal_denoise_kind_albedo}},
    Denoise_case{.shape = {.kind = rasm_metal_denoise_kind_normal}},
    Denoise_case{.shape = {.quality = rasm_metal_denoise_quality_fast}},
    Denoise_case{.shape = {.quality = rasm_metal_denoise_quality_high}},
    Denoise_case{.shape = {.format = rasm_metal_pixel_format_half4}, .out_of_place = true},
    Denoise_case{.shape = {.input_scale = 0.35F, .format = rasm_metal_pixel_format_half4}, .out_of_place = true},
    Denoise_case{.shape = {.format = rasm_metal_pixel_format_half4, .flags = rasm_metal_denoise_flags_ldr_srgb}, .out_of_place = true},
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Error_slot {
    const rasm_metal_error* held{&stale};

    Error_slot() = default;
    Error_slot(Error_slot&&) = delete;
    auto operator=(Error_slot&&) -> Error_slot& = delete;
    ~Error_slot() { rasm_metal_error_destroy(held); }

    auto message() const -> std::string_view { return rasm_metal_error_message_read(held); }
};

struct Destroy_denoiser {
    static auto operator()(rasm_metal_denoiser* denoiser) noexcept -> void { rasm_metal_denoiser_destroy(denoiser); }
};

struct Fixture {
    // --- [LIFECYCLE]

    id<MTLDevice> device = checked(select_device());
    id<MTLCommandQueue> queue = [device newCommandQueue];
    std::unique_ptr<rasm_metal_denoiser, Destroy_denoiser> denoiser;
    id<MTLBuffer> albedo = buffer(std::vector(pixels, albedo_pixel));
    id<MTLBuffer> normal = buffer(std::vector(pixels, normal_pixel));

    Fixture() {
        checked(supporting(device, "OpenImageDenoise Metal devices", oidn::isMetalDeviceSupported(device)));
        REQUIRE(queue != nil);
        Error_slot error;
        const auto status = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, std::out_ptr(denoiser), &error.held);
        INFO(error.message());
        REQUIRE(status == rasm_metal_status_done);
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

    auto request(const Request_shape& shape, id<MTLBuffer> image, id<MTLBuffer> output = nil) const -> rasm_metal_denoise_request {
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
            .reserved = shape.reserved,
        };
    }

    // --- [EXECUTION]

    auto execute(const rasm_metal_denoise_request& request) const -> rasm_metal_status {
        Error_slot error;
        const auto status = rasm_metal_denoiser_execute(denoiser.get(), &request, &error.held);
        UNSCOPED_INFO(error.message());
        CHECK(error.held != &stale);
        const bool cleared_on_success = status != rasm_metal_status_done || error.held == nullptr;
        CHECK(cleared_on_success);
        return status;
    }

    auto sync() const -> void {
        Error_slot error;
        const auto status = rasm_metal_denoiser_sync(denoiser.get(), &error.held);
        INFO(error.message());
        REQUIRE(status == rasm_metal_status_done);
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

constexpr auto enqueue = [](const Fixture& fixture, const Request_shape& shape, const std::vector<std::array<float, 4>>& content) static -> id<MTLBuffer> {
    const auto image = fixture.buffer(content);
    REQUIRE(fixture.execute(fixture.request(shape, image)) == rasm_metal_status_done);
    return image;
};

constexpr auto alone = [](const Request_shape& shape, const std::vector<std::array<float, 4>>& content) static {
    const Fixture own;
    const auto image = enqueue(own, shape, content);
    own.sync();
    return read_pixels(image, content.size());
};

// --- [REFERENCE]

constexpr auto input_name(rasm_metal_denoise_kind kind) noexcept -> std::string_view {
    switch (kind) {
    case rasm_metal_denoise_kind_beauty:
    case rasm_metal_denoise_kind_lightmap:
        return "color";
    case rasm_metal_denoise_kind_albedo:
        return "albedo";
    case rasm_metal_denoise_kind_normal:
        return "normal";
    }
    std::unreachable();
}

constexpr auto quality_of(rasm_metal_denoise_quality quality) noexcept -> oidn::Quality {
    switch (quality) {
    case rasm_metal_denoise_quality_fast:
        return oidn::Quality::Fast;
    case rasm_metal_denoise_quality_balanced:
        return oidn::Quality::Balanced;
    case rasm_metal_denoise_quality_high:
        return oidn::Quality::High;
    }
    std::unreachable();
}

template <typename Channel>
auto reference_denoise(const Fixture& fixture, const Request_shape& shape, id<MTLBuffer> input, id<MTLBuffer> output) -> void {
    const auto flagged = [&shape](rasm_metal_denoise_flags flag) { return (shape.flags & flag) != 0U; };
    auto device = oidn::newMetalDevice(fixture.queue);
    REQUIRE(device);
    device.commit();
    auto filter = device.newFilter(shape.kind == rasm_metal_denoise_kind_lightmap ? "RTLightmap" : "RT");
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
        std::tuple{rasm_metal_denoise_kind_beauty, "hdr", !flagged(rasm_metal_denoise_flags_ldr_srgb)},
        std::tuple{rasm_metal_denoise_kind_beauty, "srgb", flagged(rasm_metal_denoise_flags_ldr_srgb)},
        std::tuple{rasm_metal_denoise_kind_beauty, "cleanAux", flagged(rasm_metal_denoise_flags_clean_aux)},
        std::tuple{rasm_metal_denoise_kind_lightmap, "directional", flagged(rasm_metal_denoise_flags_directional)},
    };
    std::ranges::for_each(options | std::views::filter([&shape](const auto& option) { return std::get<0>(option) == shape.kind; }),
        [&](const auto& option) { filter.set(std::get<1>(option), std::get<2>(option)); });
    filter.set("inputScale", shape.input_scale > 0.0F ? shape.input_scale : std::numeric_limits<float>::quiet_NaN());
    filter.set("quality", quality_of(shape.quality));
    filter.commit();
    filter.execute();
    const char* diagnostic = nullptr;
    const auto status = device.getError(diagnostic);
    const char* const message = diagnostic != nullptr ? diagnostic : "";
    INFO(message);
    REQUIRE(status == oidn::Error::None);
}

template <typename Channel>
auto matches_reference(const Denoise_case& row) -> void {
    constexpr double tolerance = std::same_as<Channel, float> ? 1.0e-5 : 1.0e-3;
    const Fixture fixture;
    const std::array unwritten{static_cast<Channel>(-17.0F), static_cast<Channel>(-19.0F), static_cast<Channel>(-23.0F), static_cast<Channel>(0.75F)};
    const auto input = image_of(pixels, [](std::size_t index) static { return std::apply([](auto... lane) static { return std::array{static_cast<Channel>(lane)...}; }, noisy(index)); });
    const auto initial = std::vector(pixels, unwritten);
    const auto image = fixture.buffer(input);
    const auto output = fixture.buffer(initial);
    const auto reference = fixture.buffer(initial);
    reference_denoise<Channel>(fixture, row.shape, fixture.buffer(input), reference);
    REQUIRE(fixture.execute(fixture.request(row.shape, image, row.out_of_place ? output : nil)) == rasm_metal_status_done);
    fixture.sync();
    const auto actual = read_pixels<std::array<Channel, 4>>(row.out_of_place ? output : image, pixels);
    const auto expected = read_pixels<std::array<Channel, 4>>(reference, pixels);
    const bool input_kept = !row.out_of_place || read_pixels<std::array<Channel, 4>>(image, pixels) == input;
    CHECK(input_kept);
    CHECK(std::ranges::equal(actual, row.out_of_place ? initial : input, std::ranges::equal_to{}, alpha_bits, alpha_bits));
    std::ranges::for_each(std::views::indices(pixels), [&](std::size_t index) {
        CAPTURE(index % columns, index / columns);
        CHECK_THAT(rgb(actual[index]), approx_vec(rgb(expected[index]), tolerance, tolerance));
    });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

TEST_CASE("Denoiser creation refuses a missing queue, handle slot, or foreign digest and clears the caller's handle", "[abi]") {
    @autoreleasepool {
        const auto [queued, digest, stored, reported] = GENERATE(table<bool, std::uint64_t, bool, bool>({
            {false, RASM_DENOISING_INTERFACE_DIGEST, true, true},
            {true, RASM_DENOISING_INTERFACE_DIGEST ^ 1ULL, true, true},
            {true, RASM_DENOISING_INTERFACE_DIGEST ^ 1ULL, true, false},
            {true, RASM_DENOISING_INTERFACE_DIGEST, false, true},
        }));
        CAPTURE(queued, digest, stored, reported);
        const Fixture fixture;
        Error_slot error;
        rasm_metal_denoiser* handle = fixture.denoiser.get();
        const auto status = rasm_metal_denoiser_create(digest, queued ? (__bridge void*)fixture.queue : nullptr, stored ? &handle : nullptr, reported ? &error.held : nullptr);
        const std::unique_ptr<rasm_metal_denoiser, Destroy_denoiser> created{handle != fixture.denoiser.get() ? handle : nullptr};
        CHECK(status == rasm_metal_status_invalid);
        CHECK(handle == (stored ? nullptr : fixture.denoiser.get()));
        CHECK(error.held == (reported ? nullptr : &stale));
    }
}

TEST_CASE("Denoiser execution and synchronization refuse an absent receiver, request, or image without writing", "[abi]") {
    @autoreleasepool {
        const Fixture fixture;
        const auto input = image_of(pixels, noisy);
        const auto image = fixture.buffer(input);
        const auto request = fixture.request({}, image);
        const auto imageless = fixture.request({}, nil);
        Error_slot error;
        SECTION("execute receiver") {
            CHECK(rasm_metal_denoiser_execute(nullptr, &request, &error.held) == rasm_metal_status_invalid);
        }
        SECTION("execute request") {
            CHECK(rasm_metal_denoiser_execute(fixture.denoiser.get(), nullptr, &error.held) == rasm_metal_status_invalid);
        }
        SECTION("image") {
            CHECK(rasm_metal_denoiser_execute(fixture.denoiser.get(), &imageless, &error.held) == rasm_metal_status_invalid);
        }
        SECTION("sync receiver") {
            CHECK(rasm_metal_denoiser_sync(nullptr, &error.held) == rasm_metal_status_invalid);
        }
        fixture.sync();
        CHECK(error.held == nullptr);
        CHECK(read_pixels(image, pixels) == input);
    }
}

TEST_CASE("Error containment translates exceptions and transfers only fresh UTF-8 messages", "[abi]") {
    const auto [operation, expected, message] = GENERATE(table<std::expected<void, graphics::denoising::Failure> (*)(), rasm_metal_status, std::string_view>({
        {+[] [[noreturn]] () -> std::expected<void, graphics::denoising::Failure> { std::rethrow_exception(std::make_exception_ptr(std::bad_alloc{})); },
            rasm_metal_status_out_of_memory,
            "out of memory"},
        {+[] [[noreturn]] () -> std::expected<void, graphics::denoising::Failure> { std::rethrow_exception(std::make_exception_ptr(std::runtime_error{"filter ∆ failed"})); },
            rasm_metal_status_failed,
            "filter ∆ failed"},
        {+[] [[noreturn]] () -> std::expected<void, graphics::denoising::Failure> { std::rethrow_exception(std::make_exception_ptr(42)); }, rasm_metal_status_failed, ""},
        {+[]() -> std::expected<void, graphics::denoising::Failure> {
             [[NSException exceptionWithName:@"DenoiserFailure" reason:@"allocation refused" userInfo:nil] raise];
             std::unreachable();
         },
            rasm_metal_status_failed,
            "allocation refused"},
        {+[]() -> std::expected<void, graphics::denoising::Failure> {
             [[NSException exceptionWithName:@"DenoiserFailure" reason:nil userInfo:nil] raise];
             std::unreachable();
         },
            rasm_metal_status_failed,
            "DenoiserFailure"},
    }));
    CAPTURE(expected, message);
    Error_slot error;
    const auto result = graphics::denoising::boundary(graphics::denoising::borrowed(&error.held), operation);
    CHECK(error.held != &stale);
    CHECK_THAT(result, rasm::test::expected_refusal(expected));
    CHECK(error.message() == message);
}

TEST_CASE("Denoise refuses malformed or unsupported requests without writing either image", "[abi][gpu]") {
    @autoreleasepool {
        const Request_shape shape = GENERATE(from_range(refusals));
        CAPTURE(shape.width, shape.height, shape.input_scale, shape.format, shape.kind, shape.quality, shape.flags, shape.reserved, shape.albedo, shape.normal);
        const Fixture fixture;
        const auto input = image_of(pixels, noisy);
        const auto image = fixture.buffer(input);
        const auto output = fixture.buffer(input);
        REQUIRE(fixture.execute(fixture.request(shape, image, output)) == rasm_metal_status_invalid);
        fixture.sync();
        CHECK(read_pixels(image, pixels) == input);
        CHECK(read_pixels(output, pixels) == input);
    }
}

TEST_CASE("Each supplied image and guide must span the full RGBA extent", "[abi][gpu]") {
    @autoreleasepool {
        const auto [channel, member] = GENERATE(table<std::string_view, void* rasm_metal_denoise_request::*>({
            {"image", &rasm_metal_denoise_request::image_buffer},
            {"output", &rasm_metal_denoise_request::output_buffer},
            {"albedo", &rasm_metal_denoise_request::albedo_buffer},
            {"normal", &rasm_metal_denoise_request::normal_buffer},
        }));
        const auto delta = GENERATE(-1, 0, 1);
        CAPTURE(channel, delta);
        const Fixture fixture;
        const auto input = std::vector(pixels, std::array{0.4F, 0.6F, 0.8F, 0.25F});
        const auto image = fixture.buffer(input);
        const auto content = channel == "normal" ? std::vector(pixels, normal_pixel) : input;
        const auto bytes = std::as_bytes(std::span{content});
        const std::size_t size = delta < 0 ? bytes.size() - 1U : bytes.size() + static_cast<std::size_t>(delta);
        const auto filled = std::views::indices(size) | std::views::transform([bytes](std::size_t at) { return at < bytes.size() ? bytes[at] : std::byte{0xA5}; }) | std::ranges::to<std::vector>();
        const auto candidate = fixture.buffer(filled);
        auto request = fixture.request({.albedo = true, .normal = true}, image);
        request.*member = (__bridge void*)candidate;
        REQUIRE(fixture.execute(request) == (delta < 0 ? rasm_metal_status_invalid : rasm_metal_status_done));
        fixture.sync();
        const auto stored = buffer_span<const std::byte>(candidate);
        const auto extent = std::min(bytes.size(), size);
        CHECK(std::ranges::equal(stored.subspan(extent), std::span{filled}.subspan(extent)));
        const bool written = delta >= 0 && (channel == "image" || channel == "output");
        const auto result = read_pixels(written ? candidate : image, pixels);
        CHECK(std::ranges::equal(result, input, std::ranges::equal_to{}, alpha_bits, alpha_bits));
        const bool unchanged_on_refusal = delta >= 0 || (std::ranges::equal(stored, filled) && result == input);
        CHECK(unchanged_on_refusal);
    }
}

TEST_CASE("Denoise matches OIDN configured from the request without writing alpha or an out-of-place input", "[gpu][abi]") {
    @autoreleasepool {
        const Denoise_case row = GENERATE(from_range(accepted));
        CAPTURE(row.shape.kind, row.shape.quality, row.shape.format, row.shape.flags, row.shape.input_scale, row.shape.albedo, row.shape.normal, row.out_of_place);
        row.shape.format == rasm_metal_pixel_format_half4 ? matches_reference<_Float16>(row) : matches_reference<float>(row);
    }
}

TEST_CASE("Queued denoises of unlike sizes and kinds each match a denoiser of their own", "[gpu]") {
    @autoreleasepool {
        constexpr std::array jobs{Request_shape{}, Request_shape{.width = 24U, .height = 17U}, Request_shape{.kind = rasm_metal_denoise_kind_albedo}};
        const auto contents = jobs | std::views::transform([](const Request_shape& job) static { return image_of(std::size_t{job.width} * job.height, noisy); }) | std::ranges::to<std::vector>();
        const Fixture shared;
        const std::array images{enqueue(shared, jobs[0], contents[0]), enqueue(shared, jobs[1], contents[1]), enqueue(shared, jobs[2], contents[2])};
        shared.sync();
        std::ranges::for_each(std::views::zip(jobs, contents, images), [](const auto& queued) static {
            const auto& [job, content, image] = queued;
            CAPTURE(job.width, job.height, job.kind);
            CHECK_THAT(read_pixels(image, content.size()) | std::views::join, approx_vec(alone(job, content) | std::views::join, 1.0e-5, 1.0e-5));
        });
    }
}

TEST_CASE("Concurrent submissions and synchronizations each match a denoiser of their own", "[gpu][concurrency]") {
    @autoreleasepool {
        constexpr Execution_statuses completed{.executed = rasm_metal_status_done, .synced = rasm_metal_status_done};
        const Fixture fixture;
        const std::array contents{image_of(pixels, noisy), image_of(pixels, [](std::size_t index) static -> std::array<float, 4> {
                                      const auto [red, green, blue, alpha] = noisy(index);
                                      return {blue, red, green, alpha};
                                  }),
        };
        const std::array images{fixture.buffer(contents[0]), fixture.buffer(contents[1])};
        std::array<Execution_statuses, 2> statuses{};
        std::latch start{2};
        const auto run = [&](std::size_t index) {
            @autoreleasepool {
                const auto request = fixture.request({}, images[index]);
                start.arrive_and_wait();
                statuses[index] = {
                    .executed = rasm_metal_denoiser_execute(fixture.denoiser.get(), &request, nullptr),
                    .synced = rasm_metal_denoiser_sync(fixture.denoiser.get(), nullptr),
                };
            }
        };
        std::ranges::for_each(std::array{std::jthread{run, 0UZ}, std::jthread{run, 1UZ}}, &std::jthread::join);
        CHECK(statuses == std::array{completed, completed});
        std::ranges::for_each(std::views::zip(std::views::indices(images.size()), contents, images), [](const auto& submitted) static {
            const auto& [index, content, image] = submitted;
            CAPTURE(index);
            CHECK_THAT(read_pixels(image, pixels) | std::views::join, approx_vec(alone({}, content) | std::views::join, 1.0e-5, 1.0e-5));
        });
    }
}
