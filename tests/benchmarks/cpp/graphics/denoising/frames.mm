#include <benchmark/state.h>

#include <algorithm>
#include <cstddef>
#include <expected>
#include <ranges>
#include <string>

#include "bench/runner.hpp"
#include "cases.hpp"
#include "scene.hpp"

namespace rasm::bench::denoising {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::noinline, gnu::aligned(128)]] auto pipelined(benchmark::State& state) -> void {
    const auto frames = static_cast<std::size_t>(state.range(2));
    run_fixture(state, rasm_metal_denoise_quality_fast, frames, frames, [&state, frames](Fixture& fixture) {
        measure(state, [&] {
            return reported(state,
                std::ranges::fold_left(std::views::iota(0UZ, frames),
                    std::expected<void, std::string>{},
                    [&fixture](std::expected<void, std::string> held, std::size_t) { return held.and_then([&fixture] { return submit(fixture); }); })
                    .and_then([&] { return sync(fixture.session); })
                    .transform([&] { static_cast<void>([fixture.session.queue take:[fixture.session.queue count]]); }));
        });
    });
}

}
