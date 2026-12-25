#include "graphics/imaging/analysis/scopes.h"
#include "graphics/shading/color.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/sampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint histogram_planes = 4U;
constexpr constant uint histogram_capacity = 256U;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PLACEMENT]

[[kernel]] void waveform(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Waveform_parameters& plot [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float4 levels = present(float4(color.rgb, metal::dot(color.rgb, float3(plot.luminance))), color.a > 0.0F);
    const float column = float(ulong(position.x) * uint(plot.width) / source.get_width());
    const float4 rows = metal::clamp(metal::floor(levels * float(plot.height)), 0.0F, float(plot.height - 1));
    output.write(metal::select(metal::fma(rows, float4(float(plot.width)), float4(column)), float4(-1.0F), metal::isnan(levels)), position);
}

[[kernel]] void plane_scope(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Plane_scope& plot [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float2 cells(float(plot.width), float(plot.height));
    const float4 mapped = transform(plot.to_plane) * float4(color.rgb, 1.0F);
    const float2 place = mapped.xy / mapped.w;
    const float2 cell = metal::min(metal::floor(place * cells), cells - 1.0F);
    const bool plotted = color.a > 0.0F && present(color) && mapped.w > 0.0F && metal::all(place >= 0.0F && place <= 1.0F);
    output.write(float4(plotted ? metal::fma(cell.y, cells.x, cell.x) : -1.0F, float3(0.0F)), position);
}

// --- [HISTOGRAMS]

[[kernel]] void histogram_accumulate(metal::texture2d<float, metal::access::read> source [[texture(0)]],
    constant Histogram_accumulate& parameters [[buffer(0)]],
    device metal::atomic_uint* bins [[buffer(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr uint slots_held = histogram_planes * histogram_capacity;
    threadgroup metal::atomic_uint held[slots_held];
    const float4 stored = source.read(grid_position());
    const float4 color = parameters.alpha == metal_pixel_alpha_premultiplied ? unpremultiply_translucent(stored) : stored;
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance)));
    const float4 positive = metal::max(levels, 0.0F);
    const float base = metal::log2(parameters.reference) + parameters.origin;
    const float4 logarithmic = metal::log2(metal::max(positive, parameters.floor)) - base;
    const float4 stops = metal::fma(float4(parameters.linear_span), metal::min(positive, parameters.floor) / parameters.floor, logarithmic);
    const uint stride = parameters.bins;
    const uint lanes = size.x * size.y;
    const bool4 counted = bool4(parameters.alpha == metal_pixel_alpha_opaque || (color.a > 0.0F && metal::isfinite(color.a))) && !metal::isnan(levels);
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * stride + uint4(metal::select(float4(0.0F), metal::clamp(stops * parameters.bins_per_stop, 0.0F, float(stride - 1U)), counted));
    const auto accumulated = [&](const auto histogram) { each(Steps<histogram_planes>(), [&](const uint plane) { return counted[plane] ? histogram_vote(histogram, slots[plane], 1U) : 0U; }); };
    const auto gathered = [&] {
        each_share<slots_held>(histogram_planes * stride, index, lanes, [&](const uint bin) { metal::atomic_store_explicit(&held[bin], 0U, metal::memory_order_relaxed); });
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        accumulated(&held[0]);
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
        each_share<slots_held>(histogram_planes * stride, index, lanes, [&](const uint bin) {
            const uint tally = metal::atomic_load_explicit(&held[bin], metal::memory_order_relaxed);
            return tally != 0U ? metal::atomic_fetch_add_explicit(&bins[bin], tally, metal::memory_order_relaxed) : 0U;
        });
    };
    stride <= histogram_capacity ? gathered() : accumulated(bins);
}

template <typename Channel>
[[kernel]] void histogram_counts(metal::texture2d<Channel, metal::access::write> output [[texture(0)]], const device uint* bins [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * output.get_width() + position.x;
    output.write(metal::vec<Channel, 4>(uint4(bins[slots.x], bins[slots.y], bins[slots.z], bins[slots.w])), position);
}

INSTANTIATE_KERNEL("histogram_counts", histogram_counts, float);
INSTANTIATE_KERNEL("histogram_integer_counts", histogram_counts, uint);
