#pragma once

#include <bitset>
#include <compare>
#include <filesystem>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
#include <vector>

#include "graphics/scheduling/outcome.hpp"
#include <Metal/MTLDataType.h>
#include <cstddef>
#include <cstdint>
#include <objc/objc.h>
#include <string>
#include <utility>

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
    static auto open(id<MTLDevice> device, std::filesystem::path archives = {}, std::optional<std::uint64_t> layout = {}) -> Outcome<std::unique_ptr<Pipelines>>;

    auto device() const -> id<MTLDevice> { return compiler_.device; }

    auto compiler() const -> id<MTL4Compiler> { return compiler_; }

    auto add(id<MTLLibrary> library) -> Outcome<>;
    auto add(NSURL* location) -> Outcome<>;
    auto add(std::span<const std::byte> library) -> Outcome<>;
    auto library(const std::string& name) const -> id<MTLLibrary> _Nullable;
    auto known(const Kernel& kernel) -> std::optional<Pipeline&>;
    auto find(const Kernel& kernel) -> Outcome<Pipeline*>;
    auto prepare(std::span<const Kernel> kernels) -> Outcome<>;
    auto save() -> Outcome<>;

private:
    Pipelines(id<MTL4Compiler> compiler, std::filesystem::path folder, std::vector<id<MTL4Archive>> archives, std::optional<std::uint64_t> layout)
        : compiler_{compiler}, folder_{std::move(folder)}, archives_{std::move(archives)}, layout_{layout} {}

    auto function(const std::string& name, std::span<const Constant> constants = {}) const -> Outcome<MTL4FunctionDescriptor*>;
    auto described(const Kernel& kernel) const -> Outcome<MTL4ComputePipelineDescriptor*>;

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
