#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { field_rows_limit = 1U << 16U };

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__

#include "graphics/shading/numerics/iteration.h"

#define ROWS_OF(record) const device record*
#else
#define ROWS_OF(record) const record* _Nullable
#endif

#define ROWS(record) \
    typedef struct SLOT(rows) record##_rows { \
        ROWS_OF(record) first; \
        uint32_t count; \
        uint32_t offset; \
    } record##_rows

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <auto Name, typename Rows, typename Share, typename Rank>
static inline auto row_drawn(const Rows rows, const Share share_of, const Rank rank) -> uint {
    struct Nearest {
        float wait;
        uint index;
    };

    const auto sooner = [&](const uint index, const Nearest held) {
        const float share = share_of(index);
        const float wait = -metal::log(rank(rows.first[index].*Name)) / share;
        return share > 0.0F && wait < held.wait ? Nearest{wait, index} : held;
    };
    return fold(Steps<field_rows_limit>(rows.count), Nearest{INFINITY, 0U}, sooner).index;
}

template <auto Share, auto Name, typename Rows, typename Rank>
static inline auto row_drawn(const Rows rows, const Rank rank) -> uint {
    return row_drawn<Name>(rows, [&](const uint index) { return float(rows.first[index].*Share); }, rank);
}

template <typename Rows>
static inline auto row_at(const Rows rows, const uint entry) {
    const auto found = [&] { return rows.first[entry - 1U]; };
    return entry - 1U < rows.count ? found() : decltype(found()){};
}

template <auto Name, typename Rows>
static inline auto row_named(const Rows rows, const uint name) -> uint {
    const Steps<field_rows_limit> entries(rows.count);
    return fold(entries, 0U, [](const uint, const uint held) { return held + 1U; }, [&](const uint held) { return rows.first[held].*Name != name; });
}

#endif
