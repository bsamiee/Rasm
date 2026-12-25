#pragma once

#include "../../shading/hash.h"
#include "../../shading/noise.h"
#include "lens.h"

#ifdef __METAL_VERSION__
#include "../../shading/fields.h"
#include "../../shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum {
    flare_face_limit = 24,
    flare_reflection_limit = flare_face_limit * (flare_face_limit - 1) / 2,
    flare_reflection_columns = 6,
    flare_ghost_limit = 64,
    ray_sample_limit = 512
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Anchor_parameters {
    metal_camera_parameters camera;
    packed_float4 target;
    packed_float2 position;
    uint32_t projected;
} Anchor_parameters;

typedef struct Flare_ramp {
    uint32_t first;
    uint32_t count;
    float offset;
} Flare_ramp;

typedef struct Flare_spectra {
    Flare_ramp hotspot;
    Flare_ramp starburst;
    Flare_ramp bar;
    Flare_ramp ring;
    Flare_ramp ghosts;
} Flare_spectra;

typedef struct Flare_layer {
    metal_table_texture reflections MEANING("Rows the kernel lens_ghosts wrote, which replace the ghosts stated below");
    Lens lens;
    Anchor_parameters anchor;
    metal_noise_source_parameters streaks;
    metal_seed_parameters field;
    metal_seed_parameters draws;
    metal_packed_float3x2 frame;
    Flare_spectra spectra;
    float hotspot_gain;
    float hotspot_size;
    float hotspot_band;
    float starburst_gain;
    float starburst_length;
    float starburst_density;
    float starburst_sharpness;
    float shimmer;
    float bar_gain;
    float bar_length;
    float bar_thickness;
    packed_float2 bar_turn;
    float ring_gain;
    float ring_radius;
    float ring_width;
    float ring_band;
    float ring_magnification;
    float ghost_gain;
    float ghost_size;
    float ghost_first;
    float ghost_last;
    float ghost_variation;
    float ghost_softness;
    int32_t ghost_count;
    float bar_fall;
    float ghost_spacing;
} Flare_layer;

typedef struct Flare_occlusion {
    Anchor_parameters anchor;
    float radius;
} Flare_occlusion;

typedef struct Ray_occlusion {
    Anchor_parameters anchor;
} Ray_occlusion;

typedef struct Ray_march {
    Anchor_parameters anchor;
    metal_seed_parameters seed;
    float reach;
    float jitter;
    float gain;
    float falloff;
    uint32_t samples;
} Ray_march;

typedef struct Lens_ghosts {
    Lens_face faces MEANING("Faces in order from the scene, the blades among them")[flare_face_limit];
    uint32_t count;
} Lens_ghosts;

static_assert(sizeof(Anchor_parameters) == 180U && alignof(Anchor_parameters) == 4U);
static_assert(sizeof(Flare_ramp) == 12U && sizeof(Flare_spectra) == 60U && alignof(Flare_spectra) == 4U);
static_assert(sizeof(Flare_layer) == 656U && alignof(Flare_layer) == 8U);
static_assert(sizeof(Flare_occlusion) == 184U && sizeof(Ray_occlusion) == 180U && sizeof(Ray_march) == 212U && sizeof(Lens_ghosts) == 964U);
static_assert(__builtin_offsetof(Anchor_parameters, target) == 152U && __builtin_offsetof(Anchor_parameters, projected) == 176U);
static_assert(__builtin_offsetof(Flare_layer, lens) == 8U && __builtin_offsetof(Flare_layer, spectra) == 488U && __builtin_offsetof(Flare_layer, hotspot_gain) == 548U);
static_assert(__builtin_offsetof(Ray_march, reach) == 192U && __builtin_offsetof(Ray_march, gain) == 200U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [SOURCES]

static inline auto anchor_point(const Anchor_parameters anchor) -> float3 {
    const float4 target = float4(anchor.target);
    const Projected source = anchor.projected == 0U ? Projected{float2(anchor.position), INFINITY}
                             : target.w == 0.0F     ? distant(anchor.camera, target.xyz)
                                                    : camera_pixel(anchor.camera, float4(target.xyz, 1.0F));
    return present(float3(source.point, source.depth), present(source.point));
}

static inline auto falloff_power(const float share, const float power) -> float { return share <= 0.0F ? 0.0F : power == 0.0F ? 1.0F : metal::powr(share, power); }

// --- [REFLECTIONS]

struct Paraxial {
    float4 height;
    float4 slope;

    auto drifted(const float distance) const -> Paraxial { return {height + distance * slope, slope}; }

    auto refracted(const float4 before, const float4 behind, const float curvature) const -> Paraxial { return {height, (before * slope - (behind - before) * curvature * height) / behind}; }

    auto reflected(const float curvature) const -> Paraxial { return {height, slope + 2.0F * curvature * height}; }
};

struct Reflection {
    metal::float2x4 sensor;
    metal::float2x4 blades;
    float4 light;
    float extent;

    static auto read(const metal_table_texture table, const uint row) -> Reflection {
        const auto column = [&](const uint index) { return table.read(uint2(index, row)); };
        return {{column(0U), column(1U)}, {column(2U), column(3U)}, column(4U), column(5U).x};
    }

    auto operator[](const uint column) const -> float4 { return column < 2U ? sensor[int(column)] : column < 4U ? blades[int(column) - 2] : column == 4U ? light : float4(extent); }
};

static inline auto reflection_light() -> Spectral_sample {
    const metal_spectral_quadrature range{.shortest = visible_light.shortest, .longest = visible_light.longest, .count = 4U, .offset = visible_light.offset, .averaging = visible_light.averaging};
    return range(0U);
}

static inline auto traced_reflection(constant Lens_ghosts& lens, const uint row) -> Reflection {
    const Wavelengths at = reflection_light().at;
    const uint far = uint(0.5F * (1.0F + metal::sqrt(float(8U * row + 1U))));
    const uint near = row - far * (far - 1U) / 2U;
    const uint count = metal::min(lens.count, uint(flare_face_limit));
    const auto behind = [&](const uint face) { return face == 0U ? float4(1.0F) : refractive_index(lens.faces[face - 1U].index, lens.faces[face - 1U].dispersion)(at); };

    struct Path {
        Paraxial height;
        Paraxial angle;
        Reflection seen;
    };

    const auto crossed = [&](const uint step, const Path held) {
        const bool returning = step > far && step <= 2U * far - near;
        const uint index = step <= far ? step : returning ? 2U * far - step : step - 2U * (far - near);
        const Lens_face face = lens.faces[index];
        const bool mirrored = step == far || step == 2U * far - near;
        const float curvature = returning ? -face.curvature : face.curvature;
        const float4 front = behind(index);
        const float4 back = behind(index + 1U);
        const float middle = 0.25F * metal::dot(front, float4(1.0F));
        const auto turned = [&](const Paraxial ray) {
            return face.blades != 0U ? ray : mirrored ? ray.reflected(curvature) : returning ? ray.refracted(back, front, curvature) : ray.refracted(front, back, curvature);
        };
        const float4 reflectance = face.blades != 0U ? float4(0.0F) : film_light(1.0F, at, face.coating, Phasor(back), middle).reflected;
        const bool leftward = returning != mirrored;
        const float distance = leftward ? lens.faces[metal::max(index, 1U) - 1U].thickness : face.thickness;
        const Paraxial height = turned(held.height);
        const Paraxial angle = turned(held.angle);
        const Reflection seen{
            held.seen.sensor, face.blades != 0U ? metal::float2x4(height.height, angle.height) * (1.0F / face.extent) : held.seen.blades, held.seen.light * (mirrored ? reflectance : 1.0F - reflectance), held.seen.extent
        };
        return Path{height.drifted(distance), angle.drifted(distance), seen};
    };
    const Path start{{1.0F, 0.0F}, {0.0F, 1.0F}, {{0.0F, 0.0F}, {0.0F, 0.0F}, 1.0F, lens.faces[0].extent}};
    const Path path = fold(Steps<3U * uint(flare_face_limit)>(far < count ? count + 2U * (far - near) : 0U), start, crossed);
    return {{path.height.height, path.angle.height}, path.seen.blades, far < count ? path.seen.light : float4(0.0F), path.seen.extent};
}

static inline auto reflected_light(const Lens lens, const metal_table_texture table, const float2 at, const float2 source, const float2 extent) -> float3 {
    const float pixel = lens.focus.sensor_height / extent.y;
    const float2 point = pixel * (at - 0.5F * extent);
    const float2 angle = pixel * (source - 0.5F * extent) / lens.focus.focal_length;
    const Iris_boundary boundary = iris_radius(lens.pupil.iris);
    const float2 axes(lens.pupil.iris.squeeze, 1.0F);
    const Seen_bundle colors = seen_bundle(reflection_light());
    const float picture = pixel * pixel * extent.x * extent.y;
    return fold(Steps<uint(flare_reflection_limit)>(table.get_height()), float3(0.0F), [&](const uint row, const float3 held) {
        const Reflection ghost = Reflection::read(table, row);
        const float4 size = metal::copysign(metal::max(metal::abs(ghost.sensor[0]), pixel / ghost.extent), ghost.sensor[0]);
        const float4 across = (point.x - ghost.sensor[1] * angle.x) / size;
        const float4 down = (point.y - ghost.sensor[1] * angle.y) / size;
        const float4 inside = 0.5F + (ghost.extent - metal::sqrt(across * across + down * down)) * metal::abs(size) / pixel;
        const auto seen = [&] {
            const metal::float2x4 pupil(ghost.blades[0] * across + ghost.blades[1] * angle.x, ghost.blades[0] * down + ghost.blades[1] * angle.y);
            const float4 ramp = pixel * metal::abs(ghost.blades[0] / size);
            const auto open = [&](const int lane) {
                const float reached = boundary.outline(float2(pupil[0][lane], pupil[1][lane]) * axes).x;
                const float2 rims = metal::saturate(0.5F + (float2(1.0F, metal::saturate(lens.pupil.iris.obstruction)) - reached) / metal::max(ramp[lane], FLT_EPSILON));
                return rims.x - (lens.pupil.iris.obstruction > 0.0F ? rims.y : 0.0F);
            };
            const float4 share = metal::saturate(inside) * float4(open(0), open(1), open(2), open(3));
            return colors(ghost.light * share * picture / (M_PI_F * ghost.extent * ghost.extent * size * size));
        };
        return metal::any(inside > 0.0F && ghost.light > 0.0F) ? held + seen() : held;
    });
}

// --- [ELEMENTS]

template <typename Spectrum>
struct Flare {
    Flare_layer record;
    Spectrum spectrum;
    float side;
    metal::float2x2 axes;
    float2 center;
    float2 offset;
    float distance;
    float2 heading;

    auto footprint(const float2 normal) const -> float { return metal::abs(metal::dot(normal, axes[0])) + metal::abs(metal::dot(normal, axes[1])); }

    auto colored(const Flare_ramp ramp, const float3 light, const float place) const -> float3 {
        const float4 color = metal::any(light > 0.0F) ? spectrum(ramp, place) : float4(0.0F);
        return metal::max(light, 0.0F) * color.rgb * color.a;
    }

    auto glow() const -> float3 {
        constexpr float edge_level = 0.125F;
        const float spread = metal::max(record.hotspot_size, footprint(heading));
        const float softness = record.hotspot_band / side;
        const float reach = distance * metal::rsqrt(spread * spread + softness * softness);
        const float scatter = 1.0F + reach * reach * (metal::powr(edge_level, -2.0F / 3.0F) - 1.0F);
        return colored(record.spectra.hotspot, float3(record.hotspot_gain * metal::powr(scatter, -1.5F)), metal::saturate(0.5F * distance / spread));
    }

    auto rays() const -> float {
        constexpr float2 contrast(1.75F, 0.45F);
        const float angular = distance > 0.0F ? footprint(float2(-heading.y, heading.x)) / distance : INFINITY;
        const float turns = record.starburst_density / math_tau;
        const float resolved = record.starburst_density > 0.0F ? metal::saturate(1.0F - angular * turns) : 1.0F;
        const float grain = resolved > 0.0F ? metal::mix(0.5F, basis_sample(record.streaks, float4(turns * heading, record.shimmer, 0.0F), seeded(record.field)).value, resolved) : 0.5F;
        return metal::powr(metal::max(metal::saturate(contrast.x * grain - contrast.y), FLT_MIN), record.starburst_sharpness);
    }

    auto spikes() const -> float {
        constexpr float2 decay(16.0F, 4.0F);
        const metal_iris_parameters iris = record.lens.pupil.iris;
        const float sector = math_tau / float(iris.blades * (1 + iris.blades % 2));
        const float angle = metal::precise::atan2(-heading.y, heading.x) - iris.rotation;
        const float rate = decay.x + decay.y * record.starburst_sharpness;
        const float half_arc = metal::max(0.5F * metal::min(distance > 0.0F ? footprint(float2(-heading.y, heading.x)) / distance : INFINITY, sector), FLT_EPSILON);
        const float delta = metal::abs(angle - sector * metal::rint(angle / sector));
        const auto mass = [&](const float to) { return metal::copysign(1.0F - metal::exp(-rate * metal::abs(to)), to); };
        const float end = delta + half_arc;
        const float reached = end <= 0.5F * sector ? mass(end) : 2.0F * mass(0.5F * sector) - mass(sector - end);
        return iris_circular(iris) ? 0.0F : half_arc * rate > metal::sqrt(FLT_EPSILON) ? (reached - mass(delta - half_arc)) / (2.0F * half_arc * rate) : metal::exp(-rate * delta);
    }

    auto starburst() const -> float3 {
        constexpr float blade_share = 0.65F;
        constexpr float blade_fade = 1.5F;
        constexpr float2 dispersion(0.35F, 4.0F);
        const float share = distance / record.starburst_length;
        const float fade = 1.0F - share;
        const float spread = dispersion.x * share * metal::clamp(dispersion.y * record.lens.pupil.axial_color, -1.0F, 1.0F);
        const auto light = [&] { return record.starburst_gain * fade * fade * (rays() + blade_share * spikes() * metal::exp(-blade_fade * share)) * float3(1.0F + spread, 1.0F, 1.0F - spread); };
        return fade > 0.0F ? colored(record.spectra.starburst, light(), share) : float3(0.0F);
    }

    auto streak() const -> float3 {
        constexpr float sheen = 0.35F;
        const float2 turn = float2(record.bar_turn);
        const float share = metal::abs(wedge(offset, turn)) / record.bar_length;
        const float across = metal::abs(metal::dot(offset, turn)) * side;
        const float core = field_stroke(across, record.bar_thickness, footprint(turn) * side);
        const float light = metal::mix(sheen * metal::exp(-across / metal::max(record.bar_thickness, 1.0F)), 1.0F, core);
        return colored(record.spectra.bar, float3(record.bar_gain * falloff_power(1.0F - share, record.bar_fall) * light), share);
    }

    auto ring() const -> float3 {
        constexpr float dispersion = 0.6F;
        const float2 radial = center + offset - record.ring_magnification * center;
        const float delta = metal::length(radial) - record.ring_radius;
        const float band = metal::max(record.ring_band, footprint(safe_normalize(radial)) * side);
        const float3 shift = dispersion * record.lens.pupil.axial_color * record.ring_width * float3(-1.0F, 0.0F, 1.0F);
        const auto light = [&](const float moved) { return field_stroke((delta + moved) * side, record.ring_width * side, band); };
        return colored(record.spectra.ring, record.ring_gain * float3(light(shift.x), light(shift.y), light(shift.z)), delta / record.ring_width + 0.5F);
    }

    auto ghost(const uint index, const float3 held) const -> float3 {
        const float2 draw = unit_draws(int4(int(index), 0, 0, 0), seeded(record.draws)).xy;
        const float place = (float(index) + 0.5F + record.ghost_variation * (draw.y - 0.5F)) / float(record.ghost_count);
        const float size = metal::mix(record.ghost_first, record.ghost_last, metal::powr(metal::saturate(place), record.ghost_spacing));
        const float radius = record.ghost_size * (1.0F - record.ghost_variation * draw.x);
        const float2 middle = size * center;
        const float2 delta = (center + offset - middle) * side;
        const metal_iris_parameters iris = record.lens.pupil.iris;
        const float2 normal = safe_normalize(delta);
        const float softness = record.ghost_softness * radius + side * footprint(metal::any(normal != 0.0F) ? normal : heading) - 1.0F;
        const auto light = [&] {
            const auto opening = lens_opening(record.lens.pupil, middle);
            return record.ghost_gain * iris_area(iris) * record.ghost_size * record.ghost_size * opening(metal::copysign(1.0F, size) * delta * image_to_view_axis, float4(radius), 1.0F, softness).rgb;
        };
        return radius > 0.0F && metal::length(delta) <= (iris.circumradius * radius + 0.5F * (softness + 1.0F)) / metal::min(iris.squeeze, 1.0F) ? held + colored(record.spectra.ghosts, light(), place) : held;
    }

    auto light() const -> float3 {
        const auto shown = [](const float gain, const float size, const auto element) { return gain > 0.0F && size > 0.0F ? element() : float3(0.0F); };
        const float3 direct = shown(record.hotspot_gain, record.hotspot_size, [&] { return glow(); }) + shown(record.starburst_gain, record.starburst_length, [&] { return starburst(); })
                              + shown(record.bar_gain, record.bar_length, [&] { return streak(); }) + shown(record.ring_gain, record.ring_width, [&] { return ring(); });
        const uint ghosts = record.ghost_gain > 0.0F && record.ghost_size > 0.0F ? uint(metal::max(record.ghost_count, 0)) : 0U;
        return fold(Steps<uint(flare_ghost_limit)>(ghosts), direct, [&](const uint index, const float3 held) { return ghost(index, held); });
    }
};

template <typename Spectrum>
static inline auto flare_light(const Flare_layer record, const float3 pixel, const Spectrum spectrum) -> float4 {
    const float3 source = anchor_point(record.anchor);
    const metal::float3x2 frame = transform(record.frame);
    const metal::float2x2 axes(frame[0], frame[1]);
    const float2 offset = axes * (pixel.xy - source.xy);
    const float distance = metal::length(offset);
    const Flare<Spectrum> flare{record, spectrum, pixel.z, axes, frame * float3(source.xy - 0.5F, 1.0F), offset, distance, distance > 0.0F ? offset / distance : float2(1.0F, 0.0F)};
    return metal::isnan(source.z) ? float4(0.0F) : float4(flare.light(), 1.0F);
}

// --- [SHAFTS]

template <typename Tap>
static inline auto ray_light(const Ray_march record, const float2 point, const Tap tap) -> float4 {
    const float3 source = anchor_point(record.anchor);
    const float2 delta = source.xy - point;
    const float distance = metal::length(delta);
    const float span = metal::min(record.reach, distance);
    const Steps<uint(ray_sample_limit)> steps(metal::min(float(record.samples), metal::ceil(span)));
    const auto marched = [&] {
        const float interval = 1.0F / float(steps.count);
        const auto drawn = [&] { return record.jitter * (sample_sequence(uint2(point), record.seed.period, seeded({record.seed.seed, 0U, record.seed.stream}))(0U).square.x - 0.5F); };
        const float place = 0.5F + (steps.count > 1U && record.jitter > 0.0F ? drawn() : 0.0F);
        return fold(steps, float4(0.0F, 0.0F, 0.0F, 1.0F), [&](const uint index, const float4 held) {
            const float remaining = falloff_power(1.0F - float(index + 1U) * interval, record.falloff + 1.0F);
            return float4(held.rgb + (held.a - remaining) * tap(point + (float(index) + place) * interval * span / distance * delta), remaining);
        }).rgb;
    };
    const float3 light = record.gain <= 0.0F ? float3(0.0F) : record.gain * (steps.count > 0U && span > 0.0F ? marched() : tap(point));
    return metal::isnan(source.z) ? float4(0.0F) : float4(light, 1.0F);
}
#endif
