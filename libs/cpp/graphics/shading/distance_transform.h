#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include "graphics/shading/primitives.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant ushort edt_absent = 0x7FFFU;
constexpr constant ushort edt_inside = 0x8000U;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Inside>
static inline auto edt_row(const uint width, const uint row, const uint direction, device ushort* const offsets, const Inside inside) -> void {
    const auto column = [&](const uint step) { return direction == 0U ? step : width - 1U - step; };
    const ushort first = (inside(uint2(column(0U), row)) ? edt_inside : ushort(0U)) | edt_absent;
    fold(0U, width, 1U, first, [&](const uint step, const ushort previous) {
        const uint x = column(step);
        const ushort polarity = inside(uint2(x, row)) ? edt_inside : ushort(0U);
        const ushort distance = (previous & edt_inside) == polarity ? metal::min(ushort((previous & edt_absent) + 1U), edt_absent) : ushort(1U);
        const ushort entry = polarity | distance;
        offsets[2U * (row * width + x) + direction] = entry;
        return entry;
    });
}

// --- [MODELS] --------------------------------------------------------------------------

template <uint Polarities>
struct Edt_line {
    const device packed_ushort2* offsets;
    device packed_ushort2* sites;
    uint2 extent;
    uint column;
    bool polarity;

    auto site(const uint slot) const -> device packed_ushort2& { return sites[Polarities * (slot * extent.x + column) + (Polarities - 1U) * uint(polarity)]; }

    auto offset(const uint row) const -> int {
        const ushort2 held = offsets[row * extent.x + column];
        const ushort2 steps = held & edt_absent;
        const bool own = ((held.x & edt_inside) != 0U) == polarity;
        return own ? 0 : metal::min(steps.x, steps.y) == edt_absent ? INT_MAX : steps.x <= steps.y ? int(steps.x) : -int(steps.y);
    }

    auto cost(const uint row) const -> int {
        const int dx = offset(row);
        return dx == INT_MAX ? INT_MAX : dx * dx;
    }

    auto pushed(const uint count, const ushort2 entry) const -> uint {
        site(count) = entry;
        return count + 1U;
    }

    auto envelope() const -> uint {
        return fold(
            0U,
            2U * extent.y,
            1U,
            uint2(0U),
            [&](const uint, const uint2 state) {
                const uint row = state.x;
                const uint count = state.y;
                const int height = cost(row);
                const bool present = height != INT_MAX;
                const ushort2 top = present && count != 0U ? ushort2(site(count - 1U)) : ushort2(0U);
                const auto crossing = [&]() {
                    const int delta = int(row) - int(top.x);
                    const int numerator = height - cost(uint(top.x)) + delta * (int(row) + int(top.x));
                    return numerator < 0 ? 0U : uint(numerator / (2 * delta)) + 1U;
                };
                const uint start = present && count != 0U ? crossing() : 0U;
                const bool covered = present && count != 0U && start <= uint(top.y);
                const uint kept = present && !covered && start < extent.y ? pushed(count, ushort2(uint2(row, start))) : covered ? count - 1U : count;
                return uint2(row + uint(!covered), kept);
            },
            [&](const uint2 state) { return state.x < extent.y; })
            .y;
    }

    template <typename Write>
    auto nearest(const Write write) const -> void {
        const uint count = envelope();
        fold(0U, extent.y, 1U, 0U, [&](const uint row, const uint slot) {
            const uint held = slot + 1U < count && uint(site(slot + 1U).y) <= row ? slot + 1U : slot;
            const auto placed = [&]() {
                const uint from = uint(site(held).x);
                return int2(offset(from), int(row) - int(from));
            };
            const bool opposite = offset(row) != 0;
            return Polarities == 1U || opposite ? write(row, opposite && count != 0U ? placed() : int2(INT_MAX), held) : held;
        });
    }
};

#endif
