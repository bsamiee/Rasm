#pragma once

#if !__has_feature(objc_arc)
#error "Metal test support requires Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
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

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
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

struct Dispatch {
    std::string entry;
    MTLSize grid;
    std::vector<Buffer_binding> buffers{};
    std::vector<Texture_binding> textures{};
    std::optional<MTLSize> threadgroup{};
};

struct Kernel {
    id<MTLComputePipelineState> _Nonnull pipeline;
    MTLSize grid;
    MTLSize group;
    std::vector<Buffer_binding> buffers;
    std::vector<Texture_binding> textures;
};

struct Fill {
    id<MTLBuffer> _Nonnull buffer;
    std::uint8_t value{};
};

struct Copy {
    id<MTLBuffer> _Nonnull source;
    id<MTLBuffer> _Nonnull destination;
};

using Step = std::variant<Dispatch, Fill, Copy>;
using Command = std::variant<Kernel, Fill, Copy>;

struct Gpu_interval {
    double start;
    double end;

    constexpr auto seconds() const noexcept -> double { return end - start; }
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

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::input_range Outcomes, typename Outcome = std::ranges::range_value_t<Outcomes>>
auto collected(Outcomes&& outcomes) -> std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type> {
    auto held = std::forward<Outcomes>(outcomes) | std::ranges::to<std::vector>();
    const auto refused = std::ranges::find_if_not(held, [](const Outcome& outcome) { return outcome.has_value(); });
    return refused == held.end() ? std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type>{held
                                       | std::views::transform([](Outcome& outcome) { return *std::move(outcome); }) | std::ranges::to<std::vector>()}
                                 : std::unexpected{refused->error()};
}

// --- [SERVICES] ------------------------------------------------------------------------

class Gpu_commit {
public:
    struct Report;

    explicit Gpu_commit(std::shared_ptr<Report> report) noexcept
        : report_{std::move(report)} {}

    auto wait() const -> std::expected<Gpu_interval, Compute_error>;

private:
    std::shared_ptr<Report> report_;
};

class Compute_harness {
public:
    // --- [LIFECYCLE]

    static auto open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error>;

    auto device() const noexcept -> id<MTLDevice> _Nonnull;

    // --- [RESOURCES]

    auto buffer(std::span<const std::byte> bytes) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial = {}, NSUInteger bytes_per_row = 0) const
        -> std::expected<id<MTLTexture>, Compute_error>;

    // --- [SUBMISSION]

    auto compile(std::span<const Step> steps) const -> std::expected<std::vector<Command>, Compute_error>;
    auto commit(std::span<const Command> commands) const -> std::expected<Gpu_commit, Compute_error>;
    auto run(std::span<const Step> steps) const -> std::expected<Gpu_interval, Compute_error>;
    auto dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup = {}, std::span<const Texture_binding> textures = {}) const
        -> std::expected<void, Compute_error>;

    // --- [READBACK]

    template <typename T>
        requires std::is_trivially_copyable_v<T> && std::default_initializable<T> && std::same_as<T, std::remove_cv_t<T>> && (!std::same_as<T, bool>)
    auto read(id<MTLBuffer> _Nullable buffer) const -> std::expected<std::vector<T>, Compute_error> {
        const bool valid =
            buffer != nil && buffer.device == device() && buffer.storageMode == MTLStorageModeShared && buffer.contents != nullptr && buffer.length != 0 && buffer.length % sizeof(T) == 0;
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
        const bool valid = texture != nil && texture.pixelFormat == format && texture.device == device() && texture.storageMode == MTLStorageModeShared && texture.textureType == MTLTextureType2D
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
    struct State;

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

    explicit Compute_harness(std::shared_ptr<State> state) noexcept
        : state_{std::move(state)} {}

    auto footprint(MTLSize extent, MTLPixelFormat format, NSUInteger pitch = 0) const -> std::optional<Footprint>;

    std::shared_ptr<State> state_;
};

auto select_device() -> std::expected<id<MTLDevice>, Compute_error>;

auto supporting(id<MTLDevice> _Nonnull device, std::span<const Gpu_feature> features) -> std::expected<void, Compute_error>;

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error>;

}
