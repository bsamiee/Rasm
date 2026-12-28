#pragma once

#include <chrono>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <utility>
#include <vector>

#include "outcome.hpp"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TURNS]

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

// --- [COSTS]

struct Cost {
    double work{};
    double seconds{};
    double rate{};
    double largest{};
    double proven{};

    auto known() const -> bool { return work > 0.0; }

    auto estimate(double size) const -> double;
    auto permits(double size, double budget) const -> bool;
    auto observed(double size, double elapsed) const -> Cost;
    auto scaled(double change, double size) const -> Cost;

private:
    auto fixed() const -> double;
};

class Timing {
public:
    Timing() = default;
    explicit Timing(const Cost& neighbor);

    auto read() const -> Cost {
        const std::unique_lock held{lock_};
        return cost_.known() ? cost_ : guess();
    }

    auto tried() const -> Cost {
        const std::unique_lock held{lock_};
        return trial_;
    }

    auto measured() const -> Cost {
        const std::unique_lock held{lock_};
        return cost_;
    }

    auto update(bool trial, std::invocable<Cost> auto learn) -> void {
        const std::unique_lock held{lock_};
        auto& learned = trial ? trial_ : cost_;
        learned = std::invoke(std::move(learn), learned);
    }

private:
    auto guess() const -> Cost;

    Cost cost_{};
    Cost trial_{};
    Cost neighbor_{};
    mutable std::mutex lock_{};
};

class Timings {
public:
    auto timing(std::uint64_t workload) -> std::shared_ptr<Timing>;
    auto cost(std::uint64_t workload) const -> Cost;

private:
    struct Entry {
        std::uint64_t workload;
        std::shared_ptr<Timing> timing;
    };

    auto begun() const -> std::shared_ptr<Timing>;

    mutable std::mutex lock_{};
    std::vector<Entry> recent_{};
};

}

#pragma clang assume_nonnull end
