#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#include "precipitation.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::array<uint2, 3> sheet_axes{{uint2(2U, 1U), uint2(0U, 2U), uint2(0U, 1U)}};

// --- [TYPES] ---------------------------------------------------------------------------

struct View_ray {
    float3 eye;
    float3 offset;
    float3 direction;
    float2 breadth;

    static auto through(const constant effect_precipitation_frame& frame, const float2 position) -> View_ray {
        const metal_camera_parameters camera = frame.view.camera;
        const float2 at = metal::fma(position, float2(frame.pitch), float2(frame.corner)) - float2(frame.view.jitter);
        const Ray ray = world_ray(camera, at);
        const Ray right = world_ray(camera, at + float2(frame.pitch.x, 0.0F));
        const Ray below = world_ray(camera, at + float2(0.0F, frame.pitch.y));
        const auto apart = [](const float3 first, const float3 second, const float3 third) { return metal::max(metal::distance(first, second), metal::distance(first, third)); };
        const float3 eye = float4(camera.view_to_world.rows[3]).xyz;
        return {eye, ray.origin - eye, ray.direction, float2(apart(ray.origin, right.origin, below.origin), apart(ray.direction, right.direction, below.direction))};
    }

    auto pixel(const float distance) const -> float { return 0.65F * metal::fma(breadth.y, distance, breadth.x); }

    auto across(const float3 vector) const -> float3 { return vector - direction * metal::dot(vector, direction); }
};

struct Drop_sheet {
    Cell_window<2> window;
    float4 gust;
    float2 place;
    float shear;
    float depth;
    float distance;
    float opacity;
    int number;
    uint population;
    uint face;
    uint count;
};

struct Drops_passed {
    float3 light;
    float transmission;
};

struct Streak {
    float3 toward;
    float before;
    float speed;
    float half_length;
    float blur;
    float shown;
};

struct Flake {
    int4 site;
    uint key;
    float radius;
    float moment;
    float temperature;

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

    auto cover(const float2 point, const float pixel) const -> float {
        constexpr uint most_crystals = 5U;
        constexpr float crystal_width = 0.0015F;
        const uint count = uint(metal::clamp(metal::ceil(2.0F * radius / crystal_width), 1.0F, float(most_crystals)));
        const auto crystal = [&](const uint index, const float held) {
            const float4 first = unit_draws(site, branch(key, 2U + 2U * index));
            const float4 second = unit_draws(site, branch(key, 3U + 2U * index));
            const bool alone = count == 1U;
            const float lying = metal::mix(0.35F, 1.0F, first.z);
            const metal::float2x2 leaned(1.0F, 0.0F, 0.0F, 1.0F / lying);
            const Snow_crystal grown{
                Snow_crystal::habit_at(temperature, second.x),
                rotation(math_tau * turns(first.w, second.y)) * leaned * rotation(math_tau * first.y),
                alone ? float2(0.0F) : 0.5F * metal::sqrt(first.x) * bearing(math_tau * second.z),
                alone ? 1.0F : metal::mix(0.45F, 0.7F, second.w)
            };
            return held + (1.0F - held) * grown.cover(point, pixel);
        };
        return fold(Steps<most_crystals>(count), 0.0F, crystal);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto melted_width(const constant effect_precipitation_population& drops, const float draw) -> float {
    const float span = -expm1(-drops.slope * (drops.widths.y - drops.widths.x));
    return drops.widths.x - metal::log(1.0F - draw * span) / drops.slope;
}

static inline auto drop_radius(const constant effect_precipitation_frame& frame, const shading_weather_form form, const float melted) -> float {
    return 0.5F * frame.width * (form == shading_weather_form_snow ? shading_weather_flake_width(melted) : melted);
}

static inline auto streaked(const constant effect_precipitation_frame& frame, const View_ray sight, const float distance, const float radius, const float3 toward, const float3 velocity) -> Streak {
    const effect_precipitation_streak look = frame.streak;
    const float pixel = sight.pixel(distance);
    const float unfocused = 0.5F * frame.aperture * metal::abs(distance * frame.inverse_focus - 1.0F);
    const float blur = metal::sqrt(pixel * pixel + unfocused * unfocused);
    const float spread = metal::sqrt(radius * radius + blur * blur);
    const float3 moving = sight.across(velocity);
    const float speed = metal::length(moving);
    const float3 heading = safe_div(moving, float3(speed));
    const float length = 0.5F * metal::min(speed * frame.shutter, look.longest);
    const float before = metal::dot(toward, heading);
    const float beside = metal::length(toward - before * heading);
    const float when = length > spread ? metal::saturate(0.5F - 0.5F * before / length) : 1.0F;
    const float width = spread * metal::mix(look.tail_width, 1.0F, when);
    const float chord = metal::sqrt(metal::max(width * width - beside * beside, 0.0F));
    const float stretch = metal::max(length, 1e-3F * spread);
    const float inside = metal::saturate((metal::min(before + chord, stretch) - metal::max(before - chord, -stretch)) / (2.0F * stretch));
    const float rim = look.softness > 0.0F ? 1.0F - metal::smoothstep(1.0F - look.softness, 1.0F, beside / width) : 1.0F;
    const float cover = metal::mix(look.tail_opacity, look.head_opacity, metal::powr(when, look.falloff));
    return {toward, before, speed, length, blur, inside * rim * cover * radius * radius / (spread * spread)};
}

template <typename Scattering>
static inline auto lamplight(const constant metal_light* const lamps, const uint count, const float3 point, const Scattering scattering) -> float3 {
    return fold(Steps<effect_precipitation_most_lamps>(count), float3(0.0F), [&](const uint index, const float3 held) {
        const shading::Light_sample seen = shading::Light{lamps[index]}.sample(point, float2(0.5F));
        return held + safe_div(seen.radiance, float3(seen.density)) * scattering(seen.direction);
    });
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_precipitation_gusts(metal::texture3d<float, metal::access::write> output [[texture(0)]], constant effect_precipitation_air& air [[buffer(0)]]) {
    const uint3 cell = grid_index();
    const metal_camera_parameters camera = air.camera;
    const shading_weather_wind wind = air.wind;
    const Ray ray = world_ray(camera, metal::fma(float2(cell.xy) + 0.5F, float2(air.pitch), float2(air.corner)));
    const float3 point = ray.origin + ray.direction * (air.nearest * metal::exp2(0.5F * float(cell.z)));
    const float3 mean(shading_weather_wind_at(wind, point.y));
    const auto swept = [&] {
        constexpr float upright = 0.2F;
        const float3 place = (point - float3(wind.velocity) * air.time) * float3(1.0F, upright, 1.0F) / wind.gust_length;
        const float deviation = gradient_noise(float4(place, safe_div(air.time, wind.gust_life)), branch(wind.seed, 6U)) / noise_deviation;
        return metal::exp(air.curtains * (deviation - 0.5F * air.curtains));
    };
    output.write(float4(wind.gustiness > 0.0F ? wind(point, air.time) - mean : float3(0.0F), air.curtains > 0.0F ? swept() : 1.0F), cell);
}

[[kernel]] void effect_precipitation_light(metal::texture2d<float, metal::access::write> refracted [[texture(0)]],
    metal::texture2d<float, metal::access::write> diffused [[texture(1)]],
    metal::texture2d<float> levels [[texture(2)]],
    constant effect_precipitation_frame& frame [[buffer(0)]],
    constant uint& level [[buffer(1)]]) {
    struct Gathered {
        float4 refracted;
        float4 diffused;
        float2 seen;
    };

    constexpr uint most_sources = 4096U;
    const uint2 position = grid_position();
    const float2 whole = float2(texture_extent(levels));
    const uint2 sources = texture_extent(levels, level);
    const metal_camera_parameters camera = frame.view.camera;
    const auto toward = [&](const float2 share) { return world_ray(camera, metal::fma(share * whole, float2(frame.pitch), float2(frame.corner))).direction; };
    const float3 sight = toward((float2(position) + 0.5F) / float2(texture_extent(refracted)));
    const Gathered found = fold(Steps<most_sources>(sources.x * sources.y), Gathered{}, [&](const uint index, const Gathered held) {
        const uint2 source(index % sources.x, index / sources.x);
        const float3 direction = toward((float2(source) + 0.5F) / float2(sources));
        const float3 beside = toward((float2(source) + float2(1.5F, 0.5F)) / float2(sources)) - direction;
        const float3 below = toward((float2(source) + float2(0.5F, 1.5F)) / float2(sources)) - direction;
        const float solid_angle = metal::length(metal::cross(beside, below));
        const float cosine = metal::dot(direction, sight);
        const float2 share = solid_angle * float2(Water_sphere::mirrored(cosine) + Water_sphere::refracted(cosine), flake_scattered(cosine));
        const float4 color = levels.read(source, level);
        const bool valid = present(share.x) && present(share.y);
        return valid ? Gathered{held.refracted + share.x * color, held.diffused + share.y * color, held.seen + share} : held;
    });
    const auto around = [&](const float4 light, const float seen, const float solid_angle) {
        const auto lit = [&] { return light + metal::max(1.0F - seen, 0.0F) * float4(shading::Environment{frame.surroundings}.radiance(sight, solid_angle), 1.0F); };
        return metal::is_null_texture(frame.surroundings.radiance) ? safe_div(light, float4(seen)) : lit();
    };
    refracted.write(around(found.refracted, found.seen.x, 1.0F), position);
    diffused.write(around(found.diffused, found.seen.y, math_tau), position);
}

[[kernel]] void effect_precipitation_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    metal::texture2d<float> cover [[texture(3)]],
    metal::texture2d<float, metal::access::read> shelter [[texture(4)]],
    metal::texture2d<float> levels [[texture(5)]],
    metal::texture2d<float> refracted [[texture(6)]],
    metal::texture2d<float> diffused [[texture(7)]],
    metal::texture3d<float> gusts [[texture(8)]],
    constant effect_precipitation_frame& frame [[buffer(0)]],
    constant effect_precipitation_population* const populations [[buffer(1)]],
    constant metal_light* const lamps [[buffer(2)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear, metal::mip_filter::linear);
    constexpr float seam = 0.8F;
    const uint2 position = grid_position();
    const uint2 size = texture_extent(output);
    const float2 uv = shading::sample_position(position) / float2(size);
    const View_ray sight = View_ray::through(frame, shading::sample_position(position));
    const float4 base = metal::is_null_texture(scene) ? float4(0.0F) : scene.sample(smooth, uv, metal::level(0.0F));
    const float shown = metal::is_null_texture(cover) ? 1.0F : metal::saturate(cover.sample(smooth, uv).r);
    const auto measured = [&] {
        const uint2 extent = texture_extent(depth);
        return shading::surface_distance(frame.view, {sight.eye + sight.offset, sight.direction}, depth, metal::min(uint2(uv * float2(extent)), extent - 1U));
    };
    const float far = metal::is_null_texture(depth) ? frame.farthest : metal::min(measured(), 1e6F);
    const float4 sent = metal::is_null_texture(refracted) ? float4(1.0F) : refracted.sample(smooth, uv);
    const float4 spread = metal::is_null_texture(diffused) ? float4(1.0F) : diffused.sample(smooth, uv);
    const float3 facing = metal::abs(sight.direction);
    const float greatest = metal::max3(facing.x, facing.y, facing.z);
    const uint first = facing.x == greatest ? 0U : facing.y == greatest ? 1U : 2U;
    const uint2 others(first == 0U ? 1U : 0U, first == 2U ? 1U : 2U);
    const uint3 faces(first, facing[others.x] >= facing[others.y] ? others : others.yx);
    const uint near = 1U + uint(facing[faces.y] > seam * greatest) + uint(facing[faces.z] > seam * greatest);
    const uint sheets = frame.sheets + 1U;
    const metal_depth_coding sheltered = frame.shelter.depth;

    const auto opened = [&](const uint group) __attribute__((always_inline)) {
        const uint population = group / (near * sheets);
        const uint face = faces[group / sheets % near];
        const constant uint2& axes = sheet_axes[face];
        const constant effect_precipitation_population& drops = populations[population];
        const float heading = sight.direction[face];
        const bool ahead = heading > 0.0F;
        const float inside = ahead ? drops.place[face][2] : 1.0F - drops.place[face][2];
        const float straight = facing[face];
        const float number = metal::floor(float(frame.sheets) * straight + 0.5F + inside) + float(group % sheets);
        const float away = (number - inside) * drops.pitch;
        const float2 ends = float2(away - drops.start * straight, metal::min(2.0F * drops.start, frame.farthest) * straight - away) / drops.pitch + 0.5F;
        const float opacity = metal::saturate(ends.x) * metal::saturate(ends.y);
        const float distance = (metal::copysign(away, heading) - sight.offset[face]) / heading;
        const auto met = [&]() __attribute__((always_inline)) {
            const float slice = 2.0F * metal::log2(metal::max(distance / frame.nearest, 1.0F)) + 0.5F;
            const float4 gust = metal::is_null_texture(gusts) ? float4(0.0F, 0.0F, 0.0F, 1.0F) : gusts.sample(smooth, float3(uv, slice / float(gusts.get_depth())));
            const float3 velocity = float3(drops.velocity) + gust.xyz;
            const float radius = drop_radius(frame, drops.form, drops.widths.y);
            const float unfocused = 0.5F * frame.aperture * metal::abs(distance * frame.inverse_focus - 1.0F);
            const float reach = metal::sqrt(radius * radius + unfocused * unfocused + sight.pixel(distance) * sight.pixel(distance)) / metal::abs(heading);
            const float swung = drops.form == shading_weather_form_snow ? frame.sway : 0.0F;
            const float3 slid = velocity - sight.direction * (velocity[face] / heading);
            const float open = 0.5F * metal::min(frame.shutter, safe_div(frame.streak.longest, metal::length(sight.across(velocity)), INFINITY));
            const float shear = face == 0U ? drops.slant.y : face == 2U ? drops.slant.x : 0.0F;
            const float2 cell = face == 1U ? float2(drops.side) : float2(drops.cell);
            const float3 point = sight.offset + sight.direction * distance - gust.xyz * frame.carried;
            const float2 place(drops.place[face][0], drops.place[face][1]);
            const float2 at = float2(point[axes.x] + shear * point.y, point[axes.y]) / cell + place;
            const float2 half_window = (metal::abs(float2(slid[axes.x] + shear * slid.y, slid[axes.y])) * open + reach * float2(metal::sqrt(1.0F + shear * shear), 1.0F) + swung) / cell;
            const auto window = Cell_window<2>::between(int2(metal::floor(at - half_window)), int2(metal::floor(at + half_window)), effect_precipitation_widest_window);
            const int sheet = drops.cells[face][2] + (ahead ? int(number) : 1 - int(number));
            return Drop_sheet{window, gust, place, shear, metal::copysign(away, heading), distance, opacity, sheet, population, face, window.count()};
        };
        const bool reached = opacity > 0.0F && distance > 0.0F && away - 0.5F * drops.pitch < far * straight;
        return reached ? met() : Drop_sheet{};
    };

    const auto visited = [&](const Drop_sheet sheet, const uint index, const Drops_passed held) __attribute__((always_inline)) {
        const constant effect_precipitation_population& drops = populations[sheet.population];
        const constant uint2& axes = sheet_axes[sheet.face];
        const int2 cell = sheet.window[index];
        const int4 site(drops.cells[sheet.face][0] + cell.x, drops.cells[sheet.face][1] + cell.y, sheet.number, int(sheet.face));
        const float4 draw = unit_draws(site, drops.key);
        const float2 sides = sheet.face == 1U ? float2(drops.side) : float2(drops.cell);
        const float2 along = (float2(cell) + draw.xy - sheet.place) * sides;
        const auto hung = [&]() __attribute__((always_inline)) {
            const float height = sheet.face == 1U ? 0.0F : along.y;
            const float3 in_sheet = sheet.gust.xyz * frame.carried;
            const float3 lying = lanes_of<3, float>([&](const int axis) {
                return uint(axis) == sheet.face ? sheet.depth : uint(axis) == axes.x ? along.x - sheet.shear * height + in_sheet[axis] : along.y + in_sheet[axis];
            });
            const float3 away = metal::abs(lying);
            const bool owned = away[int(sheet.face)] >= metal::max(away[int(axes.x)], away[int(axes.y)]);
            const float gap = metal::abs(sheet.depth) + (draw.z - 0.5F) * drops.pitch;
            const auto drawn = [&]() __attribute__((always_inline)) {
                const float4 second = unit_draws(site, branch(drops.key, 1U));
                const bool snow = drops.form == shading_weather_form_snow;
                const float radius = drop_radius(frame, drops.form, melted_width(drops, second.x));
                const Flake flake{site, drops.key, radius, frame.moment, frame.temperature};
                const metal::float2x3 swing = snow ? flake.swing(second, frame.sway) : metal::float2x3(0.0F);
                const float3 drop = lying + swing[0];
                const float3 toward = sight.across(drop - sight.offset);
                const Streak streak = streaked(frame, sight, sheet.distance, radius, toward, float3(drops.velocity) + sheet.gust.xyz + swing[1]);

                const auto dry = [&] {
                    const Projected above = camera_pixel(frame.shelter, float4(sight.eye + drop, 1.0F));
                    const float2 extent(frame.shelter.camera.lens.width, frame.shelter.camera.lens.height);
                    const float2 place = above.point / extent;
                    const bool seen = present(place) && metal::all(place >= 0.0F && place < 1.0F);
                    return seen && above.depth > sheltered(shelter.read(uint2(place * float2(texture_extent(shelter)))).r);
                };
                const auto rain = [&]() __attribute__((always_inline)) {
                    constexpr float magnified = 1.7F;
                    const float turned = magnified * (streak.blur + streak.half_length) / radius;
                    const auto inverted = [&] {
                        const float3 heading = Water_sphere::turned(sight.direction, toward / radius);
                        const float2 seen = (camera_pixel(frame.view, float4(heading, 0.0F)).point - float2(frame.corner)) / float2(frame.pitch);
                        const float2 at = seen / float2(size);
                        const bool pictured = present(at) && metal::all(at > 0.0F && at < 1.0F);
                        const float level = metal::log2(metal::max(turned / metal::max(sight.breadth.y, FLT_MIN), 1.0F));
                        const auto beyond = [&] {
                            return metal::is_null_texture(frame.surroundings.radiance) ? sent.rgb : shading::Environment{frame.surroundings}.radiance(heading, turned * turned);
                        };
                        const float3 light = pictured ? levels.sample(smooth, at, metal::level(level)).rgb : beyond();
                        const float sine = metal::min(metal::length_squared(toward) / (radius * radius), 1.0F);
                        const float mirrored = dielectric_fresnel(metal::sqrt(1.0F - sine), Water_sphere::index);
                        return metal::mix(metal::mix(light, sent.rgb, mirrored), sent.rgb, metal::smoothstep(0.6F, 1.2F, turned));
                    };
                    constexpr float oscillation = 0.02416F;
                    const float ringing = oscillation * metal::rsqrt(radius * radius * radius) * safe_div(-streak.before, streak.speed);
                    const float beaded = 1.0F + frame.ringing * metal::cos(ringing + math_tau * second.y);
                    const float3 passing = turned < 1.2F && !metal::is_null_texture(levels) ? inverted() : sent.rgb;
                    const float3 lit = lamplight(lamps, frame.lamps, sight.eye + drop, [&](const float3 lamp) { return Water_sphere::scattered(metal::dot(lamp, sight.direction)); });
                    return float4(passing + beaded * lit, 1.0F);
                };
                const auto fluff = [&]() __attribute__((always_inline)) {
                    constexpr float filled = 0.45F;
                    constexpr float facet = 0.02F;
                    const float detail = streak.half_length < radius ? metal::smoothstep(1.0F, 2.5F, radius / streak.blur) : 0.0F;
                    const metal::float3x3 plane = shading::basis(safe_normalize(drop));
                    const auto formed = [&] { return flake.cover(-float2(metal::dot(toward, plane[0]), metal::dot(toward, plane[1])) / radius, streak.blur / radius); };
                    const float solid = metal::mix(filled, detail > 0.0F ? formed() : 0.0F, detail);
                    const float3 normal = flake.normal(second);
                    const float3 lit = lamplight(lamps, frame.lamps, sight.eye + drop, [&](const float3 lamp) {
                        const float along_normal = metal::dot(safe_normalize(lamp - sight.direction), normal);
                        const float squared = metal::max(along_normal * along_normal, FLT_EPSILON);
                        const float flash = 0.01F * M_1_PI_F / facet * metal::exp((1.0F - 1.0F / squared) / facet) / (squared * squared);
                        return flake_scattered(metal::dot(lamp, sight.direction)) + flash;
                    });
                    return float4(spread.rgb + lit, solid);
                };

                const float share = metal::saturate(streak.shown * drops.stands_for * sheet.opacity * shown);
                const auto added = [&]() __attribute__((always_inline)) {
                    const float4 light = snow ? fluff() : rain();
                    const float closed = share * light.a;
                    return Drops_passed{held.light + held.transmission * closed * light.rgb, held.transmission * (1.0F - closed)};
                };
                return share > 0.0F && (metal::is_null_texture(shelter) || !dry()) ? added() : held;
            };
            return owned && gap < far * facing[int(sheet.face)] ? drawn() : held;
        };
        return draw.w < drops.share * sheet.gust.w ? hung() : held;
    };

    const Drops_passed fallen = fold_groups(Steps<effect_precipitation_most_visits>(), near * sheets * frame.populations, Drops_passed{float3(0.0F), 1.0F}, opened, visited);
    const float beyond = metal::max(far - frame.farthest, 0.0F);
    const float2 lost = shown * float2(frame.mist * far, frame.veil * beyond);
    const float passed = metal::exp(-lost.x - lost.y);
    const float3 veil = metal::mix(sent.rgb, spread.rgb, safe_div(metal::fma(lost.y, frame.frozen, lost.x), lost.x + lost.y));
    const float3 light = float3(frame.light) * fallen.light + fallen.transmission * (1.0F - passed) * veil;
    const float open = fallen.transmission * passed;
    const float4 color(base.rgb * open + light, 1.0F - open * (1.0F - base.a));
    output.write(display_encoded(metal::min(color, float(HALF_MAX)), frame.encoding), position);
}
