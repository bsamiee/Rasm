#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <limits>
#include <memory>
#include <optional>
#include <string>
#include <string_view>

#include "groups.h"
#include "image.hxx"

namespace graphics::emulation {

// --- [TYPES] ---------------------------------------------------------------------------

struct Bindings {
    static constexpr std::size_t texture_slots = 128U;
    static constexpr std::size_t buffer_slots = 31U;
    static constexpr std::size_t memory_slots = 8U;
    static constexpr std::size_t constant_slots = std::numeric_limits<std::uint64_t>::digits;
    static constexpr std::size_t origin_slot = buffer_slots - 1U;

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

struct Kernel {
    std::string_view name;
    std::array<std::uint32_t, 3U> group;
    void (*_Nonnull run)(const Bindings& bindings, std::array<std::uint32_t, 3U> first, std::uint32_t width);
    emulation_dispatch (*_Nonnull dispatch)(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers);
    const Kernel* _Nullable next;
};

constexpr std::uint64_t kernel_layout = sizeof(Kernel) | sizeof(emulation_dispatch) << 8U | sizeof(Kernel::group) << 16U | std::uint64_t{sizeof(Bindings)} << 32U | std::uint64_t{sizeof(Image)} << 48U;

class Kernel_list {
public:
    auto compatible() const -> bool { return layout_ == kernel_layout; }

    auto first() const -> std::optional<const Kernel&>;

private:
    friend struct Registration;
    std::uint64_t layout_{kernel_layout};
    mutable const Kernel* _Nullable first_{};
};

struct Registration {
    Kernel kernel;

    Registration(std::string_view name, bool grouped, std::array<std::uint32_t, 3U> group, decltype(Kernel::run) run);

    Registration(Registration&&) = delete;
};

// --- [VALUES] --------------------------------------------------------------------------

#ifdef _WIN32
#define EMULATION_EXPORTED [[gnu::dllexport]]
#elifdef __APPLE__
#define EMULATION_EXPORTED [[gnu::visibility("default")]]
#else
#define EMULATION_EXPORTED [[gnu::visibility("protected")]]
#endif

extern "C" {
EMULATION_EXPORTED extern const Kernel_list emulation_kernels;
}

#undef EMULATION_EXPORTED

// --- [OPERATIONS] ----------------------------------------------------------------------

auto kernels_in(const std::filesystem::path& library) -> std::expected<std::shared_ptr<const Kernel_list>, std::string>;
auto kernel_named(std::string_view name, const Kernel_list& kernels [[clang::lifetimebound]] = emulation_kernels) -> std::optional<const Kernel&>;
auto dispatch(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers = 0U) -> std::expected<void, std::string>;

}
