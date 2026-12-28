#include "graphics/shading/kernel.h"
#include "shatter.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Shard_outline {
    metal::array<float2, effect_transition_limit_corners> corners;
    uint count;

    auto with(const float2 corner) const -> Shard_outline {
        const auto placed = [&]<uint... Slot>(metal::integer_sequence<uint, Slot...>) { return metal::array<float2, effect_transition_limit_corners>{{(Slot == count ? corner : corners[Slot])...}}; };
        return {placed(metal::make_integer_sequence<uint, effect_transition_limit_corners>{}), metal::min(count + 1U, uint(effect_transition_limit_corners))};
    }

    auto next(const uint index) const -> float2 { return corners[index + 1U < count ? index + 1U : 0U]; }

    auto clipped(const float2 normal, const float distance) const -> Shard_outline {
        return fold(Steps<effect_transition_limit_corners>(count), Shard_outline{{}, 0U}, [&](const uint index, const Shard_outline held) {
            const float2 beyond = float2(metal::dot(corners[index], normal), metal::dot(next(index), normal)) - distance;
            const Shard_outline kept = beyond.x <= 0.0F ? held.with(corners[index]) : held;
            return beyond.x * beyond.y < 0.0F ? kept.with(metal::mix(corners[index], next(index), beyond.x / (beyond.x - beyond.y))) : kept;
        });
    }

    auto moment() const -> float3 {
        return fold(Steps<effect_transition_limit_corners>(count), float3(0.0F), [&](const uint index, const float3 held) {
            const float twice = wedge(corners[index], next(index));
            return held + float3((corners[index] + next(index)) * twice / 3.0F, twice);
        });
    }
};

struct Fracture_pattern {
    float2 origin;
    float reach;
    float core;
    float sectors;
    float rings;
    float ratio;
    float disorder;
    uint field;

    static auto of(const effect_transition_scene& scene, const effect_transition_shatter& settings, const float2 half_size) -> Fracture_pattern {
        constexpr float ring_length = 1.5F;
        constexpr float core_share = 0.04F;
        constexpr float fewest_sectors = 3.0F;
        const float2 origin = (2.0F * settings.impact - 1.0F) * half_size;
        const float reach = metal::length(half_size + metal::abs(origin));
        const float length = safe_div(settings.energy, settings.toughness * pane_thickness(scene));
        const float falloff = -metal::log(core_share);
        const float ring_rate = falloff / math_tau;
        const float ring_start = 0.5F * falloff + 2.0F;
        const float most_sectors = (metal::sqrt(ring_start * ring_start + 2.0F * ring_rate * float(settings.shards)) - ring_start) / (2.0F * ring_rate);
        const float sectors = metal::max(metal::min(metal::round(length / ((1.0F + ring_length) * reach)), metal::floor(most_sectors)), fewest_sectors);
        const float ratio = 1.0F + math_tau / sectors;
        return {origin, reach, core_share * reach, sectors, metal::ceil(falloff / metal::log(ratio)) + 1.0F, ratio, settings.irregularity, branch(scene.frame.seed, 0U)};
    }

    auto heading(const uint sector) const -> float2 {
        constexpr float sway = 0.8F;
        const uint wrapped = sector % uint(sectors);
        return bearing((float(wrapped) + sway * disorder * (unit_draws(int4(int(wrapped), -1, 0, 0), field).x - 0.5F)) * math_tau / sectors);
    }

    auto ring(const uint sector, const uint index, const uint end) const -> float {
        constexpr float2 sway(0.5F, 0.35F);
        const float4 draw = unit_draws(int4(int(sector), int(index), 0, 0), field) - 0.5F;
        const float radius = core * metal::powr(ratio, float(index) - 1.0F + disorder * (sway.x * draw.x + sway.y * draw[1U + end]));
        return index == 0U ? 0.0F : index >= uint(rings) ? 4.0F * reach : radius;
    }

    auto piece(const uint index) const -> Shard_outline {
        const uint sector = index / 2U % uint(sectors);
        const uint row = index / 2U / uint(sectors);
        const uint part = index & 1U;
        const float4 draw = unit_draws(int4(int(sector), int(row), 1, 0), field);
        const float2 left = heading(sector);
        const float2 right = heading(sector + 1U);
        const metal::array<float2, 4> corners{{left * ring(sector, row, 0U), left * ring(sector, row + 1U, 0U), right * ring(sector, row + 1U, 1U), right * ring(sector, row, 1U)}};
        const bool split = row > 0U && row + 1U < uint(rings) && draw.x < disorder;
        const uint turn = draw.y < 0.5F ? 0U : 1U;
        const Shard_outline half_cell = Shard_outline{{}, 0U}.with(corners[turn]).with(corners[(turn + 1U + part) % 4U]).with(corners[(turn + 2U + part) % 4U]);
        const Shard_outline tip = Shard_outline{{}, 0U}.with(corners[0]).with(corners[1]).with(corners[2]);
        const Shard_outline whole = row > 0U ? tip.with(corners[3]) : tip;
        return row >= uint(rings) || (!split && part == 1U) ? Shard_outline{{}, 0U} : split ? half_cell : whole;
    }
};

struct Contact {
    float3 velocity;
    float3 spin;
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_shatter_pieces(device effect_transition_shard* const shards [[buffer(0)]],
    device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device effect_transition_scene& scene [[buffer(2)]],
    const device effect_transition_shatter& settings [[buffer(3)]],
    constant simd_float2& extent [[buffer(4)]]) {
    const uint index = grid_index().x;
    constexpr float2 speed_spread(0.7F, 1.3F);
    constexpr float latest = 0.9F;
    const effect_transition_timing& timing = scene.timing;
    const float side = short_side(scene);
    const float2 half_size = located(scene, {float2(0.5F), extent}).half_size();
    const Fracture_pattern web = Fracture_pattern::of(scene, settings, half_size);
    const Shard_outline outline = web.piece(index)
                                      .clipped(float2(1.0F, 0.0F), half_size.x - web.origin.x)
                                      .clipped(float2(-1.0F, 0.0F), half_size.x + web.origin.x)
                                      .clipped(float2(0.0F, 1.0F), half_size.y - web.origin.y)
                                      .clipped(float2(0.0F, -1.0F), half_size.y + web.origin.y);
    const float3 moment = outline.moment();
    const bool formed = outline.count > 2U && moment.z > FLT_EPSILON * side * side;
    const float2 middle = safe_div(moment.xy, float2(moment.z));
    const float2 home = middle + web.origin;
    const float size =
        fold(Steps<effect_transition_limit_corners>(outline.count), 0.0F, [&](const uint corner, const float held) { return metal::max(held, metal::distance(outline.corners[corner], middle)); });
    const float4 chance = unit_draws(int4(int(index), 2, 0, 0), web.field);
    const float duration = timing.seconds;
    const float distance = metal::length(middle);
    const float share = metal::min(distance / web.reach, 1.0F);
    const float cracked = settings.rupture * share;
    const float release = duration * (cracked + metal::min(settings.hold, metal::max(latest - cracked, 0.0F)) * chance.x * metal::min(share + chance.y, 1.0F));
    const float2 outward = safe_normalize(middle);
    const float speed = settings.speed * metal::exp2(-distance / settings.reach) * metal::mix(speed_spread.x, speed_spread.y, chance.z);
    const float3 velocity = speed * float3(outward * metal::sqrt(1.0F - settings.push * settings.push), settings.push);
    const float flight = duration - release;
    const float farther = 1.0F + scene.camera.perspective / side * metal::max(-velocity.z * flight, 0.0F);
    const float drop = metal::max((half_size.y + size) * farther - home.y - velocity.y * flight, 0.0F);
    const float3 levered = float3(-outward.y, outward.x, 0.0F) * (velocity.z * M_LN2_F / settings.reach);
    const float3 thrown = settings.tumble * (2.0F * unit_draws(int4(int(index), 3, 0, 0), web.field).xyz - 1.0F);
    const auto corner = [&](const uint at) { return packed_float2(outline.corners[at] - middle); };
    shards[index] = effect_transition_shard{
        {corner(0U), corner(1U), corner(2U), corner(3U), corner(4U), corner(5U), corner(6U), corner(7U)},
        packed_float2(home),
        formed ? size : 0.0F,
        release,
        metal::max(settings.gravity, safe_div(2.0F * drop, flight * flight)),
        formed ? outline.count : 0U,
        formed ? (1U << outline.count) - 1U : 0U
    };
    poses[index] = effect_transition_shard_pose{packed_float3(float3(home, 0.0F)), packed_float3(velocity), packed_float3(levered + thrown), metal_packed_quaternion(float4(0.0F, 0.0F, 0.0F, 1.0F))};
}

[[kernel]] void effect_shatter_step(device effect_transition_shard_pose* const moved [[buffer(0)]],
    const device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device effect_transition_shard* const shards [[buffer(2)]],
    const device effect_transition_scene& scene [[buffer(3)]],
    const device effect_transition_shatter& settings [[buffer(4)]],
    constant uint& step [[buffer(5)]]) {
    constexpr float solidity = 0.7F;
    constexpr float coplanar = 0.1F;
    constexpr float friction = 0.4F;
    const uint index = grid_index().x;
    const uint count = metal::clamp(settings.shards, 1U, uint(effect_transition_limit_shards));
    const uint affordable = metal::min(uint(effect_transition_limit_meetings) / (count * count), uint(effect_transition_limit_steps));
    const device effect_transition_shard& shard = shards[index];
    const device effect_transition_shard_pose& pose = poses[index];
    const float duration = scene.timing.seconds;
    const float stride = duration / float(metal::clamp(settings.steps, 1U, affordable));
    const float start = float(step) * stride;
    const float stop = metal::min(start + stride, scene.timing.progress * duration);
    const auto loose = [&](const float release) { return metal::max(stop - metal::max(start, release), 0.0F); };
    const float time = shard.radius > 0.0F ? loose(shard.release) : 0.0F;
    const auto struck = [&](const uint other, const Contact held) {
        const device effect_transition_shard_pose& near = poses[other];
        const float radius = shards[other].radius;
        const float3 offset = float3(pose.position) - float3(near.position);
        const auto pushed = [&] {
            const float3 normal = metal::normalize(offset);
            const float3 relative = float3(pose.velocity) - float3(near.velocity);
            const float closing = metal::min(metal::dot(relative, normal), 0.0F);
            const float share = radius * radius / (shard.radius * shard.radius + radius * radius);
            const float impulse = -(1.0F + settings.bounce) * closing * share;
            return Contact{held.velocity + impulse * normal, held.spin + friction * impulse / shard.radius * metal::cross(normal, safe_normalize(relative))};
        };
        const bool apart = other != index && radius > 0.0F && loose(shards[other].release) > 0.0F && metal::abs(offset.z) > metal::max(pane_thickness(scene), coplanar * shard.radius);
        const float reach = solidity * (shard.radius + radius);
        return apart && metal::length_squared(offset) < reach * reach ? pushed() : held;
    };
    const Contact met = fold(Steps<effect_transition_limit_shards>(settings.bounce > 0.0F && time > 0.0F ? count : 0U), Contact{float3(pose.velocity), float3(pose.spin)}, struck);
    const bool landed = settings.bounce > 0.0F && met.velocity.z < 0.0F && pose.position[2] + time * met.velocity.z < pane_wall(scene, settings) + coplanar * shard.radius;
    const float3 velocity = met.velocity * float3(1.0F, 1.0F, landed ? -settings.bounce : 1.0F);
    const float3 pull(0.0F, shard.fall * time, 0.0F);
    moved[index] = effect_transition_shard_pose{
        packed_float3(float3(pose.position) + time * (velocity + 0.5F * pull)),
        packed_float3(velocity + pull),
        packed_float3(met.spin),
        metal_packed_quaternion(metal::normalize(shading::quaternion_product(quaternion_about(time * met.spin), float4(pose.attitude))))
    };
}

[[kernel]] void effect_shatter_geometry(device effect_transition_shard_geometry* const geometry [[buffer(0)]],
    const device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device effect_transition_shard* const shards [[buffer(2)]],
    const device effect_transition_scene& scene [[buffer(3)]],
    const device effect_transition_shatter& settings [[buffer(4)]],
    constant simd_float2& extent [[buffer(5)]]) {
    const uint index = grid_index().x;
    const device effect_transition_shard& shard = shards[index];
    const effect_transition_timing& timing = scene.timing;
    const float3 times = channel_times(timing);
    const float open = exposed_reach(timing);
    const float2 exposed(metal::max(metal::min3(times.x, times.y, times.z) - open, 0.0F), metal::min(metal::max3(times.x, times.y, times.z) + open, 1.0F));
    const float2 moments = (exposed - timing.progress) * timing.seconds;
    const Solid_bounds bounds = Shard_instance::at(shards, poses, index, scene, moments).bounds();
    const float2 half_size = located(scene, {float2(0.5F), extent}).half_size();
    geometry[index].sphere = float4(bounds.center, shard.radius > 0.0F ? bounds.radius : 0.0F);
    geometry[index].sweep = bounds.sweep;
    each(Steps<effect_transition_limit_corners>(shard.corners), [&](const uint corner) {
        const Shard_edge edge = Shard_edge::of(shard, corner);
        const float2 border = half_size - metal::abs(float2(shard.home) + edge.middle);
        const float rim = ((shard.rim >> corner) & 1U) != 0U ? metal::min(border.x, border.y) : 0.0F;
        geometry[index].edges[corner] = float4(edge.outward, edge.distance, rim);
    });
}

[[kernel]] void effect_shatter_tiles(device uint* const tiles [[buffer(0)]],
    const device effect_transition_shard_geometry* const geometry [[buffer(1)]],
    const device effect_transition_scene& scene [[buffer(2)]],
    const device effect_transition_shatter& settings [[buffer(3)]],
    constant simd_float2& extent [[buffer(4)]]) {
    constexpr uint tile_side = effect_transition_limit_tile;
    const uint3 index = grid_index();
    const uint2 tile = index.xy;
    const uint count = metal::min(settings.shards, uint(effect_transition_limit_shards));
    const float2 first_pixel = float2(tile * tile_side);
    const Shard_window window = Shard_window::of(scene, settings, extent, first_pixel, metal::min(first_pixel + float(tile_side), extent));
    const Shard_tile_masks lists = Shard_tile_masks::of(scene, settings, extent);
    const uint first = Shard_tile_masks::bits * index.z;
    const uint2 masks = fold(Steps<Shard_tile_masks::bits>(metal::subsat(count, first)), uint2(0U), [&](const uint bit, const uint2 held) {
        const device effect_transition_shard_geometry& piece = geometry[first + bit];
        return piece.sphere.w > 0.0F ? held | (window.rays(piece, bool2(true, lists.shadows)) << bit) : held;
    });
    const uint word = lists.start(tile) + index.z;
    tiles[word] = masks.x;
    lists.shadows ? void(tiles[word + lists.words] = masks.y) : void();
}
