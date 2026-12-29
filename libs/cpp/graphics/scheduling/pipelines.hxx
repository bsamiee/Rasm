#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <array>
#include <bitset>
#include <chrono>
#include <concepts>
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

    auto dispatched() const -> id<MTLComputePipelineState> _Nullable {
        return state_.visit<id<MTLComputePipelineState> _Nullable>(
            data::outcomes::Overloaded{[](id<MTLComputePipelineState> pipeline) static { return pipeline; }, [](const Raster_state&) static { return nil; }});
    }

    auto raster() const [[clang::lifetimebound]] -> std::optional<const Raster_state&> {
        return state_.visit<std::optional<const Raster_state&>>(data::outcomes::Overloaded{
            [](const Raster_state& drawn [[clang::lifetimebound]]) static -> const Raster_state& { return drawn; }, [](id<MTLComputePipelineState>) static { return std::nullopt; }
        });
    }

    auto built() const -> std::optional<std::chrono::duration<double>> { return built_; }

    auto timing(std::uint64_t workload) const -> std::shared_ptr<Timing> { return timings_->timing(workload); }

    auto slots(std::size_t stage) const -> const Slots& { return slots_[stage]; }

private:
    Pipeline_state state_;
    std::optional<std::chrono::duration<double>> built_;
    std::array<Slots, scheduling_stage_object + 1U> slots_;
    std::shared_ptr<Timings> timings_{std::make_shared<Timings>()};
};

class Pipelines {
public:
    static auto open(id<MTLDevice> device, const Opening& opening) -> std::expected<std::unique_ptr<Pipelines>, Failure>;

    auto add(id<MTLLibrary> library) -> std::expected<void, Failure>;
    auto library(const std::string& name) const -> id<MTLLibrary> _Nullable;
    auto known(const Kernel& kernel) const -> std::optional<const Pipeline&>;
    auto find(const Kernel& kernel) -> std::expected<std::reference_wrapper<const Pipeline>, Failure>;
    auto begin(std::span<const Kernel> kernels) -> void;
    auto ready(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled = {}) -> std::expected<void, Failure>;
    auto prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled = {}) -> std::expected<void, Failure>;
    auto save() -> void;

private:
    struct Archive {
        id<MTL4Archive> stored;
        std::optional<std::filesystem::path> owned;
    };

    struct Compilation;

    Pipelines(id<MTL4Compiler> compiler, const Opening& opening, std::vector<Archive> archives);

    auto holder(const Kernel& kernel, const std::string& name) const -> std::expected<id<MTLLibrary>, Failure>;
    auto function(const Kernel& kernel, const Function& wanted, NSString* _Nullable specialized = nil) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto stitched(const Kernel& kernel, const Chain& chain) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto built(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled, std::predicate<const Compilation&, const Kernel&> auto enough) -> std::expected<void, Failure>;
    auto describe_earlier(const Kernel& kernel, const Raster& raster) const -> std::expected<MTLRenderPipelineDescriptor*, Failure>;
    auto describe_raster(const Kernel& kernel, const Raster& raster, MTL4FunctionDescriptor* fragment, MTL4StaticLinkingDescriptor* _Nullable linking) const
        -> std::expected<MTL4PipelineDescriptor*, Failure>;
    auto describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4PipelineDescriptor*, Failure>;
    auto archived(const Kernel& kernel, MTL4PipelineDescriptor* descriptor) -> std::optional<Pipeline_state>;
    auto store_archive() const -> std::expected<void, Failure>;
    auto store_script() const -> std::expected<void, Failure>;

    id<MTL4Compiler> compiler_;
    std::filesystem::path folder_;
    std::filesystem::path shipped_;
    std::filesystem::path script_;
    std::vector<Archive> archives_;
    std::optional<std::uint64_t> layout_;
    std::vector<id<MTLLibrary>> libraries_{};
    std::shared_ptr<Compilation> compilation_;
    std::set<std::filesystem::path> read_archives_{};
    mutable std::mutex lock_{};
    std::mutex saving_{};
    std::chrono::steady_clock::time_point (*now_)() noexcept {std::chrono::steady_clock::now};
};

}

#pragma clang assume_nonnull end
