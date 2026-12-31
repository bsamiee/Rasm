#pragma once

#include <algorithm>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/session/session.h"

#include "buffer.hxx"

namespace test::metal {

// --- [TYPES] ---------------------------------------------------------------------------

struct Supplied {
    std::uint32_t role{};
    id<MTLResource> _Nonnull object;
};

struct Answer {
    scheduling_status status{};
    NSError* _Nullable error;
};

template <typename Operation, typename Storage, std::invocable<Storage&> Describe = std::identity>
struct Request {
    Operation plan;
    Storage storage;
    std::invoke_result_t<Describe, Storage&> settings;

    Request(Operation function, Storage source, Describe make = {})
        : plan{function}, storage{std::forward<Storage>(source)}, settings(std::invoke(std::move(make), storage)) {}

    Request(const Request&) = delete;

    static constexpr scheduling_planner _Nonnull planner =
        [](const void* held, const scheduling_request* request, void* _Nullable room, std::size_t bytes, scheduling_refusal* _Nullable refusal) static {
            const auto& asked = *static_cast<const Request*>(held);
            return std::invoke(asked.plan, &asked.settings, request, room, bytes, refusal);
        };
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto answered(auto call, auto&&... stated) -> Answer {
    void* error = nullptr;
    const auto status = std::invoke(call, std::forward<decltype(stated)>(stated)..., &error);
    return {.status = status, .error = (__bridge_transfer NSError*)error};
}

auto supplied(std::uint32_t first, std::ranges::input_range auto&& resources) -> std::vector<Supplied> {
    return std::views::zip_transform([](std::uint32_t role, id<MTLResource> object) static { return Supplied{.role = role, .object = object}; }, std::views::iota(first), resources)
           | std::ranges::to<std::vector>();
}

auto with_bindings(graphics_operation operation, Extent size, std::span<const Supplied> inputs, std::span<const Supplied> outputs, std::invocable<const graphics_operation&> auto run) {
    const auto mask = [](std::span<const Supplied> rows) static { return graphics::scheduling::role_mask(rows | std::views::transform(&Supplied::role)); };
    const auto given = std::views::concat(inputs, outputs);
    const auto last = std::ranges::fold_left(given | std::views::transform(&Supplied::role), 0U, std::ranges::max);
    std::vector<graphics_resource> resources(last + 1UZ);
    std::ranges::for_each(given, [&](const Supplied& row) { resources[row.role].object = row.object; });
    operation.request = {.width = size.width, .height = size.height, .held = mask(inputs), .wanted = mask(outputs)};
    operation.resources = resources.data();
    operation.resource_count = resources.size();
    return std::invoke(std::move(run), std::as_const(operation));
}

}
