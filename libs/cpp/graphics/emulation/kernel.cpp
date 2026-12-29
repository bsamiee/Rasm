#include "kernel.hxx"

#ifdef _WIN32
#include <windows.h>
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
#include <optional>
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

auto dispatch_rows(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> bool {
    struct Pass {
        const Kernel& kernel;
        const Bindings& bindings;
    };

    const Pass pass{.kernel = kernel, .bindings = bindings};
    emulation_rows_dispatch(
        bindings.grid[1] * bindings.grid[2],
        workers,
        [](const void* shared, std::uint32_t row) static {
            const auto& [held, bound] = *static_cast<const Pass*>(shared);
            held.run(bound, {.first = {0U, row % bound.grid[1], row / bound.grid[1]}, .size = {bound.grid[0], 1U, 1U}});
        },
        &pass);
    return true;
}

// --- [GROUPS]

auto counted(const std::array<std::uint32_t, 3U>& extent) -> std::uint32_t { return extent[0] * extent[1] * extent[2]; }

auto placed(const std::array<std::uint32_t, 3U>& extent, std::uint32_t index) -> std::array<std::uint32_t, 3U> {
    return {index % extent[0], index / extent[0] % extent[1], index / (extent[0] * extent[1])};
}

template <typename Step>
auto along(Step step) -> std::array<std::uint32_t, 3U> {
    return {step(0U), step(1U), step(2U)};
}

struct Grouping {
    std::reference_wrapper<const Kernel> kernel;
    Bindings bindings;
    std::array<std::uint32_t, 3U> groups{};

    Grouping(const Kernel& held [[clang::lifetimebound]], const Bindings& stated)
        : kernel(held), bindings(stated) {
        bindings.group = held.group[0] != 0U ? held.group : stated.group;
        groups = along([&](std::size_t axis) { return (bindings.grid[axis] + bindings.group[axis] - 1U) / bindings.group[axis]; });
    }

    auto first(std::uint32_t group) const -> std::array<std::uint32_t, 3U> {
        const auto at = placed(groups, group);
        return along([&](std::size_t axis) { return at[axis] * bindings.group[axis]; });
    }

    auto extent(std::uint32_t group) const -> std::array<std::uint32_t, 3U> {
        const auto from = first(group);
        return along([&](std::size_t axis) { return std::min(bindings.group[axis], bindings.grid[axis] - from[axis]); });
    }
};

auto dispatch_groups(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> bool {
    const Grouping grouping{kernel, bindings};
    return emulation_groups_dispatch(
        counted(grouping.groups),
        counted(grouping.bindings.group),
        bindings.lanes,
        workers,
        [](const void* shared, std::uint32_t group) static { return counted(static_cast<const Grouping*>(shared)->extent(group)); },
        [](const void* shared, std::uint32_t group, std::uint32_t index) static {
            const auto& held = *static_cast<const Grouping*>(shared);
            const auto from = held.first(group);
            const auto within = placed(held.extent(group), index);
            held.kernel.get().run(held.bindings, {.first = along([&](std::size_t axis) { return from[axis] + within[axis]; })});
        },
        &grouping);
}

auto dispatch_own(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> bool {
    return kernel.grouped ? dispatch_groups(kernel, bindings, workers) : dispatch_rows(kernel, bindings, workers);
}

// --- [LIBRARIES]

auto kernel_list(const std::filesystem::path& library, const std::string& name) -> std::optional<const Kernel_list&> {
    const auto file = std::filesystem::absolute(library);
#ifdef _WIN32
    const HMODULE held = LoadLibraryW(file.c_str());
    const FARPROC found = held != nullptr ? GetProcAddress(held, name.c_str()) : nullptr;
    return data::outcomes::borrowed(reinterpret_cast<const Kernel_list*>(found));
#else
    void* const held = dlopen(file.c_str(), RTLD_NOW | RTLD_LOCAL);
    return data::outcomes::borrowed(static_cast<const Kernel_list*>(held != nullptr ? dlsym(held, name.c_str()) : nullptr));
#endif
}

}

auto Kernel_list::first() const -> std::optional<const Kernel&> { return data::outcomes::borrowed(first_); }

Registration::Registration(std::string_view name, bool grouped, std::array<std::uint32_t, 3U> group, void (*run)(const Bindings& bindings, const Threads& threads))
    : kernel{.name = name, .grouped = grouped, .group = group, .run = run, .dispatch = dispatch_own, .next = std::exchange(emulation_kernels.first_, &kernel)} {}

auto kernels_in(const std::filesystem::path& library) -> std::expected<std::reference_wrapper<const Kernel>, std::string> {
    const auto list = kernel_list(library, "emulation_kernels");
    return !list                 ? std::unexpected{library.string() + " cannot be opened as a native library with kernels"}
           : !list->compatible() ? std::unexpected{library.string() + " was built from other headers than this library"}
           : !list->first()      ? std::unexpected{library.string() + " holds no kernels"}
                                 : std::expected<std::reference_wrapper<const Kernel>, std::string>{*list->first()};
}

auto kernel_named(std::string_view name, std::optional<const Kernel&> first) -> std::optional<const Kernel&> {
    const auto* const found =
        data::outcomes::iterate(first ? &*first : nullptr, [name](const Kernel* _Nullable item) { return item != nullptr && item->name != name ? std::optional{item->next} : std::nullopt; });
    return data::outcomes::borrowed(found);
}

auto kernel_named(std::string_view name) -> std::optional<const Kernel&> { return kernel_named(name, emulation_kernels.first()); }

auto run(const Kernel& kernel, const Bindings& bindings) -> bool {
    const auto whole = [&] {
        kernel.run(bindings, {.size = bindings.grid});
        return true;
    };
    return kernel.grouped ? kernel.dispatch(kernel, bindings, 1U) : whole();
}

auto dispatch(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> bool { return kernel.dispatch(kernel, bindings, workers); }

}
