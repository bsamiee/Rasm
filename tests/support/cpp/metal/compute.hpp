#pragma once

#if !__has_feature(objc_arc)
#error "Metal test support requires Objective-C ARC"
#endif

#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <chrono>
#include <compare>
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
#include <stop_token>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "metal/buffer.hpp"

namespace test::metal {

// --- [VALUES] --------------------------------------------------------------------------

template <typename Scalar>
inline constexpr auto scalar_type = [] consteval {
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
}();

// --- [TYPES] ---------------------------------------------------------------------------

template <typename T>
concept Readback = std::is_trivially_copyable_v<T> && std::default_initializable<T> && std::same_as<T, std::remove_cv_t<T>> && (!std::same_as<T, bool>) && (!std::is_array_v<T>);

template <typename... Arms>
struct Overloaded : Arms... {
    using Arms::operator()...;
};

enum class Compute_failure : std::uint8_t { device, queue, library, function, pipeline, buffer, texture, grid, binding, command, timestamp, readback, feature, cancelled };

struct Compute_error {
    Compute_failure kind;
    std::string detail;
};

// --- [DISPATCHES]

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
    NSUInteger bytes_per_image{};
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

struct Stitched_graph {
    std::string function_name{};
    std::vector<std::string> steps{};
    std::string next_step{"next_step"};

    auto operator<=>(const Stitched_graph&) const = default;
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
    id<MTLDepthStencilState> _Nullable depth_stencil_state{};
};

struct Render_pass {
    std::string label{};
    std::vector<Render_attachment> colors{};
    std::vector<Render_draw> draws{};
    std::optional<Depth_attachment> depth{};
};

// --- [COMMANDS]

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

template <typename Command>
concept Blit = std::same_as<Command, Fill> || std::same_as<Command, Copy>;

struct Compiled_command : std::variant<Kernel, Fill, Copy, Compiled_render> {
    using variant::variant;

    auto stages() const -> MTLStages;
    auto label() const [[clang::lifetimebound]] -> std::string_view;
};

struct Step : std::variant<Dispatch, Fill, Copy, Render_pass> {
    using variant::variant;
};

// --- [COMMITS]

enum class Commit_mode : std::uint8_t { unmeasured, pass_timestamps, stage_timestamps_precise };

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

class Residency_scope {
public:
    auto metrics() const noexcept -> Residency_metrics { return metrics_; }

private:
    friend class Compute_harness;

    struct Membership {
        id<MTL4CommandQueue> _Nonnull queue;
        id<MTLResidencySet> _Nonnull set;
        NSArray<id<MTLAllocation>>* _Nonnull allocations;

        Membership(id<MTL4CommandQueue> _Nonnull owner, id<MTLResidencySet> _Nonnull resources, NSArray<id<MTLAllocation>>* _Nonnull members) noexcept
            : queue{owner}, set{resources}, allocations{members} {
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
    auto wait(std::stop_token stop = {}) const -> std::expected<Commit_timing, Compute_error>;

private:
    friend class Compute_harness;
    struct Report;

    Gpu_commit(std::shared_ptr<Report> report, double encode_ns, std::function<std::chrono::steady_clock::time_point()> clock) noexcept
        : report_{std::move(report)}, encode_ns_{encode_ns}, clock_{std::move(clock)} {}

    std::shared_ptr<Report> report_;
    double encode_ns_;
    std::function<std::chrono::steady_clock::time_point()> clock_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::input_range Items, typename Decode, typename Outcome = std::remove_cvref_t<std::invoke_result_t<Decode&, std::ranges::range_reference_t<Items>>>>
auto collected(Items&& items, Decode decode) -> std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type> {
    std::vector<typename Outcome::value_type> values;
    constexpr Overloaded reserve{
        [](auto& target, std::ranges::sized_range auto& source) static { target.reserve(static_cast<std::size_t>(std::ranges::size(source))); }, [](auto&, auto&) static noexcept {}
    };
    auto&& source = std::forward<Items>(items);
    reserve(values, source);
    auto at = std::ranges::begin(source);
    const auto end = std::ranges::end(source);
    std::optional<std::expected<void, typename Outcome::error_type>> result;
    const auto append = [&values](auto&& value) { values.emplace_back(std::forward<decltype(value)>(value)); };
    while (at != end && result.emplace(std::invoke(decode, *at).transform(append))) {
        ++at;
    }
    return std::move(result).value_or(std::expected<void, typename Outcome::error_type>{}).transform([&values] { return std::move(values); });
}

template <std::ranges::input_range Outcomes>
auto collected(Outcomes&& outcomes) {
    return collected(std::forward<Outcomes>(outcomes), std::identity{});
}

auto ns_string(std::string_view text) -> NSString* _Nonnull;

auto failure(Compute_failure kind, std::string_view detail, NSError* _Nullable error = nil) -> std::unexpected<Compute_error>;

auto require(bool holds, Compute_failure kind, std::string_view detail, NSError* _Nullable error = nil) -> std::expected<void, Compute_error>;

template <typename Handle>
auto present(Handle value, Compute_failure kind, std::string_view detail, NSError* _Nullable error = nil) -> std::expected<Handle, Compute_error> {
    return value != nil ? std::expected<Handle, Compute_error>{value} : failure(kind, detail, error);
}

auto default_device() -> std::expected<id<MTLDevice>, Compute_error>;

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error>;

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Dispatch& dispatch) -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error>;

auto pipeline_descriptor(id<MTLLibrary> _Nonnull library, const Render_draw& draw, std::span<const MTLPixelFormat> color_formats) -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error>;

auto compile_pipeline(id<MTL4Compiler> _Nonnull compiler, MTL4ComputePipelineDescriptor* _Nonnull descriptor, MTL4CompilerTaskOptions* _Nullable options = nil)
    -> std::expected<id<MTLComputePipelineState>, Compute_error>;

auto compile_pipeline(id<MTL4Compiler> _Nonnull compiler, MTL4RenderPipelineDescriptor* _Nonnull descriptor, MTL4CompilerTaskOptions* _Nullable options = nil)
    -> std::expected<id<MTLRenderPipelineState>, Compute_error>;

auto companion_library() -> std::filesystem::path;

class Compute_harness {
public:
    static auto open(const std::filesystem::path& library_path = companion_library(), id<MTLDevice> _Nullable owner = nil) -> std::expected<Compute_harness, Compute_error>;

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
    auto residency_scope(std::span<const std::vector<Compiled_command>> frames) const -> std::expected<Residency_scope, Compute_error>;

    // --- [SUBMISSION]

    auto compile(std::span<const Step> steps) const -> std::expected<std::vector<Compiled_command>, Compute_error>;
    auto commit(std::span<const Compiled_command> commands,
        const Residency_scope& residency,
        Commit_mode mode = Commit_mode::unmeasured,
        const std::function<std::chrono::steady_clock::time_point()>& clock = std::chrono::steady_clock::now) const -> std::expected<Gpu_commit, Compute_error>;
    auto commit(std::span<const Compiled_command> cycle,
        std::size_t start,
        std::size_t count,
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
        const auto type = texture.textureType;
        return type == (slice ? MTLTextureType2DArray : MTLTextureType2D) ? read_texture<T>(texture, MTLRegionMake2D(0U, 0U, texture.width, texture.height), 0U, slice)
                                                                          : failure(Compute_failure::readback, "Expected a 2D texture or an explicit in-range slice of a 2D array texture");
    }

    template <Readback T>
    auto read_texture(id<MTLTexture> _Nullable texture, MTLRegion region, NSUInteger level, std::optional<NSUInteger> slice = {}) const -> std::expected<std::vector<T>, Compute_error> {
        @autoreleasepool {
            return texture_readback(texture, region, level, slice).and_then([](const Texture_readback& source) -> std::expected<std::vector<T>, Compute_error> {
                return std::same_as<T, std::byte> || pixel_matches(std::type_identity<T>{}, source)
                           ? readback<T>(source.required_bytes, [&source](std::span<std::byte> destination) { source.copy_to(destination); })
                           : failure(Compute_failure::readback, "Texture format or dimensions do not match the requested element layout");
            });
        }
    }

private:
    friend class Pipeline_inspector;
    struct State;

    auto descriptor(const Kernel& kernel) const -> std::expected<MTL4ComputePipelineDescriptor*, Compute_error>;

    auto descriptor(const Compiled_draw& draw) const -> std::expected<MTL4RenderPipelineDescriptor*, Compute_error>;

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

    struct Texture_readback {
        id<MTLTexture> _Nonnull texture;
        MTLRegion region;
        NSUInteger level;
        NSUInteger slice;
        NSUInteger row_bytes;
        NSUInteger image_stride;
        NSUInteger required_bytes;
        NSUInteger block_bytes;
        NSUInteger channels;
        MTLDataType component;

        auto copy_to(std::span<std::byte> destination) const -> void;
    };

    template <typename T>
    static constexpr auto pixel_matches(std::type_identity<T>, const Texture_readback& layout) -> bool {
        constexpr auto component = scalar_type<T>;
        return component != MTLDataTypeNone && layout.component == component && layout.channels == 1 && layout.block_bytes == sizeof(T);
    }

    template <typename T, std::size_t N>
    static constexpr auto pixel_matches(std::type_identity<std::array<T, N>>, const Texture_readback& layout) -> bool {
        constexpr auto component = scalar_type<T>;
        return component != MTLDataTypeNone && layout.component == component && layout.channels == N && layout.block_bytes == sizeof(std::array<T, N>);
    }

    explicit Compute_harness(std::shared_ptr<State> state) noexcept
        : state_{std::move(state)} {}

    auto texture_readback(id<MTLTexture> _Nullable texture, MTLRegion region, NSUInteger level, std::optional<NSUInteger> slice) const -> std::expected<Texture_readback, Compute_error>;

    std::shared_ptr<State> state_;
};

}
