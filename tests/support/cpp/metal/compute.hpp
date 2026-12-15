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

namespace rasm::test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Gpu_feature : std::uint8_t { quad_permute, quad_ballot, quad_reduction, simd_permute, simd_reduction, simd_matrix };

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
    NSUInteger index{};
    NSUInteger length{};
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

struct Dispatch {
    std::string entry;
    MTLSize grid{};
    std::vector<Buffer_binding> buffers{};
    std::vector<Texture_binding> textures{};
    std::optional<MTLSize> threadgroup{};
    std::vector<Threadgroup_memory> threadgroup_memory{};
    std::vector<id<MTLAllocation>> indirect_resources{};
    std::vector<Function_constant> constants{};
    std::optional<Stitched_graph> stitched{};
    std::optional<MTLSize> threadgroups{};
    std::string pass_label{};

    auto over(MTLSize extent, std::span<const Texture_binding> leading_textures, std::span<const Buffer_binding> leading_buffers = {}) const -> Dispatch {
        return Dispatch{
            .entry = entry,
            .grid = extent,
            .buffers = std::views::concat(leading_buffers, buffers) | std::ranges::to<std::vector>(),
            .textures = std::views::concat(leading_textures, textures) | std::ranges::to<std::vector>(),
            .threadgroup = threadgroup,
            .threadgroup_memory = threadgroup_memory,
            .indirect_resources = indirect_resources,
            .constants = constants,
            .stitched = stitched,
            .threadgroups = threadgroups,
            .pass_label = pass_label
        };
    }
};

struct Render_attachment {
    id<MTLTexture> _Nonnull texture;
    MTLClearColor clear{};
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
    NSUInteger base_instance{0U};
};

struct Render_pass {
    std::string label{};
    std::vector<Render_attachment> colors{};
    std::vector<Render_draw> draws{};
};

struct Kernel {
    id<MTLComputePipelineState> _Nonnull pipeline;
    MTLSize group{};
    Dispatch dispatch;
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
};

struct Fill {
    id<MTLBuffer> _Nonnull buffer;
    std::uint8_t value{};
};

struct Copy {
    id<MTLBuffer> _Nonnull source;
    id<MTLBuffer> _Nonnull destination;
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

struct Counter_capabilities {
    bool has_timestamp;
    bool has_stage_utilization;
    bool has_statistic;
    bool at_stage_boundary;
    bool at_draw_boundary;
    bool at_dispatch_boundary;
    bool at_tile_dispatch_boundary;
    bool at_blit_boundary;
};

struct Residency_metrics {
    double residency_ns;
    NSUInteger residency_bytes;
    NSUInteger resource_bytes;
    NSUInteger allocation_count;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Compute_failure : std::uint8_t { device, queue, library, function, pipeline, buffer, texture, grid, binding, command, readback, feature };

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
    constexpr std::array scalars{
        std::pair{std::same_as<Scalar, bool>, MTLDataTypeBool},
        std::pair{std::same_as<Scalar, std::int8_t>, MTLDataTypeChar},
        std::pair{std::same_as<Scalar, std::uint8_t>, MTLDataTypeUChar},
        std::pair{std::same_as<Scalar, std::int16_t>, MTLDataTypeShort},
        std::pair{std::same_as<Scalar, std::uint16_t>, MTLDataTypeUShort},
        std::pair{std::same_as<Scalar, std::int32_t>, MTLDataTypeInt},
        std::pair{std::same_as<Scalar, std::uint32_t>, MTLDataTypeUInt},
        std::pair{std::same_as<Scalar, _Float16>, MTLDataTypeHalf},
        std::pair{std::same_as<Scalar, float>, MTLDataTypeFloat}
    };
    const auto match = std::ranges::find(scalars, true, [](const auto& entry) { return entry.first; });
    return match != scalars.end() ? match->second : MTLDataTypeNone;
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

auto allocations(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) -> std::vector<id<MTLAllocation>>;

// --- [SERVICES] ------------------------------------------------------------------------

class Residency_scope {
public:
    Residency_scope(id<MTL4CommandQueue> _Nonnull queue, id<MTLResidencySet> _Nonnull set, Residency_metrics metrics) noexcept
        : queue_{queue}, set_{set}, metrics_{metrics} {}

    Residency_scope(const Residency_scope&) = delete;

    Residency_scope(Residency_scope&& other) noexcept
        : queue_{std::exchange(other.queue_, nil)}, set_{std::exchange(other.set_, nil)}, metrics_{other.metrics_} {}

    auto operator=(const Residency_scope&) -> Residency_scope& = delete;

    auto operator=(Residency_scope&& other) noexcept -> Residency_scope& {
        Residency_scope taken{std::move(other)};
        std::swap(queue_, taken.queue_);
        std::swap(set_, taken.set_);
        std::swap(metrics_, taken.metrics_);
        return *this;
    }

    ~Residency_scope() {
        [queue_ removeResidencySet:static_cast<id<MTLResidencySet> _Nonnull>(set_)];
        [set_ endResidency];
    }

    auto metrics() const noexcept -> Residency_metrics { return metrics_; }

    auto serves(id<MTL4CommandQueue> _Nonnull queue) const noexcept -> bool { return queue_ == queue; }

private:
    id<MTL4CommandQueue> _Nullable queue_;
    id<MTLResidencySet> _Nullable set_;
    Residency_metrics metrics_;
};

class Gpu_commit {
public:
    struct Report;

    Gpu_commit(std::shared_ptr<Report> report, double encode_ns, std::function<std::chrono::steady_clock::time_point()> clock) noexcept
        : report_{std::move(report)}, encode_ns_{encode_ns}, clock_{std::move(clock)} {}

    auto wait() const -> std::expected<Commit_timing, Compute_error>;

private:
    std::shared_ptr<Report> report_;
    double encode_ns_;
    std::function<std::chrono::steady_clock::time_point()> clock_;
};

class Compute_harness {
public:
    // --- [LIFECYCLE]

    static auto open(const std::filesystem::path& library_path) -> std::expected<Compute_harness, Compute_error>;

    auto device() const noexcept -> id<MTLDevice> _Nonnull;
    auto library() const noexcept -> id<MTLLibrary> _Nonnull;
    auto queue() const noexcept -> id<MTL4CommandQueue> _Nonnull;
    auto library_path() const noexcept -> const std::filesystem::path&;

    // --- [RESOURCES]

    auto buffer(std::span<const std::byte> bytes) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto buffer(NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto texture(MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial = {}, NSUInteger bytes_per_row = 0) const
        -> std::expected<id<MTLTexture>, Compute_error>;
    auto texture_array(MTLSize extent, NSUInteger slices, MTLPixelFormat format, MTLTextureUsage usage, std::span<const std::byte> initial = {}) const -> std::expected<id<MTLTexture>, Compute_error>;
    auto memoryless_texture(MTLSize extent, MTLPixelFormat format) const -> std::expected<id<MTLTexture>, Compute_error>;
    auto heap(NSUInteger size, MTLStorageMode storage = MTLStorageModeShared) const -> std::expected<id<MTLHeap>, Compute_error>;
    auto residency_scope(std::span<const id<MTLAllocation>> allocations, const std::function<std::chrono::steady_clock::time_point()>& clock = std::chrono::steady_clock::now) const
        -> std::expected<Residency_scope, Compute_error>;

    // --- [SUBMISSION]

    auto compile(std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps) const -> std::expected<std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>, Compute_error>;
    auto commit(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands,
        const Residency_scope& residency,
        Commit_mode mode = Commit_mode::unmeasured,
        const std::function<std::chrono::steady_clock::time_point()>& clock = std::chrono::steady_clock::now) const -> std::expected<Gpu_commit, Compute_error>;
    auto run(std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps,
        Commit_mode mode = Commit_mode::unmeasured,
        const std::function<std::chrono::steady_clock::time_point()>& clock = std::chrono::steady_clock::now) const -> std::expected<Commit_timing, Compute_error>;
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
    auto read_texture(id<MTLTexture> _Nullable texture) const -> std::expected<std::vector<T>, Compute_error> {
        const auto layout = footprint(MTLSizeMake(texture.width, texture.height, 1), texture.pixelFormat);
        const bool valid = texture != nil && texture.device == device() && texture.storageMode == MTLStorageModeShared && texture.textureType == MTLTextureType2D && !texture.framebufferOnly && layout
                           && (std::same_as<T, std::byte> || pixel_matches(std::type_identity<T>{}, *layout));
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

auto supporting(id<MTLDevice> _Nonnull device, std::span<const Gpu_feature> features) -> std::expected<void, Compute_error>;

auto supporting(id<MTLDevice> _Nonnull device, std::string_view capability, bool holds) -> std::expected<void, Compute_error>;

auto query_counter_capabilities(id<MTLDevice> _Nonnull device) -> Counter_capabilities;

auto heap_buffer(id<MTLHeap> _Nonnull backing, NSUInteger length) -> std::expected<id<MTLBuffer>, Compute_error>;

auto heap_texture(id<MTLHeap> _Nonnull backing, MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage) -> std::expected<id<MTLTexture>, Compute_error>;

}
