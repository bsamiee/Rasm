#include "bench/call_sites.hpp"

#include <cpptrace/basic.hpp>
#include <cpptrace/forward.hpp>
#include <cpptrace/utils.hpp>

#include <algorithm>
#include <bit>
#include <functional>
#include <ranges>
#include <string>
#include <vector>

#include "bench/ledger.h"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto call_sites(double iterations) -> std::vector<Call_site> {
    const auto resolved = [iterations](const rasm_bench_site& site) {
        const cpptrace::raw_trace trace{
            site.stack | std::views::take_while([](const void* address) static { return address != nullptr; }) | std::views::transform([](const void* address) static {
                return std::bit_cast<cpptrace::frame_ptr>(address) - 1U;
            }) | std::ranges::to<std::vector>(),
        };
        return Call_site{
            .stack = trace.resolve().frames
                     | std::views::transform(&cpptrace::stacktrace_frame::symbol)
                     | std::views::drop_while([](const std::string& symbol) static { return symbol.starts_with("operator new"); })
                     | std::views::transform(cpptrace::prune_symbol)
                     | std::ranges::to<std::vector<std::string>>(),
            .allocations = static_cast<double>(site.count) / iterations,
            .bytes = static_cast<double>(site.bytes) / iterations,
        };
    };
    auto sites = std::views::indices(rasm_bench_site_capacity + 1UZ)
                 | std::views::transform(rasm_bench_ledger_site)
                 | std::views::filter([](const rasm_bench_site& site) static { return site.count > 0U; })
                 | std::views::transform(resolved)
                 | std::ranges::to<std::vector>();
    std::ranges::sort(sites, std::ranges::greater{}, &Call_site::bytes);
    return sites;
}

}
