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

enum class Gpu_feature : std::uint8_t {
    quad_permute,
    quad_ballot,
    quad_reduction,
    simd_permute,
    simd_reduction,
    simd_matrix,
};

enum class Commit_mode : std::uint8_t {
    unmeasured,
    pass_timestamps,
    stage_timestamps_precise,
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
    MTLSize grid;
    std::vector<Buffer_binding> buffers{};
    std::vector<Texture_binding> textures{};
    std::optional<MTLSize> threadgroup{};
    std::vector<Threadgroup_memory> threadgroup_memory{};
    std::vector<id<MTLAllocation>> indirect_resources{};
    std::vector<Function_constant> constants{};
    std::optional<Stitched_graph> stitched{};
    std::optional<MTLSize> threadgroups{};
    std::string pass_label{};
};

struct Render_attachment {
    id<MTLTexture> _Nonnull texture;
    MTLClearColor clear{0.0, 0.0, 0.0, 0.0};
    MTLLoadAction load{MTLLoadActionClear};
    MTLStoreAction store{MTLStoreActionStore};
};

struct Render_draw {
    std::string vertex_entry;
    std::string fragment_entry;
    std::vector<Buffer_binding> vertex_buffers{};
    std::vector<Buffer_binding> fragment_buffers{};
    std::vector<Texture_binding> fragment_textures{};
    std::vector<MTLColorWriteMask> write_masks{};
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
    MTLSize grid;
    MTLSize group;
    std::vector<Buffer_binding> buffers;
    std::vector<Texture_binding> textures;
    std::vector<Threadgroup_memory> threadgroup_memory{};
    std::vector<id<MTLAllocation>> indirect_resources{};
    std::optional<MTLSize> threadgroups{};
    std::string entry{};
    std::string pass_label{};
    std::optional<Stitched_graph> stitched{};
    std::vector<Function_constant> constants{};
};

struct Compiled_draw {
    id<MTLRenderPipelineState> _Nonnull pipeline;
    std::vector<Buffer_binding> vertex_buffers;
    std::vector<Buffer_binding> fragment_buffers;
    std::vector<Texture_binding> fragment_textures;
    std::vector<MTLPixelFormat> color_formats;
    std::vector<MTLColorWriteMask> write_masks;
    std::string vertex_entry;
    std::string fragment_entry;
    MTLPrimitiveType primitive;
    NSUInteger vertex_count;
    NSUInteger instance_count;
    NSUInteger base_instance;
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
    std::vector<Pass_timing> passes{};
    std::vector<Pass_timing> stages{};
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

struct Sample_buffer_reading {
    double gpu_ns;
    std::optional<std::uint64_t> total_cycles{};
    std::optional<std::uint64_t> vertex_cycles{};
    std::optional<std::uint64_t> fragment_cycles{};
    std::optional<std::uint64_t> render_target_cycles{};
    std::optional<std::uint64_t> compute_invocations{};
    std::optional<std::uint64_t> vertex_invocations{};
    std::optional<std::uint64_t> fragment_invocations{};
    std::optional<std::uint64_t> fragments_passed{};
};

struct Residency_metrics {
    double residency_ns;
    NSUInteger residency_bytes;
    NSUInteger allocation_count;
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

template <std::ranges::sized_range Outcomes, typename Outcome = std::ranges::range_value_t<Outcomes>>
auto collected(Outcomes outcomes) -> std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type> {
    std::vector<typename Outcome::value_type> values;
    values.reserve(std::ranges::size(outcomes));
    std::optional<typename Outcome::error_type> error;
    const bool accepted =
        std::ranges::all_of(outcomes, [&](Outcome outcome) { return outcome ? (values.emplace_back(*std::move(outcome)), true) : (error.emplace(std::move(outcome).error()), false); });
    return accepted ? std::expected<std::vector<typename Outcome::value_type>, typename Outcome::error_type>{std::move(values)} : std::unexpected{*std::move(error)};
}

// --- [SERVICES] ------------------------------------------------------------------------

class Residency_scope {
public:
    Residency_scope() noexcept = default;

    Residency_scope(id<MTL4CommandQueue> _Nonnull queue, id<MTLResidencySet> _Nonnull set, Residency_metrics metrics) noexcept
        : queue_{queue}, set_{set}, metrics_{metrics} {}

    Residency_scope(const Residency_scope&) = delete;
    auto operator=(const Residency_scope&) -> Residency_scope& = delete;

    Residency_scope(Residency_scope&& other) noexcept
        : queue_{std::exchange(other.queue_, nil)}, set_{std::exchange(other.set_, nil)}, metrics_{other.metrics_} {}

    auto operator=(Residency_scope&& other) noexcept -> Residency_scope& {
        const id<MTL4CommandQueue> _Nullable next_queue = std::exchange(other.queue_, nil);
        const id<MTLResidencySet> _Nullable next_set = std::exchange(other.set_, nil);
        const Residency_metrics next_metrics = other.metrics_;
        release();
        queue_ = next_queue;
        set_ = next_set;
        metrics_ = next_metrics;
        return *this;
    }

    ~Residency_scope() { release(); }

    auto metrics() const noexcept -> Residency_metrics { return metrics_; }

private:
    auto release() noexcept -> void {
        std::ranges::for_each(queue_ != nil && set_ != nil ? std::optional{set_} : std::nullopt, [this](id<MTLResidencySet> _Nonnull active) noexcept {
            [queue_ removeResidencySet:active];
            [active endResidency];
        });
        queue_ = nil;
        set_ = nil;
    }

    id<MTL4CommandQueue> _Nullable queue_{nil};
    id<MTLResidencySet> _Nullable set_{nil};
    Residency_metrics metrics_{};
};

class Gpu_commit {
public:
    struct Report;

    explicit Gpu_commit(std::shared_ptr<Report> report, double encode_ns = 0.0) noexcept
        : report_{std::move(report)}, encode_ns_{encode_ns} {}

    auto wait() const -> std::expected<Gpu_interval, Compute_error>;
    auto wait_timed(const std::function<std::chrono::steady_clock::time_point()>& clock) const -> std::expected<Commit_timing, Compute_error>;

private:
    std::shared_ptr<Report> report_;
    double encode_ns_{};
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
    auto heap_buffer(id<MTLHeap> _Nonnull backing, NSUInteger length) const -> std::expected<id<MTLBuffer>, Compute_error>;
    auto heap_texture(id<MTLHeap> _Nonnull backing, MTLSize extent, MTLPixelFormat format, MTLTextureUsage usage) const -> std::expected<id<MTLTexture>, Compute_error>;
    auto residency_scope(std::span<const id<MTLAllocation>> allocations, const std::function<std::chrono::steady_clock::time_point()>& clock) const -> std::expected<Residency_scope, Compute_error>;

    // --- [SUBMISSION]

    auto compile(std::span<const std::variant<Dispatch, Fill, Copy>> steps) const -> std::expected<std::vector<std::variant<Kernel, Fill, Copy>>, Compute_error>;
    auto compile_graph(std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps) const -> std::expected<std::vector<std::variant<Kernel, Fill, Copy, Compiled_render>>, Compute_error>;
    auto commit(std::span<const std::variant<Kernel, Fill, Copy>> commands) const -> std::expected<Gpu_commit, Compute_error>;
    auto commit_graph(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands,
        Commit_mode mode = Commit_mode::unmeasured,
        const std::optional<std::function<std::chrono::steady_clock::time_point()>>& clock = std::nullopt) const -> std::expected<Gpu_commit, Compute_error>;
    auto run(std::span<const std::variant<Dispatch, Fill, Copy>> steps) const -> std::expected<Gpu_interval, Compute_error>;
    auto run_graph(std::span<const std::variant<Dispatch, Fill, Copy, Render_pass>> steps,
        Commit_mode mode = Commit_mode::unmeasured,
        const std::optional<std::function<std::chrono::steady_clock::time_point()>>& clock = std::nullopt) const -> std::expected<Commit_timing, Compute_error>;
    auto dispatch(std::string_view entry, MTLSize grid, std::span<const Buffer_binding> bindings, std::optional<MTLSize> threadgroup = {}, std::span<const Texture_binding> textures = {}) const
        -> std::expected<void, Compute_error>;
    auto sample_counter_pass(std::span<const std::variant<Kernel, Fill, Copy, Compiled_render>> commands) const -> std::expected<Sample_buffer_reading, Compute_error>;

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

auto query_counter_capabilities(id<MTLDevice> _Nonnull device) -> Counter_capabilities;

}
