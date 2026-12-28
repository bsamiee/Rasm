#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "scopes.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint histogram_planes = 4U;
constexpr constant uint histogram_capacity = 256U;
constexpr constant uint scope_planes = imaging_scope_planes;
constexpr constant uint grouped_bins = scope_planes * histogram_capacity;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto scope_level(const imaging_scope_levels levels, const float value) -> float {
    const auto logarithmic = [&] {
        const float positive = metal::max(value, 0.0F);
        return metal::fma(levels.toe, metal::min(positive, levels.start) / levels.start, metal::log2(metal::max(positive, levels.start)) - metal::log2(levels.start));
    };
    return present(levels.bins * (levels.stops != 0U ? logarithmic() : value - levels.start), !metal::isnan(value));
}

auto scope_measures(const thread imaging_scope& scope, const float4 color) -> float4 { return measured(scope.measures, scope.light, color); }

auto scope_place(const thread imaging_scope& scope, const float4 color, const float value, const float2 share) -> float2 {
    const float2 bins(float(scope.columns), float(scope.rows));
    const float level = scope_level(scope.levels, value);
    const auto mapped = [&] {
        const float4 at = transform(scope.to_plane) * float4(color.rgb, 1.0F);
        return present(bins * at.xy / at.w, at.w > 0.0F);
    };
    switch (scope.kind) {
    case imaging_scope_kind_histogram:
        return float2(level, (1.0F - share.y) * bins.y);
    case imaging_scope_kind_waveform:
        return float2(share.x * bins.x, level);
    case imaging_scope_kind_plane:
        return mapped();
    }
}

auto scope_bin(const thread imaging_scope& scope, const float4 color, const float4 values, const float2 share, const uint plane) -> int {
    const float2 bins(float(scope.columns), float(scope.rows));
    const float2 place = color.a > 0.0F ? scope_place(scope, color, values[plane], share) : float2(NAN);
    const bool plotted = plane < scope.planes && !metal::any(metal::isnan(place)) && (scope.kind != imaging_scope_kind_plane || metal::all(place >= 0.0F && place <= bins));
    const uint2 bin = plotted ? uint2(metal::clamp(metal::floor(place), float2(0.0F), bins - 1.0F)) : uint2(0U);
    return plotted ? int(bin.y * scope.columns + bin.x) : -1;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [TALLIES]

[[kernel]] void imaging_scope_tally(metal::texture2d<float, metal::access::read> picture [[texture(0)]],
    metal::texture2d<float, metal::access::sample> selection [[texture(1)]],
    constant imaging_scope& settings [[buffer(0)]],
    device metal::atomic_uint* const bins [[buffer(2)]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    threadgroup metal::atomic_uint held[grouped_bins];
    const imaging_scope scope = settings;
    const uint2 position = grid_position();
    const float2 share = shading::sample_position(position) / float2(texture_extent(picture));
    const float4 color = straight_color(picture.read(position), scope.alpha);
    const float4 values = scope_measures(scope, color);
    const float kept = metal::is_null_texture(selection) ? 1.0F : selection.sample(linear, share).r;
    const bool counted = metal::isfinite(color.a) && kept > unit_draws(position.x, position.y, scope.seed).x;
    const uint cells = scope.columns * scope.rows;
    const auto voted = [&](const auto tallies) {
        return each(Steps<scope_planes>(scope.planes), [&](const uint plane) {
            const int bin = counted ? scope_bin(scope, color, values, share, plane) : -1;
            return bin >= 0 ? histogram_vote(tallies, plane * cells + uint(bin), 1U) : 0U;
        });
    };
    (scope.planes * cells <= grouped_bins) ? add_tallies(bins, held, scope.planes * cells, {index, size.x * size.y}, voted) : voted(bins);
}

[[kernel]] void imaging_scope_cells(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant imaging_scope& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_scope scope = settings;
    const float2 share = shading::sample_position(position) / float2(texture_extent(picture));
    const float4 color = straight_color(picture.read(position), scope.alpha);
    const float4 values = scope_measures(scope, color);
    const auto cell = [&](const uint plane) { return float(scope_bin(scope, color, values, share, plane)); };
    output.write(float4(cell(0U), cell(1U), cell(2U), cell(3U)), position);
}

template <typename Channel>
[[kernel]] void scope_tallies(metal::texture2d<Channel, metal::access::write> output [[texture(0)]], constant imaging_scope& scope [[buffer(0)]], const device uint* const bins [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint cell = position.y * scope.columns + position.x;
    const auto tally = [&](const uint plane) { return plane < scope.planes ? bins[plane * scope.columns * scope.rows + cell] : 0U; };
    output.write(metal::vec<Channel, 4>(uint4(tally(0U), tally(1U), tally(2U), tally(3U))), position);
}

INSTANTIATE("imaging_scope_tallies", kernel, scope_tallies, float);
INSTANTIATE("imaging_scope_integer_tallies", kernel, scope_tallies, uint);

// --- [DRAWING]

[[kernel]] void imaging_scope_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    constant imaging_scope_drawing& drawing [[buffer(0)]],
    constant imaging_scope_mark* const marks [[buffer(1)]],
    const device uint* const tallies [[buffer(2)]]) {
    constexpr uint most_bins = 2U * uint(imaging_scope_most_overlap) + 1U;
    const imaging_scope scope = drawing.scope;
    const uint2 position = grid_position();
    const uint2 bins(scope.columns, scope.rows);
    const uint cells = bins.x * bins.y;
    const uint planes = metal::min(scope.planes, scope_planes);
    const auto inked = [&](const uint plane) { return plane < planes && drawing.inks[plane][3] > 0.0F; };
    const uint4 used(uint(inked(0U)), uint(inked(1U)), uint(inked(2U)), uint(inked(3U)));
    const uint4 before(0U, used.x, used.x + used.y, used.x + used.y + used.z);
    const uint panels = drawing.apart != 0U ? metal::max(before.w + used.w, 1U) : 1U;
    const float2 panel(float(output.get_width()) / float(panels), float(output.get_height()));
    const float2 point(shading::sample_position(position).x, panel.y - shading::sample_position(position).y);
    const uint place = metal::min(uint(point.x / panel.x), panels - 1U);
    const float2 inside(point.x - float(place) * panel.x, point.y);
    const float2 density = float2(bins) / panel;
    const float even = metal::max(drawing.pixels, 1.0F) / float(cells);
    const auto spread = [&](const uint plane, const float2 at, const bool2 axes) {
        const float2 reach = metal::min(metal::max(density, 1.0F), float(imaging_scope_most_overlap));
        const int2 first = int2(metal::ceil(at - 0.5F - reach));
        const uint2 count = metal::select(uint2(1U), uint2(int2(metal::floor(at - 0.5F + reach)) - first) + 1U, axes);
        const auto summed = [&](const uint index, const float2 held) {
            const int2 bin = metal::select(int2(0), first + int2(uint2(index % count.x, index / count.x)), axes);
            const float2 share = metal::select(float2(1.0F), metal::max(1.0F - metal::abs(float2(bin) + 0.5F - at) / reach, 0.0F), axes);
            const bool counted = metal::all(bin >= 0 && bin < int2(bins));
            return counted ? held + share.x * share.y * float2(float(tallies[plane * cells + uint(bin.y) * bins.x + uint(bin.x)]), 1.0F) : held;
        };
        const float2 sum = fold(Steps<most_bins * most_bins>(count.x * count.y), float2(0.0F), summed);
        return safe_div(sum.x, sum.y) / even;
    };
    const auto traced = [&](const uint plane) { return -expm1(-drawing.gain * spread(plane, inside * density, bool2(true))); };
    const auto curved = [&](const uint plane) {
        const auto height = [&](const float across) { return panel.y * metal::saturate(drawing.gain * spread(plane, float2(across * density.x, 0.0F), bool2(true, false))); };
        const float2 ends(height(inside.x - 0.5F), height(inside.x + 0.5F));
        const float low = metal::min(ends.x, ends.y) - 0.5F * drawing.width;
        const float high = metal::max(ends.x, ends.y) + 0.5F * drawing.width;
        const float line = drawing.width > 0.0F ? metal::saturate(metal::min(high, inside.y + 0.5F) - metal::max(low, inside.y - 0.5F)) : 0.0F;
        return metal::max(line, drawing.fill * metal::saturate(0.5F * (ends.x + ends.y) - inside.y + 0.5F));
    };
    const auto over = [](const float4 under, const float4 ink) { return ink + (1.0F - ink.a) * under; };
    const auto added = [](const float4 under, const float4 ink) { return float4(under.rgb + ink.rgb, ink.a + (1.0F - ink.a) * under.a); };
    const float4 trace = fold(Steps<scope_planes>(planes), float4(0.0F), [&](const uint plane, const float4 held) {
        const bool shown = inked(plane) && (drawing.apart == 0U || before[plane] == place);
        return shown ? added(held, (scope.kind == imaging_scope_kind_histogram ? curved(plane) : traced(plane)) * float4(drawing.inks[plane])) : held;
    });
    const uint own = drawing.apart != 0U
                         ? fold(Steps<scope_planes>(planes), metal::max(planes, 1U) - 1U, [&](const uint plane, const uint held) { return inked(plane) && before[plane] == place ? plane : held; })
                         : metal::max(planes, 1U) - 1U;
    const auto marked = [&](const uint index, const float4 under) {
        const imaging_scope_mark mark = marks[index];
        const auto placed = [&](const float3 color, const float2 share) { return scope_place(scope, float4(color, 1.0F), scope_measures(scope, float4(color, 1.0F))[own], share) / density; };
        const float2 from = placed(float3(mark.from), float2(mark.from_place));
        const float2 to = placed(float3(mark.to), float2(mark.to_place));
        const float reach = 0.5F * mark.width - metal::length(segment_offset(inside, from, to));
        const float covered = present(from) && present(to) ? metal::saturate(metal::min(reach + 0.5F, mark.width)) : 0.0F;
        return over(under, covered * float4(mark.ink));
    };
    const float4 plot = over(float4(drawing.ground), trace);
    output.write(fold(Steps<uint(imaging_scope_most_marks)>(drawing.marks), plot, marked), position);
}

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
    threadgroup metal::atomic_uint held[histogram_planes * histogram_capacity];
    const float4 stored = source.read(grid_position());
    const float4 color = parameters.alpha == metal_pixel_alpha_premultiplied ? unpremultiply(stored) : stored;
    const float4 levels = float4(color.rgb, metal::dot(color.rgb, float3(parameters.luminance)));
    const float4 positive = metal::max(levels, 0.0F);
    const float base = metal::log2(parameters.reference) + parameters.origin;
    const float4 logarithmic = metal::log2(metal::max(positive, parameters.floor)) - base;
    const float4 stops = metal::fma(float4(parameters.linear_span), metal::min(positive, parameters.floor) / parameters.floor, logarithmic);
    const uint stride = parameters.bins;
    const bool4 counted = bool4(parameters.alpha == metal_pixel_alpha_opaque || (color.a > 0.0F && metal::isfinite(color.a))) && !metal::isnan(levels);
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * stride + uint4(metal::select(float4(0.0F), metal::clamp(stops * parameters.bins_per_stop, 0.0F, float(stride - 1U)), counted));
    const auto accumulated = [&](const auto histogram) { return each(Steps<histogram_planes>(), [&](const uint plane) { return counted[plane] ? histogram_vote(histogram, slots[plane], 1U) : 0U; }); };
    stride <= histogram_capacity ? add_tallies(bins, held, histogram_planes * stride, {index, size.x * size.y}, accumulated) : accumulated(bins);
}

template <typename Channel>
[[kernel]] void histogram_counts(metal::texture2d<Channel, metal::access::write> output [[texture(0)]], const device uint* bins [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint4 slots = uint4(0U, 1U, 2U, 3U) * output.get_width() + position.x;
    output.write(metal::vec<Channel, 4>(uint4(bins[slots.x], bins[slots.y], bins[slots.z], bins[slots.w])), position);
}

INSTANTIATE("histogram_counts", kernel, histogram_counts, float);
INSTANTIATE("histogram_integer_counts", kernel, histogram_counts, uint);
