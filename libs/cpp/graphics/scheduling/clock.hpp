#pragma once

#ifdef __OBJC__
#import <Metal/MTL4CommandQueue.h>
#endif

#include <chrono>
#include <cstdint>
#include <expected>
#include <memory>
#include <optional>
#include <utility>

#include "outcome.hpp"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

class Turn;

class Clock {
public:
    explicit Clock(std::shared_ptr<scheduling_clock> record, std::chrono::steady_clock::time_point (&now)() noexcept = std::chrono::steady_clock::now)
        : record_{std::move(record)}, now_{&now} {}

    auto completed() const -> std::chrono::steady_clock::time_point;

    auto enter(scheduling_pace pace, std::optional<const std::uint32_t&> cancelled = {}) const -> std::expected<Turn, Failure>;

private:
    friend class Turn;

    std::shared_ptr<scheduling_clock> record_;
    std::chrono::steady_clock::time_point (*now_)() noexcept;
};

class Turn {
public:
    auto commit() -> std::expected<void, Failure>;
    auto land(std::chrono::steady_clock::time_point ended, std::optional<std::chrono::steady_clock::duration> measured) -> std::chrono::steady_clock::duration;

private:
    friend class Clock;

    struct Claim {
        std::shared_ptr<scheduling_clock> record;
        std::int64_t until;
        std::int64_t opens{};
    };

    struct Yield {
        auto operator()(Claim* claim) const noexcept -> void;
    };

    Turn(Clock clock, scheduling_pace pace, std::optional<const std::uint32_t&> cancelled, std::unique_ptr<Claim, Yield> claim)
        : clock_{std::move(clock)}, pace_{pace}, cancelled_{cancelled}, claim_{std::move(claim)} {}

    Clock clock_;
    scheduling_pace pace_;
    std::optional<const std::uint32_t&> cancelled_;
    std::unique_ptr<Claim, Yield> claim_;
    std::chrono::steady_clock::time_point committed_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __OBJC__
auto clock_of(id<MTL4CommandQueue> queue, std::chrono::steady_clock::time_point (&now)() noexcept = std::chrono::steady_clock::now) -> Clock;
#endif

}

#pragma clang assume_nonnull end
