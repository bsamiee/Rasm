#pragma once

#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/perceptual.h"
#include "materials/finish_lighting.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Backdrop_kind : uint {
    field,
    girih,
    studio,
    aurora,
    silk,
    threads,
    hex,
    truchet,
    ridges,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Backdrop {
    Surface_words words;
    float4 control;
    float4 first;
    float4 second;
    float4 third;
    float4 low;
    float4 high;
    float4 accent;
    float2 uv;
    float2 pixel;
    float2 extent;
    float footprint;
    uint seed;

    auto kind() const -> Backdrop_kind { return Backdrop_kind(uint(control.x)); }

    auto time() const -> float { return control.w; }
};

struct Polygon_cell {
    float2 local;
    float2 index;
    float turn;
    uint sides;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto color_field(const Backdrop backdrop) -> float4 {
    const uint count = uint(backdrop.first.x);
    const float3 head = rgb_to_oklab(backdrop.words[8].rgb);
    const float reference = metal::precise::atan2(head.z, head.y);
    const float aspect = backdrop.extent.x / backdrop.extent.y;
    const auto finished = [](const metal::float2x4 state) { return state; };
    const auto composite = [&](const auto& self, const metal::float2x4 sum, const uint index) -> metal::float2x4 {
        const float4 color = backdrop.words[8U + 2U * index];
        const float distance = metal::length_squared((backdrop.uv - backdrop.words[7U + 2U * index].xy) * float2(aspect, 1.0F));
        const float weight = metal::fast::exp(-distance * backdrop.first.y);
        const float3 polar = polar_lab(rgb_to_oklab(color.rgb), reference);
        const float4 moments = float4(polar.x, polar.y, polar.z * polar.y, color.a) * weight;
        const metal::float2x4 next = sum + metal::float2x4(moments, float4(weight, weight * polar.y, 0.0F, 0.0F));
        return index + 1U < count ? self(self, next, index + 1U) : finished(next);
    };
    const auto result = composite(composite, metal::float2x4(float4(0.0F), float4(0.0F)), 0U);
    const float normalization = result[1].x;
    const float4 average = normalization > 1e-18F ? result[0] / normalization : float4(head.x, metal::fast::length(head.yz), 0.0F, backdrop.words[8].a);
    const float angle = reference + result[0].z / metal::max(result[1].y, 1e-18F);
    const float noise = (ign_dither(metal::floor(backdrop.pixel / backdrop.footprint) + float2(backdrop.control.yz)) - 0.5F) * backdrop.first.w / 255.0F;
    return float4(metal::max(oklab_to_rgb(float3(average.x, average.y * bearing(angle))) + noise, 0.0F), average.w);
}

static inline auto hex_cell(const float2 point) -> Polygon_cell {
    const float2 coordinates = float2(point.x * (2.0F / 3.0F), point.y / material_sqrt_three - point.x / 3.0F);
    const float3 cube = float3(coordinates, -coordinates.x - coordinates.y);
    const float3 rounded = metal::round(cube);
    const float3 error = metal::abs(cube - rounded);
    const float2 axial = error.x >= error.y && error.x >= error.z ? float2(-rounded.y - rounded.z, rounded.y) : error.y >= error.z ? float2(rounded.x, -rounded.x - rounded.z) : rounded.xy;
    const float2 origin = float2(1.5F * axial.x, material_sqrt_three * (axial.y + 0.5F * axial.x));
    return {point - origin, axial, 0.0F, 6U};
}

static inline auto girih_cell(const float2 point, const uint tiling) -> Polygon_cell {
    const auto triangle = [&]() {
        const float2 axial = float2(point.x - point.y / material_sqrt_three, 2.0F * point.y / material_sqrt_three);
        const float2 id = metal::floor(axial);
        const float2 phase = metal::fract(axial);
        const bool turned = phase.x + phase.y > 1.0F;
        const float2 center = id + (turned ? 2.0F / 3.0F : 1.0F / 3.0F);
        const float2 local = point - float2(center.x + 0.5F * center.y, 0.5F * material_sqrt_three * center.y);
        return Polygon_cell{local * material_sqrt_three, id + float2(float(turned), 0.0F), turned ? -0.5F * M_PI_F : 0.5F * M_PI_F, 3U};
    };
    return tiling == 2U ? triangle() : tiling == 1U ? hex_cell(point) : Polygon_cell{(metal::fract(point) - 0.5F) * M_SQRT2_F, metal::floor(point), 0.25F * M_PI_F, 4U};
}

static inline auto girih_pattern(const Backdrop backdrop) -> float4 {
    const float scale = backdrop.first.x;
    const Polygon_cell cell = girih_cell(backdrop.pixel / scale, uint(backdrop.first.y));
    const float wedge_turn = 2.0F * M_PI_F / float(cell.sides);
    const float apothem = metal::cos(0.5F * wedge_turn);
    const float line_angle = metal::clamp(backdrop.first.z, 0.08F, 0.48F * M_PI_F);
    const float band = backdrop.footprint / scale;
    const float2 across = bearing(wedge_turn);
    const float2 line = float2(-metal::cos(line_angle), metal::sin(line_angle));
    const float2 other = -bearing(wedge_turn + line_angle);
    const float2 displacement = (across - float2(1.0F, 0.0F)) * apothem;
    const float determinant = wedge(line, other);
    const float reach = metal::abs(determinant) > 1e-5F ? wedge(displacement, other) / determinant : 0.5F * metal::fast::length(displacement);
    const float2 near = float2(apothem, 0.0F);
    const float2 join = near + line * metal::clamp(reach, 0.0F, 1.4F * apothem);
    const float2 aligned = cell.local * rotation(cell.turn + 0.5F * wedge_turn);
    const uint parity = as_type<uint>(int(cell.index.x + cell.index.y));
    const auto distance = [&](const uint edge) {
        const float2 local = aligned * rotation(float(edge) * wedge_turn);
        const float reached = edge < cell.sides ? metal::fast::length(segment_offset(float2(local.x, metal::abs(local.y)), near, join)) : 1e3F;
        return ((parity + edge) & 1U) == 0U ? float2(reached, 1e3F) : float2(1e3F, reached);
    };
    const float2 lines = metal::min(metal::min(distance(0U), distance(1U)), metal::min(metal::min(distance(2U), distance(3U)), metal::min(distance(4U), distance(5U))));
    const float first = field_stroke(lines.x, backdrop.first.w, band);
    const float second = field_stroke(lines.y, backdrop.first.w, band);
    const float gap = field_stroke(lines.x, backdrop.first.w + backdrop.second.x, band) * backdrop.second.y;
    const float over = second * (1.0F - gap);
    const float4 painted = metal::mix(metal::mix(backdrop.low, backdrop.accent, over), backdrop.high, first);
    return backdrop.second.z > 0.5F ? float4(metal::max(first, over) * backdrop.second.w, 0.0F, 0.0F, 1.0F) : painted;
}

static inline auto studio_backdrop(const Backdrop backdrop) -> float4 {
    const float horizon = backdrop.first.x;
    const float curve = backdrop.first.y;
    const float2 plane = float2((backdrop.uv.x - backdrop.second.x) * backdrop.extent.x / backdrop.extent.y, backdrop.uv.y - backdrop.second.y);
    const float y = backdrop.uv.y - horizon;
    const float sweep = metal::saturate(0.5F + 0.5F * y * metal::rsqrt(y * y + curve * curve));
    const float pool = metal::fast::exp(-metal::dot(plane, plane) / (backdrop.first.z * backdrop.first.z));
    const float2 contact = float2(plane.x, 3.2F * plane.y);
    const float shadow = backdrop.first.w * metal::fast::exp(-metal::dot(contact, contact) / (backdrop.first.z * backdrop.first.z * 0.12F));
    const float grain = (ign_dither(metal::floor(backdrop.pixel / backdrop.footprint)) - 0.5F) / 255.0F;
    const float4 fill = perceptual_mix(backdrop.low, backdrop.high, metal::saturate(0.65F * sweep + 0.35F * pool));
    return float4(metal::max(fill.rgb * (1.0F - shadow) + grain, 0.0F), fill.a);
}

static inline auto aurora_curtains(const Backdrop backdrop) -> float4 {
    constexpr float hem_softness = -0.008F;
    const float2 uv = backdrop.uv;
    const auto curtain = [&](const float index) {
        const float speed = backdrop.first.x * (1.0F + index * 0.23F);
        const float time = backdrop.time() * speed;
        const float x = uv.x * backdrop.first.z;
        const float crest = backdrop.second.x - 0.06F * index + 0.02F * metal::fast::sin(uv.x * 8.0F + time) - uv.y;
        const auto hung = [&]() -> float4 {
            const float wave = fbm(2, float4(x + 3.3F * index, 0.21F * time, 0.0F, 0.0F), {2.0F, 0.52F, 2.13F}, branch(backdrop.seed, uint(index)));
            const float height = crest + 0.19F * wave;
            const auto lit = [&]() -> float4 {
                const float fade = metal::fast::exp(-metal::max(height, 0.0F) / backdrop.first.y);
                const float fringe = 0.56F + 0.44F * gradient_noise(2, float4(x * 6.0F, 0.63F * time + index, 0.0F, 0.0F), backdrop.seed);
                const float border = metal::smoothstep(hem_softness, 0.012F, height);
                const float4 band = perceptual_mix(backdrop.high, backdrop.accent, metal::saturate(height / backdrop.first.y));
                return float4(band.rgb, 1.0F) * (band.a * fade * fringe * border / (1.0F + 0.55F * index));
            };
            return height > hem_softness ? lit() : float4(0.0F);
        };
        return crest > hem_softness - 0.25F ? hung() : float4(0.0F);
    };
    const float4 bloom = (curtain(0.0F) + curtain(1.0F) + curtain(2.0F) + curtain(3.0F)) * backdrop.first.w;
    return float4(backdrop.low.rgb + bloom.rgb, metal::saturate(backdrop.low.a + bloom.a));
}

static inline auto silk_folds(const Backdrop backdrop) -> float4 {
    const float2 plane = rotation(backdrop.first.y) * ((backdrop.uv - 0.5F) * float2(backdrop.extent.x / backdrop.extent.y, 1.0F));
    const float time = backdrop.first.w * backdrop.time();
    const auto ridge = [&](const float2 p) {
        const float warp = gradient_noise(3, float4(p * 1.6F, time * 0.19F, 0.0F), backdrop.seed);
        const float recess = gradient_noise(3, float4(p * 3.2F, -time * 0.15F, 0.0F), branch(backdrop.seed, 1U));
        return metal::fast::sin((p.y + 0.36F * warp) * backdrop.first.x + 1.7F * recess + time);
    };
    const float height = ridge(plane);
    const float shift = 0.0025F;
    const float2 slope = (float2(ridge(plane + float2(shift, 0.0F)), ridge(plane + float2(0.0F, shift))) - height) * backdrop.first.z / shift;
    const float3 normal = safe_normalize(float3(-slope, 1.0F));
    const float4 shade = perceptual_mix(backdrop.low, backdrop.high, 0.5F + 0.4F * height);
    const Surface_lighting silk{normal, safe_normalize(float3(1.0F, 0.0F, slope.x)), shade.rgb, float3(0.0F, 0.0F, 1.0F), 0.41F, 0.0F, 0.68F, 0.0F, 0.28F, backdrop.second.x, 0.0F, 1.0F, 1.0F, 0.0F};
    const float3 glint = lit_lobe(surface_lobes(silk), float4(-0.32F, -0.22F, 0.91F, 0.45F));
    return float4(shade.rgb * 0.76F + metal::min(glint * backdrop.second.y, 0.55F), shade.a);
}

static inline auto light_threads(const Backdrop backdrop) -> float4 {
    const float2 uv = backdrop.uv;
    const float time = backdrop.time() * backdrop.first.w;
    const float one = gradient_noise(2, float4(uv.x * 2.6F, 0.33F * time, 0.0F, 0.0F), backdrop.seed);
    const float two = gradient_noise(2, float4(uv.x * 3.1F, 1.0F + 0.29F * time, 0.0F, 0.0F), branch(backdrop.seed, 2U));
    const float pixel = backdrop.footprint / backdrop.extent.y;
    const uint count = uint(backdrop.first.x);
    const auto strands = [&](const auto& self, const float4 glow, const uint index) -> float4 {
        const float order = (float(index) + 0.5F) / float(count);
        const float y = backdrop.second.y + (order - 0.5F) * backdrop.first.y + backdrop.first.z * (metal::mix(one, two, order) + 0.18F * metal::fast::sin(uv.x * 7.0F - time + float(index) * 0.73F));
        const float d = metal::abs(uv.y - y);
        const float line = field_stroke(d, backdrop.second.x, pixel);
        const float soft = metal::fast::exp(-d / (4.0F * backdrop.second.x));
        const float4 color = metal::mix(backdrop.high, backdrop.accent, order);
        const float4 next = glow + premultiply(color) * (0.72F * line + 0.17F * soft);
        return index + 1U < count ? self(self, next, index + 1U) : next;
    };
    const float4 emission = strands(strands, float4(0.0F), 0U) * backdrop.second.z;
    return float4(backdrop.low.rgb + emission.rgb, metal::saturate(backdrop.low.a + emission.a));
}

static inline auto hex_pulse(const Backdrop backdrop) -> float4 {
    const float size = backdrop.first.x;
    const float2 pixel = backdrop.pixel / size;
    const Polygon_cell cell = hex_cell(pixel);
    const uint count = uint(backdrop.second.x);
    const auto waves = [&](const auto& self, const float sum, const uint index) -> float {
        const float4 event = backdrop.words[7U + index];
        const float2 delta = cell.index - hex_cell(event.xy * backdrop.extent / size).index;
        const float rings = metal::max3(metal::abs(delta.x), metal::abs(delta.y), metal::abs(delta.x + delta.y));
        const float elapsed = backdrop.time() - event.z - rings / backdrop.first.y;
        const float pulse = metal::select(0.0F, event.w * metal::fast::exp(-metal::max(elapsed, 0.0F) / backdrop.first.z), elapsed >= 0.0F);
        return index + 1U < count ? self(self, sum + pulse, index + 1U) : sum + pulse;
    };
    const float2 p = metal::abs(cell.local);
    const float edge = metal::max(p.x * (0.5F * material_sqrt_three) + p.y * 0.5F, p.y) - 0.5F * material_sqrt_three;
    const float fill = field_coverage(edge + backdrop.first.w / size, backdrop.footprint / size);
    const float glow = count > 0U ? waves(waves, 0.0F, 0U) : 0.0F;
    return metal::mix(backdrop.low, backdrop.high, fill * metal::saturate(backdrop.second.y + glow));
}

static inline auto truchet_paths(const Backdrop backdrop) -> float4 {
    const float size = backdrop.first.x;
    const float2 p = backdrop.pixel / size;
    const float2 tile = metal::floor(p);
    const float2 pos = metal::fract(p);
    const int4 grid = lattice_split(float4(tile, 0.0F, 0.0F)).cell;
    const float4 draw = unit_draws(grid, backdrop.seed);
    const bool east = unit_draws(int4(grid.y, 0, 0, 0), branch(backdrop.seed, 1U)).x > 0.5F;
    const bool south = unit_draws(int4(grid.x, 0, 0, 0), branch(backdrop.seed, 2U)).x > 0.5F;
    const float2 a = float2(0.0F, float(east == south));
    const float2 b = 1.0F - a;
    const bool first = metal::distance_squared(pos, a) < metal::distance_squared(pos, b);
    const float2 corner = first ? a : b;
    const float pixel = backdrop.footprint / size;
    const float phase = backdrop.first.z - backdrop.time() * backdrop.first.w;
    const auto strap = [&](const float distance, const float section, const float level) {
        const float profile = 0.76F + 0.24F * metal::fast::cospi(2.0F * backdrop.second.x * (section + phase));
        const float edge = field_stroke(distance, backdrop.first.y, pixel);
        const float lip = field_stroke(metal::abs(distance - backdrop.first.y * 0.38F), backdrop.first.y * 0.22F, pixel);
        return metal::saturate(level * (edge * profile + 0.15F * lip));
    };
    const auto arc = [&]() {
        const float2 local = metal::abs(pos - corner);
        const float distance = metal::abs(metal::fast::length(local) - 0.5F);
        const float section = metal::precise::atan2(local.y, local.x) * (2.0F * M_1_PI_F);
        const bool forward = (corner.y < 0.5F) == south;
        return strap(distance, forward ? section : 1.0F - section, 1.0F);
    };
    const auto crossing = [&]() {
        const float2 distance = metal::abs(pos - 0.5F);
        const float horizontal = strap(distance.y, east ? pos.x : 1.0F - pos.x, 0.92F);
        const float vertical = strap(distance.x, south ? pos.y : 1.0F - pos.y, 0.92F);
        const bool horizontal_over = draw.y > 0.5F;
        const float gap = field_stroke(horizontal_over ? distance.y : distance.x, backdrop.first.y + backdrop.second.z, pixel);
        const float over = horizontal_over ? horizontal : vertical;
        const float under = horizontal_over ? vertical : horizontal;
        return over + under * (1.0F - gap);
    };
    return metal::mix(backdrop.low, backdrop.high, draw.x < backdrop.second.y ? crossing() : arc());
}

static inline auto layered_ridges(const Backdrop backdrop) -> float4 {
    const float count = metal::trunc(backdrop.first.x);
    const float band = backdrop.footprint / backdrop.extent.y;
    const auto terrain = [&](const auto& self, const float4 gathered, const float open, const uint behind) -> float4 {
        const uint index = uint(count) - behind - 1U;
        const float depth = float(behind) / count;
        const float rate = 1.0F + 2.7F * depth;
        const float p = (backdrop.uv.x + backdrop.time() * backdrop.first.w / rate) * rate * backdrop.second.x;
        const float height = ridged_folded(2, float4(p, float(index) * 1.31F, 0.0F, 0.0F), {2.0F, backdrop.first.y, 2.23F}, 1.0F, 0.82F, branch(backdrop.seed, index));
        const float ridge = 0.83F - depth * 0.39F - 0.22F * height;
        const float coverage = field_coverage(ridge - backdrop.uv.y, band);
        const auto rock = [&]() -> float4 {
            const float shadow = metal::saturate((backdrop.uv.y - ridge) * backdrop.second.y);
            const float haze = 1.0F - metal::fast::exp(-depth * backdrop.first.z);
            return perceptual_mix(backdrop.high * float4(float3(1.0F - 0.48F * shadow), 1.0F), backdrop.low, haze);
        };
        const float4 next = coverage > 0.0F ? gathered + rock() * (open * coverage) : gathered;
        const float rest = open * (1.0F - coverage);
        return rest > 0.0F && behind + 1U < uint(count) ? self(self, next, rest, behind + 1U) : next + backdrop.low * rest;
    };
    return terrain(terrain, float4(0.0F), 1.0F, 0U);
}

static inline auto backdrop_at(const Surface_words words, const float2 pixel, const float2 extent, const float footprint) -> Backdrop {
    const float4 control = words[0];
    const float2 bounded = metal::max(extent, float2(1e-4F));
    return {words, control, words[1], words[2], words[3], words[4], words[5], words[6], pixel / bounded, pixel, bounded, footprint, surface_seed(control.yz)};
}

static inline auto backdrop_color(const Backdrop_kind kind, const Backdrop backdrop) -> float4 {
    return kind == Backdrop_kind::field     ? color_field(backdrop)
           : kind == Backdrop_kind::girih   ? girih_pattern(backdrop)
           : kind == Backdrop_kind::studio  ? studio_backdrop(backdrop)
           : kind == Backdrop_kind::aurora  ? aurora_curtains(backdrop)
           : kind == Backdrop_kind::silk    ? silk_folds(backdrop)
           : kind == Backdrop_kind::threads ? light_threads(backdrop)
           : kind == Backdrop_kind::hex     ? hex_pulse(backdrop)
           : kind == Backdrop_kind::truchet ? truchet_paths(backdrop)
           : kind == Backdrop_kind::ridges  ? layered_ridges(backdrop)
                                            : backdrop.low;
}
