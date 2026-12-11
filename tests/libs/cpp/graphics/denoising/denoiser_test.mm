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
#include <catch2/matchers/catch_matchers.hpp>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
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
#include <string_view>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "graphics/denoising/error.hpp"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

using Pixel = std::array<float, 4>;
using Half_pixel = std::array<_Float16, 4>;
using Denoiser = std::unique_ptr<rasm_metal_denoiser, decltype(&rasm_metal_denoiser_destroy)>;
using Error = std::unique_ptr<rasm_metal_error, decltype(&rasm_metal_error_destroy)>;
using Kind = rasm_metal_denoise_kind;
using Flags = rasm_metal_denoise_flags;
using Quality = rasm_metal_denoise_quality;
using Status = rasm_metal_status;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto width = 61U;
constexpr auto height = 37U;
constexpr auto pixels = std::size_t{width} * height;
constexpr auto no_flags = Flags{};
constexpr auto clean_aux = rasm_metal_denoise_flags_clean_aux;
constexpr auto directional = rasm_metal_denoise_flags_directional;
constexpr auto beauty = rasm_metal_denoise_kind_beauty;
constexpr auto lightmap = rasm_metal_denoise_kind_lightmap;
constexpr auto albedo = rasm_metal_denoise_kind_albedo;
constexpr auto normal = rasm_metal_denoise_kind_normal;
constexpr auto balanced = rasm_metal_denoise_quality_balanced;
constexpr auto done = rasm_metal_status_done;
constexpr auto invalid = rasm_metal_status_invalid;
constexpr auto permitted = std::array{
    std::tuple{beauty, no_flags, false, false},
    std::tuple{beauty, no_flags, true, false},
    std::tuple{beauty, no_flags, true, true},
    std::tuple{beauty, clean_aux, true, false},
    std::tuple{beauty, clean_aux, true, true},
    std::tuple{lightmap, no_flags, false, false},
    std::tuple{lightmap, directional, false, false},
    std::tuple{albedo, no_flags, false, false},
    std::tuple{normal, no_flags, false, false},
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Fixture {
    // --- [LIFECYCLE]

    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> queue = [device newCommandQueue];
    Denoiser denoiser{nullptr, rasm_metal_denoiser_destroy};

    Fixture() {
        REQUIRE(device != nil);
        REQUIRE(queue != nil);
        rasm_metal_error stale{.message = "unowned stale error"};
        rasm_metal_error* error = &stale;
        const auto status = rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)queue, std::out_ptr(denoiser), &error);
        const Error owned{error == &stale ? nullptr : error, rasm_metal_error_destroy};
        INFO(rasm_metal_error_message_read(error));
        REQUIRE(status == done);
        REQUIRE(denoiser != nullptr);
        REQUIRE(error == nullptr);
    }

    // --- [INPUT]

    auto buffer(const std::ranges::contiguous_range auto& input) const -> id<MTLBuffer> {
        const auto bytes = std::as_bytes(std::span{input});
        const id<MTLBuffer> result = [device newBufferWithBytes:bytes.data() length:bytes.size() options:MTLResourceStorageModeShared];
        REQUIRE(result != nil);
        return result;
    }

    static auto request(id<MTLBuffer> image, Kind kind = beauty, Quality quality = balanced) -> rasm_metal_denoise_request {
        return {
            .image_buffer = (__bridge void*)image,
            .output_buffer = nullptr,
            .albedo_buffer = nullptr,
            .normal_buffer = nullptr,
            .width = width,
            .height = height,
            .input_scale = 0.0F,
            .format = rasm_metal_pixel_format_float4,
            .kind = kind,
            .quality = quality,
            .flags = no_flags,
            .reserved = 0U,
        };
    }

    // --- [EXECUTION]

    auto execute(const rasm_metal_denoise_request& request) const -> Status {
        rasm_metal_error stale{.message = "unowned stale error"};
        rasm_metal_error* error = &stale;
        const auto status = rasm_metal_denoiser_execute(denoiser.get(), &request, &error);
        REQUIRE(error != &stale);
        const Error owned{error, rasm_metal_error_destroy};
        const char* const message = error != nullptr ? rasm_metal_error_message_read(error) : "";
        const bool cleared_on_success = status != done || error == nullptr;
        CHECK(cleared_on_success);
        UNSCOPED_INFO(message);
        return status;
    }

    auto sync() const -> void {
        rasm_metal_error stale{.message = "unowned stale error"};
        rasm_metal_error* error = &stale;
        const auto status = rasm_metal_denoiser_sync(denoiser.get(), &error);
        REQUIRE(error != &stale);
        const Error owned{error, rasm_metal_error_destroy};
        const char* const message = error != nullptr ? rasm_metal_error_message_read(error) : "";
        INFO(message);
        REQUIRE(status == done);
        REQUIRE(error == nullptr);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto clean_step = [](std::size_t index) static -> Pixel {
    const float intensity = index % width < width / 2U ? 2.0F : 5.0F;
    return {intensity, intensity * 0.75F, intensity * 0.5F, std::bit_cast<float>(0x3E800000U + static_cast<std::uint32_t>(index))};
};

constexpr auto noisy_step = [](std::size_t index) static -> Pixel {
    const auto [red, green, blue, alpha] = clean_step(index);
    const float noise = (index % 2U == 0U ? 0.9F : -0.9F);
    return {red + noise, green + noise, blue + noise, alpha};
};

constexpr auto image_of = [](std::size_t count, auto sample) static { return std::views::iota(std::size_t{}, count) | std::views::transform(sample) | std::ranges::to<std::vector>(); };

constexpr auto alpha_bits = [](const Pixel& pixel) static { return std::bit_cast<std::uint32_t>(pixel.back()); };

constexpr auto rmse = [](std::span<const Pixel> image, auto truth) static {
    const auto errors = std::views::iota(std::size_t{}, image.size()) | std::views::transform([image, truth](std::size_t index) {
                            const auto& pixel = image[index];
                            const auto expected = truth(index);
                            const auto squared = std::views::zip_transform(
                                [](float actual, float target) static {
                                    const double difference = static_cast<double>(actual) - static_cast<double>(target);
                                    return difference * difference;
                                },
                                pixel | std::views::take(3),
                                expected | std::views::take(3));
                            return std::ranges::fold_left(squared, 0.0, std::plus{});
                        });
    return std::sqrt(std::ranges::fold_left(errors, 0.0, std::plus{}) / (3.0 * static_cast<double>(image.size())));
};

auto buffer_bytes(id<MTLBuffer> buffer, std::size_t size) noexcept -> std::span<std::byte> {
#pragma clang unsafe_buffer_usage begin
    return std::span{static_cast<std::byte*>(buffer.contents), size};
#pragma clang unsafe_buffer_usage end
}

auto buffer_const_bytes(id<MTLBuffer> buffer, std::size_t size) noexcept -> std::span<const std::byte> {
#pragma clang unsafe_buffer_usage begin
    return std::span{static_cast<const std::byte*>(buffer.contents), size};
#pragma clang unsafe_buffer_usage end
}

template <typename Value = Pixel>
auto read_pixels(id<MTLBuffer> buffer, std::size_t count) -> std::vector<Value> {
    std::vector<Value> output(count);
    const auto destination = std::as_writable_bytes(std::span{output});
    std::ranges::copy(buffer_const_bytes(buffer, destination.size()), destination.begin());
    return output;
}

struct Execution_statuses {
    Status executed{};
    Status synced{};

    auto operator==(const Execution_statuses&) const -> bool = default;
};

auto run_concurrent_slot(const Fixture& fixture, const rasm_metal_denoise_request& request, std::latch& start, Execution_statuses& outcome) -> void {
    @autoreleasepool {
        start.arrive_and_wait();
        const auto executed = rasm_metal_denoiser_execute(fixture.denoiser.get(), &request, nullptr);
        const auto synced = rasm_metal_denoiser_sync(fixture.denoiser.get(), nullptr);
        outcome = {.executed = executed, .synced = synced};
    }
}

template <std::size_t Count>
auto execute_concurrently(const Fixture& fixture, const std::array<rasm_metal_denoise_request, Count>& requests) -> std::array<Execution_statuses, Count> {
    std::array<Execution_statuses, Count> statuses{};
    std::latch start{static_cast<std::ptrdiff_t>(Count)};
    {
        const auto threads =
            std::views::indices(Count)
            | std::views::transform([&](std::size_t index) { return std::jthread{run_concurrent_slot, std::cref(fixture), std::cref(requests[index]), std::ref(start), std::ref(statuses[index])}; })
            | std::ranges::to<std::vector>();
    }
    return statuses;
}

TEST_CASE("Denoiser rejects a foreign interface digest and clears both stale outputs", "[abi]") {
    @autoreleasepool {
        const auto digest = RASM_DENOISING_INTERFACE_DIGEST ^ 1ULL;
        CAPTURE(digest);
        const Fixture fixture;
        rasm_metal_error stale{.message = "not owned by ABI"};
        rasm_metal_error* error = &stale;
        auto* output = fixture.denoiser.get();
        const auto status = rasm_metal_denoiser_create(digest, (__bridge void*)fixture.queue, &output, &error);
        const Denoiser unexpected{output == fixture.denoiser.get() ? nullptr : output, rasm_metal_denoiser_destroy};
        const Error owned{error == &stale ? nullptr : error, rasm_metal_error_destroy};
        CHECK(status == invalid);
        CHECK(output == nullptr);
        CHECK(error != &stale);
    }
}

TEST_CASE("Denoiser rejects absent required arguments before accessing them", "[abi]") {
    @autoreleasepool {
        const Fixture fixture;
        const auto image = fixture.buffer(image_of(pixels, noisy_step));
        auto request = Fixture::request(image);
        rasm_metal_error stale{.message = "stale"};
        rasm_metal_error* error = &stale;
        Denoiser output{nullptr, rasm_metal_denoiser_destroy};
        SECTION("queue") {
            void* const queue = nullptr;
            CHECK(rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, queue, std::out_ptr(output), &error) == invalid);
            CHECK(output == nullptr);
        }
        SECTION("output storage") {
            rasm_metal_denoiser** const absent = nullptr;
            CHECK(rasm_metal_denoiser_create(RASM_DENOISING_INTERFACE_DIGEST, (__bridge void*)fixture.queue, absent, &error) == invalid);
        }
        SECTION("execute receiver") {
            rasm_metal_denoiser* const absent = nullptr;
            CHECK(rasm_metal_denoiser_execute(absent, &request, &error) == invalid);
        }
        SECTION("execute request") {
            const rasm_metal_denoise_request* const absent = nullptr;
            CHECK(rasm_metal_denoiser_execute(fixture.denoiser.get(), absent, &error) == invalid);
        }
        SECTION("image") {
            request.image_buffer = nullptr;
            CHECK(rasm_metal_denoiser_execute(fixture.denoiser.get(), &request, &error) == invalid);
        }
        SECTION("sync receiver") {
            rasm_metal_denoiser* const absent = nullptr;
            CHECK(rasm_metal_denoiser_sync(absent, &error) == invalid);
        }
        REQUIRE(error != &stale);
        const Error owned{error, rasm_metal_error_destroy};
        CHECK(read_pixels(image, pixels) == image_of(pixels, noisy_step));
    }
}

TEST_CASE("Null error and denoiser handles can be released and null error has no message", "[abi]") {
    const rasm_metal_error* const absent = nullptr;
    rasm_metal_denoiser* const denoiser = nullptr;
    rasm_metal_error_destroy(nullptr);
    rasm_metal_denoiser_destroy(denoiser);
    CHECK(std::string_view{rasm_metal_error_message_read(absent)}.empty());
}

TEST_CASE("Error containment translates exceptions and transfers only fresh UTF-8 messages", "[abi]") {
    using Outcome = std::expected<void, rasm::denoising::Failure>;
    using Throw = Outcome (*)();
    const auto [operation, expected, message] = GENERATE(table<Throw, Status, std::string_view>({
        {+[] [[noreturn]] () -> Outcome { std::rethrow_exception(std::make_exception_ptr(std::bad_alloc{})); }, rasm_metal_status_out_of_memory, "out of memory"},
        {+[] [[noreturn]] () -> Outcome { std::rethrow_exception(std::make_exception_ptr(std::runtime_error{"filter ∆ failed"})); }, rasm_metal_status_failed, "filter ∆ failed"},
        {+[] [[noreturn]] () -> Outcome { std::rethrow_exception(std::make_exception_ptr(42)); }, rasm_metal_status_failed, ""},
        {+[]() -> Outcome {
             [[NSException exceptionWithName:@"DenoiserFailure" reason:@"allocation refused" userInfo:nil] raise];
             std::unreachable();
         },
         rasm_metal_status_failed,
         "allocation refused"},
        {+[]() -> Outcome {
             [[NSException exceptionWithName:@"DenoiserFailure" reason:nil userInfo:nil] raise];
             std::unreachable();
         },
         rasm_metal_status_failed,
         "DenoiserFailure"},
    }));
    CAPTURE(expected, message);
    rasm_metal_error stale{.message = "stale"};
    rasm_metal_error* error = &stale;
    const auto result = rasm::denoising::boundary(rasm::denoising::borrowed(&error), operation);
    REQUIRE(error != &stale);
    const Error owned{error, rasm_metal_error_destroy};
    CHECK(result == expected);
    CHECK(std::string_view{rasm_metal_error_message_read(error)} == message);
}

TEST_CASE("Invalid dimensions and enum encodings are refused without writing the image", "[abi][gpu]") {
    @autoreleasepool {
        const Fixture fixture;
        const auto input = image_of(pixels, noisy_step);
        const auto image = fixture.buffer(input);
        const auto [request_width, request_height, kind, quality, flags] = GENERATE(table<std::uint32_t, std::uint32_t, Kind, Quality, Flags>({
            {0U, height, beauty, balanced, no_flags},
            {width, 0U, beauty, balanced, no_flags},
            {UINT32_MAX, UINT32_MAX, beauty, balanced, no_flags},
            {width, height, std::bit_cast<Kind>(4U), balanced, no_flags},
            {width, height, std::bit_cast<Kind>(UINT32_MAX), balanced, no_flags},
            {width, height, beauty, std::bit_cast<Quality>(3U), no_flags},
            {width, height, beauty, std::bit_cast<Quality>(UINT32_MAX), no_flags},
            {width, height, beauty, balanced, static_cast<Flags>(8U)},
            {width, height, beauty, balanced, static_cast<Flags>(UINT32_MAX)},
        }));
        CAPTURE(request_width, request_height, std::to_underlying(kind), std::to_underlying(quality), std::to_underlying(flags));
        auto request = Fixture::request(image, kind, quality);
        request.width = request_width;
        request.height = request_height;
        request.flags = flags;
        REQUIRE(fixture.execute(request) == invalid);
        fixture.sync();
        CHECK(read_pixels(image, pixels) == input);
    }
}

TEST_CASE("Denoise rejects unsupported combinations of mode, flags and guides", "[abi][gpu]") {
    @autoreleasepool {
        const auto [kind, flags, has_albedo, has_normal] = GENERATE(table<Kind, Flags, bool, bool>({
            {beauty, directional, false, false},
            {beauty, no_flags, false, true},
            {beauty, clean_aux, false, false},
            {lightmap, clean_aux, false, false},
            {lightmap, no_flags, true, false},
            {lightmap, no_flags, false, true},
            {albedo, clean_aux, false, false},
            {albedo, directional, false, false},
            {albedo, no_flags, true, false},
            {albedo, no_flags, false, true},
            {normal, clean_aux, false, false},
            {normal, directional, false, false},
            {normal, no_flags, true, false},
            {normal, no_flags, false, true},
        }));
        CAPTURE(magic_enum::enum_name(kind), std::to_underlying(flags), has_albedo, has_normal);
        const Fixture fixture;
        const auto input = image_of(pixels, noisy_step);
        const auto image = fixture.buffer(input);
        [[clang::objc_precise_lifetime]] const id<MTLBuffer> albedo_guide = fixture.buffer(std::vector<Pixel>(pixels, Pixel{0.4F, 0.6F, 0.8F, 1.0F}));
        [[clang::objc_precise_lifetime]] const id<MTLBuffer> normal_guide = fixture.buffer(std::vector<Pixel>(pixels, Pixel{0.0F, 0.0F, 1.0F, 1.0F}));
        auto request = Fixture::request(image, kind);
        request.flags = flags;
        request.albedo_buffer = has_albedo ? (__bridge void*)albedo_guide : nullptr;
        request.normal_buffer = has_normal ? (__bridge void*)normal_guide : nullptr;
        REQUIRE(fixture.execute(request) == invalid);
        fixture.sync();
        CHECK(read_pixels(image, pixels) == input);
    }
}

TEST_CASE("Each supplied image and guide must span the full RGBA extent", "[abi][gpu]") {
    @autoreleasepool {
        const auto [request_width, request_height] = GENERATE(table<std::uint32_t, std::uint32_t>({{1U, 1U}, {width, height}}));
        const auto delta = GENERATE(-1, 0, 1);
        const auto channel =
            GENERATE(&rasm_metal_denoise_request::image_buffer, &rasm_metal_denoise_request::output_buffer, &rasm_metal_denoise_request::albedo_buffer, &rasm_metal_denoise_request::normal_buffer);
        CAPTURE(request_width, request_height, delta, channel == &rasm_metal_denoise_request::image_buffer, channel == &rasm_metal_denoise_request::albedo_buffer);
        const Fixture fixture;
        const auto count = std::size_t{request_width} * request_height;
        const auto input = std::vector<Pixel>(count, Pixel{0.4F, 0.6F, 0.8F, 0.25F});
        const auto image = fixture.buffer(input);
        [[clang::objc_precise_lifetime]] const id<MTLBuffer> guide = fixture.buffer(input);
        [[clang::objc_precise_lifetime]] const id<MTLBuffer> normals = fixture.buffer(std::vector<Pixel>(count, Pixel{0.0F, 0.0F, 1.0F, 1.0F}));
        const auto bytes = count * sizeof(Pixel);
        const auto candidate_bytes = delta < 0 ? bytes - 1U : bytes + static_cast<std::size_t>(delta);
        const id<MTLBuffer> candidate = [fixture.device newBufferWithLength:candidate_bytes options:MTLResourceStorageModeShared];
        REQUIRE(candidate != nil);
        const auto initialized = channel == &rasm_metal_denoise_request::normal_buffer ? std::vector<Pixel>(count, Pixel{0.0F, 0.0F, 1.0F, 1.0F}) : input;
        const auto actual_bytes = buffer_bytes(candidate, candidate_bytes);
        std::ranges::fill(actual_bytes, std::byte{0xA5});
        std::ranges::copy(std::as_bytes(std::span{initialized}).first(std::min(bytes, candidate_bytes)), actual_bytes.begin());
        const auto original = std::ranges::to<std::vector>(actual_bytes);
        auto request = Fixture::request(image);
        request.width = request_width;
        request.height = request_height;
        request.albedo_buffer = (__bridge void*)guide;
        request.normal_buffer = (__bridge void*)normals;
        request.*channel = (__bridge void*)candidate;
        REQUIRE(fixture.execute(request) == (delta < 0 ? invalid : done));
        fixture.sync();
        CHECK(std::ranges::equal(actual_bytes.subspan(std::min(bytes, candidate_bytes)), std::span{original}.subspan(std::min(bytes, candidate_bytes))));
        const auto result = read_pixels(delta >= 0 && (channel == &rasm_metal_denoise_request::image_buffer || channel == &rasm_metal_denoise_request::output_buffer) ? candidate : image, count);
        CHECK(std::ranges::equal(result, input, std::equal_to{}, alpha_bits, alpha_bits));
        const auto unchanged_on_refusal = delta >= 0 || (std::ranges::equal(actual_bytes, original) && result == input);
        CHECK(unchanged_on_refusal);
    }
}

TEST_CASE("Denoise mode and quality match direct OIDN filtering without changing alpha", "[gpu]") {
    @autoreleasepool {
        const auto [kind, flags, has_albedo, has_normal] = GENERATE(from_range(permitted));
        const auto [quality, oidn_quality] = GENERATE(table<Quality, oidn::Quality>({
            {rasm_metal_denoise_quality_fast, oidn::Quality::Fast},
            {rasm_metal_denoise_quality_balanced, oidn::Quality::Balanced},
            {rasm_metal_denoise_quality_high, oidn::Quality::High},
        }));
        CAPTURE(magic_enum::enum_name(kind), std::to_underlying(flags), has_albedo, has_normal, magic_enum::enum_name(quality));
        const Fixture fixture;
        const auto input = image_of(pixels, [kind, flags](std::size_t index) -> Pixel {
            const float noise = index % 2U == 0U ? 0.2F : -0.2F;
            const auto alpha = index % 3U == 0U ? 0x80000000U : 0x3F000000U + static_cast<std::uint32_t>(index);
            return kind == normal || flags == directional ? Pixel{noise, 0.1F, std::sqrt(0.95F), std::bit_cast<float>(alpha)} : Pixel{0.4F + noise, 0.6F - noise, 0.8F, std::bit_cast<float>(alpha)};
        });
        const auto image = fixture.buffer(input);
        const auto reference_input = fixture.buffer(input);
        const auto reference_output = fixture.buffer(std::vector<Pixel>(pixels, Pixel{-17.0F, -19.0F, -23.0F, -1.0F}));
        [[clang::objc_precise_lifetime]] const id<MTLBuffer> albedo_guide = fixture.buffer(std::vector<Pixel>(pixels, Pixel{0.4F, 0.6F, 0.8F, 1.0F}));
        [[clang::objc_precise_lifetime]] const id<MTLBuffer> normal_guide = fixture.buffer(std::vector<Pixel>(pixels, Pixel{0.0F, 0.0F, 1.0F, 1.0F}));
        auto request = Fixture::request(image, kind, quality);
        request.flags = flags;
        request.albedo_buffer = has_albedo ? (__bridge void*)albedo_guide : nullptr;
        request.normal_buffer = has_normal ? (__bridge void*)normal_guide : nullptr;
        REQUIRE(fixture.execute(request) == done);
        fixture.sync();

        auto device = oidn::newMetalDevice(fixture.queue);
        REQUIRE(device);
        device.commit();
        auto filter = device.newFilter(kind == lightmap ? "RTLightmap" : "RT");
        REQUIRE(filter);
        const auto bind_image = [&](const char* name, id<MTLBuffer> buffer) {
            auto mapped = device.newBuffer(buffer);
            REQUIRE(mapped);
            filter.setImage(name, mapped, oidn::Format::Float3, width, height, 0U, sizeof(Pixel));
        };
        bind_image(kind == albedo ? "albedo" : kind == normal ? "normal" : "color", reference_input);
        bind_image("output", reference_output);
        has_albedo ? bind_image("albedo", albedo_guide) : void();
        has_normal ? bind_image("normal", normal_guide) : void();
        kind == beauty ? filter.set("hdr", true) : void();
        kind == beauty ? filter.set("cleanAux", flags == clean_aux) : void();
        kind == lightmap ? filter.set("directional", flags == directional) : void();
        filter.set("quality", oidn_quality);
        filter.commit();
        filter.execute();
        const char* diagnostic = nullptr;
        const auto status = device.getError(diagnostic);
        const char* const message = diagnostic != nullptr ? diagnostic : "";
        INFO(message);
        REQUIRE(status == oidn::Error::None);

        const auto actual = read_pixels(image, pixels);
        const auto expected = read_pixels(reference_output, pixels);
        CHECK(std::ranges::equal(actual, input, std::equal_to{}, alpha_bits, alpha_bits));
        for (const auto index : std::views::iota(std::size_t{}, pixels)) {
            CAPTURE(index % width, index / width);
            CHECK_THAT(std::span{actual[index]}.first<3>(), rasm::test::approx_vec(std::span{expected[index]}.first<3>(), 1.0e-5, 1.0e-5));
        }
    }
}

TEST_CASE("Half4 out-of-place denoising preserves the input and output alpha while matching explicit OIDN color modes", "[gpu][abi]") {
    @autoreleasepool {
        const auto [flags, input_scale] = GENERATE(table<Flags, float>({
            {no_flags, 0.0F},
            {no_flags, 0.35F},
            {rasm_metal_denoise_flags_ldr_srgb, 0.0F},
        }));
        CAPTURE(std::to_underlying(flags), input_scale);
        const bool ldr = flags == rasm_metal_denoise_flags_ldr_srgb;
        const Fixture fixture;
        const auto input = image_of(pixels, [ldr](std::size_t index) -> Half_pixel {
            const auto [red, green, blue, _] = noisy_step(index);
            const float scale = ldr ? (1.0F / 6.0F) : 1.0F;
            return {static_cast<_Float16>(red * scale), static_cast<_Float16>(green * scale), static_cast<_Float16>(blue * scale), static_cast<_Float16>(0.25F)};
        });
        const auto initial_output = std::vector<Half_pixel>(pixels, Half_pixel{-1.0F16, -2.0F16, -3.0F16, 0.75F16});
        const auto image = fixture.buffer(input);
        const auto output = fixture.buffer(initial_output);
        const auto reference = fixture.buffer(initial_output);

        auto device = oidn::newMetalDevice(fixture.queue);
        REQUIRE(device);
        device.commit();
        auto filter = device.newFilter("RT");
        REQUIRE(filter);
        const auto source = device.newBuffer(image);
        const auto target = device.newBuffer(reference);
        REQUIRE(source);
        REQUIRE(target);
        filter.setImage("color", source, oidn::Format::Half3, width, height, 0U, sizeof(Half_pixel));
        filter.setImage("output", target, oidn::Format::Half3, width, height, 0U, sizeof(Half_pixel));
        filter.set("hdr", !ldr);
        filter.set("srgb", ldr);
        if (input_scale > 0.0F) {
            filter.set("inputScale", input_scale);
        }
        filter.set("quality", oidn::Quality::Balanced);
        filter.commit();
        const char* commit_diagnostic = nullptr;
        const auto commit_status = device.getError(commit_diagnostic);

        auto request = Fixture::request(image);
        request.output_buffer = (__bridge void*)output;
        request.input_scale = input_scale;
        request.format = rasm_metal_pixel_format_half4;
        request.flags = flags;
        if (ldr && commit_status == oidn::Error::InvalidOperation) {
            REQUIRE(fixture.execute(request) == invalid);
            fixture.sync();
            CHECK(read_pixels<Half_pixel>(image, pixels) == input);
            CHECK(read_pixels<Half_pixel>(output, pixels) == initial_output);
            return;
        }
        const char* const commit_message = commit_diagnostic != nullptr ? commit_diagnostic : "";
        INFO(commit_message);
        REQUIRE(commit_status == oidn::Error::None);
        filter.execute();
        const char* diagnostic = nullptr;
        const auto status = device.getError(diagnostic);
        const char* const message = diagnostic != nullptr ? diagnostic : "";
        INFO(message);
        REQUIRE(status == oidn::Error::None);

        REQUIRE(fixture.execute(request) == done);
        fixture.sync();
        const auto actual = read_pixels<Half_pixel>(output, pixels);
        const auto expected = read_pixels<Half_pixel>(reference, pixels);
        CHECK(read_pixels<Half_pixel>(image, pixels) == input);
        for (const auto index : std::views::indices(pixels)) {
            CAPTURE(index % width, index / width);
            CHECK(std::bit_cast<std::uint16_t>(actual[index][3]) == std::bit_cast<std::uint16_t>(initial_output[index][3]));
            for (const auto channel : std::views::indices(3UZ)) {
                CAPTURE(channel);
                CHECK(std::isfinite(static_cast<float>(actual[index][channel])));
                CHECK(std::abs(static_cast<float>(actual[index][channel]) - static_cast<float>(expected[index][channel])) < 1.0e-3F);
            }
        }
    }
}

TEST_CASE("Reserved fields, unknown formats and non-finite or negative input scales are rejected", "[abi][gpu]") {
    @autoreleasepool {
        const auto [format, scale, reserved] = GENERATE(table<rasm_metal_pixel_format, float, uint32_t>({
            {std::bit_cast<rasm_metal_pixel_format>(2U), 0.0F, 0U},
            {rasm_metal_pixel_format_float4, -0.01F, 0U},
            {rasm_metal_pixel_format_float4, std::numeric_limits<float>::quiet_NaN(), 0U},
            {rasm_metal_pixel_format_float4, std::numeric_limits<float>::infinity(), 0U},
            {rasm_metal_pixel_format_float4, 0.0F, 1U},
        }));
        CAPTURE(std::to_underlying(format), scale, reserved);
        const Fixture fixture;
        const auto input = image_of(pixels, noisy_step);
        const auto image = fixture.buffer(input);
        const auto output = fixture.buffer(input);
        auto request = Fixture::request(image);
        request.output_buffer = (__bridge void*)output;
        request.format = format;
        request.input_scale = scale;
        request.reserved = reserved;
        REQUIRE(fixture.execute(request) == invalid);
        fixture.sync();
        CHECK(read_pixels(image, pixels) == input);
        CHECK(read_pixels(output, pixels) == input);
    }
}

TEST_CASE("Queued HDR denoising reduces error to an independent clean edge and preserves radiance", "[gpu]") {
    @autoreleasepool {
        const Fixture fixture;
        const auto input = image_of(pixels, noisy_step);
        const auto first = fixture.buffer(input);
        const auto second = fixture.buffer(input);
        fixture.sync();
        REQUIRE(fixture.execute(Fixture::request(first)) == done);
        REQUIRE(fixture.execute(Fixture::request(second)) == done);
        fixture.sync();
        for (const auto& image : std::array<id<MTLBuffer>, 2>{first, second}) {
            const auto result = read_pixels(image, pixels);
            CHECK(rmse(result, clean_step) < rmse(input, clean_step));
            CHECK(std::ranges::all_of(result, [](const Pixel& pixel) static { return std::ranges::all_of(pixel, [](float value) static { return std::isfinite(value); }); }));
            CHECK(result[((height / 2U) * width) + width - 1U].front() > 1.0F);
            CHECK(std::ranges::equal(result, input, std::equal_to{}, alpha_bits, alpha_bits));
        }
        fixture.sync();
    }
}

TEST_CASE("Concurrent submissions and synchronization retain independent results", "[gpu][concurrency]") {
    @autoreleasepool {
        const Fixture fixture;
        const auto alternate = [](std::size_t index) static -> Pixel {
            const auto [red, green, blue, alpha] = clean_step(index);
            return {blue, red, green, 1.0F - alpha};
        };
        const auto alternate_noisy = [alternate](std::size_t index) -> Pixel {
            const auto [red, green, blue, alpha] = alternate(index);
            const float noise = index % 2U == 0U ? 0.9F : -0.9F;
            return {red + noise, green + noise, blue + noise, alpha};
        };
        const auto first_input = image_of(pixels, noisy_step);
        const auto second_input = image_of(pixels, alternate_noisy);
        const auto first = fixture.buffer(first_input);
        const auto second = fixture.buffer(second_input);
        const auto requests = std::array{Fixture::request(first), Fixture::request(second)};
        const auto statuses = execute_concurrently(fixture, requests);
        CHECK(std::ranges::all_of(statuses, std::bind_front(std::equal_to{}, Execution_statuses{.executed = done, .synced = done})));
        const auto first_result = read_pixels(first, pixels);
        const auto second_result = read_pixels(second, pixels);
        CHECK(rmse(first_result, clean_step) < rmse(first_input, clean_step));
        CHECK(rmse(second_result, alternate) < rmse(second_input, alternate));
        CHECK(std::ranges::equal(first_result, first_input, std::equal_to{}, alpha_bits, alpha_bits));
        CHECK(std::ranges::equal(second_result, second_input, std::equal_to{}, alpha_bits, alpha_bits));
    }
}

}
