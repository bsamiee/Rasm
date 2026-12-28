#include <metal_stdlib>

#include "chains.hpp"
#include "graphics/scheduling/ordering.h"
#include "graphics/shading/numerics/iteration.h"
#include "paths.h"
#include "ribbons.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint restart = 1U << 31U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Chain_end {
    uint pieces;
    bool closed;
    uint turned;

    static auto of(const uint stored) -> Chain_end { return {stored >> 2U, (stored & 2U) != 0U, stored & 1U}; }

    auto stored() const -> uint { return pieces << 2U | uint(closed) << 1U | turned; }
};

struct Path_length {
    float length;
    bool restarted;

    static auto of(const uint stored) -> Path_length { return {as_type<float>(stored & ~restart), (stored & restart) != 0U}; }

    auto stored() const -> uint { return as_type<uint>(length) | (restarted ? restart : 0U); }

    auto then(const Path_length next) const -> Path_length { return {next.restarted ? next.length : length + next.length, restarted || next.restarted}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto reversed(const uint way) -> uint { return way == vector_none ? way : way ^ 1U; }

auto row_of(const uint way, const uint undirected) -> uint { return (way >> 1U) * (undirected + 1U) + (way & 1U); }

template <typename Step>
auto each_way(const uint piece, const uint undirected, const Step step) -> void {
    each(Steps<2U>(undirected + 1U), [&](const uint turned) { step(2U * piece + turned); });
}

auto key_of(const Chain_walk walk) -> uint { return walk.link != vector_none ? walk.lowest : walk.last; }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [WALKS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_chain_starts(device Chain_walk* const walks [[buffer(0)]],
    const device Chain_link* const links [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant uint& undirected [[buffer(3)]],
    const uint piece [[thread_position_in_grid]]) {
    const auto started = [&](const uint way) {
        const Chain_link link = links[piece];
        walks[row_of(way, undirected)] = {(way & 1U) == 0U ? link.before : reversed(link.after), way, way, 0U};
    };
    piece < count ? each_way(piece, undirected, started) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_chain_rounds(device Chain_walk* const walks [[buffer(0)]],
    const device Chain_walk* const held [[buffer(1)]],
    constant uint& count [[buffer(2)]],
    constant uint& undirected [[buffer(3)]],
    constant uint& reach [[buffer(4)]],
    const uint piece [[thread_position_in_grid]]) {
    const auto extended = [&](const uint index, const Chain_walk walk) {
        const Chain_walk beyond = held[row_of(walk.link, undirected)];
        const bool nearer = beyond.link == vector_none || beyond.lowest < walk.lowest;
        return Chain_walk{beyond.link, beyond.last, metal::min(walk.lowest, beyond.lowest), nearer ? (index + 1U) * reach + beyond.away : walk.away};
    };
    const auto walked = [&](const uint way) {
        const uint row = row_of(way, undirected);
        const Chain_walk own = held[row];
        walks[row] = fold(Steps<uint(Chain_limit::steps) - 1U>(), own, extended, [](const Chain_walk walk) { return walk.link != vector_none; });
    };
    piece < count ? each_way(piece, undirected, walked) : void();
}

// --- [CONTOURS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_chain_ends(device uint* const ends [[buffer(0)]],
    device uint* const starts [[buffer(1)]],
    const device Chain_walk* const walks [[buffer(2)]],
    const device Chain_link* const links [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    constant uint& undirected [[buffer(5)]],
    constant uint& least_loop [[buffer(6)]],
    const uint piece [[thread_position_in_grid]]) {
    const auto ended = [&](const uint way) {
        const Chain_walk walk = walks[row_of(way, undirected)];
        const Chain_link link = links[piece];
        const uint next = (way & 1U) == 0U ? link.after : reversed(link.before);
        const bool closed = walk.link != vector_none;
        const bool last = next == (closed ? walk.lowest : uint(vector_none));
        const uint key = key_of(walk);
        const auto named = [&] {
            ends[key >> 1U] = Chain_end{walk.away + 1U, closed, key & 1U}.stored();
            starts[key >> 1U] = 1U;
        };
        const bool kept = !closed || walk.away + 1U >= least_loop;
        last && kept && (walk.lowest & 1U) == 0U ? named() : void();
    };
    piece < count ? each_way(piece, undirected, ended) : void();
}

[[kernel]] void vector_chain_count(device uint& contours [[buffer(0)]], const device uint* const starts [[buffer(1)]], constant uint& count [[buffer(2)]], constant uint& room [[buffer(3)]]) {
    const uint needed = starts[count];
    contours = needed <= room ? needed : 0U;
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_chain_sizes(device uint* const sizes [[buffer(0)]],
    const device uint* const ends [[buffer(1)]],
    const device uint* const starts [[buffer(2)]],
    const device uint& contours [[buffer(3)]],
    constant uint& count [[buffer(4)]],
    const uint piece [[thread_position_in_grid]]) {
    const uint end = piece < count && contours > 0U ? ends[piece] : 0U;
    static_cast<void>(end != 0U ? (sizes[starts[piece]] = Chain_end::of(end).pieces) : end);
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_chain_places(device Chain_place* const places [[buffer(0)]],
    device vector_contour* const contours [[buffer(1)]],
    const device Chain_walk* const walks [[buffer(2)]],
    const device uint* const ends [[buffer(3)]],
    const device uint* const starts [[buffer(4)]],
    const device uint* const firsts [[buffer(5)]],
    const device uint& contour_count [[buffer(6)]],
    constant uint& count [[buffer(7)]],
    constant uint& undirected [[buffer(8)]],
    const uint piece [[thread_position_in_grid]]) {
    const auto placed = [&](const uint way) {
        const Chain_walk walk = walks[row_of(way, undirected)];
        const uint key = key_of(walk);
        const uint stored = ends[key >> 1U];
        const Chain_end end = Chain_end::of(stored);
        const auto joined = [&] {
            const uint contour = starts[key >> 1U];
            const uint first = firsts[contour];
            places[piece] = {contour, 2U * (first + walk.away) + (way & 1U)};
            walk.away == 0U ? void(contours[contour] = {first, end.pieces, uint(end.closed)}) : void();
        };
        stored != 0U && end.turned == (key & 1U) ? joined() : void();
    };
    piece < count ? void(places[piece] = {vector_none, 0U}) : void();
    (piece < count && contour_count > 0U) ? each_way(piece, undirected, placed) : void();
}

// --- [LENGTHS]

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_length_steps(
    device uint* const steps [[buffer(0)]], const device vector_joint* const joints [[buffer(1)]], constant uint& count [[buffer(2)]], const uint joint [[thread_position_in_grid]]) {
    const auto stepped = [&] {
        const float length = joint > 0U ? metal::distance(float3(joints[joint - 1U].position), float3(joints[joint].position)) : 0.0F;
        steps[joint] = Path_length{length, false}.stored();
    };
    joint < count ? stepped() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_length_starts(
    device uint* const steps [[buffer(0)]], const device vector_ribbon_path* const paths [[buffer(1)]], constant uint& count [[buffer(2)]], const uint path [[thread_position_in_grid]]) {
    (path < count && paths[path].joint_count > 0U) ? void(steps[paths[path].first_joint] = Path_length{0.0F, true}.stored()) : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_length_totals(
    device uint* const totals [[buffer(0)]], const device uint* const steps [[buffer(1)]], constant uint& count [[buffer(2)]], const uint block [[thread_position_in_grid]]) {
    const uint first = block * uint(Chain_limit::length_block);
    const auto summed = [&] {
        totals[block] = fold(Steps<uint(Chain_limit::length_block)>(count - first), Path_length{0.0F, false}, [&](const uint at, const Path_length held) {
            return held.then(Path_length::of(steps[first + at]));
        }).stored();
    };
    first <= count ? summed() : void();
}

[[kernel, required_threads_per_threadgroup(scheduling_group_threads, 1, 1)]] void vector_length_sums(device float* const sums [[buffer(0)]],
    const device uint* const steps [[buffer(1)]],
    const device float* const carries [[buffer(2)]],
    constant uint& count [[buffer(3)]],
    const uint block [[thread_position_in_grid]]) {
    const uint first = block * uint(Chain_limit::length_block);
    const auto summed = [&] {
        fold(Steps<uint(Chain_limit::length_block)>(count - first), Path_length{block > 0U ? carries[block - 1U] : 0.0F, false}, [&](const uint at, const Path_length held) {
            const Path_length next = held.then(Path_length::of(steps[first + at]));
            sums[first + at] = next.length;
            return next;
        });
    };
    first < count ? summed() : void();
}
