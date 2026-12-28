#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "shatter.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

template <uint Most = effect_transition_limit_corners>
struct Shard_outline {
    metal::array<float2, Most> corners;
    uint count = 0U;
    uint cracked = 0U;

    auto with(const float2 corner, const bool crack) const -> Shard_outline {
        const auto placed = [&]<uint... Slot>(metal::integer_sequence<uint, Slot...>) { return metal::array<float2, Most>{{(Slot == count ? corner : corners[Slot])...}}; };
        return {placed(metal::make_integer_sequence<uint, Most>{}), count + 1U, cracked | (crack && count < Most ? 1U << count : 0U)};
    }

    auto next(const uint index) const -> float2 { return corners[index + 1U < count ? index + 1U : 0U]; }

    auto splits(const uint index) const -> bool { return (cracked >> index & 1U) != 0U; }

    template <typename Held, typename Step>
    auto along(const Held start, const Step step) const -> Held {
        return fold(Steps<Most>(count), start, [&](const uint index, const Held held) { return step(held, corners[index], next(index)); });
    }

    auto clipped(const float3 border, const bool crack) const -> Shard_outline {
        const auto cut = [&] {
            const Shard_outline left = fold(Steps<Most>(count), Shard_outline{}, [&](const uint index, const Shard_outline held) {
                const float2 beyond = float2(metal::dot(corners[index], border.xy), metal::dot(next(index), border.xy)) - border.z;
                const Shard_outline kept = beyond.x <= 0.0F ? held.with(corners[index], splits(index)) : held;
                return beyond.x * beyond.y < 0.0F ? kept.with(metal::mix(corners[index], next(index), beyond.x / (beyond.x - beyond.y)), beyond.x > 0.0F ? splits(index) : crack) : kept;
            });
            return left.count <= Most ? left : *this;
        };
        return along(false, [&](const bool held, const float2 corner, const float2) { return held || metal::dot(corner, border.xy) > border.z; }) ? cut() : *this;
    }

    auto part(const uint number) const -> Shard_outline<> {
        constexpr uint side = effect_transition_limit_corners - 2U;
        const uint first = 1U + side * number;
        return fold(Steps<side + 1U>(metal::subsat(count, first)), Shard_outline<>{}.with(corners[0], number == 0U && splits(0U)), [&](const uint step, const Shard_outline<> held) {
            const uint index = first + step;
            return held.with(corners[index], splits(index) && (step < side || index + 1U == count));
        });
    }

    auto moment() const -> float3 {
        return along(float3(0.0F), [](const float3 held, const float2 from, const float2 to) { return held + wedge(from, to) * float3((from + to) / 3.0F, 1.0F); });
    }

    auto reach(const float2 from) const -> float {
        return along(0.0F, [&](const float held, const float2 corner, const float2) { return metal::max(held, metal::distance(corner, from)); });
    }
};

struct Pane_norm {
    static constexpr auto window(const int) -> int { return 32; }

    static constexpr auto quadratic() -> bool { return Euclidean_norm::quadratic(); }

    static constexpr auto ball() -> float { return Euclidean_norm::ball(); }

    auto limits(const int rank) const -> float2 { return Euclidean_norm{}.limits(rank); }

    template <typename Number, size_t L>
    auto operator()(const metal::array<Number, L> at, const Number spin) const -> Number {
        return Euclidean_norm{}(at, spin);
    }
};

struct Shard_site {
    float2 place;
    uint body;
    bool stands;
};

struct Shard_part {
    Shard_outline<> outline;
    float2 home;
    float size;
    uint body;
};

struct Broken_pane {
    const device effect_transition_scene& scene;
    const device effect_transition_shatter& settings;
    metal::texture2d<float> density;
    float2 half_size;
    float2 origin;
    uint key;

    static auto of(const device effect_transition_scene& scene, const device effect_transition_shatter& settings, const metal::texture2d<float> density, const float2 extent) -> Broken_pane {
        return {scene, settings, density, located(scene, {float2(0.5F), extent}).half_size(), float2(settings.cracks.center), branch(scene.frame.seed, 0U)};
    }

    auto reach() const -> float { return metal::length(half_size + metal::abs(origin)); }

    auto around_blow(const uint index) const -> Shard_part {
        const Shard_piece piece = settings.cracks.piece(key, index);
        const Shard shard = settings.cracks.shard(key, piece.shard, half_size);
        const auto cut = [&] {
            const metal::array<float2, 4> corners = piece.corners;
            const Shard_outline<> open = Shard_outline<>{}.with(corners[0], true).with(corners[1], false).with(corners[2], true);
            const Shard_outline<> whole = metal::any(corners[3] != corners[0]) ? open.with(corners[3], false) : open;
            return whole.clipped(piece.near, true)
                .clipped(piece.far, true)
                .clipped(float3(1.0F, 0.0F, half_size.x - origin.x), false)
                .clipped(float3(-1.0F, 0.0F, half_size.x + origin.x), false)
                .clipped(float3(0.0F, 1.0F, half_size.y - origin.y), false)
                .clipped(float3(0.0F, -1.0F, half_size.y + origin.y), false);
        };
        return {
            piece.stands ? cut() : Shard_outline<>{},
            shard.middle - origin,
            0.5F * metal::length(float2(metal::length(shard.sides[0]), metal::length(shard.sides[1]))),
            pcg(uint4(key, uint(piece.shard.index), piece.shard.path, uint(piece.shard.band))).x
        };
    }

    auto around_site(const uint index) const -> Shard_part {
        constexpr uint most = 2U + effect_transition_limit_parts * (effect_transition_limit_corners - 2U);
        const uint sites = settings.sites;
        const float2 size = 2.0F * half_size;
        const uint columns = metal::clamp(uint(metal::ceil(metal::sqrt(float(sites) * size.x / size.y))), 1U, sites);
        const uint2 cells(columns, (sites + columns - 1U) / columns);
        const float2 pitch = size / float2(cells);
        const uint field = branch(key, 1U);
        const auto winding = [&](const uint2 cell) { return uint2((cell.y & 1U) != 0U ? columns - 1U - cell.x : cell.x, cell.y); };
        const uint number = (index % sites * cells.x * cells.y + sites - 1U) / sites;
        const uint2 middle = winding(uint2(number % columns, number / columns));
        const auto found = Cells<Pane_norm, 1U>{{}, 1.0F - settings.evenness, 0.0F}(Place<2, 2>{Dual_vector<2, 2>::variables(float2(middle) + 0.5F), metal::float2x2(1.0F), int2(0), field, 0U});
        const auto site = [&](const int2 offset) -> Shard_site {
            const auto drawn = found.site(offset);
            const int2 cell = int2(middle) + offset;
            const uint2 counted = winding(uint2(cell));
            const float2 even = (float2(middle) + 0.5F + drawn.from) * pitch - half_size - origin;
            const float2 place = even * (1.0F - settings.concentration * (1.0F - metal::min(metal::length(even) / reach(), 1.0F)));
            const float2 uv = 0.5F + 0.5F * (place + origin) / half_size;
            const auto kept = [&] {
                const float2 at = float2(scene.frame.mirrored != 0U ? 1.0F - uv.x : uv.x, uv.y) * float2(texture_extent(density));
                return Scatter::even_rank(unit_draws(drawn.words).z, int3(cell, 0), field, settings.evenness) < bilinear(density, at).r;
            };
            const bool chosen = metal::all(cell >= 0) && metal::all(cell < int2(cells)) && (counted.y * columns + counted.x) * sites % (cells.x * cells.y) < sites;
            return {place, drawn.words.x, chosen && (metal::is_null_texture(density) || kept())};
        };
        const Shard_site own = site(int2(0));
        const auto cut = [&](const Shard_outline<most> held, const int2 offset) {
            const Shard_site other = site(offset);
            const float2 toward = other.place - own.place;
            return metal::any(offset != 0) && other.stands ? held.clipped(float3(toward, 0.5F * metal::dot(toward, own.place + other.place)), true) : held;
        };
        const auto spread = [&](const Shard_outline<most> held) {
            const float farthest = safe_div(2.0F * held.reach(own.place), metal::min(pitch.x, pitch.y) * (1.0F - settings.concentration), float(Pane_norm::window(2)));
            return found.extent(farthest * farthest);
        };
        const Shard_outline<most> pane = Shard_outline<most>{}
                                             .with(-half_size - origin, false)
                                             .with(float2(half_size.x, -half_size.y) - origin, false)
                                             .with(half_size - origin, false)
                                             .with(float2(-half_size.x, half_size.y) - origin, false);
        const Shard_outline<most> cell = own.stands ? found.searched(found.lattice.local + found.site(int2(0)).from, pane, cut, spread) : Shard_outline<most>{};
        const float3 moment = cell.moment();
        const float2 home = safe_div(moment.xy, float2(moment.z));
        return {cell.part(index / sites), home, cell.reach(home), own.body};
    }

    auto part(const uint index) const -> Shard_part { return settings.sites > 0U ? around_site(index) : around_blow(index); }

    auto stands(const thread Shard_part& part) const -> bool { return part.outline.moment().z > FLT_EPSILON * half_size.x * half_size.y; }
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
    constant effect_transition_shard_grid& grid [[buffer(3)]],
    const metal::texture2d<float> density [[texture(0)]]) {
    const uint index = grid_index().x;
    const Broken_pane pane = Broken_pane::of(scene, settings, density, grid.extent);
    counts[index] = uint(pane.stands(pane.part(index)));
}

[[kernel]] void effect_shatter_pieces(device effect_transition_shard* const shards [[buffer(0)]],
    device effect_transition_shard_pose* const poses [[buffer(1)]],
    const device uint* const places [[buffer(2)]],
    const device uint* const sums [[buffer(3)]],
    const device effect_transition_scene& scene [[buffer(4)]],
    const device effect_transition_shatter& settings [[buffer(5)]],
    constant effect_transition_shard_grid& grid [[buffer(6)]],
    const metal::texture2d<float> density [[texture(0)]]) {
    constexpr float2 speed_spread(0.7F, 1.3F);
    constexpr float latest = 0.9F;
    const uint index = grid_index().x;
    const bool formed = index < sums[grid.pieces];
    const effect_transition_timing& timing = scene.timing;
    const Broken_pane pane = Broken_pane::of(scene, settings, density, grid.extent);
    const Shard_part part = pane.part(formed ? places[index] : 0U);
    const float2 home = part.home + pane.origin;
    const float3 moment = part.outline.moment();
    const float2 middle = safe_div(moment.xy, float2(moment.z));
    const float radius = part.outline.reach(middle);
    const bool bears = part.outline.along(true, [&](const bool held, const float2 from, const float2 to) { return held && wedge(to - from, part.home - from) >= 0.0F; });

    const float4 chance = unit_draws(part.body, 2U);
    const float duration = timing.seconds;
    const float distance = metal::length(part.home);
    const float share = metal::min(distance / pane.reach(), 1.0F);
    const float cracked = settings.rupture * share;
    const float release = duration * (cracked + metal::min(settings.hold, metal::max(latest - cracked, 0.0F)) * chance.x * metal::min(share + chance.y, 1.0F));
    const float2 outward = safe_normalize(part.home);
    const float speed = settings.speed * metal::exp2(-distance / settings.reach) * metal::mix(speed_spread.x, speed_spread.y, chance.z);
    const float3 velocity = speed * float3(outward * metal::sqrt(1.0F - settings.push * settings.push), settings.push);
    const float flight = duration - release;
    const float farther = 1.0F + scene.camera.perspective / short_side(scene) * metal::max(-velocity.z * flight, 0.0F);
    const float drop = metal::max((pane.half_size.y + part.size) * farther - home.y - velocity.y * flight, 0.0F);
    const float3 levered = float3(-outward.y, outward.x, 0.0F) * (velocity.z * M_LN2_F / settings.reach);
    const float3 thrown = settings.tumble * (2.0F * unit_draws(part.body, 3U).xyz - 1.0F);
    const auto corner = [&](const uint at) { return packed_float2(part.outline.corners[at] - part.home); };
    const effect_transition_shard shard{
        {corner(0U), corner(1U), corner(2U), corner(3U), corner(4U), corner(5U), corner(6U), corner(7U)},
        packed_float2(home),
        packed_float2(middle - part.home),
        radius,
        part.size,
        release,
        metal::max(settings.gravity, safe_div(2.0F * drop, flight * flight)),
        part.outline.count,
        part.outline.cracked,
        part.body,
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
