#pragma once

#include <Metal/MTLDataType.h>
#include <objc/objc.h>

#include <bitset>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "graphics/scheduling/outcome.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr auto buffer_slots = 31UZ;
inline constexpr auto texture_slots = 128UZ;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DESCRIPTORS]

struct Constant {
    std::uint32_t index;
    std::uint32_t value;
    MTLDataType type{MTLDataTypeUInt};

    auto operator<=>(const Constant&) const = default;
};

struct Kernel {
    std::string name;
    std::vector<Constant> constants{};
    std::vector<std::string> reachable{};

    auto operator<=>(const Kernel&) const = default;
};

// --- [COMPILED_PIPELINES]

struct Cost {
    double measured{};
    double seconds{};
    double rate{};
    bool isolate{};

    auto estimate(double work) const -> double;
    auto same_size(double work) const -> bool;
    auto observed(double work, double elapsed) const -> Cost;
};

class Timing {
public:
    auto read() const -> Cost {
        const std::unique_lock held{lock_};
        return cost_;
    }

    auto update(std::invocable<Cost> auto learn) -> void {
        const std::unique_lock held{lock_};
        cost_ = std::invoke(std::move(learn), cost_);
    }

private:
    Cost cost_{};
    mutable std::mutex lock_{};
};

class Pipeline {
public:
    explicit Pipeline(id<MTLComputePipelineState> compiled);

    auto state() const -> id<MTLComputePipelineState> { return state_; }

    auto timing() const -> const std::shared_ptr<Timing>& { return timing_; }

    auto uses_buffer(std::size_t slot) const -> bool { return buffers_[slot]; }

    auto uses_texture(std::size_t slot) const -> bool { return textures_[slot]; }

    auto writes_buffer(std::size_t slot) const -> bool { return written_buffers_[slot]; }

    auto writes_texture(std::size_t slot) const -> bool { return written_textures_[slot]; }

    auto needs_scratch() const -> bool { return needs_scratch_; }

private:
    id<MTLComputePipelineState> state_;
    std::bitset<buffer_slots> written_buffers_{};
    std::bitset<texture_slots> written_textures_{};
    std::bitset<buffer_slots> buffers_{};
    std::bitset<texture_slots> textures_{};
    bool needs_scratch_{};
    std::shared_ptr<Timing> timing_{std::make_shared<Timing>()};
};

class Pipelines {
public:
    static auto open(id<MTLDevice> device, std::filesystem::path archives = {}, std::optional<std::uint64_t> layout = {}) -> std::expected<std::unique_ptr<Pipelines>, Failure>;

    auto device() const -> id<MTLDevice> { return compiler_.device; }

    auto compiler() const -> id<MTL4Compiler> { return compiler_; }

    auto add(id<MTLLibrary> library) -> std::expected<void, Failure>;
    auto add(NSURL* location) -> std::expected<void, Failure>;
    auto add(std::span<const std::byte> library) -> std::expected<void, Failure>;
    auto library(const std::string& name) const -> id<MTLLibrary> _Nullable;
    auto known(const Kernel& kernel) const -> std::optional<const Pipeline&>;
    auto find(const Kernel& kernel) -> std::expected<std::reference_wrapper<const Pipeline>, Failure>;
    auto prepare(std::span<const Kernel> kernels) -> std::expected<void, Failure>;
    auto save() -> void;

private:
    Pipelines(id<MTL4Compiler> compiler, std::filesystem::path folder, std::vector<id<MTL4Archive>> archives, std::optional<std::uint64_t> layout)
        : compiler_{compiler}, folder_{std::move(folder)}, archives_{std::move(archives)}, layout_{layout} {}

    auto function(const std::string& name, std::span<const Constant> constants = {}) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto describe_pipeline(const Kernel& kernel) const -> std::expected<MTL4ComputePipelineDescriptor*, Failure>;

    id<MTL4Compiler> compiler_;
    std::filesystem::path folder_;
    std::vector<id<MTL4Archive>> archives_;
    std::optional<std::uint64_t> layout_;
    std::vector<id<MTLLibrary>> libraries_{};
    std::map<Kernel, Pipeline> cache_{};
    std::filesystem::path staged_archive_{};
    bool archive_dirty_{};
    mutable std::mutex lock_{};
};

}

#pragma clang assume_nonnull end
