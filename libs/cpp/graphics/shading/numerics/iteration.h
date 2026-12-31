#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "data/parameters/parameter.h"
#elifdef __cplusplus
#include <algorithm>
#include <concepts>
#include <cstdint>
#include <numeric>
#include <ranges>
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

template <uint Most>
struct Steps {
    uint count = Most;

    constexpr Steps() = default;

    explicit constexpr Steps(const uint wanted)
        : count(wanted <= Most          ? wanted
                : wanted <= 0x7FFFFFFFU ? Most
                                        : 0U) {}

    explicit constexpr Steps(const float wanted)
        : Steps(wanted >= 1.0F ? wanted < float(Most) ? uint(wanted) : Most : 0U) {}
};

template <typename T>
struct Bisection {
    T before;
    T after;

    auto middle() const -> T { return 0.5F * (before + after); }
};

template <typename Read>
struct Crossing {
    float before;
    float at;
    Read read;
    bool met = false;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOPS]

template <uint Most, typename State, typename Step, typename... Continue>
[[gnu::always_inline]] static inline auto fold(const Steps<Most> steps, State state, const Step step, const Continue... continuing) -> State {
    const uint rounds = metal::min(steps.count, Most);
    for (uint index = 0U; index < rounds && (... && continuing(state));) {
        const uint next = index + 1U;
        state = step(index, state);
        index = next;
    }
    return state;
}

template <uint Most, typename Body>
[[gnu::always_inline]] static inline auto each(const Steps<Most> steps, const Body body) -> uint {
    return fold(steps, 0U, [&](const uint index, const uint) { return (body(index), index + 1U); });
}

template <uint Width, typename State, typename Step>
[[gnu::always_inline]] static inline auto fold_chunks(const uint count, const State start, const Step step) -> State {
    constexpr uint most = (~0U - 1U) / Width + 1U;
    return fold(Steps<most>(count / Width + uint(count % Width != 0U)), start, [&](const uint chunk, const State held) {
        const uint first = chunk * Width;
        return step(first, Steps<Width>(metal::min(count - first, Width)), held);
    });
}

template <uint Most, typename State, typename Source, typename Next, typename Step, typename... Continue>
[[gnu::always_inline]] static inline auto fold_sources(const Steps<Most> budget, const Source first, const State start, const Next next, const Step step, const Continue... continuing) -> State {
    struct Cursor {
        Source source;
        uint item;
        State state;
    };

    const auto advanced = [&](const uint, const Cursor held) __attribute__((always_inline)) {
        const auto visited = [&]() __attribute__((always_inline)) { return Cursor{held.source, held.item + 1U, step(held.source, held.item, held.state)}; };
        const auto entered = [&]() __attribute__((always_inline)) { return Cursor{next(held.source), 0U, held.state}; };
        return held.item < held.source.count ? visited() : entered();
    };
    const auto wanted = [&](const thread Cursor& held) { return (held.item < held.source.count || held.source.pending()) && (... && continuing(held.source, held.state)); };
    return fold(budget, Cursor{first, 0U, start}, advanced, wanted).state;
}

template <uint Most, typename State, typename Open, typename Step, typename... Continue>
[[gnu::always_inline]] static inline auto fold_groups(const Steps<Most> budget, const uint groups, const State start, const Open open, const Step step, const Continue... continuing) -> State {
    struct Group {
        decltype(open(0U)) opened;
        uint count;
        uint next;
        uint last;

        auto pending() const -> bool { return next < last; }
    };

    const auto entered = [&](const Group held) __attribute__((always_inline)) {
        const auto opened = open(held.next);
        return Group{opened, opened.count, held.next + 1U, held.last};
    };
    const auto visited = [&](const Group held, const uint item, const State state) __attribute__((always_inline)) { return step(held.opened, item, state); };
    const auto wanted = [&](const thread Group& held, const thread State& state) __attribute__((always_inline)) { return (... && continuing(held.opened, state)); };
    return fold_sources(budget, Group{{}, 0U, 0U, groups}, start, entered, visited, wanted);
}

template <uint Halvings = uint(sizeof(uint) * 8U), typename Predicate>
static inline auto partition_point(const uint first, const uint last, const Predicate before) -> uint {
    const auto bisect = [&](const uint, const uint2 span) {
        const uint middle = metal::hadd(span.x, span.y);
        return before(middle) ? uint2(middle + 1U, span.y) : uint2(span.x, middle);
    };
    return fold(Steps<Halvings>(), uint2(first, last), bisect, [](const uint2 span) { return span.x < span.y; }).x;
}

// --- [CROSSINGS]

MEANING("The span in which a value stops lying before what is sought, halved a stated number of times, each lane by itself") template <uint Halvings, typename T, typename Before>
[[gnu::always_inline]] static inline auto bisected(const Bisection<T> span, const Before before) -> Bisection<T> {
    return fold(Steps<Halvings>(), span, [&](const uint, const Bisection<T> held) __attribute__((always_inline)) {
        const T middle = held.middle();
        const auto early = before(middle);
        return Bisection<T>{metal::select(held.before, middle, early), metal::select(middle, held.after, early)};
    });
}

static inline auto gap_left(const float read) -> float { return read; }

static inline auto gap_left(const float3 read) -> float { return read.x; }

template <uint Halvings, uint Most, typename Read, typename Next, typename Gap, typename... Continue>
[[gnu::always_inline]] static inline auto first_crossing(const Steps<Most> steps, const Crossing<Read> start, const Next next, const Gap gap, const Continue... continuing) -> Crossing<Read> {
    const auto walked = [&](const uint index, const Crossing<Read> held) __attribute__((always_inline)) {
        const float distance = next(index, held);
        const Read found = gap(distance, held.read);
        return Crossing<Read>{held.at, distance, found, gap_left(held.read) >= 0.0F && gap_left(found) < 0.0F};
    };
    const auto halved = [&](const uint, const Crossing<Read> held) __attribute__((always_inline)) {
        const float middle = 0.5F * (held.before + held.at);
        const Read found = gap(middle, held.read);
        return gap_left(found) < 0.0F ? Crossing<Read>{held.before, middle, found, true} : Crossing<Read>{middle, held.at, held.read, true};
    };
    const Crossing<Read> crossed = fold(steps, start, walked, [&](const Crossing<Read> held) { return !held.met && (... && continuing(held)); });
    return fold(Steps<Halvings>(crossed.met ? Halvings : 0U), crossed, halved);
}

// --- [FLOWS]

MEANING("What a flow gives half a step on from a place, by which one step along a curved way ends where it should (the midpoint rule)") template <typename Point, typename Flow>
[[gnu::always_inline]] static inline auto midway(const Point at, const float step, const Flow flow) {
    return flow(at + 0.5F * step * flow(at));
}

// --- [PACKS]

template <int From, int To, typename T, typename Step>
[[gnu::always_inline]] static inline auto unrolled(const T start, const Step step) -> T {
    return [&]<int... At>(T held, metal::integer_sequence<int, At...>) __attribute__((always_inline)) {
        ((held = step(From + At, held)), ...);
        return held;
    }(start, metal::make_integer_sequence<int, To - From>{});
}

template <int L, typename T, typename Lane>
[[gnu::always_inline]] static inline auto lanes_of(const Lane lane) -> metal::vec<T, L> {
    return [&]<int... Axis>(metal::integer_sequence<int, Axis...>) __attribute__((always_inline)) { return metal::vec<T, L>{T(lane(Axis))...}; }(metal::make_integer_sequence<int, L>{});
}

template <int L>
static inline auto highest_lane(const metal::vec<float, L> held) -> int {
    return unrolled<1, L>(0, [&](const int axis, const int peak) { return held[axis] > held[peak] ? axis : peak; });
}

template <uint Count, typename Value>
[[gnu::always_inline]] static inline auto collected(const Value value) {
    return [&]<uint... At>(metal::integer_sequence<uint, At...>)
               __attribute__((always_inline)) { return metal::array<decltype(value(0U)), Count>{{value(At)...}}; }(metal::make_integer_sequence<uint, Count>{});
}

template <auto First, auto... Rest, typename Code, typename Then>
[[gnu::always_inline]] static inline auto chosen(const Code code, const Then then) {
    if constexpr (sizeof...(Rest) == 0) {
        return then(metal::integral_constant<decltype(First), First>{});
    } else {
        return code == First ? then(metal::integral_constant<decltype(First), First>{}) : chosen<Rest...>(code, then);
    }
}

// --- [RANKING]

template <uint Most>
struct Ranking {
    static constexpr constant uint lanes = 4U;
    static constexpr constant uint groups = Most / lanes;
    metal::array<float4, groups> orders = collected<groups>([](const uint) { return float4(INFINITY); });
    metal::array<uint4, groups> visits = {};

    auto order(const uint rank) const -> float { return orders[rank / lanes][rank % lanes]; }

    auto visit(const uint rank) const -> uint { return visits[rank / lanes][rank % lanes]; }

    template <typename Lanes, typename Lane>
    auto entered(const metal::array<Lanes, groups> held, const float order, const Lane added) const -> metal::array<Lanes, groups> {
        return collected<groups>([&](const uint group) {
            const float4 before(group > 0U ? orders[group - 1U].w : -INFINITY, orders[group].xyz);
            const Lanes earlier(group > 0U ? held[group - 1U].w : added, held[group].xyz);
            return metal::select(metal::select(Lanes(added), earlier, before > order), held[group], orders[group] <= order);
        });
    }

    auto met(const float order, const uint visit) const -> Ranking { return {entered(orders, order, order), entered(visits, order, visit)}; }
};

#elifdef __cplusplus

namespace graphics::shading {

// --- [TYPES] ---------------------------------------------------------------------------

template <std::floating_point T>
struct Bisection {
    T before;
    T after;

    constexpr auto middle() const -> T { return std::midpoint(before, after); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::uint32_t Halvings, std::floating_point T, std::predicate<T> Before>
constexpr auto bisected(const Bisection<T>& span, const Before& before) -> Bisection<T> {
    return std::ranges::fold_left(std::views::indices(Halvings), span, [&](const Bisection<T>& held, std::uint32_t) {
        const auto middle = held.middle();
        return before(middle) ? Bisection<T>{middle, held.after} : Bisection<T>{held.before, middle};
    });
}

}

#endif
