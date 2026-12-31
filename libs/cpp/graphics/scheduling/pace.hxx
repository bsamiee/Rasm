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

#include "errors.hxx"
#include "pace.h"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [TURNS]

struct Taken {
    double occupied{};
    std::optional<double> measured{};
};

class Turn {
public:
    Turn(std::shared_ptr<scheduling_clock> clock,
        scheduling_pace pace,
        std::optional<const std::uint32_t&> cancelled = {},
        std::chrono::steady_clock::time_point (&now)() noexcept = std::chrono::steady_clock::now)
        : clock_{std::move(clock)}, pace_{scheduling_pace_resolve(pace)}, cancelled_{cancelled}, now_{&now} {}

    Turn(Turn&&) = delete;

    ~Turn();

    auto enter() -> std::expected<void, Failure> {
        return acquire(false).transform([](std::chrono::steady_clock::time_point) static {});
    }

    auto commit() -> std::expected<void, Failure>;
    auto land(double measured = 0.0) -> Taken;
    auto left() const -> double;

private:
    auto acquire(bool committing) -> std::expected<std::chrono::steady_clock::time_point, Failure>;

    std::shared_ptr<scheduling_clock> clock_;
    scheduling_pace pace_;
    std::optional<const std::uint32_t&> cancelled_;
    std::chrono::steady_clock::time_point (*now_)() noexcept;
    std::int64_t claim_{};
    std::int64_t committed_{};
};

// --- [COSTS]

class Timing {
public:
    Timing() = default;
    explicit Timing(const scheduling_cost& neighbor);

    auto read(bool direct = false) const -> scheduling_cost;

    auto measured() const -> scheduling_cost {
        const std::scoped_lock held{lock_};
        return cost_;
    }

    auto tried() const -> scheduling_cost {
        const std::scoped_lock held{lock_};
        return trial_;
    }

    auto update(bool trial, std::invocable<scheduling_cost> auto learn) -> void {
        const std::scoped_lock held{lock_};
        auto& learned = trial ? trial_ : cost_;
        learned = std::invoke(std::move(learn), learned);
    }

private:
    scheduling_cost cost_{};
    scheduling_cost trial_{};
    scheduling_cost neighbor_{};
    mutable std::mutex lock_{};
};

class Timings {
public:
    auto timing(std::uint64_t workload) -> std::shared_ptr<Timing>;

private:
    struct Entry {
        std::uint64_t workload{};
        std::shared_ptr<Timing> timing;
    };

    std::mutex lock_{};
    std::vector<Entry> recent_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto known(const scheduling_cost& cost) -> bool { return cost.work > 0.0; }

}

#pragma clang assume_nonnull end
