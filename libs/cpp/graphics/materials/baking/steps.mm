#include "steps.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <iterator>
#include <limits>
#include <ranges>

#include "data/outcomes/borrowed.hpp"

using graphics::scheduling::Argument;
using graphics::scheduling::Bound;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Executor;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Kernel;
using graphics::scheduling::Operation;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::Recording;
using graphics::scheduling::Schedule;
using graphics::scheduling::Step;
using graphics::scheduling::stopped;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto idle_bytes = std::uint64_t{1U};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto work_of(const std::vector<Forming_task>& tasks) -> double { return std::ranges::fold_left(tasks | std::views::transform(&Forming_task::work), 0.0, std::plus{}); }

auto each_of(const std::vector<Forming_task>& tasks, std::function<void()> Forming_task::* act) -> void {
    std::ranges::for_each(tasks | std::views::filter([=](const Forming_task& task) { return static_cast<bool>(task.*act); }), [=](const Forming_task& task) { (task.*act)(); });
}

}

// --- [RECORDING]

auto Recorder::pass(Kernel kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers, const Material_region& constants)
    -> Pass {
    std::vector<Argument> arguments{{.slot = 2U, .value = bytes(constants)}};
    std::ranges::for_each(buffers, [&](const auto& bound) { arguments.insert(arguments.end(), bound.second != nil ? 1U : 0U, Argument{.slot = bound.first, .value = Range{.buffer = bound.second}}); });
    return {
        .kernel = std::move(kernel),
        .grid = MTLSizeMake(tile.width, tile.height, 1U),
        .origin = MTLSizeMake(tile.first.x, tile.first.y, 0U),
        .textures = std::move(textures),
        .arguments = std::move(arguments),
    };
}

auto Recorder::enqueue(const Pass& pass) -> void {
    const Step step{pass};
    storing.outcome = storing.outcome.and_then([&] { return send(std::span{&step, 1UZ}); });
}

auto Recorder::run(scheduling_planner planner,
    const void* asked,
    MTLSize extent,
    const std::map<std::uint32_t, id<MTLResource> _Nullable>& given,
    const std::map<std::uint32_t, id<MTLResource> _Nullable>& wanted) -> Planned {
    constexpr auto most_roles = std::numeric_limits<std::uint64_t>::digits;
    const auto roles = [](std::uint64_t held, const auto& entry) static { return held | std::uint64_t{1U} << entry.first; };
    Planned made{.bound = std::vector<Bound>(most_roles)};
    std::ranges::for_each(std::views::concat(given, wanted), [&](const auto& entry) { made.bound[entry.first].resource = entry.second; });
    const Operation operation{
        .planner = planner,
        .record = asked,
        .request =
            {.width = static_cast<std::uint32_t>(extent.width),
                .height = static_cast<std::uint32_t>(extent.height),
                .held = std::ranges::fold_left(given | std::views::filter([](const auto& entry) static { return entry.second != nil; }), std::uint64_t{}, roles),
                .wanted = std::ranges::fold_left(wanted, std::uint64_t{}, roles)},
        .resources = made.bound
    };
    storing.outcome =
        storing.outcome.and_then([&] { return Executor{queue, idle_bytes}.steps(std::span{&operation, 1UZ}); }).and_then([&](const Recording& recording) { return send(recording.steps); });
    return made;
}

auto Recorder::dispatch(std::string kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::vector<Argument> arguments, double weight, MTLSize origin) -> void {
    arguments.insert(arguments.end(), std::ranges::contains(arguments, 1U, &Argument::slot) ? 0U : 1U, Argument{.slot = 1U, .value = bytes(domain.relief)});
    enqueue({.kernel = {.name = std::move(kernel)}, .grid = grid, .origin = origin, .textures = std::move(textures), .arguments = std::move(arguments), .weight = weight});
}

auto Recorder::image(MTLPixelFormat format, MTLSize extent) -> id<MTLTexture> { return storing.image({.format = format, .extent = extent}); }

auto Recorder::image(MTLPixelFormat format, Texels size) -> id<MTLTexture> { return image(format, MTLSizeMake(static_cast<std::size_t>(size.x), static_cast<std::size_t>(size.y), 1U)); }

// --- [TASKS]

auto Forming_queue::clear() -> void {
    tasks_.clear();
    queued_ = done_ = 0.0;
}

auto Forming_queue::add(std::vector<Forming_task> tasks) -> void {
    queued_ += work_of(tasks);
    tasks_.insert(tasks_.begin(), std::make_move_iterator(tasks.begin()), std::make_move_iterator(tasks.end()));
}

auto Forming_queue::restart(std::vector<Forming_task> tasks) -> void {
    clear();
    add(std::move(tasks));
}

// --- [ADVANCING]

auto Forming_queue::tell(const Progress& progress, double work, double most) const -> void {
    const auto share = tasks_.empty() ? most : std::min(most, (done_ + work) / std::max(queued_, 1.0));
    std::ranges::for_each(data::outcomes::borrowed(progress.share), [&](double& into) { std::atomic_ref{into}.store(share, std::memory_order_relaxed); });
}

auto Forming_queue::batch(const Program& program, double piece, const Progress& progress) -> std::expected<void, Failure> {
    std::vector<Forming_task> taken{};
    double work{};
    const auto run = [&] {
        const auto& task = taken.emplace_back(std::move(tasks_.front()));
        tasks_.pop_front();
        queued_ -= task.expands ? task.work : 0.0;
        task.run();
        work += task.expands ? 0.0 : task.work;
        tell(progress, work, std::nextafter(1.0, 0.0));
        return recorder_.storing.outcome;
    };
    const auto take = [&] -> std::expected<void, Failure> { return stopped(data::outcomes::borrowed(progress.cancelled)) ? failure(Cause::cancelled, "the caller stopped the work") : run(); };
    const auto ready = [&] { return !tasks_.empty() && work < piece && !tasks_.front().alone && (taken.empty() || !tasks_.front().waits); };
    const auto form = [&](Schedule& schedule) {
        recorder_.send = [&schedule](std::span<const Step> steps) { return schedule.run(steps); };
        return repeated(ready, take);
    };
    const auto settle = [&] {
        each_of(taken, &Forming_task::settled);
        owner_.settle();
        done_ += std::exchange(work, 0.0);
        tell(progress, 0.0, 1.0);
    };
    const auto restore = [&] {
        each_of(taken, &Forming_task::undone);
        auto again = taken | std::views::filter([](const Forming_task& task) static { return !task.expands; }) | std::ranges::to<std::vector>();
        owner_.stop();
        tasks_.insert(tasks_.begin(), std::make_move_iterator(again.begin()), std::make_move_iterator(again.end()));
    };
    auto outcome = program.library->queue->submit(form, {.pace = pace_, .retained = program.backing, .cancelled = progress.cancelled});
    outcome ? settle() : outcome.error().cause == Cause::cancelled ? restore() : owner_.forget();
    return outcome;
}

auto Forming_queue::lone(const Progress& progress) -> std::expected<void, Failure> {
    const auto task = std::move(tasks_.front());
    tasks_.pop_front();
    const auto outcome = task.alone({.parts = progress.parts != 0U ? 1U : 0U, .cancelled = progress.cancelled, .share = nullptr});
    const auto passed = [&](bool whole) {
        std::ranges::for_each(whole ? std::nullopt : std::optional{task}, [this](const Forming_task& again) { tasks_.push_front(again); });
        done_ += whole ? task.work : 0.0;
        tell(progress, 0.0, 1.0);
    };
    const auto refused = [&](const Failure& cause) { cause.cause == Cause::cancelled ? tasks_.push_front(task) : owner_.forget(); };
    outcome ? passed(*outcome) : refused(outcome.error());
    return outcome.transform([](bool) static {});
}

auto Forming_queue::advance(const Program& program, double piece, Progress progress) -> std::expected<void, Failure> {
    std::uint32_t parts{};
    return repeated([&] { return !tasks_.empty() && (progress.parts == 0U || parts < progress.parts); },
        [&] { return (tasks_.front().alone ? lone(progress) : batch(program, piece, progress)).transform([&] { ++parts; }); });
}

auto Forming_queue::gather() -> std::expected<bool, Failure> {
    bool lasting{};
    const auto run = [&] {
        const auto task = std::move(tasks_.front());
        tasks_.pop_front();
        task.run();
        lasting = lasting || task.lasts;
        return recorder_.storing.outcome;
    };
    const auto take = [&]() -> std::expected<void, Failure> {
        const bool reads = tasks_.front().waits || tasks_.front().alone;
        return reads ? failure(Cause::unsupported, "a step reads what an earlier one measured, and nothing comes back from a command the caller still holds. Do it without a command buffer first")
                     : run();
    };
    return repeated([this] { return !tasks_.empty(); }, take).transform([&] { return lasting; });
}

}
