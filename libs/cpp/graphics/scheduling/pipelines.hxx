#pragma once

#include <array>
#include <bitset>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <span>
#include <string>
#include <variant>
#include <vector>

#import <Foundation/NSData.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#import <objc/objc.h>

#include "data/outcomes/overloaded.hxx"

#include "errors.hxx"
#include "pace.hxx"
#include "queue.h"
#include "queue.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto buffer_slots = 31UZ;
inline constexpr auto texture_slots = 128UZ;

// --- [TYPES] ---------------------------------------------------------------------------

struct Slots {
    std::bitset<buffer_slots> buffers{};
    std::bitset<texture_slots> textures{};
    std::bitset<buffer_slots> written_buffers{};
    std::bitset<texture_slots> written_textures{};
    bool scratch{};
};

struct Raster_state {
    id<MTLRenderPipelineState> pipeline;
    id<MTLDepthStencilState> depth;
    MTLRenderPipelineReflection* _Nullable reflection{};
};

struct Pipeline_state : std::variant<id<MTLComputePipelineState>, Raster_state> {
    using variant::variant;
};

class Pipeline {
public:
    explicit Pipeline(Pipeline_state compiled, std::optional<std::chrono::duration<double>> built = {});

    auto dispatched() const -> std::expected<id<MTLComputePipelineState>, Failure> {
        const auto compute = state_.visit<id<MTLComputePipelineState> _Nullable>(
            data::outcomes::Overloaded{[](id<MTLComputePipelineState> state) static { return state; }, [](const Raster_state&) static { return nil; }});
        return required<id<MTLComputePipelineState>>(compute, "a draw has no compute pipeline", Cause::invalid);
    }

    auto raster() const [[clang::lifetimebound]] -> std::optional<const Raster_state&> { return data::outcomes::alternative<Raster_state>(state_); }

    auto built() const -> Built;

    auto timing(std::uint64_t workload) const -> std::shared_ptr<Timing> { return timings_.timing(workload); }

    auto slots(std::size_t stage) const -> const Slots& { return slots_[stage]; }

private:
    Pipeline_state state_;
    std::optional<std::chrono::duration<double>> built_;
    std::array<Slots, scheduling_stage_object + 1U> slots_;
    mutable Timings timings_{};
};

class Pipelines {
public:
    static auto open(id<MTLDevice> device, const Opening& opening) -> std::expected<std::unique_ptr<Pipelines>, Failure>;

    auto add(id<MTLLibrary> library) -> std::expected<void, Failure>;
    auto library(const std::string& name) const -> id<MTLLibrary> _Nullable;
    auto known(const Kernel& kernel) const -> std::optional<const Pipeline&>;
    auto begin(std::span<const Kernel> kernels) -> void;
    auto ready(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled = {}, bool preparing = false) -> std::expected<void, Failure>;
    auto save() -> void;
    ~Pipelines() noexcept;

private:
    struct Archive {
        id<MTL4Archive> stored;
        std::optional<std::filesystem::path> owned;
    };

    struct Compilation;

    Pipelines(id<MTLDevice> device, const Opening& opening, MTL4PipelineDataSetSerializerConfiguration capture);

    auto open_compiler() -> std::expected<void, Failure>;
    auto holder(const Kernel& kernel, const std::string& name) const -> std::expected<id<MTLLibrary>, Failure>;
    auto function(const Kernel& kernel, const Function& wanted, NSString* _Nullable specialized = nil) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto stitched(const Kernel& kernel, const Chain& chain) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto describe_earlier(const Kernel& kernel, const Raster& raster) const -> std::expected<MTLRenderPipelineDescriptor*, Failure>;
    auto describe_raster(const Kernel& kernel, const Raster& raster, MTL4FunctionDescriptor* fragment, MTL4StaticLinkingDescriptor* _Nullable linking) const
        -> std::expected<MTL4PipelineDescriptor*, Failure>;
    auto describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4PipelineDescriptor*, Failure>;
    auto archived(const Kernel& kernel, MTL4PipelineDescriptor* descriptor) -> std::optional<Pipeline_state>;
    auto flush() -> std::expected<void, Failure>;
    auto publish_archive() -> std::expected<void, Failure>;
    auto publish_script() -> std::expected<void, Failure>;

    id<MTLDevice> device_;
    id<MTL4Compiler> _Nullable compiler_{};
    MTLShaderValidation validation_;
    std::filesystem::path folder_;
    std::set<std::filesystem::path> shipped_{};
    std::filesystem::path script_;
    std::vector<Archive> archives_{};
    std::optional<std::uint64_t> layout_;
    std::vector<id<MTLLibrary>> libraries_{};
    std::shared_ptr<Compilation> compilation_;
    std::set<std::filesystem::path> read_archives_{};
    std::optional<std::filesystem::path> pending_archive_{};
    NSData* _Nullable pending_script_{};
    mutable std::mutex lock_{};
    dispatch_queue_t recording_{dispatch_queue_create(nullptr, DISPATCH_QUEUE_SERIAL)};
    std::chrono::steady_clock::time_point (*now_)() noexcept {std::chrono::steady_clock::now};
};

}

#pragma clang assume_nonnull end
