#pragma once

#include <Metal/Metal.h>
#include <objc/objc.h>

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
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"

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

struct Gathered {
    std::vector<scheduling::Step> steps{};
    bool prepares MEANING("Holds passes later calls would build on"){};
};

struct Recorder {
    Recorder(std::shared_ptr<scheduling::Queue> through, scheduling_pace paced)
        : queue{std::move(through)}, storing{.memory = queue->memory()}, pace{paced} {}

    Recorder(const Recorder&) = delete;

    std::shared_ptr<scheduling::Queue> queue;
    scheduling::Storing storing;
    scheduling_pace pace;
    std::function<std::expected<void, scheduling::Failure>(std::span<const scheduling::Step>)> send{};
    std::function<std::expected<void, scheduling::Failure>()> land MEANING("Waits for the GPU and settles what it ended, null while a caller holds the commands"){};
    std::deque<Task> tasks{};
    double queued{};
    double done{};

    auto follow(std::shared_ptr<scheduling::Queue> next) -> void {
        storing.memory = next->memory();
        queue = std::move(next);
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

    auto enqueue(const scheduling::Pass& pass) -> void;

    template <auto Plan>
    auto enqueue(const auto& asked, MTLSize extent, const std::map<std::uint32_t, id<MTLResource> _Nullable>& given, const std::map<std::uint32_t, id<MTLResource> _Nullable>& wanted) -> void {
        Planned outputs{};
        encode({.planner = scheduling::planner_of<Plan>, .record = &asked}, outputs, extent, given, wanted);
    }

    template <auto Plan>
    auto run(const auto& asked, MTLSize extent, const std::map<std::uint32_t, id<MTLResource> _Nullable>& given, std::initializer_list<std::uint32_t> roles) -> Planned {
        Planned outputs{};
        encode({.planner = scheduling::planner_of<Plan>, .record = &asked}, outputs, extent, given, {}, roles);
        return outputs;
    }

    auto encode(scheduling::Operation operation,
        Planned& bindings,
        MTLSize extent,
        const std::map<std::uint32_t, id<MTLResource> _Nullable>& given,
        const std::map<std::uint32_t, id<MTLResource> _Nullable>& outputs,
        std::initializer_list<std::uint32_t> allocated = {}) -> void;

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

    template <auto Plan>
    MEANING("Work of one texel of such a run, as its plan weighs its passes") static auto weight(
        const auto& asked, std::initializer_list<std::uint32_t> held, std::initializer_list<std::uint32_t> wanted) -> double {
        return weight(scheduling::Operation{.planner = scheduling::planner_of<Plan>, .record = &asked}, held, wanted);
    }

    static auto weight(const scheduling::Operation& operation, std::initializer_list<std::uint32_t> held, std::initializer_list<std::uint32_t> wanted) -> double;

    auto image(MTLPixelFormat format, MTLSize extent) -> id<MTLTexture>;

    MEANING("Ends the passes so far and settles the tasks before the one that runs, so what they let go of is free. Reading asks for a GPU that answers now") auto wait(bool reads = false) -> void;

    template <typename Item>
    MEANING("Items the passes so far wrote, none where they failed") auto landed(id<MTLBuffer> buffer) -> std::span<const Item> {
        wait(true);
        return data::outcomes::borrowed(storing.outcome ? static_cast<const Item*>(buffer.contents) : nullptr, buffer.length / sizeof(Item));
    }

    // --- [TASKS]

    auto clear() -> void;

    auto restart(std::vector<Task> next) -> void;

    auto add(std::vector<Task> next) -> void;

    MEANING("Runs tasks in batches of most work, each one ended by the GPU before the next begins. The tasks a refused or stopped batch had not settled go back to the front") auto advance(
        double most, id<NSObject> _Nullable backing, Progress progress) -> std::expected<void, scheduling::Failure>;

    MEANING("Runs every task and hands over its passes in place of running them") auto gather() -> std::expected<Gathered, scheduling::Failure>;

private:
    auto batch(double most, id<NSObject> _Nullable backing, const Progress& progress) -> std::expected<void, scheduling::Failure>;
};

}

#pragma clang assume_nonnull end
