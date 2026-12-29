#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <optional>
#include <string>
#include <string_view>

#include "image.hxx"

#ifdef _WIN32
#define EMULATION_EXPORTED [[gnu::dllexport]]
#elifdef __APPLE__
#define EMULATION_EXPORTED [[gnu::visibility("default")]]
#else
#define EMULATION_EXPORTED [[gnu::visibility("protected")]]
#endif

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Bindings {
    static constexpr std::size_t texture_slots = 128U;
    static constexpr std::size_t buffer_slots = 31U;
    static constexpr std::size_t memory_slots = 8U;
    static constexpr std::size_t constant_slots = 64U;
    static constexpr std::size_t origin_slot = 30U;

    std::array<const Image*, texture_slots> textures{};
    std::array<void*, buffer_slots> buffers{};
    std::array<std::size_t, memory_slots> memory{};
    std::array<std::uint32_t, constant_slots> constants{};
    std::uint64_t stated{};
    std::array<std::uint32_t, 3U> grid{1U, 1U, 1U};
    std::array<std::uint32_t, 3U> origin{};
    std::array<std::uint32_t, 3U> group{1U, 1U, 1U};
    std::uint32_t lanes{32U};

    auto state(std::size_t index, std::uint32_t value) -> void {
        constants[index] = value;
        stated |= std::uint64_t{1U} << index;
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
    bool (*_Nonnull dispatch)(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers);
    const Kernel* _Nullable next;
};

constexpr std::uint64_t kernel_layout = sizeof(Kernel) | sizeof(Threads) << 16U | sizeof(Bindings) << 32U | sizeof(Image) << 48U;

class Kernel_list {
public:
    auto compatible() const -> bool { return layout_ == kernel_layout; }

    auto first() const -> std::optional<const Kernel&> { return first_ != nullptr ? std::optional<const Kernel&>{*first_} : std::nullopt; }

private:
    friend struct Registration;
    std::uint64_t layout_{kernel_layout};
    mutable const Kernel* _Nullable first_{};
};

extern "C" {
EMULATION_EXPORTED extern const Kernel_list emulation_kernels;
}

#undef EMULATION_EXPORTED

struct Registration {
    Registration(std::string_view name, bool grouped, std::array<std::uint32_t, 3U> group, void (*_Nonnull run)(const Bindings& bindings, const Threads& threads));

    Registration(Registration&&) = delete;

    Kernel kernel;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto kernels_in(const std::filesystem::path& library) -> std::expected<std::reference_wrapper<const Kernel>, std::string>;

auto kernel_named(std::string_view name) -> std::optional<const Kernel&>;
auto kernel_named(std::string_view name, std::optional<const Kernel&> first) -> std::optional<const Kernel&>;

auto run(const Kernel& kernel, const Bindings& bindings) -> bool;

auto dispatch(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers = 0U) -> bool;

}
