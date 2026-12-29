#include "world.hxx"

#include <atomic>
#include <cmath>
#include <format>
#include <iterator>
#include <limits>
#include <new>
#include <set>
#include <variant>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/simulation/interface_digest.h"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::Opening;
using graphics::scheduling::Queue;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::valid;

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STORAGE]

Pool::Pool(scheduling::Memory memory)
    : memory_{std::move(memory)}, registration_{memory_, {.context = this, .release = [](void* context) static noexcept { static_cast<Pool*>(context)->trim(0U); }}} {}

auto Pool::resource(const scheduling_resource& content, const Shape& shape, const std::shared_ptr<Lease>& lease) -> std::expected<id<MTLResource>, Failure> {
    const bool buffered = content.kind == scheduling_resource_kind_buffer;
    const auto& [width, height, depth] = shape.extent;
    const auto kind = buffered ? Kind{.extent = {content.bytes}} : Kind{.extent = {width, height, depth, shape.levels, shape.slices}, .format = shape.format, .usage = shape.usage, .type = shape.type};
    const auto made = [&] {
        constexpr auto erased = [](id<MTLResource> held) static { return held; };
        return buffered ? scheduling::buffer(memory_, content.bytes, MTLResourceStorageModeShared).transform(erased) : scheduling::texture(memory_, shape).transform(erased);
    };
    const auto taken = [&](Entry& entry) {
        entry.lease = lease;
        entry.turn = turn_;
        lease->bytes += entry.resource.allocatedSize;
        return entry.resource;
    };
    const auto idle = [&]()->id<MTLResource> _Nullable {
        const std::unique_lock held{access_};
        auto& alike = entries_[kind];
        const auto found = std::ranges::find_if(alike, [](const Entry& entry) static { return entry.lease.expired(); });
        return found != alike.end() ? taken(*found) : nil;
    }
    ();
    return idle != nil ? std::expected<id<MTLResource>, Failure>{idle} : made().transform([&](id<MTLResource> fresh) {
        const std::unique_lock held{access_};
        return taken(entries_[kind].emplace_back(Entry{.resource = fresh}));
    });
}

auto Pool::lease(id<MTLAllocation> named) const -> std::optional<std::weak_ptr<const Lease>> {
    const std::unique_lock held{access_};
    auto alike = entries_ | std::views::values | std::views::join;
    const auto found = std::ranges::find_if(alike, [named](const Entry& entry) { return entry.resource == named; });
    return found != alike.end() ? std::optional{(*found).lease} : std::nullopt;
}

auto Pool::trim(std::uint64_t rest) -> void {
    std::list<Entry> idle;
    const std::unique_lock held{access_};
    ++turn_;
    std::ranges::for_each(entries_ | std::views::values, [&](std::list<Entry>& alike) {
        std::ranges::for_each(alike, [&](Entry& entry) { entry.turn = entry.lease.expired() ? entry.turn : turn_; });
        const auto expired = std::ranges::partition(alike, [&](const Entry& entry) { return turn_ - entry.turn <= rest; });
        idle.splice(idle.end(), alike, expired.begin(), expired.end());
    });
    std::erase_if(entries_, [](const auto& alike) static { return alike.second.empty(); });
}

// --- [PLANS]

auto request_of(std::span<const scheduling::Bound> resources, std::uint64_t wanted) -> scheduling_request {
    const auto held = std::ranges::fold_left(std::views::enumerate(resources), std::uint64_t{}, [](std::uint64_t bits, const auto& row) static {
        const auto& [role, bound] = row;
        return bits | (bound.resource != nil ? roles(static_cast<std::uint32_t>(role)) : 0U);
    });
    return {.held = held & ~wanted, .wanted = wanted};
}

auto accepted(const scheduling::Operation& operation) -> std::expected<std::optional<std::int64_t>, Failure> {
    constexpr auto usual_bytes = 1UZ << 16U;
    scheduling_refusal refusal{};
    auto request = operation.request;
    request.kept = std::numeric_limits<std::uint64_t>::max();
    std::vector<std::byte> storage(usual_bytes);
    const auto ask = [&] { return operation.planner(operation.record, &request, storage.data(), storage.size(), &refusal); };
    const auto needed = ask();
    storage.resize(std::max(needed, usual_bytes));
    const auto stated = needed > usual_bytes ? ask() : needed;
    const auto remembered = [&] {
        scheduling_plan plan{};
        std::ranges::copy(std::span{storage}.first(sizeof(plan)), std::as_writable_bytes(std::span{&plan, 1UZ}).begin());
        return plan.earlier != 0U ? std::optional{std::int64_t{plan.earlier} - 1} : std::nullopt;
    };
    return stated > 0U ? std::expected<std::optional<std::int64_t>, Failure>{remembered()} : scheduling::refused(refusal);
}

auto Step::run(scheduling::Operation operation, scheduling::Stream frames) -> std::expected<Results, Failure> {
    const auto lease = std::make_shared<Lease>();
    operation.stream = &frames;
    operation.allocate = [&](const scheduling_resource& content, const Shape& shape) { return pool.get().resource(content, shape, lease); };
    return queue.get()
        .steps(std::span{&operation, 1UZ})
        .and_then([&](const scheduling::Recording& recording) {
            lease->bytes = std::ranges::fold_left(recording.steps, lease->bytes, [&](std::size_t total, const scheduling::Step& command) {
                const auto mapping = std::get_if<scheduling::Mapping>(&command);
                const bool kept = mapping != nullptr && std::ranges::contains(frames.pairs(), mapping->texture, &scheduling::Stream::Pair::held);
                return kept ? total + mapping->heap.size : total;
            });
            retained.get().push_back(recording.retained);
            return schedule.get().run(recording.steps);
        })
        .transform([&] {
            std::vector made(std::from_range, operation.resources);
            std::ranges::for_each(std::views::indices(made.size()),
                [&](std::size_t role) { made[role] = scheduling::includes(operation.request.held, static_cast<std::uint32_t>(role)) ? scheduling::Bound{} : made[role]; });
            bytes += lease->bytes;
            return Results{.frames = std::move(frames), .made = std::move(made), .lease = lease};
        });
}

// --- [MEMBERS]

Member::~Member() = default;

// --- [SCENES]

auto Member::scene_at(std::int64_t frame) const -> const Scene_entry& {
    const auto next = scenes_.upper_bound(frame);
    return (next == scenes_.begin() ? next : std::prev(next))->second;
}

auto Member::join(std::int64_t frame, Scene_entry first) -> void {
    made_ = frame;
    spent_ = frame - 1;
    change(frame, std::move(first));
}

auto Member::opens(std::int64_t standing, std::int64_t target) const -> std::int64_t { return std::max(made_, target > standing && states_.contains(standing) ? standing + 1 : standing); }

auto Member::change(std::int64_t frame, Scene_entry next) -> void {
    const auto sizes = [](const Needs& needs) static {
        return needs.named | std::views::transform([](const Named& row) static {
            return row.lease != nullptr ? std::pair{static_cast<const void*>(row.lease.get()), row.lease->bytes}
                                        : std::pair{(__bridge const void*)row.allocation, std::size_t{row.allocation.allocatedSize}};
        }) | std::ranges::to<std::map>();
    };
    const auto later = scenes_.lower_bound(frame);
    const auto held = later != scenes_.end() && later->first == frame ? std::optional{later->second} : std::nullopt;
    const auto before = later != scenes_.begin() ? sizes(*std::prev(later)->second.needs) : std::map<const void*, std::size_t>{};
    auto entry = held ? joined(*held, next) : std::move(next);
    entry.bytes = std::ranges::fold_left(sizes(*entry.needs), entry.bytes, [&](std::size_t bytes, const auto& kept) { return bytes + (before.contains(kept.first) ? 0U : kept.second); });
    brought_ = std::ranges::fold_left(later, scenes_.end(), brought_ + entry.bytes, [](std::size_t bytes, const auto& gone) static { return bytes - gone.second.bytes; });
    scenes_.erase(later, scenes_.end());
    scenes_.emplace(frame, std::move(entry));
}

auto Member::followed(std::int64_t first) const -> std::vector<std::shared_ptr<const Member>> {
    const auto next = scenes_.upper_bound(first);
    std::vector<std::shared_ptr<const Member>> found{};
    std::ranges::for_each(next != scenes_.begin() ? std::prev(next) : next, scenes_.end(), [&](const auto& entry) { found.append_range(entry.second.needs->followed); });
    return found;
}

auto Member::oldest(std::int64_t present) const -> std::optional<std::int64_t> {
    const bool past = scenes_.size() > 1U && std::next(scenes_.begin())->first <= present;
    return past ? std::optional{scenes_.begin()->first} : std::nullopt;
}

auto Member::forget() -> std::size_t {
    const auto freed = scenes_.begin()->second.bytes;
    brought_ -= freed;
    scenes_.erase(scenes_.begin());
    forgotten_ = true;
    return freed;
}

// --- [STATES]

auto Member::state(std::int64_t frame) const -> std::shared_ptr<const void> {
    const auto found = states_.find(frame);
    return found != states_.end() ? found->second.held : nullptr;
}

auto Member::start(std::int64_t needed) const -> Start {
    const auto later = states_.upper_bound(needed);
    const auto recalled = [&](this const auto& self, std::int64_t frame, double left) -> std::optional<std::int64_t> {
        const auto next = scenes_.upper_bound(frame);
        const auto opened = next != scenes_.begin() ? std::prev(next)->first : made_;
        const auto reached = [&](std::int64_t memory) {
            const auto wanted = left * static_cast<double>(memory);
            const auto held = static_cast<double>(frame + 1 - opened);
            return wanted > held && opened > made_ ? self(opened - 1, left - (held / static_cast<double>(memory))) : std::optional{frame - 1 - static_cast<std::int64_t>(std::ceil(wanted))};
        };
        return forgot(frame) ? std::nullopt : scene_at(frame).needs->memory.and_then(reached);
    };
    const auto first = recalled(needed, 1.0);
    const Start blank = first ? Start{.frame = *first, .settled = needed} : Start{.frame = made_, .settled = made_};
    const auto kept = later != states_.begin() ? std::optional{std::prev(later)->first} : std::nullopt;
    return kept && *kept > blank.frame ? Start{.frame = *kept, .settled = *kept} : blank;
}

auto Member::solvable(std::int64_t first, std::int64_t last) const -> bool {
    return std::ranges::all_of(
        std::views::iota(first, last + 1), [&](std::int64_t frame) { return states_.contains(frame) || (!forgot(frame) && (!scene_at(frame).needs->passing || frame > spent_ || frame < made_)); });
}

auto Member::lost() const -> std::optional<std::int64_t> {
    const auto last = std::max(spent_, forgotten_ ? scenes_.begin()->first - 1 : made_ - 1);
    return last >= made_ ? std::optional{last} : std::nullopt;
}

auto Member::cut(std::int64_t first) -> void {
    states_.erase(states_.lower_bound(first), states_.end());
    spent_ = std::min(spent_, first - 1);
}

auto Member::weight(std::int64_t spacing, const Present& present) const -> std::size_t {
    return std::ranges::fold_left(
        states_, 0UZ, [&](std::size_t sum, const auto& entry) { return sum + (present.keeps(entry.first, spacing) && !present.free(entry.first) ? entry.second.bytes : 0U); });
}

auto Member::thin(std::int64_t spacing, const Present& present) -> void {
    std::erase_if(states_, [&](const auto& entry) { return !present.keeps(entry.first, spacing); });
}

auto Member::retire() -> void {
    running_ = {};
    states_.clear();
    scenes_.clear();
}

// --- [STEPS]

auto Member::reach(Step& step, std::optional<std::int64_t> opening) -> std::expected<void, Failure> {
    const auto frame = step.moment.frame;
    const auto found = states_.find(frame);
    const auto before = opening ? nullptr : running_.state.held;
    settled_ = opening.value_or(settled_);
    step.begins = opening || scenes_.contains(frame);
    return (found != states_.end() ? std::expected<State_entry, Failure>{found->second} : solved(step, scene_at(frame), before)).transform([&](State_entry state) {
        running_ = {.frame = frame, .state = std::move(state)};
    });
}

auto Member::keep() -> std::expected<void, Failure> {
    const auto frame = running_.frame;
    return checked(running_.state.held).transform([&] {
        std::ranges::for_each(std::views::repeat(running_.state, frame >= settled_ ? 1 : 0), [&](const State_entry& kept) { states_.emplace(frame, kept); });
        spent_ = scene_at(frame).needs->passing ? std::max(spent_, frame) : spent_;
    });
}

// --- [MEMBERSHIP]

auto World::lease(Needs& needs) const -> std::expected<void, Failure> {
    return each(needs.named, [&](Named& row) {
        const auto entry = pool_.lease(row.allocation);
        row.lease = entry ? entry->lock() : nullptr;
        return valid(
            {{.holds = !entry || row.lease != nullptr,
                .cause = Cause::missing,
                .reason = "names a result of a frame that was let go before the scene took it, so another frame may stand in it",
                .control = row.member}});
    });
}

auto World::absorb(std::int64_t target) -> void {
    const auto taken = [&] {
        const std::unique_lock held{access_};
        return std::exchange(pending_, {});
    };
    std::ranges::for_each(taken(), [&](const std::function<void(std::int64_t)>& work) { work(target); });
    prune();
}

auto World::changed(std::uint64_t order, std::int64_t frame) -> void {
    const auto affected = iterate(std::set{order}, [&](const std::set<std::uint64_t>& held) {
        auto next = held;
        const auto follows = [&](const std::shared_ptr<Member>& reader) {
            return std::ranges::any_of(reader->followed(frame), [&](const std::shared_ptr<const Member>& read) { return held.contains(read->order()); });
        };
        next.insert_range(members_ | std::views::filter(follows) | std::views::transform(&Member::order));
        return next.size() > held.size() ? std::optional{std::move(next)} : std::nullopt;
    });
    std::ranges::for_each(
        members_ | std::views::filter([&](const std::shared_ptr<Member>& held) { return affected.contains(held->order()); }), [&](const std::shared_ptr<Member>& held) { held->cut(frame); });
}

auto World::prune() -> void {
    const std::unique_lock held{access_};
    const auto remove = [&](const std::set<std::uint64_t>& released) {
        const auto owned = [&](std::uint64_t order) { return !released.contains(order); };
        const auto needed = iterate(members_ | std::views::transform(&Member::order) | std::views::filter(owned) | std::ranges::to<std::set>(), [&](const std::set<std::uint64_t>& read) {
            auto next = read;
            std::ranges::for_each(members_ | std::views::filter([&](const std::shared_ptr<Member>& reader) { return read.contains(reader->order()); }),
                [&](const std::shared_ptr<Member>& reader) { next.insert_range(reader->followed(std::numeric_limits<std::int64_t>::min()) | std::views::transform(&Member::order)); });
            return next.size() > read.size() ? std::optional{std::move(next)} : std::nullopt;
        });
        const auto gone = std::ranges::stable_partition(members_, [&](const std::shared_ptr<Member>& member) { return needed.contains(member->order()); });
        const auto published = borrowed(published_.get()).transform([&](const Frame& frame) {
            auto left = frame;
            std::erase_if(left.states, [&](const auto& state) { return !needed.contains(state.first); });
            return std::make_shared<const Frame>(std::move(left));
        });
        std::ranges::for_each(gone, &Member::retire);
        members_.erase(gone.begin(), gone.end());
        released_ = members_ | std::views::transform(&Member::order) | std::views::filter(std::not_fn(owned)) | std::ranges::to<std::set>();
        published_ = published.value_or(nullptr);
        pool_.trim(0U);
    };
    std::ranges::for_each(std::views::repeat(released_, pending_.empty() && !released_.empty() ? 1 : 0), remove);
}

auto World::release(std::uint64_t order) -> void {
    const auto noted = [&] {
        const std::unique_lock held{access_};
        released_.insert(order);
    };
    noted();
    const std::unique_lock idle{solving_, std::try_to_lock};
    std::ranges::for_each(std::views::repeat(std::ref(*this), idle.owns_lock() ? 1 : 0), &World::prune);
}

// --- [HISTORY]

auto World::horizon() const -> std::int64_t {
    const auto lost = std::ranges::fold_left(members_ | std::views::transform(&Member::lost), std::optional<std::int64_t>{}, std::ranges::max);
    const auto whole = [&](std::int64_t frame) {
        return std::ranges::all_of(members_, [&](const std::shared_ptr<Member>& member) { return member->made() > frame || member->state(frame) != nullptr; });
    };
    const auto earliest = [&](std::int64_t least) { return std::ranges::min(members_, {}, &Member::made)->first_whole(least, whole).value_or(standing_); };
    return lost.transform(earliest).value_or(0);
}

auto World::settle(const Present& present) -> void {
    constexpr std::uint64_t rest = 4;
    constexpr auto never = std::numeric_limits<std::int64_t>::max();
    const auto total = [&](auto measure) { return std::ranges::fold_left(members_ | std::views::transform(measure), 0UZ, std::plus{}); };
    const auto age = [&](const std::shared_ptr<Member>& member) { return member->oldest(present.earliest()).value_or(never); };
    const auto named = iterate(total(&Member::named), [&](std::size_t bytes) {
        const auto found = std::ranges::min_element(members_, {}, age);
        return bytes > clock_->history / 2U && age(*found) < never ? std::optional{bytes - (*found)->forget()} : std::nullopt;
    });
    const auto room = clock_->history - std::min<std::uint64_t>(named, clock_->history);
    const auto latest = std::ranges::fold_left(members_ | std::views::transform(&Member::latest), std::int64_t{}, std::ranges::max);
    const auto spacing = iterate(std::int64_t{1}, [&](std::int64_t held) {
        const bool crowded = total([&](const std::shared_ptr<Member>& member) { return member->weight(held, present); }) > room;
        return held != 0 && crowded ? std::optional{held <= latest ? held * 2 : 0} : std::nullopt;
    });
    std::ranges::for_each(members_, [&](const std::shared_ptr<Member>& member) { member->thin(spacing, present); });
    pool_.trim(rest);
}

auto World::publish() -> void {
    auto stands = members_ | std::views::filter([&](const std::shared_ptr<Member>& member) { return member->made() <= standing_; });
    const auto reached = std::make_shared<const Frame>(
        Frame{.clock = clock_, .seconds = static_cast<double>(standing_) * clock_->frame, .states = stands | std::views::transform([&](const std::shared_ptr<Member>& member) {
                  return std::pair{member->order(), member->state(standing_)};
              }) | std::ranges::to<std::map>()});
    settle({.standing = standing_, .first = standing_ - 1, .last = standing_});
    const auto earliest = static_cast<double>(horizon()) * clock_->frame;
    const std::unique_lock held{access_};
    earliest_ = earliest;
    published_ = reached;
}

// --- [TIME]

auto World::runs(std::int64_t target) const -> std::vector<Run> {
    auto first = members_ | std::views::filter([&](const std::shared_ptr<Member>& member) { return member->made() <= target; }) | std::views::transform([&](const std::shared_ptr<Member>& member) {
        return Run{.member = member, .start = member->start(target)};
    }) | std::ranges::to<std::vector>();
    return iterate(std::move(first), [&](const std::vector<Run>& held) {
        auto next = held;
        const auto lead = [&](const Run& reader) {
            std::ranges::for_each(reader.member->followed(reader.start.frame + 1), [&](const std::shared_ptr<const Member>& read) {
                const auto needed = std::max(read->made(), reader.start.frame + (read->order() < reader.member->order() ? 1 : 0));
                const auto found = std::ranges::find(next, read->order(), [](const Run& run) static { return run.member->order(); });
                std::ranges::for_each(std::ranges::subrange(found, next.end()) | std::views::take(1), [&](Run& run) {
                    const auto [frame, settled] = read->start(needed);
                    run.start = {.frame = std::min(run.start.frame, frame), .settled = std::min(run.start.settled, settled)};
                });
            });
        };
        std::ranges::for_each(held | std::views::filter([&](const Run& run) { return run.start.frame < target; }), lead);
        return std::ranges::equal(next, held, {}, &Run::start, &Run::start) ? std::nullopt : std::optional{std::move(next)};
    });
}

auto World::solved(Schedule& schedule, std::span<const Run> runs, std::int64_t target, std::optional<double&> share) -> std::expected<void, Failure> {
    std::vector<std::shared_ptr<const void>> retained{};
    const auto reach = [&](std::int64_t frame, bool opens) {
        return [&, frame, opens](const Run& run) {
            Step step{
                .queue = *queue_,
                .schedule = schedule,
                .pool = pool_,
                .retained = retained,
                .moment = {.frame = opens ? run.start.frame : frame, .interval = clock_->frame},
                .order = run.member->order()
            };
            return run.member->reach(step, opens ? std::optional{run.start.settled} : std::nullopt);
        };
    };
    const auto finished = [&](std::ranges::input_range auto& due, auto work) {
        return each(due, work).and_then([&] { return schedule.wait(); }).and_then([&] { return each(due, [](const Run& run) static { return run.member->keep(); }); }).transform([&] {
            retained.clear();
        });
    };
    const auto first = std::ranges::fold_left(runs, target, [](std::int64_t held, const Run& run) static { return std::min(held, run.start.frame); });
    const auto passed = [&](std::int64_t frame) {
        const auto done = frame < target ? static_cast<double>(frame - first) / static_cast<double>(target - first) : 1.0;
        std::ranges::for_each(share, [&](double& told) { std::atomic_ref<double>{told}.store(done, std::memory_order_relaxed); });
        std::ranges::for_each(std::views::repeat(Present{.standing = standing_, .first = frame, .last = target}, frame < target ? 1 : 0), [&](const Present& present) { settle(present); });
    };
    passed(first);
    return finished(runs, reach(first, true)).and_then([&] {
        return each(std::views::iota(first + 1, target + 1), [&](std::int64_t frame) {
            auto due = runs | std::views::filter([&](const Run& run) { return run.start.frame < frame; });
            return finished(due, reach(frame, false)).transform([&] { passed(frame); });
        });
    });
}

auto World::advance(double time, const scheduling::Submission& asked) -> std::expected<void, Failure> {
    const std::unique_lock solving{solving_};
    const auto wanted = std::round(std::max(time, 0.0) / clock_->frame);
    return valid({{.holds = wanted < std::exp2(std::numeric_limits<double>::digits), .reason = "a time is a finite number of frames"}}).and_then([&] -> std::expected<void, Failure> {
        const auto target = static_cast<std::int64_t>(wanted);
        absorb(target);
        const auto planned = runs(target);
        const bool solvable = std::ranges::all_of(planned, [&](const Run& run) { return run.member->solvable(run.start.frame, target); });
        const auto refused = [&] {
            const auto least = static_cast<double>(horizon()) * clock_->frame;
            return std::unexpected{Failure{
                .cause = Cause::missing,
                .message = std::format("the world can solve again from {} s on, as what earlier scenes named is gone", least),
                .details = {{.key = SCHEDULING_ERROR_CONTROL_KEY, .value = "time"}, {.key = SCHEDULING_ERROR_VALUE_KEY, .value = time}, {.key = SCHEDULING_ERROR_LEAST_KEY, .value = least}}
            }};
        };
        const auto solve = [&] {
            return queue_->submit([&](Schedule& schedule) { return solved(schedule, planned, target, borrowed(asked.share)); }, {.pace = asked.pace, .cancelled = asked.cancelled}).transform([&] {
                standing_ = target;
                publish();
                prune();
            });
        };
        return solvable ? solve() : refused();
    });
}

// --- [READS]

auto World::earliest() const -> double {
    const std::unique_lock held{access_};
    return earliest_;
}

auto World::frame() const -> std::shared_ptr<const Frame> {
    const std::unique_lock held{access_};
    return published_;
}

}

using graphics::simulation::World;

// --- [INTERFACE]

auto simulation_interface_verify(uint64_t digest) noexcept -> scheduling_status { return digest == simulation_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

auto simulation_library_open(
    METAL_OBJECT(MTL4CommandQueue) queue, const scheduling_shaders* shaders, size_t count, const scheduling_opening* _Nullable opening, simulation_library** library, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return required(static_cast<id<MTL4CommandQueue>>(queue), nil, "the solvers need a Metal 4 command queue", Cause::missing)
            .and_then([&](id<MTL4CommandQueue> held) { return Queue::open(held, Opening::of(borrowed(opening), borrowed(shaders, count), simulation_interface_digest)); })
            .transform([&](std::shared_ptr<Queue> opened) { *library = std::make_unique<simulation_library>(std::move(opened)).release(); });
    });
}

auto simulation_library_usage_read(const simulation_library* library) noexcept -> scheduling_usage { return library->queue->usage(); }

auto simulation_library_destroy(simulation_library* _Nullable library) noexcept -> void { std::default_delete<simulation_library>{}(library); }

auto simulation_world_create(simulation_library* library, const simulation_clock* clock, simulation_world** world, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return valid({{.holds = clock->frame > 0.0 && std::isfinite(clock->frame), .reason = "a frame of the clock is longer than zero"}}).transform([&] {
            *world = std::make_unique<simulation_world>(simulation_world{.held = std::make_shared<World>(*library, *clock)}).release();
        });
    });
}

auto simulation_world_advance(simulation_world* world, double time, scheduling_pace pace, const uint32_t* _Nullable cancelled, double* _Nullable share, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return world->held->advance(time, {.pace = pace, .cancelled = cancelled, .share = share}); });
}

auto simulation_world_earliest_read(const simulation_world* world) noexcept -> double { return world->held->earliest(); }

auto simulation_world_frame_read(const simulation_world* world) noexcept -> simulation_frame* _Nullable {
    auto held = world->held->frame();
    return held != nullptr ? std::unique_ptr<simulation_frame>{new(std::nothrow) simulation_frame{.held = std::move(held)}}.release() : nullptr;
}

auto simulation_world_destroy(simulation_world* _Nullable world) noexcept -> void { std::default_delete<simulation_world>{}(world); }

auto simulation_frame_time_read(const simulation_frame* frame) noexcept -> double { return frame->held->time(); }

auto simulation_frame_destroy(simulation_frame* _Nullable frame) noexcept -> void { std::default_delete<simulation_frame>{}(frame); }
