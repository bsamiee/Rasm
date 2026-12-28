#include <metal_stdlib>

#include "graphics/materials/lit_texel.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/textures.h"
#include "pixels.hpp"

// --- [VALUES] --------------------------------------------------------------------------

constant metal::uint4 first_channels [[function_constant(rhino_shading_constant_channels)]];
constant metal::uint4 middle_channels [[function_constant(rhino_shading_constant_channels + 1)]];
constant metal::uint4 last_channels [[function_constant(rhino_shading_constant_channels + 2)]];
constant bool has_cuts [[function_constant(rhino_shading_constant_cuts)]];
constant bool is_translucent [[function_constant(rhino_shading_constant_translucent)]];
constant bool is_finished [[function_constant(rhino_shading_constant_finished)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_fragment {
    float4 position [[position]];
    float3 place;
    float3 eye;
    float3 normal;
    float3 material;
    uint draw [[flat]];
};

struct Visible_triangle {
    uint number [[color(0)]];
};

namespace {

using shading::basis;
using shading::clip_to_ndc;
using shading::Environment;
using shading::Light;
using shading::Lit_surface;
using shading::Mirror_lobe;
using shading::octahedral_position;
using shading::Surroundings;
using shading::Tangent_plane;

struct Pixel_share {
    float2 share;
    metal::float2x2 step;

    static auto of(const metal::float3x4 corners, const float2 pixel, const float2 size) -> Pixel_share {
        const float2 ndc = clip_to_ndc(pixel, size);
        const auto away = [&](const float4 clip) { return clip.xy - ndc * clip.w; };
        const float4 across = corners[1] - corners[0];
        const float4 down = corners[2] - corners[0];
        const metal::float2x2 edges(away(across), away(down));
        const float inverted = safe_div(1.0F, metal::determinant(edges));
        const metal::float2x2 inverse(inverted * float2(edges[1].y, -edges[0].y), inverted * float2(-edges[1].x, edges[0].x));
        const float2 share = -(inverse * away(corners[0]));
        const float distance = corners[0].w + metal::dot(share, float2(across.w, down.w));
        return {share, metal::float2x2(inverse[0] * (2.0F * distance / size.x), inverse[1] * (-2.0F * distance / size.y))};
    }

    auto at(const metal::float3x3 corners) const -> float3 { return corners[0] + share.x * (corners[1] - corners[0]) + share.y * (corners[2] - corners[0]); }

    auto moved(const metal::float3x3 corners) const -> metal::float2x3 { return metal::float2x3(corners[1] - corners[0], corners[2] - corners[0]) * step; }
};

struct Material_plane {
    float3 across;
    float3 down;

    static auto of(const metal::float2x3 eye, const metal::float2x2 material, const float3 normal) -> Material_plane {
        const float inverted = safe_div(1.0F, metal::determinant(material));
        const auto flat = [&](const float3 axis) { return axis - metal::dot(axis, normal) * normal; };
        return {flat(inverted * (material[1].y * eye[0] - material[0].y * eye[1])), flat(inverted * (material[0].x * eye[1] - material[1].x * eye[0]))};
    }
};

struct Viewport_room {
    constant rhino_shading_room* held;

    template <typename Around>
    auto added(const Around around) const -> float3 {
        const auto surrounded = [&] { return around(Environment{held->environment}); };
        return float3(held->ambient) + (metal::is_null_texture(held->environment.filtered) ? float3(0.0F) : surrounded());
    }

    auto reflected(const Mirror_lobe lobe) const -> float3 {
        return added([&](const Environment around) { return around.reflected(lobe); });
    }

    auto irradiance(const float3 normal) const -> float3 {
        return M_PI_F * added([&](const Environment around) { return M_1_PI_F * around.irradiance(normal); });
    }
};

struct Viewport_lamps {
    constant rhino_shading_room* room;
    constant rhino_shading_lamp* held;

    auto lamp(const uint index, const float3 point) const -> Light {
        const rhino_shading_lamp at = held[index];
        const metal_light distant = room->distant;
        const float3 offset = float3(at.place) - at.placed * point;
        const float distance = metal::length(offset);
        const float3 toward = safe_div(offset, float3(distance));
        const float cosine = -metal::dot(toward, float3(at.heading));
        const float spot = float(cosine >= at.edge) * metal::powr(metal::max(cosine, FLT_MIN), at.focus);
        const float fallen = safe_div(1.0F, metal::dot(float3(at.falloff), float3(1.0F, distance, distance * distance)), 1.0F);
        const float light = spot * metal::mix(1.0F, fallen, at.placed);
        return {with<&metal_light::center, &metal_light::radiance>(distant, packed_float3(toward), packed_float3(light * float3(at.color) * float3(distant.radiance)))};
    }

    template <typename Lit>
    auto summed(const float3 point, const Lit lit) const -> float3 {
        return fold(Steps<rhino_shading_most_lamps>(room->lamp_count), float3(0.0F), [&](const uint index, const float3 sum) { return sum + lit(lamp(index, point)); });
    }

    template <typename Sparkle>
    auto reflected(const float3 point, const Mirror_lobe lobe, const Sparkle sparkle) const -> float3 {
        return summed(point, [&](const Light light) { return light.reflected(point, lobe, sparkle); });
    }

    auto irradiance(const float3 point, const float3 normal) const -> float3 {
        return summed(point, [&](const Light light) { return light.irradiance(point, normal); });
    }
};

struct Seen_surface {
    float4 place;
    uint slot;
    float4 step;
    float4 frame;
};

struct Shown_texel {
    float2 at;
    bool found;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PIECES]

auto coordinates_of(const device rhino_shading_draw& draw, const uint vertex) -> float3 { return float3(draw.coordinates != nullptr ? draw.coordinates[vertex] : draw.vertices[vertex].place); }

auto turned(const metal::float4x3 frame, const float3 normal) -> float3 {
    const metal::float3x3 cofactor(metal::cross(frame[1], frame[2]), metal::cross(frame[2], frame[0]), metal::cross(frame[0], frame[1]));
    return metal::copysign(1.0F, metal::dot(frame[0], cofactor[0])) * (cofactor * normal);
}

auto is_cut(const device rhino_shading_draw& draw, const device rhino_shading_cut* cuts, const float3 place) -> bool {
    return fold(Steps<rhino_shading_most_cuts>(draw.cut_count), false, [&](const uint index, const bool cut) {
        const device rhino_shading_cut& held = cuts[draw.first_cut + index];
        const float above = metal::dot(held.plane, float4(place, 1.0F));
        return cut || (above > 0.0F && above < held.depth);
    });
}

auto draw_of(const device rhino_shading_draw* draws, const uint count, const uint triangle) -> uint {
    return partition_point(0U, count, [&](const uint index) { return draws[index].first <= triangle; }) - 1U;
}

// --- [PIXELS]

template <typename Channel, typename Value>
auto store(const metal::texture2d<Channel, metal::access::write> into, const uint2 at, const Value value) -> void {
    metal::is_null_texture(into) ? void() : into.write(value, at);
}

}

// --- [RASTER]

[[vertex]] Surface_fragment rhino_shading_place(const device rhino_shading_draw* draws [[buffer(0)]], const uint vertex_index [[vertex_id]], const uint index [[base_instance]]) {
    const device rhino_shading_draw& draw = draws[index];
    const float3 place(draw.vertices[vertex_index].place);
    return {
        .position = draw.to_clip * float4(place, 1.0F),
        .place = place,
        .eye = draw.to_eye * float4(place, 1.0F),
        .normal = turned(draw.to_eye, float3(draw.vertices[vertex_index].normal)),
        .material = draw.to_material * float4(coordinates_of(draw, vertex_index), 1.0F),
        .draw = index,
    };
}

template <bool Cut>
[[fragment]] Visible_triangle rhino_shading_visible(
    const Surface_fragment in [[stage_in]], const device rhino_shading_draw* draws [[buffer(0)]], const device rhino_shading_cut* cuts [[buffer(1)]], const uint triangle [[primitive_id]]) {
    const bool cut = Cut && is_cut(draws[in.draw], cuts, in.place);
    cut ? metal::discard_fragment() : void();
    return {draws[in.draw].first + triangle};
}

INSTANTIATE_STAGE("rhino_shading_visible", fragment, rhino_shading_visible, false);
INSTANTIATE_STAGE("rhino_shading_visible_cut", fragment, rhino_shading_visible, true);

// --- [READING]

[[kernel]] void rhino_shading_bounds(const metal::texture2d<uint, metal::access::read> triangles [[texture(0)]],
    const device rhino_shading_draw* draws [[buffer(0)]],
    constant uint& draw_count [[buffer(1)]],
    device metal::atomic_uint* bounds [[buffer(2)]]) {
    constexpr uint fields = sizeof(rhino_shading_bound) / sizeof(uint);
    const uint2 pixel = grid_position();
    const uint triangle = triangles.read(pixel).x;
    const uint draw = triangle != rhino_shading_absent ? draw_of(draws, draw_count, triangle) : rhino_shading_absent;
    const bool together = metal::simd_min(draw) == metal::simd_max(draw);
    const uint2 low = metal::simd_min(pixel);
    const uint2 high = metal::simd_max(pixel);
    const uint covered = metal::simd_sum(1U);
    const auto record = [&] {
        device metal::atomic_uint* const row = bounds + draw * fields;
        const uint2 first = together ? low : pixel;
        const uint2 last = together ? high : pixel;
        metal::atomic_fetch_min_explicit(row, first.x, metal::memory_order_relaxed);
        metal::atomic_fetch_min_explicit(row + 1, first.y, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(row + 2, last.x + 1U, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(row + 3, last.y + 1U, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(row + 4, together ? covered : 1U, metal::memory_order_relaxed);
    };
    draw != rhino_shading_absent && (!together || metal::simd_is_first()) ? record() : void();
}

[[kernel]] void rhino_shading_read(const metal::texture2d<uint, metal::access::read> triangles [[texture(0)]],
    const metal::texture2d<float, metal::access::write> places [[texture(1)]],
    const metal::texture2d<uint, metal::access::write> slots [[texture(2)]],
    const metal::texture2d<float, metal::access::write> steps [[texture(3)]],
    const metal::texture2d<float, metal::access::write> frames [[texture(4)]],
    const device rhino_shading_draw* draws [[buffer(0)]],
    constant rhino_shading_grid& grid [[buffer(1)]]) {
    const uint2 texel = grid_position();
    const uint2 pixel = uint2(grid.x, grid.y) + texel * grid.spacing + grid.spacing / 2U;
    const uint2 extent = texture_extent(triangles);
    const uint triangle = metal::all(pixel < extent) ? triangles.read(pixel).x : rhino_shading_absent;
    const auto seen_at = [&]() -> Seen_surface {
        const device rhino_shading_draw& draw = draws[draw_of(draws, grid.draw_count, triangle)];
        const device uint* const corners = draw.corners + 3U * (draw.offset + triangle - draw.first);
        const auto each_corner = [&](const auto of) { return metal::float3x3(of(corners[0]), of(corners[1]), of(corners[2])); };
        const metal::float3x3 places_of = each_corner([&](const uint at) { return float3(draw.vertices[at].place); });
        const metal::float3x3 eyes = each_corner([&](const uint at) { return draw.to_eye * float4(float3(draw.vertices[at].place), 1.0F); });
        const metal::float3x3 normals = each_corner([&](const uint at) { return turned(draw.to_eye, float3(draw.vertices[at].normal)); });
        const metal::float3x3 materials = each_corner([&](const uint at) { return draw.to_material * float4(coordinates_of(draw, at), 1.0F); });
        const metal::float3x4 clips(draw.to_clip * float4(places_of[0], 1.0F), draw.to_clip * float4(places_of[1], 1.0F), draw.to_clip * float4(places_of[2], 1.0F));
        const Pixel_share seen = Pixel_share::of(clips, float2(pixel) + 0.5F, float2(extent));
        const metal::float2x3 step = seen.moved(materials);
        const float3 facing = safe_normalize(metal::cross(eyes[1] - eyes[0], eyes[2] - eyes[0]));
        const float3 smooth = safe_normalize(seen.at(normals));
        const float3 normal = metal::select(facing, smooth, bool3(metal::any(smooth != 0.0F)));
        const metal::float2x2 across(step[0].xy, step[1].xy);
        const Material_plane plane = Material_plane::of(seen.moved(eyes), across, normal);
        const metal::float3x3 frame = basis(normal);
        const float angle = metal::precise::atan2(metal::dot(plane.across, frame[1]), metal::dot(plane.across, frame[0])) * M_1_PI_F;
        const float handed = metal::copysign(1.0F, metal::dot(metal::cross(plane.down, plane.across), normal));
        return {float4(seen.at(materials), 1.0F), draw.slot, float4(across[0], across[1]), float4(2.0F * octahedral_position(normal) - 1.0F, angle, handed)};
    };
    const Seen_surface surface = triangle != rhino_shading_absent ? seen_at() : Seen_surface{float4(0.0F), rhino_shading_absent, float4(0.0F), float4(0.0F)};
    store(places, texel, surface.place);
    store(slots, texel, uint4(surface.slot));
    store(steps, texel, surface.step);
    store(frames, texel, surface.frame);
}

// --- [COMPOSITE]

namespace {

auto shown_at(
    constant rhino_shading_result& result, const metal::texture2d<uint, metal::access::read> triangles, const metal::depth2d<float, metal::access::read> depths, const uint2 extent, const float3 place)
    -> Shown_texel {
    const float4 clip = result.to_shown * float4(place, 1.0F);
    const float2 size(texture_extent(triangles));
    const float spacing(result.grid.spacing);
    const uint2 middle = uint2(result.grid.x, result.grid.y) + result.grid.spacing / 2U;
    const float2 pixel = (clip.xy / clip.w * float2(0.5F, -0.5F) + 0.5F) * size;
    const float2 texel = (pixel - float2(middle) - 0.5F) / spacing;
    const float depth = clip.z / clip.w;
    const float slack = metal::fma(spacing + 1.0F, metal::fwidth(depth), 8.0F * FLT_EPSILON);
    const float2 low = metal::floor(texel);
    const float2 part = texel - low;
    const auto weight = [&](const uint2 corner) {
        const int2 at = int2(low) + int2(corner);
        const auto belongs = [&] {
            const uint2 read = middle + uint2(at) * result.grid.spacing;
            const bool inside = metal::all(read < texture_extent(triangles));
            const uint number = inside ? triangles.read(read).x : rhino_shading_absent;
            return number != rhino_shading_absent && number - result.first < result.count && metal::abs(depths.read(read) - depth) <= slack;
        };
        const float2 share = metal::select(1.0F - part, part, bool2(corner));
        return metal::all(at >= 0) && metal::all(at < int2(extent)) && belongs() ? metal::max(share.x * share.y, FLT_MIN) : 0.0F;
    };
    const float4 weights = result.count > 0U && clip.w > 0.0F ? float4(weight(uint2(0U)), weight(uint2(1U, 0U)), weight(uint2(0U, 1U)), weight(uint2(1U))) : float4(0.0F);
    const bool2 right(weights.y > weights.x, weights.w > weights.z);
    const float2 rows(metal::max(weights.x, weights.y), metal::max(weights.z, weights.w));
    const bool lower = rows.y > rows.x;
    const float2 best = low + float2(bool2(lower ? right.y : right.x, lower));
    return {((metal::all(weights > 0.0F) ? texel : best) + 0.5F) / float2(extent), metal::any(weights > 0.0F)};
}

template <uint Map>
auto channels_of() -> uint {
    return Map < 4U ? first_channels[Map % 4U] : Map < 8U ? middle_channels[Map % 4U] : last_channels[Map % 4U];
}

template <uint Map>
[[gnu::always_inline]] auto varied(material_texel texel, const metal::texture2d<float> map, const Shown_texel shown) -> material_texel {
    constexpr metal::sampler smooth(metal::filter::linear, metal::address::clamp_to_edge);
    const metal::uchar4 channels = as_type<metal::uchar4>(channels_of<Map>());
    thread float* const lanes = reinterpret_cast<thread float*>(&texel);
    const auto fill = [&](const uint channel, const float value) { channel != 0xFFU ? void(lanes[channel] = value) : void(); };
    const auto sampled = [&] {
        const float4 value = map.sample(smooth, shown.at, metal::level(0.0F));
        fill(channels.x, value.x);
        fill(channels.y, value.y);
        fill(channels.z, value.z);
        fill(channels.w, value.w);
    };
    const bool maps_here = channels_of<Map>() != rhino_shading_absent && shown.found;
    maps_here ? sampled() : void();
    return texel;
}

template <uint... Map>
[[gnu::always_inline]] auto varied(material_texel texel, const metal::array<metal::texture2d<float>, rhino_shading_most_maps> maps, const Shown_texel shown, metal::integer_sequence<uint, Map...>)
    -> material_texel {
    ((texel = varied<Map>(texel, maps[Map], shown)), ...);
    return texel;
}

}

[[fragment]] float4 rhino_shading_composite(const Surface_fragment in [[stage_in]],
    const device rhino_shading_draw* draws [[buffer(0)]],
    const device rhino_shading_cut* cuts [[buffer(1)]],
    constant rhino_shading_result& result [[buffer(2)]],
    constant rhino_shading_room& room [[buffer(3)]],
    constant rhino_shading_lamp* lamps [[buffer(4)]],
    const metal::texture2d<uint, metal::access::read> triangles [[texture(0)]],
    const metal::depth2d<float, metal::access::read> depths [[texture(1)]],
    const metal::array<metal::texture2d<float>, rhino_shading_most_maps> maps [[texture(2)]]) {
    const metal::float2x3 eye(metal::dfdx(in.eye), metal::dfdy(in.eye));
    const metal::float2x3 material(metal::dfdx(in.material), metal::dfdy(in.material));
    const uint2 covered = metal::is_null_texture(maps[0]) ? uint2(1U) : texture_extent(maps[0]);
    const Shown_texel shown = shown_at(result, triangles, depths, covered, in.place);
    const bool cut = has_cuts && is_cut(draws[in.draw], cuts, in.place);
    cut ? metal::discard_fragment() : void();
    const material_texel texel = varied(result.texel, maps, shown, metal::make_integer_sequence<uint, rhino_shading_most_maps>{});
    const float3 facing = safe_normalize(metal::cross(eye[1], eye[0]));
    const float3 smooth = safe_normalize(in.normal);
    const float3 normal = metal::select(facing, smooth, bool3(metal::any(smooth != 0.0F)));
    const float3 toward = room.perspective > 0.0F ? -safe_normalize(in.eye) : float3(room.toward);
    const auto lit = [&] {
        const Material_plane plane = Material_plane::of(eye, metal::float2x2(material[0].xy, material[1].xy), normal);
        const Lit_surface at = lit_surface(texel, Tangent_plane{plane.across, plane.down, normal}, toward);
        return at.lit(Surroundings{Viewport_room{&room}, Viewport_lamps{&room, lamps}, in.eye}, toward, 1.0F, room.white);
    };
    const float3 light = is_finished ? texel.surface.base.rgb : lit();
    const float3 color = room.encoded != 0U ? srgb_encoded(light) : light;
    const float4 passed = texel.surface.transmission;
    const float held = metal::saturate(texel.surface.opacity * (1.0F - passed.a * rec709_luma(passed.rgb)));
    return is_translucent ? float4(color * held, held) : float4(color, 1.0F);
}
