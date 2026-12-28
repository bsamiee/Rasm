#include "rows.h"

#include <algorithm>
#include <cstdint>
#include <ranges>
#include <thread>
#include <vector>

// --- [OPERATIONS] ----------------------------------------------------------------------

void emulation_rows_dispatch(const std::uint32_t count, void (*const form)(const void* kernel, std::uint32_t row), const void* const kernel) {
    const std::uint32_t workers = std::clamp(std::thread::hardware_concurrency(), 1U, std::max(count, 1U));
    const auto work = [=](const std::uint32_t first) { std::ranges::for_each(std::views::iota(first, count) | std::views::stride(workers), [=](const std::uint32_t row) { form(kernel, row); }); };
    const auto helpers = std::views::iota(1U, workers) | std::views::transform([&work](const std::uint32_t first) { return std::jthread{work, first}; }) | std::ranges::to<std::vector<std::jthread>>();
    work(0U);
}
