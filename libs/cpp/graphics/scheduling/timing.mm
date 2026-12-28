#include <algorithm>
#include <cmath>
#include <cstdint>
#include <format>
#include <iterator>
#include <limits>
#include <memory>
#include <mutex>
#include <numeric>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "pipelines.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto workload_limit = 64UZ;
constexpr auto unproven_share = 0.125;
constexpr auto trial_spare = 4.0;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FUNCTIONS]

auto Function::specialized() const -> std::string {
    return std::ranges::fold_left(constants, name, [](const std::string& held, const Constant& constant) static { return std::format("{}_{}_{:x}", held, constant.index, constant.value); });
}

// --- [COST]

auto Cost::fixed() const -> double { return std::fmax(seconds - rate * work, 0.0); }

auto Cost::estimate(double size) const -> double {
    const auto within = fixed() + rate * std::fmin(size, largest);
    return known() ? within * std::fmax(size / largest, 1.0) : std::numeric_limits<double>::infinity();
}

auto Cost::permits(double size, double budget) const -> bool {
    const auto limit = std::fmax(budget, 2.0 * fixed());
    return size <= 2.0 * proven && fixed() + rate * size <= limit;
}

auto Cost::observed(double size, double elapsed) const -> Cost {
    const auto revised = [&] {
        const auto expected = fixed() + rate * size;
        const auto duration = elapsed < expected ? std::midpoint(elapsed, expected) : elapsed;
        const auto distance = std::abs(size - work) / std::fmax(size, work);
        const auto slope = distance > 0.0 ? (duration - seconds) / (size - work) : 0.0;
        const auto combined = std::lerp(rate * (duration / expected), slope, distance);
        return Cost{.work = size, .seconds = duration, .rate = std::clamp(combined, 0.0, duration / size), .largest = std::fmax(largest, size), .proven = std::fmax(proven, size)};
    };
    return known() ? revised() : Cost{.work = size, .seconds = elapsed, .rate = 0.0, .largest = size, .proven = size};
}

auto Cost::scaled(double change, double size) const -> Cost {
    return {.work = work, .seconds = seconds * change, .rate = rate * change, .largest = std::fmax(largest, size), .proven = std::fmax(proven, size)};
}

Timing::Timing(const Cost& neighbor)
    : neighbor_{.work = neighbor.work, .seconds = neighbor.seconds, .rate = neighbor.seconds / neighbor.work, .largest = neighbor.largest, .proven = neighbor.largest * unproven_share} {}

auto Timing::guess() const -> Cost {
    const auto spared = trial_.scaled(trial_spare, trial_.largest);
    const auto rate = [](const Cost& cost) static { return cost.known() ? cost.seconds / cost.work : 0.0; };
    auto guessed = rate(neighbor_) > rate(spared) ? neighbor_ : spared;
    guessed.proven = std::fmax(guessed.proven, trial_.proven);
    return guessed;
}

// --- [WORKLOADS]

auto Pipeline::Workloads::begun() const -> std::shared_ptr<Timing> {
    const auto costs = recent | std::views::transform([](const Workload& prior) static { return prior.timing->measured(); }) | std::views::filter(&Cost::known) | std::ranges::to<std::vector>();
    const auto dearest = std::ranges::max_element(costs, {}, [](const Cost& cost) static { return cost.seconds / cost.work; });
    return dearest != costs.end() ? std::make_shared<Timing>(*dearest) : std::make_shared<Timing>();
}

auto Pipeline::timing(std::uint64_t workload) const -> std::shared_ptr<Timing> {
    const std::unique_lock held{workloads_->lock};
    auto& recent = workloads_->recent;
    const auto found = std::ranges::find(recent, workload, &Workload::key);
    const auto begin = [&] {
        auto timing = workloads_->begun();
        recent.resize(std::min(recent.size(), workload_limit - 1U));
        return recent.insert(recent.begin(), Workload{.key = workload, .timing = std::move(timing)});
    };
    const auto renew = [&] {
        std::ranges::rotate(recent.begin(), found, std::ranges::next(found));
        return recent.begin();
    };
    return (found != recent.end() ? renew() : begin())->timing;
}

auto Pipeline::cost(std::uint64_t workload) const -> Cost {
    const std::unique_lock held{workloads_->lock};
    const auto found = std::ranges::find(workloads_->recent, workload, &Workload::key);
    return (found != workloads_->recent.end() ? found->timing : workloads_->begun())->read();
}

}

#pragma clang assume_nonnull end
