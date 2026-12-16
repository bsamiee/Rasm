#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/particles.h"
#include "graphics/effects/viewport_operations.h"
#include "graphics/shading/color.h"
#include "graphics/shading/primitives.h"
#include "simulation/particle_flow.h"

#pragma METAL fp math_mode(relaxed)

// --- [CONSTANTS] -----------------------------------------------------------------------

constant bool ribbon_planar [[function_constant(0)]];
constant bool ribbon_volume [[function_constant(1)]];
constant uint image_pairing [[function_constant(2)]];

// --- [MODELS] --------------------------------------------------------------------------

struct Layer_particle {
    float4 position [[position]];
    float2 local;
    half4 color;
    float softness [[flat]];
};

struct Image_particle {
    float4 point;
    float4 ink;
};

struct Image_endpoint {
    float2 uv;
    bool visible;
};

struct Ribbon_sample {
    float4 point;
    float4 side;
};

struct Ribbon_section {
    float4 clip;
    float4 offset;
};

static_assert(sizeof(Image_particle) == 32U);
static_assert(sizeof(Ribbon_sample) == 32U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto particle_quad(const uint index) -> float2 { return float2(index & 1U, index >> 1U) * 2.0F - 1.0F; }

static inline auto particle_coordinate(const float2 p, const float2 extent) -> float4 { return float4((p / extent - 0.5F) * float2(2.0F, -2.0F), 0.0F, 1.0F); }

static inline auto particle_image_sample(const metal::texture2d<float> image, const float2 uv, const float2 spacing) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto tap = [&](const float2 corner) { return image.sample(linear, uv + spacing * corner); };
    return 0.25F * (tap(float2(-1.0F)) + tap(float2(1.0F, -1.0F)) + tap(float2(-1.0F, 1.0F)) + tap(float2(1.0F)));
}

static inline auto image_particle_uv(const uint slot, const uint2 lattice) -> float2 { return (float2(slot % lattice.x, slot / lattice.x) + 0.5F) / float2(lattice); }

static inline auto image_position_key(const float2 position) -> uint {
    const uint2 packed = uint2(metal::saturate(position) * 32767.0F);
    const uint2 groups = (packed | (packed << 8U)) & 0x00FF00FFU;
    const uint2 nibbles = (groups | (groups << 4U)) & 0x0F0F0F0FU;
    const uint2 pairs = (nibbles | (nibbles << 2U)) & 0x33333333U;
    const uint2 alternating = (pairs | (pairs << 1U)) & 0x55555555U;
    return 1U + (alternating.x | (alternating.y << 1U));
}

static inline auto image_luminance_key(const float4 color) -> uint {
    const float luminance = straight_luma(color);
    const uint word = as_type<uint>(metal::isfinite(luminance) ? luminance : 0.0F);
    const uint ordered = word ^ ((word & 0x80000000U) == 0U ? 0x80000000U : ~0U);
    return metal::max(1U, ordered >> 1U);
}

static inline auto image_covered_count(const device uint2* const points, const uint slots) -> uint {
    const auto search = [&](const auto& self, const uint count, const uint step) -> uint {
        const uint candidate = count + step;
        const uint covered = candidate <= slots && points[candidate - 1U].x != 0U ? candidate : count;
        return step > 1U ? self(self, covered, step >> 1U) : covered;
    };
    return search(search, 0U, slots);
}

static inline auto image_rank(const uint index, const uint count, const uint total) -> uint { return uint(((ulong(index) * 2UL + 1UL) * count) / (2UL * total)); }

static inline auto ribbon_side(const float3 side, const float3 old_tangent, const float3 tangent) -> float3 {
    const float3 axis = metal::cross(old_tangent, tangent);
    const float cosine = metal::dot(old_tangent, tangent);
    const float3 turn = metal::cross(axis, side);
    const float3 carried = cosine > -0.9999F ? side + turn + metal::cross(axis, turn) / (1.0F + cosine) : side;
    const float3 projected = safe_normalize(carried - tangent * metal::dot(carried, tangent));
    return metal::any(projected != 0.0F) ? projected : ribbon_volume ? viewport::across(tangent) : float3(-tangent.y, tangent.x, 0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void image_particle_keys(const metal::texture2d<float> source [[texture(0)]],
    const metal::texture2d<float> target [[texture(1)]],
    device uint2* const keys [[buffer(0)]],
    constant uint4& lattices [[buffer(1)]],
    constant shader_image_placement& bounds [[buffer(2)]],
    constant uint4& ordering [[buffer(3)]],
    constant float4& settings [[buffer(4)]],
    const uint index [[thread_position_in_grid]]) {
    const bool first = index < ordering.x;
    const uint slot = index % ordering.x;
    const uint2 lattice = first ? lattices.xy : lattices.zw;
    const auto key = [&]() {
        const float2 uv = image_particle_uv(slot, lattice);
        const float2 area = 0.25F / float2(lattice);
        const float4 color = first ? particle_image_sample(source, uv, area) : particle_image_sample(target, uv, area);
        const float4 fit = first ? bounds.source : bounds.target;
        return color.a > settings.z ? (ordering.y == 0U ? image_position_key((fit.xy + uv * fit.zw) / settings.xy) : image_luminance_key(color)) : 0U;
    };
    keys[index] = uint2(slot < lattice.x * lattice.y ? key() : 0U, slot);
}

[[kernel]] void image_particle_coverage(const device uint2* const keys [[buffer(0)]],
    constant uint4& ordering [[buffer(1)]],
    device uint4& draw [[buffer(2)]],
    device uint2& counts [[buffer(3)]],
    device metal::packed_uint3* const dispatch [[buffer(4)]]) {
    const uint2 covered = uint2(image_covered_count(keys, ordering.x), image_covered_count(keys + ordering.x, ordering.x));
    const uint total = metal::max(covered.x, covered.y);
    counts = covered;
    draw = uint4(ordering.z, total, 0U, 0U);
    dispatch[0] = metal::packed_uint3(metal::max(1U, total), 1U, 1U);
    dispatch[1] = metal::packed_uint3(ordering.w, 1U, 1U);
}

[[kernel]] void image_particles(const metal::texture2d<float> source [[texture(0)]],
    const metal::texture2d<float> target [[texture(1)]],
    device Image_particle* const particles [[buffer(0)]],
    constant uint4& lattices [[buffer(1)]],
    constant shader_image_placement& bounds [[buffer(2)]],
    constant float4& motion [[buffer(3)]],
    constant uint2& parameters [[buffer(4)]],
    const device uint2* const correspondence [[buffer(5)]],
    const uint index [[thread_position_in_grid]]) {
    const bool covering = shader_image_pairing(image_pairing) == shader_image_pairing_covered;
    const uint slots = parameters.x;
    const uint2 counts = covering ? correspondence[2U * slots + sizeof(uint4) / sizeof(uint2)] : uint2(0U);
    const uint total = metal::max(counts.x, counts.y);
    const auto covered = [&]() {
        const auto point = [&](const uint offset, const uint count, const uint2 lattice) -> Image_endpoint {
            const uint rank = count != 0U ? image_rank(index, count, total) : 0U;
            return count != 0U ? Image_endpoint{image_particle_uv(correspondence[offset + rank].y, lattice), image_rank(rank, total, count) == index} : Image_endpoint{float2(-1.0F), false};
        };
        return metal::array<Image_endpoint, 2>{point(0U, counts.x, lattices.xy), point(slots, counts.y, lattices.zw)};
    };
    const auto authored = [&]() {
        const float4 pair = reinterpret_cast<const device float4*>(correspondence)[index];
        return metal::array<Image_endpoint, 2>{Image_endpoint{pair.xy, pair.x >= 0.0F}, Image_endpoint{pair.zw, pair.z >= 0.0F}};
    };
    const auto aligned = [&]() {
        const Image_endpoint endpoint{image_particle_uv(index, lattices.xy), true};
        return metal::array<Image_endpoint, 2>{endpoint, endpoint};
    };
    const auto endpoints_of = [&]() -> metal::array<Image_endpoint, 2> {
        switch (shader_image_pairing(image_pairing)) {
        case shader_image_pairing_aligned:
            return aligned();
        case shader_image_pairing_covered:
            return covered();
        case shader_image_pairing_authored:
            return authored();
        }
    };
    const auto evaluate = [&]() -> Image_particle {
        const auto endpoints = endpoints_of();
        const float2 from = endpoints[0].uv;
        const float2 to = endpoints[1].uv;
        const float2 first = from.x >= 0.0F ? bounds.source.xy + from * bounds.source.zw : bounds.target.xy + to * bounds.target.zw;
        const float2 second = to.x >= 0.0F ? bounds.target.xy + to * bounds.target.zw : first;
        const float progress = motion.x;
        const float movement = metal::sinpi(progress);
        const float along = metal::smoothstep(0.0F, 1.0F, progress);
        const float2 path_uv = from.x >= 0.0F && to.x >= 0.0F ? metal::mix(from, to, along) : metal::max(from, to);
        const float excursion = motion.y * movement;
        const float2 displacement = excursion != 0.0F ? particle_curl(path_uv, 0.12F, parameters.y) * excursion : float2(0.0F);
        const auto from_ink = [&]() { return endpoints[0].visible ? particle_image_sample(source, from, 0.25F / float2(lattices.xy)) : float4(0.0F); };
        const auto to_ink = [&]() { return endpoints[1].visible ? particle_image_sample(target, to, 0.25F / float2(lattices.zw)) : float4(0.0F); };
        const float4 ink = progress == 0.0F ? from_ink() : progress == 1.0F ? to_ink() : metal::mix(from_ink(), to_ink(), progress);
        const float radius = motion.z * (1.0F - motion.w * (1.0F - movement));
        return {float4(metal::mix(first, second, along) + displacement, radius, 0.0F), ink};
    };
    particles[index] = !covering || index < total ? evaluate() : Image_particle{float4(0.0F), float4(0.0F)};
}

[[vertex]] auto image_particles_vertex(
    const device Image_particle* const particles [[buffer(0)]], constant float2& extent [[buffer(1)]], const uint vertex_id [[vertex_id]], const uint index [[instance_id]]) -> Layer_particle {
    const float2 local = particle_quad(vertex_id);
    const device Image_particle& particle = particles[index];
    return Layer_particle{particle_coordinate(particle.point.xy + local * particle.point.z, extent), local, half4(particle.ink), 0.28F};
}

[[fragment]] auto image_particles_ink(const Layer_particle in [[stage_in]]) -> half4 {
    const float distance = metal::length(in.local);
    return in.color * half(1.0F - metal::smoothstep(1.0F - metal::max(in.softness, metal::fwidth(distance)), 1.0F, distance));
}

[[vertex]] auto celebration_burst(constant float4& layout [[buffer(0)]],
    constant float4& launch [[buffer(1)]],
    constant float4& shape [[buffer(2)]],
    constant float4& motion [[buffer(3)]],
    const device float4* const colors [[buffer(4)]],
    constant uint2& palette [[buffer(5)]],
    const uint vertex_id [[vertex_id]],
    const uint index [[instance_id]]) -> Layer_particle {
    const float4 random = unit_draws(int4(as_type<int>(index), 0, 0, 0), palette.y);
    const float time = motion.x;
    const float age = motion.y;
    const float2 origin = layout.xy * layout.zw;
    const float2 flight = bearing(-M_PI_2_F + (random.x - 0.5F) * launch.y) * (launch.x * (1.0F - shape.w * random.y));
    const float facing = metal::cospi(random.y + (3.0F + 5.0F * random.z) * time);
    const float rotation_angle = math_tau * (random.z + random.w * time);
    const float2 local = particle_quad(vertex_id);
    const float2 size = float2(shape.y * metal::max(metal::abs(facing), 0.08F), 1.0F) * (shape.x * (1.0F + shape.z * (random.w - 0.5F)));
    const float2 travel = flight + float2(metal::sinpi(time * 9.0F + random.x) * launch.w, launch.z);
    const bool reduced = motion.w != 0.0F;
    const float2 center = reduced ? origin : origin + travel;
    const float2 displacement = reduced ? local * shape.x * 2.0F : rotation(rotation_angle) * (local * size);
    const float4 ink = colors[index % palette.x];
    const float brightness = reduced ? 1.0F : metal::mix(0.6F, 1.0F, metal::abs(facing));
    const float alpha = motion.z < 1.0F ? 1.0F - metal::smoothstep(motion.z, 1.0F, age) : 1.0F;
    return Layer_particle{particle_coordinate(center + displacement, layout.zw), local, half4(premultiply(ink * float4(float3(brightness), 1.0F), alpha)), 0.12F};
}

[[fragment]] auto celebration_paper(const Layer_particle in [[stage_in]]) -> half4 {
    const float edge = metal::max(metal::abs(in.local.x), metal::abs(in.local.y));
    return in.color * half(1.0F - metal::smoothstep(1.0F - metal::max(in.softness, metal::fwidth(edge)), 1.0F, edge));
}

[[kernel]] void curl_ribbons_step(device Ribbon_sample* const history [[buffer(0)]],
    const device uint4& head [[buffer(1)]],
    constant uint4& settings [[buffer(2)]],
    constant shader_ribbon_domain& bounds [[buffer(3)]],
    constant shader_scatter& starts [[buffer(4)]],
    const metal::texture2d<float> planar [[texture(0), function_constant(ribbon_planar)]],
    const metal::texture3d<float> volume [[texture(0), function_constant(ribbon_volume)]],
    const metal::texture2d<half> guide [[texture(1)]],
    const uint index [[thread_position_in_grid]]) {
    const uint length = settings.x;
    const uint start = index * length;
    const uint last = head.x;
    const bool empty = head.y == 0U;
    const auto birth = [&](const uint phase) __attribute__((always_inline)) -> Ribbon_sample {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const metal_scatter_parameters elements = starts.elements;
        const float2 viewport = bounds.viewport;
        const float side = metal::min(viewport.x, viewport.y);
        const float2 half_extent = 0.5F * viewport / side;
        const float rank = unit_draws(pcg(uint3(index, settings.y, phase))).x;
        const int level = metal::min(int(-0.5F * metal::fast::log2(rank)), int(elements.levels) - 1);
        const Scatter_lattice lattice = scatter_lattice(elements, level);
        const float2 minimum = metal::ceil((-half_extent - lattice.origin) / lattice.cell - 0.5F);
        const float2 maximum = metal::floor((half_extent - lattice.origin) / lattice.cell - 0.5F);
        const uint2 cells = uint2(metal::max(1.0F, maximum - minimum + 1.0F));
        const ulong slots = ulong(cells.x) * ulong(cells.y);
        const ulong slot = ((ulong(index) * slots) / settings.z + branch(settings.y, phase)) % slots;
        const int2 cell = int2(minimum) + int2(uint2(uint(slot % cells.x), uint(slot / cells.x)));
        const Coverage_place frame{float4(0.0F, 0.0F, viewport), float2(0.0F), 1.0F, bounds.encoding, guide};
        const auto sampled = [&](const float2 point) { return metal::is_null_texture(guide) ? half4(0.0H) : guide.sample(linear, point / viewport); };
        const Scattered element = scatter_element(elements, lattice, cell, 0.0F, scatter_reader(starts, frame, sampled));
        const float2 uv = element.site * side / viewport + 0.5F;
        const float gain = metal::all(uv >= 0.0F && uv < 1.0F) ? element.gain * element.share : 0.0F;
        const float3 position = bounds.minimum.xyz + float3(uv, element.draw.w) * bounds.extent.xyz;
        return {float4(position, -gain), float4(0.0F, 0.0F, 0.0F, safe_div(element.size, elements.size.value))};
    };
    const auto first = [&] {
        const Ribbon_sample sample = birth(0U);
        history[start + last] = sample;
        return sample;
    };
    const Ribbon_sample before = empty ? first() : history[start + last];
    const float3 low = bounds.minimum.xyz;
    const float3 extent = bounds.extent.xyz;
    const float interval = bounds.extent.w;
    const auto velocity = [&](const float3 p) {
        const float3 position = metal::clamp(p - low, 0.0F, extent);
        const float3 value = ribbon_volume ? particle_flow_sample(volume, position / extent).xyz : float3(particle_flow_sample(planar, position.xy / extent.xy).xy, 0.0F);
        return metal::select(float3(0.0F), value, metal::isfinite(value)) * extent;
    };
    const auto curl = [&](const float3 p) { return float3(particle_curl(p.xy, bounds.minimum.w, settings.y) * metal::min(extent.x, extent.y), 0.0F); };
    const float3 next = ribbon_planar || ribbon_volume ? particle_flow_step(before.point.xyz, interval, velocity) : particle_flow_step(before.point.xyz, interval, curl);
    const float3 relative = next - low;
    const bool inside = before.point.w != 0.0F && metal::all((relative.xy >= 0.0F) & (relative.xy < extent.xy)) && (!ribbon_volume || (relative.z >= 0.0F && relative.z < extent.z));
    const auto continued = [&]() -> Ribbon_sample {
        const float3 tangent = safe_normalize(next - before.point.xyz);
        const auto prior = [&]() { return history[start + (last + length - 1U) % length].point.xyz; };
        const float3 old_tangent = head.y > 1U && before.point.w > 0.0F ? safe_normalize(before.point.xyz - prior()) : float3(0.0F);
        const float gain = metal::abs(before.point.w);
        return {float4(next, metal::any(tangent != 0.0F) ? gain : -gain), float4(ribbon_side(before.side.xyz, old_tangent, tangent), before.side.w)};
    };
    history[start + (last + 1U) % length] = inside ? continued() : birth(head.z + 1U);
}

[[kernel]] void curl_ribbons_advance(device uint4& head [[buffer(0)]], constant uint4& settings [[buffer(1)]], device uint4& draw [[buffer(2)]]) {
    const uint valid = metal::min(settings.x, metal::max(1U, head.y) + 1U);
    head = uint4((head.x + 1U) % settings.x, valid, head.z + 1U, 0U);
    draw = uint4((valid - 1U) * settings.w, settings.z, 0U, 0U);
}

[[vertex]] auto curl_ribbons(const device Ribbon_sample* const history [[buffer(0)]],
    const device uint4& head [[buffer(1)]],
    constant uint4& settings [[buffer(2)]],
    constant shader_ribbon_style& layout [[buffer(3)]],
    constant shader_view_camera& camera [[buffer(4), function_constant(ribbon_volume)]],
    const uint vertex_id [[vertex_id]],
    const uint index [[instance_id]]) -> Layer_particle {
    const uint length = settings.x;
    const uint age = vertex_id / 6U;
    const uint newest = head.x;
    const uint valid = head.y;
    const Layer_particle hidden{float4(2.0F, 2.0F, 2.0F, 1.0F), float2(0.0F), half4(0.0H), 0.0F};
    const auto point = [&](const uint i) { return history[index * length + (newest + length - i) % length]; };
    const Ribbon_sample near = point(age);
    const Ribbon_sample far = point(age + 1U);
    const auto segment = [&]() -> Layer_particle {
        const float4 viewport_size = layout.viewport;
        const float2 ndc_per_pixel = float2(2.0F, -2.0F) / viewport_size.xy;
        const auto screen_direction = [ndc_per_pixel](const Ribbon_section end) { return safe_normalize((end.offset.xy * end.clip.w - end.clip.xy * end.offset.w) / ndc_per_pixel); };
        const auto section = [&](const Ribbon_sample sample, const uint sample_age) -> Ribbon_section {
            const float3 p = sample.point.xyz;
            const Ribbon_sample newer = point(metal::max(sample_age, 1U) - 1U);
            const Ribbon_sample older = point(metal::min(sample_age + 1U, valid - 1U));
            const float3 front = sample_age > 0U && newer.point.w > 0.0F ? newer.point.xyz : p;
            const float3 back = sample_age + 1U < valid && sample.point.w > 0.0F ? older.point.xyz : p;
            const float3 direction = safe_normalize(front - back);
            const float3 tangent = metal::any(direction != 0.0F) ? direction : safe_normalize(near.point.xyz - far.point.xyz);
            const auto spatial = [&]() -> Ribbon_section {
                const shader_view_camera view = camera;
                const float4 clip = view.projection * float4(p, 1.0F);
                const float4 depth = view.inverse[2];
                const float3 depth_direction = safe_normalize(depth.xyz - p * depth.w);
                const float3 ray = metal::any(depth_direction != 0.0F) ? depth_direction : view.forward;
                const float3 facing = safe_normalize(metal::cross(ray, tangent));
                const float3 carried = ribbon_side(sample.side.xyz, tangent, tangent);
                const float3 across = metal::any(facing != 0.0F) ? (metal::dot(facing, carried) < 0.0F ? -facing : facing) : carried;
                return {clip, view.projection * float4(across, 0.0F)};
            };
            const auto flat = [&]() -> Ribbon_section {
                const float2 across = float2(-tangent.y, tangent.x);
                return {particle_coordinate(p.xy, viewport_size.xy), float4(across * ndc_per_pixel, 0.0F, 0.0F)};
            };
            return ribbon_volume ? spatial() : flat();
        };
        const Ribbon_section first = section(near, age);
        const Ribbon_section second = section(far, age + 1U);
        const float alignment = metal::dot(screen_direction(first), screen_direction(second)) < 0.0F ? -1.0F : 1.0F;
        constexpr metal::array<uint, 6> corners{0U, 1U, 2U, 2U, 1U, 3U};
        const uint corner = corners[vertex_id % 6U];
        const bool tail = corner > 1U;
        const Ribbon_section end = tail ? second : first;
        const float shade = 1.0F - float(age + uint(tail)) / float(length - 1U);
        const float side = (corner & 1U) == 0U ? -1.0F : 1.0F;
        const float width = viewport_size.z * (tail ? far.side.w : near.side.w) * shade * side * (tail ? alignment : 1.0F);
        const float gain = metal::abs(tail ? far.point.w : near.point.w);
        const float4 ink = metal::mix(layout.tip, layout.root, shade);
        const float4 color = premultiply(float4(ink.rgb * gain, ink.a), shade * shade);
        const float4 offset = viewport_size.w != 0.0F ? end.offset : float4(screen_direction(end) * ndc_per_pixel * end.clip.w, 0.0F, 0.0F);
        const float4 clip = end.clip + width * offset;
        return metal::all(metal::isfinite(clip)) ? Layer_particle{clip, float2(side, shade), half4(color), layout.softness} : hidden;
    };
    return age + 1U < valid && near.point.w > 0.0F ? segment() : hidden;
}

[[fragment]] auto curl_ribbons_ink(const Layer_particle in [[stage_in]]) -> half4 {
    const float edge = metal::abs(in.local.x);
    return in.color * half(1.0F - metal::smoothstep(1.0F - metal::max(in.softness, metal::fwidth(edge)), 1.0F, edge));
}
