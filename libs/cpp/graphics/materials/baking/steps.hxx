#pragma once

// IWYU pragma: begin_exports
#include <array>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <expected>
#include <functional>
#include <initializer_list>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "domain.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
// IWYU pragma: end_exports

#pragma clang assume_nonnull begin

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDING]

struct Planned {
    std::array<scheduling::Bound, std::numeric_limits<std::uint64_t>::digits> bound{};

    auto texture(std::uint32_t role) const -> id<MTLTexture> _Nullable { return static_cast<id<MTLTexture>>(bound[role].resource); }

    auto buffer(std::uint32_t role) const -> id<MTLBuffer> _Nullable { return static_cast<id<MTLBuffer>>(bound[role].resource); }
};

struct Progress {
    std::uint32_t parts{};
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
};

struct Task {
    std::function<void()> run MEANING("Records passes, or adds the tasks it stands for");
    std::function<void()> settled MEANING("Runs once the GPU ended the passes"){[] static {}};
    std::function<void()> undone MEANING("Takes back what later calls would build on, where the GPU never ended them"){};
    double work{};
    bool expands MEANING("Its work is that of the tasks it adds"){};
};

struct Recorder {
    Recorder(std::shared_ptr<scheduling::Queue> through, scheduling_pace paced)
        : queue_{std::move(through)}, storing_{.memory = queue_->memory()}, pace_{scheduling_pace_resolve(paced)} {}

    Recorder(Recorder&&) = delete("the bake and its active tasks refer to this recorder");

    auto storing() [[clang::lifetimebound]] -> scheduling::Storing& { return storing_; }

    auto share() const -> double { return double{pace_.share}; }

    auto running() const -> bool { return active_ != nullptr; }

    auto finished() const -> bool { return tasks_.empty(); }

    auto follow(std::shared_ptr<scheduling::Queue> next) -> void {
        storing_.memory = next->memory();
        queue_ = std::move(next);
    }

    // --- [PASSES]

    struct Buffer {
        std::size_t slot;
        std::optional<scheduling::Range> range;
        std::optional<std::uint32_t> condition;

        Buffer(std::size_t index, std::optional<scheduling::Range> held, std::optional<std::uint32_t> flag = {})
            : slot{index}, range{std::move(held)}, condition{flag} {}

        Buffer(std::size_t index, id<MTLBuffer> _Nullable held, std::optional<std::uint32_t> flag = {})
            : Buffer{index, scheduling::filled(held).transform([](id<MTLBuffer> found) static { return scheduling::Range{.buffer = found}; }), flag} {}
    };

    static auto pass(scheduling::Kernel kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, std::initializer_list<Buffer> buffers, const material_region& constants)
        -> scheduling::Pass;

    auto enqueue(scheduling::Pass pass) -> void;

    template <auto Plan>
    auto run(const auto& asked, MTLSize extent, const std::map<std::uint32_t, id<MTLResource> _Nullable>& given, std::initializer_list<std::uint32_t> roles) -> Planned {
        Planned bindings{};
        encode({.planner = scheduling::planner_of<Plan>, .record = &asked}, bindings, extent, given, {}, scheduling::role_mask(roles));
        return bindings;
    }

    template <auto Plan>
    auto run(const auto& asked, MTLSize extent, const std::map<std::uint32_t, id<MTLResource> _Nullable>& given, const std::map<std::uint32_t, id<MTLResource> _Nullable>& outputs) -> void {
        Planned bindings{};
        encode({.planner = scheduling::planner_of<Plan>, .record = &asked}, bindings, extent, given, outputs, 0U);
    }

    template <auto Plan>
    MEANING("Bytes such a run holds, its results as kept and the most of its scratch at once as working, with the roles in later given by then") static auto footprint(
        const auto& asked, MTLSize extent, const std::map<std::uint32_t, id<MTLResource> _Nullable>& given, std::initializer_list<std::uint32_t> later, std::initializer_list<std::uint32_t> wanted)
        -> Held_bytes {
        return footprint(scheduling::Operation{.planner = scheduling::planner_of<Plan>, .record = &asked}, extent, given, later, wanted);
    }

    static auto footprint(const scheduling::Operation& operation,
        MTLSize extent,
        const std::map<std::uint32_t, id<MTLResource> _Nullable>& given,
        std::initializer_list<std::uint32_t> later,
        std::initializer_list<std::uint32_t> wanted) -> Held_bytes;

    static auto weight(const scheduling::Operation& operation, std::initializer_list<std::uint32_t> held, std::initializer_list<std::uint32_t> wanted) -> double;

    MEANING("Ends the passes so far and settles the tasks before the one that runs, so what they let go of is free. Reading asks for a GPU that answers now") auto wait(bool reads = false) -> void;

    template <typename Item>
    MEANING("Items the passes so far wrote, none where they failed") auto landed(id<MTLBuffer> buffer) -> std::span<const Item> {
        wait(true);
        return data::outcomes::borrowed(storing_.outcome ? static_cast<const Item*>(buffer.contents) : nullptr, buffer.length / sizeof(Item));
    }

    // --- [TASKS]

    auto restart(std::vector<Task> next = {}) -> void;

    auto add(std::vector<Task> next) -> void;

    MEANING("Runs tasks in batches of most work, each one ended by the GPU before the next begins. The tasks a refused or stopped batch had not settled go back to the front") auto advance(
        double most, std::span<const std::shared_ptr<const void>> retained MEANING("Owners of what the tasks read, each command keeps them until it ends"), Progress progress)
        -> std::expected<void, scheduling::Failure>;

    MEANING("Records every task in the caller's commands and tells whether later calls would depend on their results") auto record(scheduling_commands commands, std::shared_ptr<const void> retained)
        -> std::expected<bool, scheduling::Failure>;

private:
    struct Submission;
    std::shared_ptr<scheduling::Queue> queue_;
    scheduling::Storing storing_;
    scheduling_pace pace_;
    Submission* _Nullable active_{};
    std::vector<scheduling::Step> gathered_{};
    std::deque<Task> tasks_{};
    double queued_{};
    double done_{};

    auto send(std::span<scheduling::Step> steps) -> std::expected<void, scheduling::Failure>;
    auto encode(scheduling::Operation operation,
        Planned& bindings,
        MTLSize extent,
        const std::map<std::uint32_t, id<MTLResource> _Nullable>& given,
        const std::map<std::uint32_t, id<MTLResource> _Nullable>& outputs,
        std::uint64_t allocated) -> void;
    auto batch(double most, std::span<const std::shared_ptr<const void>> retained, const Progress& progress) -> std::expected<void, scheduling::Failure>;
};

}

#pragma clang assume_nonnull end
