#pragma once

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <functional>
#include <memory>
#include <span>
#include <string>
#include <vector>

#include "graphics/scheduling/plan.h"

namespace bench::imaging {

// --- [TYPES] ---------------------------------------------------------------------------

struct Texel {
    std::array<_Float16, 4> lanes;
};

struct Given {
    std::uint32_t role;
    std::function<Texel(std::uint32_t, std::uint32_t)> texel;
};

struct Work {
    scheduling_planner planner;
    std::shared_ptr<const void> record;
    std::uint32_t picture;
    std::vector<Given> given;
    std::function<bool(std::span<const Texel>)> holds;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto texel_of(float red, float green, float blue) -> Texel { return {{static_cast<_Float16>(red), static_cast<_Float16>(green), static_cast<_Float16>(blue), _Float16{1}}}; }

auto register_plan(const std::string& name, std::function<Work(const benchmark::State&)> stated) -> benchmark::Benchmark&;

}
