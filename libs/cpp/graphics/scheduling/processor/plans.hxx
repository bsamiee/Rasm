#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "graphics/emulation/image.hxx"
#include "graphics/emulation/raster.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role{};
    const emulation::Image* _Nullable image{};
    void* _Nullable buffer{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto role_mask(std::ranges::input_range auto&& roles) -> std::uint64_t {
    return std::ranges::fold_left(roles, std::uint64_t{}, [](std::uint64_t mask, std::uint32_t role) static { return mask | role_mask(role); });
}

auto with_plan(const auto& job, const scheduling_request& request, auto make, auto refused, auto use) {
    scheduling_refusal refusal{};
    std::vector<std::byte> storage(make(&job, &request, nullptr, 0U, &refusal));
    const auto written = storage.empty() ? 0UZ : make(&job, &request, storage.data(), storage.size(), &refusal);
    return written > 0U && written <= storage.size() ? use(*static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))))
                                                     : std::unexpected{refused(refusal)};
}

auto shape_of(const scheduling_resource& resource) -> emulation::Raster_shape;

auto run(const scheduling_plan& plan, std::span<const Supplied> supplied, std::uint32_t workers = 0U) -> std::expected<void, std::string>;

}

#pragma clang assume_nonnull end
