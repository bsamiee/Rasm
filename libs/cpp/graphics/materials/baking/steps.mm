#include "steps.hxx"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <numeric>
#include <ranges>

#include "data/outcomes/borrowed.hxx"
#include "graphics/materials/library.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Kernel;
using graphics::scheduling::Operation;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::role_mask;
using graphics::scheduling::Schedule;
using graphics::scheduling::stopped;

namespace graphics::materials {

// --- [TYPES] ---------------------------------------------------------------------------

struct Recorder::Submission {
    Recorder& recorder;
    Schedule& schedule;
    std::deque<Task>& taken;

    Submission(Recorder& into [[clang::lifetimebound]], Schedule& through [[clang::lifetimebound]], std::deque<Task>& held [[clang::lifetimebound]])
        : recorder{into}, schedule{through}, taken{held} {
        recorder.active_ = this;
    }

    Submission(const Submission&) = delete;

    ~Submission() { recorder.active_ = nullptr; }
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ROLES]

auto held_roles(const std::map<std::uint32_t, id<MTLResource> _Nullable>& given) -> std::uint64_t {
    return role_mask(given | std::views::filter([](const auto& entry) static { return entry.second != nil; }) | std::views::keys);
}

auto request_over(MTLSize extent, std::uint64_t held, std::uint64_t wanted) -> scheduling_request {
    return {.width = static_cast<std::uint32_t>(extent.width), .height = static_cast<std::uint32_t>(extent.height), .held = held, .wanted = wanted};
}

// --- [PLANS]

struct Laid_plan {
    std::vector<std::byte> storage;
    scheduling_plan plan;
};

auto laid(const Operation& operation, const scheduling_request& request) -> Laid_plan {
    const auto written = [&](std::span<std::byte> room) { return operation.planner(operation.record, &request, room.data(), room.size(), nullptr); };
    std::vector<std::byte> storage(written({}));
    const auto size = storage.empty() ? 0UZ : written(storage);
    const auto plan =
        size >= sizeof(scheduling_plan) && size <= storage.size() ? *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))) : scheduling_plan{};
    return {.storage = std::move(storage), .plan = plan};
}

// --- [SEQUENCING]

auto settle(std::deque<Task>& taken, std::size_t count) -> void {
    std::ranges::for_each(std::views::indices(count), [&](std::size_t) {
        taken.front().settled();
        taken.pop_front();
    });
}

template <std::predicate Remains, std::invocable Advance>
auto repeated(Remains remains, Advance advance) -> std::expected<void, Failure> {
    std::expected<void, Failure> outcome{};
    while (outcome && std::invoke(remains)) {
        outcome = std::invoke(advance);
    }
    return outcome;
}

}

// --- [PASSES]

auto Recorder::pass(Kernel kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, std::initializer_list<Buffer> buffers, const material_region& constants) -> Pass {
    std::vector<Argument> arguments{};
    arguments.reserve(buffers.size() + 1U);
    arguments.push_back({.slot = 2U, .value = bytes(constants)});
    std::ranges::for_each(buffers, [&](const Buffer& bound) {
        std::ranges::for_each(bound.range, [&](const Range& range) {
            arguments.push_back({.slot = bound.slot, .value = range});
            std::ranges::for_each(bound.condition, [&](std::uint32_t index) { kernel.constants.push_back({.index = index, .value = 1U, .type = scheduling_constant_type_bool}); });
        });
    });
    return {
        .kernel = std::move(kernel),
        .grid = {.width = tile.width, .height = tile.height, .depth = 1U},
        .origin = {.width = tile.first.x, .height = tile.first.y, .depth = 0U},
        .textures = std::move(textures),
        .arguments = std::move(arguments),
    };
}

auto Recorder::enqueue(Pass pass) -> void {
    scheduling::Step step{std::move(pass)};
    storing_.outcome = storing_.outcome.and_then([&] { return send(std::span{&step, 1UZ}); });
}

auto Recorder::send(std::span<scheduling::Step> steps) -> std::expected<void, Failure> {
    const auto collect = [&] -> std::expected<void, Failure> {
        gathered_.append_range(steps | std::views::as_rvalue);
        return {};
    };
    return running() ? active_->schedule.run(steps) : collect();
}

auto Recorder::encode(Operation operation,
    Planned& bindings,
    MTLSize extent,
    const std::map<std::uint32_t, id<MTLResource> _Nullable>& given,
    const std::map<std::uint32_t, id<MTLResource> _Nullable>& outputs,
    std::uint64_t allocated) -> void {
    operation.resources = bindings.bound;
    std::ranges::for_each(std::views::concat(given, outputs), [&](const auto& entry) { bindings.bound[entry.first].resource = entry.second; });
    operation.request = request_over(extent, held_roles(given), role_mask(outputs | std::views::keys) | allocated);
    storing_.outcome = storing_.outcome.and_then([&] { return queue_->steps(std::span{&operation, 1UZ}); }).and_then([this](std::vector<scheduling::Step> steps) { return send(steps); });
}

auto Recorder::footprint(const Operation& operation,
    MTLSize extent,
    const std::map<std::uint32_t, id<MTLResource> _Nullable>& given,
    std::initializer_list<std::uint32_t> later,
    std::initializer_list<std::uint32_t> wanted) -> Held_bytes {
    const auto request = request_over(extent, held_roles(given) | role_mask(later), role_mask(wanted));
    const auto [storage, plan] = laid(operation, request);
    const auto resources = data::outcomes::borrowed(plan.resources, plan.resource_count);
    const auto passes = data::outcomes::borrowed(plan.passes, plan.pass_count);
    std::vector<std::pair<std::size_t, std::size_t>> alive(resources.size() + 1U, std::pair{passes.size(), 0UZ});
    std::ranges::for_each(std::views::enumerate(passes), [&](const auto& entry) {
        const auto& [index, pass] = entry;
        const auto at = static_cast<std::size_t>(index);
        std::ranges::for_each(data::outcomes::borrowed(pass.arguments, pass.argument_count), [&](const scheduling_argument& argument) {
            auto& [first, last] = alive[argument.resource];
            first = std::min(first, at);
            last = at;
        });
    });
    const auto size_of = [](const scheduling_resource& content) static {
        const auto levels = (1.0 - std::ldexp(1.0, -2 * static_cast<int>(std::max(content.levels, 1U)))) * 4.0 / 3.0;
        const auto texels = static_cast<double>(content.extent[0]) * content.extent[1] * std::max(content.extent[2], 1U) * levels;
        return static_cast<double>(content.bytes) + texels * static_cast<double>(texel_bytes(static_cast<MTLPixelFormat>(content.format)));
    };
    const auto kept = [&](const scheduling_resource& content) { return content.source == scheduling_source_caller && scheduling::includes(request.wanted & ~request.held, content.role); };
    std::vector<double> working(passes.size() + 1U);
    const auto active = [&](std::size_t index) { return resources[index].source == scheduling_source_scratch && alive[index + 1U].first < passes.size(); };
    std::ranges::for_each(std::views::indices(resources.size()) | std::views::filter(active), [&](std::size_t index) {
        const auto [first, last] = alive[index + 1U];
        const auto size = size_of(resources[index]);
        working[first] += size;
        working[last + 1U] -= size;
    });
    std::partial_sum(working.begin(), working.end(), working.begin());
    return {.kept = std::ranges::fold_left(resources | std::views::filter(kept) | std::views::transform(size_of), 0.0, std::plus{}), .working = std::ranges::max(working)};
}

auto Recorder::weight(const Operation& operation, std::initializer_list<std::uint32_t> held, std::initializer_list<std::uint32_t> wanted) -> double {
    const auto [storage, plan] = laid(operation, {.width = 1U, .height = 1U, .held = role_mask(held), .wanted = role_mask(wanted)});
    return std::ranges::fold_left(data::outcomes::borrowed(plan.passes, plan.pass_count), 0.0, [](double sum, const scheduling_pass& pass) static { return sum + static_cast<double>(pass.weight); });
}

auto Recorder::wait(bool reads) -> void {
    const auto ended = [&] -> std::expected<void, Failure> {
        return running() ? active_->schedule.wait().transform([&] { settle(active_->taken, active_->taken.size() - 1U); })
               : reads   ? failure(Cause::unsupported, "a step reads what an earlier one measured, and nothing comes back from a command the caller still holds. Do it without a command buffer first")
                         : std::expected<void, Failure>{};
    };
    storing_.outcome = storing_.outcome.and_then(ended);
}

// --- [TASKS]

auto Recorder::restart(std::vector<Task> next) -> void {
    gathered_.clear();
    tasks_.clear();
    queued_ = done_ = 0.0;
    add(std::move(next));
}

auto Recorder::add(std::vector<Task> next) -> void {
    queued_ += std::ranges::fold_left(next | std::views::transform(&Task::work), 0.0, std::plus{});
    tasks_.insert_range(tasks_.begin(), next | std::views::as_rvalue);
}

auto Recorder::advance(double most, std::span<const std::shared_ptr<const void>> retained, Progress progress) -> std::expected<void, Failure> {
    std::uint32_t parts{};
    return repeated([&] { return !finished() && (progress.parts == 0U || parts < progress.parts); }, [&] { return batch(most, retained, progress).transform([&] { ++parts; }); });
}

auto Recorder::batch(double most, std::span<const std::shared_ptr<const void>> retained, const Progress& progress) -> std::expected<void, Failure> {
    std::deque<Task> taken{};
    double work{};
    const auto work_of = [](const Task& task) static { return task.expands ? 0.0 : task.work; };
    const auto tell = [&](bool settled) {
        const auto share = settled ? 1.0 : std::min(std::nextafter(1.0, 0.0), done_ / std::max(queued_, 1.0));
        std::ranges::for_each(data::outcomes::borrowed(progress.share), [&](double& into) { std::atomic_ref{into}.store(share, std::memory_order_relaxed); });
    };
    const auto take = [&] -> std::expected<void, Failure> {
        const auto& task = taken.emplace_back(std::move(tasks_.front()));
        tasks_.pop_front();
        queued_ -= task.expands ? task.work : 0.0;
        task.run();
        const auto amount = work_of(task);
        work += amount;
        done_ += amount;
        tell(false);
        return storing_.outcome;
    };
    const auto form = [&](Schedule& schedule) {
        const Submission submission{*this, schedule, taken};
        return repeated(
            [&] { return !finished() && work < most; }, [&] { return stopped(data::outcomes::borrowed(progress.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work") : take(); });
    };
    const auto finish = [&] {
        settle(taken, taken.size());
        tell(finished());
    };
    const auto restore = [&](const Failure& refusal) -> std::expected<void, Failure> {
        std::ranges::for_each(taken | std::views::filter([](const Task& task) static { return static_cast<bool>(task.undone); }), [](const Task& task) static { task.undone(); });
        done_ -= std::ranges::fold_left(taken | std::views::transform(work_of), 0.0, std::plus{});
        std::erase_if(taken, [](const Task& task) static { return task.expands; });
        tasks_.insert_range(tasks_.begin(), taken | std::views::as_rvalue);
        storing_.outcome = {};
        return std::unexpected{refusal};
    };
    return queue_->submit(form, {.pace = pace_, .retained = retained, .cancelled = progress.cancelled}).transform(finish).or_else(restore);
}

auto Recorder::record(scheduling_commands commands, std::shared_ptr<const void> retained) -> std::expected<bool, Failure> {
    bool prepares{};
    const auto take = [&] {
        const auto task = std::move(tasks_.front());
        tasks_.pop_front();
        task.run();
        prepares = prepares || task.undone;
        return storing_.outcome;
    };
    const auto encoded = [&] {
        const auto refused = [](Failure refusal) static {
            refusal.message += refusal.cause == Cause::unsupported ? ". Write the window without a command buffer, which runs it in parts and measures every stage" : "";
            return refusal;
        };
        commands.longest = double{pace_.command};
        const auto steps = std::exchange(gathered_, {});
        return queue_->encode(steps, commands, std::move(retained)).outcome.transform([&] { return prepares; }).transform_error(refused);
    };
    return repeated([this] { return !finished(); }, take).and_then(encoded);
}

}
