#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
#import <Metal/MTLDataType.h>
#import <Metal/MTLDevice.h>
#import <Metal/MTLLibrary.h>
#import <Metal/MTLTexture.h>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "metal/buffer.hpp"

namespace rasm::test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Gpu_feature : std::uint8_t {
    quad_permute,
    quad_ballot,
    quad_reduction,
    simd_permute,
    simd_reduction,
    simd_matrix,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Buffer_binding {
    NSUInteger index{};
    id<MTLBuffer> _Nullable buffer;
    NSUInteger offset{};
};

struct Texture_binding {
    NSUInteger index{};
    id<MTLTexture> _Nullable texture;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Compute_failure : std::uint8_t {
    device,
    queue,
    library,
    function,
    pipeline,
    buffer,
    texture,
    grid,
    binding,
    command,
    readback,
    feature,
};

struct Compute_error {
    Compute_failure kind;
    std::string detail;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Compute_harness {
public:
    // --- [LIFECYCLE]

    static auto open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error>;

    auto device() const noexcept -> id<MTLDevice> _Nonnull { return device_; }

    auto queue() const noexcept -> id<MTLCommandQueue> _Nonnull { return queue_; }

    // --- [COMPUTE]

    auto buffer(std::span<const std::byte> bytes) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial = {}, NSUInteger bytes_per_row = 0) const
        -> std::expected<id<MTLTexture>, Compute_error>;
    auto dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup = {}, std::span<const Texture_binding> textures = {}) const
        -> std::expected<void, Compute_error>;

    template <typename T>
        requires std::is_trivially_copyable_v<T> && std::default_initializable<T> && std::same_as<T, std::remove_cv_t<T>> && (!std::same_as<T, bool>)
    auto read(id<MTLBuffer> _Nullable buffer) const -> std::expected<std::vector<T>, Compute_error> {
        const bool valid =
            buffer != nil && buffer.device == device_ && buffer.storageMode == MTLStorageModeShared && buffer.contents != nullptr && buffer.length != 0 && buffer.length % sizeof(T) == 0;
        return valid ? [&] -> std::expected<std::vector<T>, Compute_error> {
            std::vector<T> output(buffer.length / sizeof(T));
            std::ranges::copy(buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer)), std::as_writable_bytes(std::span{output}).begin());
            return output;
        }()
                     : std::unexpected{Compute_error{.kind = Compute_failure::readback, .detail = "Expected a shared buffer with complete output elements"}};
    }

    template <typename T>
        requires std::is_trivially_copyable_v<T> && std::default_initializable<T> && std::same_as<T, std::remove_cv_t<T>> && (!std::same_as<T, bool>)
    auto read_texture(id<MTLTexture> _Nullable texture, MTLPixelFormat format) const -> std::expected<std::vector<T>, Compute_error> {
        const auto layout = footprint(MTLSizeMake(texture.width, texture.height, 1), format);
        const bool valid = texture != nil && texture.pixelFormat == format && texture.device == device_ && texture.storageMode == MTLStorageModeShared && texture.textureType == MTLTextureType2D
                           && !texture.framebufferOnly && layout && (std::same_as<T, std::byte> || pixel_matches(std::type_identity<T>{}, *layout));
        return valid ? [&] -> std::expected<std::vector<T>, Compute_error> {
            @autoreleasepool {
                std::vector<T> output(layout->required_bytes / sizeof(T));
                [texture getBytes:output.data() bytesPerRow:layout->row_bytes fromRegion:MTLRegionMake2D(0, 0, texture.width, texture.height) mipmapLevel:0];
                return output;
            }
        }()
                     : std::unexpected{Compute_error{.kind = Compute_failure::readback, .detail = "Expected a shared 2D texture of the requested format and element layout"}};
    }

private:
    struct Footprint {
        NSUInteger row_bytes;
        NSUInteger required_bytes;
        NSUInteger block_bytes;
        MTLDataType component;
        NSUInteger channels;
    };

    template <typename T>
    static consteval auto pixel_component() -> MTLDataType {
        constexpr std::array components{
            std::pair{std::same_as<T, std::int8_t>, MTLDataTypeChar},
            std::pair{std::same_as<T, std::uint8_t>, MTLDataTypeUChar},
            std::pair{std::same_as<T, std::int16_t>, MTLDataTypeShort},
            std::pair{std::same_as<T, std::uint16_t>, MTLDataTypeUShort},
            std::pair{std::same_as<T, std::int32_t>, MTLDataTypeInt},
            std::pair{std::same_as<T, std::uint32_t>, MTLDataTypeUInt},
            std::pair{std::same_as<T, _Float16>, MTLDataTypeHalf},
            std::pair{std::same_as<T, float>, MTLDataTypeFloat},
        };
        const auto match = std::ranges::find(components, true, [](const auto& entry) { return entry.first; });
        return match != components.end() ? match->second : MTLDataTypeNone;
    }

    template <typename T>
    static constexpr auto pixel_matches(std::type_identity<T>, Footprint layout) -> bool {
        constexpr auto component = pixel_component<T>();
        return component != MTLDataTypeNone && layout.component == component && layout.channels == 1 && layout.block_bytes == sizeof(T);
    }

    template <typename T, std::size_t N>
    static constexpr auto pixel_matches(std::type_identity<std::array<T, N>>, Footprint layout) -> bool {
        constexpr auto component = pixel_component<T>();
        return component != MTLDataTypeNone && layout.component == component && layout.channels == N && layout.block_bytes == sizeof(std::array<T, N>);
    }

    auto footprint(MTLSize extent, MTLPixelFormat format, NSUInteger pitch = 0) const -> std::optional<Footprint>;

    Compute_harness(id<MTLDevice> _Nonnull device, id<MTLCommandQueue> _Nonnull queue, id<MTLLibrary> _Nonnull library)
        : device_{device}, queue_{queue}, library_{library} {}

    id<MTLDevice> _Nonnull device_;
    id<MTLCommandQueue> _Nonnull queue_;
    id<MTLLibrary> _Nonnull library_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto select_device() -> std::expected<id<MTLDevice>, Compute_error>;

auto supporting(id<MTLDevice> _Nonnull device, std::span<const Gpu_feature> features) -> std::expected<void, Compute_error>;

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error>;

template <typename Value>
auto checked(std::expected<Value, Compute_error> result) -> Value {
    const auto [kind, detail] = result.error_or(Compute_error{});
    INFO(detail);
    (result.has_value() || kind != Compute_failure::feature) ? void() : [&detail] { SKIP(detail); }();
    REQUIRE(result.has_value());
    return *std::move(result);
}

template <typename Values>
    requires std::ranges::contiguous_range<const Values> && std::ranges::sized_range<const Values> && std::is_trivially_copyable_v<std::ranges::range_value_t<Values>>
auto upload_buffer(const Compute_harness& harness, const Values& values) {
    return checked(harness.buffer(std::as_bytes(std::span{values})));
}

auto rgba32f_pass(const Compute_harness& harness, std::string_view entry, MTLSize extent, std::span<const Buffer_binding> buffers, std::span<const std::array<float, 4>> input_pixels = {})
    -> std::vector<std::array<float, 4>>;

auto assert_pixels(std::span<const std::array<float, 4>> actual, std::span<const std::array<float, 4>> expected, double tolerance) -> void;

}
