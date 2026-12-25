#pragma once

#ifdef __METAL_VERSION__

#include "primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant ushort edt_inside = 0x8000U;
constexpr constant ushort edt_absent = edt_inside - 1U;

// --- [TYPES] ---------------------------------------------------------------------------

template <uint Polarities>
struct Edt_line {
    const device packed_ushort2* offsets;
    device packed_ushort2* sites;
    uint2 extent;
    uint column;
    bool polarity;
    uint laps = 1U;

    auto site(const uint slot) const -> device packed_ushort2& { return sites[Polarities * (slot * extent.x + column) + (Polarities - 1U) * uint(polarity)]; }

    auto belongs(const ushort flags) const -> bool { return ((flags & edt_inside) != 0U) == polarity; }

    auto offset(const uint row) const -> int {
        const ushort2 entry = offsets[row % extent.y * extent.x + column];
        const ushort2 steps = entry & edt_absent;
        return belongs(entry.x) ? 0 : metal::min(steps.x, steps.y) == edt_absent ? INT_MAX : steps.x <= steps.y ? int(steps.x) : -int(steps.y);
    }

    auto envelope() const -> uint {
        return fold(0U, laps * extent.y, 1U, 0U, [&](const uint row, const uint count) {
            const int dx = offset(row);
            const auto insert = [&] {
                const auto trimmed = [&](const uint, const uint2 stack) {
                    const ushort2 top = site(stack.x - 1U);
                    const int previous = offset(top.x);
                    const int delta = int(row) - int(top.x);
                    const uint midpoint = metal::hadd(row, uint(top.x));
                    const int odd = int((row ^ uint(top.x)) & 1U);
                    const int numerator = (dx - previous) * (dx + previous) + odd * delta;
                    const int negative = int(numerator < 0);
                    const uint start = uint(metal::max(0, int(midpoint) + 1 + (numerator + negative) / (2 * delta) - negative));
                    return start <= top.y ? uint2(stack.x - 1U, 0U) : uint2(stack.x, start);
                };
                const uint2 entry = fold(0U, count, 1U, uint2(count, 0U), trimmed, [](const uint2 stack) { return stack.y == 0U; });
                const auto pushed = [&] { return (site(entry.x) = ushort2(uint2(row, entry.y)), entry.x + 1U); };
                return entry.y < laps * extent.y ? pushed() : entry.x;
            };
            return dx < INT_MAX ? insert() : count;
        });
    }

    template <typename Write>
    auto nearest(const Write write) const -> void {
        const uint count = envelope();
        const uint first = (laps - 1U) * extent.y / 2U;
        fold(0U, first + extent.y, 1U, 0U, [&](const uint row, const uint slot) {
            const uint held = slot + 1U < count && uint(site(slot + 1U).y) <= row ? slot + 1U : slot;
            const auto placed = [&]() {
                const uint from = uint(site(held).x);
                return int2(offset(from), int(row) - int(from));
            };
            const uint folded = row % extent.y;
            const bool opposite = !belongs(offsets[folded * extent.x + column].x);
            return row >= first && (Polarities == 1U || opposite) ? write(folded, opposite && count != 0U ? placed() : int2(INT_MAX), held) : held;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Inside>
static inline auto edt_row(const uint width, const uint row, const uint direction, device ushort* const offsets, const Inside inside, const uint laps = 1U) -> void {
    fold(0U, laps * width, 1U, edt_absent, [&](const uint step, const ushort previous) {
        const uint x = direction == 0U ? step % width : width - 1U - step % width;
        const ushort polarity = inside(uint2(x, row)) ? edt_inside : ushort(0U);
        const bool crossed = step != 0U && (previous & edt_inside) != polarity;
        const ushort distance = crossed ? ushort(1U) : metal::min(ushort((previous & edt_absent) + 1U), edt_absent);
        const ushort entry = polarity | distance;
        offsets[2U * (row * width + x) + direction] = entry;
        return entry;
    });
}

#endif
