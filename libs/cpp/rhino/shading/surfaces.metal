#include <metal_stdlib>

#include "graphics/imaging/relief/sight.h"
#include "graphics/materials/scene.h"
#include "graphics/materials/texel.h"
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

#include "surfaces.h"
#include "surfaces.hxx"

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
using graphics::shading::sample_position;
using graphics::shading::Seen_lamp;
using graphics::shading::Surroundings;
using graphics::shading::Tangent_plane;

// --- [VALUES] --------------------------------------------------------------------------

constant metal::uint4 first_channels [[function_constant(rhino::shading::channels_constant)]];
constant metal::uint4 middle_channels [[function_constant(rhino::shading::channels_constant + 1U)]];
constant metal::uint4 last_channels [[function_constant(rhino::shading::channels_constant + 2U)]];
constant bool has_planes [[function_constant(rhino::shading::clipped_constant)]];
constant bool is_composited [[function_constant(rhino::shading::composited_constant)]];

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

// --- [GEOMETRY]

struct Barycentric {
    float2 weight;
    metal::float2x2 step;

    static auto of(const metal::float3x4 corners, const float2 pixel, const float2 size) -> Barycentric;

    auto at(const metal::float3x3 corners) const -> float3 { return corners[0] + weight.x * (corners[1] - corners[0]) + weight.y * (corners[2] - corners[0]); }

    auto moved(const metal::float3x3 corners) const -> metal::float2x3 { return metal::float2x3(corners[1] - corners[0], corners[2] - corners[0]) * step; }
};

// --- [LIGHT]

struct Viewport_lighting {
    constant rhino::shading::Lighting* held;
    const thread float* transmission = nullptr;

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const auto surrounded = [&] { return Environment{held->environment}.arriving(lobe); };
        return float3(held->ambient) + (metal::is_null_texture(held->environment.filtered) ? float3(0.0F) : surrounded());
    }

    auto light(const uint index, const float3 point) const -> Light {
        const rhino::shading::Light at = held->lights[index];
        const float3 offset = float3(at.position) - at.placed * point;
        const float distance = metal::length(offset);
        const float3 toward = safe_div(offset, float3(distance));
        const float cosine = -metal::dot(toward, float3(at.heading));
        const float spot = float(cosine >= at.edge) * metal::powr(metal::max(cosine, FLT_MIN), at.focus);
        const float fallen = safe_div(1.0F, metal::dot(float3(at.falloff), float3(1.0F, distance, distance * distance)), 1.0F);
        const float reached = spot * metal::mix(1.0F, fallen, at.placed);
        const bool sized = at.area > 0.0F;
        const float3 color(at.color);
        const float3 radiance = sized ? reached * metal::max(M_PI_F * distance * distance / at.area, 1.0F) * color : reached * color * float3(held->distant.radiance);
        return {with<&shading_light::shape, &shading_light::center, &shading_light::across, &shading_light::up, &shading_light::radiance>(
            held->distant, at.shape, sized ? at.position : packed_float3(toward), at.across, at.up, packed_float3(radiance))};
    }

    template <typename Response>
    auto received(const float3 point, const Mirror_lobe& lobe, const Response& response, const shading_fluorescence body = {}) const -> Received {
        return fold(Steps<rhino::shading::most_lights>(held->light_count), Received{}, [&](const uint index, const Received sum) {
            const float share = transmission != nullptr ? transmission[index] : 1.0F;
            const auto illuminated = [&] {
                const Light source = light(index, point);
                const Seen_lamp seen{float3(source.held.radiance), shading_lamp_source{}};
                const Lit met = metal::any(seen.radiance != 0.0F) ? source.received(point, lobe, response) : Lit{};
                return Received{sum.radiance + share * seen.lit(met.answered, response.metamerism), sum.glow + share * seen.fluoresced(body, met.passed)};
            };
            return share > 0.0F ? illuminated() : sum;
        });
    }
};

// --- [PIXELS]

struct Shown_texel {
    float2 at;
    float2 offset;
    bool found;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto inverted(const metal::float2x2 held) -> metal::float2x2 { return metal::float2x2(float2(held[1].y, -held[0].y), float2(-held[1].x, held[0].x)) * safe_div(1.0F, metal::determinant(held)); }

auto Barycentric::of(const metal::float3x4 corners, const float2 pixel, const float2 size) -> Barycentric {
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

auto from_eye(const device rhino::shading::Instance& instance, constant rhino::shading::Projection& projection, const float3 position) -> float3 {
#pragma METAL fp math_mode(safe)
    const float3 away = (float3(instance.origin) - float3(projection.eye)) + (float3(instance.rest) - float3(projection.rest));
    return transform(instance.axes) * position + away;
}

auto placed_normal(const packed_float3x3 stated, const float3 normal) -> float3 {
    const metal::float3x3 axes = transform(stated);
    const metal::float3x3 cofactor(metal::cross(axes[1], axes[2]), metal::cross(axes[2], axes[0]), metal::cross(axes[0], axes[1]));
    return metal::copysign(1.0F, metal::dot(axes[0], cofactor[0])) * (cofactor * normal);
}

auto placed_material(const device rhino::shading::Part& part, const uint index, const float3 position) -> float3 {
    return transform(part.material_axes) * (part.coordinates != nullptr ? float3(part.coordinates[index]) : position) + float3(part.material_origin);
}

auto facing_plane(const float3 outward, const float3 stated, const metal::float2x3 eye, const metal::float2x2 material) -> Tangent_plane {
    const float3 smooth = safe_normalize(stated);
    const float3 normal = metal::any(smooth != 0.0F) ? smooth : safe_normalize(outward);
    const metal::float2x3 axes = eye * inverted(material);
    const auto flat = [&](const float3 axis) { return axis - metal::dot(axis, normal) * normal; };
    return {flat(axes[0]), flat(axes[1]), normal};
}

auto is_clipped(const device rhino::shading::Camera& camera, const uint planes, const float3 eye) -> bool {
    constexpr uint width = rhino::shading::planes_per_mask;
    const device auto* const equations = reinterpret_cast<const device rhino::shading::Plane*>(&camera + 1);
    const auto test = [&](const uint first, const uint mask) {
        const auto cut = [&](const uint, const uint2 held) {
            const rhino::shading::Plane plane = equations[first + metal::ctz(held.x)];
            const float above = metal::dot(float4(plane.equation), float4(eye, 1.0F));
            return uint2(held.x & (held.x - 1U), uint(above > 0.0F && above < plane.depth));
        };
        return fold(Steps<width>(metal::popcount(mask)), uint2(mask, 0U), cut, [](const uint2 held) { return held.y == 0U; }).y != 0U;
    };
    const auto listed = [&] {
        const uint count = (camera.plane_count - 1U) / width + 1U;
        const device auto* const masks = reinterpret_cast<const device uint*>(equations + camera.plane_count) + size_t(planes - 1U) * count;
        const auto block = [&](const uint index, const bool) { return test(index * width, masks[index]); };
        return fold(Steps<UINT_MAX / width + 1U>(count), false, block, [](const bool cut) { return !cut; });
    };
    return camera.plane_count <= width ? test(0U, planes) : listed();
}

auto seen_at(const metal::texture2d<uint, metal::access::read> visibility, constant rhino::shading::Grid& grid, const uint2 pixel) -> uint2 {
    const uint2 number = grid.instances != 0U && metal::all(pixel < texture_extent(visibility)) ? visibility.read(pixel).xy : uint2(0U);
    return number.x <= grid.instances ? number : uint2(0U);
}

auto shown_at(constant rhino::shading::Grid& grid,
    const metal::texture2d<uint, metal::access::read> visibility,
    const metal::depth2d<float, metal::access::read> depths,
    const uint2 extent,
    const float4 screen,
    const uint number,
    const float slack,
    const float2 offset) -> Shown_texel {
    const float spacing(grid.spacing);
    const uint2 middle = uint2(grid.x, grid.y) + grid.spacing / 2U;
    const float2 texel = (screen.xy - sample_position(middle)) / spacing;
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
        return metal::all(at >= 0 && at < int2(extent)) && belongs() ? metal::max(share.x * share.y, FLT_MIN) : 0.0F;
    };
    const auto corner_of = [](const int lane) { return uint2(uint(lane) & 1U, uint(lane) >> 1U); };
    const bool inside = grid.instances != 0U && screen.w > 0.0F && metal::all(low >= -1.0F && low < float2(extent));
    const float4 weights = inside ? lanes_of<4, float>([&](const int lane) { return weight(corner_of(lane)); }) : float4(0.0F);
    const float2 best = low + float2(corner_of(highest_lane(weights)));
    return {((metal::all(weights > 0.0F) ? texel : best) + 0.5F) / float2(extent), offset, metal::any(weights > 0.0F)};
}

auto channels_of(const uint map) -> uint { return metal::array<uint4, rhino::shading::channel_groups>{{first_channels, middle_channels, last_channels}}[map / 4U][map % 4U]; }

auto height_lane() -> uint {
    return unrolled<0, 4 * rhino_shading_most_maps>(uint(rhino_shading_unused_lane), [](const int lane, const uint held) {
        const uint index = uint(lane);
        return as_type<metal::uchar4>(channels_of(index / 4U))[index % 4U] == material_property_coat_height ? index : held;
    });
}

[[gnu::always_inline]] auto varied(material_texel texel, const metal::array<metal::texture2d<float>, rhino_shading_most_maps> maps, const Shown_texel shown) -> material_texel {
    thread float* const lanes = reinterpret_cast<thread float*>(&texel);
    const auto fill = [&](const uint channel, const float value) { channel != rhino_shading_unused_lane ? void(lanes[channel] = value) : void(); };
    const auto vary = [&](const uint packed, const metal::texture2d<float> map) {
        const auto sampled = [&] {
            const metal::uchar4 channels = as_type<metal::uchar4>(packed);
            const float4 value = sampled_properties(map, unit_linear, shown.at, uint4(channels));
            [&]<int... Lane>(metal::integer_sequence<int, Lane...>) __attribute__((always_inline)) { (fill(channels[Lane], value[Lane]), ...); }(metal::make_integer_sequence<int, 4>{});
        };
        packed != UINT_MAX ? sampled() : void();
    };
    const auto read = [&]<uint... Map>(metal::integer_sequence<uint, Map...>) __attribute__((always_inline)) { (vary(channels_of(Map), maps[Map]), ...); };
    shown.found ? read(metal::make_integer_sequence<uint, rhino_shading_most_maps>{}) : void();
    return texel;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [VISIBILITY]

[[vertex]] auto rhino_shading_surface(const device rhino::shading::Part* parts [[buffer(0)]],
    const device rhino::shading::Instance* instances [[buffer(1)]],
    const device rhino::shading::Visible* rows [[buffer(2)]],
    constant rhino::shading::Camera& camera [[buffer(3)]],
    const device rhino::shading::Instance* shown_instances [[buffer(4), function_constant(is_composited)]],
    constant rhino::shading::Projection& shown_projection [[buffer(5), function_constant(is_composited)]],
    const uint corner [[vertex_id]],
    const uint row [[instance_id]]) -> Surface_varying {
    const rhino::shading::Visible visible = rows[row];
    const device rhino::shading::Instance& instance = instances[visible.instance];
    const device rhino::shading::Part& part = parts[instance.part];
    const uint index = is_composited ? corner : part.indices[3U * part.first_triangle + corner];
    const rhino::shading::Vertex point = part.vertices[index];
    const float3 position(point.position);
    const float3 eye = from_eye(instance, camera.projection, position);
    const auto shown = [&] { return shown_projection.to_clip * float4(from_eye(shown_instances[visible.shown - 1U], shown_projection, position), 1.0F); };
    const uint2 number = is_composited ? uint2(visible.shown, 0U) : uint2(visible.instance + 1U, part.first_triangle + corner / 3U);
    return {
        camera.projection.to_clip * float4(eye, 1.0F),
        eye,
        is_composited ? placed_normal(instance.axes, float3(point.normal)) : float3(0.0F),
        is_composited ? placed_material(part, index, position) : float3(0.0F),
        is_composited ? shown() : float4(0.0F),
        number,
        visible.planes,
        part.translucent
    };
}

[[fragment]] auto rhino_shading_visibility(const Surface_varying in [[stage_in]], const device rhino::shading::Camera& camera [[buffer(3)]]) -> uint2 {
    const bool clipped = has_planes && is_clipped(camera, in.planes, in.eye);
    clipped ? metal::discard_fragment() : void();
    return in.number;
}

[[kernel]] auto rhino_shading_bounds(const metal::texture2d<uint, metal::access::read> visibility [[texture(0)]],
    const device rhino::shading::Part* parts [[buffer(0)]],
    const device rhino::shading::Instance* instances [[buffer(1)]],
    device rhino::shading::Bound* bounds [[buffer(2)]]) -> void {
    const uint2 pixel = grid_position();
    const uint number = visibility.read(pixel).x;
    const uint area = number != 0U ? parts[instances[number - 1U].part].area : rhino_shading_no_slot;
    const bool merged = metal::simd_all(area == metal::simd_broadcast_first(area)) && area != rhino_shading_no_slot;
    const uint2 first = merged ? metal::simd_min(pixel) : pixel;
    const uint2 last = merged ? metal::simd_max(pixel) : pixel;
    const uint covered = merged ? metal::simd_sum(1U) : 1U;
    const auto record = [&] {
        device rhino::shading::Bound& row = bounds[area];
        metal::atomic_fetch_min_explicit(&row.left, first.x, metal::memory_order_relaxed);
        metal::atomic_fetch_min_explicit(&row.top, first.y, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(&row.right, last.x + 1U, metal::memory_order_relaxed);
        metal::atomic_fetch_max_explicit(&row.bottom, last.y + 1U, metal::memory_order_relaxed);
        metal::atomic_fetch_add_explicit(&row.pixels, covered, metal::memory_order_relaxed);
    };
    (area != rhino_shading_no_slot && (!merged || metal::simd_is_first())) ? record() : void();
}

[[kernel]] auto rhino_shading_read(const metal::texture2d<uint, metal::access::read> visibility [[texture(0)]],
    const metal::texture2d<float, metal::access::write> positions [[texture(1)]],
    const metal::texture2d<uint, metal::access::write> slots [[texture(2)]],
    const metal::texture2d<float, metal::access::write> steps [[texture(3)]],
    const metal::texture2d<float, metal::access::write> frames [[texture(4)]],
    const device rhino::shading::Part* parts [[buffer(0)]],
    const device rhino::shading::Instance* instances [[buffer(1)]],
    constant rhino::shading::Projection& projection [[buffer(2)]],
    constant rhino::shading::Grid& grid [[buffer(3)]]) -> void {
    const uint2 texel = grid_position();
    const uint2 pixel = uint2(grid.x, grid.y) + texel * grid.spacing + grid.spacing / 2U;
    const uint2 number = seen_at(visibility, grid, pixel);
    const auto write = [&](const uint slot, const float4 position, const float4 step, const float4 frame) {
        write_bound(slots, uint4(slot), texel);
        write_bound(positions, position, texel);
        write_bound(steps, step, texel);
        write_bound(frames, frame, texel);
    };
    const auto surface_at = [&]<uint... Corner>(metal::integer_sequence<uint, Corner...>) __attribute__((always_inline)) {
        const device rhino::shading::Instance& instance = instances[number.x - 1U];
        const device rhino::shading::Part& part = parts[instance.part];
        const uint3 triangle(part.indices[3U * number.y + Corner]...);
        const metal::float3x3 points(float3(part.vertices[triangle[Corner]].position)...);
        const metal::float3x3 eyes(from_eye(instance, projection, points[Corner])...);
        const metal::float3x4 clips((projection.to_clip * float4(eyes[Corner], 1.0F))...);
        const metal::float3x3 materials(placed_material(part, triangle[Corner], points[Corner])...);
        const Barycentric seen = Barycentric::of(clips, sample_position(pixel), float2(texture_extent(visibility)));
        const metal::float2x3 step = seen.moved(materials);
        const metal::float2x2 across(step[0].xy, step[1].xy);
        const auto frame_at = [&] {
            const metal::float3x3 normals(float3(part.vertices[triangle[Corner]].normal)...);
            const Tangent_plane plane = facing_plane(metal::cross(eyes[1] - eyes[0], eyes[2] - eyes[0]), placed_normal(instance.axes, seen.at(normals)), seen.moved(eyes), across);
            const metal::float3x3 frame = basis(plane.outward);
            const float angle = metal::precise::atan2(metal::dot(plane.across, frame[1]), metal::dot(plane.across, frame[0])) * M_1_PI_F;
            const float handed = metal::copysign(1.0F, metal::dot(metal::cross(plane.down, plane.across), plane.outward));
            return float4(2.0F * octahedral_position(plane.outward) - 1.0F, angle, handed);
        };
        write(part.slot, float4(seen.at(materials), 1.0F), float4(across[0], across[1]), metal::is_null_texture(frames) ? float4(0.0F) : frame_at());
    };
    number.x != 0U ? surface_at(metal::make_integer_sequence<uint, 3>{}) : write(rhino_shading_no_slot, float4(0.0F), float4(0.0F), float4(0.0F));
}

// --- [COMPOSITE]

[[fragment]] auto rhino_shading_composite(const Surface_varying in [[stage_in]],
    constant rhino::shading::Lighting& lighting [[buffer(0)]],
    constant rhino::shading::Result& result [[buffer(1)]],
    const device rhino::shading::Camera& camera [[buffer(3)]],
    const metal::texture2d<uint, metal::access::read> visibility [[texture(0)]],
    const metal::depth2d<float, metal::access::read> depths [[texture(1)]],
    const metal::array<metal::texture2d<float>, rhino_shading_most_maps> maps [[texture(2)]]) -> float4 {
    const metal::float2x3 eye(metal::dfdx(in.eye), metal::dfdy(in.eye));
    const metal::float2x3 material(metal::dfdx(in.material), metal::dfdy(in.material));
    const uint2 covered = metal::is_null_texture(maps[0]) ? uint2(1U) : texture_extent(maps[0]);
    const float4 screen = on_screen(in.shown, texture_extent(visibility));
    const float spacing = float(result.grid.spacing);
    const metal::float2x2 projected(metal::dfdx(screen.xy), metal::dfdy(screen.xy));
    const metal::float2x2 unprojected = inverted(projected);
    const float2 gradient = float2(metal::dfdx(screen.z), metal::dfdy(screen.z)) * unprojected;
    const bool clipped = has_planes && is_clipped(camera, in.planes, in.eye);
    clipped ? metal::discard_fragment() : void();
    const float slack = metal::fma(spacing + 1.0F, metal::dot(metal::abs(gradient), float2(1.0F)), 8.0F * FLT_EPSILON);
    const auto mapped = [&](const float2 offset) {
        const float2 delta = spacing * offset;
        return shown_at(result.grid, visibility, depths, covered, screen + float4(delta, metal::dot(gradient, delta), 0.0F), in.number.x, slack, offset);
    };
    const Shown_texel shown = mapped(float2(0.0F));
    const float3 toward = camera.projection.perspective > 0.0F ? -safe_normalize(in.eye) : float3(camera.toward);
    const Tangent_plane plane = facing_plane(metal::cross(eye[1], eye[0]), in.normal, eye, metal::float2x2(material[0].xy, material[1].xy));
    const float3 normal = plane.geometric_normal();
    const float cosine = metal::dot(normal, toward);
    const float grazing = metal::max(cosine, Lit_surface::grazing_cosine);
    const uint lane = height_lane();
    const float2 heights = result.depth * float2(result.heights);
    const bool raised = shown.found && result.unlit == 0U && lane != rhino_shading_unused_lane && heights.y > heights.x && cosine > 0.0F;
    const float pixel = metal::max(metal::length(projected[0]), metal::length(projected[1])) / spacing;
    const metal::float2x3 axes = eye * unprojected * spacing;
    const auto dual = Tangent_plane{axes[0], axes[1], normal}.dual_basis(normal);
    const auto height = [&](const float2 offset) {
        const Shown_texel found = mapped(offset);
        return found.found ? result.depth * maps[lane / 4U].sample(unit_linear, found.at, metal::level(0.0F))[lane % 4U] : heights.x;
    };
    const auto sight = [&] {
        const Shown_texel found = mapped(relief_offset(toward * dual / grazing, heights, pixel, height));
        return found.found ? found : shown;
    };
    const Shown_texel met = raised ? sight() : shown;
    const material_texel texel = varied(result.texel, maps, met);
    const auto lit = [&] {
        const Lit_surface at = lit_surface(texel, plane, toward, {}, false, result.depth);
        const float level = result.depth * texel.coat_height;
        const float3 point = raised ? in.eye + toward * (level / grazing) : in.eye;
        const auto shadows = [&] {
            const auto source = [&](const uint index) { return Viewport_lighting{&lighting}.light(index, point); };
            const auto sampled = [&](const float2 delta) { return height(met.offset + delta); };
            const Relief_profile profile{dual, normal, pixel, level, heights.y};
            return profile.transmission(Steps<rhino::shading::most_lights>(lighting.light_count), point, source, sampled);
        };
        const auto through = raised ? shadows() : metal::array<float, rhino::shading::most_lights>{};
        const Viewport_lighting around{&lighting, raised ? &through[0] : nullptr};
        return at.lit(Surroundings{around, around, point}, toward, 1.0F, lighting.white).radiance;
    };
    const float3 light = result.unlit != 0U ? texel.surface.base.rgb : lit();
    const float3 color = lighting.encoded != 0U ? srgb_encoded(light) : light;
    const float4 passed = texel.surface.transmission;
    const float held = metal::saturate(texel.surface.opacity * (1.0F - passed.a * luminance(passed.rgb)));
    return in.translucent != 0U ? float4(color * held, held) : float4(color, 1.0F);
}
