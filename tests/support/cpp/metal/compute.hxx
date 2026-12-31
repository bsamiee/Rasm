#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <filesystem>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "data/outcomes/overloaded.hxx"
#include "graphics/shading/pixel_format.h"

#include "buffer.hxx"

namespace test::metal {

// --- [VALUES] --------------------------------------------------------------------------

template <typename Scalar>
inline constexpr auto scalar_type = data::outcomes::Overloaded{
    [](std::type_identity<bool>) static { return MTLDataTypeBool; },
    [](std::type_identity<std::int8_t>) static { return MTLDataTypeChar; },
    [](std::type_identity<std::uint8_t>) static { return MTLDataTypeUChar; },
    [](std::type_identity<std::int16_t>) static { return MTLDataTypeShort; },
    [](std::type_identity<std::uint16_t>) static { return MTLDataTypeUShort; },
    [](std::type_identity<std::int32_t>) static { return MTLDataTypeInt; },
    [](std::type_identity<std::uint32_t>) static { return MTLDataTypeUInt; },
    [](std::type_identity<_Float16>) static { return MTLDataTypeHalf; },
    [](std::type_identity<float>) static { return MTLDataTypeFloat; },
    []<typename Type>(std::type_identity<Type>) static { return MTLDataTypeNone; }
}(std::type_identity<Scalar>{});

template <typename Enum>
    requires std::is_enum_v<Enum>
inline constexpr auto scalar_type<Enum> = scalar_type<std::underlying_type_t<Enum>>;

// --- [TYPES] ---------------------------------------------------------------------------

template <typename T>
concept Readback = std::is_trivially_copyable_v<T> && std::default_initializable<T> && std::same_as<T, std::remove_cv_t<T>> && (!std::same_as<T, bool>) && (!std::is_array_v<T>);

enum class Compute_failure : std::uint8_t { device, queue, library, function, pipeline, buffer, texture, grid, binding, command, readback, feature };

struct Compute_error {
    Compute_failure kind;
    std::string detail;
};

struct Buffer_binding {
    NSUInteger index{};
    id<MTLBuffer> _Nullable buffer;
    NSUInteger offset{};
};

struct Texture_binding {
    NSUInteger index{};
    id<MTLTexture> _Nullable texture;
};

struct Texture_layout {
    std::optional<NSUInteger> slices{};
    bool volume{};
};

struct Function_constant {
    struct Value {
        MTLDataType type;
        alignas(std::uint32_t) std::array<std::byte, sizeof(std::uint32_t)> bytes{};

        template <typename Scalar>
            requires(scalar_type<Scalar> != MTLDataTypeNone)
        constexpr explicit(false) Value(Scalar scalar) noexcept
            : type{scalar_type<Scalar>} {
            std::ranges::copy(std::bit_cast<std::array<std::byte, sizeof(Scalar)>>(scalar), bytes.begin());
        }

        auto operator<=>(const Value&) const = default;
    };

    NSUInteger index{};
    Value value{false};

    auto operator<=>(const Function_constant&) const = default;
};

// --- [DISPATCHES]

struct Threadgroup_memory {
    NSUInteger index{};
    NSUInteger length{};

    constexpr auto bytes() const noexcept -> NSUInteger {
        constexpr NSUInteger alignment = 16U;
        return (length + alignment - 1U) / alignment * alignment;
    }
};

struct Stitched_graph {
    std::string function_name{};
    std::vector<std::string> steps{};
    std::string next_step{"imaging_next_step"};

    auto operator<=>(const Stitched_graph&) const = default;
};

struct Dispatch {
    std::string entry;
    MTLSize grid{};
    std::vector<Buffer_binding> buffers{};
    std::vector<Texture_binding> textures{};
    std::vector<Threadgroup_memory> threadgroup_memory{};
    std::optional<MTLSize> threadgroup{};
    std::vector<id<MTLAllocation>> indirect_resources{};
    std::vector<Function_constant> constants{};
    std::optional<Stitched_graph> stitched{};
    std::optional<MTLSize> threadgroups{};
};

// --- [RENDERING]

struct Render_attachment {
    id<MTLTexture> _Nonnull texture;
    MTLClearColor clear{};
    MTLLoadAction load{MTLLoadActionClear};
    MTLStoreAction store{MTLStoreActionStore};
};

struct Depth_attachment {
    id<MTLTexture> _Nonnull texture;
    double clear{1.0};
    MTLLoadAction load{MTLLoadActionClear};
    MTLStoreAction store{MTLStoreActionStore};
};

struct Blend_equation {
    MTLBlendFactor source{MTLBlendFactorOne};
    MTLBlendFactor destination{MTLBlendFactorZero};
    MTLBlendOperation operation{MTLBlendOperationAdd};

    auto operator<=>(const Blend_equation&) const = default;
};

struct Blending {
    Blend_equation rgb;
    Blend_equation alpha;

    auto operator<=>(const Blending&) const = default;
};

struct Color_target {
    MTLColorWriteMask write_mask{MTLColorWriteMaskAll};
    std::optional<Blending> blending{};

    auto operator<=>(const Color_target&) const = default;
};

struct Render_draw {
    std::string vertex_entry;
    std::string fragment_entry;
    std::vector<Buffer_binding> vertex_buffers{};
    std::vector<Buffer_binding> fragment_buffers{};
    std::vector<Texture_binding> fragment_textures{};
    std::vector<Color_target> targets{};
    MTLPrimitiveType primitive{MTLPrimitiveTypeTriangle};
    NSUInteger vertex_count{3U};
    NSUInteger instance_count{1U};
    std::vector<Texture_binding> vertex_textures{};
    std::vector<id<MTLAllocation>> indirect_resources{};
    id<MTLDepthStencilState> _Nullable depth_stencil_state{};
    std::vector<Function_constant> constants{};
};

struct Render_pass {
    std::vector<Render_attachment> colors{};
    std::vector<Render_draw> draws{};
    std::optional<Depth_attachment> depth{};
};

// --- [SUBMISSION]

struct Step : std::variant<Dispatch, Render_pass> {
    using variant::variant;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto pipeline_script(NSString* _Nullable folder) -> NSString* _Nullable { return [[folder stringByAppendingPathComponent:NSUUID.UUID.UUIDString] stringByAppendingPathExtension:@"mtl4-json"]; }

auto ns_string(std::string_view text) -> NSString* _Nonnull;
auto report(std::string_view text) -> void;

auto failure(Compute_failure kind, std::string_view detail, NSError* _Nullable error = nil) -> std::unexpected<Compute_error>;
auto require(bool holds, Compute_failure kind, std::string_view detail, NSError* _Nullable error = nil) -> std::expected<void, Compute_error>;

template <typename Handle>
auto present(Handle value, Compute_failure kind, std::string_view detail, NSError* _Nullable error = nil) -> std::expected<Handle, Compute_error> {
    return value != nil ? std::expected<Handle, Compute_error>{value} : failure(kind, detail, error);
}

auto default_device() -> std::expected<id<MTLDevice>, Compute_error>;
auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error>;
auto residency(id<MTLDevice> _Nonnull device, Compute_failure kind) -> std::expected<id<MTLResidencySet>, Compute_error>;

auto record_commands(id<MTL4CommandBuffer> _Nonnull commands, id<MTL4CommandAllocator> _Nonnull allocator, id<MTLResidencySet> _Nonnull resident, std::invocable<id<MTL4CommandBuffer>> auto encode) {
    [commands beginCommandBufferWithAllocator:allocator];
    @try {
        [commands useResidencySet:resident];
        return std::invoke(std::move(encode), commands);
    } @finally {
        [commands endCommandBuffer];
    }
}

auto commit(
    id<MTL4CommandQueue> _Nonnull queue, id<MTL4CommandBuffer> _Nonnull commands, id<MTL4CommandAllocator> _Nonnull allocator, NSArray<id>* _Nonnull retained, std::chrono::milliseconds timeout)
    -> std::expected<void, Compute_error>;

auto contain(std::invocable auto work, std::string_view context) noexcept -> std::invoke_result_t<decltype(work)> try {
    @autoreleasepool {
        try {
            return std::invoke(std::move(work));
        } catch (NSException* __unsafe_unretained exception) {
            NSString* const description = exception.reason.length == 0U ? exception.name : exception.reason;
            const char* const detail = description.UTF8String;
            return detail == nullptr ? failure(Compute_failure::command, context) : failure(Compute_failure::command, std::format("{}: {}", context, detail));
        } catch (const std::exception& exception) {
            return failure(Compute_failure::command, std::format("{}: {}", context, exception.what()));
        } catch (...) {
            return failure(Compute_failure::command, context);
        }
    }
} catch (...) {
    return std::unexpected{Compute_error{.kind = Compute_failure::command, .detail = "Out of memory"}};
}

auto companion_library() -> std::filesystem::path;
auto companion_layout() -> std::string;

class Compute_harness {
public:
    static auto open(const std::filesystem::path& library_path = companion_library()) -> std::expected<Compute_harness, Compute_error>;

    auto device() const noexcept -> id<MTLDevice> _Nonnull;
    auto queue() const noexcept -> id<MTL4CommandQueue> _Nonnull;

    // --- [RESOURCES]

    template <typename Values>
        requires std::ranges::contiguous_range<const Values> && std::ranges::sized_range<const Values> && std::is_trivially_copyable_v<std::ranges::range_value_t<const Values>>
                 && (!std::is_volatile_v<std::remove_reference_t<std::ranges::range_reference_t<const Values>>>)
    auto upload(const Values& values) const -> std::expected<id<MTLBuffer>, Compute_error> {
        return shared_buffer<std::ranges::range_value_t<const Values>>(
            std::ranges::size(values), [&](id<MTLDevice> owner, NSUInteger length) { return [owner newBufferWithBytes:std::ranges::data(values) length:length options:MTLResourceStorageModeShared]; });
    }

    auto buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial = {}, Texture_layout layout = {}) const
        -> std::expected<id<MTLTexture>, Compute_error>;
    auto depth_state(MTLCompareFunction comparison, BOOL writes = NO) const -> std::expected<id<MTLDepthStencilState>, Compute_error>;

    // --- [SUBMISSION]

    auto run(std::span<const Step> steps) const -> std::expected<void, Compute_error>;

    // --- [READBACK]

    auto download(id<MTLTexture> _Nonnull source, NSUInteger slice = 0U) const -> std::expected<id<MTLBuffer>, Compute_error>;

    template <Readback T>
    auto read(id<MTLBuffer> _Nullable buffer) const -> std::expected<std::vector<T>, Compute_error> {
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLBuffer> held = buffer.device == device() ? buffer : nil;
        const auto bytes = buffer_span<const std::byte>(held);
        return bytes.empty() ? failure(Compute_failure::readback, "Expected a nonempty shared buffer on the harness device")
                             : readback<T>(bytes.size(), [bytes](std::span<std::byte> destination) { std::ranges::copy(bytes, destination.begin()); });
    }

    template <Readback T>
    auto read_texture(id<MTLTexture> _Nullable texture, std::optional<NSUInteger> slice = {}) const -> std::expected<std::vector<T>, Compute_error> {
        const auto type = texture.textureType;
        return type == (slice ? MTLTextureType2DArray : MTLTextureType2D) ? read_texture<T>(texture, MTLRegionMake2D(0U, 0U, texture.width, texture.height), 0U, slice)
                                                                          : failure(Compute_failure::readback, "Expected a 2D texture or an explicit in-range slice of a 2D array texture");
    }

    template <Readback T>
    auto read_texture(id<MTLTexture> _Nullable texture, MTLRegion region, NSUInteger level, std::optional<NSUInteger> slice = {}) const -> std::expected<std::vector<T>, Compute_error> {
        @autoreleasepool {
            const auto layout = imaging_pixel_format_layout(texture.pixelFormat, MTLBlitOptionNone);
            return texture_readback(texture, region, level, slice, layout.block).and_then([&](const imaging_pixel_transfer& transfer) -> std::expected<std::vector<T>, Compute_error> {
                const auto copy = [&](std::span<std::byte> destination) {
                    [texture getBytes:destination.data()
                          bytesPerRow:transfer.row_stride
                        bytesPerImage:region.size.depth > 1U ? transfer.image_stride : 0U
                           fromRegion:region
                          mipmapLevel:level
                                slice:slice.value_or(0U)];
                };
                return std::same_as<T, std::byte> || pixel_matches(std::type_identity<T>{}, layout)
                           ? readback<T>(transfer.required_bytes, copy)
                           : failure(Compute_failure::readback, "Texture format or dimensions do not match the requested element layout");
            });
        }
    }

private:
    struct State;

    std::shared_ptr<State> state_;

    explicit Compute_harness(std::shared_ptr<State> state) noexcept
        : state_{std::move(state)} {}

    template <typename Element>
    auto shared_buffer(std::size_t count, std::invocable<id<MTLDevice>, NSUInteger> auto allocate) const -> std::expected<id<MTLBuffer>, Compute_error> {
        @autoreleasepool {
            const auto owner = device();
            return require(count != 0U && count <= owner.maxBufferLength / sizeof(Element), Compute_failure::buffer, "Shared buffer size is outside device limits").and_then([&] {
                return present(std::invoke(std::move(allocate), owner, count * sizeof(Element)), Compute_failure::buffer, "Cannot allocate shared buffer");
            });
        }
    }

    template <Readback T>
    static auto readback(std::size_t byte_count, std::invocable<std::span<std::byte>> auto copy) -> std::expected<std::vector<T>, Compute_error> {
        const auto count = byte_count / sizeof(T);
        return require(byte_count % sizeof(T) == 0U && count != 0U && count <= std::vector<T>{}.max_size(), Compute_failure::readback, "Output byte count cannot be represented as complete elements")
            .and_then([&] {
                std::vector<T> output(count);
                std::invoke(std::move(copy), std::as_writable_bytes(std::span{output}));
                return std::expected<std::vector<T>, Compute_error>{std::move(output)};
            });
    }

    template <typename T>
    static constexpr auto pixel_matches(std::type_identity<T>, const imaging_pixel_layout& layout) -> bool {
        return pixel_matches(std::type_identity<std::array<T, 1>>{}, layout);
    }

    template <typename T, std::size_t N>
    static constexpr auto pixel_matches(std::type_identity<std::array<T, N>>, const imaging_pixel_layout& layout) -> bool {
        return scalar_type<T> != MTLDataTypeNone && layout.component == scalar_type<T> && layout.channels == N && layout.block.bytes == sizeof(std::array<T, N>);
    }

    auto texture_readback(id<MTLTexture> _Nullable texture, MTLRegion region, NSUInteger level, std::optional<NSUInteger> slice, imaging_pixel_block block) const
        -> std::expected<imaging_pixel_transfer, Compute_error>;
};

}
