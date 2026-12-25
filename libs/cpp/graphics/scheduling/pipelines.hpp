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
#include "graphics/scheduling/records.hpp"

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
    std::array<std::size_t, buffer_slots> elements{};
    std::array<const Layout* _Nullable, buffer_slots> agreed{};
    bool reads_origin{};
    Cost direct{};
    Cost indirect{};
};

class Pipelines {
public:
    static auto open(id<MTLDevice> device, std::filesystem::path archives = {}) -> Outcome<std::unique_ptr<Pipelines>>;

    auto device() const -> id<MTLDevice> { return compiler_.device; }

    auto compiler() const -> id<MTL4Compiler> { return compiler_; }

    auto add(id<MTLLibrary> library) -> void;
    auto add(NSURL* location) -> Outcome<>;
    auto add(std::span<const std::byte> library) -> Outcome<>;
    auto library(const std::string& name) const -> id<MTLLibrary> _Nullable;
    auto function(const std::string& name, const std::vector<Constant>& constants = {}, const std::string& entry = {}) const -> Outcome<MTL4FunctionDescriptor*>;
    auto known(const Kernel& kernel) -> std::optional<Pipeline&>;
    auto find(const Kernel& kernel) -> Outcome<Pipeline*>;
    auto prepare(std::span<const Kernel> kernels) -> Outcome<>;
    auto save() -> Outcome<>;

private:
    Pipelines(id<MTL4Compiler> compiler, MTL4CompilerTaskOptions* options, std::filesystem::path archives)
        : compiler_{compiler}, options_{options}, archives_{std::move(archives)} {}

    auto described(const Kernel& kernel) const -> Outcome<MTL4ComputePipelineDescriptor*>;
    auto archived(MTL4ComputePipelineDescriptor* descriptor) const -> id<MTLComputePipelineState> _Nullable;

    id<MTL4Compiler> compiler_;
    MTL4CompilerTaskOptions* options_;
    std::filesystem::path archives_;
    std::string unique_{text(NSProcessInfo.processInfo.globallyUniqueString)};
    std::vector<id<MTLLibrary>> libraries_{};
    std::map<Kernel, Pipeline> held_{};
    std::size_t unsaved_{};
    mutable std::mutex lock_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto laid_out(const Kernel& kernel, Pipeline& pipeline, std::size_t slot, const Layout* _Nullable layout, std::optional<std::size_t> length = {}) -> Outcome<>;

}

#pragma clang assume_nonnull end
