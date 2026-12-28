#include "clock.hpp"

#ifdef __APPLE__
#include <os/clock.h>
#include <os/os_sync_wait_on_address.h>
#else
#include <thread>
#endif

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <optional>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "outcome.hpp"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TIME]

auto stamp(std::chrono::steady_clock::time_point time) -> std::int64_t { return std::chrono::duration_cast<std::chrono::nanoseconds>(time.time_since_epoch()).count(); }

auto instant(std::int64_t stamped) -> std::chrono::steady_clock::time_point { return std::chrono::steady_clock::time_point{std::chrono::nanoseconds{stamped}}; }

auto lasting(double seconds) -> std::chrono::steady_clock::duration { return std::chrono::duration_cast<std::chrono::steady_clock::duration>(std::chrono::duration<double>{seconds}); }

// --- [RECORD]

auto read(std::int64_t& place) -> std::int64_t { return std::atomic_ref{place}.load(std::memory_order_acquire); }

auto exchanged(std::int64_t& place, std::int64_t held, std::int64_t next) -> bool { return std::atomic_ref{place}.compare_exchange_strong(held, next, std::memory_order_acq_rel); }

auto advance(std::int64_t& place, std::int64_t time) -> void {
    data::outcomes::iterate(read(place), [&](std::int64_t held) { return held >= time || exchanged(place, held, time) ? std::nullopt : std::optional{read(place)}; });
}

// --- [WAITING]

#ifdef __APPLE__
auto wait(std::int64_t& place, std::int64_t held, std::chrono::nanoseconds most) -> void {
    os_sync_wait_on_address_with_timeout(
        &place, static_cast<std::uint64_t>(held), sizeof place, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, static_cast<std::uint64_t>(std::max(most.count(), 1LL)));
}

auto wake(std::int64_t& place) -> void { os_sync_wake_by_address_all(&place, sizeof place, OS_SYNC_WAKE_BY_ADDRESS_NONE); }
#else
auto wait(std::int64_t&, std::int64_t, std::chrono::nanoseconds most) -> void { std::this_thread::sleep_for(most); }

auto wake(std::int64_t&) -> void {}
#endif

}

// --- [CLAIMS]

auto Clock::completed() const -> std::chrono::steady_clock::time_point { return instant(read(record_->completed)); }

auto Clock::enter(scheduling_pace pace, std::optional<const std::uint32_t&> cancelled) const -> std::expected<Turn, Failure> {
    const auto entered = std::chrono::steady_clock::now();
    const auto length = lasting(static_cast<double>(pace.command) / static_cast<double>(pace.share));
    const auto longest = lasting(static_cast<double>(std::max(pace.command, scheduling_pace_shared.command)));
    const auto claimed = [&](std::int64_t claim) -> std::expected<std::optional<std::int64_t>, Failure> {
        const auto now = std::chrono::steady_clock::now();
        const auto opens = read(record_->next);
        const auto committed = read(record_->committed);
        const auto resting = instant(opens) - now;
        const bool stuck = committed > read(record_->completed) && now - std::max(entered, instant(committed)) > lasting(static_cast<double>(pace.timeout));
        const auto take = [&] {
            const auto until = stamp(now + length);
            return exchanged(record_->next, opens, until) ? until : std::int64_t{};
        };
        const auto rest = [&] {
            wait(record_->next, opens, std::min(resting, longest));
            return std::int64_t{};
        };
        return claim != 0           ? std::expected<std::optional<std::int64_t>, Failure>{std::nullopt}
               : stopped(cancelled) ? failure(Cause::cancelled, "the caller stopped the work")
               : stuck              ? failure(Cause::interrupted, std::format("a command of other work has held the queue for {} s", pace.timeout))
                                    : std::expected<std::optional<std::int64_t>, Failure>{resting > resting.zero() ? rest() : take()};
    };
    const auto turn = [&](std::int64_t until) {
        return Turn{*this, pace, cancelled, std::unique_ptr<Turn::Claim, Turn::Yield>{until != 0 ? new Turn::Claim{.record = record_, .until = until} : nullptr}};
    };
    return pace.share < scheduling_pace_most.share ? data::outcomes::iterate(std::int64_t{}, claimed).transform(turn) : std::expected<Turn, Failure>{turn(0)};
}

// --- [COMMANDS]

auto Turn::commit() -> std::expected<void, Failure> {
    const auto now = std::chrono::steady_clock::now();
    const auto until = stamp(now + lasting(static_cast<double>(pace_.timeout)));
    const bool holds = claim_ == nullptr || exchanged(claim_->record->next, std::exchange(claim_->until, until), until);
    const auto place = [&] {
        committed_ = now;
        advance(clock_.record_->committed, stamp(now));
        return std::expected<void, Failure>{};
    };
    const auto again = [&] {
        return clock_.enter(pace_, cancelled_).and_then([&](Turn turn) {
            *this = std::move(turn);
            return commit();
        });
    };
    return holds ? place() : again();
}

auto Turn::land(std::chrono::steady_clock::time_point ended, std::optional<std::chrono::steady_clock::duration> measured) -> std::chrono::steady_clock::duration {
    const auto began = std::max(committed_, clock_.completed());
    const auto occupied = measured.value_or(std::max(ended - began, std::chrono::steady_clock::duration::zero()));
    const auto counted = std::min(occupied, lasting(static_cast<double>(scheduling_pace_most.command)));
    advance(clock_.record_->completed, stamp(ended));
    std::ranges::for_each(data::outcomes::borrowed(claim_.get()),
        [&](Claim& claim) { claim.opens = stamp(ended + lasting(std::chrono::duration<double>{counted}.count() * (1.0 / static_cast<double>(pace_.share) - 1.0))); });
    claim_.reset();
    return occupied;
}

auto Turn::Yield::operator()(Claim* const claim) const noexcept -> void {
    const std::unique_ptr<Claim> ended{claim};
    exchanged(ended->record->next, ended->until, ended->opens);
    wake(ended->record->next);
}

}

#pragma clang assume_nonnull end
