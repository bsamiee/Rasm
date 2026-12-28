#pragma once

#import <Metal/MTLLibrary.h>
#import <Metal/MTLResource.h>
#include <objc/objc.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <vector>

#include "commands.h"
#include "outcome.hpp"
#include "plan.h"
#include "queue.hpp"
#include "schedule.hpp"
#include "transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INPUTS]

struct Bound {
    id<MTLResource> _Nullable resource{};
    std::size_t offset{};
    std::uint64_t version{};
    std::uint32_t passed{};
    scheduling_format format{};
};

class Stream {
public:
    auto resource(std::uint32_t role) const -> id<MTLResource> _Nullable {
        const auto found = std::ranges::find(pairs_, role, [](const Pair& pair) static { return pair.content.role; });
        return found != pairs_.end() ? found->held : nil;
    }

    auto clear() -> void { pairs_.clear(); }

private:
    friend class Executor;

    struct Pair {
        scheduling_resource content;
        id<MTLResource> held;
        id<MTLResource> _Nullable spare{};
    };

    std::vector<Pair> pairs_{};
};

struct Operation {
    scheduling_planner _Nullable planner{};
    const void* record;
    scheduling_request request{};
    id<MTLLibrary> _Nullable library{};
    std::span<Bound> resources{};
    std::vector<id<MTLAllocation>> reached{};
    Stream* _Nullable stream{};
    std::function<std::expected<id<MTLResource>, Failure>(const scheduling_resource&, const Shape&)> allocate{};
};

// --- [EXECUTION]

struct Recording {
    std::vector<Step> steps;
    std::shared_ptr<const void> retained;
};

class Executor {
public:
    explicit Executor(std::shared_ptr<Queue> queue, std::uint64_t prepared_limit = 0U);

    auto queue() const -> Queue& { return *queue_; }

    auto steps(std::span<const Operation> operations) const -> std::expected<Recording, Failure>;
    auto prepare(std::span<const Operation> operations) const -> std::expected<double, Failure>;
    auto run(std::span<const Operation> operations, const Submission& submission = {}) const -> std::expected<void, Failure>;
    auto record(std::span<const Operation> operations, scheduling_commands& commands, id<NSObject> _Nullable __strong& retained) const -> std::expected<void, Failure>;

private:
    class Cache;
    class Lowering;

    auto recorded(std::span<const Operation> operations, bool marked) const -> std::expected<Recording, Failure>;
    auto lowered(std::span<const Operation> operations, bool ahead) const -> std::expected<std::shared_ptr<Lowering>, Failure>;

    std::shared_ptr<Queue> queue_;
    std::shared_ptr<Cache> cache_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto refused(const scheduling_refusal& refusal) -> std::unexpected<Failure>;

}

struct graphics_session {
    graphics::scheduling::Executor executor;
};

#pragma clang assume_nonnull end
