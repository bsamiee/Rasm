#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/material.h"
#include "graphics/effects/surface.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/noise.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Bond : uint { running, flemish, herringbone, patterned };

enum class Machining : uint { linear, circular, crossed };

// --- [MODELS] --------------------------------------------------------------------------

struct Surface_material {
    float4 color;
    float4 features;
    float height;
    float2 orientation;
    float roughness;
    float metalness;
    float sheen;
    float anisotropy_weight;
};

struct Material_field {
    shader_surface_finish finish;
    const device uchar* payload;

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }

    auto drawn(const float2 cell, const uint stream) const -> float4 { return white(cell, branch(finish.seed, stream)); }

    auto built(const float4 color,
        const float height,
        const float roughness,
        const float4 features = float4(0.0F),
        const float2 orientation = float2(1.0F, 0.0F),
        const float anisotropy_weight = 1.0F,
        const float conductor_coverage = 0.0F) const -> Surface_material {
        return {color, features, height, orientation, metal::saturate(roughness), metal::mix(finish.metalness, 1.0F, conductor_coverage), finish.sheen, anisotropy_weight};
    }
};

template <typename Pattern>
static inline auto material_payload(const device Pattern& pattern) -> const device uchar* {
    return step_after<Pattern>(reinterpret_cast<const device uchar*>(&pattern));
}

// --- [PATTERNS] --------------------------------------------------------------------------

static inline auto cell_index(const float cell, const uint period) -> uint { return uint(wrapped_index(metal_wrap_mode_code_periodic, int(cell), int(period))); }

static inline auto axial_moment(const float2 direction) -> float2 { return float2(direction.x * direction.x - direction.y * direction.y, 2.0F * direction.x * direction.y); }

static inline auto planar_width(const Surface_location at, const float2 scale = float2(1.0F)) -> float {
    return Surface_location{at.point, float3(at.dx.xy * scale, 0.0F), float3(at.dy.xy * scale, 0.0F)}.footprint();
}

static inline auto planar_span(const Surface_location at) -> float2 { return metal::abs(at.dx.xy) + metal::abs(at.dy.xy); }

static inline auto detail_weight(const float span) -> float { return 1.0F - metal::smoothstep(0.25F, 1.0F, span); }

template <typename T, typename Primitive>
static inline auto periodic_average(const T phase, const T span, const T mean, const T sample, const Primitive integral) -> T {
    const T start = metal::fract(metal::fract(phase) - metal::fract(0.5F * span));
    const T end = start + metal::fract(span);
    const T area = integral(metal::min(end, 1.0F)) - integral(start) + integral(metal::max(end - 1.0F, 0.0F));
    const auto integrated = span > 0x1p-10F;
    return metal::select(sample, (mean * metal::floor(span) + area) / metal::select(T(1.0F), span, integrated), integrated);
}

template <typename T>
static inline auto periodic_band(const T phase, const T span, const T fraction) -> T {
    const T shifted = phase + 0.5F * fraction;
    const T inside = T(metal::fract(shifted) < fraction);
    return metal::saturate(periodic_average(shifted, span, fraction, inside, [&](const T x) { return metal::min(x, fraction); }));
}

template <typename T>
static inline auto filtered_gradient(const T point, const float span, const uint seed) -> float {
    const float resolved = detail_weight(span);
    return resolved > 0.0F ? resolved * gradient_noise(point, seed) : 0.0F;
}

template <typename Value, typename Sample>
static inline auto filtered_octaves(const Value zero, const float span, const metal_octaves_parameters octaves, const Sample sample) -> Value {
    struct Moments {
        Value value;
        Value sum;
        float total;
    };

    const auto layer = [&](const Moments held, const float2 scale, const float amplitude, const float weight) {
        const float visible = detail_weight(scale.y);
        const Value signal = visible > 0.0F ? visible * sample(scale.x) : zero;
        const Value sum = held.sum + amplitude * signal;
        const float total = held.total + amplitude;
        return Moments{metal::mix(held.value, sum / total, weight), sum, total};
    };
    return span < 1.0F ? octave_fold(Moments{zero, zero, 0.0F}, float2(1.0F, span), octaves, layer, [](const Moments held) { return held.value; }) : zero;
}

template <typename T>
static inline auto filtered_fbm(const T point, const float span, const metal_octaves_parameters octaves, const uint seed) -> float {
    return filtered_octaves(0.0F, span, octaves, [&](const float frequency) { return gradient_noise(point * frequency, seed); });
}

static inline auto noise_steps(const Surface_location at, const float frequency, const uint seed) -> float3 {
    const float4 sample = gradient_noise_slope(at.point * frequency, seed);
    return float3(sample.w, at.differential(sample.xyz * frequency));
}

static inline auto filtered_fbm(const Surface_location at, const metal_octaves_parameters octaves, const uint seed) -> float3 {
    return filtered_octaves(float3(0.0F), at.footprint(), octaves, [&](const float frequency) { return noise_steps(at, frequency, seed); });
}

static inline auto harmonic(const Surface_location at, const float phase, const float3 frequency) -> float2 {
    const float2 span = metal::min(metal::abs(at.differential(frequency)), 0.5F);
    const float2 window = (1.0F - metal::smoothstep(float2(0.25F), float2(0.5F), span)) * safe_div(metal::sinpi(span), M_PI_F * span, float2(1.0F));
    const float response = window.x * window.y;
    return float2(response * metal::cospi(2.0F * phase), response);
}

struct Paper {
    shader_paper record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const device shader_paper_fold* const folds = field.items<shader_paper_fold>();
        const auto crease = [&](const uint index, const float accumulated) {
            const shader_paper_fold profile = folds[index];
            const float2 normal = bearing(profile.angle);
            const float distance = metal::abs(metal::dot(at.point.xy - profile.center, normal));
            const float width = metal::length(at.differential(float3(normal, 0.0F)));
            return accumulated + profile.relief * metal::fast::exp(-distance / metal::max(record.scale * 5.0F, width));
        };
        const float folded = fold(0U, record.folds, 1U, 0.0F, crease);
        const auto textured = [&](const float2 frequency, const uint seed, const float strength) {
            const float2 scale = frequency / record.scale;
            const float resolved = metal::saturate(1.0F - planar_width(at, scale));
            return resolved > 0.0F ? strength * resolved * gradient_noise(at.point.xy * scale, seed) : 0.0F;
        };
        const float fibers = textured(float2(0.35F, 4.5F), field.finish.seed, record.fiber);
        const float tooth = textured(float2(2.3F), branch(field.finish.seed, 1U), record.tooth);
        const float laid = harmonic(at, at.point.y / record.laid, float3(0.0F, 1.0F / record.laid, 0.0F)).x;
        const float grain = fibers + tooth + 0.2F * record.fiber * laid;
        return field.built(
            record.tint * float4(float3(1.0F + 0.06F * grain - 0.08F * folded), 1.0F), (grain + folded) * (0.13F * record.scale), field.finish.roughness, float4(fibers, tooth, laid, folded));
    }
};

struct Timber {
    shader_timber record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 board = at.point.xy / record.board;
        const float2 base = metal::floor(board);
        const float2 tile = board - base;
        const float4 draw = field.drawn(base, 1U);
        const auto turn = rotation(record.cut_angle);
        const float3 cut = float3(turn * (tile * record.board), at.point.z) + float3(draw.xy * 0.18F, 0.014F + 0.19F * draw.z);
        const auto trunk_step = [&](const float3 step) { return float3(turn * step.xy, step.z).xzy / record.ring_spacing; };
        const Surface_location trunk{cut.xzy / record.ring_spacing, trunk_step(at.dx), trunk_step(at.dy)};
        const auto grain = [&](const float3 scale) { return Surface_location{trunk.point * scale, trunk.dx * scale, trunk.dy * scale}; };
        const auto warp_field = grain(float3(0.08F, 0.37F, 0.37F));
        const float warp = filtered_fbm(warp_field.point, warp_field.footprint(), {2.0F, 0.55F, 2.2F}, field.finish.seed);
        const float2 radial = trunk.point.yz + float2(warp, 0.55F * warp) * record.fiber_distortion;
        const float2 normal = safe_normalize(radial);
        const float2 phase_step = metal::abs(trunk.differential(float3(0.04F, normal)));
        const float fraction = metal::saturate(record.latewood_fraction);
        const float phase_span = phase_step.x + phase_step.y;
        const float latewood = periodic_band(metal::fast::length(radial) + 0.04F * trunk.point.x - 0.5F, metal::max(phase_span, 0.25F * metal::min(fraction, 1.0F - fraction)), fraction);
        const auto detail = [&](const float3 scale, const float strength, const float mean, const uint stream, const auto profile) {
            const auto sample = grain(scale);
            const float resolved = detail_weight(sample.footprint());
            return strength * (resolved > 0.0F ? metal::mix(mean, profile(gradient_noise(sample.point, branch(field.finish.seed, stream))), resolved) : mean);
        };
        const float rays = detail(float3(0.6F, 9.0F, 1.5F), record.ray_visibility, 0.028F, 1U, [](const float value) { return metal::abs(value) * value * value; });
        const float pores = detail(float3(0.4F, 2.0F, 7.0F), record.pore_depth, 0.051F, 2U, [](const float value) { return metal::smoothstep(0.31F, 0.58F, value); });
        const float2 face_axes = periodic_band(tile - 0.5F, planar_span(at) / record.board, metal::saturate(1.0F - 2.0F * record.joint / record.board));
        const float face = face_axes.x * face_axes.y;
        const float board_tone = (draw.w - 0.5F) * detail_weight(planar_width(at, 1.0F / record.board));
        const float contrast = metal::saturate(latewood * record.contrast + 0.34F * rays + 0.5F * pores + 0.16F * board_tone);
        const float4 surface = metal::mix(metal::mix(record.earlywood, record.latewood, contrast), record.patina, metal::saturate(record.age * (0.3F + rays)));
        return field.built(metal::mix(record.patina, surface, face),
            (record.joint - record.ring_spacing * 0.19F * (pores + latewood)) * face,
            field.finish.roughness + 0.23F * latewood,
            float4(latewood, rays, pores, 1.0F - face),
            axial_moment(float2(turn[0].x, turn[1].x)));
    }
};

struct Stone {
    shader_stone record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const uint seed = field.finish.seed;
        const float2 panel = at.point.xy / record.slab;
        const float2 id = metal::floor(panel);
        const float2 local = panel - id;
        const bool matched = record.bookmatched != 0U;
        const float folded = 2.0F * metal::fract(0.5F * panel.x) - 1.0F;
        const float mirrored = matched ? 1.0F - metal::abs(folded) : local.x;
        const float4 variation = field.drawn(float2(matched ? metal::floor(id.x * 0.5F) : id.x, id.y), 1U);
        const float3 scale = float3(matched && folded >= 0.0F ? -1.0F : 1.0F, 1.0F, 1.0F) / record.vein_scale;
        const float3 point = float3(float2(mirrored, local.y) * record.slab, at.point.z) / record.vein_scale + 13.0F * variation.xyz;
        const Surface_location stone{point, at.dx * scale, at.dy * scale};
        constexpr float cloud_scale = 0.53F;
        const float3 cloud = filtered_fbm(Surface_location{cloud_scale * point, cloud_scale * stone.dx, cloud_scale * stone.dy}, {2.0F, 0.51F, 2.02F}, branch(seed, 1U));
        const auto offset = [](const float cloud_level, const float bend_level) { return float3(1.6F * bend_level, 2.1F * cloud_level, 0.7F * bend_level); };
        const auto cloud_shift = [](const float level) { return float3(2.6F * level, 0.0F, 0.0F); };
        const float3 bend = filtered_fbm(Surface_location{point + cloud_shift(cloud.x), stone.dx + cloud_shift(cloud.y), stone.dy + cloud_shift(cloud.z)}, {2.0F, 0.48F, 2.11F}, branch(seed, 2U));
        const float3 distorted = point + offset(cloud.x, bend.x);
        const float span = Surface_location{distorted, stone.dx + offset(cloud.y, bend.y), stone.dy + offset(cloud.z, bend.z)}.footprint();
        const auto veins = [&](const float frequency, const float roughness, const float lacunarity, const float gain, const uint stream) {
            const float footprint = frequency * span;
            const float visible = detail_weight(footprint);
            const auto traced = [&] {
                const auto ridge = [&](const float detail) {
                    return fractal(distorted * frequency, {detail, roughness, lacunarity}, {metal_fractal_code_ridged_multifractal, 1.0F, gain}, branch(seed, stream));
                };
                const float fine = detail_weight(lacunarity * footprint);
                return fine >= 1.0F ? ridge(1.0F) : fine > 0.0F ? metal::mix(ridge(0.0F), ridge(1.0F), fine) : ridge(0.0F);
            };
            return visible > 0.0F ? visible * traced() : 0.0F;
        };
        const float wide = veins(1.0F, 0.38F, 2.3F, 0.6F, 3U);
        const float fine = veins(3.13F, 0.4F, 2.1F, 0.7F, 4U);
        const float line = metal::fast::powr(metal::saturate(0.75F * wide + 0.25F * fine), record.sharpness);
        const float4 marl = metal::mix(record.ground, record.cloud, metal::saturate(0.5F + 0.8F * cloud.x));
        return field.built(metal::mix(marl, record.vein, line), record.vein_scale * 0.003F * (cloud.x - line), field.finish.roughness + 0.12F * line, float4(line, cloud.x, wide, fine));
    }
};

static inline auto disc_integral(const float2 delta, const float radius, const float aperture) -> float2 {
    const float distance = metal::length(delta);
    const float edge = distance - radius;
    const auto intersected = [&] {
        const auto segment = [](const float cosine, const float sine) {
            const float angle = metal::precise::atan2(sine, cosine);
            const float square = angle * angle;
            return angle < 0.25F ? angle * square * (2.0F / 3.0F - square * (2.0F / 15.0F - square * (4.0F / 315.0F))) : angle - cosine * sine;
        };
        const float ratio = radius / aperture;
        const float cut = metal::clamp(0.5F * (edge / aperture * (1.0F + radius / distance) + aperture / distance), -1.0F, 1.0F);
        const float chord = metal::sqrt((1.0F - cut) * (1.0F + cut));
        const float aperture_segment = segment(cut, chord);
        const float disc_segment = ratio * (ratio * segment((distance - cut * aperture) / radius, chord / ratio));
        return float2(metal::saturate((disc_segment + aperture_segment) * M_1_PI_F), aperture_segment * M_1_PI_F);
    };
    const auto enclosed = [&] {
        const float ratio = radius / aperture;
        return float2(ratio * ratio, 0.0F);
    };
    return edge >= aperture || radius <= 0.0F ? float2(0.0F) : edge <= -aperture ? float2(1.0F) : distance + radius <= aperture ? enclosed() : intersected();
}

static inline auto uniform_mean_square(const float2 range) -> float { return (metal::dot(range, range) + range.x * range.y) / 3.0F; }

static inline auto disc_bowl(const float2 delta, const float radius, const float aperture) -> float3 {
    const float area = disc_integral(delta, radius, aperture).x;
    const float resolved = radius / (radius + aperture);
    const float profile = metal::mix(0.5F, metal::saturate(1.0F - metal::length_squared(delta / radius)), resolved);
    return area * float3(1.0F, profile, 1.0F - resolved * resolved);
}

static inline auto variance_roughness(const float roughness, const float variance) -> float {
    const float alpha = roughness * roughness;
    return metal::fast::sqrt(metal::fast::sqrt(alpha * alpha + variance));
}

template <typename Value, typename Sample, uint... Tap>
static inline auto disc_population(const float2 point, const float aperture, const Value average, const Sample sample, metal::integer_sequence<uint, Tap...>) -> Value {
    const float resolved = 1.0F - metal::smoothstep(0.5F, 1.0F, aperture);
    const auto gathered = [&] {
        const float2 cell = metal::floor(point);
        const float2 local = point - cell;
        const auto tap = [&](const uint index) {
            const float2 offset = float2(index % 3U, index / 3U) - 1.0F;
            const float2 position = local - offset;
            const float2 outside = metal::max(metal::max(-position, position - 1.0F), 0.0F);
            return metal::length_squared(outside) <= aperture * aperture ? sample(cell + offset, position) : Value{};
        };
        return (... + tap(Tap));
    };
    return resolved > 0.0F ? gathered() * resolved + average * (1.0F - resolved) : average;
}

template <typename Value, typename Sample>
static inline auto disc_population(const float2 point, const float aperture, const Value average, const Sample sample) -> Value {
    return disc_population(point, aperture, average, sample, metal::make_integer_sequence<uint, 9>{});
}

struct Concrete {
    shader_concrete record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy;
        const float2 span = planar_span(at);
        const float width = planar_width(at);
        const float aperture = width * metal::sqrt(M_1_PI_F);
        const float2 panel = point / record.panel;
        const float aggregate_pitch = record.pore_pitch * 0.45F;
        const float grain_aperture = aperture / aggregate_pitch;
        constexpr float crown = 0.045F;
        constexpr float2 sizes(0.19F, 0.43F);
        const auto grain_geometry = [&](const float2 id) {
            const float4 draw = field.drawn(id, 9U);
            const float radius = metal::mix(sizes.x, sizes.y, draw.z);
            return float4(0.5F + (draw.xy - 0.5F) * (1.0F - 2.0F * radius), radius, 2.0F * draw.w - 1.0F);
        };
        const float mean_crown = 0.5F * M_PI_F * uniform_mean_square(sizes);
        const auto paste = [&](const float2 site) {
            const float2 cell = metal::floor(site);
            const float4 grain = grain_geometry(cell);
            return mean_crown - metal::saturate(1.0F - metal::length_squared((site - cell - grain.xy) / grain.z));
        };
        const float2 radii(0.06F, 0.19F);
        const float pore_aperture = aperture / record.pore_pitch;
        const float density = record.pore_density;
        const float susceptibility = density * (1.0F - density);
        const float widest = density + susceptibility * mean_crown;
        const auto pore = [&](const float2 id, const float2 local) -> float2 {
            const float4 draw = field.drawn(id, 7U);
            const float radius = metal::mix(radii.x, radii.y, draw.z);
            const float2 center = radius + (1.0F - 2.0F * radius) * draw.xy;
            const float2 delta = local - center;
            const float reach = radius + pore_aperture;
            const auto opened = [&] {
                const float chance = susceptibility > 0.0F ? metal::fma(susceptibility, paste((id + center) * (record.pore_pitch / aggregate_pitch)), density) : density;
                return draw.w < chance ? disc_bowl(delta, radius, pore_aperture).xy * float2(1.0F, radius * (0.5F + draw.w / chance)) : float2(0.0F);
            };
            return draw.w < widest && metal::length_squared(delta) < reach * reach ? opened() : float2(0.0F);
        };
        const float2 mean_pore = density * M_PI_F * float2(uniform_mean_square(radii), (radii.x + radii.y) * metal::dot(radii, radii) * 0.125F);
        const float2 porosity = density > 0.0F ? disc_population(point / record.pore_pitch, pore_aperture, mean_pore, pore) : float2(0.0F);
        const float2 holes = metal::max(record.ties, 1.0F);
        const auto tie_holes = [&] {
            const float radius = record.tie_radius;
            const float2 pitch = record.panel / holes;
            const float2 half_pitch = 0.5F * pitch;
            const float2 normalized = metal::min(half_pitch / radius, 1.0F);
            const float2 caps = metal::acos(normalized) - normalized * metal::sqrt(1.0F - normalized * normalized);
            const float average = radius < metal::length(half_pitch) ? (M_PI_F - 2.0F * (caps.x + caps.y)) * (radius / pitch.x) * (radius / pitch.y) : 1.0F;
            const float resolved = detail_weight(width / metal::min(pitch.x, pitch.y));
            const float2 local = (metal::fract(metal::fract(panel) * holes) - 0.5F) * pitch;
            const float detailed = resolved > 0.0F ? disc_integral(local, radius, aperture).x : average;
            return metal::mix(average, detailed, resolved);
        };
        const float tie = record.tie_radius > 0.0F && metal::all(record.ties > 0.0F) ? tie_holes() : 0.0F;
        const float2 face = periodic_band(panel - 0.5F, span / record.panel, metal::saturate(1.0F - 2.0F * record.joint_width / record.panel));
        const float joint = 1.0F - face.x * face.y;
        const float2 board_grain = float2(0.35F, 2.4F) / record.board_width;
        const float wood = record.board_relief > 0.0F ? filtered_fbm(point * board_grain, planar_width(at, board_grain), {1.0F, 0.55F, 2.1F}, branch(field.finish.seed, 10U)) : 0.0F;
        const float boardline = record.board_relief * periodic_band(point.y / record.board_width, span.y / record.board_width, 0.06F + 0.045F * wood);
        const float2 flow = bearing(record.stain_angle);
        const auto streak = [&](const float2 p) { return (metal::transpose(rotation(flow)) * p) * (float2(0.12F, 2.2F) / record.board_width); };
        const float stain_span = Surface_location{at.point, float3(streak(at.dx.xy), 0.0F), float3(streak(at.dy.xy), 0.0F)}.footprint();
        const float stain = metal::saturate(0.5F + 1.25F * filtered_fbm(streak(point), stain_span, {2.0F, 0.57F, 2.11F}, branch(field.finish.seed, 8U)));
        const auto grain = [&](const float2 id, const float2 local) {
            const float4 geometry = grain_geometry(id);
            const float slope = crown / geometry.z;
            return disc_bowl(local - geometry.xy, geometry.z, grain_aperture) * float3(geometry.w, crown, slope * slope);
        };
        const float3 mean_grain(0.0F, crown * mean_crown, M_PI_F * crown * crown);
        const float3 aggregate = disc_population(point / aggregate_pitch, grain_aperture, mean_grain, grain);
        const float pore_tone = metal::mix(porosity.x, metal::saturate(porosity.y * safe_div(mean_pore.x, mean_pore.y)), 0.4F);
        const float mark = metal::max3(0.62F * tie, 0.52F * joint, 0.35F * pore_tone + 0.18F * boardline);
        const float4 base_tone = metal::mix(record.base, record.stain, stain * record.stain_strength) * float4(float3(1.0F + 0.13F * aggregate.x + 0.04F * wood), 1.0F);
        const float4 color = metal::mix(base_tone, record.recess, mark);
        const float height = -0.35F * record.tie_radius * tie - record.joint_width * (0.7F * joint + 0.22F * boardline - 0.1F * wood * record.board_relief) - 0.72F * record.pore_pitch * porosity.y
                             + aggregate_pitch * (aggregate.y - mean_grain.y);
        return field.built(color, height, variance_roughness(field.finish.roughness, aggregate.z), float4(stain, porosity.x, tie, joint), axial_moment(flow));
    }
};

struct Brick {
    float2 local;
    float2 half_size;
    float2 id;
};

static inline auto brick_run(const shader_masonry record, const float2 point, const float row, const float shift, const float width) -> Brick {
    const float2 unit = record.module * float2(width, 1.0F);
    const float2 running = point / unit + float2(shift, 0.0F);
    return {(metal::fract(running) - 0.5F) * unit, 0.5F * unit, float2(metal::floor(running.x), row)};
}

static inline auto brick_flemish(const shader_masonry record, const float2 point, const float row) -> Brick {
    const float2 unit = record.module;
    const float run = (point.x / unit.x + metal::fract(row * record.stagger)) / 1.5F;
    const float along = metal::fract(run) * 1.5F;
    const bool stretcher = along <= 1.0F;
    const float2 half_size = 0.5F * float2(stretcher ? unit.x : unit.x * 0.5F, unit.y);
    return {float2(stretcher ? along : along - 1.0F, metal::fract(point.y / unit.y)) * unit - half_size, half_size, float2(2.0F * metal::floor(run) + float(!stretcher), row)};
}

static inline auto brick_herringbone(const shader_masonry record, const float2 point) -> Brick {
    const float2 unit = record.module;
    const float cells = metal::max(2.0F, metal::round(unit.x / unit.y));
    const float2 grid = point / unit.y;
    const float2 cell = metal::floor(grid);
    const float2 frac_grid = grid - cell;
    const float parity = float(cell_index(cell.x + cell.y, 2U * uint(cells)));
    const bool horizontal = parity < cells;
    const float2 near = horizontal ? float2(parity + frac_grid.x, frac_grid.y) : float2(frac_grid.x, parity - cells + frac_grid.y);
    const float2 half_size = 0.5F * unit.y * (horizontal ? float2(cells, 1.0F) : float2(1.0F, cells));
    return {near * unit.y - half_size, half_size, cell - (horizontal ? float2(parity, 0.0F) : float2(0.0F, parity - cells))};
}

template <Bond Layout>
struct Masonry {
    shader_masonry record;

    auto brick(const Material_field field, const float2 point) const -> Brick {
        const float row = metal::floor(point.y / record.module.y);
        const auto patterned = [&] {
            const shader_masonry_course course = field.items<shader_masonry_course>()[cell_index(row, record.courses)];
            return brick_run(record, point, row, course.offset, course.brick_width);
        };
        switch (Layout) {
        case Bond::running:
            return brick_run(record, point, row, metal::fract(row * record.stagger), 1.0F);
        case Bond::flemish:
            return brick_flemish(record, point, row);
        case Bond::herringbone:
            return brick_herringbone(record, point);
        case Bond::patterned:
            return patterned();
        }
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const Brick tile = brick(field, at.point.xy - record.origin);
        const float width = planar_width(at);
        const float footprint = 0.5F * width / metal::min(tile.half_size.x, tile.half_size.y);
        const float resolved = 1.0F - metal::smoothstep(0.21F, 0.75F, footprint);
        const auto extent = [&](const float2 half_size) { return metal::max(half_size - record.mortar_width, 0.0F); };
        const auto wear = [&](const float draw, const float noise) { return record.mortar_width * (0.4F + 0.45F * draw + 0.25F * noise); };
        const float mean_wear = wear(0.5F, 0.0F);
        const auto radius = [](const float2 inset, const float edge) { return metal::clamp(edge, 0.0F, metal::min(inset.x, inset.y)); };
        const auto detailed = [&] {
            const float4 draw = field.drawn(tile.id, 1U);
            const float2 inset = extent(tile.half_size);
            const float edge = wear(draw.x, gradient_noise(tile.local / (record.mortar_width * 3.0F), field.finish.seed));
            const float coverage = metal::all(inset > 0.0F) ? field_coverage(rounded_box(tile.local, inset, radius(inset, edge)), width) : 0.0F;
            return float3(coverage, edge, draw.y);
        };
        const auto averaged = [&]() -> float3 {
            const auto fraction = [&](const float2 half_size) {
                const float2 inset = extent(half_size);
                const float rounded = radius(inset, mean_wear);
                return (4.0F * inset.x * inset.y - (4.0F - M_PI_F) * rounded * rounded) / (4.0F * half_size.x * half_size.y);
            };
            const auto course = [&](const uint index, const float total) { return total + fraction(0.5F * record.module * float2(field.items<shader_masonry_course>()[index].brick_width, 1.0F)); };
            const float2 module = 0.5F * record.module;
            const auto coverage = [&]() {
                switch (Layout) {
                case Bond::patterned:
                    return fold(0U, record.courses, 1U, 0.0F, course) / float(record.courses);
                case Bond::flemish:
                    return (2.0F * fraction(module) + fraction(module * float2(0.5F, 1.0F))) / 3.0F;
                case Bond::running:
                case Bond::herringbone:
                    return fraction(tile.half_size);
                }
            };
            return float3(coverage(), mean_wear, 0.5F);
        };
        const float3 fine = resolved > 0.0F ? detailed() : float3(0.0F);
        const float3 coarse = resolved < 1.0F ? averaged() : float3(0.0F);
        const float3 features = metal::mix(coarse, fine, resolved);
        const float4 average = metal::mix(record.mortar, 0.5F * (record.light + record.dark), coarse.x);
        const float4 glaze = metal::mix(record.mortar, metal::mix(record.light, record.dark, fine.z), fine.x);
        return field.built(metal::mix(average, glaze, resolved), record.depth * features.x, field.finish.roughness, float4(features, resolved));
    }
};

struct Fabric {
    shader_fabric record;

    auto crossing(const float2 cell) const -> float {
        const uint index = cell_index(cell.y, record.rows) * record.columns + cell_index(cell.x, record.columns);
        return float((record.warp_on_top[index / 32U] >> (index % 32U)) & 1U);
    }

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 p = at.point.xy * record.threads;
        const float2 span = planar_span(at) * record.threads;
        const float2 local = metal::fract(p) - 0.5F;
        const float2 cell = metal::floor(p);
        constexpr float round_mean = M_PI_F / 4.0F;
        const auto roundness = [](const float2 diameter) { return metal::fast::sqrt(metal::max(0.0F, 1.0F - diameter * diameter)); };
        const auto section = [&](const float2 t) {
            const float2 diameter = 2.0F * t - 1.0F;
            return 0.25F * (diameter * roundness(diameter) + metal::asin(diameter)) + 0.5F * round_mean;
        };
        const float2 cylinders = periodic_average(p, span, float2(round_mean), roundness(2.0F * local), section);
        const float resolved = detail_weight(metal::max(span.x, span.y));
        const float over = resolved > 0.0F ? crossing(cell) : record.warp_share;
        const auto height_at_crossing = [&] {
            const float2 adjacent(crossing(cell + float2(0.0F, metal::sign(local.y))), crossing(cell + float2(metal::sign(local.x), 0.0F)));
            const float2 crimp = metal::mix(float2(over), adjacent, 0.5F * metal::smoothstep(float2(0.0F), float2(0.5F), metal::abs(local.yx)));
            return cylinders * (1.0F + 0.28F * (2.0F * float2(crimp.x, 1.0F - crimp.y) - 1.0F));
        };
        const float2 profile = resolved > 0.0F ? height_at_crossing() : cylinders;
        const float visible_warp = metal::smoothstep(-0.12F, 0.12F, profile.x - profile.y);
        const float warp = metal::mix(record.warp_share, visible_warp, resolved);
        const float2 warp_scale(0.42F, 5.2F);
        const float2 slub(filtered_gradient(p * warp_scale, metal::max(span.x * warp_scale.x, span.y * warp_scale.y), field.finish.seed),
            filtered_gradient(p * warp_scale.yx, metal::max(span.x * warp_scale.y, span.y * warp_scale.x), branch(field.finish.seed, 1U)));
        const float2 twist = record.twist * metal::fast::sinpi(1.55F * p.yx) * float2(detail_weight(1.55F * span.y), detail_weight(1.55F * span.x));
        const float2 orientation = metal::mix(axial_moment(bearing(twist.y)), axial_moment(bearing(twist.x).yx), warp);
        const float yarn = metal::mix(slub.y, slub.x, warp);
        const float height = metal::mix(metal::mix(cylinders.y, cylinders.x, record.warp_share), metal::mix(profile.y, profile.x, visible_warp), resolved);
        return field.built(metal::mix(record.weft, record.warp, warp),
            record.thread_height * height * (1.0F + 0.09F * yarn),
            field.finish.roughness + 0.24F * (1.0F - metal::mix(detail_weight(span.y), detail_weight(span.x), warp)),
            float4(metal::mix(record.warp_share, over, resolved), cylinders, yarn),
            orientation);
    }
};

struct Liquid_metal {
    shader_liquid_metal record;

    auto operator()(const Material_field field, const Surface_location at, const float4 source) const -> Surface_material {
        const bool masked = record.masked != 0U;
        const uint seed = field.finish.seed;
        const float shape = masked ? -record.radius : rounded_box(at.point.xy - record.center, record.half_extent, metal::min(record.radius, metal::min(record.half_extent.x, record.half_extent.y)));
        const float phase = field.finish.time * record.speed;
        const float2 p = at.point.xy / record.flow_scale;
        const float2 dx = at.dx.xy / record.flow_scale;
        const float2 dy = at.dy.xy / record.flow_scale;
        constexpr float warp_scale = 1.1F;
        const float width = planar_width(at);
        const float resolved = detail_weight(warp_scale * width / record.flow_scale);
        const auto warped = [&](const float3 point, const uint field_seed) {
            return resolved > 0.0F ? resolved * noise_steps({point, float3(warp_scale * dx, 0.0F), float3(warp_scale * dy, 0.0F)}, 1.0F, field_seed) : float3(0.0F);
        };
        const float3 u = warped(float3(p * warp_scale, 0.11F * phase), seed);
        const float3 v = warped(float3(p * warp_scale + 4.7F, -0.09F * phase), branch(seed, 1U));
        const auto rippled = [](const float2 point, const float2 flow) { return 1.85F * point + 0.65F * flow; };
        const Surface_location ripple_site{
            float3(rippled(p, float2(u.x, v.x)) + phase * float2(0.35F, 0.2F), 0.17F * phase), float3(rippled(dx, float2(u.y, v.y)), 0.0F), float3(rippled(dy, float2(u.z, v.z)), 0.0F)
        };
        const float ripple = filtered_fbm(ripple_site.point, ripple_site.footprint(), {2.0F, 0.52F, 2.1F}, branch(seed, 2U));
        const float span = metal::max(metal::min(record.half_extent.x, record.half_extent.y), record.radius);
        const float cushion = metal::saturate(-shape / metal::max(span, 1e-4F));
        const float dome = metal::fast::sqrt(metal::saturate(1.0F - (1.0F - cushion) * (1.0F - cushion)));
        const float coverage = masked ? 1.0F : field_coverage(shape, width);
        const float height = record.displacement * (1.8F * dome + (0.35F + 0.65F * dome) * (2.6F * ripple + 0.75F * u.x));
        return field.built(record.tint * float4(1.0F, 1.0F, 1.0F, coverage),
            masked ? height * metal::smoothstep(0.02F, 0.92F, source.a) : height,
            field.finish.roughness + (1.0F - dome) * 0.14F,
            float4(coverage, dome, ripple, u.x));
    }
};

struct Flake_integral {
    float coverage;
    float tint;
    float relief;
    float slope_variance;
    float2 orientation;

    auto operator+(const Flake_integral other) const -> Flake_integral {
        return {coverage + other.coverage, tint + other.tint, relief + other.relief, slope_variance + other.slope_variance, orientation + other.orientation};
    }

    auto operator*(const float weight) const -> Flake_integral { return {coverage * weight, tint * weight, relief * weight, slope_variance * weight, orientation * weight}; }
};

struct Metal_flake {
    shader_metal_flake record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 size_range(0.65F, 1.2F);
        const float2 tilt_range = float2(0.45F, 1.0F) * 0.42F;
        const float2 tint_range(0.42F, 1.0F);
        const float2 radii = metal::min(0.5F / size_range.y, record.flake_radius) * size_range;
        const float aperture = planar_width(at) * metal::sqrt(M_1_PI_F) / record.pitch;
        const float expected_coverage = record.density * (M_PI_F * uniform_mean_square(radii));
        const Flake_integral average = {expected_coverage, expected_coverage * 0.5F * (tint_range.x + tint_range.y), 0.0F, 0.5F * expected_coverage * uniform_mean_square(tilt_range), float2(0.0F)};
        const auto flake = [&](const float2 id, const float2 point) -> Flake_integral {
            const float4 geometry = field.drawn(id, 11U);
            const float radius = metal::mix(radii.x, radii.y, geometry.z);
            const float2 delta = point - (0.5F + (geometry.xy - 0.5F) * metal::min(0.64F, 1.0F - 2.0F * radius));
            const float2 integral = geometry.w < record.density ? disc_integral(delta, radius, aperture) : float2(0.0F);
            const auto shaded = [&] {
                const float4 facet = field.drawn(id, 12U);
                const float angle = math_tau * facet.x;
                const float2 facet_direction = bearing(angle);
                const float tilt = metal::mix(tilt_range.x, tilt_range.y, facet.y);
                const float tint = metal::mix(tint_range.x, tint_range.y, facet.z);
                const float resolved = radius / metal::max(radius, aperture);
                const float variance = 0.5F * tilt * tilt * (1.0F - resolved * resolved);
                return Flake_integral{integral.x, integral.x * tint, integral.y * tilt * metal::dot(delta, facet_direction), integral.x * variance, integral.x * axial_moment(facet_direction)};
            };
            return integral.x > 0.0F ? shaded() : Flake_integral{};
        };
        const Flake_integral sample = expected_coverage > 0.0F ? disc_population(at.point.xy / record.pitch, aperture, average, flake) : Flake_integral{};
        const float coverage = metal::saturate(sample.coverage);
        const float4 color = metal::mix(record.binder, record.dark, coverage) + sample.tint * (record.light - record.dark);
        const float2 roughnesses(field.finish.roughness, record.flake_roughness);
        const float2 alpha = roughnesses * roughnesses;
        const float roughness = metal::fast::sqrt(metal::fast::sqrt(metal::mix(alpha.x * alpha.x, alpha.y * alpha.y, coverage) + sample.slope_variance));
        const float relief = record.pitch * sample.relief;
        const float4 features(coverage, relief, safe_div(sample.tint, sample.coverage), sample.slope_variance);
        return field.built(color, 0.12F * record.pitch * coverage + relief, roughness, features, sample.orientation, 1.0F, coverage);
    }
};

static inline auto decay_fraction(const float x) -> float { return x < 0.1F ? x * (1.0F - x * (0.5F - x * (1.0F / 6.0F - x / 24.0F))) : 1.0F - metal::exp(-x); }

static inline auto decay_moment(const float extent, const float depth) -> float {
    const float x = extent / depth;
    return x < 0.1F ? extent * extent * (0.5F - x * (1.0F / 6.0F - x * (1.0F / 24.0F - x / 120.0F))) : depth * (extent - depth * decay_fraction(x));
}

struct Ceramic {
    shader_ceramic record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 tile = at.point.xy / record.tile;
        const float2 local = (metal::fract(tile) - 0.5F) * record.tile;
        const float2 extent = metal::max(0.5F * record.tile - metal::max(0.0F, record.joint), 0.0F);
        const float short_side = metal::min(extent.x, extent.y);
        const float radius = metal::max(0.0F, metal::min(record.joint, short_side));
        const float border = rounded_box(local, extent, radius);
        const float2 span = planar_span(at);
        const float2 period_span = span / record.tile;
        const float width = planar_width(at);
        const float2 phase = tile - 0.5F;
        const float2 filled = periodic_band(phase, period_span, 2.0F * extent / record.tile);
        const auto corners = [&] {
            const float2 corner_axes = filled - periodic_band(phase, period_span, 2.0F * (extent - radius) / record.tile);
            const float filtered = filled.x * filled.y - (1.0F - M_PI_F / 4.0F) * corner_axes.x * corner_axes.y;
            const float rounded = metal::min(filled.x * filled.y, field_coverage(border, width));
            return metal::mix(filtered, rounded, detail_weight(width / radius));
        };
        const float tile_mask = radius > 0.0F ? corners() : filled.x * filled.y;
        const auto pooled = [&] {
            const float edge_span = decay_fraction(short_side / record.depth);
            const float area = record.tile.x * record.tile.y;
            const float average =
                (4.0F * (metal::abs(extent.x - extent.y) * record.depth * edge_span + 2.0F * decay_moment(short_side, record.depth)) - 2.0F * (4.0F - M_PI_F) * decay_moment(radius, record.depth))
                / area;
            const float start = metal::max(-border - 0.5F * width, 0.0F);
            const float range = metal::clamp(0.5F * width - border, 0.0F, width);
            const float edge = metal::fast::exp(-start / record.depth) * decay_fraction(range / record.depth);
            const float detailed = width > 0.0F ? metal::min(tile_mask, record.depth * edge / width) : tile_mask * metal::fast::exp(metal::min(0.0F, border) / record.depth);
            return metal::clamp(metal::mix(average, detailed, detail_weight(metal::max(period_span.x, period_span.y))), 0.0F, tile_mask);
        };
        const float pool = tile_mask > 0.0F ? pooled() : 0.0F;
        const auto crackled = [&] {
            const uint tile_seed = hashed(lattice_split(tile).cell, field.finish.seed).x;
            const auto network = [&](const float pitch, const float jitter, const uint seed) {
                const float band = metal::saturate(record.crackle_width / pitch);
                const float mean = band * (2.0F - band);
                const float resolved = detail_weight(width / pitch);
                const float line = resolved > 0.0F ? field_stroke(edge_distance(local / pitch, jitter, seed).value * pitch, record.crackle_width, width) : mean;
                return metal::mix(mean, line, resolved);
            };
            const float wide = network(record.crackle_scale, 0.89F, tile_seed);
            const float fine = network(record.crackle_scale / 2.31F, 0.75F, branch(tile_seed, 2U));
            return record.crackle * (wide + 0.43F * fine * (1.0F - wide));
        };
        const float marks = tile_mask > 0.0F && record.crackle > 0.0F && record.crackle_width > 0.0F ? crackled() : 0.0F;
        const float3 pigment = record.glaze.rgb * metal::fast::exp(-metal::max(record.absorption.rgb, 0.0F) * safe_div(pool, tile_mask) * record.pooling);
        const float4 color = float4(pigment * (1.0F - marks), record.glaze.a);
        return field.built(metal::mix(record.mortar, color, tile_mask),
            record.depth * (tile_mask - 0.45F * pool) - tile_mask * marks * record.crackle_width,
            field.finish.roughness,
            float4(tile_mask, pool, marks * tile_mask, border));
    }
};

struct Terrazzo {
    shader_terrazzo record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const device float4* const palette = field.items<float4>();
        constexpr float2 inset(0.055F, 0.195F);
        constexpr float2 pigment(0.86F, 1.09F);
        const float footprint = planar_width(at);
        const float coverage = record.density * M_PI_F * uniform_mean_square(metal::sqrt(M_1_PI_F) - inset);
        const auto palette_mean = [&] {
            const auto sum = [&](const uint index, const float3 held) { return held + palette[index].rgb; };
            const float factor = (coverage * (pigment.x + pigment.y) * 0.5F) / float(record.chips);
            return float4(fold(0U, record.chips, 1U, float3(0.0F), sum) * factor, coverage);
        };
        const float4 mean = record.density > 0.0F && detail_weight(footprint / record.smallest_chip) < 1.0F ? palette_mean() : float4(0.0F);
        const auto stones = [&](const float chip, const uint stream) {
            const float resolved = detail_weight(footprint / chip);
            const auto detailed = [&] {
                const float2 p = at.point.xy / chip;
                const Noise_sample cell = edge_distance(p, 0.83F, branch(field.finish.seed, stream));
                const float4 draw = field.drawn(cell.site.xy, stream + 3U);
                const auto occupied = [&] {
                    const float edge = smooth_minimum(cell.value, 0.78F - metal::length(cell.site.xy - p), 0.11F);
                    const float mask = field_coverage((metal::mix(inset.x, inset.y, draw.x) - edge) * chip, footprint);
                    const float3 color = palette[metal::min(uint(draw.z * float(record.chips)), record.chips - 1U)].rgb;
                    return float4(color * metal::mix(pigment.x, pigment.y, draw.w), 1.0F) * mask;
                };
                return draw.y < record.density ? occupied() : float4(0.0F);
            };
            return record.density > 0.0F && resolved > 0.0F ? metal::mix(mean, detailed(), resolved) : mean;
        };
        const float4 large = stones(record.largest_chip, 3U);
        const auto through = [&](const float4 front, const float size, const uint stream) { return front.a < 1.0F ? front + stones(size, stream) * (1.0F - front.a) : front; };
        const float4 chips = through(through(large, metal::fast::sqrt(record.smallest_chip * record.largest_chip), 2U), record.smallest_chip, 1U);
        return field.built(float4(chips.rgb + record.binder.rgb * (1.0F - chips.a), record.binder.a),
            record.chip_relief * chips.a,
            field.finish.roughness,
            float4(chips.a, large.a, chips.a - large.a, 1.0F - chips.a));
    }
};

template <Machining Direction>
struct Machined {
    shader_machined record;

    auto operator()(const Material_field field, const Surface_location at, const float4) const -> Surface_material {
        const float2 point = at.point.xy - record.center;
        const float radius = metal::fast::length(point);
        constexpr bool circular = Direction == Machining::circular;
        const float fade = circular ? metal::smoothstep(0.0F, record.groove_spacing * 2.0F + planar_width(at), radius) : 1.0F;
        const float2 radial = circular ? safe_normalize(point) : bearing(record.angle).yx;
        const float2 along(radial.y, -radial.x);
        const float2 p = float2(circular ? 0.0F : metal::dot(point, along), circular ? radius : metal::dot(point, radial)) / record.groove_spacing;
        const auto wave = [&](const float phase, const float2 direction) { return harmonic(at, phase, float3(direction / record.groove_spacing, 0.0F)); };
        const auto crossed = [&] {
            constexpr float ratio = 2.0F * 0.63F;
            const float2 across = wave(ratio * p.y, ratio * radial);
            const float2 lengthwise = wave(2.0F * p.x, 2.0F * along);
            return 0.5F * float2(across.x - lengthwise.x, across.y + lengthwise.y);
        };
        const auto grooved = [&] { return wave(p.y + 0.08F * gradient_noise(p * float2(0.2F, 0.63F), field.finish.seed), radial); };
        const float2 groove = Direction == Machining::crossed ? crossed() : grooved();
        return field.built(record.tint, record.groove_depth * groove.x, field.finish.roughness + 0.26F * (1.0F - groove.y), float4(groove.x, radius, fade, groove.y), axial_moment(along), fade);
    }
};

struct Lit {
    shader_lit record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, record.relief * rec709_luma(source.rgb), field.finish.roughness);
    }
};

struct Thin_film {
    shader_thin_film record;

    auto operator()(const Material_field field, const Surface_location, const float4 source) const -> Surface_material {
        const auto film = field.finish.film;
        const float thickness = metal::max(0.0F, film.thickness + record.variation * rec709_luma(source.rgb));
        return field.built(record.sourced != 0U ? float4(source.rgb, 1.0F) : record.base, 0.0F, field.finish.roughness, float4(thickness, film.refractive_index, film.substrate_index, film.strength));
    }
};

template <typename Pattern>
static inline auto material_source_coverage(const device Pattern&, const float4) -> float {
    return 1.0F;
}

static inline auto material_source_coverage(const device Lit& pattern, const float4 source) -> float { return pattern.record.sourced != 0U ? source.a : 1.0F; }

static inline auto material_source_coverage(const device Thin_film& pattern, const float4 source) -> float { return pattern.record.sourced != 0U ? source.a : 1.0F; }

static inline auto material_source_coverage(const device Liquid_metal& pattern, const float4 source) -> float { return pattern.record.masked != 0U ? source.a : 1.0F; }

#endif
