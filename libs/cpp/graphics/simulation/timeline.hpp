#pragma once

#include <algorithm>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>

#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/outcome.hpp"

#pragma clang assume_nonnull begin

namespace graphics::simulation {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Scene, typename State>
class Timeline {
public:
    explicit Timeline(double interval)
        : interval_{interval} {}

    auto time() const -> double { return static_cast<double>(frame_) * interval_; }

    auto scene() const -> const std::shared_ptr<const Scene>& { return std::prev(scenes_.upper_bound(frame_))->second; }

    auto change(Scene next) -> void {
        scenes_.insert_or_assign(frame_, std::make_shared<const Scene>(std::move(next)));
        scenes_.erase(scenes_.upper_bound(frame_), scenes_.end());
        states_.erase(states_.upper_bound(frame_), states_.end());
    }

    auto keeps_next(std::size_t room) -> bool {
        const auto next = frame_ + 1U;
        const auto wanted = [&] { return next % spacing_ == 0U && !states_.contains(next); };
        spacing_ *= room > 0U && states_.size() >= room && wanted() ? 2U : 1U;
        std::erase_if(states_, [&](const auto& held) { return held.first % spacing_ != 0U; });
        return states_.size() < room && wanted();
    }

    auto pass(std::optional<State> kept) -> void {
        ++frame_;
        std::ranges::for_each(kept, [&](State& state) { states_.emplace(frame_, std::move(state)); });
    }

    auto frame_at(double time) const -> std::expected<std::uint64_t, scheduling::Failure> {
        const auto wanted = std::round(std::max(time, 0.0) / interval_);
        return scheduling::valid({{.holds = wanted < std::exp2(std::numeric_limits<double>::digits), .reason = "a time is a finite number of frames"}}).transform([&] {
            return static_cast<std::uint64_t>(wanted);
        });
    }

    template <std::invocable<std::optional<State>> Restore, std::invocable Step>
    auto reach(std::uint64_t target, bool stands, Restore restore, Step step) -> std::expected<void, scheduling::Failure> {
        const auto later = states_.upper_bound(target);
        const auto kept = later != states_.begin() ? std::optional{*std::prev(later)} : std::nullopt;
        const auto nearest = kept ? kept->first : 0U;
        const auto restored = [&] { return std::invoke(restore, kept.transform([](const auto& held) static { return held.second; })).transform([&] { frame_ = nearest; }); };
        return (stands && nearest <= frame_ && frame_ <= target ? std::expected<void, scheduling::Failure>{} : restored()).and_then([&] {
            return data::outcomes::each(std::views::iota(frame_, target), [&](std::uint64_t) { return std::invoke(step); });
        });
    }

private:
    double interval_;
    std::uint64_t frame_{};
    std::uint64_t spacing_{1U};
    std::map<std::uint64_t, std::shared_ptr<const Scene>> scenes_{};
    std::map<std::uint64_t, State> states_{};
};

}

#pragma clang assume_nonnull end
