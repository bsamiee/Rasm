#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "morphology.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool grouped_table [[function_constant(imaging_extremum_constant_group)]];

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Swept_line {
    int2 extent;
    int2 axis;
    float sign;
    float reach;
    int radius;

    Swept_line(const imaging_extremum_line settings, const uint2 size)
        : extent(int2(size)),
          axis(settings.down == 0 ? int2(1, 0) : int2(metal::clamp(settings.across, -1, 1) * metal::clamp(settings.down, -1, 1), 1)),
          sign(metal::sign(settings.radius)),
          reach(metal::min(metal::abs(settings.radius), float(metal::max(size.x, size.y)))),
          radius(int(reach)) {}

    auto along(const int2 at) const -> int { return axis.y == 0 ? at.x : at.y; }

    auto centered(const uint2 size) const -> int2 { return (extent - int2(size)) / 2; }

    auto value(const metal::texture2d<float, metal::access::read> source, const int2 at) const -> float4 { return clamped(source, at - centered(texture_extent(source))); }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_extremum_runs(metal::texture2d_array<float, metal::access::write> runs [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant imaging_extremum_line& parameters [[buffer(0)]]) {
    const uint3 position = grid_index();
    const Swept_line line(parameters, texture_extent(runs));
    const int length = line.along(line.extent);
    const int window = 2 * line.radius + 1;
    const bool backward = position.z != 0U;
    fold(Steps<uint(shading_grid_longest_side)>(uint(length)), float4(-INFINITY), [&](const uint index, const float4 held) {
        const int step = backward ? length - 1 - int(index) : int(index);
        const int column = (int(position.x) + line.axis.x * step) % line.extent.x;
        const int2 at = line.axis.y == 0 ? int2(step, int(position.y)) : int2(column + line.extent.x * int(column < 0), step);
        const bool opened = step % window == (backward ? window - 1 : 0);
        const bool wrapped = line.axis.x * line.axis.y != 0 && at.x == ((line.axis.x > 0) == backward ? line.extent.x - 1 : 0);
        const float4 value = line.sign * line.value(source, at);
        const float4 peak = opened || wrapped ? value : metal::max(held, value);
        runs.write(peak, uint2(at), position.z);
        return peak;
    });
}

[[host_name("imaging_extremum")]] [[kernel]] void extremum(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> runs [[texture(2)]],
    constant imaging_extremum_line& parameters [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const Swept_line line(parameters, texture_extent(runs));
    const int2 position = int2(pixel) + line.centered(texture_extent(output));
    const auto room = [&](const int side, const int most) {
        const int2 heading = side * line.axis;
        const int2 free = metal::select(metal::select(int2(most), position, heading < 0), line.extent - 1 - position, heading > 0);
        return metal::min(most, metal::min(free.x, free.y));
    };
    const auto swept = [&] {
        const int window = 2 * line.radius + 1;
        const int ahead = room(1, line.radius);
        const int behind = room(-1, line.radius);
        const float4 through = runs.read(uint2(position + ahead * line.axis), 0U);
        const float4 onward = runs.read(uint2(position - behind * line.axis), 1U);
        const int place = line.along(position);
        const bool joined = (place + ahead) / window != (place - behind) / window;
        const float4 nearest = joined ? metal::max(through, onward) : behind < line.radius ? through : onward;
        const auto beyond = [&](const int side) { return line.sign * line.value(source, position + side * room(side, line.radius + 1) * line.axis); };
        const float share = line.reach - float(line.radius);
        return line.sign * (share > 0.0F ? metal::mix(nearest, metal::max3(nearest, beyond(1), beyond(-1)), share) : nearest);
    };
    output.write(line.sign != 0.0F ? swept() : line.value(source, position), pixel);
}

[[kernel]] void imaging_extremum_table(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    constant float& radius [[buffer(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]],
    const uint waves [[simdgroups_per_threadgroup]]) {
    threadgroup float4 extrema[group_waves];
    threadgroup float4 merged;
    const uint2 position = grouped_table ? grid_group(group, size) : grid_position();
    const Worker worker = grouped_table ? Worker{index, size.x * size.y} : Worker{0U, 1U};
    const float sign = metal::sign(radius);
    const uint2 extent = texture_extent(table);
    const float4 own = fold_share<uint(shading_grid_longest_side) * uint(shading_grid_longest_side)>(extent.x * extent.y, worker, float4(-INFINITY), [&](const uint tap, const float4 held) {
        const uint2 place(tap % extent.x, tap / extent.x);
        return metal::max(held, sign * clamped(source, int2(position), int2(place) - int2(extent / 2U)) - table.read(place).r);
    });
    const auto peak = [&] {
        return group_reduced(
            own, float4(-INFINITY), extrema, merged, {wave, waves}, [](const float4 value) { return metal::simd_max(value); }, [](const float4 a, const float4 b) { return metal::max(a, b); });
    };
    const float4 value = grouped_table ? peak() : own;
    worker.lane == 0U ? output.write(sign * value, position) : void();
}
