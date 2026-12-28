#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#else
#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct imaging_distance_transform {
    float threshold MEANING("A texel is a site where a chosen channel lies above this");
    uint32_t first MEANING("Channels that make the first set of sites, bit 0 for red");
    uint32_t second MEANING("Channels that make the second set of sites, 0 for none");
    uint32_t complement MEANING("1 to make the second set of the texels that fail its test");
    metal_wrap_mode_code across MEANING("Periodic where the right edge continues at the left one. Every other mode ends at the edge");
    metal_wrap_mode_code down;
    packed_float2 texel_size MEANING("Width and height of a texel in the unit of the distance");
} imaging_distance_transform;

typedef enum __attribute__((enum_extensibility(closed))) imaging_distance_role : uint32_t {
    imaging_distance_role_mask MEANING("Picture whose channels mark the sites"),
    imaging_distance_role_sites MEANING("Nearest site of the first set in red and green and of the second in blue and alpha, as (column + 1, row + 1) / 65,535, 0 for none"),
    imaging_distance_role_field
    MEANING("Distance to the edge between the sets in red, below 0 on the first, and the direction away from that edge in green and blue. 65,504 either way where a set is empty")
} imaging_distance_role;

static_assert(sizeof(imaging_distance_transform) == 32U && alignof(imaging_distance_transform) == 4U);
static_assert(__builtin_offsetof(imaging_distance_transform, across) == 16U && __builtin_offsetof(imaging_distance_transform, texel_size) == 24U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline uint32_t imaging_distance_sets(const imaging_distance_transform transform) { return transform.second != 0U ? 2U : 1U; }

static inline uint32_t imaging_distance_laps(const metal_wrap_mode_code wrap) { return wrap == metal_wrap_mode_code_periodic ? 2U : 1U; }

#ifndef __METAL_VERSION__
static inline uint64_t imaging_distance_bytes(const imaging_distance_transform transform, const uint32_t width, const uint32_t height) {
    const uint64_t texels = width;
    return texels * height * imaging_distance_sets(transform) * (4U * imaging_distance_laps(transform.down) + 2U);
}

[[gnu::nothrow]] MEANING("Passes that find the nearest site of each set, or the distance to the edge between two") size_t imaging_distance_plan(
    const imaging_distance_transform* _Nonnull transform, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else

// --- [TYPES] ---------------------------------------------------------------------------

struct Site_column {
    static constexpr constant uint longest = SHRT_MAX;
    static constexpr constant short absent = SHRT_MIN;

    const device short* offsets;
    device packed_ushort2* sites;
    uint2 pitch;
    uint height;
    uint laps = 1U;
    float aspect = 1.0F;

    auto folded(const uint row) const -> uint { return metal::min(row, row - height); }

    auto offset(const uint row) const -> int { return offsets[folded(row) * pitch.x]; }

    auto site(const uint slot) const -> device packed_ushort2& { return sites[slot * pitch.y]; }

    auto reach(const uint row, const uint from) const -> int2 { return int2(offset(from), int(row) - int(from)); }

    auto envelope() const -> uint {
        const uint rows = laps * height;
        return fold(
            Steps<4U * longest>(2U * rows),
            uint2(0U),
            [&](const uint, const uint2 held) {
                const uint row = held.x;
                const uint count = held.y;
                const int across = offset(row);
                const auto inserted = [&] {
                    const auto crossed = [&] {
                        const uint2 top = uint2(ushort2(site(count - 1U)));
                        const int previous = offset(top.x);
                        const int apart = int(row - top.x);
                        const int squares = (across - previous) * (across + previous);
                        const auto exact = [&] {
                            const int numerator = squares + int((row ^ top.x) & 1U) * apart;
                            const int negative = int(numerator < 0);
                            return uint(metal::max(0, int(metal::hadd(row, top.x)) + 1 + (numerator + negative) / (2 * apart) - negative));
                        };
                        const auto stretched = [&] {
                            const float passed = 0.5F * (float(row + top.x) + aspect * float(squares) / float(apart));
                            return uint(metal::clamp(metal::floor(passed) + 1.0F, 0.0F, float(rows)));
                        };
                        const uint start = aspect == 1.0F ? exact() : stretched();
                        return uint2(start, start <= top.y);
                    };
                    const uint2 start = count > 0U ? crossed() : uint2(0U);
                    const auto pushed = [&] { return (site(count) = ushort2(uint2(row, start.x)), uint2(row + 1U, count + 1U)); };
                    return start.y != 0U ? uint2(row, count - 1U) : start.x < rows ? pushed() : uint2(row + 1U, count);
                };
                return across != absent ? inserted() : uint2(row + 1U, count);
            },
            [&](const uint2 held) { return held.x < rows; })
            .y;
    }

    template <typename Visit>
    auto walk(const Visit visit) const -> void {
        const uint count = envelope();
        const uint rows = laps * height;
        const uint first = (rows - height) / 2U;
        fold(Steps<2U * longest>(rows - first), count, [&](const uint step, const uint held) {
            const uint row = rows - 1U - step;
            const uint left = held > 0U && uint(ushort2(site(held - 1U)).y) == row ? held - 1U : held;
            row < first + height ? visit(row, held, count) : void();
            return left;
        });
    }
};

struct Nearest_sites {
    const device packed_ushort2* sites;
    uint2 extent;
    uint sets;
    uint laps;

    Nearest_sites(const device packed_ushort2* const stored, const uint2 size, const imaging_distance_transform transform)
        : sites(stored), extent(size), sets(imaging_distance_sets(transform)), laps(imaging_distance_laps(transform.down)) {}

    auto operator()(const uint2 position, const uint set) const -> int2 {
        const uint row = position.y + (position.y < (laps - 1U) * extent.y / 2U ? extent.y : 0U);
        const auto stored = [&] { return ushort2(sites[sets * (row * extent.x + position.x) + set]); };
        const ushort2 site = set < sets ? stored() : ushort2(USHRT_MAX);
        return site.x == USHRT_MAX ? int2(-1) : int2(site);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto offset_storage(device packed_ushort2* const storage, const uint2 extent, const imaging_distance_transform transform) -> device short* {
    return reinterpret_cast<device short*>(storage + imaging_distance_sets(transform) * imaging_distance_laps(transform.down) * extent.x * extent.y);
}

template <typename Marked>
static inline auto site_offsets(const uint width, const uint laps, device short* const offsets, const uint pitch, const Marked marked) -> void {
    constexpr uint unfound = Site_column::longest + 1U;
    const uint kept = (laps - 1U) * width;
    const auto swept = [&](const auto step) { return fold(Steps<2U * Site_column::longest>(laps * width), unfound, step); };
    const auto ahead = [&](const uint previous, const bool site) { return site ? 0U : metal::min(previous + 1U, unfound); };
    swept([&](const uint step, const uint previous) {
        const uint column = metal::min(step, step - width);
        const uint distance = ahead(previous, marked(column));
        step >= kept ? void(offsets[column * pitch] = distance == unfound ? Site_column::absent : short(distance)) : void();
        return distance;
    });
    swept([&](const uint step, const uint previous) {
        const uint column = width - 1U - metal::min(step, step - width);
        const short before = offsets[column * pitch];
        const uint distance = ahead(previous, before == 0);
        const bool nearer = distance < (before == Site_column::absent ? unfound : uint(before));
        (step >= kept && nearer) ? void(offsets[column * pitch] = short(-int(distance))) : void();
        return distance;
    });
}

static inline auto site_label(const int4 sites) -> float4 { return float4(sites + 1) / float(USHRT_MAX); }

static inline auto labeled_sites(const float4 label) -> int4 { return int4(metal::rint(label * float(USHRT_MAX))) - 1; }

#endif
