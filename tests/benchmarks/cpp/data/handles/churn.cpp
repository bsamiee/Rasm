#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>

#include "data/handles/slot_map.hpp"
#include "handles.hpp"

namespace bench::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto added(std::size_t count) -> std::uint64_t {
    data::handles::Slot_map<std::uint64_t> pool{pool_serial};
    const std::uint64_t ordinals = std::ranges::fold_left(std::views::indices(count), std::uint64_t{0U}, [&pool](std::uint64_t sum, std::size_t index) {
        return sum + add_payload(pool, index).transform([](data::handles::Handle<> handle) static noexcept { return std::uint64_t{handle.index} + 1U; }).value_or(0U);
    });
    benchmark::DoNotOptimize(pool);
    return ordinals;
}

[[gnu::aligned(128)]] auto churn(Churn& fixture) -> std::uint64_t {
    auto& [pool, handles] = fixture.pooled;
    const std::uint64_t taken =
        std::ranges::fold_left(fixture.churned, std::uint64_t{0U}, [&pool, &handles](std::uint64_t sum, std::size_t index) noexcept { return sum + pool->take(handles[index]).value_or(0U); });
    std::ranges::for_each(fixture.churned, [&pool, &handles](std::size_t index) { handles[index] = add_payload(*pool, index).value_or(data::handles::Handle<>{}); });
    return taken;
}

}
