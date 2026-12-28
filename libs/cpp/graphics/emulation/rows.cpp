#include "rows.h"

#include <algorithm>
#include <atomic>
#include <concepts>
#include <cstdint>
#include <functional>
#include <ranges>
#include <thread>
#include <vector>

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::predicate Step>
auto exhausted(Step step) -> void {
    while (std::invoke(step)) {
    }
}

}

void emulation_rows_dispatch(const std::uint32_t count, const std::uint32_t workers, void (*const form)(const void* kernel, std::uint32_t row), const void* const kernel) {
    std::atomic<std::uint32_t> next{0U};
    const auto formed = [&] {
        const auto row = next.fetch_add(1U, std::memory_order_relaxed);
        return row < count && (form(kernel, row), true);
    };
    const auto work = [&formed] { exhausted(std::cref(formed)); };
    const auto wanted = workers > 0U ? workers : std::thread::hardware_concurrency();
    const auto helpers =
        std::views::iota(1U, std::clamp(wanted, 1U, std::max(count, 1U))) | std::views::transform([&work](std::uint32_t) { return std::jthread{work}; }) | std::ranges::to<std::vector>();
    work();
}
