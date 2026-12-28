#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "domain.hpp"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDING]

struct Planned {
    std::vector<scheduling::Bound> bound;

    auto texture(std::uint32_t role) const -> id<MTLTexture> _Nullable { return static_cast<id<MTLTexture>>(bound[role].resource); }

    auto buffer(std::uint32_t role) const -> id<MTLBuffer> _Nullable { return static_cast<id<MTLBuffer>>(bound[role].resource); }
};

struct Recorder {
    Recorder(const Domain& over, std::shared_ptr<scheduling::Queue> through)
        : domain{over}, queue{std::move(through)}, storing{.memory = queue->memory()} {}

    Recorder(const Recorder&) = delete;

    const Domain& domain;
    std::shared_ptr<scheduling::Queue> queue;
    scheduling::Storing storing;
    std::function<std::expected<void, scheduling::Failure>(std::span<const scheduling::Step>)> send{};

    auto follow(std::shared_ptr<scheduling::Queue> next) -> void {
        storing.memory = next->memory();
        queue = std::move(next);
    }

    static auto pass(
        scheduling::Kernel kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers, const Material_region& constants)
        -> scheduling::Pass;

    auto enqueue(const scheduling::Pass& pass) -> void;

    template <auto Plan>
    auto run(const auto& asked, MTLSize extent, const std::map<std::uint32_t, id<MTLResource> _Nullable>& given, const std::map<std::uint32_t, id<MTLResource> _Nullable>& wanted) -> Planned {
        return run(scheduling::Operation{.planner = scheduling::planner_of<Plan>, .record = &asked}, extent, given, wanted);
    }

    auto run(scheduling::Operation operation, MTLSize extent, const std::map<std::uint32_t, id<MTLResource> _Nullable>& given, const std::map<std::uint32_t, id<MTLResource> _Nullable>& wanted)
        -> Planned;

    auto dispatch(std::string kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::vector<scheduling::Argument> arguments, double weight = 1.0, MTLSize origin = {}) -> void;

    auto image(MTLPixelFormat format, MTLSize extent) -> id<MTLTexture>;

    auto image(MTLPixelFormat format, Texels size) -> id<MTLTexture>;
};

// --- [TASKS]

struct Progress {
    std::uint32_t parts{};
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
};

struct Forming_task {
    std::function<void()> run{};
    std::function<void()> settled{};
    std::function<void()> undone{};
    std::function<std::expected<bool, scheduling::Failure>(Progress)> alone{};
    double work{};
    bool expands{};
    bool lasts{};
    bool waits{};
};

struct Forming_owner {
    std::function<void()> settle;
    std::function<void()> stop;
    std::function<void()> forget;
};

class Forming_queue {
public:
    Forming_queue(Recorder& into, scheduling_pace paced, Forming_owner holder)
        : recorder_{into}, pace_{paced}, owner_{std::move(holder)} {}

    Forming_queue(const Forming_queue&) = delete;

    auto empty() const -> bool { return tasks_.empty(); }

    auto clear() -> void;

    auto restart(std::vector<Forming_task> tasks) -> void;

    auto add(std::vector<Forming_task> tasks) -> void;

    auto advance(const Program& program, double piece, Progress progress) -> std::expected<void, scheduling::Failure>;

    auto gather() -> std::expected<bool, scheduling::Failure>;

private:
    auto tell(const Progress& progress, double work, double most) const -> void;
    auto batch(const Program& program, double piece, const Progress& progress) -> std::expected<void, scheduling::Failure>;
    auto lone(const Progress& progress) -> std::expected<void, scheduling::Failure>;

    Recorder& recorder_;
    scheduling_pace pace_;
    Forming_owner owner_;
    std::deque<Forming_task> tasks_{};
    double queued_{};
    double done_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::predicate Remains, std::invocable Advance>
auto repeated(Remains remains, Advance advance) -> std::expected<void, scheduling::Failure> {
    std::expected<void, scheduling::Failure> outcome{};
    while (outcome && std::invoke(remains)) {
        outcome = std::invoke(advance);
    }
    return outcome;
}

}

#pragma clang assume_nonnull end
