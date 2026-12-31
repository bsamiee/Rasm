#include "groups.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <barrier>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <functional>
#include <latch>
#include <limits>
#include <mutex>
#include <optional>
#include <ranges>
#include <semaphore>
#include <span>
#include <thread>
#include <type_traits>
#include <unordered_map>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "graphics/emulation/memory/bytes.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t most_lanes = std::numeric_limits<std::uint64_t>::digits;

// --- [TYPES] ---------------------------------------------------------------------------

enum class State : std::uint8_t { running, waiting, finished };

struct Meeting {
    emulation_scope scope;
    const void* site;
    std::span<const std::byte> value;
    std::span<std::byte> gathered;
};

struct Lane {
    emulation_lane place{};
    State state = State::running;
    Meeting at{};
    std::uint64_t met = 0U;
    std::binary_semaphore released{0};

    auto position() const -> std::uint32_t { return at.scope == emulation_scope_quadgroup ? place.lane % 4U : place.lane; }

    auto meets(const Lane& other) const -> bool {
        const bool near = at.scope != emulation_scope_quadgroup || place.lane / 4U == other.place.lane / 4U;
        return state == State::waiting && other.state == State::waiting && at.scope == other.at.scope && at.site == other.at.site && near;
    }
};

class Group {
public:
    Group(const std::uint32_t most, const std::uint32_t lanes)
        : lanes_(most), width_(std::clamp(lanes, 1U, most_lanes)) {}

    auto placed(const std::uint32_t index) [[clang::lifetimebound]] -> std::optional<Lane&> { return data::outcomes::at(active_, index); }

    auto whole() const -> bool { return whole_; }

    auto open(const std::uint32_t requested) -> void {
        active_ = std::span{lanes_}.first(std::min<std::size_t>(requested, lanes_.size()));
        const auto count = static_cast<std::uint32_t>(active_.size());
        running_ = active_.size();
        std::ranges::for_each(std::views::indices(count), [&](const std::uint32_t index) {
            auto& lane = active_[index];
            const std::uint32_t simdgroup = index / width_;
            lane.state = State::running;
            lane.place = {
                .index = index,
                .count = count,
                .simdgroup = simdgroup,
                .simdgroups = 1U + (count - 1U) / width_,
                .lane = index % width_,
                .lanes = std::min(width_, count - (simdgroup * width_)),
            };
        });
        std::erase_if(memory_, [](const auto& entry) static { return entry.second.empty(); });
        std::ranges::for_each(memory_ | std::views::values, [](auto& blocks) static { blocks.clear(); });
    }

    auto meet(Lane& own, const Meeting& at) -> void {
        {
            const std::scoped_lock held{guard_};
            own.at = at;
            own.state = State::waiting;
            settle(own);
        }
        own.released.acquire();
    }

    auto leave(Lane& own) -> void {
        const std::scoped_lock held{guard_};
        own.state = State::finished;
        settle(own);
    }

    auto memory(std::uintptr_t key, std::size_t size) [[clang::lifetimebound]] -> std::span<graphics::emulation::Block> {
        const std::scoped_lock held{guard_};
        auto& blocks = memory_[key];
        blocks.resize(graphics::emulation::Block::count(size));
        return blocks;
    }

private:
    std::vector<Lane> lanes_;
    std::span<Lane> active_{};
    std::size_t running_ = 0U;
    std::uint32_t width_;
    bool whole_ = true;
    std::mutex guard_{};
    std::unordered_map<std::uintptr_t, std::vector<graphics::emulation::Block>> memory_{};

    auto release(Lane& lane, const std::uint64_t met) -> void {
        ++running_;
        lane.met = met;
        lane.state = State::running;
        lane.released.release();
    }

    auto join(const std::span<Lane> beside, const Lane& first) -> void {
        std::array<std::size_t, most_lanes> storage{};
        const auto copied = std::ranges::copy_if(std::views::indices(beside.size()), storage.begin(), [&](std::size_t at) { return first.meets(beside[at]); });
        const auto members = std::ranges::subrange(storage.begin(), copied.out) | std::views::transform([beside](std::size_t at) -> Lane& { return beside[at]; });
        const auto met = std::ranges::fold_left(members, std::uint64_t{0U}, [](std::uint64_t held, const Lane& lane) static { return held | (std::uint64_t{1U} << lane.position()); });
        const auto sends = [](const Lane& lane) static { return !lane.at.value.empty(); };
        std::ranges::for_each(members | std::views::filter(sends), [&](const Lane& stated) {
            const auto value = stated.at.value;
            const auto offset = stated.position() * value.size();
            std::ranges::for_each(members, [&](const Lane& reader) { std::ranges::copy(value, reader.at.gathered.subspan(offset, value.size()).begin()); });
        });
        std::ranges::for_each(members, [&](Lane& lane) { release(lane, met); });
    }

    auto settle(const Lane& own) -> void {
        --running_;
        const auto beside = active_.subspan(std::size_t{own.place.simdgroup} * width_, own.place.lanes);
        const auto ready = std::ranges::contains(beside, State::running, &Lane::state) ? std::span<Lane>{} : beside;
        const auto local = [&](std::size_t index) { return ready[index].state == State::waiting && ready[index].at.scope != emulation_scope_threadgroup; };
        std::ranges::for_each(std::views::indices(ready.size()) | std::views::filter(local), [&](std::size_t index) { join(beside, ready[index]); });
        const auto barrier = running_ == 0UZ ? active_ : std::span<Lane>{};
        const auto waiting = [&](std::size_t index) { return barrier[index].state == State::waiting; };
        std::ranges::for_each(std::views::indices(barrier.size()) | std::views::filter(waiting), [&](std::size_t index) { release(barrier[index], 0U); });
        whole_ = whole_ && (barrier.empty() || running_ == 0UZ || running_ == barrier.size());
    }
};

struct Seat {
    Group* group = nullptr;
    Lane* lane = nullptr;

    static auto current() -> const Seat& { return seat; }

    auto run(const auto& form) const -> void {
        const auto previous = std::exchange(seat, *this);
        form();
        seat = previous;
    }

private:
    static constinit thread_local Seat seat;
};

constinit thread_local Seat Seat::seat{};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::invocable Take, std::invocable<std::uint64_t> Work>
auto consume(const Take& take, const Work& work) -> void {
    while (const auto index = std::invoke(take)) {
        std::invoke(work, *index);
    }
}

template <typename Work, typename... Args>
auto completed(const Work& work, const Args&... args) noexcept -> bool try {
    return std::invoke(work, args...);
} catch (const std::exception&) {
    return false;
}

template <typename Work, std::invocable<bool> Caller>
auto assisted(std::uint32_t count, const Work& work, Caller caller) {
    std::vector<std::jthread> threads;
    const bool launched = completed([&] {
        threads.reserve(count - 1U);
        std::ranges::for_each(std::views::iota(1U, count), [&](std::uint32_t index) { threads.emplace_back(std::cref(work), index); });
        return true;
    });
    return std::invoke(std::move(caller), launched);
}

template <typename Work>
auto together(std::uint32_t count, const Work& work) -> bool {
    std::latch ready{1};
    std::optional<const Work&> scheduled;
    const auto member = [&](std::uint32_t index) {
        ready.wait();
        std::ranges::for_each(scheduled, [index](const Work& run) { run(index); });
    };
    return assisted(count, member, [&](bool launched) {
        scheduled = launched ? std::optional<const Work&>{work} : std::nullopt;
        ready.count_down();
        member(0U);
        return launched;
    });
}

template <typename Work>
auto distribute(std::uint64_t count, std::uint32_t width, std::uint32_t workers, const Work& work) -> void {
    std::atomic<std::uint64_t> next{0U};
    const auto take = [&] noexcept -> std::optional<std::uint64_t> {
        const auto at = next.fetch_add(1U, std::memory_order_relaxed);
        return at < count ? std::optional{at} : std::nullopt;
    };
    const auto wanted = std::max(workers != 0U ? workers : std::thread::hardware_concurrency(), 1U);
    const auto teams = static_cast<std::uint32_t>(std::clamp<std::uint64_t>(count, 1U, 1U + (wanted - 1U) / width));
    const auto run = [&](std::uint32_t) { work(take); };
    assisted(teams, run, [&](bool) { run(0U); });
}

}

auto emulation_lane_current() noexcept -> const emulation_lane* {
    const auto* const lane = Seat::current().lane;
    return lane != nullptr ? &lane->place : nullptr;
}

auto emulation_lanes_exchange(const emulation_scope scope, const void* const value, const std::size_t size, void* const gathered) noexcept -> std::uint64_t {
    const auto& seat = Seat::current();
    seat.group->meet(*seat.lane,
        {.scope = scope,
            .site = __builtin_return_address(0),
            .value = data::outcomes::borrowed(static_cast<const std::byte*>(value), size),
            .gathered = data::outcomes::borrowed(static_cast<std::byte*>(gathered), size * most_lanes)});
    return seat.lane->met;
}

auto emulation_lanes_wait(const emulation_scope scope) noexcept -> void {
    const auto& seat = Seat::current();
    seat.group->meet(*seat.lane, {.scope = scope, .site = __builtin_return_address(0), .value = {}, .gathered = {}});
}

auto emulation_group_memory(const void* const key, const std::size_t size) noexcept -> void* { return Seat::current().group->memory(std::bit_cast<std::uintptr_t>(key), size).data(); }

auto emulation_lane_absent(const char*, std::uint32_t) noexcept -> void { __builtin_verbose_trap("Metal emulation", "A kernel reading another lane must run in a threadgroup"); }

auto emulation_rows_dispatch(const std::uint32_t rows,
    const std::uint32_t layers,
    const std::uint32_t workers,
    void (*const form)(const void* kernel, std::uint32_t row, std::uint32_t layer),
    const void* const kernel) noexcept -> void {
    distribute(std::uint64_t{rows} * layers, 1U, workers, [&](const auto& take) {
        consume(take, [&](std::uint64_t at) { form(kernel, static_cast<std::uint32_t>(at % rows), static_cast<std::uint32_t>(at / rows)); });
    });
}

auto emulation_groups_dispatch(const std::uint64_t groups,
    const std::uint32_t most,
    const std::uint32_t lanes,
    const std::uint32_t workers,
    std::uint32_t (*const counted)(const void* kernel, std::uint64_t group),
    void (*const form)(const void* kernel, std::uint64_t group, std::uint32_t index),
    const void* const kernel) noexcept -> emulation_dispatch {
    std::atomic<std::uint32_t> started{};
    std::atomic<std::uint32_t> parted{};
    const auto team = [&](const auto& next) {
        Group group{most, lanes};
        std::optional<std::uint64_t> chosen;
        const auto take = [&] noexcept {
            chosen = next();
            group.open(chosen ? counted(kernel, *chosen) : 0U);
        };
        std::barrier<std::remove_const_t<decltype(take)>> start{static_cast<std::ptrdiff_t>(most), take};
        const auto wait = [&] {
            start.arrive_and_wait();
            return chosen;
        };
        const auto member = [&](const std::uint32_t index) {
            consume(wait, [&](std::uint64_t at) {
                std::ranges::for_each(group.placed(index), [&](Lane& lane) {
                    Seat{.group = &group, .lane = &lane}.run([&] { form(kernel, at, index); });
                    group.leave(lane);
                });
            });
        };
        const bool ran = together(most, member);
        parted.fetch_add(!group.whole(), std::memory_order_relaxed);
        return ran;
    };
    const auto dispatch = [&] {
        distribute(groups, most, workers, [&](const auto& next) { started.fetch_add(completed(team, next), std::memory_order_relaxed); });
        return started.load(std::memory_order_relaxed) == 0U  ? emulation_dispatch_unavailable
               : parted.load(std::memory_order_relaxed) != 0U ? emulation_dispatch_divergent
                                                              : emulation_dispatch_complete;
    };
    return groups == 0U ? emulation_dispatch_complete : most == 0U ? emulation_dispatch_unavailable : dispatch();
}
