#include "coverage.h"
#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool shard_manual_filtering [[function_constant(0)]];

// --- [MODELS] --------------------------------------------------------------------------

struct Shard_varying {
    float4 position [[position]];
    float4 wear [[flat]];
    float2 uv;
    float crack [[center_no_perspective]];
    uint exterior [[flat]];
};

struct Shard_attachment {
    float4 working [[color(1)]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto shard_exterior_uv(const uint index) -> float2 { return float2(float((index << 1U) & 2U), float(index & 2U)); }

static inline auto shard_clip_position(const float2 uv, const float depth) -> float4 { return float4(uv * float2(2.0F, -2.0F) + float2(-1.0F, 1.0F), depth, 1.0F); }

static inline auto shard_manual() -> bool { return is_function_constant_defined(shard_manual_filtering) && shard_manual_filtering; }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void shard_sites(device float4* const sites [[buffer(0)]],
    constant shader_scatter& placement [[buffer(1)]],
    constant metal_display_encoding& encoding [[buffer(2)]],
    const metal::texture2d<half> image [[texture(0)]],
    const uint index [[thread_position_in_grid]],
    const uint count [[threads_per_grid]]) {
    const metal_scatter_parameters scatter = placement.elements;
    const float spacing = scatter.spacing;
    const uint side = metal::max(1U, uint(metal::rint(1.0F / spacing)));
    const uint capacity = side * side;
    const uint selected = (2U * index + 1U) * capacity / (2U * metal::max(1U, count));
    const uint row = selected / side;
    const uint column = selected % side;
    const int2 cell = int2(uint2(count < capacity && (row & 1U) != 0U ? side - column - 1U : column, row));
    const Scatter_lattice lattice{float2(-0.5F), int2(0), spacing, 0.0F, 0.0F, 1.0F, 0};
    const auto read = scatter_reader(placement, {float4(0.0F, 0.0F, 1.0F, 1.0F), float2(0.0F), 0.0F, encoding, image}, [&](const float2 point) {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return image.sample(linear, point);
    });
    const Scattered element = scatter_element(scatter, lattice, cell, 0.0F, read);
    sites[index] = element.share > 0.0F ? float4(element.site + 0.5F, element.draw.xy) : float4(-1.0F);
}

[[vertex]] float4 transition_shard_resolve_vertex(const uint index [[vertex_id]]) { return shard_clip_position(shard_exterior_uv(index), 0.99F); }

[[vertex]] Shard_varying transition_shard_vertex(
    const uint index [[vertex_id]], constant shader_shard_break& broken [[buffer(0)]], const device shader_transition_shard* const triangles [[buffer(1)]]) {
    const float2 extent = broken.extent;
    const auto exterior = [&] {
        const float2 uv = shard_exterior_uv(index);
        return Shard_varying{shard_clip_position(uv, 0.99F), float4(0.0F), uv, 0.0F, 1U};
    };
    const auto shard = [&] {
        const shader_transition_shard tile = triangles[index - 3U];
        const float p = metal::saturate((broken.frame.progress - tile.delay) / (1.0F - tile.delay));
        const float2 arm = (tile.point - tile.pivot) * extent;
        const float turn = tile.spin * broken.spin * p;
        const float tilt = metal::fast::cos(broken.tilt * turn);
        const float2 swung = rotation(turn) * float2(arm.x * tilt, arm.y);
        const float2 fall = p * tile.velocity * broken.spread + float2(0.0F, broken.gravity * p * p);
        const float2 uv = tile.pivot + (swung + fall) / extent;
        const float2 edge = (tile.edge - tile.opening) * extent;
        const float crack = wedge((tile.point - tile.opening) * extent, edge) / metal::max(1e-5F, metal::length(edge));
        const float fade = 1.0F - (broken.fade.x < broken.fade.y ? metal::smoothstep(broken.fade.x, broken.fade.y, p) : metal::step(broken.fade.y, p));
        const float rim = metal::smoothstep(0.0F, 0.08F, p) * broken.edge.a;
        const float shade = metal::mix(broken.ambient, 1.0F, metal::abs(tilt));
        const float reflected = metal::max(0.0F, 1.0F - tilt * tilt);
        const float glint = reflected * reflected * broken.glint * metal::smoothstep(0.02F, 0.2F, p);
        return Shard_varying{shard_clip_position(uv, 0.25F), float4(fade, rim, shade, glint), tile.point, crack, 0U};
    };
    return index < 3U ? exterior() : shard();
}

[[fragment]] Shard_attachment transition_shard_fragment(
    const Shard_varying pixel [[stage_in]], constant shader_shard_break& broken [[buffer(0)]], const metal::texture2d<float> from [[texture(0)]], const metal::texture2d<float> to [[texture(1)]]) {
    const auto surface = [&] {
        const float rim = broken.rim_width > 0.0F ? (1.0F - metal::smoothstep(0.0F, broken.rim_width, metal::abs(pixel.crack))) * pixel.wear.y : 0.0F;
        const float4 image = pair_texture_sample(from, pixel.uv, broken.frame.source, shard_manual());
        const float3 lit = image.rgb * pixel.wear.z + float3(pixel.wear.w * image.a);
        return float4(metal::mix(lit, broken.edge.rgb * image.a, rim), image.a) * pixel.wear.x;
    };
    const float reveal = broken.reveal > 0.0F ? metal::smoothstep(0.0F, broken.reveal, broken.frame.progress) : 1.0F;
    return {pixel.exterior != 0U ? pair_texture_sample(to, pixel.uv, broken.frame.destination, shard_manual()) * reveal : surface()};
}

[[fragment]] float4 transition_shard_resolve(
    const float4 position [[position]], const Shard_attachment tile, constant shader_shard_break& broken [[buffer(0)]], const metal::texture2d<float> image [[texture(0)]]) {
    const uint2 at = uint2(position.xy);
    const auto endpoint = [&](const bool incoming) {
        return pair_texture_endpoint(image, broken.extent, at, incoming ? broken.frame.destination : broken.frame.source, broken.frame.output, shard_manual());
    };
    return pair_transition(broken.frame.progress, endpoint, [&] { return display_encoded(tile.working, broken.frame.output); });
}
