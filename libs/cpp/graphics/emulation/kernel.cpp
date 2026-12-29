#include "kernel.hxx"

#ifdef _WIN32
#include <windows.h>

#include <type_traits>
#else
#include <dlfcn.h>
#endif

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <string_view>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "groups.h"

namespace graphics::emulation {

// --- [VALUES] --------------------------------------------------------------------------

constinit const Kernel_list emulation_kernels{};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto dispatch_rows(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> emulation_dispatch {
    struct Pass {
        const Kernel& kernel;
        const Bindings& bindings;
    };

    const Pass pass{.kernel = kernel, .bindings = bindings};
    emulation_rows_dispatch(
        bindings.grid[1],
        bindings.grid[2],
        workers,
        [](const void* shared, std::uint32_t row, std::uint32_t layer) static {
            const auto& [held, bound] = *static_cast<const Pass*>(shared);
            held.run(bound, {0U, row, layer}, bound.grid[0]);
        },
        &pass);
    return emulation_dispatch_complete;
}

// --- [GROUPS]

auto counted(const std::array<std::uint32_t, 3U>& extent) -> std::uint32_t { return std::ranges::fold_left(extent, 1U, std::multiplies{}); }

auto placed(const std::array<std::uint32_t, 3U>& extent, std::uint64_t index) -> std::array<std::uint32_t, 3U> {
    const auto row = index / extent[0];
    return {static_cast<std::uint32_t>(index % extent[0]), static_cast<std::uint32_t>(row % extent[1]), static_cast<std::uint32_t>(row / extent[1])};
}

struct Grouping {
    struct Threads {
        std::array<std::uint32_t, 3U> first;
        std::array<std::uint32_t, 3U> size;
    };

    decltype(Kernel::run) run;
    Bindings bindings;
    std::array<std::uint32_t, 3U> groups{};

    Grouping(const Kernel& held, const Bindings& stated)
        : run(held.run), bindings(stated) {
        bindings.group = held.group[0] != 0U ? held.group : stated.group;
        bindings.lanes = std::clamp<std::uint32_t>(stated.lanes, 1U, std::numeric_limits<std::uint64_t>::digits);
        std::ranges::transform(bindings.grid, bindings.group, groups.begin(), [](std::uint32_t size, std::uint32_t width) static { return 1U + (size - 1U) / width; });
    }

    auto threads(std::uint64_t group) const -> Threads {
        Threads result{};
        std::ranges::transform(placed(groups, group), bindings.group, result.first.begin(), std::multiplies{});
        std::ranges::transform(bindings.grid, result.first, result.size.begin(), std::minus{});
        std::ranges::transform(result.size, bindings.group, result.size.begin(), std::ranges::min);
        return result;
    }
};

auto dispatch_groups(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> emulation_dispatch {
    const Grouping grouping{kernel, bindings};
    return emulation_groups_dispatch(
        std::ranges::fold_left(grouping.groups, std::uint64_t{1U}, std::multiplies{}),
        counted(grouping.threads(0U).size),
        grouping.bindings.lanes,
        workers,
        [](const void* shared, std::uint64_t group) static { return counted(static_cast<const Grouping*>(shared)->threads(group).size); },
        [](const void* shared, std::uint64_t group, std::uint32_t index) static {
            const auto& held = *static_cast<const Grouping*>(shared);
            const auto threads = held.threads(group);
            std::array<std::uint32_t, 3U> position{};
            std::ranges::transform(threads.first, placed(threads.size, index), position.begin(), std::plus{});
            held.run(held.bindings, position, 1U);
        },
        &grouping);
}

}

// --- [LIBRARIES]

auto Kernel_list::first() const -> std::optional<const Kernel&> { return data::outcomes::borrowed(first_); }

Registration::Registration(std::string_view name, bool grouped, std::array<std::uint32_t, 3U> group, void (*run)(const Bindings& bindings, std::array<std::uint32_t, 3U> first, std::uint32_t width))
    : kernel{.name = name, .group = group, .run = run, .dispatch = grouped ? dispatch_groups : dispatch_rows, .next = std::exchange(emulation_kernels.first_, &kernel)} {}

auto kernels_in(const std::filesystem::path& library) -> std::expected<std::shared_ptr<const Kernel_list>, std::string> {
    const auto file = std::filesystem::absolute(library);
    constexpr auto name = std::to_array("emulation_kernels");
#ifdef _WIN32
    std::unique_ptr<std::remove_pointer_t<HMODULE>, decltype(&FreeLibrary)> held{LoadLibraryW(file.c_str()), FreeLibrary};
    const auto* const list = held ? reinterpret_cast<const Kernel_list*>(GetProcAddress(held.get(), name.data())) : nullptr;
#else
    std::unique_ptr<void, decltype(&dlclose)> held{dlopen(file.c_str(), RTLD_NOW | RTLD_LOCAL), dlclose};
    const auto* const list = held ? static_cast<const Kernel_list*>(dlsym(held.get(), name.data())) : nullptr;
#endif
    return list == nullptr       ? std::unexpected{library.string() + " cannot be opened as a native library with kernels"}
           : !list->compatible() ? std::unexpected{library.string() + " was built from other headers than this library"}
           : !list->first()      ? std::unexpected{library.string() + " holds no kernels"}
                                 : std::expected<std::shared_ptr<const Kernel_list>, std::string>{std::in_place, std::shared_ptr<void>{std::move(held)}, list};
}

auto kernel_named(std::string_view name, const Kernel_list& kernels) -> std::optional<const Kernel&> {
    const auto first = kernels.first();
    const auto* const found =
        data::outcomes::iterate(first ? &*first : nullptr, [name](const Kernel* _Nullable item) { return item != nullptr && item->name != name ? std::optional{item->next} : std::nullopt; });
    return data::outcomes::borrowed(found);
}

auto dispatch(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> std::expected<void, std::string> {
    const auto result = std::ranges::contains(bindings.grid, 0U) ? emulation_dispatch_complete : kernel.dispatch(kernel, bindings, workers);
    return result == emulation_dispatch_complete      ? std::expected<void, std::string>{}
           : result == emulation_dispatch_unavailable ? std::unexpected{std::string{kernel.name} + " could not start a full threadgroup on the processor"}
                                                      : std::unexpected{std::string{kernel.name} + " ends some threads of a group while the others wait at its threadgroup_barrier"};
}

}
