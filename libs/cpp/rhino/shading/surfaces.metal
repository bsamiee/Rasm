#include <metal_stdlib>

#include "graphics/imaging/relief/sight.h"
#include "graphics/materials/scene.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/textures.h"
#include "surfaces.hxx"

// --- [VALUES] --------------------------------------------------------------------------

constant metal::uint4 first_channels [[function_constant(rhino_shading_constant_channels)]];
constant metal::uint4 middle_channels [[function_constant(rhino_shading_constant_channels + 1)]];
constant metal::uint4 last_channels [[function_constant(rhino_shading_constant_channels + 2)]];
constant bool has_planes [[function_constant(rhino_shading_constant_clipped)]];
constant bool is_composited [[function_constant(rhino_shading_constant_composited)]];

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface_varying {
    float4 position [[position]];
    float3 eye;
    float3 normal;
    float3 material;
    float4 shown;
    uint2 number [[flat]];
    uint planes [[flat]];
    uint translucent [[flat]];
};

namespace {

using graphics::shading::basis;
using graphics::shading::clip_to_ndc;
using graphics::shading::Environment;
using graphics::shading::Light;
using graphics::shading::Lit;
using graphics::shading::Lit_surface;
using graphics::shading::Mirror_lobe;
using graphics::shading::octahedral_position;
using graphics::shading::on_screen;
using graphics::shading::Received;
using graphics::shading::Seen_lamp;
using graphics::shading::Surroundings;
using graphics::shading::Tangent_plane;

// --- [GEOMETRY]

auto from_eye(const device rhino_shading_instance& instance, constant rhino_shading_projection& projection, const float3 position) -> float3 {
#pragma METAL fp math_mode(safe)
    const float3 away = (float3(instance.origin) - float3(projection.eye)) + (float3(instance.rest) - float3(projection.rest));
    return transform(instance.axes) * position + away;
}

struct Placed_vertex {
    float4 clip;
    float3 eye;
    float3 normal;
    float3 material;

    static auto of(const device rhino_shading_part& part, const device rhino_shading_instance& instance, constant rhino_shading_projection& projection, const uint index) -> Placed_vertex {
        const metal::float3x3 axes = transform(instance.axes);
        const metal::float3x3 cofactor(metal::cross(axes[1], axes[2]), metal::cross(axes[2], axes[0]), metal::cross(axes[0], axes[1]));
        const float3 position(part.vertices[index].position);
        const float3 eye = from_eye(instance, projection, position);
        return {
            projection.to_clip * float4(eye, 1.0F),
            eye,
            metal::copysign(1.0F, metal::dot(axes[0], cofactor[0])) * (cofactor * float3(part.vertices[index].normal)),
            transform(part.material_axes) * (part.coordinates != nullptr ? float3(part.coordinates[index]) : position) + float3(part.material_origin)
        };
    }
};

auto inverted(const metal::float2x2 held) -> metal::float2x2 { return metal::float2x2(float2(held[1].y, -held[0].y), float2(-held[1].x, held[0].x)) * safe_div(1.0F, metal::determinant(held)); }

auto facing_plane(const float3 outward, const float3 stated, const metal::float2x3 eye, const metal::float2x2 material) -> Tangent_plane {
    const float3 smooth = safe_normalize(stated);
    const float3 normal = metal::any(smooth != 0.0F) ? smooth : safe_normalize(outward);
    const metal::float2x3 axes = eye * inverted(material);
    const auto flat = [&](const float3 axis) { return axis - metal::dot(axis, normal) * normal; };
    return {flat(axes[0]), flat(axes[1]), normal};
}

struct Barycentric {
    float2 weight;
    metal::float2x2 step;

    static auto of(const metal::float3x4 corners, const float2 pixel, const float2 size) -> Barycentric {
        const float2 ndc = clip_to_ndc(pixel, size);
        const auto away = [&](const float4 clip) { return clip.xy - ndc * clip.w; };
        const float4 across = corners[1] - corners[0];
        const float4 down = corners[2] - corners[0];
        const metal::float2x2 edges(away(across), away(down));
        const metal::float2x2 inverse = inverted(edges);
        const float2 weight = -(inverse * away(corners[0]));
        const float distance = corners[0].w + metal::dot(weight, float2(across.w, down.w));
        return {weight, metal::float2x2(inverse[0] * (2.0F * distance / size.x), inverse[1] * (-2.0F * distance / size.y))};
    }

    auto at(const metal::float3x3 corners) const -> float3 { return corners[0] + weight.x * (corners[1] - corners[0]) + weight.y * (corners[2] - corners[0]); }

    auto moved(const metal::float3x3 corners) const -> metal::float2x3 { return metal::float2x3(corners[1] - corners[0], corners[2] - corners[0]) * step; }
};

// --- [LIGHT]

struct Viewport_lighting {
    constant rhino_shading_lighting* held;
    const thread float* transmission = nullptr;

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const auto surrounded = [&] { return Environment{held->environment}.arriving(lobe); };
        return float3(held->ambient) + (metal::is_null_texture(held->environment.filtered) ? float3(0.0F) : surrounded());
    }

    auto light(const uint index, const float3 point) const -> Light {
        const rhino_shading_light at = held->lights[index];
        const shading_light distant = held->distant;
        const float3 offset = float3(at.position) - at.placed * point;
        const float distance = metal::length(offset);
        const float3 toward = safe_div(offset, float3(distance));
        const float cosine = -metal::dot(toward, float3(at.heading));
        const float spot = float(cosine >= at.edge) * metal::powr(metal::max(cosine, FLT_MIN), at.focus);
        const float fallen = safe_div(1.0F, metal::dot(float3(at.falloff), float3(1.0F, distance, distance * distance)), 1.0F);
        const float reached = spot * metal::mix(1.0F, fallen, at.placed);
        const auto faced = [&] {
            const float shone = metal::max(M_PI_F * distance * distance / at.area, 1.0F);
            return with<&shading_light::shape, &shading_light::center, &shading_light::across, &shading_light::up, &shading_light::radiance>(
                distant, at.shape, at.position, at.across, at.up, packed_float3(reached * shone * float3(at.color)));
        };
        return {
            at.area > 0.0F ? faced() : with<&shading_light::center, &shading_light::radiance>(distant, packed_float3(toward), packed_float3(reached * float3(at.color) * float3(distant.radiance)))
        };
    }

    template <typename Response>
    auto received(const float3 point, const Mirror_lobe& lobe, const Response& response, const shading_fluorescence body = {}) const -> Received {
        return fold(Steps<rhino_shading_most_lights>(held->light_count), Received{float3(0.0F), float3(0.0F)}, [&](const uint index, const Received sum) {
            const Light source = light(index, point);
            const Lit lit = source.received(point, lobe, response);
            const Seen_lamp seen{float3(source.held.radiance), shading_lamp_source{}};
            const float share = transmission != nullptr ? transmission[index] : 1.0F;
            return Received{sum.radiance + share * seen.lit(lit.answered, response.metamerism), sum.glow + share * seen.fluoresced(body, lit.passed)};
        });
    }
};

// --- [PIXELS]

struct Seen_surface {
    float4 position;
    uint slot;
    float4 step;
    float4 frame;
};

struct Shown_texel {
    float2 at;
    bool found;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto is_clipped(constant rhino_shading_camera& camera, const uint planes, const float3 eye) -> bool {
    return fold(Steps<rhino_shading_most_planes>(32U - metal::clz(planes)), false, [&](const uint index, const bool clipped) {
        const rhino_shading_plane plane = camera.planes[index];
        const float above = metal::dot(float4(plane.equation), float4(eye, 1.0F));
        return clipped || (metal::extract_bits(planes, index, 1U) != 0U && above > 0.0F && above < plane.depth);
    });
}

auto seen_at(const metal::texture2d<uint, metal::access::read> visibility, constant rhino_shading_grid& grid, const uint2 pixel) -> uint2 {
    const uint2 number = metal::all(pixel < texture_extent(visibility)) ? visibility.read(pixel).xy : uint2(0U);
    return number.x <= grid.instances ? number : uint2(0U);
}

template <typename Channel, typename Value>
auto store(const metal::texture2d<Channel, metal::access::write> into, const uint2 at, const Value value) -> void {
    metal::is_null_texture(into) ? void() : into.write(value, at);
}

}

// --- [VISIBILITY]

[[vertex]] Surface_varying rhino_shading_surface(const device rhino_shading_part* parts [[buffer(0)]],
    const device rhino_shading_instance* instances [[buffer(1)]],
    const device rhino_shading_visible* rows [[buffer(2)]],
    constant rhino_shading_camera& camera [[buffer(3)]],
    const device rhino_shading_instance* shown_instances [[buffer(4), function_constant(is_composited)]],
    constant rhino_shading_projection& shown_projection [[buffer(5), function_constant(is_composited)]],
    const uint corner [[vertex_id]],
    const uint row [[instance_id]]) {
    const rhino_shading_visible visible = rows[row];
    const device rhino_shading_instance& instance = instances[visible.instance];
    const device rhino_shading_part& part = parts[instance.part];
    const uint index = is_composited ? corner : part.indices[3U * part.first_triangle + corner];
    const Placed_vertex at = Placed_vertex::of(part, instance, camera.projection, index);
    const auto shown = [&] { return shown_projection.to_clip * float4(from_eye(shown_instances[visible.shown - 1U], shown_projection, float3(part.vertices[index].position)), 1.0F); };
    const uint2 number = is_composited ? uint2(visible.shown, 0U) : uint2(visible.instance + 1U, part.first_triangle + corner / 3U);
    return {at.clip, at.eye, at.normal, at.material, is_composited ? shown() : float4(0.0F), number, visible.planes, part.translucent};
}

[[fragment]] uint2 rhino_shading_visibility(const Surface_varying in [[stage_in]], constant rhino_shading_camera& camera [[buffer(3)]]) {
    const bool clipped = has_planes && is_clipped(camera, in.planes, in.eye);
    clipped ? metal::discard_fragment() : void();
    return in.number;
}

[[kernel]] void rhino_shading_bounds(const metal::texture2d<uint, metal::access::read> visibility [[texture(0)]],
    const device rhino_shading_part* parts [[buffer(0)]],
    const device rhino_shading_instance* instances [[buffer(1)]],
    device metal::atomic_uint* bounds [[buffer(2)]]) {
    constexpr uint fields = sizeof(rhino_shading_bound) / sizeof(uint);
    const uint2 pixel = grid_position();
    const uint number = visibility.read(pixel).x;
    const uint area = number != 0U ? parts[instances[number - 1U].part].area : rhino_shading_absent;
    const bool together = metal::simd_min(area) == metal::simd_max(area);
    const uint2 low = metal::simd_min(pixel);
    const uint2 high = metal::simd_max(pixel);
    const uint covered = metal::simd_sum(1U);
    const auto record = [&] {
        device metal::atomic_uint* const row = bounds + area * fields;
        const uint2 first = together ? low : pixel;
        const uint2 last = together ? high : pixel;
        metal::atomic_fetch_min_explicit(row, first.x, metal::memory_order_relaxed);
        metal::atomic_fetch_min_explicit(row + 1, first.y, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(row + 2, last.x + 1U, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(row + 3, last.y + 1U, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(row + 4, together ? covered : 1U, metal::memory_order_relaxed);
    };
    (area != rhino_shading_absent && (!together || metal::simd_is_first())) ? record() : void();
}

[[kernel]] void rhino_shading_read(const metal::texture2d<uint, metal::access::read> visibility [[texture(0)]],
    const metal::texture2d<float, metal::access::write> positions [[texture(1)]],
    const metal::texture2d<uint, metal::access::write> slots [[texture(2)]],
    const metal::texture2d<float, metal::access::write> steps [[texture(3)]],
    const metal::texture2d<float, metal::access::write> frames [[texture(4)]],
    const device rhino_shading_part* parts [[buffer(0)]],
    const device rhino_shading_instance* instances [[buffer(1)]],
    constant rhino_shading_projection& projection [[buffer(2)]],
    constant rhino_shading_grid& grid [[buffer(3)]]) {
    const uint2 texel = grid_position();
    const uint2 pixel = uint2(grid.x, grid.y) + texel * grid.spacing + grid.spacing / 2U;
    const uint2 number = seen_at(visibility, grid, pixel);
    const auto surface_at = [&]() -> Seen_surface {
        const device rhino_shading_instance& instance = instances[number.x - 1U];
        const device rhino_shading_part& part = parts[instance.part];
        const auto corner = [&](const uint index) { return Placed_vertex::of(part, instance, projection, part.indices[3U * number.y + index]); };
        const Placed_vertex first = corner(0U);
        const Placed_vertex second = corner(1U);
        const Placed_vertex third = corner(2U);
        const metal::float3x3 materials(first.material, second.material, third.material);
        const Barycentric seen = Barycentric::of(metal::float3x4(first.clip, second.clip, third.clip), float2(pixel) + 0.5F, float2(texture_extent(visibility)));
        const metal::float2x3 step = seen.moved(materials);
        const metal::float2x2 across(step[0].xy, step[1].xy);
        const Tangent_plane plane = facing_plane(metal::cross(second.eye - first.eye, third.eye - first.eye),
            seen.at(metal::float3x3(first.normal, second.normal, third.normal)),
            seen.moved(metal::float3x3(first.eye, second.eye, third.eye)),
            across);
        const metal::float3x3 frame = basis(plane.outward);
        const float angle = metal::precise::atan2(metal::dot(plane.across, frame[1]), metal::dot(plane.across, frame[0])) * M_1_PI_F;
        const float handed = metal::copysign(1.0F, metal::dot(metal::cross(plane.down, plane.across), plane.outward));
        return {float4(seen.at(materials), 1.0F), part.slot, float4(across[0], across[1]), float4(2.0F * octahedral_position(plane.outward) - 1.0F, angle, handed)};
    };
    const Seen_surface surface = number.x != 0U ? surface_at() : Seen_surface{float4(0.0F), rhino_shading_absent, float4(0.0F), float4(0.0F)};
    store(positions, texel, surface.position);
    store(slots, texel, uint4(surface.slot));
    store(steps, texel, surface.step);
    store(frames, texel, surface.frame);
}

// --- [COMPOSITE]

namespace {

auto shown_at(constant rhino_shading_grid& grid,
    const metal::texture2d<uint, metal::access::read> visibility,
    const metal::depth2d<float, metal::access::read> depths,
    const uint2 extent,
    const float4 screen,
    const uint number,
    const float slack) -> Shown_texel {
    const float spacing(grid.spacing);
    const uint2 middle = uint2(grid.x, grid.y) + grid.spacing / 2U;
    const float2 texel = (screen.xy - float2(middle) - 0.5F) / spacing;
    const float depth = screen.z;
    const float2 low = metal::floor(texel);
    const float2 part = texel - low;
    const auto weight = [&](const uint2 corner) {
        const int2 at = int2(low) + int2(corner);
        const auto belongs = [&] {
            const uint2 read = middle + uint2(at) * grid.spacing;
            return seen_at(visibility, grid, read).x == number && metal::abs(depths.read(read) - depth) <= slack;
        };
        const float2 share = metal::select(1.0F - part, part, bool2(corner));
        return metal::all(at >= 0) && metal::all(at < int2(extent)) && belongs() ? metal::max(share.x * share.y, FLT_MIN) : 0.0F;
    };
    const float4 weights = screen.w > 0.0F ? float4(weight(uint2(0U)), weight(uint2(1U, 0U)), weight(uint2(0U, 1U)), weight(uint2(1U))) : float4(0.0F);
    const bool2 right(weights.y > weights.x, weights.w > weights.z);
    const float2 rows(metal::max(weights.x, weights.y), metal::max(weights.z, weights.w));
    const bool lower = rows.y > rows.x;
    const float2 best = low + float2(bool2(lower ? right.y : right.x, lower));
    return {((metal::all(weights > 0.0F) ? texel : best) + 0.5F) / float2(extent), metal::any(weights > 0.0F)};
}

auto channels_of(const uint map) -> uint { return map < 4U ? first_channels[map] : map < 8U ? middle_channels[map - 4U] : last_channels[map - 8U]; }

auto height_lane() -> uint {
    return unrolled<0, 4 * rhino_shading_most_maps>(uint(rhino_shading_absent), [](const int lane, const uint held) {
        const uint index = uint(lane);
        return as_type<metal::uchar4>(channels_of(index / 4U))[index % 4U] == material_property_coat_height ? index : held;
    });
}

template <uint... Map>
[[gnu::always_inline]] auto varied(material_texel texel, const metal::array<metal::texture2d<float>, rhino_shading_most_maps> maps, const Shown_texel shown, metal::integer_sequence<uint, Map...>)
    -> material_texel {
    constexpr metal::sampler smooth(metal::filter::linear, metal::address::clamp_to_edge);
    thread float* const lanes = reinterpret_cast<thread float*>(&texel);
    const auto fill = [&](const uint channel, const float value) { channel != 0xFFU ? void(lanes[channel] = value) : void(); };
    const auto vary = [&](const uint packed, const metal::texture2d<float> map) {
        const auto sampled = [&] {
            const metal::uchar4 channels = as_type<metal::uchar4>(packed);
            const float4 value = sampled_properties(map, smooth, shown.at, uint4(channels));
            fill(channels.x, value.x);
            fill(channels.y, value.y);
            fill(channels.z, value.z);
            fill(channels.w, value.w);
        };
        (packed != rhino_shading_absent && shown.found) ? sampled() : void();
    };
    (vary(channels_of(Map), maps[Map]), ...);
    return texel;
}

}

[[fragment]] float4 rhino_shading_composite(const Surface_varying in [[stage_in]],
    constant rhino_shading_lighting& lighting [[buffer(0)]],
    constant rhino_shading_result& result [[buffer(1)]],
    constant rhino_shading_camera& camera [[buffer(3)]],
    const metal::texture2d<uint, metal::access::read> visibility [[texture(0)]],
    const metal::depth2d<float, metal::access::read> depths [[texture(1)]],
    const metal::array<metal::texture2d<float>, rhino_shading_most_maps> maps [[texture(2)]]) {
    const metal::float2x3 eye(metal::dfdx(in.eye), metal::dfdy(in.eye));
    const metal::float2x3 material(metal::dfdx(in.material), metal::dfdy(in.material));
    const uint2 covered = metal::is_null_texture(maps[0]) ? uint2(1U) : texture_extent(maps[0]);
    const float4 screen = on_screen(in.shown, texture_extent(visibility));
    const float spacing = float(result.grid.spacing);
    const metal::float2x2 projected(metal::dfdx(screen.xy), metal::dfdy(screen.xy));
    const float2 gradient = float2(metal::dfdx(screen.z), metal::dfdy(screen.z)) * inverted(projected);
    const float slack = metal::fma(spacing + 1.0F, metal::dot(metal::abs(gradient), float2(1.0F)), 8.0F * FLT_EPSILON);
    const auto mapped = [&](const float2 offset) {
        const float2 delta = spacing * offset;
        return shown_at(result.grid, visibility, depths, covered, screen + float4(delta, metal::dot(gradient, delta), 0.0F), in.number.x, slack);
    };
    const Shown_texel shown = mapped(float2(0.0F));
    const bool clipped = has_planes && is_clipped(camera, in.planes, in.eye);
    clipped ? metal::discard_fragment() : void();
    const float3 toward = camera.projection.perspective > 0.0F ? -safe_normalize(in.eye) : float3(camera.toward);
    const Tangent_plane plane = facing_plane(metal::cross(eye[1], eye[0]), in.normal, eye, metal::float2x2(material[0].xy, material[1].xy));
    const float3 normal = plane.geometric_normal();
    const float cosine = metal::dot(normal, toward);
    const uint lane = height_lane();
    const float2 heights = result.depth * float2(result.heights);
    const bool raised = shown.found && result.unlit == 0U && lane != rhino_shading_absent && heights.y > heights.x && cosine > 0.0F;
    const float pixel = metal::max(metal::length(projected[0]), metal::length(projected[1])) / spacing;
    const metal::float2x3 axes = eye * inverted(projected) * spacing;
    const auto dual = Tangent_plane{axes[0], axes[1], normal}.dual_basis(normal);
    const auto height = [&](const float2 offset) {
        constexpr metal::sampler smooth(metal::filter::linear, metal::address::clamp_to_edge);
        const Shown_texel found = mapped(offset);
        return found.found ? result.depth * maps[lane / 4U].sample(smooth, found.at, metal::level(0.0F))[lane % 4U] : heights.x;
    };
    const auto sight = [&] {
        const float2 drift = toward * dual / metal::max(cosine, Lit_surface::grazing_cosine);
        const float2 offset = relief_offset(drift, heights, pixel, height);
        return mapped(offset).found ? offset : float2(0.0F);
    };
    const float2 offset = raised ? sight() : float2(0.0F);
    const Shown_texel met = raised ? mapped(offset) : shown;
    const material_texel texel = varied(result.texel, maps, met, metal::make_integer_sequence<uint, rhino_shading_most_maps>{});
    const auto lit = [&] {
        const Lit_surface at = lit_surface(texel, plane, toward, {}, false, result.depth);
        const float level = result.depth * texel.coat_height;
        const float3 point = raised ? in.eye + toward * (level / metal::max(cosine, Lit_surface::grazing_cosine)) : in.eye;
        const auto shadows = [&] {
            const Viewport_lighting sources{&lighting};
            const auto source = [&](const uint index) { return sources.light(index, point); };
            const auto sampled = [&](const float2 delta) { return height(offset + delta); };
            const Relief_profile profile{dual, normal, pixel, level, heights.y};
            return profile.transmission(Steps<rhino_shading_most_lights>(lighting.light_count), point, source, sampled);
        };
        const auto through = raised ? shadows() : metal::array<float, rhino_shading_most_lights>{};
        const Viewport_lighting around{&lighting, raised ? &through[0] : nullptr};
        return at.lit(Surroundings{around, around, point}, toward, 1.0F, lighting.white).radiance;
    };
    const float3 light = result.unlit != 0U ? texel.surface.base.rgb : lit();
    const float3 color = lighting.encoded != 0U ? srgb_encoded(light) : light;
    const float4 passed = texel.surface.transmission;
    const float held = metal::saturate(texel.surface.opacity * (1.0F - passed.a * luminance(passed.rgb)));
    return in.translucent != 0U ? float4(color * held, held) : float4(color, 1.0F);
}
