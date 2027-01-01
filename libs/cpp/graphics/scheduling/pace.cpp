#include "pace.hxx"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <format>
#include <iterator>
#include <limits>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <ratio>
#include <utility>

#include "data/outcomes/traversal.hxx"

#include "errors.hxx"
#include "pace.h"

#ifdef __APPLE__
#include <os/clock.h>
#include <os/os_sync_wait_on_address.h>
#else
#include <condition_variable>
#endif

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto most_timings = 64UZ;
constexpr auto trial_spare = 4.0;

// --- [TYPES] ---------------------------------------------------------------------------

#ifndef __APPLE__

struct Clock_changes {
    mutable std::mutex lock{};
    mutable std::condition_variable changed{};
};

[[clang::no_destroy]] constinit const Clock_changes clocks{};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORD]

auto stamp(std::chrono::steady_clock::time_point time) -> std::int64_t { return std::chrono::duration_cast<std::chrono::nanoseconds>(time.time_since_epoch()).count(); }

auto ticks(std::floating_point auto seconds) -> std::int64_t { return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::duration<double>{seconds}).count(); }

auto seconds_between(std::int64_t begin, std::int64_t end) -> double {
    const auto [first, last] = std::minmax(begin, end);
    const auto span = static_cast<std::uint64_t>(last) - static_cast<std::uint64_t>(first);
    const auto seconds = std::chrono::duration<double>{std::chrono::duration<std::uint64_t, std::nano>{span}}.count();
    return end < begin ? -seconds : seconds;
}

auto read(std::int64_t& place) -> std::int64_t { return std::atomic_ref{place}.load(std::memory_order_acquire); }

auto exchanged(std::int64_t& place [[clang::lifetimebound]], std::int64_t expected, std::int64_t desired) -> std::optional<std::int64_t&> {
    return std::atomic_ref{place}.compare_exchange_strong(expected, desired, std::memory_order_acq_rel) ? std::optional<std::int64_t&>{place} : std::nullopt;
}

auto advance(std::int64_t& place, std::int64_t time) -> void { __atomic_fetch_max(&place, time, __ATOMIC_ACQ_REL); }

// --- [WAITING]

#ifdef __APPLE__
auto wait(std::int64_t& place, std::int64_t held, std::chrono::steady_clock::time_point, std::int64_t most) -> void {
    os_sync_wait_on_address_with_timeout(
        &place, static_cast<std::uint64_t>(held), sizeof place, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, static_cast<std::uint64_t>(std::max(most, std::int64_t{1})));
}

auto wake(std::int64_t& place) -> void { os_sync_wake_by_address_all(&place, sizeof place, OS_SYNC_WAKE_BY_ADDRESS_NONE); }
#else
auto wait(std::int64_t& place, std::int64_t held, std::chrono::steady_clock::time_point now, std::int64_t most) -> void {
    std::unique_lock guard{clocks.lock};
    const auto deadline = std::chrono::steady_clock::time_point{std::chrono::nanoseconds{std::saturating_add(stamp(now), most)}};
    clocks.changed.wait_until(guard, deadline, [&] { return read(place) != held; });
}

auto wake(std::int64_t&) -> void {
    const std::scoped_lock guard{clocks.lock};
    clocks.changed.notify_all();
}
#endif

// --- [COSTS]

auto fixed(const scheduling_cost& cost) -> double { return std::fmax(cost.seconds - cost.rate * cost.work, 0.0); }

auto dearness(const scheduling_cost& cost) -> double { return known(cost) ? cost.seconds / cost.work : 0.0; }

auto dearer(const scheduling_cost& kept, const scheduling_cost& candidate) -> scheduling_cost { return std::ranges::max(kept, candidate, {}, dearness); }

}

// --- [TURNS]

Turn::~Turn() {
    const auto released = claim_ != 0 ? exchanged(clock_->next, claim_, 0) : std::nullopt;
    std::ranges::for_each(released, wake);
}

auto Turn::commit() -> std::expected<void, Failure> {
    return acquire(true).transform([this](std::chrono::steady_clock::time_point acquired) {
        committed_ = stamp(acquired);
        cancelled_.reset();
    });
}

auto Turn::land(double measured) -> Taken {
    const auto at = stamp(now_());
    const auto occupied = scheduling_clock_occupied(clock_.get(), committed_, at, &measured);
    scheduling_clock_land(clock_.get(), pace_, at, std::exchange(claim_, 0), occupied);
    return {.occupied = occupied, .measured = measured > 0.0 ? std::optional{measured} : std::nullopt};
}

auto Turn::left() const -> double {
    const auto progress = std::clamp(read(clock_->completed), committed_, std::saturating_add(committed_, ticks(pace_.timeout)));
    return double{pace_.timeout} - seconds_between(progress, stamp(now_()));
}

auto Turn::acquire(bool committing) -> std::expected<std::chrono::steady_clock::time_point, Failure> {
    const auto entered = stamp(now_());
    const auto longest = static_cast<double>(std::max(pace_.command, scheduling_pace_shared.command));
    return data::outcomes::iterate(now_(), [&](auto current) {
        const auto now = stamp(current);
        const auto next = read(clock_->next);
        const auto remaining = scheduling_clock_remaining(clock_.get(), pace_, entered, now);
        const auto attempt = [&] -> std::expected<std::optional<std::chrono::steady_clock::time_point>, Failure> {
            const auto left = claim_ == 0 ? scheduling_clock_enter(clock_.get(), pace_, now, &claim_) : 0.0;
            const bool ready = left <= 0.0 && (!committing || scheduling_clock_commit(clock_.get(), pace_, now, &claim_) != 0U);
            const auto retry = [&] {
                const auto window = std::min(longest, remaining);
                wait(clock_->next, next, current, ticks(left > 0.0 ? std::min(left, window) : window));
                return std::optional{now_()};
            };
            return ready ? std::nullopt : retry();
        };
        return stopped(cancelled_) ? failure(Cause::cancelled, "the caller stopped the work")
               : remaining <= 0.0  ? failure(Cause::interrupted, std::format("the queue made no progress for {} s", pace_.timeout))
                                   : attempt();
    });
}

// --- [TIMINGS]

Timing::Timing(const scheduling_cost& neighbor)
    : neighbor_{.work = neighbor.work, .seconds = neighbor.seconds, .rate = dearness(neighbor), .largest = neighbor.largest} {}

auto Timing::read(bool direct) const -> scheduling_cost {
    const std::scoped_lock held{lock_};
    const auto guessed = [&] {
        auto chosen = dearer(scheduling_cost_scale(trial_, trial_spare, trial_.largest), neighbor_);
        chosen.proven = trial_.proven;
        return chosen;
    };
    return direct ? std::ranges::max(cost_, trial_, {}, &scheduling_cost::proven) : known(cost_) || !known(trial_) ? cost_ : guessed();
}

auto Timings::timing(std::uint64_t workload) -> std::shared_ptr<Timing> {
    const std::scoped_lock held{lock_};
    const auto found = std::ranges::find(recent_, workload, &Entry::workload);
    const auto create = [&] {
        const auto neighbor = std::ranges::fold_left(recent_ | std::views::transform([](const Entry& entry) static { return entry.timing->measured(); }), scheduling_cost{}, dearer);
        auto timing = std::make_shared<Timing>(neighbor);
        recent_.resize(std::min(recent_.size(), most_timings - 1U));
        return recent_.insert(recent_.begin(), Entry{.workload = workload, .timing = std::move(timing)});
    };
    const auto selected = found != recent_.end() ? found : create();
    std::ranges::rotate(recent_.begin(), selected, std::ranges::next(selected));
    return recent_.front().timing;
}

// --- [INTERFACE]

extern "C" auto scheduling_pace_resolve(scheduling_pace pace) noexcept -> scheduling_pace {
    const auto chosen = [&](float scheduling_pace::* field) {
        return std::clamp(pace.*field > 0.0F ? pace.*field : scheduling_pace_shared.*field, scheduling_pace_least.*field, scheduling_pace_most.*field);
    };
    return {.command = chosen(&scheduling_pace::command), .share = chosen(&scheduling_pace::share), .timeout = chosen(&scheduling_pace::timeout)};
}

extern "C" auto scheduling_clock_remaining(scheduling_clock* clock, scheduling_pace pace, std::int64_t entered, std::int64_t now) noexcept -> double {
    const auto completed = read(clock->completed);
    const auto committed = read(clock->committed);
    const auto progress = std::max(entered, completed);
    const auto latest = std::saturating_add(progress, ticks(scheduling_pace_most.command / scheduling_pace_least.share));
    const auto next = read(clock->next);
    const auto rested = next < 0 ? std::clamp(std::saturating_sub(std::int64_t{}, next), progress, latest) : progress;
    const auto since = committed > completed ? std::min(committed, progress) : rested;
    return double{scheduling_pace_resolve(pace).timeout} - seconds_between(since, now);
}

extern "C" auto scheduling_clock_enter(scheduling_clock* clock, scheduling_pace pace, std::int64_t now, std::int64_t* claim) noexcept -> double {
    const auto [_, share, timeout] = scheduling_pace_resolve(pace);
    const auto next = read(clock->next);
    const auto available = std::max(next, std::saturating_sub(std::int64_t{}, next));
    const auto until = std::saturating_add(now, ticks(timeout));
    const bool shared = share < scheduling_pace_most.share;
    const bool claimed = shared && available <= now && exchanged(clock->next, next, until);
    *claim = claimed ? until : 0;
    return !shared || claimed ? 0.0 : std::max(seconds_between(now, available), seconds_between(0, 1));
}

extern "C" auto scheduling_clock_commit(scheduling_clock* clock, scheduling_pace pace, std::int64_t now, std::int64_t* claim) noexcept -> std::uint32_t {
    const auto until = std::saturating_add(now, ticks(scheduling_pace_resolve(pace).timeout));
    const auto committed = *claim == 0 || exchanged(clock->next, *claim, until) ? std::optional{now} : std::nullopt;
    *claim = *claim != 0 && committed ? until : 0;
    std::ranges::for_each(committed, [&](std::int64_t time) { advance(clock->committed, time); });
    return committed ? 1U : 0U;
}

extern "C" auto scheduling_clock_occupied(scheduling_clock* clock, std::int64_t committed, std::int64_t ended, double* measured) noexcept -> double {
    const auto since = [&](std::int64_t began) { return ended > began ? seconds_between(began, ended) : 0.0; };
    const bool plausible = *measured > 0.0 && *measured <= since(committed);
    *measured = plausible ? *measured : 0.0;
    return plausible ? *measured : since(std::max(committed, read(clock->completed)));
}

extern "C" auto scheduling_clock_land(scheduling_clock* clock, scheduling_pace pace, std::int64_t ended, std::int64_t claim, double seconds) noexcept -> void {
    const auto counted = std::fmin(std::fmax(seconds, 0.0), static_cast<double>(scheduling_pace_most.command));
    const auto rest = ticks(counted * (1.0 / static_cast<double>(scheduling_pace_resolve(pace).share) - 1.0));
    const auto next = claim == 0 ? 0 : std::saturating_sub(std::int64_t{}, std::saturating_add(ended, rest));
    advance(clock->completed, ended);
    std::atomic_ref{clock->next}.compare_exchange_strong(claim, next, std::memory_order_acq_rel);
    wake(clock->next);
}

extern "C" auto scheduling_cost_estimate(scheduling_cost cost, double work) noexcept -> double {
    return known(cost) ? (fixed(cost) + cost.rate * std::fmin(work, cost.largest)) * std::fmax(work / cost.largest, 1.0) : std::numeric_limits<double>::infinity();
}

extern "C" auto scheduling_cost_permits(scheduling_cost cost, double work, double seconds) noexcept -> std::uint32_t {
    const bool growing = work > cost.work;
    const auto budget = growing ? seconds : std::fmax(seconds, 2.0 * fixed(cost));
    const auto needed = growing && cost.rate <= 0.0 ? dearness(cost) * work : scheduling_cost_estimate(cost, work);
    return known(cost) && work <= 2.0 * cost.proven && needed <= budget ? 1U : 0U;
}

extern "C" auto scheduling_cost_observe(scheduling_cost cost, double work, double seconds) noexcept -> scheduling_cost {
    const auto revised = [&] {
        const auto expected = fixed(cost) + cost.rate * work;
        const auto distance = std::abs(work - cost.work) / std::fmax(work, cost.work);
        const bool second = cost.rate <= 0.0 && distance > 0.0;
        const auto duration = seconds < expected && !second ? std::midpoint(seconds, expected) : seconds;
        const auto slope = distance > 0.0 ? (duration - cost.seconds) / (work - cost.work) : 0.0;
        const auto combined = std::lerp(cost.rate * (duration / expected), slope, second ? 1.0 : distance);
        return scheduling_cost{.work = work, .seconds = duration, .rate = std::clamp(combined, 0.0, duration / work), .largest = std::fmax(cost.largest, work), .proven = std::fmax(cost.proven, work)};
    };
    const bool measured = work > 0.0 && seconds > 0.0 && std::isfinite(work) && std::isfinite(seconds);
    return !measured ? cost : known(cost) ? revised() : scheduling_cost{.work = work, .seconds = seconds, .rate = 0.0, .largest = work, .proven = work};
}

extern "C" auto scheduling_cost_scale(scheduling_cost cost, double change, double work) noexcept -> scheduling_cost {
    return {.work = cost.work, .seconds = cost.seconds * change, .rate = cost.rate * change, .largest = std::fmax(cost.largest, work), .proven = std::fmax(cost.proven, work)};
}

}

#pragma clang assume_nonnull end
