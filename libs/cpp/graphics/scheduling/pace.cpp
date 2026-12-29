#include "pace.hxx"

#ifdef __APPLE__
#include <os/clock.h>
#include <os/os_sync_wait_on_address.h>
#elifdef _WIN32
#include <condition_variable>
#else
#include <pthread.h>

#include <ctime>
#endif

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <expected>
#include <format>
#include <iterator>
#include <limits>
#include <memory>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <utility>

#include "data/outcomes/traversal.hxx"
#include "errors.hxx"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto nanoseconds = 1.0e9;
constexpr auto most_timings = 64UZ;
constexpr auto unproven_share = 0.125;
constexpr auto trial_spare = 4.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORD]

auto stamp(std::chrono::steady_clock::time_point time) -> std::int64_t { return std::chrono::duration_cast<std::chrono::nanoseconds>(time.time_since_epoch()).count(); }

auto lasting(float seconds) -> std::int64_t { return static_cast<std::int64_t>(static_cast<double>(seconds) * nanoseconds); }

auto read(std::int64_t& place) -> std::int64_t { return std::atomic_ref{place}.load(std::memory_order_acquire); }

auto exchanged(std::int64_t& place, std::int64_t expected, std::int64_t desired) -> bool { return std::atomic_ref{place}.compare_exchange_strong(expected, desired, std::memory_order_acq_rel); }

auto advance(std::int64_t& place, std::int64_t time) -> void { __atomic_fetch_max(&place, time, __ATOMIC_ACQ_REL); }

// --- [WAITING]

#ifdef __APPLE__
auto wait(std::int64_t& place, std::int64_t held, std::chrono::steady_clock::time_point, std::int64_t most) -> void {
    os_sync_wait_on_address_with_timeout(
        &place, static_cast<std::uint64_t>(held), sizeof place, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, static_cast<std::uint64_t>(std::max(most, std::int64_t{1})));
}

auto wake(std::int64_t& place) -> void { os_sync_wake_by_address_all(&place, sizeof place, OS_SYNC_WAKE_BY_ADDRESS_NONE); }
#else
struct Clock_changes {
    mutable std::mutex lock{};
#ifdef _WIN32
    mutable std::condition_variable changed{};
#else
    mutable pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
#endif
};

constinit const Clock_changes clocks{};

auto wait(std::int64_t& place, std::int64_t held, std::chrono::steady_clock::time_point now, std::int64_t most) -> void {
    const auto deadline = now + std::chrono::nanoseconds{most};
#ifdef _WIN32
    std::unique_lock guard{clocks.lock};
    clocks.changed.wait_until(guard, deadline, [&] { return read(place) != held; });
#else
    const std::scoped_lock guard{clocks.lock};
    const auto end = read(place) == held ? deadline : std::chrono::steady_clock::time_point{};
    const auto seconds = std::chrono::floor<std::chrono::seconds>(end);
    const timespec until{.tv_sec = seconds.time_since_epoch().count(), .tv_nsec = std::chrono::duration_cast<std::chrono::nanoseconds>(end - seconds).count()};
    pthread_cond_clockwait(&clocks.changed, clocks.lock.native_handle(), CLOCK_MONOTONIC, &until);
#endif
}

auto wake(std::int64_t&) -> void {
    const std::unique_lock guard{clocks.lock};
#ifdef _WIN32
    clocks.changed.notify_all();
#else
    pthread_cond_broadcast(&clocks.changed);
#endif
}
#endif

// --- [COSTS]

auto fixed(const scheduling_cost& cost) -> double { return std::fmax(cost.seconds - cost.rate * cost.work, 0.0); }

auto dearness(const scheduling_cost& cost) -> double { return known(cost) ? cost.seconds / cost.work : 0.0; }

}

// --- [TURNS]

Turn::~Turn() { scheduling_clock_land(clock_.get(), pace_, 0, claim_, 0.0); }

auto Turn::enter() -> std::expected<void, Failure> { return acquire(false); }

auto Turn::commit() -> std::expected<void, Failure> { return acquire(true); }

auto Turn::acquire(bool committing) -> std::expected<void, Failure> {
    const auto entered = stamp(now_());
    const auto longest = static_cast<double>(std::max(pace_.command, scheduling_pace_shared.command));
    return data::outcomes::iterate(false, [&](bool taken) -> std::expected<std::optional<bool>, Failure> {
        const auto current = now_();
        const auto now = stamp(current);
        const auto next = read(clock_->next);
        const auto remaining = scheduling_clock_remaining(clock_.get(), pace_, entered, now);
        const auto attempt = [&] {
            const auto left = claim_ == 0 ? scheduling_clock_enter(clock_.get(), pace_, now, &claim_) : 0.0;
            const auto rest = [&](double seconds) {
                wait(clock_->next, next, current, static_cast<std::int64_t>(std::min({seconds, longest, remaining}) * nanoseconds));
                return false;
            };
            const auto send = [&] {
                const bool holds = scheduling_clock_commit(clock_.get(), pace_, now, &claim_) != 0U;
                committed_ = holds ? now : 0;
                return holds || rest(longest);
            };
            return left > 0.0 ? rest(left) : !committing || send();
        };
        return taken                 ? std::expected<std::optional<bool>, Failure>{std::nullopt}
               : stopped(cancelled_) ? failure(Cause::cancelled, "the caller stopped the work")
               : remaining <= 0.0    ? failure(Cause::interrupted, std::format("the queue made no progress for {} s", pace_.timeout))
                                     : std::expected<std::optional<bool>, Failure>{attempt()};
    }).transform([](bool) static {});
}

auto Turn::land(std::chrono::steady_clock::time_point ended, double measured) -> Taken {
    const auto occupied = scheduling_clock_occupied(clock_.get(), committed_, stamp(ended), &measured);
    scheduling_clock_land(clock_.get(), pace_, stamp(ended), std::exchange(claim_, 0), occupied);
    return {.occupied = occupied, .measured = measured > 0.0 ? std::optional{measured} : std::nullopt};
}

auto Turn::left() const -> double {
    const auto timeout = lasting(pace_.timeout);
    const auto since = std::clamp(read(clock_->completed), committed_, committed_ + timeout);
    return static_cast<double>(since + timeout - stamp(now_())) / nanoseconds;
}

// --- [TIMINGS]

Timing::Timing(const scheduling_cost& neighbor)
    : neighbor_{.work = neighbor.work, .seconds = neighbor.seconds, .rate = dearness(neighbor), .largest = neighbor.largest, .proven = neighbor.largest * unproven_share} {}

auto Timing::read(bool direct) const -> scheduling_cost {
    const std::unique_lock held{lock_};
    const auto spared = scheduling_cost_scale(trial_, trial_spare, trial_.largest);
    auto guessed = dearness(neighbor_) > dearness(spared) ? neighbor_ : spared;
    guessed.proven = std::fmax(guessed.proven, trial_.proven);
    return direct ? (cost_.proven >= trial_.proven ? cost_ : trial_) : known(cost_) ? cost_ : guessed;
}

auto Timings::timing(std::uint64_t workload) -> std::shared_ptr<Timing> {
    const std::unique_lock held{lock_};
    const auto found = std::ranges::find(recent_, workload, &Entry::workload);
    const auto begin = [&] {
        const auto neighbor = std::ranges::fold_left(recent_, scheduling_cost{}, [](const scheduling_cost& dearest, const Entry& entry) static {
            const auto cost = entry.timing->measured();
            return dearness(cost) > dearness(dearest) ? cost : dearest;
        });
        auto timing = std::make_shared<Timing>(neighbor);
        recent_.resize(std::min(recent_.size(), most_timings - 1U));
        return recent_.insert(recent_.begin(), Entry{.workload = workload, .timing = std::move(timing)});
    };
    const auto renew = [&] {
        std::ranges::rotate(recent_.begin(), found, std::ranges::next(found));
        return recent_.begin();
    };
    return (found != recent_.end() ? renew() : begin())->timing;
}

// --- [INTERFACE]

extern "C" auto scheduling_pace_resolve(scheduling_pace pace) noexcept -> scheduling_pace {
    const auto chosen = [&](float scheduling_pace::* field) {
        const auto value = pace.*field > 0.0F ? pace.*field : scheduling_pace_shared.*field;
        return std::clamp(value, scheduling_pace_least.*field, scheduling_pace_most.*field);
    };
    return {.command = chosen(&scheduling_pace::command), .share = chosen(&scheduling_pace::share), .timeout = chosen(&scheduling_pace::timeout)};
}

extern "C" auto scheduling_clock_remaining(scheduling_clock* clock, scheduling_pace pace, std::int64_t entered, std::int64_t now) noexcept -> double {
    const auto resolved = scheduling_pace_resolve(pace);
    const auto completed = read(clock->completed);
    const auto committed = read(clock->committed);
    const auto progress = std::max(entered, completed);
    const auto longest = lasting(scheduling_pace_most.command / scheduling_pace_least.share);
    const auto rested = std::clamp(-read(clock->next), progress, progress + longest);
    const auto since = committed > completed ? std::min(committed, progress) : rested;
    return static_cast<double>(since + lasting(resolved.timeout) - now) / nanoseconds;
}

extern "C" auto scheduling_clock_enter(scheduling_clock* clock, scheduling_pace pace, std::int64_t now, std::int64_t* claim) noexcept -> double {
    const auto [_, share, timeout] = scheduling_pace_resolve(pace);
    const auto next = read(clock->next);
    const auto available = std::abs(next);
    const auto until = now + lasting(timeout);
    const bool free = share >= scheduling_pace_most.share || (available <= now && exchanged(clock->next, next, until));
    *claim = free && share < scheduling_pace_most.share ? until : 0;
    return free ? 0.0 : static_cast<double>(std::max(available - now, std::int64_t{1})) / nanoseconds;
}

extern "C" auto scheduling_clock_commit(scheduling_clock* clock, scheduling_pace pace, std::int64_t now, std::int64_t* claim) noexcept -> std::uint32_t {
    const auto until = now + lasting(scheduling_pace_resolve(pace).timeout);
    const bool holds = *claim == 0 || exchanged(clock->next, *claim, until);
    *claim = *claim != 0 && holds ? until : 0;
    advance(clock->committed, holds ? now : 0);
    return holds ? 1U : 0U;
}

extern "C" auto scheduling_clock_occupied(scheduling_clock* clock, std::int64_t committed, std::int64_t ended, double* measured) noexcept -> double {
    const auto since = [&](std::int64_t began) { return static_cast<double>(std::max(ended - began, std::int64_t{})) / nanoseconds; };
    const bool plausible = *measured > 0.0 && *measured <= since(committed);
    *measured = plausible ? *measured : 0.0;
    return plausible ? *measured : since(std::max(committed, read(clock->completed)));
}

extern "C" auto scheduling_clock_land(scheduling_clock* clock, scheduling_pace pace, std::int64_t ended, std::int64_t claim, double seconds) noexcept -> void {
    const auto counted = std::fmin(std::fmax(seconds, 0.0), static_cast<double>(scheduling_pace_most.command));
    const auto rest = counted * (1.0 / static_cast<double>(scheduling_pace_resolve(pace).share) - 1.0);
    advance(clock->completed, ended);
    const auto next = claim == 0 ? 0 : -ended - static_cast<std::int64_t>(rest * nanoseconds);
    std::atomic_ref{clock->next}.compare_exchange_strong(claim, next, std::memory_order_acq_rel);
    wake(clock->next);
}

extern "C" auto scheduling_cost_estimate(scheduling_cost cost, double work) noexcept -> double {
    const auto within = fixed(cost) + cost.rate * std::fmin(work, cost.largest);
    return known(cost) ? within * std::fmax(work / cost.largest, 1.0) : std::numeric_limits<double>::infinity();
}

extern "C" auto scheduling_cost_permits(scheduling_cost cost, double work, double seconds) noexcept -> std::uint32_t {
    const auto overhead = fixed(cost);
    return work <= 2.0 * cost.proven && overhead + cost.rate * work <= std::fmax(seconds, 2.0 * overhead) ? 1U : 0U;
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
