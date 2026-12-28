#include "kernel.hpp"

#include <algorithm>
#include <utility>

#include "rows.h"

namespace graphics::emulation {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constinit const Kernel* registered = nullptr;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Item, typename Test>
auto first_linked(const Item* item, Test test) -> const Item* {
    while (item != nullptr && !test(*item)) {
        item = item->next;
    }
    return item;
}

}

Registration::Registration(const char* name, std::array<std::uint32_t, 3U> group, void (*run)(const Bindings& bindings, const Threads& threads))
    : kernel{.name = name, .group = group, .run = run, .next = std::exchange(registered, &kernel)} {}

auto kernel_named(std::string_view name) -> const Kernel* {
    return first_linked(registered, [name](const Kernel& held) { return held.name == name; });
}

auto run(const Kernel& kernel, const Bindings& bindings) -> void { kernel.run(bindings, {.size = bindings.grid}); }

auto dispatch(const Kernel& kernel, const Bindings& bindings, std::uint32_t workers) -> void {
    struct Pass {
        const Kernel& kernel;
        const Bindings& bindings;
        std::uint32_t band;
    };

    const auto [across, down, inward] = bindings.grid;
    const Pass pass{.kernel = kernel, .bindings = bindings, .band = std::max(bindings.group[1], 1U)};
    const auto bands = (down + pass.band - 1U) / pass.band;
    emulation_rows_dispatch(
        bands * inward,
        workers,
        [](const void* shared, std::uint32_t row) static {
            const auto& [held, bound, band] = *static_cast<const Pass*>(shared);
            const auto [columns, rows, layers] = bound.grid;
            const auto lines = (rows + band - 1U) / band;
            const auto first = row % lines * band;
            held.run(bound, {.first = {0U, first, row / lines}, .size = {columns, std::min(band, rows - first), 1U}});
        },
        &pass);
}

}
