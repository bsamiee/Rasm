#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string_view>

#include "image.hpp"

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Bindings {
    static constexpr std::size_t texture_slots = 32U;
    static constexpr std::size_t buffer_slots = 31U;
    static constexpr std::size_t memory_slots = 8U;
    static constexpr std::size_t constant_slots = 16U;
    static constexpr std::size_t origin_slot = 30U;

    std::array<const Image*, texture_slots> textures{};
    std::array<void*, buffer_slots> buffers{};
    std::array<std::size_t, memory_slots> memory{};
    std::array<std::uint32_t, constant_slots> constants{};
    std::uint32_t stated{};
    std::array<std::uint32_t, 3U> grid{1U, 1U, 1U};
    std::array<std::uint32_t, 3U> origin{};
    std::array<std::uint32_t, 3U> group{1U, 1U, 1U};
    std::uint32_t lanes{32U};

    auto state(std::size_t index, std::uint32_t value) -> void {
        constants[index] = value;
        stated |= 1U << index;
    }
};

struct Threads {
    std::array<std::uint32_t, 3U> first{};
    std::array<std::uint32_t, 3U> size{1U, 1U, 1U};
};

struct Kernel {
    std::string_view name;
    bool grouped;
    std::array<std::uint32_t, 3U> group;
    void (*_Nonnull run)(const Bindings& bindings, const Threads& threads);
    const Kernel* _Nullable next;
};

struct Registration {
    Registration(std::string_view name, bool grouped, std::array<std::uint32_t, 3U> group, void (*_Nonnull run)(const Bindings& bindings, const Threads& threads));

    Registration(Registration&&) = delete;

    Kernel kernel;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto kernel_named(std::string_view name) -> std::optional<const Kernel&>;

auto run(const Kernel& kernel, const Bindings& bindings) -> bool;

auto dispatch(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers = 0U) -> bool;

}
