#pragma once

#import <Metal/Metal.h>
#include <objc/objc.h>

#include <bitset>
#include <chrono>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <span>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "outcome.hpp"
#include "plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto buffer_slots = 31UZ;
inline constexpr auto texture_slots = 128UZ;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DESCRIPTORS]

struct Constant {
    std::uint32_t index{};
    std::uint32_t value{};
    MTLDataType type{MTLDataTypeUInt};

    auto operator<=>(const Constant&) const = default;
};

struct Function {
    std::string name;
    std::vector<Constant> constants{};

    auto operator<=>(const Function&) const = default;

    auto specialized() const -> std::string;
};

struct Chain {
    std::string name;
    std::vector<Function> steps;
    std::string advance{};
    std::uint32_t inputs{2U};

    auto operator<=>(const Chain&) const = default;
};

struct Color_target {
    MTLPixelFormat format{};
    scheduling_blend blend{};
    bool written{true};

    auto operator<=>(const Color_target&) const = default;
};

struct Raster {
    std::string vertex;
    std::string object{};
    std::vector<Color_target> targets{};
    scheduling_primitive primitive{scheduling_primitive_triangle};
    scheduling_comparison comparison{scheduling_comparison_always};
    bool deepens{};

    auto operator<=>(const Raster&) const = default;
};

struct Kernel {
    std::string name;
    std::vector<Constant> constants{};
    std::vector<std::string> reachable{};
    std::optional<Chain> chain{};
    id<MTLLibrary> _Nullable library{};
    std::optional<std::uint32_t> omitted{};
    std::optional<Raster> raster{};

    auto operator<(const Kernel& other) const -> bool;
};

// --- [COMPILED_PIPELINES]

struct Cost {
    double work{};
    double seconds{};
    double rate{};
    double largest{};
    double proven{};

    auto known() const -> bool { return work > 0.0; }

    auto estimate(double size) const -> double;
    auto permits(double size, double budget) const -> bool;
    auto observed(double size, double elapsed) const -> Cost;
    auto scaled(double change, double size) const -> Cost;

private:
    auto fixed() const -> double;
};

class Timing {
public:
    Timing() = default;
    explicit Timing(const Cost& neighbor);

    auto read() const -> Cost {
        const std::unique_lock held{lock_};
        return cost_.known() ? cost_ : guess();
    }

    auto tried() const -> Cost {
        const std::unique_lock held{lock_};
        return trial_;
    }

    auto measured() const -> Cost {
        const std::unique_lock held{lock_};
        return cost_;
    }

    auto update(bool trial, std::invocable<Cost> auto learn) -> void {
        const std::unique_lock held{lock_};
        auto& learned = trial ? trial_ : cost_;
        learned = std::invoke(std::move(learn), learned);
    }

private:
    auto guess() const -> Cost;

    Cost cost_{};
    Cost trial_{};
    Cost neighbor_{};
    mutable std::mutex lock_{};
};

struct Raster_state {
    id<MTLRenderPipelineState> pipeline;
    id<MTLDepthStencilState> depth;
};

struct Pipeline_state : std::variant<id<MTLComputePipelineState>, Raster_state> {
    using variant::variant;
};

class Pipeline {
public:
    explicit Pipeline(Pipeline_state compiled, std::optional<std::chrono::duration<double>> built = {});

    auto state() const -> id<MTLComputePipelineState> { return std::get<id<MTLComputePipelineState>>(state_); }

    auto raster() const -> const Raster_state& { return std::get<Raster_state>(state_); }

    auto built() const -> std::optional<std::chrono::duration<double>> { return built_; }

    auto timing(std::uint64_t workload = 0U) const -> std::shared_ptr<Timing>;
    auto cost(std::uint64_t workload = 0U) const -> Cost;

    auto uses_buffer(std::size_t slot) const -> bool { return buffers_[slot]; }

    auto uses_texture(std::size_t slot) const -> bool { return textures_[slot]; }

    auto writes_buffer(std::size_t slot) const -> bool { return written_buffers_[slot]; }

    auto writes_texture(std::size_t slot) const -> bool { return written_textures_[slot]; }

    auto needs_scratch() const -> bool { return needs_scratch_; }

private:
    struct Workload {
        std::uint64_t key;
        std::shared_ptr<Timing> timing;
    };

    struct Workloads {
        std::mutex lock{};
        std::vector<Workload> recent{};

        auto begun() const -> std::shared_ptr<Timing>;
    };

    Pipeline_state state_;
    std::optional<std::chrono::duration<double>> built_;
    std::bitset<buffer_slots> written_buffers_{};
    std::bitset<texture_slots> written_textures_{};
    std::bitset<buffer_slots> buffers_{};
    std::bitset<texture_slots> textures_{};
    bool needs_scratch_{};
    std::shared_ptr<Workloads> workloads_{std::make_shared<Workloads>()};
};

class Pipelines {
public:
    static auto open(id<MTLDevice> device,
        std::filesystem::path archives = {},
        std::optional<std::uint64_t> layout = {},
        std::function<std::chrono::steady_clock::time_point()> now = std::chrono::steady_clock::now) -> std::expected<std::unique_ptr<Pipelines>, Failure>;

    auto device() const -> id<MTLDevice>;

    auto compiler() const -> id<MTL4Compiler> { return compiler_; }

    auto add(id<MTLLibrary> library) -> std::expected<void, Failure>;
    auto add(NSURL* location) -> std::expected<void, Failure>;
    auto add(std::span<const std::byte> library) -> std::expected<void, Failure>;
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
        std::filesystem::path path;
    };

    struct Compilation;

    Pipelines(id<MTL4Compiler> compiler, std::filesystem::path folder, std::vector<Archive> archives, std::optional<std::uint64_t> layout, std::function<std::chrono::steady_clock::time_point()> now);

    auto function(const Kernel& kernel, const Function& wanted, NSString* _Nullable specialized = nil) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto stitched(const Kernel& kernel, const Chain& chain) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto built(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled, std::predicate<const Compilation&, const Kernel&> auto enough) -> std::expected<void, Failure>;
    auto describe_raster(const Kernel& kernel, const Raster& raster, MTL4FunctionDescriptor* fragment, MTL4StaticLinkingDescriptor* _Nullable linking) const
        -> std::expected<MTL4PipelineDescriptor*, Failure>;
    auto describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4PipelineDescriptor*, Failure>;
    auto archived(const Kernel& kernel, MTL4PipelineDescriptor* descriptor) -> std::optional<Pipeline_state>;
    auto renew_archives() -> void;

    id<MTL4Compiler> compiler_;
    std::filesystem::path folder_;
    std::vector<Archive> archives_;
    std::optional<std::uint64_t> layout_;
    std::function<std::chrono::steady_clock::time_point()> now_;
    std::vector<id<MTLLibrary>> libraries_{};
    std::shared_ptr<Compilation> compilation_;
    std::set<std::filesystem::path> read_archives_{};
    std::filesystem::path staged_archive_{};
    mutable std::mutex lock_{};
    std::mutex saving_{};
};

}

#pragma clang assume_nonnull end
