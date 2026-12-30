#pragma once

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <vector>

#include "graphics/emulation/image.hxx"
#include "graphics/emulation/kernel.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role{};
    const emulation::Image* _Nullable image{};
    void* _Nullable buffer{};
};

struct Dispatch_size {
    std::array<std::uint32_t, 3> grid;
    std::array<std::uint32_t, 3> group;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto dispatch_size(scheduling_unit unit, std::array<std::uint32_t, 3> counts, std::optional<std::array<std::uint32_t, 3>> stated, std::optional<const emulation::Kernel&> kernel)
    -> Dispatch_size {
    const auto automatic = std::array{unit == scheduling_unit_simdgroups ? emulation::Bindings{}.lanes : 1U, 1U, 1U};
    const auto group = kernel && kernel->group.front() != 0U ? kernel->group : stated.value_or(automatic);
    std::ranges::transform(counts, group, counts.begin(), [unit](std::uint32_t count, std::uint32_t threads) { return unit == scheduling_unit_threads ? count : count * threads; });
    return {.grid = counts, .group = group};
}

auto with_plan(const auto& job, const scheduling_request& request, auto make, auto use) {
    scheduling_refusal refusal{};
    std::vector<std::byte> storage(make(&job, &request, nullptr, 0U, &refusal));
    const auto written = storage.empty() ? 0UZ : make(&job, &request, storage.data(), storage.size(), &refusal);
    return written > 0U && written <= storage.size() ? use(*static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)))) : refused(refusal);
}

auto shape_of(const scheduling_resource& resource) -> emulation::Raster_shape;

auto run(const scheduling_plan& plan, std::span<const Supplied> supplied, std::uint32_t workers = 0U) -> std::expected<void, Failure>;

}

#pragma clang assume_nonnull end
