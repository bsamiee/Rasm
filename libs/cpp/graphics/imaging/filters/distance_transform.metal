#include <metal_stdlib>

#include "graphics/imaging/relief/padding.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "distance_transform.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool covered_stated [[function_constant(imaging_distance_constant_covered)]];
constant bool antialiased [[function_constant(imaging_distance_constant_antialiased)]];

namespace {

constexpr constant uint longest_side = SHRT_MAX;
constexpr constant short no_site = SHRT_MIN;
constexpr constant float edge_reach = 2.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Marks {
    bool4 channels;
    float threshold;
    bool sought;

    static auto of(const imaging_distance_transform transform, const uint set) -> Marks {
        const uint bits = set == 0U ? transform.first : transform.second;
        return {bool4((uint4(bits) >> uint4(0U, 1U, 2U, 3U)) & 1U), transform.threshold, set == 0U || transform.complement == 0U};
    }

    auto holds(const float4 texel) const -> bool {
        const bool4 reached = antialiased ? texel >= threshold : texel > threshold;
        return metal::any(reached && channels) == sought;
    }

    MEANING("Texels from its middle to the edge, above 0 where the shape covers more than the threshold") auto inset(const float4 texel) const -> float {
        const float4 shares = metal::select(float4(0.0F), texel, channels);
        const float excess = metal::max(metal::max(shares.x, shares.y), metal::max(shares.z, shares.w)) - threshold;
        const float span = metal::max(excess < 0.0F ? threshold : 1.0F - threshold, FLT_MIN);
        return metal::clamp(0.5F * excess / span, -0.5F, 0.5F);
    }
};

struct Charts {
    metal::texture2d<uint, metal::access::read> numbers;
    Covered_sites covered;

    MEANING("Number of the chart a texel lies in or past") auto operator()(const uint2 at) const -> uint {
        const uint own = read_or(numbers, at, uint4(0U)).x;
        return covered_stated && own == 0U && !metal::is_null_texture(numbers) ? numbers.read(covered.nearest(at)).x : own;
    }

    template <typename Visit>
    auto runs(const uint length, const uint2 origin, const uint2 step, const Visit visit) const -> void {
        const auto chart = [&](const uint place, const uint) { return (*this)(origin + place * step); };
        metal::is_null_texture(numbers) ? visit(0U, 0U, length) : each_run(length, chart, visit);
    }
};

struct Site_column {
    const device short* offsets;
    device packed_ushort2* sites;
    uint pitch;
    uint height;
    uint laps;
    float aspect;

    auto folded(const uint row) const -> uint { return metal::min(row, row - height); }

    auto offset(const uint row) const -> int { return offsets[folded(row) * pitch]; }

    auto site(const uint slot) const -> uint2 { return uint2(ushort2(sites[slot * pitch])); }

    auto reach(const uint row, const uint from) const -> int2 { return int2(offset(from), int(row) - int(from)); }

    auto envelope() const -> uint {
        const uint rows = laps * height;
        return fold(
            Steps<4U * longest_side>(2U * rows),
            uint2(0U),
            [&](const uint, const uint2 held) {
                const uint row = held.x;
                const uint count = held.y;
                const int across = offset(row);
                const auto inserted = [&] {
                    const auto crossed = [&] {
                        const uint2 top = site(count - 1U);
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
                    const auto pushed = [&] {
                        sites[count * pitch] = ushort2(uint2(row, start.x));
                        return uint2(row + 1U, count + 1U);
                    };
                    return start.y != 0U ? uint2(row, count - 1U) : start.x < rows ? pushed() : uint2(row + 1U, count);
                };
                return across != no_site ? inserted() : uint2(row + 1U, count);
            },
            [&](const uint2 held) { return held.x < rows; })
            .y;
    }

    MEANING("Visits each row, the last one first, with how many sites lie up to the nearest one, and with all of them") template <typename Visit>
    auto walk(const Visit visit) const -> void {
        const uint count = envelope();
        const uint rows = laps * height;
        const uint first = (rows - height) / 2U;
        fold(Steps<2U * longest_side>(rows - first), count, [&](const uint step, const uint held) {
            const uint row = rows - 1U - step;
            const uint left = held > 0U && site(held - 1U).y == row ? held - 1U : held;
            row < first + height ? visit(row, held, count) : void();
            return left;
        });
    }
};

struct Columns {
    imaging_distance_transform transform;
    Charts charts;
    uint2 extent;
    uint2 line MEANING("Column and set of sites");
    const device short* offsets;
    device packed_ushort2* sites;

    MEANING("Visits each run of the column that lies in one chart, with its first texel and its sites") template <typename Visit>
    auto walk(const Visit visit) const -> void {
        const uint sets = imaging_distance_sets(transform);
        const uint pitch = sets * extent.x;
        const uint place = sets * line.x + line.y;
        const float aspect = metal::precise::divide(transform.texel_size.x, transform.texel_size.y);
        charts.runs(extent.y, uint2(line.x, 0U), uint2(0U, 1U), [&](const uint, const uint start, const uint length) {
            const uint first = start * pitch + place;
            visit(start, Site_column{offsets + first, sites + first, pitch, length, length == extent.y ? imaging_distance_laps(transform.down) : 1U, aspect * aspect});
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Marked>
inline auto site_offsets(const uint width, const uint laps, device short* const offsets, const uint pitch, const Marked marked) -> void {
    constexpr uint unfound = longest_side + 1U;
    const uint kept = (laps - 1U) * width;
    const auto swept = [&](const auto step) { return fold(Steps<2U * longest_side>(laps * width), unfound, step); };
    const auto ahead = [&](const uint previous, const bool site) { return site ? 0U : metal::min(previous + 1U, unfound); };
    swept([&](const uint step, const uint previous) {
        const uint column = metal::min(step, step - width);
        const uint distance = ahead(previous, marked(column));
        step >= kept ? void(offsets[column * pitch] = distance == unfound ? no_site : short(distance)) : void();
        return distance;
    });
    swept([&](const uint step, const uint previous) {
        const uint column = width - 1U - metal::min(step, step - width);
        const short before = offsets[column * pitch];
        const uint distance = ahead(previous, before == 0);
        const bool nearer = distance < (before == no_site ? unfound : uint(before));
        (step >= kept && nearer) ? void(offsets[column * pitch] = short(-int(distance))) : void();
        return distance;
    });
}

inline auto texel_beside(const imaging_distance_transform transform, const int2 at, const uint2 extent) -> int2 {
    return int2(wrapped_index(transform.across, at.x, int(extent.x)), wrapped_index(transform.down, at.y, int(extent.y)));
}

MEANING("Distance to the piece of edge that runs through a texel, times the sense, and the way out of the shape") inline auto edge_distance(
    const float2 site, const float4 edge, const float sense, const float2 texel_size) -> float4 {
    constexpr float half_texel = 0.5F;
    const float2 outward = metal::any(edge.xy != 0.0F) ? metal::normalize(edge.xy) : sense * safe_normalize(site);
    const float2 along = float2(-outward.y, outward.x) * texel_size;
    const float2 offset = (site - edge_reach * edge.z * outward) * texel_size;
    const float lateral = safe_div(metal::dot(offset, along), metal::length_squared(along));
    const float held = metal::clamp(lateral, -half_texel, half_texel);
    const float2 reach = offset - held * along;
    const float2 facing = held == lateral ? safe_normalize(outward / texel_size) : sense * safe_normalize(reach);
    return float4(sense * metal::length(reach), facing, 1.0F);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [SITES]

[[kernel]] void imaging_distance_rows(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(1)]],
    device short* offsets [[buffer(0)]],
    constant imaging_distance_transform& settings [[buffer(1)]],
    const device packed_ushort2* covered [[buffer(2), function_constant(covered_stated)]]) {
    const imaging_distance_transform transform = settings;
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(mask);
    const uint sets = imaging_distance_sets(transform);
    const Marks marks = Marks::of(transform, line.y);
    const Charts charts{numbers, {covered_stated ? covered : nullptr, extent}};
    device short* const row = offsets + sets * line.x * extent.x + line.y;
    charts.runs(extent.x, uint2(0U, line.x), uint2(1U, 0U), [&](const uint, const uint start, const uint length) {
        const uint laps = length == extent.x ? imaging_distance_laps(transform.across) : 1U;
        site_offsets(length, laps, row + sets * start, sets, [&](const uint column) { return marks.holds(mask.read(charts.covered.nearest(uint2(start + column, line.x)))); });
    });
}

[[kernel]] void imaging_distance_columns(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(1)]],
    device packed_ushort2* sites [[buffer(0)]],
    constant imaging_distance_transform& settings [[buffer(1)]],
    const device packed_ushort2* covered [[buffer(2), function_constant(covered_stated)]],
    const device short* offsets [[buffer(3)]]) {
    const imaging_distance_transform transform = settings;
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(mask);
    const Nearest_sites nearest{sites, extent, transform};
    const Columns columns{transform, {numbers, {covered_stated ? covered : nullptr, extent}}, extent, line, offsets, sites};
    columns.walk([&](const uint start, const Site_column column) {
        column.walk([&](const uint row, const uint held, const uint) {
            const auto found = [&] {
                const uint from = column.site(held - 1U).x;
                const int across = wrapped_index(shading_texture_wrap_periodic, int(line.x) - column.offset(from), int(extent.x));
                return ushort2(uint2(uint(across), start + column.folded(from)));
            };
            const ushort2 site = held > 0U ? found() : ushort2(USHRT_MAX);
            sites[nearest.place(uint2(line.x, start + column.folded(row)), line.y)] = site;
        });
    });
}

[[kernel]] void imaging_distance_sites(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device packed_ushort2* sites [[buffer(0)]], constant imaging_distance_transform& settings [[buffer(1)]]) {
    const uint2 position = grid_position();
    const Nearest_sites nearest{sites, texture_extent(output), settings};
    output.write(float4(int4(nearest(position, 0U), nearest(position, 1U)) + 1) / float(USHRT_MAX), position);
}

// --- [DISTANCES]

[[kernel]] void imaging_distance_edges(metal::texture2d<float, metal::access::read> mask [[texture(0)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(1)]],
    device uint* edges [[buffer(0)]],
    constant imaging_distance_transform& settings [[buffer(1)]],
    const device packed_ushort2* covered [[buffer(2), function_constant(covered_stated)]]) {
    const imaging_distance_transform transform = settings;
    const uint3 index = grid_index();
    const uint2 at = index.xy;
    const uint2 extent = texture_extent(mask);
    const Marks marks = Marks::of(transform, index.z);
    const Charts charts{numbers, {covered_stated ? covered : nullptr, extent}};
    const uint chart = charts(at);
    const auto beside_or_own = [&](const uint2 near) { return int2(charts.covered.nearest(charts(near) == chart ? near : at)); };
    const auto inset = [&](const int2 offset) {
        const int2 near = texel_beside(transform, int2(at) + offset, extent);
        return marks.inset(fetched(mask, metal::all(near >= 0) ? beside_or_own(uint2(near)) : near));
    };
    const float own = marks.inset(mask.read(charts.covered.nearest(at)));
    const float4 beside(inset(int2(-1, 0)), inset(int2(1, 0)), inset(int2(0, -1)), inset(int2(0, 1)));
    const float4 corners(inset(int2(-1, -1)), inset(int2(1, -1)), inset(int2(-1, 1)), inset(int2(1, 1)));
    const float2 outward = safe_normalize(2.0F * (beside.xz - beside.yw) + corners.xx - corners.yz + corners.zy - corners.ww);
    const float4 partial = metal::select(float4(0.0F), float4(1.0F), metal::abs(beside) < 0.5F);
    const float seen = safe_div(metal::dot(partial, beside + float4(-outward, outward).xzyw), metal::dot(partial, float4(1.0F)), own);
    const float held = metal::abs(own) < 0.5F ? own : 2.0F * own * metal::clamp(2.0F * own * seen, 0.5F, 1.5F);
    edges[(index.z * extent.y + at.y) * extent.x + at.x] = metal::pack_float_to_snorm10a2(float4(outward, held / edge_reach, 0.0F));
}

[[kernel]] void imaging_distance_field(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(1)]],
    metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    device packed_ushort2* sites [[buffer(0)]],
    constant imaging_distance_transform& settings [[buffer(1)]],
    const device packed_ushort2* covered [[buffer(2), function_constant(covered_stated)]],
    const device short* offsets [[buffer(3)]],
    const device uint* edges [[buffer(4), function_constant(antialiased)]]) {
    const imaging_distance_transform transform = settings;
    const uint2 line = grid_position();
    const uint2 extent = texture_extent(output);
    const bool within = line.y != 0U;
    const float side = within ? -1.0F : 1.0F;
    const float sense = within && transform.complement != 0U ? -1.0F : 1.0F;
    const uint first = within && transform.second != transform.first ? extent.x * extent.y : 0U;
    const auto edge = [&](const int2 texel) {
        const uint2 near = uint2(texel_beside(transform, texel, extent));
        return metal::unpack_snorm10a2_to_float(edges[first + near.y * extent.x + near.x]);
    };
    const auto size_of = [&](const uint2 pixel) {
        const float2 stated(transform.texel_size);
        const auto meshed = [&] {
            const Surface_location at = surface_steps(positions, numbers, pixel);
            const float2 found(metal::length(at.dx), metal::length(at.dy));
            return metal::select(stated, found, found > 0.0F);
        };
        return metal::is_null_texture(positions) ? stated : meshed();
    };
    const auto closer = [](const float4 a, const float4 b) { return metal::abs(a.x) < metal::abs(b.x) ? a : b; };
    const Columns columns{transform, {numbers, {covered_stated ? covered : nullptr, extent}}, extent, line, offsets, sites};
    columns.walk([&](const uint start, const Site_column column) {
        column.walk([&](const uint row, const uint held, const uint count) {
            const uint2 pixel(line.x, start + column.folded(row));
            const float2 size = size_of(pixel);
            const float4 none(FLT_MAX, 0.0F, 0.0F, 1.0F);
            const auto halfway = [&] {
                const float2 texels = float2(column.reach(row, column.site(held - 1U).x));
                const float reach = metal::length(texels * size);
                return float4(side * (reach - 0.5F * safe_div(reach, metal::length(texels))), side * safe_normalize(texels * size), 1.0F);
            };
            const auto through = [&] {
                const int2 at(int(line.x), int(start + row));
                const auto distance = [&](const int2 reach, const float4 stored) {
                    const float4 found = edge_distance(float2(reach), stored, sense, size);
                    return float4(side * sense * found.xyz, 1.0F);
                };
                const auto sited = [&](const uint from) {
                    const int2 reach = column.reach(row, from);
                    return distance(reach, edge(at - reach));
                };
                const float4 own = edge(at);
                const float4 level = column.offset(row) != no_site ? sited(row) : none;
                const float4 crossed = edge_reach * metal::abs(own.z) < 0.5F && metal::any(own.xy != 0.0F) ? closer(distance(int2(0), own), level) : level;
                return fold(Steps<3U>(), crossed, [&](const uint step, const float4 best) {
                    const uint candidate = held + step - 2U;
                    return candidate < count ? closer(sited(column.site(candidate).x), best) : best;
                });
            };
            const auto measured = [&] {
                const float4 nearest = antialiased ? through() : held > 0U ? halfway() : none;
                return metal::abs(nearest.x) < FLT_MAX ? nearest : float4(side * float(HALF_MAX), 0.0F, 0.0F, 1.0F);
            };
            const bool inside = offsets[2U * (pixel.y * extent.x + pixel.x)] == 0;
            inside == within ? output.write(measured(), pixel) : void();
        });
    });
}
