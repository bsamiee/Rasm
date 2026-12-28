#pragma once

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/iteration.h"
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
    float aspect = 1.0F;

    auto site(const uint slot) const -> device packed_ushort2& { return sites[Polarities * (slot * extent.x + column) + (Polarities - 1U) * uint(polarity)]; }

    auto folded(const uint row) const -> uint { return metal::min(row, row - extent.y); }

    auto entry(const uint row) const -> ushort2 { return offsets[folded(row) * extent.x + column]; }

    auto belongs(const uint row) const -> bool { return ((entry(row).x & edt_inside) != 0U) == polarity; }

    auto offset(const uint row) const -> int {
        const ushort2 steps = entry(row) & edt_absent;
        return belongs(row) ? 0 : metal::min(steps.x, steps.y) == edt_absent ? INT_MAX : steps.x <= steps.y ? int(steps.x) : -int(steps.y);
    }

    auto reach(const uint row, const uint from) const -> int2 { return int2(offset(from), int(row) - int(from)); }

    auto envelope() const -> uint {
        constexpr float limit = float(1U << 30U);
        const uint rows = laps * extent.y;
        return fold(
            Steps<2U * edt_inside>(2U * rows),
            uint2(0U),
            [&](const uint, const uint2 held) {
                const uint row = held.x;
                const uint count = held.y;
                const int dx = offset(row);
                const auto insert = [&] {
                    const auto crossed = [&] {
                        const ushort2 top = site(count - 1U);
                        const int previous = offset(top.x);
                        const int delta = int(row) - int(top.x);
                        const uint midpoint = metal::hadd(row, uint(top.x));
                        const int odd = int((row ^ uint(top.x)) & 1U);
                        const int squares = (dx - previous) * (dx + previous);
                        const int numerator = (aspect == 1.0F ? squares : int(metal::clamp(metal::round(aspect * float(squares)), -limit, limit))) + odd * delta;
                        const int negative = int(numerator < 0);
                        const uint start = uint(metal::max(0, int(midpoint) + 1 + (numerator + negative) / (2 * delta) - negative));
                        return uint2(start, start <= top.y);
                    };
                    const uint2 start = count > 0U ? crossed() : uint2(0U);
                    const auto pushed = [&] { return (site(count) = ushort2(uint2(row, start.x)), uint2(row + 1U, count + 1U)); };
                    return start.y != 0U ? uint2(row, count - 1U) : start.x < rows ? pushed() : uint2(row + 1U, count);
                };
                return dx < INT_MAX ? insert() : uint2(row + 1U, count);
            },
            [&](const uint2 held) { return held.x < rows; })
            .y;
    }

    template <typename Visit>
    auto rows(const Visit visit) const -> void {
        const uint count = envelope();
        const uint first = (laps - 1U) * extent.y / 2U;
        fold(Steps<edt_inside>(first + extent.y), 0U, [&](const uint row, const uint slot) {
            const uint held = slot + 1U < count && uint(site(slot + 1U).y) <= row ? slot + 1U : slot;
            return row >= first && (Polarities == 1U || !belongs(row)) ? visit(row, held, count) : held;
        });
    }

    template <typename Write>
    auto nearest(const Write write) const -> void {
        rows([&](const uint row, const uint slot, const uint count) {
            const auto placed = [&] { return reach(row, uint(site(slot).x)); };
            return write(folded(row), count != 0U && !belongs(row) ? placed() : int2(INT_MAX), slot);
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Inside>
static inline auto edt_row(const uint width, const uint row, const uint direction, device ushort* const offsets, const Inside inside, const uint laps = 1U) -> void {
    fold(Steps<edt_inside>(laps * width), edt_absent, [&](const uint step, const ushort previous) {
        const uint along = metal::min(step, step - width);
        const uint x = direction == 0U ? along : width - 1U - along;
        const ushort polarity = inside(uint2(x, row)) ? edt_inside : ushort(0U);
        const bool crossed = step != 0U && (previous & edt_inside) != polarity;
        const ushort distance = crossed ? ushort(1U) : metal::min(ushort((previous & edt_absent) + 1U), edt_absent);
        const ushort entry = polarity | distance;
        offsets[2U * (row * width + x) + direction] = entry;
        return entry;
    });
}

#endif
