#include <metal_stdlib>

#include "graphics/imaging/camera/aperture.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/varying.h"
#include "particles.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float halo_extent = 2.55F;
constexpr constant uint mote_arcs = 4U;
constexpr constant uint particle_least_lanes = 16U;
constexpr constant uint particle_most_overlaps = 512U;
constexpr constant uint particle_most_samples = 3U << 11U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Mote {
    float4 draw;
    float2 site;
    float2 velocity;
    float depth;
    float scale;
    float core;
    float optical;
    float gain;
    float share;
    float age;
};

struct Mote_path {
    float2 position;
    float2 velocity;
    float gravity;
    float shutter;
    float reflector;

    auto at(const float delay) const -> float2 { return metal::fma(float2(delay), metal::fma(float2(0.5F * delay), float2(0.0F, gravity), velocity), position); }

    auto turn(const float2 time) const -> float { return gravity != 0.0F ? metal::clamp(-velocity.y / gravity, time.x, time.y) : time.x; }

    auto reflected_y(const float y) const -> float { return metal::fma(2.0F, reflector, -y); }

    auto bounds(const float2 radius) const -> float4 {
        const float2 first = at(-shutter);
        const float2 apex = at(turn(float2(-shutter, 0.0F)));
        const float2 low = metal::min(metal::min(first, position), apex);
        const float2 high = metal::max(metal::max(first, position), apex);
        return float4(low.x, metal::min(low.y, reflected_y(high.y)), high.x, metal::min3(high.y, reflected_y(low.y), reflector)) + float4(-radius, radius);
    }
};

struct Mote_scan {
    float4 entry;
    metal::simd_vote::vote_t mask;
    uint block;
    uint found;
    bool remaining;
};

struct Mote_stack {
    float4 color;
    float4 light;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACEMENT]

inline auto mote_at(constant Particle_layer& particles, const float2 extent, const metal::float3x4 lattice, const int2 cell, const uint level) -> Mote {
    const float4 emitter = float4(particles.emitter);
    const float4 travel = lattice[1];
    const float4 slice = lattice[2];
    const bool emitted = emitter.z > 0.0F;
    const auto occupied = [=](const float2 site) __attribute__((always_inline)) { return !emitted || metal::distance_squared(site, emitter.xy) <= emitter.z * emitter.z; };
    const Scatter_lattice grid{travel.zw, int2(travel.xy), lattice[0].x, 0.0F, 1.0F, int(level)};
    const Scattered element = scatter_element(particles.elements, grid, cell, 0.0F, varied_across(extent), occupied);
    const auto placed = [&]() -> Mote {
        const float depth = metal::fma(slice.z, element.draw.y, slice.y);
        const float scale = metal::fast::powr(particles.depth, -depth);
        const float rank = -expm1(-particles.drop_range) * element.draw.w;
        const float drop = particles.drop_range > 0.0F ? metal::min(particles.drop_range, rank < 0.5F ? 2.0F * metal::atanh(rank / (2.0F - rank)) : -metal::precise::log(1.0F - rank)) : 1.0F;
        const float side = metal::min(extent.x, extent.y);
        const float core = side * scale * element.size * drop;
        const float optical = metal::fma(side * particles.defocus, metal::abs(scale - particles.focal), core);
        const float2 velocity = scale * float2(particles.velocity);
        const float2 launched = emitted ? rotation(particles.launch * (element.draw.z - 0.5F)) * velocity : velocity;
        const auto advected = [&] {
            const float age = emitted ? element.age * particles.elements.lifetime : 0.0F;
            const float duration = emitted ? metal::min(particles.shutter, age) : particles.shutter;
            const float acceleration = particles.gravity * scale;
            const uint field = seeded(particles.elements.seed);
            const uint2 streams(branch(field, 2U), branch(field, 3U));
            const auto gust = [&](const float delay) {
                const float elapsed = age + delay;
                const float2 at = element.site + elapsed * (launched + float2(0.0F, 0.5F * acceleration * elapsed));
                const float4 point(at / (scale * particles.eddy), particles.evolution * (particles.elements.time + delay), 0.0F);
                return particles.turbulence * scale * metal::clamp(2.0F * noise_pair(particles.wind, point, streams) - 1.0F, -1.0F, 1.0F);
            };
            const float2 end = gust(0.0F);
            const float2 drift = duration > 0.0F ? (end - gust(-duration)) / duration : float2(0.0F);
            return float4(metal::fma(float2(-age), drift, element.site + end), launched + drift);
        };
        const float4 motion = particles.turbulence != 0.0F && particles.eddy > 0.0F ? advected() : float4(element.site, launched);
        return Mote{element.draw, motion.xy, motion.zw, depth, scale, core, optical, element.gain, element.share, element.age};
    };
    return element.share > 0.0F ? placed() : Mote{};
}

inline auto band_mote(constant Particle_layer& particles, const float2 extent, const metal_table_texture lattices, const uint2 position) -> Mote {
    const auto window_at = [&](const uint level) { return lattices.read(uint2(3U * level, 0U)); };
    const auto placed = [&](const uint level, const uint3 held) -> uint3 {
        const float4 window = window_at(level);
        const uint count = uint(window.z) * uint(window.w);
        return held.y >= count ? uint3(level + 1U, held.y - count, 1U) : uint3(level, held.y, 0U);
    };
    const uint2 index = fold(Steps<metal_scatter_levels + 1>(metal::subsat(lattices.get_width() / 3U, 1U)), uint3(0U, position.x, 1U), placed, [](const uint3 held) { return held.z != 0U; }).xy;
    const uint first = 3U * index.x;
    const float4 window = window_at(index.x);
    const float4 slice = lattices.read(uint2(first + 2U, 0U));
    const float row = (float(position.y * particles.band) - extent.y / 2.0F) / metal::min(extent.x, extent.y) - slice.x;
    const float top = metal::floor((particles.emitter.z > 0.0F ? particles.emitter.y - particles.emitter.z : row) / window.x) - 1.0F;
    const int2 cell = int2(float2(window.y, top)) + int2(uint2(index.y % uint(window.z), index.y / uint(window.z)));
    return mote_at(particles, extent, metal::float3x4(window, lattices.read(uint2(first + 1U, 0U)), slice), cell, index.x);
}

// --- [TRAJECTORIES]

inline auto mote_path(constant Particle_layer& particles, const Mote mote, const float2 extent) -> Mote_path {
    const bool emitted = particles.emitter.z > 0.0F;
    const float age = emitted ? mote.age * particles.elements.lifetime : 0.0F;
    const float side = metal::min(extent.x, extent.y);
    const float gravity = particles.gravity * mote.scale;
    const float2 vertical(0.0F, gravity);
    const float2 site = metal::fma(float2(age), mote.velocity + 0.5F * age * vertical, mote.site);
    return {
        metal::fma(float2(side), site, extent * 0.5F),
        side * metal::fma(float2(age), vertical, mote.velocity),
        gravity * side,
        emitted ? metal::min(particles.shutter, age) : particles.shutter,
        emitted ? metal::fma(side, particles.emitter.w, 0.5F * extent.y) : INFINITY
    };
}

inline auto mote_interval(const Mote_path path, const float2 pixel, const float2 reach, const uint index) -> float2 {
    const float2 shutter(-path.shutter, 0.0F);
    const float2 displacement = pixel - path.position;
    const auto horizontal = [&] {
        const float2 bounds = (displacement.x + float2(-reach.x, reach.x)) / path.velocity.x;
        return float2(metal::max(shutter.x, metal::min(bounds.x, bounds.y)), metal::min(shutter.y, metal::max(bounds.x, bounds.y)));
    };
    const float2 time = path.velocity.x != 0.0F ? horizontal() : metal::abs(displacement.x) < reach.x ? shutter : float2(0.0F);
    const float floor = path.reflector - path.position.y;
    const float2 directly(displacement.y - reach.y, metal::min(displacement.y + reach.y, floor));
    const auto swept = [&] {
        const float turn = path.turn(time);
        const float2 interval = index < 2U ? float2(time.x, turn) : float2(turn, time.y);
        const float duration = interval.y - interval.x;
        const float first = interval.x * metal::fma(0.5F * path.gravity, interval.x, path.velocity.y);
        const float linear = duration * metal::fma(path.gravity, interval.x, path.velocity.y);
        const float quadratic = 0.5F * path.gravity * duration * duration;
        const float last = linear + quadratic;
        const bool rising = last >= 0.0F;
        const bool reflected = (index & 1U) != 0U;
        const float2 span(metal::min(0.0F, last), metal::max(0.0F, last));
        const float2 bounds = reflected ? floor + (floor - directly.yx) : directly;
        const float2 overlap(metal::max(span.x, bounds.x - first), metal::min(span.y, bounds.y - first));
        const auto crossing = [&] {
            const float2 delta = rising ? overlap : overlap.yx;
            const float scale = metal::max3(metal::abs(linear), metal::abs(quadratic), metal::max(metal::abs(delta.x), metal::abs(delta.y)));
            const float speed = linear / scale;
            const float2 rise = delta / scale;
            const float2 root = metal::sqrt(metal::max(metal::fma(float2(4.0F * (quadratic / scale)), rise, float2(speed * speed)), 0.0F));
            const float2 fraction = metal::select(metal::saturate(safe_div(2.0F * rise, speed + (rising ? root : -root))), float2(1.0F), delta == last);
            return metal::fma(float2(duration), fraction, float2(interval.x));
        };
        const bool reached = duration > 0.0F && (!reflected || span.y > floor - first);
        const bool resting = last == 0.0F && first >= bounds.x && first <= bounds.y;
        return !reached ? float2(0.0F) : overlap.y > overlap.x ? crossing() : resting ? interval : float2(0.0F);
    };
    return time.y > time.x && directly.x <= directly.y ? swept() : float2(0.0F);
}

// --- [SHADING]

inline auto aperture_extent(constant Particle_layer& particles, const float radius, const float ramp) -> float2 {
    return (radius * particles.disc.circumradius + 0.5F * ramp) / float2(particles.disc.squeeze, 1.0F);
}

inline auto mote_extent(constant Particle_layer& particles, const float radius) -> float2 {
    const float2 core = aperture_extent(particles, radius, metal::max(1.0F, particles.softness * radius));
    const float halo = particles.incandescence > 0.0F && particles.radiance > 0.0F ? halo_extent * metal::max(radius, 0.5F) : 0.0F;
    return metal::max(core, metal::max(halo, radius < 1.0F ? 0.5F : 0.0F));
}

inline auto mote_area(constant Particle_layer& particles, const metal_table_texture rule) -> float3 {
    const auto iris = particles.disc;
    const float ramp = particles.softness;
    const float3 radii = iris_radii(1.0F, particles.fringe);
    const float3 edge = iris.circumradius * radii;
    const bool round = iris_circular(iris) && iris.obstruction == 0.0F && metal::all(edge > 0.0F && edge >= ramp / 2.0F);
    const float2 extent = aperture_extent(particles, 1.0F, ramp);
    const auto mass = [&](const auto radius) { return iris_mass(iris, radius, ramp, float4(-extent, extent), rule); };
    return round ? (M_PI_F / iris.squeeze) * (edge * edge + ramp * ramp / 12.0F) : particles.fringe == 0.0F ? float3(mass(radii.x)) : mass(radii);
}

inline auto mote_covered(constant Particle_layer& particles, const float radius, const float softness, const float2 at, const float3 area) -> float3 {
    const auto resolved = [&] { return iris_weights(particles.disc, particles.fringe)(iris_outline(particles.disc)(at), radius, metal::max(softness * radius, 1.0F)).rgb; };
    const auto subpixel = [&] {
        const float2 tent = metal::saturate(1.0F - metal::abs(at));
        return metal::saturate(area * (radius * radius * tent.x * tent.y));
    };
    const float share = metal::smoothstep(0.5F, 1.0F, radius);
    return metal::mix(share < 1.0F ? subpixel() : float3(0.0F), share > 0.0F ? resolved() : float3(0.0F), share);
}

inline auto mote_twinkles(constant Particle_layer& particles, const Mote mote) -> float4 {
    constexpr float last = 3.0F;
    const uint glint = branch(seeded(particles.elements.seed), 4U);
    const float2 spark = 1024.0F * unit_draws(as_type<int4>(mote.draw), glint).xy;
    const auto level = [&](const uint step) {
        const float delay = -particles.shutter * float(step) / last;
        return noise_sample<float>(particles.glint, float4(spark, 0.0F, particles.twinkle_rate * (particles.elements.time + delay)), glint);
    };
    const bool twinkling = particles.twinkle != 0.0F && particles.radiance > 0.0F;
    const float still = twinkling ? level(0U) : 0.0F;
    const bool animated = particles.glint.dimensions >= 4 && particles.glint.basis != metal_noise_basis_code_magic && particles.twinkle_rate != 0.0F;
    return twinkling && animated && particles.shutter > 0.0F ? float4(still, level(1U), level(2U), level(3U)) : float4(still);
}

inline auto mote_twinkle(const float4 levels, const float elapsed) -> float {
    const float4 away = 3.0F * elapsed - float4(0.0F, 1.0F, 2.0F, 3.0F);
    return metal::dot(levels, float4(away.y * away.z * away.w, away.x * away.z * away.w, away.x * away.y * away.w, away.x * away.y * away.z) * float4(-1.0F, 3.0F, -3.0F, 1.0F) / 6.0F);
}

[[gnu::always_inline]] inline auto mote_paint(constant Particle_layer& particles,
    const metal_table_texture table,
    const Mote mote,
    const Mote_path path,
    const float4 twinkles,
    const float coat,
    const float3 area,
    const float2 pixel,
    const float2 extent,
    const float2 reach) {
    const uint tint = particles.color_count + particles.coating_count;
    const float optical = mote.optical;
    const float spread = safe_div(mote.core, optical);
    const float spread_squared = spread * spread;
    const float3 flux = safe_div(float3(particles.radiance * M_PI_F), area);
    const float4 spectrum = particles.radiance > 0.0F ? ramp_sample(table, 0U, particles.color_count, 0.0F, mote.draw.x) : float4(0.0F);
    const float gain = spectrum.a * mote.gain * mote.share * spread_squared;
    const float3 emitted = spectrum.rgb * gain;
    const bool luminous = gain > 0.0F && particles.radiance > 0.0F;
    const float heat = metal::mix(mote.draw.x, 1.0F - mote.age, particles.cooling);
    const float opacity_gain = mote.share * coat * (particles.incandescence > 0.0F ? metal::mix(spread_squared, spread, 0.72F) : spread_squared);
    const float char_blend = particles.covering != 0U && particles.incandescence > 0.0F ? metal::smoothstep(1.25F, 2.8F, optical) : 0.0F;
    return [emitted, flux, area, path, pixel, extent, reach, twinkles, table, &particles, optical, opacity_gain, char_blend, heat, tint, luminous](const float delay) __attribute__((always_inline)) {
        const float2 path_at = path.at(delay);
        const float2 site(path_at.x, metal::min(path_at.y, path.reflected_y(path_at.y)));
        const float2 at = pixel - site;
        const auto painted = [&] {
            const float2 oblique = (2.0F * site / extent - 1.0F) * (particles.cat_eye * optical);
            const auto opening = [&](const float radius, const float softness) {
                const float3 front = mote_covered(particles, radius, softness, at, area);
                return particles.cat_eye > 0.0F && metal::any(front > 0.0F) ? metal::min(front, mote_covered(particles, radius, softness, at - oblique, area)) : front;
            };
            const float3 covered = opening(optical, particles.softness);
            const float opacity = metal::saturate(iris_channels(covered).a * opacity_gain);
            const auto lit = [&] {
                const float3 rim = particles.rim > 0.0F && metal::any(covered > 0.0F) ? metal::max(covered - opening(optical * 0.78F, metal::max(particles.softness, 0.34F)), 0.0F) : float3(0.0F);
                const float twinkle = 1.0F - particles.twinkle * metal::saturate(mote_twinkle(twinkles, safe_div(-delay, particles.shutter)));
                const float3 energy = covered + particles.rim * rim;
                const auto hot = [&] {
                    const float trail = metal::saturate(safe_div(-delay, particles.shutter));
                    const float glow = metal::saturate(heat * (1.0F - 0.55F * trail * particles.fade));
                    const float3 color = ramp_sample(table, tint, particles.glow_count, 0.0F, glow).rgb;
                    const float radial = metal::length(at) / metal::max(optical, 0.5F);
                    const float core = metal::mix(1.0F, 1.0F - metal::smoothstep(0.52F, 0.98F, radial), char_blend);
                    const float edge = 1.0F - metal::smoothstep(1.55F, halo_extent, radial);
                    const float halo = metal::fast::exp(-1.75F * radial * radial) * edge * edge;
                    return energy * (flux * core) * metal::mix(float3(1.0F), color, particles.incandescence) + color * (0.22F * halo * particles.incandescence * particles.radiance);
                };
                return emitted * twinkle * (particles.incandescence > 0.0F ? hot() : energy * flux);
            };
            return float4(luminous ? lit() : float3(0.0F), opacity);
        };
        return optical > 0.0F && metal::all(metal::abs(at) < reach) ? painted() : float4(0.0F);
    };
}

struct Mote_exposure {
    Mote_path path;
    float2 reach;
    uint nodes;
    uint arcs;
    bool single;

    static auto of(constant Particle_layer& particles, const Mote_path path, const float2 reach, const uint nodes, const uint order) -> Mote_exposure {
        const uint arcs = particles.shutter > 0.0F ? (path.gravity != 0.0F ? 2U : 1U) * (metal::isfinite(path.reflector) ? 2U : 1U) : 1U;
        const bool still =
            particles.shutter <= 0.0F
            || (metal::all(path.velocity == 0.0F) && path.gravity == 0.0F && particles.twinkle == 0.0F && (particles.covering == 0U || particles.incandescence <= 0.0F || particles.fade == 0.0F));
        const bool single = still || (order + 1U) * arcs * nodes > particle_most_samples;
        return {path, reach, single ? 1U : nodes, arcs, single};
    }

    template <typename Sample>
    auto operator()(const Sample sample, const metal_table_texture rule, constant Particle_layer& particles, const float2 pixel, const uint index, const float4 held) const -> float4 {
        const bool open = particles.shutter > 0.0F;
        const bool incandescent = particles.covering != 0U && particles.incandescence > 0.0F;
        const uint arc = (index / nodes) * (metal::isfinite(path.reflector) ? 1U : 2U) + (path.gravity != 0.0F ? 0U : 2U);
        const float2 interval = open ? mote_interval(path, pixel, reach, arc) : float2(0.0F);
        const float duration = interval.y - interval.x;
        const float portion = open ? duration / (particles.shutter * (1.0F - particles.fade / 2.0F)) : 1.0F;
        const auto exposed = [&] {
            const float2 term = single ? float2(0.5F, 1.0F) : rule.read(uint2(index % nodes, 0U)).xy;
            const float delay = metal::mix(interval.x, interval.y, term.x);
            const float fade = safe_div(-particles.fade * delay, particles.shutter);
            const float weight = term.y * (1.0F - fade) * portion;
            const float4 light = sample(delay);
            const float alpha = incandescent ? metal::max(held.a, light.a * (1.0F - 0.32F * fade)) : metal::fma(light.a, weight, held.a);
            return float4(metal::fma(light.rgb, float3(weight), held.rgb), alpha);
        };
        return !open || duration > 0.0F ? exposed() : held;
    }
};

// --- [COMPOSITING]

inline auto mote_over(const float4 held, const float3 coat, const float4 light) -> float4 { return metal::mix(held, float4(coat, 1.0F), light.a) + float4(light.rgb, 0.0F); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void dust_field(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> lattices [[texture(1)]], constant Dust_field& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    constant Particle_layer& particles = parameters.particles;
    const float2 extent = float2(parameters.width, parameters.height);
    const uint bands = (parameters.height - 1U) / particles.band + 1U;
    const float2 rows = float2(uint2(position.y, position.y + 1U) * particles.band);
    const Mote mote = band_mote(particles, extent, lattices, position);
    const bool placed = mote.share > 0.0F && mote.optical > 0.0F;
    const float4 swept = placed ? mote_path(particles, mote, extent).bounds(mote_extent(particles, mote.optical)) : float4(0.0F);
    const bool shown = placed && swept.w > rows.x && swept.y < rows.y;
    output.write(float4(metal::select(-INFINITY, mote.depth, shown), swept.xz, float(position.x)), position);
    output.write(mote.draw, position + uint2(0U, bands));
    output.write(float4(mote.site, mote.gain, mote.age), position + uint2(0U, bands * 2U));
    output.write(float4(mote.velocity, mote.core, mote.share), position + uint2(0U, bands * 3U));
    output.write(float4(swept.yw, mote.scale, mote.optical), position + uint2(0U, bands * 4U));
    output.write(shown ? mote_twinkles(particles, mote) : float4(0.0F), position + uint2(0U, bands * 5U));
}

[[kernel, max_total_threads_per_threadgroup(256)]] void particle_layer(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> motes [[texture(1)]],
    metal::texture2d<float, metal::access::read> table [[texture(2)]],
    metal::texture2d<float, metal::access::read> field [[texture(3)]],
    metal::texture2d<float, metal::access::read> rule [[texture(4)]],
    metal::texture2d<float, metal::access::read> quadrature [[texture(5)]],
    constant Particle_layer& particles [[buffer(0)]],
    const uint width [[threads_per_simdgroup]]) {
    const uint2 position = grid_position();
    const float2 extent = float2(texture_extent(output));
    const float2 pixel = shading::sample_position(position);
    const auto depth = [&] {
        const uint2 size = texture_extent(particles.scene);
        return particles.scene.read(metal::min(uint2(pixel / extent * float2(size)), size - 1U)).r;
    };
    const float scene = metal::is_null_texture(particles.scene) ? INFINITY : depth();
    const auto coat_at = [&](const float sample) { return ramp_sample(table, particles.color_count, particles.coating_count, 0.0F, sample); };
    const float4 behind = particles.haze > 0.0F ? float4(coat_at(0.5F).rgb, 1.0F) * particles.haze : float4(0.0F);
    const float3 area = metal::simd_broadcast_first(metal::simd_is_first() ? mote_area(particles, quadrature) : float3(0.0F));
    const uint bands = motes.get_height();
    const uint row = position.y / particles.band;
    const uint count = motes.get_width();
    const auto site = [&](const uint index) { return index < count ? motes.read(uint2(index, row)) : float4(-INFINITY); };
    const auto plane = [&](const uint column, const uint index) { return field.read(uint2(column, row + index * bands)); };
    const Worker worker = Worker::active();
    const float left = float(metal::simd_min(position.x));
    const float right = float(metal::simd_max(position.x) + 1U);
    const bool aligned = worker.lanes >= particle_least_lanes && metal::simd_min(row) == metal::simd_max(row);
    const uint stride = aligned ? worker.lanes : 1U;
    metal::array<ushort, particle_most_overlaps> overlaps;
    const auto crossed = [&](const float4 texel) {
        const auto within = [&] {
            const float4 span = plane(uint(texel.w), 4U);
            return span.x < pixel.y + 0.5F && span.y > pixel.y - 0.5F && particles.nearest < scene * span.z;
        };
        return texel.y < pixel.x + 0.5F && texel.z > pixel.x - 0.5F && within();
    };
    const auto loaded = [&](const Mote_scan held) {
        const uint base = held.block * stride;
        const float4 entry = site(aligned ? base + worker.lane : base);
        const bool present = metal::isfinite(entry.x);
        const auto mask =
            aligned ? metal::extract_bits(static_cast<metal::simd_vote::vote_t>(metal::simd_ballot(present && entry.y < right && entry.z > left)), 0U, width) : metal::simd_vote::vote_t(present);
        return Mote_scan{entry, mask, held.block + 1U, held.found, (aligned ? metal::simd_all(present) : present) && held.block + 1U < (count + stride - 1U) / stride};
    };
    const auto scanned = [&](const uint, const Mote_scan before) {
        const Mote_scan held = before.mask == 0U ? loaded(before) : before;
        const auto visited = [&] {
            const float4 texel = aligned ? metal::simd_broadcast(held.entry, ushort(metal::ctz(held.mask))) : held.entry;
            const bool kept = crossed(texel);
            kept ? void(overlaps[held.found % particle_most_overlaps] = ushort(texel.w)) : void();
            return Mote_scan{held.entry, held.mask & (held.mask - 1U), held.block, held.found + uint(kept), held.remaining};
        };
        return held.mask != 0U ? visited() : held;
    };
    const uint found =
        fold(Steps<uint(particle_most_candidates) + uint(particle_most_candidates) / particle_least_lanes>(), Mote_scan{float4(0.0F), 0U, 0U, 0U, count > 0U}, scanned, [](const Mote_scan held) {
            return held.remaining || held.mask != 0U;
        }).found;
    const uint hidden = metal::subsat(found, uint(particle_most_overlaps));
    const uint nodes = metal::min(rule.get_width(), uint(particle_most_nodes));

    struct Overlap {
        Mote mote;
        Mote_exposure exposure;
        float4 twinkles;
        uint count;
    };

    const auto opened = [&](const uint order) {
        const uint column = overlaps[(hidden + order) % particle_most_overlaps];
        const float4 span = plane(column, 4U);
        const float4 emitter = plane(column, 2U);
        const float4 motion = plane(column, 3U);
        const Mote mote{plane(column, 1U), emitter.xy, motion.xy, 0.0F, span.z, motion.z, span.w, emitter.z, motion.w, emitter.w};
        const auto exposure = Mote_exposure::of(particles, mote_path(particles, mote, extent), mote_extent(particles, mote.optical) + 0.5F, nodes, order);
        return Overlap{mote, exposure, plane(column, 5U), exposure.nodes * exposure.arcs};
    };
    const auto exposed = [&](const Overlap held, const uint index, const Mote_stack stack) {
        const float4 coat = particles.covering != 0U ? coat_at(held.mote.draw.x) : float4(0.0F);
        const auto sampled = mote_paint(particles, table, held.mote, held.exposure.path, held.twinkles, coat.a, area, pixel, extent, held.exposure.reach);
        const float4 light = held.exposure(sampled, rule, particles, pixel, index, stack.light);
        return index + 1U < held.count ? Mote_stack{stack.color, light} : Mote_stack{mote_over(stack.color, coat.rgb, float4(light.rgb, metal::saturate(light.a))), float4(0.0F)};
    };
    constexpr uint budget = particle_most_samples + (mote_arcs + 1U) * particle_most_overlaps;
    const Mote_stack drawn = fold_groups(Steps<budget>(), found - hidden, Mote_stack{behind, float4(0.0F)}, opened, exposed);
    output.write(drawn.color, position);
}
