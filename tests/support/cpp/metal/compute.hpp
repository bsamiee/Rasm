#pragma once

#if !__has_feature(objc_arc)
#error "Metal test support requires Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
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

#include "metal/buffer.hpp"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename T>
concept Readback = std::is_trivially_copyable_v<T> && std::default_initializable<T> && std::same_as<T, std::remove_cv_t<T>> && (!std::same_as<T, bool>) && (!std::is_array_v<T>);

enum class Commit_mode : std::uint8_t { unmeasured, pass_timestamps, stage_timestamps_precise };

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

struct Threadgroup_memory {
    static constexpr NSUInteger alignment = 16U;

    NSUInteger index{};
    NSUInteger length{};

    constexpr auto blocks() const noexcept -> NSUInteger { return length / alignment + (length % alignment == 0U ? 0U : 1U); }
};

struct Texture_layout {
    NSUInteger bytes_per_row{};
    std::optional<NSUInteger> slices{};
    bool volume{};
};

struct Function_constant {
    NSUInteger index{};
    std::variant<bool, std::uint32_t, std::int32_t, float> value{};
};

struct Stitched_graph {
    std::string function_name{};
    std::vector<std::string> steps{};
    std::string next_step{"next_step"};
};

struct Function_table {
    NSUInteger index{};
    std::vector<std::string> functions{};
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
    bool simd_rows{};
    std::string pass_label{};
    std::vector<Function_table> function_tables{};
};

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
};

struct Blending {
    Blend_equation rgb;
    Blend_equation alpha;
};

struct Color_target {
    MTLColorWriteMask write_mask{MTLColorWriteMaskAll};
    std::optional<Blending> blending{};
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
    id<MTLDepthStencilState> _Nullable depth_stencil_state{};
};

struct Render_pass {
    std::string label{};
    std::vector<Render_attachment> colors{};
    std::vector<Render_draw> draws{};
    std::optional<Depth_attachment> depth{};
};

struct Kernel {
    id<MTLComputePipelineState> _Nonnull pipeline;
    MTLSize group{};
    Dispatch dispatch;
    std::vector<id<MTLVisibleFunctionTable>> function_tables{};
};

struct Compiled_draw {
    id<MTLRenderPipelineState> _Nonnull pipeline;
    std::vector<MTLPixelFormat> color_formats;
    Render_draw draw;
};

struct Compiled_render {
    std::string label;
    std::vector<Render_attachment> colors;
    std::vector<Compiled_draw> draws;
    std::optional<Depth_attachment> depth{};
};

struct Fill {
    id<MTLBuffer> _Nonnull buffer;
    std::uint8_t value{};
};

struct Copy {
    id<MTLBuffer> _Nonnull source;
    id<MTLBuffer> _Nonnull destination;
};

struct Step : std::variant<Dispatch, Fill, Copy, Render_pass> {
    using variant::variant;
};

struct Gpu_interval {
    double start;
    double end;

    constexpr auto seconds() const noexcept -> double { return end - start; }
};

struct Pass_timing {
    std::string label;
    double ns;
};

struct Commit_timing {
    Gpu_interval gpu;
    double encode_ns;
    double cpu_wait_ns;
    std::vector<Pass_timing> spans{};
};

struct Residency_metrics {
    NSUInteger residency_bytes;
    NSUInteger resource_bytes;
    NSUInteger allocation_count;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Compute_failure : std::uint8_t { device, queue, library, function, pipeline, buffer, texture, grid, binding, command, timestamp, readback, feature };

struct Compute_error {
    Compute_failure kind;
    std::string detail;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::sized_range Outcomes, typename Outcome = std::ranges::range_value_t<Outcomes>>
auto collected(Outcomes outcomes) -> std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type> {
    std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type> seed{};
    seed->reserve(std::ranges::size(outcomes));
    return std::ranges::fold_left(std::views::iota(std::ranges::begin(outcomes), std::ranges::end(outcomes)), std::move(seed), [](auto held, auto at) {
        return std::move(held).and_then([&at](auto values) {
            return Outcome{*at}.transform([&values](auto value) {
                values.push_back(std::move(value));
                return std::move(values);
            });
        });
    });
}

template <typename Scalar>
consteval auto scalar_type() -> MTLDataType {
    struct Scalar_row {
        bool match;
        MTLDataType type;
    };

    constexpr std::array scalars{
        Scalar_row{.match = std::same_as<Scalar, bool>, .type = MTLDataTypeBool},
        Scalar_row{.match = std::same_as<Scalar, std::int8_t>, .type = MTLDataTypeChar},
        Scalar_row{.match = std::same_as<Scalar, std::uint8_t>, .type = MTLDataTypeUChar},
        Scalar_row{.match = std::same_as<Scalar, std::int16_t>, .type = MTLDataTypeShort},
        Scalar_row{.match = std::same_as<Scalar, std::uint16_t>, .type = MTLDataTypeUShort},
        Scalar_row{.match = std::same_as<Scalar, std::int32_t>, .type = MTLDataTypeInt},
        Scalar_row{.match = std::same_as<Scalar, std::uint32_t>, .type = MTLDataTypeUInt},
        Scalar_row{.match = std::same_as<Scalar, _Float16>, .type = MTLDataTypeHalf},
        Scalar_row{.match = std::same_as<Scalar, float>, .type = MTLDataTypeFloat}
    };
    const auto match = std::ranges::find(scalars, true, &Scalar_row::match);
    return match != scalars.end() ? match->type : MTLDataTypeNone;
}

auto ns_string(std::string_view text) -> NSString* _Nonnull;

auto failure(Compute_failure kind, std::string detail, NSError* _Nullable error = nil) -> std::unexpected<Compute_error>;

auto require(bool holds, Compute_failure kind, std::string detail, NSError* _Nullable error = nil) -> std::expected<void, Compute_error>;

template <typename Handle>
auto present(Handle value, Compute_failure kind, std::string detail, NSError* _Nullable error = nil) -> std::expected<Handle, Compute_error> {
    return value != nil ? std::expected<Handle, Compute_error>{value} : std::expected<Handle, Compute_error>{failure(kind, std::move(detail), error)};
}

auto pipeline_key(const Dispatch& dispatch) -> std::string;

auto pipeline_key(const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> std::string;

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Dispatch& dispatch) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error>;

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error>;

// --- [SERVICES] ------------------------------------------------------------------------

class Residency_scope {
public:
    auto metrics() const noexcept -> Residency_metrics { return metrics_; }

private:
    friend class Compute_harness;

    struct Membership {
        id<MTL4CommandQueue> _Nonnull queue;
        id<MTLResidencySet> _Nonnull set;

        Membership(id<MTL4CommandQueue> _Nonnull owner, id<MTLResidencySet> _Nonnull resources) noexcept
            : queue{owner}, set{resources} {
            [set requestResidency];
        }

        Membership(Membership&&) = delete;
        auto operator=(Membership&&) -> Membership& = delete;

        ~Membership() {
            [set endResidency];
            [set removeAllAllocations];
            [set commit];
        }
    };

    Residency_scope(std::shared_ptr<Membership> membership, Residency_metrics metrics) noexcept
        : membership_{std::move(membership)}, metrics_{metrics} {}

    std::shared_ptr<Membership> membership_;
    Residency_metrics metrics_;
};

class Gpu_commit {
public:
    auto wait() const -> std::expected<Commit_timing, Compute_error>;

private:
    friend class Compute_harness;
    struct Report;

    Gpu_commit(std::shared_ptr<Report> report, double encode_ns, std::function<std::chrono::steady_clock::time_point()> clock) noexcept
        : report_{std::move(report)}, encode_ns_{encode_ns}, clock_{std::move(clock)} {}

    std::shared_ptr<Report> report_;
    double encode_ns_;
    std::function<std::chrono::steady_clock::time_point()> clock_;
};

class Compute_harness {
public:
    // --- [LIFECYCLE]

    static auto open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error>;

    auto device() const noexcept -> id<MTLDevice> _Nonnull;

    // --- [RESOURCES]

    template <typename Values>
        requires std::ranges::contiguous_range<const Values> && std::ranges::sized_range<const Values> && std::is_trivially_copyable_v<std::ranges::range_value_t<const Values>>
                 && (!std::is_volatile_v<std::remove_reference_t<std::ranges::range_reference_t<const Values>>>)
    auto upload(const Values& values) const -> std::expected<id<MTLBuffer>, Compute_error> {
        @autoreleasepool {
            const auto owner = device();
            const auto count = std::ranges::size(values);
            constexpr auto element_bytes = sizeof(std::ranges::range_value_t<const Values>);
            return count > 0 && count <= owner.maxBufferLength / element_bytes
                       ? present([owner newBufferWithBytes:std::ranges::data(values) length:count * element_bytes options:MTLResourceStorageModeShared],
                             Compute_failure::buffer,
                             "Cannot allocate shared buffer")
                       : failure(Compute_failure::buffer, "Shared buffer size is outside device limits");
        }
    }

    auto buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial = {}, Texture_layout layout = {}) const
        -> std::expected<id<MTLTexture>, Compute_error>;
    auto residency_scope(std::span<const std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>> frames) const -> std::expected<Residency_scope, Compute_error>;

    // --- [SUBMISSION]

    auto compile(std::span<const Step> steps) const -> std::expected<std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>, Compute_error>;
    auto commit(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands,
        const Residency_scope& residency,
        Commit_mode mode = Commit_mode::unmeasured,
        const std::function<std::chrono::steady_clock::time_point()>& clock = std::chrono::steady_clock::now) const -> std::expected<Gpu_commit, Compute_error>;
    auto run(std::span<const Step> steps, Commit_mode mode = Commit_mode::unmeasured, const std::function<std::chrono::steady_clock::time_point()>& clock = std::chrono::steady_clock::now) const
        -> std::expected<Commit_timing, Compute_error>;
    auto dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup = {}, std::span<const Texture_binding> textures = {}) const
        -> std::expected<void, Compute_error>;

    // --- [READBACK]

    template <Readback T>
    auto read(id<MTLBuffer> _Nullable buffer) const -> std::expected<std::vector<T>, Compute_error> {
        const auto bytes = buffer != nil && buffer.device == device() ? buffer_span<const std::byte>(static_cast<id<MTLBuffer> _Nonnull>(buffer)) : std::span<const std::byte>{};
        return bytes.empty() ? failure(Compute_failure::readback, "Expected a nonempty shared buffer on the harness device")
                             : readback<T>(bytes.size(), [bytes](std::span<std::byte> destination) { std::ranges::copy(bytes, destination.begin()); });
    }

    template <Readback T>
    auto read_texture(id<MTLTexture> _Nullable texture, std::optional<NSUInteger> slice = {}) const -> std::expected<std::vector<T>, Compute_error> {
        @autoreleasepool {
            const auto source = [&] -> std::expected<id<MTLTexture>, Compute_error> {
                const bool readable = texture != nil && texture.device == device() && texture.storageMode == MTLStorageModeShared && !texture.framebufferOnly;
                const bool slice_matches = slice ? texture.textureType == MTLTextureType2DArray && *slice < texture.arrayLength : texture.textureType == MTLTextureType2D;
                return !readable        ? failure(Compute_failure::readback, "Expected a shared CPU-readable texture on the harness device")
                       : !slice_matches ? failure(Compute_failure::readback, "Expected a 2D texture or an explicit in-range slice of a 2D array texture")
                                        : std::expected<id<MTLTexture>, Compute_error>{texture};
            };
            return source().and_then([&](id<MTLTexture> image) -> std::expected<std::vector<T>, Compute_error> {
                const auto region = MTLRegionMake2D(0U, 0U, image.width, image.height);
                const auto layout = footprint(region.size, image.pixelFormat);
                const auto copy = [&](std::span<std::byte> destination) {
                    slice ? [image getBytes:destination.data() bytesPerRow:layout->row_bytes bytesPerImage:0U fromRegion:region mipmapLevel:0U slice:*slice]
                          : [image getBytes:destination.data() bytesPerRow:layout->row_bytes fromRegion:region mipmapLevel:0U];
                };
                return layout && (std::same_as<T, std::byte> || pixel_matches(std::type_identity<T>{}, *layout))
                           ? readback<T>(layout->required_bytes, copy)
                           : failure(Compute_failure::readback, "Texture format or dimensions do not match the requested element layout");
            });
        }
    }

private:
    friend class Pipeline_inspector;
    struct State;

    auto library() const noexcept -> id<MTLLibrary> _Nonnull;

    auto owns_pipeline(const Kernel& kernel, std::string_view key) const -> bool;

    auto owns_pipeline(const Compiled_draw& draw, std::string_view key) const -> bool;

    template <Readback T>
    static auto readback(std::size_t byte_count, std::invocable<std::span<std::byte>> auto copy) -> std::expected<std::vector<T>, Compute_error> {
        const auto count = byte_count / sizeof(T);
        const auto copy_elements = [&] -> std::expected<std::vector<T>, Compute_error> {
            std::vector<T> output(count);
            std::invoke(std::move(copy), std::as_writable_bytes(std::span{output}));
            return std::expected<std::vector<T>, Compute_error>{std::move(output)};
        };
        return byte_count % sizeof(T) == 0U && count != 0U && count <= std::vector<T>{}.max_size() ? copy_elements()
                                                                                                   : failure(Compute_failure::readback, "Output byte count cannot be represented as complete elements");
    }

    struct Footprint {
        NSUInteger row_bytes;
        NSUInteger required_bytes;
        NSUInteger block_bytes;
        NSUInteger channels;
        MTLDataType component;
    };

    template <typename T>
    static constexpr auto pixel_matches(std::type_identity<T>, Footprint layout) -> bool {
        constexpr auto component = scalar_type<T>();
        return component != MTLDataTypeNone && layout.component == component && layout.channels == 1 && layout.block_bytes == sizeof(T);
    }

    template <typename T, std::size_t N>
    static constexpr auto pixel_matches(std::type_identity<std::array<T, N>>, Footprint layout) -> bool {
        constexpr auto component = scalar_type<T>();
        return component != MTLDataTypeNone && layout.component == component && layout.channels == N && layout.block_bytes == sizeof(std::array<T, N>);
    }

    explicit Compute_harness(std::shared_ptr<State> state) noexcept
        : state_{std::move(state)} {}

    auto footprint(MTLSize extent, MTLPixelFormat format, NSUInteger pitch = 0) const -> std::optional<Footprint>;

    std::shared_ptr<State> state_;
};

auto select_device() -> std::expected<id<MTLDevice>, Compute_error>;

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error>;

}
