#include <ranges>
#include <string_view>

#include "bench/host.hpp"
#include "bench/reading.hpp"
#include "bench/runner.hpp"

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

auto Thread_meter::sample() noexcept -> Reading { return {}; }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto prepare_host() -> void {}

auto thermal_state() noexcept -> std::string_view { return "nominal"; }

auto reset_footprint() noexcept -> void {}

auto footprint() noexcept -> Reading { return {}; }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto main(int argc, char** const argv) -> int { return rasm::bench::run(std::views::counted(argv, argc)); }
