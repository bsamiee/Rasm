#include <metal_stdlib>

#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "domain.h"
#include "heights.h"
#include "padding.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool sites_stated [[function_constant(imaging_relief_constant_sites)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Border_height {
    uint first;
    uint second;
    float difference;
    uint samples;
};

struct Chart_height {
    uint name;
    float offset;
    float gradient;
    float direction;
};

static_assert(sizeof(Border_height) == imaging_relief_border_words * sizeof(uint));
static_assert(sizeof(Chart_height) == imaging_relief_chart_words * sizeof(uint));

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Matches>
auto slot_of(const device uint* const entries, const uint count, const uint key, const Matches matches) -> uint {
    const uint capacity = 2U * count + 1U;
    return fold(
        Steps<UINT_MAX>(capacity),
        shading_mixed_word(key) % capacity,
        [&](const uint, const uint slot) { return slot + 1U == capacity ? 0U : slot + 1U; },
        [&](const uint slot) { return entries[slot] != 0U && !matches(entries[slot]); });
}

auto chart_slot(const device uint* const entries, const uint count, const device Chart_height* const charts, const uint name) -> uint {
    return slot_of(entries, count, name, [&](const uint entry) { return charts[entry].name == name; });
}

MEANING("Conjugate gradients on the differences of neighboring chart heights. Every step sums to zero in each connected set of charts") auto fit_heights(
    device Border_height* const borders, const uint pairs, device Chart_height* const charts, const uint size) -> void {
    const Steps<UINT_MAX> edges(pairs);
    const Steps<UINT_MAX> nodes(size);
    const auto slope = [&](const Border_height edge) { return charts[edge.first].direction - charts[edge.second].direction; };
    const auto gradient = [&] {
        each(nodes, [&](const uint at) { charts[at + 1U].gradient = 0.0F; });
        each(edges, [&](const uint at) {
            const Border_height edge = borders[at];
            charts[edge.first].gradient += edge.difference;
            charts[edge.second].gradient -= edge.difference;
        });
        return fold(nodes, 0.0F, [&](const uint at, const float sum) {
            const float value = charts[at + 1U].gradient;
            return metal::fma(value, value, sum);
        });
    };
    const float initial = gradient();
    const auto advance = [&](const uint, const float2 state) {
        each(nodes, [&](const uint at) {
            device Chart_height& chart = charts[at + 1U];
            chart.direction = metal::fma(state.y, chart.direction, chart.gradient);
        });
        const float curvature = fold(edges, 0.0F, [&](const uint at, const float sum) {
            const float rate = slope(borders[at]);
            return metal::fma(rate, rate, sum);
        });
        const float step = safe_div(state.x, curvature);
        each(nodes, [&](const uint at) {
            device Chart_height& chart = charts[at + 1U];
            chart.offset = metal::fma(step, chart.direction, chart.offset);
        });
        each(edges, [&](const uint at) { borders[at].difference -= step * slope(borders[at]); });
        const float next = gradient();
        return float2(next, next / state.x);
    };
    fold(nodes, float2(initial, 0.0F), advance, [&](const float2 state) { return state.x > initial * FLT_EPSILON * FLT_EPSILON; });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MEASURES]

[[kernel]] void height_normals(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> moments [[texture(1)]],
    metal::texture2d<float, metal::access::read> heights [[texture(2)]],
    metal::texture2d<float, metal::access::read> normals [[texture(3)]],
    metal::texture2d<float, metal::access::read> spreads [[texture(4)]],
    metal::texture2d<float, metal::access::read> positions [[texture(5)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(6)]],
    metal::texture2d<float, metal::access::read> mesh_normals [[texture(7)]],
    metal::texture2d<float, metal::access::read> tangents [[texture(8)]],
    constant uint& channel [[buffer(0)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto framed = [&](const float center) {
        const float4 point = positions.read(pixel);
        const float4 frame = tangents.read(pixel);
        const float3 normal = safe_normalize(mesh_normals.read(pixel).xyz);
        const float3 along = safe_normalize(frame.xyz);
        const auto solved = [&] {
            const Surface_location here = surface_steps(positions, charts, pixel);
            const auto connected = same_chart(pixel, charts);
            const float2 rise = height_slope(center, [&](const int2 step) {
                const uint2 near = uint2(int2(pixel) + step);
                return metal::all(near < texture_extent(heights)) && connected(near) && positions.read(near).w > 0.0F ? heights.read(near)[channel] : NAN;
            });
            const metal::float3x3 axes = graphics::shading::basis(normal, along);
            const float2 right = here.differential(axes[0]);
            const float2 up = here.differential(metal::sign(frame.w) * axes[1]);
            return float4(safe_div(float2(wedge(rise, up), wedge(right, rise)), float2(wedge(right, up))), 0.0F, metal::saturate(point.w));
        };
        const bool upright = present(frame) && frame.w != 0.0F && metal::length_squared(metal::cross(normal, along)) > FLT_EPSILON;
        return upright && point.w > 0.0F && present(point) ? solved() : float4(0.0F);
    };
    const auto from_heights = [&] {
        const float center = heights.read(pixel)[channel];
        const auto flat = [&] { return float4(raster_up(float3(surface_slope(heights, domain, pixel, center, channel), 0.0F)), 1.0F); };
        const float4 slope = !present(center) ? float4(0.0F) : metal::is_null_texture(positions) ? flat() : framed(center);
        return metal::float2x4(slope, float4(0.0F, 0.0F, 0.0F, 1.0F));
    };
    const auto from_normals = [&] {
        const uint2 extent = texture_extent(normals);
        const float2 ratio = float2(extent) / float2(texture_extent(output));
        const auto gather = [&](const uint2 at, const float share, const metal::float2x4 held) {
            const float4 normal = normals.read(at);
            const float2 slope = normal_slope(normal.xyz);
            const float3 spread = read_or(spreads, at, float4(0.0F)).xyz + slope.xxy * slope.xyy;
            return present(slope) ? held + share * normal.w * metal::float2x4(float4(slope, 0.0F, 1.0F), float4(spread, 0.0F)) : held;
        };
        const auto summed = fold_footprint(Footprint(graphics::shading::sample_position(pixel) * ratio, ratio), extent, metal::float2x4(0.0F), gather);
        const float covered = summed[0].w;
        const float2 mean = safe_div(summed[0].xy, float2(covered));
        const float3 variance = metal::max(safe_div(summed[1].xyz, float3(covered)) - mean.xxy * mean.xyy, float3(0.0F, -INFINITY, 0.0F));
        return metal::float2x4(float4(mean, 0.0F, metal::saturate(covered)), float4(variance, 1.0F));
    };
    const auto found = metal::is_null_texture(normals) ? from_heights() : from_normals();
    output.write(float4(slope_normal(found[0].xy), found[0].w), pixel);
    write_bound(moments, found[1], pixel);
}

[[kernel]] void imaging_relief_shape(metal::texture2d<float, metal::access::write> curvature [[texture(0)]],
    metal::texture2d<float, metal::access::write> flow [[texture(1)]],
    metal::texture2d<float, metal::access::sample> heights [[texture(2)]],
    metal::texture2d<float, metal::access::read> positions [[texture(3)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(4)]],
    constant imaging_relief_downslope& settings [[buffer(0)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const imaging_relief_domain own = domain_at(domain, positions, charts, pixel);
    const auto surface = relief_dual(heights, own, graphics::shading::sample_position(pixel), settings.radius);
    const auto shape = [&] {
        const auto [convexity, axis] = principal_curvature(surface, own.texel_size);
        return float4(convexity, axis);
    };
    const auto downhill = [&] {
        const float2 pull = float2(settings.drift) - surface.slope / float2(own.texel_size);
        return float4(safe_div(pull, float2(metal::length(pull) + settings.steepness)), 0.0F, 1.0F);
    };
    metal::is_null_texture(curvature) ? void() : curvature.write(shape(), pixel);
    metal::is_null_texture(flow) ? void() : flow.write(downhill(), pixel);
}

[[kernel]] void relief_level(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::write> filled [[texture(2)]],
    metal::texture2d<float, metal::access::read> shares [[texture(3)]],
    constant uint& channel [[buffer(0)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(source);
    const uint2 target = texture_extent(output);
    const auto selected = [&] {
        const float height = source.read(pixel)[channel & 3U];
        return present(height, metal::isfinite(height));
    };
    const auto gather = [&](const uint2 at, const float share, const float3 held) {
        const float height = source.read(at).r;
        const float origin = held.x > 0.0F ? held.z : height;
        return present(height) ? float3(held.xy + share * read_or(shares, at, float4(1.0F)).r * float2(1.0F, height - origin), origin) : held;
    };
    const auto reduced = [&] {
        const float2 ratio = float2(extent) / float2(target);
        const float3 pool = fold_footprint(Footprint(graphics::shading::sample_position(pixel) * ratio, ratio), extent, float3(0.0F), gather);
        write_bound(filled, float4(pool.x), pixel);
        return present(pool.z + pool.y / pool.x, pool.x > 0.0F);
    };
    output.write(float4(metal::all(extent == target) ? selected() : reduced(), 0.0F, 0.0F, 1.0F), pixel);
}

[[kernel]] void imaging_height_fill(metal::texture2d<float, metal::access::read_write> heights [[texture(0)]],
    metal::texture2d<float, metal::access::read> coarser [[texture(1)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const auto around = [&] {
        const float2 center = graphics::shading::sample_position(pixel) * float2(texture_extent(coarser)) / float2(texture_extent(heights));
        const float4 wide = spread_from(center, [&](const int2 cell) {
            const float height = texel(coarser, cell, domain.across, domain.down).r;
            return present(height) ? float4(height, 0.0F, 0.0F, 1.0F) : float4(0.0F);
        });
        return float4(present(wide.x, wide.w > 0.0F), 0.0F, 0.0F, 1.0F);
    };
    present(heights.read(pixel).r) ? void() : heights.write(around(), pixel);
}

// --- [INTEGRATION]

[[kernel]] void relief_slopes(metal::texture2d<float, metal::access::write> slopes [[texture(0)]],
    metal::texture2d<float, metal::access::write> joints [[texture(1)]],
    metal::texture2d<float, metal::access::read> normals [[texture(2)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(3)]],
    constant imaging_relief_domain& domain [[buffer(1)]],
    const device packed_ushort2* sites [[buffer(2), function_constant(sites_stated)]]) {
    constexpr float borrowed = 0x1p-8F;
    const uint2 pixel = grid_position();
    const Covered_sites covered{sites_stated ? sites : nullptr, texture_extent(normals)};
    const uint2 site = covered.nearest(pixel);
    const float2 found = normal_slope(raster_up(normals.read(site).xyz));
    const auto alike = same_chart(site, charts);
    const auto squared = [](const uint2 from, const uint2 to) { return metal::length_squared(float2(int2(to) - int2(from))); };
    const float limit = metal::max(2.0F, squared(pixel, site));
    const bool held = covered.covers(pixel);
    const auto joint = [&](const int2 step) {
        const int2 near = texel_index(domain, int2(pixel) - step, covered.extent);
        const auto weighed = [&] {
            const uint2 before = uint2(near);
            const uint2 other = covered.nearest(before);
            const bool beside = squared(site, other) <= metal::max(limit, squared(before, other));
            return float(alike(other)) * (held && covered.covers(before) ? 1.0F : borrowed * float(beside));
        };
        return metal::all(near >= 0) ? weighed() : 1.0F;
    };
    slopes.write(float4(metal::select(float2(0.0F), found, metal::isfinite(found)), 0.0F, 1.0F), pixel);
    metal::is_null_texture(joints) ? void() : joints.write(float4(joint(int2(1, 0)), joint(int2(0, 1)), 0.0F, 1.0F), pixel);
}

// --- [CHARTS]

[[kernel]] void imaging_relief_borders(metal::texture2d<float, metal::access::read> heights [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(1)]],
    const device imaging_continuation* rows [[buffer(0)]],
    const device packed_ushort2* sites [[buffer(1), function_constant(sites_stated)]],
    device uint* used [[buffer(2)]],
    device Border_height* borders [[buffer(3)]]) {
    const uint index = grid_position().x;
    const imaging_continuation row = rows[index];
    const uint2 past(row.at.x, row.at.y);
    const Covered_sites covered{sites_stated ? sites : nullptr, texture_extent(heights)};
    const auto measured = [&] {
        const uint2 site = covered.nearest(past);
        const uint first = charts.read(site).x;
        const Covered_texels there = covered.beyond(row);
        const auto crossed = [&] {
            const uint second = charts.read(there.closest()).x;
            const auto difference = [&] {
                const Covered_texels far = Covered_texels::around(float2(row.texel) - 0.5F, covered.extent, [&](const uint2 at) { return covered.covers(at) && charts.read(at).x == second; });
                const float gap = far.sum(heights).x / far.total() - heights.read(past).x;
                return Border_height{metal::min(first, second), metal::max(first, second), first < second ? gap : -gap, uint(present(gap))};
            };
            return second != 0U && first != second ? difference() : Border_height{};
        };
        const bool beside = metal::length_squared(float2(int2(site) - int2(past))) <= 2.0F;
        const uint own = charts.read(past).x;
        return beside && first != 0U && (own == 0U || own == first) && there.total() > 0.0F ? crossed() : Border_height{};
    };
    const Border_height found = metal::all(past < covered.extent) ? measured() : Border_height{};
    used[index] = found.samples;
    borders[index] = found;
}

[[kernel]] void imaging_relief_offsets(const device uint& count [[buffer(0)]],
    device Border_height* borders [[buffer(1)]],
    device uint* pairs [[buffer(2)]],
    device uint* entries [[buffer(3)]],
    device Chart_height* charts [[buffer(4)]],
    const device uint* selected [[buffer(5)]]) {
    const auto gathered = [&](const uint at, const uint size) {
        const Border_height sample = borders[selected[at]];
        const uint slot = slot_of(pairs, count, shading_mixed_word(sample.first) ^ sample.second, [&](const uint entry) {
            const Border_height held = borders[entry - 1U];
            return held.first == sample.first && held.second == sample.second;
        });
        const uint entry = pairs[slot];
        const auto added = [&] {
            pairs[slot] = size + 1U;
            borders[size] = sample;
            return size + 1U;
        };
        const auto merged = [&] {
            device Border_height& edge = borders[entry - 1U];
            edge.samples += 1U;
            edge.difference += (sample.difference - edge.difference) / float(edge.samples);
            return size;
        };
        return entry == 0U ? added() : merged();
    };
    const uint edges = fold(Steps<UINT_MAX>(count), 0U, gathered);
    const auto named = [&](const uint at, const uint size) {
        const auto number = [&](device uint& name, const uint held) {
            const uint slot = chart_slot(entries, count, charts, name);
            const uint entry = entries[slot];
            const auto added = [&] {
                entries[slot] = held + 1U;
                charts[held + 1U].name = name;
                return held + 1U;
            };
            name = entry == 0U ? added() : entry;
            return held + uint(entry == 0U);
        };
        return number(borders[at].second, number(borders[at].first, size));
    };
    fit_heights(borders, edges, charts, fold(Steps<UINT_MAX>(edges), 0U, named));
}

[[kernel]] void imaging_relief_aligned(metal::texture2d<float, metal::access::read_write> heights [[texture(0)]],
    metal::texture2d<uint, metal::access::read> charts [[texture(1)]],
    const device uint& count [[buffer(0)]],
    const device packed_ushort2* sites [[buffer(1), function_constant(sites_stated)]],
    const device uint* entries [[buffer(2)]],
    const device Chart_height* offsets [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const uint2 site = Covered_sites{sites_stated ? sites : nullptr, texture_extent(heights)}.nearest(pixel);
    const uint entry = entries[chart_slot(entries, count, offsets, charts.read(site).x)];
    entry != 0U ? heights.write(heights.read(pixel) + float4(offsets[entry].offset, 0.0F, 0.0F, 0.0F), pixel) : void();
}

// --- [TRANSPORT]

[[host_name("imaging_relief_transport")]] [[kernel]] void relief_transport(metal::array<metal::texture2d<float, metal::access::write>, imaging_relief_planes> outputs [[texture(0)]],
    metal::texture2d<float, metal::access::write> measured [[texture(imaging_relief_planes)]],
    metal::array<metal::texture2d<float, metal::access::sample>, imaging_relief_planes> sources [[texture(imaging_relief_planes + 1)]],
    metal::texture2d<float, metal::access::sample> flow [[texture(2 * imaging_relief_planes + 1)]],
    metal::texture2d<float, metal::access::read> controls [[texture(2 * imaging_relief_planes + 2)]],
    constant imaging_relief_transport& settings [[buffer(0)]],
    constant imaging_relief_domain& domain [[buffer(1)]]) {
    struct Path {
        float2 at;
        float length;
        float level;
    };

    const uint2 pixel = grid_position();
    const Steps<imaging_relief_steps> steps(settings.steps);
    metal::is_null_texture(measured) ? void() : measured.write(flow.read(pixel), pixel);
    const float2 control = read_or(controls, pixel, float4(0.0F, 1.0F, 0.0F, 0.0F)).xy;
    const float step = safe_div(settings.distance * control.y, float(steps.count));
    const float2 scale = float2(texture_extent(flow)) / float2(texture_extent(sources[0]));
    const auto turn = rotation(settings.angle + control.x);
    const auto velocity = [&](const float2 at) { return safe_div(turn * domain_sample(flow, domain, at * scale, 0.0F).xy, float2(domain.texel_size)); };
    const auto advanced = [&](const Path path) {
        const float2 moved = step * midway(path.at, -step, velocity);
        return Path{path.at - moved, path.length + metal::length(moved * float2(domain.texel_size)), span_level(metal::length(moved))};
    };
    const auto weight = [&](const Path path) { return metal::exp(-safe_div(path.length, settings.decay, INFINITY)); };
    const auto sampled = [&](const uint plane, const Path path) { return domain_sample(sources[plane], domain, path.at, path.level); };
    const Path start{graphics::shading::sample_position(pixel), 0.0F, 0.0F};
    const auto write = [&](const auto value) {
        each(Steps<imaging_relief_planes>(), [&](const uint plane) { metal::is_null_texture(outputs[plane]) ? void() : outputs[plane].write(value(plane), pixel); });
    };
    const auto traced = [&](const thread auto& initial, const auto take) __attribute__((always_inline)) {
        return fold(steps, initial, [&](const uint, const thread auto& held) __attribute__((always_inline)) {
            const Path path = advanced(held.path);
            return take(held, path, weight(path));
        });
    };
    const auto averaged = [&] {
        struct Mean {
            Path path;
            float weight;
            metal::array<float4, imaging_relief_planes> sums;
        };

        const auto planes = [&](const auto value) { return collected<imaging_relief_planes>([&](const uint plane) { return metal::is_null_texture(outputs[plane]) ? float4(0.0F) : value(plane); }); };
        const auto here = planes([&](const uint plane) { return sources[plane].read(pixel); });
        const auto found = traced(Mean{start, 1.0F, here}, [&](const thread Mean& held, const Path path, const float share) __attribute__((always_inline)) {
            return Mean{path, held.weight + share, planes([&](const uint plane) { return metal::fma(sampled(plane, path), float4(share), held.sums[plane]); })};
        });
        write([&](const uint plane) { return found.sums[plane] / found.weight; });
    };
    const auto ranked = [&] {
        struct Extreme {
            Path path;
            Path found;
            float rank;
            float share;
        };

        const float4 first = sources[0].read(pixel);
        const float sense = settings.carried == imaging_transport_highest ? 1.0F : -1.0F;
        const uint channel = metal::min(settings.channel, 3U);
        const auto load = traced(Extreme{start, start, 0.0F, 1.0F}, [&](const Extreme held, const Path path, const float share) {
            const float rank = sense * share * (sampled(0U, path)[channel] - first[channel]);
            return rank > held.rank ? Extreme{path, path, rank, share} : Extreme{path, held.found, held.rank, held.share};
        });
        write([&](const uint plane) {
            const float4 here = plane == 0U ? first : sources[plane].read(pixel);
            return load.rank > 0.0F ? metal::mix(here, sampled(plane, load.found), load.share) : here;
        });
    };
    settings.carried == imaging_transport_average ? averaged() : ranked();
}
