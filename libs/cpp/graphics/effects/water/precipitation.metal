#include "graphics/effects/seen_scene.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"

#include "precipitation.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OPTICS]

struct Water_sphere {
    static auto mirrored(const float cosine) -> float { return dielectric_fresnel(metal::sqrt(metal::saturate(0.5F - 0.5F * cosine)), water_index) * 0.25F * M_1_PI_F; }

    static auto refracted(const float cosine) -> float {
        const float bend = metal::sqrt(metal::saturate(0.5F + 0.5F * cosine));
        const float entering = water_index * bend - 1.0F;
        const float squared = metal::fma(water_index, water_index - 2.0F * bend, 1.0F);
        const auto passed = [&] {
            const float open = 1.0F - dielectric_fresnel(entering * metal::rsqrt(squared), water_index);
            return open * open * water_index * water_index * entering * (water_index - bend) / (4.0F * M_PI_F * bend * squared * squared);
        };
        return entering > 0.0F ? passed() : 0.0F;
    }

    static auto returned(const float cosine) -> float3 {
        constexpr float3 bow(2.4016F, 2.4094F, 2.4243F);
        constexpr float power = 0.01F;
        constexpr float softened = 0.009F;
        const float3 inside = metal::acos(metal::clamp(cosine, -1.0F, 1.0F)) - bow;
        return power * metal::smoothstep(float3(0.0F), float3(softened), inside) * metal::rsqrt(metal::max(inside, 0.25F * softened));
    }

    static auto scattered(const float cosine) -> float3 { return mirrored(cosine) + refracted(cosine) + returned(cosine); }

    static auto turned(const float3 ray, const float3 toward) -> float3 {
        const float sine = metal::min(metal::length(toward), 1.0F);
        const float inner = sine / water_index;
        const float2 entering(metal::sqrt(1.0F - sine * sine), sine);
        const float2 within(metal::sqrt(1.0F - inner * inner), inner);
        const float2 half_turn(metal::dot(entering, within), wedge(within, entering));
        const float2 turn(half_turn.x * half_turn.x - half_turn.y * half_turn.y, 2.0F * half_turn.x * half_turn.y);
        return turn.x * ray + turn.y * safe_normalize(toward);
    }
};

// --- [CRYSTALS]

enum class Crystal_habit : uint { plate, column, star };

struct Snow_crystal {
    Crystal_habit habit;
    metal::float2x2 plane;
    float2 center;
    float size;

    static auto habit_at(const float temperature, const float draw) -> Crystal_habit {
        const auto near = [&](const float peak, const float breadth) {
            const float away = (temperature - peak) / breadth;
            return metal::exp(-away * away);
        };
        const float column = near(267.5F, 1.8F) + 0.35F * metal::smoothstep(252.0F, 246.0F, temperature);
        const float star = near(258.0F, 2.6F);
        const float plate = 0.15F + near(271.0F, 1.6F) + near(261.5F, 1.6F) + 0.3F * metal::smoothstep(254.0F, 248.0F, temperature);
        const float at = draw * (column + star + plate);
        return at < star ? Crystal_habit::star : at < star + column ? Crystal_habit::column : Crystal_habit::plate;
    }

    auto cover(const float2 point, const float pixel) const -> float {
        const float2 at = plane * (point - center) / size;
        const float blur = metal::max(pixel / size, 1e-3F);
        const auto filled = [&](const float distance) { return metal::saturate(0.5F - distance / blur); };
        constexpr float2 rib(0.8660254F, 0.5F);
        const auto sector = [&] {
            const float2 half_plane = metal::abs(at);
            return half_plane.y > half_plane.x * 0.57735027F ? float2(metal::dot(half_plane, rib.yx), metal::abs(wedge(rib.yx, half_plane))) : half_plane;
        };
        switch (habit) {
        case Crystal_habit::plate: {
            const float2 folded = sector();
            const float edge = folded.x - 0.9F;
            const float ribs = metal::min(folded.y, metal::abs(folded.x - 0.55F)) - 0.02F;
            return filled(edge) * metal::mix(0.45F, 1.0F, metal::max(filled(ribs), filled(-edge - 0.05F)));
        }
        case Crystal_habit::column: {
            constexpr float half_width = 0.18F;
            return filled(metal::length(float2(metal::max(metal::abs(at.x) - (1.0F - half_width), 0.0F), at.y)) - half_width);
        }
        case Crystal_habit::star: {
            constexpr float spacing = 0.17F;
            const float2 folded = sector();
            const float foot = folded.x - 0.57735027F * folded.y;
            const float along = 1.1547005F * folded.y;
            const float beside = metal::abs(metal::fract(foot / spacing + 0.5F) - 0.5F) * spacing * 0.8660254F;
            const float reach = 0.52F * metal::max(1.0F - foot, 0.0F) * metal::saturate(4.0F * foot);
            const float branch = metal::max(beside - 0.02F, along - reach);
            const float stem = metal::max(folded.y - 0.035F, folded.x - 1.0F);
            const float heart = folded.x - 0.13F;
            return metal::max(filled(metal::min(stem, branch)), filled(heart));
        }
        }
    }
};

struct Flake {
    metal::texture3d<float> ice;
    int4 site;
    uint key;
    float radius;
    float moment;
    float temperature;
    bool rimed;

    auto turns(const float start, const float draw) const -> float { return metal::fract(start + metal::floor(8.0F + 56.0F * draw) * moment / float(effect_precipitation_cycle)); }

    auto swing(const float4 draw, const float reach) const -> metal::float2x3 {
        const float cycles = metal::floor(24.0F + 72.0F * draw.w);
        const float turn = metal::fract(draw.z + cycles * moment / float(effect_precipitation_cycle));
        const float3 heading = float3(bearing(math_tau * draw.y), 0.0F).xzy;
        const float rate = math_tau * cycles / float(effect_precipitation_cycle);
        return metal::float2x3(reach * metal::sinpi(2.0F * turn) * heading, rate * reach * metal::cospi(2.0F * turn) * heading);
    }

    auto normal(const float4 draw) const -> float3 {
        const float2 turn = bearing(math_tau * turns(draw.y, draw.z));
        const float lean = 0.6F * draw.x;
        return metal::normalize(float3(lean * turn.x, 1.0F, lean * turn.y));
    }

    auto solid() const -> float { return rimed ? 0.77F : 0.45F; }

    auto cover(const float2 point, const float pixel) const -> float {
        constexpr uint most_crystals = 5U;
        constexpr float crystal_width = 0.0015F;
        constexpr float rocking = 0.2F;
        constexpr float fraying = 0.12F;
        const float4 shape = unit_draws(site, branch(key, 2U));
        const float wide = 2.0F * radius / crystal_width;
        const uint count = uint(metal::clamp(metal::ceil(wide), 1.0F, float(most_crystals)));
        const bool alone = count == 1U;
        const float slender = rimed ? metal::mix(0.64F, 0.94F, shape.x) : metal::mix(0.47F, 0.93F, shape.x);
        const float leaned = metal::copysign(1.5F - metal::sqrt(2.25F - 2.0F * metal::fract(2.0F * shape.y)), shape.y - 0.5F);
        const float2 level = rotation(-M_PI_2_F * leaned - rocking * metal::sinpi(2.0F * turns(shape.z, shape.w))) * point / float2(1.0F, alone && !rimed ? 1.0F : slender);
        const float ragged = rimed ? 0.0F : fraying * metal::saturate(wide / float(most_crystals) - 1.0F) * frequency_clamp(0.5F * wide * pixel);
        const auto strayed = [&](const uint lane) { return gradient_noise(0.5F * wide * level + 64.0F * shape.xy, branch(key, 13U + lane)); };
        const float2 at = level + (ragged > 0.0F ? ragged * float2(strayed(0U), strayed(1U)) : float2(0.0F));
        const auto crystal = [&](const uint index, const float held) {
            const float4 first = unit_draws(site, branch(key, 3U + 2U * index));
            const float4 second = unit_draws(site, branch(key, 4U + 2U * index));
            const metal::float2x2 lying(1.0F, 0.0F, 0.0F, 1.0F / metal::mix(alone ? 0.35F : 0.6F, 1.0F, first.z));
            const Snow_crystal grown{
                Snow_crystal::habit_at(temperature, second.x),
                rotation(math_tau * (alone ? turns(first.w, second.y) : first.w)) * lying * rotation(math_tau * first.y),
                alone ? float2(0.0F) : 0.5F * metal::sqrt(first.x) * bearing(math_tau * second.z),
                alone ? 1.0F : metal::mix(0.45F, 0.7F, second.w)
            };
            const auto pictured = [&] {
                const float2 uv = 0.5F + 0.5F * (grown.plane * (at - grown.center)) / grown.size;
                const float sheets = float(ice.get_depth());
                const float depth = (metal::floor(second.x * sheets) + 0.5F) / sheets;
                return metal::all(uv >= 0.0F && uv <= 1.0F) ? ice.sample(edge_trilinear, float3(uv, depth), metal::level(0.0F)).r : 0.0F;
            };
            return held + (1.0F - held) * (metal::is_null_texture(ice) ? grown.cover(at, pixel) : pictured());
        };
        return rimed ? metal::saturate(0.5F - (metal::length(at) - 1.0F) / metal::max(pixel, 1e-3F)) : fold(Steps<most_crystals>(count), 0.0F, crystal);
    }
};

// --- [SHEETS]

struct Drop_sheet {
    Cell_window<2> window;
    float3 velocity;
    float2 drift;
    float2 place;
    float2 sides;
    float shear;
    float depth;
    float blur;
    float opacity;
    float share;
    int number;
    uint population;
    uint face;
    uint count;

    static auto oriented(const float3 value, const uint face) -> float3 { return metal::float3x3(value.zyx, value.xzy, value)[int(face)]; }
};

struct Drops_passed {
    float3 light;
    float transmission;
};

struct Streak {
    float3 still MEANING("Way from the ray to the drop when it is sharp");
    float smeared MEANING("Half the way it falls meanwhile");
    float sharp MEANING("Share of what is shown that is sharp");
    float before;
    float speed;
    float blur;
    float shown;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto flake_scattered(const float cosine) -> float { return 0.25F * M_1_PI_F * metal::fma(0.6F, cosine, 1.0F); }

static inline auto melted_width(const constant effect_precipitation_population& drops, const float draw) -> float {
    const float span = -expm1(-drops.slope * (drops.widths.y - drops.widths.x));
    return drops.widths.x - metal::log(1.0F - draw * span) / drops.slope;
}

static inline auto across(const float3 direction, const float3 vector) -> float3 { return vector - direction * metal::dot(vector, direction); }

static inline auto streaked(const constant effect_precipitation_frame& frame, const float blur, const float radius, const float3 toward, const float3 moving) -> Streak {
    const effect_precipitation_streak look = frame.look.streak;
    const float spread = metal::length(float2(radius, blur));
    const float speed = metal::length(moving);
    const float3 heading = safe_div(moving, float3(speed));
    const float length = 0.5F * metal::min(speed * frame.look.shutter, look.longest);
    const float before = metal::dot(toward, heading);
    const float beside = metal::length(toward - before * heading);
    const float when = length > spread ? metal::saturate(0.5F - 0.5F * before / length) : 1.0F;
    const float width = spread * metal::mix(look.tail_width, 1.0F, when);
    const float chord = metal::sqrt(metal::max(width * width - beside * beside, 0.0F));
    const auto hidden = [&](const float2 moments) __attribute__((always_inline)) {
        const float middle = before + length * (1.0F - moments.x - moments.y);
        const float half_way = metal::max(length * (moments.y - moments.x), 1e-3F * spread);
        return metal::saturate((metal::min(middle + chord, half_way) - metal::max(middle - chord, -half_way)) / (2.0F * half_way));
    };
    const effect_flash flash = frame.look.flash;
    const float inside = flash(hidden);
    const bool stopped = flash.share > 0.0F && length >= radius;
    const float even = stopped ? (1.0F - flash.share) * hidden(float2(0.0F, 1.0F)) : 0.0F;
    const float rim = look.softness > 0.0F ? 1.0F - metal::smoothstep(1.0F - look.softness, 1.0F, beside / width) : 1.0F;
    const float cover = metal::mix(look.tail_opacity, look.head_opacity, metal::powr(when, look.falloff));
    return {
        stopped ? toward + (2.0F * flash.moment - 1.0F) * length * heading : toward,
        stopped ? length * metal::min(flash.decay, 1.0F - flash.moment) : length,
        1.0F - safe_div(even, inside),
        before,
        speed,
        blur,
        inside * rim * cover * radius * radius / (spread * spread)
    };
}

template <typename Scattering>
static inline auto lamplight(const constant shading_light* const lamps, const uint count, const float3 point, const Scattering scattering) -> float3 {
    return fold(Steps<effect_precipitation_most_lamps>(count), float3(0.0F), [&](const uint index, const float3 held) {
        const graphics::shading::Light_sample seen = graphics::shading::Light{lamps[index]}.sample(point, float2(0.5F));
        return held + safe_div(seen.radiance, float3(seen.density)) * scattering(seen.direction);
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_precipitation_gusts(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant effect_precipitation_frame& frame [[buffer(0)]]) {
    const uint3 cell = grid_index();
    const effect_storm_wind winds = frame.wind;
    const shading_camera_pose camera = frame.whole.camera;
    const float curtains = frame.look.curtains;
    const Ray ray = world_ray(camera, graphics::shading::sample_position(cell.xy) * extent_of(camera.lens) / float2(texture_extent(output)));
    const float3 point = ray.origin + ray.direction * (frame.look.nearest * metal::exp2(0.5F * float(cell.z)));
    const auto blown = [&](const shading_weather_wind wind, const float time) {
        const auto swept = [&] {
            constexpr float upright = 0.2F;
            const float3 place = (point - float3(wind.velocity) * time) * float3(1.0F, upright, 1.0F) / wind.gust_length;
            return metal::exp(curtains * (gradient_noise(float4(place, safe_div(time, wind.gust_life)), branch(wind.seed, 6U)) - 0.5F * curtains));
        };
        const float3 swing = wind.gustiness > 0.0F ? wind(point, time) - float3(shading_weather_wind_at(wind, point.y)) : float3(0.0F);
        return float4(swing, curtains > 0.0F ? swept() : 1.0F);
    };
    const float4 now = blown(winds.wind, winds.since);
    output.write(winds.share < 1.0F ? metal::mix(blown(winds.before, winds.begun), now, winds.share) : now, cell);
}

[[kernel]] void effect_precipitation_light(metal::texture2d<float, metal::access::write> refracted [[texture(0)]],
    metal::texture2d<float, metal::access::write> diffused [[texture(1)]],
    metal::texture2d<float> light [[texture(2)]],
    constant effect_precipitation_frame& frame [[buffer(0)]]) {
    struct Gathered {
        float4 refracted;
        float4 diffused;
        float2 seen;
    };

    constexpr uint most_across = effect_precipitation_most_sources;
    const uint2 position = grid_position();
    const shading_camera_view seen = frame.seen;
    const shading_camera_view whole = frame.whole;
    const float2 extent = float2(texture_extent(light));
    const float wide = metal::max(metal::exp2(metal::ceil(metal::log2(metal::max(extent.x, extent.y) / float(most_across)))), 1.0F);
    const uint2 sources = uint2(metal::max(extent / wide, 1.0F));
    const auto toward = [&](const float2 texel) { return world_ray(seen, texel * extent_of(seen.camera.lens) / float2(sources)).direction; };
    const float3 sight = world_ray(whole, graphics::shading::sample_position(position) * extent_of(whole.camera.lens) / float2(texture_extent(refracted))).direction;
    const uint count = seen.camera.lens.kind == shading_camera_projection_orthographic ? 0U : sources.x * sources.y;
    const Gathered found = fold(Steps<most_across * most_across>(count), Gathered{}, [&](const uint index, const Gathered held) {
        const uint2 source(index % sources.x, index / sources.x);
        const float2 middle = graphics::shading::sample_position(source);
        const float3 direction = toward(middle);
        const float solid_angle = metal::length(metal::cross(toward(middle + float2(1.0F, 0.0F)) - direction, toward(middle + float2(0.0F, 1.0F)) - direction));
        const float cosine = metal::dot(direction, sight);
        const float2 share = solid_angle * float2(Water_sphere::mirrored(cosine) + Water_sphere::refracted(cosine), flake_scattered(cosine));
        const float4 color = seen_wide(light, edge_trilinear, middle / float2(sources), wide, 4U);
        return present(share) ? Gathered{held.refracted + share.x * color, held.diffused + share.y * color, held.seen + share} : held;
    });
    const bool unlit = metal::is_null_texture(frame.surroundings.radiance);
    const float4 mean = unlit && metal::any(found.seen <= FLT_MIN) ? seen_wide(light, edge_trilinear, float2(0.5F), metal::max(extent.x, extent.y)) : float4(0.0F);
    const auto around = [&](const float4 gathered, const float share, const float solid_angle) {
        const auto lit = [&] { return gathered + metal::max(1.0F - share, 0.0F) * float4(graphics::shading::Environment{frame.surroundings}.radiance(sight, solid_angle), 1.0F); };
        return unlit ? safe_div(gathered, float4(share), mean) : lit();
    };
    refracted.write(around(found.refracted, found.seen.x, 1.0F), position);
    diffused.write(around(found.diffused, found.seen.y, math_tau), position);
}

[[kernel]] void effect_precipitation_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float> cover [[texture(3)]],
    metal::texture2d<float, metal::access::read> shelter [[texture(4)]],
    metal::texture2d<float> light [[texture(5)]],
    metal::texture2d<float> refracted [[texture(6)]],
    metal::texture2d<float> diffused [[texture(7)]],
    metal::texture3d<float> gusts [[texture(8)]],
    metal::texture3d<float> ice [[texture(9)]],
    constant effect_precipitation_frame& frame [[buffer(0)]],
    constant effect_precipitation_population* const populations [[buffer(1)]],
    constant shading_light* const lamps [[buffer(2)]]) {
    constexpr float seam = 0.8F;
    const uint2 position = grid_position();
    const float2 at = graphics::shading::sample_position(position);
    const Scene_picture picture{frame.view, frame.seen, -INFINITY, depth, light, {}};
    const effect_precipitation look = frame.look;
    const shading_camera_pose camera = picture.view.camera;
    const shading_camera_lens whole = frame.whole.camera.lens;
    const float2 uv = at / float2(texture_extent(output));
    const float2 whole_uv = 0.5F + ((uv - 0.5F) * float2(camera.lens.size) + image_to_view_axis * (float2(camera.lens.center) - float2(whole.center))) / float2(whole.size);
    const Ray sight = picture.ray(at);
    const float2 footprint = pixel_footprint(picture.view, sight, at);
    const float3 direction = sight.direction;
    const float3 eye = float4(camera.view_to_world.rows[3]).xyz;
    const float3 aside = sight.origin - eye;
    const float4 base = sampled_or(scene, uv, float4(0.0F));
    const float shown = metal::saturate(sampled_or(cover, uv, float4(1.0F)).r);
    const float far = metal::is_null_texture(depth) ? look.farthest : metal::min(picture.distance(sight, at), 1e6F);
    const float3 sent = sampled_or(refracted, whole_uv, float4(1.0F)).rgb;
    const float3 spread = sampled_or(diffused, whole_uv, float4(1.0F)).rgb;
    const float3 facing = metal::abs(direction);
    const float greatest = metal::max3(facing.x, facing.y, facing.z);
    const uint first = facing.x == greatest ? 0U : facing.y == greatest ? 1U : 2U;
    const uint2 others(first == 0U ? 1U : 0U, first == 2U ? 1U : 2U);
    const uint3 faces(first, facing[others.x] >= facing[others.y] ? others : others.yx);
    const bool parallel = camera.lens.kind == shading_camera_projection_orthographic;
    const uint near = parallel ? 1U : 1U + uint(facing[faces.y] > seam * greatest) + uint(facing[faces.z] > seam * greatest);
    const uint sheets = look.sheets + 1U;
    const graphics::shading::Depth_shade above{frame.shelter, shelter, 0.0F};

    const auto opened = [&](const uint group) {
        const uint population = group / (near * sheets);
        const uint face = faces[group / sheets % near];
        const constant effect_precipitation_population& drops = populations[population];
        const float heading = direction[face];
        const bool ahead = heading > 0.0F;
        const float inside = ahead ? drops.place[face][2] : 1.0F - drops.place[face][2];
        const float straight = facing[face];
        const float number = metal::floor(float(look.sheets) * straight + 0.5F + inside) + float(group % sheets);
        const float away = (number - inside) * drops.pitch;
        const float2 ends = float2(away - drops.start * straight, metal::min(2.0F * drops.start, look.farthest) * straight - away) / drops.pitch + 0.5F;
        const float opacity = metal::saturate(ends.x) * metal::saturate(ends.y);
        const float distance = (metal::copysign(away, heading) - aside[face]) / heading;
        const auto met = [&]() {
            const float slice = 2.0F * metal::log2(metal::max(distance / look.nearest, 1.0F)) + 0.5F;
            const float4 gust = metal::is_null_texture(gusts) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : gusts.sample(edge_trilinear, float3(whole_uv, slice / float(gusts.get_depth())), metal::level(0.0F));
            const float3 velocity = float3(drops.velocity) + gust.xyz;
            const float radius = 0.5F * look.width * effect_precipitation_width(drops.kind, drops.widths.y);
            const float pixel = 0.65F * metal::fma(footprint.y, distance, footprint.x);
            const float blur = metal::length(float2(pixel, 0.5F * look.aperture * metal::abs(distance / look.focus - 1.0F)));
            const float reach = metal::length(float2(radius, blur)) / straight;
            const float swung = drops.kind == effect_precipitation_kind_flake ? look.sway : 0.0F;
            const float3 slid = velocity - direction * (velocity[face] / heading);
            const float open = 0.5F * metal::min(look.shutter, safe_div(look.streak.longest, metal::length(across(direction, velocity)), INFINITY));
            const float shear = float3(drops.slant.y, 0.0F, drops.slant.x)[face];
            const float2 cell = face == 1U ? float2(drops.side) : float2(drops.cell);
            const float3 drift = gust.xyz * frame.carried;
            const float3 point = aside + direction * distance - drift;
            const float2 place(drops.place[face][0], drops.place[face][1]);
            const auto flat = [&](const float3 value) { return Drop_sheet::oriented(value, face).xy + float2(shear * value.y, 0.0F); };
            const float2 center = flat(point) / cell + place;
            const float2 half_window = (metal::abs(flat(slid)) * open + reach * float2(metal::sqrt(1.0F + shear * shear), 1.0F) + swung) / cell;
            const auto window = Cell_window<2>::between(int2(metal::floor(center - half_window)), int2(metal::floor(center + half_window)), effect_precipitation_widest_window);
            const int sheet = drops.cells[face][2] + (ahead ? int(number) : 1 - int(number));
            return Drop_sheet{
                window, velocity, Drop_sheet::oriented(drift, face).xy, place, cell, shear, metal::copysign(away, heading), blur, opacity, drops.share * gust.w, sheet, population, face, window.count()
            };
        };
        const bool reached = opacity > 0.0F && distance > 0.0F && away - 0.5F * drops.pitch < far * straight;
        return reached ? met() : Drop_sheet{};
    };

    const auto visited = [&](const Drop_sheet& sheet, const uint index, const Drops_passed held) {
        const constant effect_precipitation_population& drops = populations[sheet.population];
        const int2 cell = sheet.window[index];
        const int4 site(drops.cells[sheet.face][0] + cell.x, drops.cells[sheet.face][1] + cell.y, sheet.number, int(sheet.face));
        const float4 draw = unit_draws(site, drops.key);
        const auto hung = [&]() {
            const float2 along = (float2(cell) + draw.xy - sheet.place) * sheet.sides;
            const float2 offset = float2(along.x - sheet.shear * along.y, along.y) + sheet.drift;
            const bool owned = parallel || metal::abs(sheet.depth) >= metal::max(metal::abs(offset.x), metal::abs(offset.y));
            const float gap = metal::abs(sheet.depth) + (draw.z - 0.5F) * drops.pitch;
            const auto drawn = [&]() {
                const float4 second = unit_draws(site, branch(drops.key, 1U));
                const float radius = 0.5F * look.width * effect_precipitation_width(drops.kind, melted_width(drops, second.x));
                const Flake flake{ice, site, drops.key, radius, frame.moment, drops.temperature, drops.kind == effect_precipitation_kind_graupel};
                const metal::float2x3 swing = drops.kind == effect_precipitation_kind_flake ? flake.swing(second, look.sway) : metal::float2x3(0.0F);
                const float3 drop = Drop_sheet::oriented(float3(offset, sheet.depth), sheet.face) + swing[0];
                const float3 toward = across(direction, drop - aside);
                const Streak streak = streaked(frame, sheet.blur, radius, toward, across(direction, sheet.velocity + swing[1]));

                const auto rain = [&]() {
                    constexpr float magnified = 1.7F;
                    const float turned = magnified * (streak.blur + streak.smeared) / radius;
                    const auto inverted = [&] {
                        const float3 heading = Water_sphere::turned(direction, streak.still / radius);
                        const float2 place = picture.place(camera_pixel(picture.seen, float4(heading, 0.0F)));
                        const auto beyond = [&] {
                            return metal::is_null_texture(frame.surroundings.radiance) ? sent : graphics::shading::Environment{frame.surroundings}.radiance(heading, turned * turned);
                        };
                        const float3 passed = Scene_picture::holds(place) ? picture.shown(place, turned, footprint.y).rgb : beyond();
                        const float sine = metal::min(metal::length_squared(streak.still) / (radius * radius), 1.0F);
                        const float mirrored = dielectric_fresnel(metal::sqrt(1.0F - sine), water_index);
                        return metal::mix(sent, metal::mix(passed, sent, mirrored), streak.sharp * (1.0F - metal::smoothstep(0.6F, 1.2F, turned)));
                    };
                    constexpr float oscillation = 0.02416F;
                    const float ringing = oscillation * metal::rsqrt(radius * radius * radius) * safe_div(-streak.before, streak.speed);
                    const float beaded = 1.0F + look.ringing * metal::cos(ringing + math_tau * second.y);
                    const float3 passing = turned < 1.2F && !metal::is_null_texture(light) ? inverted() : sent;
                    const float3 lit = lamplight(lamps, frame.lamp_count, eye + drop, [&](const float3 lamp) { return Water_sphere::scattered(metal::dot(lamp, direction)); });
                    return float4(passing + beaded * lit, 1.0F);
                };
                const auto snow = [&]() {
                    constexpr float facet = 0.02F;
                    const float detail = streak.smeared < radius ? streak.sharp * metal::smoothstep(1.0F, 2.5F, radius / streak.blur) : 0.0F;
                    const metal::float3x3 plane = graphics::shading::basis(safe_normalize(drop), float3(drop.z, 0.0F, -drop.x));
                    const auto formed = [&] { return flake.cover(-float2(metal::dot(streak.still, plane[0]), metal::dot(streak.still, plane[1])) / radius, streak.blur / radius); };
                    const float solid = metal::mix(flake.solid(), detail > 0.0F ? formed() : 0.0F, detail);
                    const float3 normal = flake.normal(second);
                    const float3 lit = lamplight(lamps, frame.lamp_count, eye + drop, [&](const float3 lamp) {
                        const float along_normal = metal::dot(safe_normalize(lamp - direction), normal);
                        const float squared = metal::max(along_normal * along_normal, FLT_EPSILON);
                        const float flash = flake.rimed ? 0.0F : 0.01F * M_1_PI_F / facet * metal::exp((1.0F - 1.0F / squared) / facet) / (squared * squared);
                        return flake_scattered(metal::dot(lamp, direction)) + flash;
                    });
                    return float4(spread + lit, solid);
                };

                const float share = metal::saturate(streak.shown * drops.stands_for * sheet.opacity * shown);
                const auto added = [&]() {
                    const float4 own = drops.kind == effect_precipitation_kind_drop ? rain() : snow();
                    const float closed = share * own.a;
                    return Drops_passed{held.light + held.transmission * closed * own.rgb, held.transmission * (1.0F - closed)};
                };
                return share > 0.0F && above(eye + drop) > 0.5F ? added() : held;
            };
            return owned && gap < far * facing[int(sheet.face)] ? drawn() : held;
        };
        return draw.w < sheet.share ? hung() : held;
    };

    const uint groups = shown > 0.0F && look.width > 0.0F ? near * sheets * frame.populations : 0U;
    const Drops_passed fallen = fold_groups(Steps<effect_precipitation_most_visits>(), groups, Drops_passed{float3(0.0F), 1.0F}, opened, visited);
    const float beyond = metal::max(far - look.farthest, 0.0F);
    const float2 lost = shown * float2(frame.mist * far, frame.veil * beyond);
    const float passed = metal::exp(-lost.x - lost.y);
    const float3 veil = metal::mix(sent, spread, safe_div(metal::fma(lost.y, frame.frozen, lost.x), lost.x + lost.y));
    const float3 added = metal::exp2(look.light) * float3(look.tint) * fallen.light + fallen.transmission * (1.0F - passed) * veil;
    const float open = fallen.transmission * passed;
    const float4 color(base.rgb * open + added, 1.0F - open * (1.0F - base.a));
    output.write(display_encoded(metal::min(color, float(HALF_MAX)), frame.encoding), position);
}
