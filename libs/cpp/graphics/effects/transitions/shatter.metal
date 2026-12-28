#include "graphics/shading/kernel.h"
#include "shatter.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Shard_outline {
    metal::array<float2, effect_transition_limit_corners> corners;
    uint count = 0U;
    uint cracked = 0U;

    auto with(const float2 corner, const bool crack) const -> Shard_outline {
        const auto placed = [&]<uint... Slot>(metal::integer_sequence<uint, Slot...>) { return metal::array<float2, effect_transition_limit_corners>{{(Slot == count ? corner : corners[Slot])...}}; };
        return {
            placed(metal::make_integer_sequence<uint, effect_transition_limit_corners>{}),
            metal::min(count + 1U, uint(effect_transition_limit_corners)),
            cracked | uint(crack && count < uint(effect_transition_limit_corners)) << count
        };
    }

    auto next(const uint index) const -> float2 { return corners[index + 1U < count ? index + 1U : 0U]; }

    auto clipped(const float3 border, const bool crack) const -> Shard_outline {
        return fold(Steps<effect_transition_limit_corners>(count), Shard_outline{}, [&](const uint index, const Shard_outline held) {
            const float2 beyond = float2(metal::dot(corners[index], border.xy), metal::dot(next(index), border.xy)) - border.z;
            const bool own = (cracked >> index & 1U) != 0U;
            const Shard_outline kept = beyond.x <= 0.0F ? held.with(corners[index], own) : held;
            return beyond.x * beyond.y < 0.0F ? kept.with(metal::mix(corners[index], next(index), beyond.x / (beyond.x - beyond.y)), beyond.x > 0.0F ? own : crack) : kept;
        });
    }

    template <typename Held, typename Step>
    auto along(const Held start, const Step step) const -> Held {
        return fold(Steps<effect_transition_limit_corners>(count), start, [&](const uint index, const Held held) { return step(held, corners[index], next(index)); });
    }

    auto moment() const -> float3 {
        return along(float3(0.0F), [](const float3 held, const float2 from, const float2 to) { return held + wedge(from, to) * float3((from + to) / 3.0F, 1.0F); });
    }
};

struct Broken_pane {
    const device effect_transition_scene& scene;
    const device effect_transition_shatter& settings;
    float2 half_size;
    float2 origin;
    uint key;

    static auto of(const device effect_transition_scene& scene, const device effect_transition_shatter& settings, const float2 extent) -> Broken_pane {
        return {scene, settings, located(scene, {float2(0.5F), extent}).half_size(), float2(settings.cracks.center), branch(scene.frame.seed, 0U)};
    }

    auto outline(const thread Shard_piece& piece) const -> Shard_outline {
        const metal::array<float2, 4> corners = piece.corners;
        const Shard_outline open = Shard_outline{}.with(corners[0], true).with(corners[1], false).with(corners[2], true);
        const Shard_outline whole = metal::any(corners[3] != corners[0]) ? open.with(corners[3], false) : open;
        return whole.clipped(piece.near, true)
            .clipped(piece.far, true)
            .clipped(float3(1.0F, 0.0F, half_size.x - origin.x), false)
            .clipped(float3(-1.0F, 0.0F, half_size.x + origin.x), false)
            .clipped(float3(0.0F, 1.0F, half_size.y - origin.y), false)
            .clipped(float3(0.0F, -1.0F, half_size.y + origin.y), false);
    }

    auto stands(const thread Shard_piece& piece) const -> bool { return piece.stands && outline(piece).moment().z > FLT_EPSILON * half_size.x * half_size.y; }
};

struct Contact {
    float3 velocity;
    float3 spin;
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_shatter_counts(device uint* const counts [[buffer(0)]],
    const device effect_transition_scene& scene [[buffer(1)]],
    const device effect_transition_shatter& settings [[buffer(2)]],
    constant effect_transition_shard_grid& grid [[buffer(3)]]) {
    const uint index = grid_index().x;
    const Broken_pane pane = Broken_pane::of(scene, settings, grid.extent);
    counts[index] = uint(pane.stands(settings.cracks.piece(pane.key, index)));
}

[[kernel]] void effect_shatter_pieces(device effect_transition_shard* const shards [[buffer(0)]],
    device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device uint* const places [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const device effect_transition_scene& scene [[buffer(4)]],
    const device effect_transition_shatter& settings [[buffer(5)]],
    constant effect_transition_shard_grid& grid [[buffer(6)]]) {
    constexpr float2 speed_spread(0.7F, 1.3F);
    constexpr float latest = 0.9F;
    const uint index = grid_index().x;
    const bool formed = index < sums[grid.pieces];
    const effect_transition_timing& timing = scene.timing;
    const Broken_pane pane = Broken_pane::of(scene, settings, grid.extent);
    const Shard_piece piece = settings.cracks.piece(pane.key, formed ? places[index] : 0U);
    const Shard whole = settings.cracks.shard(pane.key, piece.shard, pane.half_size);
    const Shard_outline outline = pane.outline(piece);
    const uint body = pcg(uint4(pane.key, uint(piece.shard.index), piece.shard.path, uint(piece.shard.band))).x;
    const float2 home = whole.middle;
    const float2 turned = home - pane.origin;
    const float3 moment = outline.moment();
    const float2 middle = safe_div(moment.xy, float2(moment.z));
    const float radius = outline.along(0.0F, [&](const float held, const float2 corner, const float2) { return metal::max(held, metal::distance(corner, middle)); });
    const bool bears = outline.along(true, [&](const bool held, const float2 from, const float2 to) { return held && wedge(to - from, turned - from) >= 0.0F; });
    const float size = 0.5F * metal::length(float2(metal::length(whole.sides[0]), metal::length(whole.sides[1])));

    const float4 chance = unit_draws(body, 2U);
    const float duration = timing.seconds;
    const float distance = metal::length(turned);
    const float share = metal::min(distance / metal::length(pane.half_size + metal::abs(pane.origin)), 1.0F);
    const float cracked = settings.rupture * share;
    const float release = duration * (cracked + metal::min(settings.hold, metal::max(latest - cracked, 0.0F)) * chance.x * metal::min(share + chance.y, 1.0F));
    const float2 outward = safe_normalize(turned);
    const float speed = settings.speed * metal::exp2(-distance / settings.reach) * metal::mix(speed_spread.x, speed_spread.y, chance.z);
    const float3 velocity = speed * float3(outward * metal::sqrt(1.0F - settings.push * settings.push), settings.push);
    const float flight = duration - release;
    const float farther = 1.0F + scene.camera.perspective / short_side(scene) * metal::max(-velocity.z * flight, 0.0F);
    const float drop = metal::max((pane.half_size.y + size) * farther - home.y - velocity.y * flight, 0.0F);
    const float3 levered = float3(-outward.y, outward.x, 0.0F) * (velocity.z * M_LN2_F / settings.reach);
    const float3 thrown = settings.tumble * (2.0F * unit_draws(body, 3U).xyz - 1.0F);
    const auto corner = [&](const uint at) { return packed_float2(outline.corners[at] - turned); };
    const effect_transition_shard shard{
        {corner(0U), corner(1U), corner(2U), corner(3U), corner(4U), corner(5U), corner(6U), corner(7U)},
        packed_float2(home),
        packed_float2(middle - turned),
        radius,
        size,
        release,
        metal::max(settings.gravity, safe_div(2.0F * drop, flight * flight)),
        outline.count,
        outline.cracked,
        body,
        uint(bears)
    };
    shards[index] = formed ? shard : effect_transition_shard{};
    poses[index] = effect_transition_shard_pose{packed_float3(float3(home, 0.0F)), packed_float3(velocity), packed_float3(levered + thrown), metal_packed_quaternion(float4(0.0F, 0.0F, 0.0F, 1.0F))};
}

[[kernel]] void effect_shatter_step(device effect_transition_shard_pose* const moved [[buffer(0)]],
    const device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device effect_transition_shard* const shards [[buffer(2)]],
    const device effect_transition_scene& scene [[buffer(3)]],
    const device effect_transition_shatter& settings [[buffer(4)]],
    constant effect_transition_shard_grid& grid [[buffer(5)]]) {
    constexpr float solidity = 0.7F;
    constexpr float coplanar = 0.1F;
    constexpr float friction = 0.4F;
    const uint index = grid_index().x;
    const float end = grid.stand + scene.timing.seconds / float(settings.steps);
    const auto loose = [&](const device effect_transition_shard& shard) { return metal::max(end - metal::max(grid.stand, shard.release), 0.0F); };
    const device effect_transition_shard& shard = shards[index];
    const bool flies = shard.radius > 0.0F && loose(shard) > 0.0F;
    const effect_transition_shard_pose pose = flown(poses[index], shard.fall, loose(shard));
    const auto struck = [&](const uint other, const Contact held) {
        const device effect_transition_shard& near = shards[other];
        const auto met = [&] {
            const effect_transition_shard_pose beside = flown(poses[other], near.fall, loose(near));
            const float3 offset = float3(pose.position) - float3(beside.position);
            const float reach = solidity * (shard.size + near.size);
            const auto pushed = [&] {
                const float3 normal = metal::normalize(offset);
                const float3 relative = float3(pose.velocity) - float3(beside.velocity);
                const float closing = metal::min(metal::dot(relative, normal), 0.0F);
                const float share = near.size * near.size / (shard.size * shard.size + near.size * near.size);
                const float impulse = -(1.0F + settings.bounce) * closing * share;
                return Contact{held.velocity + impulse * normal, held.spin + friction * impulse / shard.size * metal::cross(normal, safe_normalize(relative))};
            };
            return metal::abs(offset.z) > metal::max(pane_thickness(scene), coplanar * shard.size) && metal::length_squared(offset) < reach * reach ? pushed() : held;
        };
        return near.bears != 0U && near.body != shard.body && loose(near) > 0.0F ? met() : held;
    };
    const Contact met = fold(Steps<effect_transition_limit_shards>(flies ? grid.count : 0U), Contact{float3(pose.velocity), float3(pose.spin)}, struck);
    const bool landed = flies && met.velocity.z < 0.0F && pose.position[2] < pane_wall(scene, settings) + coplanar * shard.size;
    moved[index] = effect_transition_shard_pose{pose.position, packed_float3(met.velocity * float3(1.0F, 1.0F, landed ? -settings.bounce : 1.0F)), packed_float3(met.spin), pose.attitude};
}

[[kernel]] void effect_shatter_geometry(device effect_transition_shard_geometry* const geometry [[buffer(0)]],
    const device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device effect_transition_shard* const shards [[buffer(2)]],
    const device effect_transition_scene& scene [[buffer(3)]],
    constant effect_transition_shard_grid& grid [[buffer(4)]]) {
    const uint index = grid_index().x;
    const device effect_transition_shard& shard = shards[index];
    const effect_transition_timing& timing = scene.timing;
    const float3 times = channel_times(timing);
    const float open = exposed_reach(timing);
    const float2 exposed(metal::max(metal::min3(times.x, times.y, times.z) - open, 0.0F), metal::min(metal::max3(times.x, times.y, times.z) + open, 1.0F));
    const float2 moments = (exposed - timing.progress) * timing.seconds;
    const Solid_bounds bounds = Shard_instance::at(shards, poses, index, scene, grid.stand, moments).bounds();
    geometry[index].sphere = float4(bounds.center, shard.radius > 0.0F ? bounds.radius : 0.0F);
    geometry[index].sweep = bounds.sweep;
    each(Steps<effect_transition_limit_corners>(shard.corners), [&](const uint corner) {
        const float2 from = shard.outline[corner];
        const float2 along = safe_normalize(float2(shard.outline[corner + 1U < shard.corners ? corner + 1U : 0U]) - from);
        const float2 outward(along.y, -along.x);
        geometry[index].edges[corner] = float4(outward, metal::dot(outward, from), float(shard.cracked >> corner & 1U));
    });
}

[[kernel]] void effect_shatter_tiles(device uint* const tiles [[buffer(0)]],
    const device effect_transition_shard_geometry* const geometry [[buffer(1)]],
    const device effect_transition_scene& scene [[buffer(2)]],
    const device effect_transition_shatter& settings [[buffer(3)]],
    constant effect_transition_shard_grid& grid [[buffer(4)]]) {
    constexpr uint tile_side = effect_transition_limit_tile;
    const uint3 index = grid_index();
    const uint2 tile = index.xy;
    const float2 first_pixel = float2(tile * tile_side) - grid.origin;
    const Shard_window window = Shard_window::of(scene, settings, grid.extent, first_pixel, first_pixel + float(tile_side));
    const Shard_tile_masks lists = Shard_tile_masks::of(scene, grid);
    const uint first = Shard_tile_masks::bits * index.z;
    const uint2 masks = fold(Steps<Shard_tile_masks::bits>(metal::subsat(grid.count, first)), uint2(0U), [&](const uint bit, const uint2 held) {
        const device effect_transition_shard_geometry& piece = geometry[first + bit];
        return piece.sphere.w > 0.0F ? held | (window.rays(piece, bool2(true, lists.shadows)) << bit) : held;
    });
    const uint word = lists.start(tile) + index.z;
    tiles[word] = masks.x;
    lists.shadows ? void(tiles[word + lists.words] = masks.y) : void();
}
