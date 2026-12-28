#include <metal_stdlib>

#include "distance_transform.h"
#include "edges.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler linear_clamp(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);
constexpr constant float line_deviation = 0.7F;
constexpr constant float surround_deviation = 1.6F * line_deviation;
constexpr constant float surround_reach = 2.5F * surround_deviation;
constexpr constant float line_response_gain = 1.0F / 0.177F;
constexpr constant float bilinear_variance = 1.0F / 6.0F;
constexpr constant float farthest_partner = 1.5F;
constexpr constant float step_gain = 2.50662827F;

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <typename ID>
inline auto parted(const metal::texture2d<ID, metal::access::read> names, const uint2 position) {
    const bool bound = !metal::is_null_texture(names);
    return [=, own = bound ? names.read(position).r : ID(0)](const uint2 partner) { return bound && names.read(partner).r != own; };
}

inline auto creased(const metal::texture2d<float, metal::access::read> normals, const uint2 position, const imaging_contour_search search) {
    const bool bound = !metal::is_null_texture(normals);
    const auto met = [=, own = bound ? normals.read(position).rgb : float3(0.0F)](const uint2 partner) {
        const float3 other = normals.read(partner).rgb;
        const float2 squared(metal::length_squared(own), metal::length_squared(other));
        return metal::all(squared > 0.0F) && metal::dot(own, other) < search.crease * metal::sqrt(squared.x) * metal::sqrt(squared.y);
    };
    return [=](const uint2 partner) { return bound && met(partner); };
}

inline auto ended(const metal::texture2d<float, metal::access::read> surface, const uint2 position, const imaging_contour_search search) {
    const bool bound = !metal::is_null_texture(surface);
    const int2 at = int2(position);
    const auto tap = [=](const int2 offset) { return bound ? clamped(surface, at, offset).r : 0.0F; };
    const auto level_of = [=](const float distance) { return is_surface(distance) ? (search.orthographic == 0U ? 1.0F / distance : distance) : 0.0F; };
    const auto steep = [=](const auto bend, const float level) { return metal::abs(bend) > search.bend * metal::abs(level); };
    const float own = tap(int2(0));
    const float center = level_of(own);
    const float4 depths(tap(int2(-1, 0)), tap(int2(0, -1)), tap(int2(1, 0)), tap(int2(0, 1)));
    const float4 neighbors(level_of(depths.x), level_of(depths.y), level_of(depths.z), level_of(depths.w));
    return [=, bent = steep(neighbors.xy - 2.0F * center + neighbors.zw, center)](const uint2 partner) {
        const int2 offset = int2(partner) - at;
        const uint axis = uint(offset.y != 0);
        const uint neighbor = axis + 2U * uint(offset[axis] > 0);
        const float level = neighbors[neighbor];
        const bool occlusion = (center > 0.0F && depths[neighbor] >= depth_background_limit) || (level > 0.0F && own >= depth_background_limit);
        return bound && (occlusion || (bent[axis] && steep(center + level_of(tap(2 * offset)) - 2.0F * level, level)));
    };
}

template <typename Read>
[[gnu::always_inline]] inline auto step_profile(const float deviation, const Read read) -> float2 {
    const uint reach = uint(metal::ceil(3.0F * deviation));
    const auto gathered = [&](const uint index, const float3 sum) {
        const float offset = float(index) - float(reach);
        const float2 value = read(int(index) - int(reach));
        return metal::fma(gaussian_weight(offset * offset, deviation), float3(value.x, offset * value.y, 1.0F), sum);
    };
    const float3 sum = fold(Steps<uint(2 * edge_trace_reach + 1)>(2U * reach + 1U), float3(0.0F), gathered);
    return float2(sum.x, sum.y * step_gain / deviation) / sum.z;
}

inline auto stroke_coverage(const float2 across, const float distance, const float width) -> float {
    const float length = metal::length(across);
    const float2 pixel = length > 0.0F ? metal::abs(across / length) : float2(1.0F, 0.0F);
    const auto passed = [&](const float bound) { return trapezoid_cdf(bound - distance + 0.5F * (pixel.x + pixel.y), pixel); };
    return metal::saturate(passed(0.5F * width) - passed(-0.5F * width));
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [ANSWERS]

[[host_name("imaging_edge_source")]] [[stitchable]] auto edge_source(const float4 color, const uint2, const uint2, const device uchar* const step) -> float4 {
    const auto source = parameters_of<imaging_edge_source>(step);
    const float level = measured(source.measure, source.light, color);
    const auto turned = [&] {
        const auto strength = source.measure == imaging_measure_hue ? imaging_measure_saturation : imaging_measure_perceived_chroma;
        const float2 point(metal::cospi(2.0F * level), metal::sinpi(2.0F * level));
        return float3(measured(strength, source.light, color) / math_tau * point, 0.0F);
    };
    return float4(!present(level) ? float3(0.0F) : circular(source.measure) ? turned() : float3(level), color.a);
}

[[kernel]] void imaging_edge_rows(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant imaging_edge_trace& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 profile = step_profile(record.deviation, [&](const int offset) {
        const float level = measured(record.source.measure, record.source.light, clamped(picture, int2(position) + int2(offset, 0)));
        return float2(present(level) ? level : 0.0F);
    });
    output.write(float4(profile, 0.0F, 0.0F), position);
}

[[kernel]] void imaging_edge_columns(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> rows [[texture(1)]], constant imaging_edge_trace& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 steps = step_profile(record.deviation, [&](const int offset) { return clamped(rows, int2(position) + int2(0, offset)).yx; });
    output.write(float4(steps, 0.0F, 0.0F), position);
}

[[kernel]] void imaging_edge_crests(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> steps [[texture(1)]], constant imaging_edge_trace& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 step = steps.read(position).xy;
    const float2 size = metal::abs(step);
    const float height = metal::length(step);
    const int2 corner = metal::select(int2(-1), int2(1), step >= 0.0F);
    const int2 side = size.x >= size.y ? int2(corner.x, 0) : int2(0, corner.y);
    const float turn = safe_div(metal::min(size.x, size.y), metal::max(size.x, size.y));
    const auto beside = [&](const int way) {
        const auto tall = [&](const int2 offset) { return metal::length(clamped(steps, int2(position) + way * offset).xy); };
        return metal::mix(tall(side), tall(corner), turn);
    };
    const bool crest = height > beside(1) && height >= beside(-1) && height >= record.low;
    output.write(float4(!crest ? 0.0F : height >= record.high ? 1.0F : 0.5F), position);
}

[[kernel, required_threads_per_threadgroup(edge_trace_tile, edge_trace_tile, 1)]] void imaging_edge_links(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> crests [[texture(1)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint lane [[thread_index_in_threadgroup]]) {
    constexpr uint tile = uint(edge_trace_tile);
    constexpr uint side = tile + 2U;
    constexpr uchar faint = 1U;
    constexpr uchar sure = 2U;
    threadgroup uchar held[2U][side * side];
    const uint2 extent = texture_extent(crests);
    const uint2 first = tile * grid_group(group, uint2(tile));
    each(Steps<(side * side - 1U) / (tile * tile) + 1U>(), [&](const uint turn) {
        const uint cell = lane + turn * tile * tile;
        const auto taken = [&] {
            const uint2 at = first + uint2(cell % side, cell / side) - 1U;
            const uchar state = metal::all(at < extent) ? uchar(metal::rint(float(sure) * crests.read(at).r)) : uchar(0U);
            held[0][cell] = state;
            held[1][cell] = state;
        };
        cell < side* side ? taken() : static_cast<void>(0);
    });
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint own = (local.y + 1U) * side + local.x + 1U;
    each(Steps<tile>(), [&](const uint turn) {
        const threadgroup uchar* const before = held[turn % 2U];
        const auto begun = [&](const uint row) { return before[row - 1U] == sure || before[row] == sure || before[row + 1U] == sure; };
        held[(turn + 1U) % 2U][own] = before[own] == faint && (begun(own - side) || begun(own) || begun(own + side)) ? sure : before[own];
        metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    });
    const uint2 position = first + local;
    metal::all(position < extent) ? output.write(float4(float(held[tile % 2U][own]) / float(sure)), position) : static_cast<void>(0);
}

[[kernel]] void imaging_edge_traced(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> crests [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(float4(float3(crests.read(position).r > 0.75F), 1.0F), position);
}

[[host_name("imaging_edge_response")]] [[kernel]] void edge_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant imaging_edge_filters& filters [[buffer(0)]],
    const device float* weights [[buffer(2)]],
    const uint2 local [[thread_position_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]]) {
    struct Answers {
        float3 sum;
        float3 held;
    };

    threadgroup float4 tile[convolution::tile_texels];
    const uint2 position = grid_position();
    const uint taps = filters.window.width * filters.window.height;
    const bool strongest = filters.strongest != 0U;
    const auto answered = [&](const auto read) {
        const Answers all = fold(Steps<uint(convolution_tap_limit)>(filters.count * taps), Answers{float3(0.0F), float3(0.0F)}, [&](const uint index, const Answers state) {
            const uint tap = index % taps;
            const float3 sum = metal::fma(read(uint2(tap % filters.window.width, tap / filters.window.width)).rgb, float3(weights[index]), state.sum);
            const auto joined = [&] { return strongest ? metal::max(state.held, metal::abs(sum)) : metal::fma(sum, sum, state.held); };
            return tap + 1U < taps ? Answers{sum, state.held} : Answers{float3(0.0F), joined()};
        });
        return float4((strongest ? all.held : metal::fast::sqrt(all.held)) * filters.gain, 1.0F);
    };
    output.write(convolution::windowed(tile, filters.window, input, position, local, size, answered), position);
}

[[host_name("imaging_edge_matte")]] [[kernel]] void edge_matte(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float> source [[texture(1)]], constant Edge_matte& edge [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(edge_matted([&](const float2 at) { return source.sample(linear_clamp, at); }, shading::sample_position(position), edge), position);
}

[[host_name("imaging_line_response")]] [[kernel]] void line_response(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> tensor [[texture(2)]],
    constant Coherent_lines& lines [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float3 form = tensor.read(position).xyz;
    const float2 along = Orientation::of(form).along;
    const float2 center = shading::sample_position(position);
    const float reach = surround_reach * lines.width;
    const float spacing = metal::max(metal::min(0.5F * lines.width, 1.0F), reach / float(line_profile_taps));
    const float2 stated = lines.width * lines.width * float2(line_deviation * line_deviation, surround_deviation * surround_deviation);
    const float2 variance = metal::max(stated - bilinear_variance, 0.25F * stated);
    const auto weighted = [&](const float distance) {
        const float4 texel = source.sample(linear_clamp, center + distance * float2(-along.y, along.x));
        const float2 weights = metal::exp(-0.5F * distance * distance / variance);
        return float4(weights * metal::clamp(lines.light(texel.rgb), 0.0F, texel.a), weights * texel.a);
    };
    const float4 sum = fold(Steps<line_profile_taps>(metal::ceil(reach / spacing)), weighted(0.0F), [&](const uint tap, const float4 held) {
        const float distance = float(tap + 1U) * spacing;
        return held + weighted(distance) + weighted(-distance);
    });
    const float2 light = safe_div(sum.xy, sum.zw);
    output.write(float4(line_response_gain * (light.y - light.x), Orientation::doubled(form), light.y), position);
}

[[host_name("imaging_coherent_lines")]] [[kernel]] void coherent_lines(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float> response [[texture(2)]],
    constant Coherent_lines& lines [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 local = response.read(position);
    const Orientation form = Orientation::of(local.yz);
    const float reach = lines.width * lines.coherence * form.coherence;
    const Steps<line_trace_taps> taps(metal::ceil(reach));

    struct Trace {
        Streamline path;
        float2 sum;
    };

    const auto traced = [&](const float side, const float2 start) {
        const float spacing = reach / float(metal::max(taps.count, 1U));
        return fold(taps, Trace{{shading::sample_position(position), side * form.along}, start}, [&](const uint tap, const Trace held) {
            const float3 found = response.sample(linear_clamp, held.path.ahead(spacing)).xyz;
            const float distance = float(tap + 1U) * spacing;
            return Trace{held.path.turned(spacing, Orientation::of(found.yz)), held.sum + gaussian_weight(distance * distance, 0.5F * reach) * float2(found.x, 1.0F)};
        }).sum;
    };
    const float2 mean = traced(-1.0F, traced(1.0F, float2(local.x, 1.0F)));
    const float2 marks = metal::smoothstep(0.0F, 1.0F, float2(mean.x / mean.y - lines.threshold, lines.fill - local.w) / metal::max(lines.softness, FLT_MIN));
    output.write(metal::mix(float4(lines.paper), float4(lines.ink), metal::max(marks.x, marks.y)) * source.read(position).a, position);
}

// --- [CONTOURS]

[[kernel]] void imaging_contour_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> depth [[texture(1)]],
    metal::texture2d<float, metal::access::read> prior [[texture(2)]],
    metal::texture2d<float, metal::access::read> mask [[texture(3)]],
    metal::texture2d<float, metal::access::read> fractions [[texture(4)]],
    metal::texture2d<uint, metal::access::read> numbers [[texture(5)]],
    metal::texture2d<int, metal::access::read> signed_numbers [[texture(6)]],
    metal::texture2d<float, metal::access::read> normals [[texture(7)]],
    metal::texture2d<float, metal::access::read> surface [[texture(8)]],
    constant imaging_contour_search& search [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(output));
    const auto meters = [&](const uint2 at) { return read_or(depth, at, float4(0.0F)).r; };
    const auto edge = [named = parted(fractions, position),
                          numbered = parted(numbers, position),
                          signed_numbered = parted(signed_numbers, position),
                          folded = creased(normals, position, search),
                          last = ended(surface, position, search)](const uint2 partner) { return named(partner) || numbered(partner) || signed_numbered(partner) || folded(partner) || last(partner); };
    const auto crossed = [&](const int2 offset) {
        const int2 partner = int2(position) + offset;
        return metal::all(partner >= 0 && partner < extent) && edge(uint2(partner)) ? meters(uint2(partner)) : NAN;
    };
    const float own = meters(position);
    const float4 others(crossed(int2(1, 0)), crossed(int2(0, 1)), crossed(int2(-1, 0)), crossed(int2(0, -1)));
    const float2 nearest = metal::fmin(others.xy, others.zw);
    const bool4 level = own == others;
    const bool4 leading(true, true, false, false);
    const bool drawn = metal::any(read_or(mask, position, float4(-INFINITY)).rgb > search.light);
    const float2 sides(drawn || metal::any(own < others || (level && leading)), metal::any(own > others || (level && !leading)));
    const float4 before = read_or(prior, position, float4(0.0F));
    const float number = float(search.stroke);
    const bool taken = before.w > 0.0F && before.w != number;
    const float3 held = before.w == number ? before.xyz : float3(0.0F, 0.0F, own);
    const float2 marks = taken ? float2(0.0F) : metal::max(held.xy, sides);
    output.write(float4(marks, metal::fmin(held.z, metal::fmin(nearest.x, nearest.y)), taken ? before.w : metal::any(marks > 0.0F) ? number : 0.0F), position);
}

[[kernel]] void imaging_contour_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> labels [[texture(1)]],
    metal::texture2d<float, metal::access::read> marks [[texture(2)]],
    metal::texture2d<float, metal::access::read> layer [[texture(3)]],
    metal::texture2d<float, metal::access::read> under [[texture(4)]],
    constant imaging_contour_line& line [[buffer(0)]],
    constant imaging_contour_sheet& sheet [[buffer(1)]],
    const device uchar* fields [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(output);
    const float2 pixels = float2(extent);
    const imaging_contour_line plain = line;
    const imaging_canvas canvas = sheet.canvas;
    const auto followed = [&](const float2 at, const float depth) __attribute__((always_inline)) {
        const Field_site flat = canvas.site(at, pixels);
        const Field_site site = with<&Field_site::point>(flat, float3(flat.point.xy, depth));
        return fields_followed(fields, shared_fields(fields_form), site, Field_textures::behind(fields, canvas.lengths(pixels)), plain);
    };
    const auto wandering = [&] {
        const imaging_contour_line here = followed(shading::sample_position(position), 0.0F);
        const float2 site = float2(position) / here.spacing;
        return float2(position) + here.wobble * float2(perlin_noise(site, branch(here.seed, 0U)), perlin_noise(site, branch(here.seed, 1U)));
    };
    const float2 at = plain.wobble > 0.0F ? wandering() : float2(position);
    const auto inked = [&](const float4 label) __attribute__((always_inline)) {
        const int4 sites = labeled_sites(label);
        const float4 offsets = at.xyxy - float4(sites);
        const float2 reach = metal::select(float2(INFINITY), float2(metal::length(offsets.xy), metal::length(offsets.zw)), sites.xz >= 0);
        const bool behind = reach.y < reach.x;
        const bool paired = metal::abs(reach.x - reach.y) < farthest_partner;
        const auto painted = [&](const int2 site) __attribute__((always_inline)) {
            const float2 across = behind == paired ? offsets.xy : offsets.zw;
            const float2 center = float2(site) + 0.5F;
            const float depth = marks.read(uint2(site)).z;
            const imaging_contour_line here = followed(center, depth);
            const auto projected = [&] {
                const float2 half_pixel = 0.5F * (metal::any(across != 0.0F) ? metal::normalize(across) : float2(1.0F, 0.0F));
                const float span = metal::distance(view_point(sheet.lens, center - half_pixel, depth), view_point(sheet.lens, center + half_pixel, depth));
                return present(span) && span > 0.0F ? metal::min(here.meters / span, here.width) : here.width;
            };
            const float width = here.meters > 0.0F && is_surface(depth) ? projected() : here.width;
            const float aligned = 0.5F * (reach.x + reach.y) + (behind ? -0.5F : 0.5F) * here.alignment * width;
            const float coverage = stroke_coverage(across, metal::abs(paired ? aligned : metal::min(reach.x, reach.y)), width);
            const auto unbroken = [&] {
                const float shade = normal_survival(-gradient_noise(float2(site) / here.spacing, branch(here.seed, 2U)));
                const float feather = metal::min(1.0F / here.spacing, 0.25F);
                return metal::smoothstep(here.breaks - feather, here.breaks + feather, shade);
            };
            return (coverage > 0.0F && here.breaks > 0.0F ? coverage * unbroken() : coverage) * float4(here.color);
        };
        return metal::any(sites.xz >= 0) ? painted(behind ? sites.zw : sites.xy) : float4(0.0F);
    };
    const float2 corner = metal::floor(at);
    const float2 share = at - corner;
    const float4 ink = fold(Steps<4U>(metal::any(share > 0.0F) ? 4U : 1U), float4(0.0F), [&](const uint tap, const float4 held) __attribute__((always_inline)) {
        const uint2 side(tap & 1U, tap >> 1U);
        const float2 weights = metal::select(1.0F - share, share, side != 0U);
        const int2 place = metal::clamp(int2(corner) + int2(side), int2(0), int2(extent) - 1);
        return metal::fma(float4(weights.x * weights.y), inked(labels.read(uint2(place))), held);
    });
    const float4 paper = metal::is_null_texture(under) ? float4(sheet.paper) : sheet.kept * under.read(position);
    output.write(source_over(source_over(paper, ink), read_or(layer, position, float4(0.0F))), position);
}

// --- [SHARPNESS]

[[kernel]] void imaging_sharpen(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant Adaptive_sharpen_parameters& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(sharpened_detail(input.read(position), record, [&](const float2 offset) { return input.sample(linear_clamp, shading::sample_position(position) + offset); }), position);
}
