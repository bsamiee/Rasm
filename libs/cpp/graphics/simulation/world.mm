#include "world.hpp"

#include <atomic>
#include <cmath>
#include <format>
#include <limits>
#include <set>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/outcome.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using graphics::scheduling::Cause;
using graphics::scheduling::Failure;
using graphics::scheduling::reported;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::valid;

namespace graphics::simulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STORAGE]

auto Pool::leased(const Kind& kind, const std::shared_ptr<Lease>& lease, std::invocable auto make) -> std::expected<id<MTLResource>, Failure> {
    const std::unique_lock held{access_};
    auto& alike = entries_[kind];
    const auto idle = std::ranges::find_if(alike, [](const Entry& entry) static { return entry.lease.expired(); });
    const auto added = [&] { return std::invoke(std::move(make)).transform([&](id<MTLResource> made) { return alike.insert(alike.end(), Entry{.resource = made}); }); };
    return (idle != alike.end() ? std::expected<std::vector<Entry>::iterator, Failure>{idle} : added()).transform([&](std::vector<Entry>::iterator entry) {
        entry->lease = lease;
        entry->turn = turn_;
        lease->bytes += entry->resource.allocatedSize;
        return entry->resource;
    });
}

auto Pool::image(const Shape& shape, const std::shared_ptr<Lease>& lease) -> std::expected<id<MTLTexture>, Failure> {
    const auto& [width, height, depth] = shape.extent;
    return leased({.extent = {width, height, depth, shape.levels, shape.slices}, .format = shape.format, .usage = shape.usage, .type = shape.type}, lease, [&] {
        return scheduling::texture(memory_, shape);
    }).transform([](id<MTLResource> held) static { return static_cast<id<MTLTexture>>(held); });
}

auto Pool::room(std::size_t length, MTLResourceOptions options, const std::shared_ptr<Lease>& lease) -> std::expected<id<MTLBuffer>, Failure> {
    return leased({.extent = {length}, .options = options}, lease, [&] { return scheduling::buffer(memory_, length, options); }).transform([](id<MTLResource> held) static {
        return static_cast<id<MTLBuffer>>(held);
    });
}

auto Pool::lease(id<MTLAllocation> named) const -> std::optional<std::weak_ptr<const Lease>> {
    const std::unique_lock held{access_};
    auto alike = entries_ | std::views::values | std::views::join;
    const auto found = std::ranges::find_if(alike, [named](const Entry& entry) { return entry.resource == named; });
    return found != alike.end() ? std::optional{(*found).lease} : std::nullopt;
}

auto Pool::trim(std::uint64_t rest) -> void {
    const std::unique_lock held{access_};
    ++turn_;
    std::ranges::for_each(entries_ | std::views::values | std::views::join, [&](Entry& entry) { entry.turn = entry.lease.expired() ? entry.turn : turn_; });
    std::ranges::for_each(entries_ | std::views::values, [&](std::vector<Entry>& alike) { std::erase_if(alike, [&](const Entry& entry) { return turn_ - entry.turn > rest; }); });
    std::erase_if(entries_, [](const auto& alike) static { return alike.second.empty(); });
}

// --- [PLANS]

auto Step::run(scheduling::Operation operation) -> std::expected<std::shared_ptr<const Lease>, Failure> {
    Fresh fresh{pool};
    operation.allocate = [&](const scheduling_resource& content, const Shape& shape) { return fresh.kept(content, shape); };
    return queue.steps(std::span{&operation, 1UZ})
        .and_then([&](const scheduling::Recording& recording) {
            retained.push_back(recording.retained);
            return schedule.run(recording.steps);
        })
        .and_then([&] { return fresh.lease(); });
}

// --- [MEMBERS]

Member::~Member() = default;

// --- [SCENES]

auto Member::scene_at(std::int64_t frame) const -> std::optional<const Scene_entry&> {
    const auto next = scenes_.upper_bound(frame);
    const bool early = next == scenes_.begin();
    return early && forgotten_ ? std::nullopt : std::optional<const Scene_entry&>{(early ? next : std::prev(next))->second};
}

auto Member::join(std::int64_t frame) -> void {
    made_ = frame;
    spent_ = frame - 1;
    change(frame, std::move(first_));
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

auto Member::forget() -> void {
    brought_ -= scenes_.begin()->second.bytes;
    scenes_.erase(scenes_.begin());
    forgotten_ = true;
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
        return scene_at(frame).and_then([](const Scene_entry& entry) static { return entry.needs->memory; }).and_then([&](std::int64_t memory) {
            const auto wanted = left * static_cast<double>(memory);
            const auto held = static_cast<double>(frame + 1 - opened);
            return wanted > held && opened > made_ ? self(opened - 1, left - (held / static_cast<double>(memory))) : std::optional{frame - 1 - static_cast<std::int64_t>(std::ceil(wanted))};
        });
    };
    const auto first = recalled(needed, 1.0);
    const Start blank = first ? Start{.frame = *first, .settled = needed} : Start{.frame = made_, .settled = made_};
    const auto kept = later != states_.begin() ? std::optional{std::prev(later)->first} : std::nullopt;
    return kept > blank.frame ? Start{.frame = *kept, .settled = *kept} : blank;
}

auto Member::solvable(std::int64_t first, std::int64_t last) const -> bool {
    return std::ranges::all_of(std::views::iota(first, last + 1), [&](std::int64_t frame) {
        const auto scene = scene_at(frame);
        return states_.contains(frame) || (scene && (!scene->needs->passing || frame > spent_ || frame < made_));
    });
}

auto Member::lost() const -> std::optional<std::int64_t> {
    const auto last = std::max(spent_, forgotten_ ? scenes_.begin()->first - 1 : made_ - 1);
    return last >= made_ ? std::optional{last} : std::nullopt;
}

auto Member::cut(std::int64_t first) -> void {
    states_.erase(states_.lower_bound(first), states_.end());
    spent_ = std::min(spent_, first - 1);
}

auto Member::weight(const Present& present) const -> std::size_t {
    return std::ranges::fold_left(states_, 0UZ, [&](std::size_t sum, const auto& entry) { return sum + (present.free(entry.first) ? 0U : entry.second.bytes); });
}

auto Member::thin(std::int64_t spacing, const Present& present) -> void {
    std::erase_if(states_, [&](const auto& entry) { return (spacing == 0 || entry.first % spacing != 0) && !present.needs(entry.first); });
}

auto Member::retire() -> void {
    running_.reset();
    states_.clear();
    scenes_.clear();
}

// --- [STEPS]

auto Member::open(Step& step, std::int64_t settled) -> std::expected<void, Failure> {
    const auto frame = step.moment.frame;
    const auto found = states_.find(frame);
    settled_ = settled;
    return (found != states_.end() ? std::expected<State_entry, Failure>{found->second} : blank(step, scene_at(frame)->held.get())).transform([&](State_entry state) {
        running_.emplace(frame, std::move(state));
    });
}

auto Member::reach(Step& step) -> std::expected<void, Failure> {
    const auto frame = step.moment.frame;
    const auto found = states_.find(frame);
    const auto solved = [&] {
        const auto before = running_->second.held;
        step.begins = scenes_.contains(frame);
        return stepped(step, scene_at(frame)->held.get(), before.get());
    };
    return (found != states_.end() ? std::expected<State_entry, Failure>{found->second} : solved()).transform([&](State_entry state) { running_.emplace(frame, std::move(state)); });
}

auto Member::keep() -> std::expected<void, Failure> {
    const auto& [frame, state] = *running_;
    return checked(state.held.get()).transform([&] {
        std::ranges::for_each(frame >= settled_ ? std::optional{state} : std::nullopt, [&](const State_entry& kept) { states_.emplace(frame, kept); });
        const bool passing = scene_at(frame).transform([](const Scene_entry& scene) static { return scene.needs->passing; }).value_or(false);
        spent_ = passing ? std::max(spent_, frame) : spent_;
    });
}

// --- [MEMBERSHIP]

auto World::leased(Needs needs) const -> std::expected<Needs, Failure> {
    return each(needs.named, [&](Named& row) {
        const auto entry = pool_.lease(row.allocation);
        row.lease = entry ? entry->lock() : nullptr;
        return valid(
            {{.holds = !entry || row.lease != nullptr,
                .cause = Cause::missing,
                .reason = "names a result of a frame that was let go before the scene took it, so another frame may stand in it",
                .control = row.member}});
    }).transform([&] { return std::move(needs); });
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
    std::ranges::for_each(pending_.empty() && !released_.empty() ? std::optional{released_} : std::nullopt, remove);
}

auto World::release(std::uint64_t order) -> void {
    const auto noted = [&] {
        const std::unique_lock held{access_};
        released_.insert(order);
    };
    noted();
    const std::unique_lock idle{solving_, std::try_to_lock};
    std::ranges::for_each(idle.owns_lock() ? std::optional{std::ref(*this)} : std::nullopt, &World::prune);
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
    const auto scenes = [&] { return total(&Member::named); };
    const auto states = [&] { return total([&](const std::shared_ptr<Member>& member) { return member->weight(present); }); };
    const auto age = [&](const std::shared_ptr<Member>& member) { return member->oldest(present.earliest()).value_or(never); };
    const auto heavy = [&] {
        const auto found = std::ranges::min_element(members_, {}, age);
        return scenes() > clock_->history / 2U && age(*found) < never ? std::optional{*found} : std::nullopt;
    };
    std::ranges::for_each(heavy(), [&](const std::shared_ptr<Member>& first) {
        iterate(first, [&](const std::shared_ptr<Member>& member) {
            member->forget();
            return heavy();
        });
    });
    const auto room = clock_->history - std::min<std::uint64_t>(scenes(), clock_->history);
    const auto latest = std::ranges::fold_left(members_ | std::views::transform(&Member::latest), std::int64_t{}, std::ranges::max);
    iterate(std::int64_t{1}, [&](std::int64_t spacing) {
        std::ranges::for_each(members_, [&](const std::shared_ptr<Member>& member) { member->thin(spacing, present); });
        return spacing != 0 && states() > room ? std::optional{spacing <= latest ? spacing * 2 : 0} : std::nullopt;
    });
    pool_.trim(rest);
}

auto World::publish() -> void {
    auto stands = members_ | std::views::filter([&](const std::shared_ptr<Member>& member) { return member->made() <= standing_; });
    const auto reached = std::make_shared<const Frame>(Frame{.clock = clock_, .number = standing_, .states = stands | std::views::transform([&](const std::shared_ptr<Member>& member) {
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

auto World::solved(Schedule& schedule, std::span<const Run> runs, std::int64_t target, double* _Nullable share) -> std::expected<void, Failure> {
    std::vector<std::shared_ptr<const void>> retained{};
    const auto step = [&](const Run& run, std::int64_t frame) {
        return Step{
            .queue = *library_.queue, .schedule = schedule, .pool = pool_, .retained = retained, .moment = {.frame = frame, .interval = clock_->frame}, .order = run.member->order(), .begins = true
        };
    };
    const auto finished = [&](std::ranges::input_range auto& due, auto work) {
        return each(due, work).and_then([&] { return schedule.wait(); }).and_then([&] { return each(due, [](const Run& run) static { return run.member->keep(); }); }).transform([&] {
            retained.clear();
        });
    };
    const auto first = std::ranges::fold_left(runs, target, [](std::int64_t held, const Run& run) static { return std::min(held, run.start.frame); });
    const auto opened = [&](const Run& run) {
        auto begun = step(run, run.start.frame);
        return run.member->open(begun, run.start.settled);
    };
    const auto passed = [&](std::int64_t frame) {
        const auto done = frame < target ? static_cast<double>(frame - first) / static_cast<double>(target - first) : 1.0;
        std::ranges::for_each(borrowed(share), [&](double& told) { std::atomic_ref<double>{told}.store(done, std::memory_order_relaxed); });
        std::ranges::for_each(frame < target ? std::optional{Present{.standing = standing_, .first = frame, .last = target}} : std::nullopt, [&](const Present& present) { settle(present); });
    };
    passed(first);
    return finished(runs, opened).and_then([&] {
        return each(std::views::iota(first + 1, target + 1), [&](std::int64_t frame) {
            auto due = runs | std::views::filter([&](const Run& run) { return run.start.frame < frame; });
            const auto reached = [&](const Run& run) {
                auto next = step(run, frame);
                return run.member->reach(next);
            };
            return finished(due, reached).transform([&] { passed(frame); });
        });
    });
}

auto World::advance(double time, scheduling_pace pace, const std::uint32_t* _Nullable cancelled, double* _Nullable share) -> std::expected<void, Failure> {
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
            return library_.queue->submit([&](Schedule& schedule) { return solved(schedule, planned, target, share); }, {.pace = pace, .cancelled = cancelled}).transform([&] {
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

auto simulation_world_create(simulation_library* library, const simulation_clock* clock, simulation_world** world, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return valid({{.holds = clock->frame > 0.0 && std::isfinite(clock->frame), .reason = "a frame of the clock is longer than zero"}}).transform([&] {
            *world = std::make_unique<simulation_world>(simulation_world{.held = std::make_shared<World>(*library, *clock)}).release();
        });
    });
}

auto simulation_world_advance(simulation_world* world, double time, scheduling_pace pace, const uint32_t* _Nullable cancelled, double* _Nullable share, void** error) noexcept -> scheduling_status {
    return reported(error, [&] { return world->held->advance(time, pace, cancelled, share); });
}

auto simulation_world_earliest_read(const simulation_world* world) noexcept -> double { return world->held->earliest(); }

auto simulation_world_frame_read(const simulation_world* world) noexcept -> simulation_frame* _Nullable {
    auto held = world->held->frame();
    return held != nullptr ? new(std::nothrow) simulation_frame{.held = std::move(held)} : nullptr;
}

auto simulation_world_destroy(simulation_world* _Nullable world) noexcept -> void { std::default_delete<simulation_world>{}(world); }

auto simulation_frame_time_read(const simulation_frame* frame) noexcept -> double { return frame->held->time(); }

auto simulation_frame_destroy(simulation_frame* _Nullable frame) noexcept -> void { std::default_delete<simulation_frame>{}(frame); }
