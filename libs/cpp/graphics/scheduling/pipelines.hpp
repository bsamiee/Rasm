#pragma once

#include <bitset>
#include <compare>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <span>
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

struct Linked {
    std::string key;
    MTL4FunctionDescriptor* function;

    auto operator<=>(const Linked& other) const -> std::strong_ordering { return key <=> other.key; }

    auto operator==(const Linked& other) const -> bool { return key == other.key; }
};

struct Kernel {
    std::string name;
    std::vector<Constant> constants{};
    std::optional<Linked> linked{};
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
    Cost direct{};
    Cost indirect{};
};

class Pipelines {
public:
    static auto open(id<MTLDevice> device, NSURL* _Nullable archive = nil) -> Outcome<std::unique_ptr<Pipelines>>;

    auto device() const -> id<MTLDevice> { return compiler_.device; }

    auto compiler() const -> id<MTL4Compiler> { return compiler_; }

    auto add(id<MTLLibrary> library) -> void;
    auto add(NSURL* location) -> Outcome<>;
    auto add(std::span<const std::byte> library) -> Outcome<>;
    auto library(const std::string& name) const -> id<MTLLibrary> _Nullable;
    auto function(const std::string& name, const std::vector<Constant>& constants = {}, const std::string& entry = {}) const -> Outcome<MTL4FunctionDescriptor*>;
    auto known(const Kernel& kernel) -> std::optional<Pipeline&>;
    auto find(const Kernel& kernel) -> Outcome<Pipeline*>;
    auto save() -> Outcome<>;

private:
    Pipelines(id<MTL4Compiler> compiler, MTL4CompilerTaskOptions* options, NSURL* _Nullable archive)
        : compiler_{compiler}, options_{options}, archive_{archive} {}

    auto compiled(const Kernel& kernel) const -> Outcome<Pipeline>;

    id<MTL4Compiler> compiler_;
    MTL4CompilerTaskOptions* options_;
    NSURL* _Nullable archive_;
    std::vector<id<MTLLibrary>> libraries_{};
    std::map<Kernel, Pipeline> held_{};
    std::size_t saved_{};
    mutable std::mutex lock_{};
};

}

#pragma clang assume_nonnull end
