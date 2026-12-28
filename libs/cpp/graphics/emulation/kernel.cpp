#include "kernel.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string_view>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "groups.h"

namespace graphics::emulation {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constinit const Kernel* registered = nullptr;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROWS]

auto dispatch_rows(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> void {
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
    const Kernel& kernel;
    Bindings bindings;
    std::array<std::uint32_t, 3U> groups{};

    Grouping(const Kernel& held [[clang::lifetimebound]], const Bindings& stated)
        : kernel(held), bindings(stated) {
        bindings.group = kernel.group[0] != 0U ? kernel.group : stated.group;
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
            held.kernel.run(held.bindings, {.first = along([&](std::size_t axis) { return from[axis] + within[axis]; })});
        },
        &grouping);
}

}

Registration::Registration(std::string_view name, bool grouped, std::array<std::uint32_t, 3U> group, void (*run)(const Bindings& bindings, const Threads& threads))
    : kernel{.name = name, .grouped = grouped, .group = group, .run = run, .next = std::exchange(registered, &kernel)} {}

auto kernel_named(std::string_view name) -> std::optional<const Kernel&> {
    return data::outcomes::iterate(
        data::outcomes::borrowed(registered), [name](const auto& item) { return item.has_value() && item->name != name ? std::make_optional(data::outcomes::borrowed(item->next)) : std::nullopt; });
}

auto run(const Kernel& kernel, const Bindings& bindings) -> bool { return kernel.grouped ? dispatch_groups(kernel, bindings, 1U) : (kernel.run(bindings, {.size = bindings.grid}), true); }

auto dispatch(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> bool {
    return kernel.grouped ? dispatch_groups(kernel, bindings, workers) : (dispatch_rows(kernel, bindings, workers), true);
}

}
