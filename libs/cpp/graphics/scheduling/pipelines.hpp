#pragma once

#include <Metal/MTLDataType.h>
#include <objc/objc.h>

#include <bitset>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <filesystem>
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

struct Cost {
    double seconds{};
    double floor{};
    double measured{};
};

struct Pipeline {
    id<MTLComputePipelineState> state;
    std::bitset<buffer_slots> written_buffers{};
    std::bitset<texture_slots> written_textures{};
    bool reads_origin{};
    Cost cost{};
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
    auto known(const Kernel& kernel) -> std::optional<Pipeline&>;
    auto find(const Kernel& kernel) -> std::expected<std::reference_wrapper<Pipeline>, Failure>;
    auto prepare(std::span<const Kernel> kernels) -> std::expected<void, Failure>;
    auto save() -> void;

private:
    Pipelines(id<MTL4Compiler> compiler, std::filesystem::path folder, std::vector<id<MTL4Archive>> archives, std::optional<std::uint64_t> layout)
        : compiler_{compiler}, folder_{std::move(folder)}, archives_{std::move(archives)}, layout_{layout} {}

    auto function(const std::string& name, std::span<const Constant> constants = {}) const -> std::expected<MTL4FunctionDescriptor*, Failure>;
    auto described(const Kernel& kernel) const -> std::expected<MTL4ComputePipelineDescriptor*, Failure>;

    id<MTL4Compiler> compiler_;
    std::filesystem::path folder_;
    std::vector<id<MTL4Archive>> archives_;
    std::optional<std::uint64_t> layout_;
    std::vector<id<MTLLibrary>> libraries_{};
    std::map<Kernel, Pipeline> held_{};
    bool unsaved_{};
    mutable std::mutex lock_{};
};

}

#pragma clang assume_nonnull end
