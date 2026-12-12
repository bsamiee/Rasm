#pragma once

#import <Metal/MTLBuffer.h>
#import <Metal/MTLCommandQueue.h>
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
#include <limits>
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
    auto read_texture(id<MTLTexture> _Nullable texture) const -> std::expected<std::vector<T>, Compute_error> {
        const bool valid = texture != nil && texture.device == device_ && texture.storageMode == MTLStorageModeShared && texture.textureType == MTLTextureType2D && texture.width != 0
                           && texture.height != 0 && texture.width <= std::numeric_limits<std::size_t>::max() / sizeof(T) / texture.height;
        return valid ? [&] -> std::expected<std::vector<T>, Compute_error> {
            @autoreleasepool {
                std::vector<T> output(texture.width * texture.height);
                [texture getBytes:output.data() bytesPerRow:texture.width * sizeof(T) fromRegion:MTLRegionMake2D(0, 0, texture.width, texture.height) mipmapLevel:0];
                return output;
            }
        }()
                     : std::unexpected{Compute_error{.kind = Compute_failure::readback, .detail = "Expected a 2D shared texture with representable output elements"}};
    }

private:
    Compute_harness(id<MTLDevice> _Nonnull device, id<MTLCommandQueue> _Nonnull queue, id<MTLLibrary> _Nonnull library)
        : device_{device}, queue_{queue}, library_{library} {}

    id<MTLDevice> _Nonnull device_;
    id<MTLCommandQueue> _Nonnull queue_;
    id<MTLLibrary> _Nonnull library_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto checked(std::expected<Value, Compute_error> result) -> Value {
    INFO(result.error_or(Compute_error{}).detail);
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
