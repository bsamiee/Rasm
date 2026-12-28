#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { flare_face_limit = 24, flare_reflection_limit = flare_face_limit * (flare_face_limit - 1) / 2, flare_reflection_columns = 8, flare_ghost_limit = 64, ray_sample_limit = 512 };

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
    metal_table_texture reflections MEANING("Rows the kernel lens_ghosts wrote, which replace the ghosts stated below where the lens states its focal length and sensor");
    Lens lens;
    Anchor_parameters anchor;
    metal_noise_source_parameters streaks;
    metal_seed_parameters field;
    metal_seed_parameters draws;
    metal_packed_float3x2 frame;
    Flare_spectra spectra;
    float hotspot_gain;
    float hotspot_size MEANING("Radius of the light source in short sides of the picture, which holds half of the glow and widens each spike");
    float hotspot_band MEANING("Pixels by which haze softens the glow");
    float starburst_gain;
    float starburst_length MEANING("Reach of the star in short sides");
    float starburst_density MEANING("Rays of dust around a whole turn");
    float starburst_sharpness MEANING("Power on rays and spikes, which thins them");
    float shimmer MEANING("Place in the noise of the rays, which moves them with time");
    float bar_gain;
    float bar_length MEANING("Reach of the streak to either side in short sides");
    float bar_thickness MEANING("Pixels between the points at half of the light across the streak");
    packed_float2 bar_turn MEANING("Direction across the streak");
    float ring_gain;
    float ring_radius MEANING("Radius of the halo in short sides");
    float ring_width MEANING("Width of the halo in short sides");
    float ring_band MEANING("Pixels over which the edges of the halo fade");
    float ring_magnification MEANING("Place of the halo along the line from the source through the middle, 1 at the source and 0 at the middle");
    float ghost_gain;
    float ghost_size MEANING("Radius of the widest ghost in pixels");
    float ghost_first MEANING("Place of the first ghost, 1 at the source, 0 at the middle, below 0 across from the source");
    float ghost_last MEANING("Place of the last ghost");
    float ghost_variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which ghosts differ in size and spacing");
    float ghost_softness MEANING("Fade at the rim of a ghost over its radius");
    int32_t ghost_count;
    float bar_falloff MEANING("Power of the fade along the streak");
    float ghost_spacing MEANING("Power that gathers ghosts at the first place, 1 for even steps");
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
    float density MEANING("Share of the way to the source over which light gathers, 1 for all of it");
} Ray_march;

typedef struct Lens_ghosts {
    Lens_face faces MEANING("Faces in order from the scene, the blades among them")[flare_face_limit];
    uint32_t count;
} Lens_ghosts;

static_assert(sizeof(Anchor_parameters) == 180U && alignof(Anchor_parameters) == 4U);
static_assert(sizeof(Flare_ramp) == 12U && sizeof(Flare_spectra) == 60U && alignof(Flare_spectra) == 4U);
static_assert(sizeof(Flare_layer) == 680U && alignof(Flare_layer) == 8U);
static_assert(sizeof(Flare_occlusion) == 184U && sizeof(Ray_occlusion) == 180U && sizeof(Ray_march) == 216U && sizeof(Lens_ghosts) == 964U);
static_assert(__builtin_offsetof(Anchor_parameters, target) == 152U && __builtin_offsetof(Anchor_parameters, projected) == 176U);
static_assert(__builtin_offsetof(Flare_layer, lens) == 8U && __builtin_offsetof(Flare_layer, spectra) == 512U && __builtin_offsetof(Flare_layer, hotspot_gain) == 572U);
static_assert(__builtin_offsetof(Ray_march, reach) == 192U && __builtin_offsetof(Ray_march, gain) == 200U && __builtin_offsetof(Ray_march, density) == 212U);

// --- [LENSES]

PRESET metal_film_layer lens_coating_magnesium_fluoride = {.thickness = 0.1F, .index = 1.38F, .dispersion = 1.0F / 106.0F};

PRESET Lens_ghosts lens_double_gauss = {
    .faces =
        {{.curvature = 1.0F / 0.054153F, .thickness = 0.008747F, .index = 1.60738F, .dispersion = 1.0F / 56.65F, .extent = 0.029225F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / 0.152522F, .thickness = 0.0005F, .index = 1.0F, .extent = 0.028141F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / 0.035951F, .thickness = 0.014F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.024296F, .coating = lens_coating_magnesium_fluoride},
            {.thickness = 0.003777F, .index = 1.60342F, .dispersion = 1.0F / 38.03F, .extent = 0.021297F, .coating = {.index = 1.0F}},
            {.curvature = 1.0F / 0.02227F, .thickness = 0.014253F, .index = 1.0F, .extent = 0.014919F, .coating = lens_coating_magnesium_fluoride},
            {.thickness = 0.012428F, .index = 1.0F, .extent = 0.010229F, .coating = {.index = 1.0F}, .blades = 1U},
            {.curvature = 1.0F / -0.025685F, .thickness = 0.003777F, .index = 1.60342F, .dispersion = 1.0F / 38.03F, .extent = 0.013188F, .coating = lens_coating_magnesium_fluoride},
            {.thickness = 0.010834F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.016468F, .coating = {.index = 1.0F}},
            {.curvature = 1.0F / -0.03698F, .thickness = 0.0005F, .index = 1.0F, .extent = 0.01893F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / 0.196417F, .thickness = 0.006858F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.021311F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / -0.067148F, .thickness = 0.057315F, .index = 1.0F, .extent = 0.021646F, .coating = lens_coating_magnesium_fluoride}},
    .count = 11U
};

PRESET Lens_focus lens_focus_double_gauss = {.focal_length = 0.0995F, .f_number = 5.0F, .sensor_height = 0.0496F, .distance = 1.0e+9F};

PRESET Lens_ghosts lens_triplet = {
    .faces =
        {{.curvature = 1.0F / 0.02201359F, .thickness = 0.00325896F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.0095F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / -0.43576044F, .thickness = 0.00600755F, .index = 1.0F, .extent = 0.0095F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / -0.02221328F, .thickness = 0.00099997F, .index = 1.62004F, .dispersion = 1.0F / 36.37F, .extent = 0.005F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / 0.02029192F, .index = 1.0F, .extent = 0.005F, .coating = lens_coating_magnesium_fluoride},
            {.thickness = 0.00475041F, .index = 1.0F, .extent = 0.005F, .coating = {.index = 1.0F}, .blades = 1U},
            {.curvature = 1.0F / 0.0796836F, .thickness = 0.00295208F, .index = 1.62041F, .dispersion = 1.0F / 60.32F, .extent = 0.0075F, .coating = lens_coating_magnesium_fluoride},
            {.curvature = 1.0F / -0.01839533F, .thickness = 0.04220778F, .index = 1.0F, .extent = 0.0075F, .coating = lens_coating_magnesium_fluoride}},
    .count = 7U
};

PRESET Lens_focus lens_focus_triplet = {.focal_length = 0.05F, .f_number = 5.0F, .sensor_height = 0.024F, .distance = 1.0e+9F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

// --- [SOURCES]

[[gnu::always_inline]] static inline auto anchor_point(const Anchor_parameters anchor) -> float3 {
    const float4 target = float4(anchor.target);
    const Projected source = anchor.projected == 0U ? Projected{float2(anchor.position), INFINITY}
                             : target.w == 0.0F     ? distant(anchor.camera, target.xyz)
                                                    : camera_pixel(anchor.camera, float4(target.xyz, 1.0F));
    return present(float3(source.point, source.depth), present(source.point));
}

static inline auto falloff_power(const float share, const float power) -> float { return share <= 0.0F ? 0.0F : power == 0.0F ? 1.0F : metal::powr(share, power); }

// --- [REFLECTIONS]

struct Reflection {
    metal::float2x4 height;
    metal::float2x4 angle;
    metal::float2x4 blades;
    metal::float2x4 rim;
    float4 light;

    auto operator[](const uint column) const -> float4 {
        const auto least = [](const float4 values) {
            const float2 pair = metal::min(values.xy, values.zw);
            return metal::min(pair.x, pair.y);
        };
        const float4 bounds(least(angle[0]), -least(-angle[0]), -least(-metal::abs(height[0])), -least(-light));
        const metal::array<float4, uint(flare_reflection_columns)> columns{{bounds, height[0], angle[0], blades[0], blades[1], rim[0], rim[1], light}};
        return columns[column];
    }
};

static inline auto reflection_light() -> Spectral_sample { return with<&metal_spectral_quadrature::count>(metal_spectral_quadrature(visible_light), 4U)(0U); }

static inline auto traced_reflection(constant Lens_ghosts& lens, const uint row) -> Reflection {
    const Wavelengths at = reflection_light().at;
    const uint far = uint(metal::rint(metal::sqrt(float(2U * row + 2U))));
    const uint near = row - far * (far - 1U) / 2U;
    const uint count = metal::min(lens.count, uint(flare_face_limit));
    const auto behind = [&](const uint face) { return face == 0U ? float4(1.0F) : refractive_index(lens.faces[face - 1U].index, lens.faces[face - 1U].dispersion)(at); };

    const auto crossed = [&](const uint step, const Reflection held) -> Reflection {
        const bool returning = step > far && step <= 2U * far - near;
        const bool mirrored = step == far || step == 2U * far - near;
        const uint index = step <= far ? step : returning ? 2U * far - step : step - 2U * (far - near);
        const Lens_face face = lens.faces[index];
        const float4 front = behind(index);
        const float4 back = behind(index + 1U);
        const float4 before = returning ? -back : front;
        const float4 after = mirrored ? -before : returning ? -front : back;
        const float distance = returning != mirrored ? -lens.faces[metal::max(index, 1U) - 1U].thickness : face.thickness;
        const auto passed = [&](const metal::float2x4 ray) {
            const float4 slope = (before * ray[1] - (after - before) * face.curvature * ray[0]) / after;
            return metal::float2x4(ray[0] + distance * slope, slope);
        };
        const auto tighter = [&](const metal::float2x4 clip) {
            const metal::float2x4 here = metal::float2x4(held.height[0], held.angle[0]) * safe_div(1.0F, face.extent);
            const bool4 closer = metal::abs(here[0]) > metal::abs(clip[0]);
            return metal::float2x4(metal::select(clip[0], here[0], closer), metal::select(clip[1], here[1], closer));
        };
        const bool stop = face.blades != 0U;
        const float4 reflectance = stop ? float4(0.0F) : film_light(1.0F, at, face.coating, Phasor(back), 0.25F * metal::dot(front, float4(1.0F))).reflected;
        return {passed(held.height), passed(held.angle), stop ? tighter(held.blades) : held.blades, stop ? held.rim : tighter(held.rim), held.light * (mirrored ? reflectance : 1.0F - reflectance)};
    };
    const metal::float2x4 none(0.0F);
    const Reflection start{{float4(lens.faces[0].extent), float4(0.0F)}, {float4(0.0F), float4(1.0F)}, none, none, float(far < count)};
    return fold(Steps<3U * uint(flare_face_limit)>(far < count ? count + 2U * (far - near) : 0U), start, crossed);
}

struct Lens_reflections {
    static constexpr constant uint word_bits = uint(sizeof(uint) * CHAR_BIT);
    static constexpr constant uint words = (uint(flare_reflection_limit) + word_bits - 1U) / word_bits;

    Lens lens;
    metal_table_texture table;
    float2 extent;
    float pixel;
    float2 angle;

    static auto of(const Lens lens, const metal_table_texture table, const float2 source, const float2 extent) -> Lens_reflections {
        const float pixel = lens.focus.sensor_height / extent.y;
        return {lens, table, extent, pixel, pixel * (source - 0.5F * extent) / lens.focus.focal_length};
    }

    auto near(const uint word, const float2 middle, const float2 half_size) const -> uint {
        const uint first = word * word_bits;
        const float2 point = pixel * (middle - 0.5F * extent);
        return fold(Steps<word_bits>(metal::subsat(table.get_height(), first)), 0U, [&](const uint bit, const uint held) {
            const float4 bounds = table.read(uint2(0U, first + bit));
            const float2 away = segment_offset(point, bounds.x * angle, bounds.y * angle);
            const float gap = metal::length(away) - pixel * metal::dot(metal::abs(safe_normalize(away)), half_size);
            return metal::insert_bits(held, uint(bounds.w > 0.0F && gap < metal::max(bounds.z, pixel) + pixel), bit, 1U);
        });
    }

    auto light(const float2 at, const uint (&rows)[words]) const -> float3 {
        const float2 point = pixel * (at - 0.5F * extent);
        const float obstruction = metal::saturate(lens.pupil.iris.obstruction);
        const auto outline = iris_outline(lens.pupil.iris);
        const Seen_bundle colors = seen_bundle(reflection_light());
        const auto seen = [&](const uint row) {
            const auto column = [&](const uint index) { return table.read(uint2(index, row)); };
            const float4 stated = column(1U);
            const float4 shift = column(2U);
            const float4 size = metal::copysign(metal::max(metal::abs(stated), pixel), stated);
            const metal::float2x4 pupil((point.x - shift * angle.x) / size, (point.y - shift * angle.y) / size);
            const auto landed = [&](const float4 height, const float4 slope) { return metal::float2x4(height * pupil[0] + slope * angle.x, height * pupil[1] + slope * angle.y); };
            const auto inside = [&](const float edge, const float4 reached, const float4 height) {
                return metal::saturate(0.5F + (edge - reached) * safe_div(metal::abs(size), pixel * metal::abs(height), float4(FLT_MAX)));
            };
            const auto disc = [&](const float4 height, const float4 slope) {
                const metal::float2x4 spot = landed(height, slope);
                return inside(1.0F, metal::sqrt(spot[0] * spot[0] + spot[1] * spot[1]), height);
            };
            const auto passed = [&](const float4 entered) {
                const float4 stop = column(3U);
                const metal::float2x4 spot = landed(stop, column(4U));
                const auto reached = [&](const int lane) { return outline(float2(spot[0][lane], spot[1][lane])).x; };
                const float4 rim(reached(0), reached(1), reached(2), reached(3));
                const float4 open = inside(1.0F, rim, stop) - metal::select(float4(0.0F), inside(obstruction, rim, stop), obstruction > 0.0F && stop != 0.0F);
                return colors(column(7U) * entered * disc(column(5U), column(6U)) * open * (pixel * pixel * extent.x * extent.y) / (M_PI_F * size * size));
            };
            const float4 entered = disc(1.0F, 0.0F);
            return metal::any(entered > 0.0F) ? passed(entered) : float3(0.0F);
        };

        struct Gathered {
            float3 light;
            uint rows;
        };

        const auto gathered = [&](const uint word, const float3 before) {
            return fold(Steps<word_bits>(metal::popcount(rows[word])), Gathered{before, rows[word]}, [&](const uint, const Gathered held) {
                return Gathered{held.light + seen(word * word_bits + metal::ctz(held.rows)), held.rows & (held.rows - 1U)};
            }).light;
        };
        return metal::max(fold(Steps<words>(), float3(0.0F), gathered), 0.0F);
    }
};

// --- [ELEMENTS]

template <typename Spectrum>
struct Flare {
    Flare_layer record;
    Spectrum spectrum;
    float side;
    float corner;
    float3 channels;
    metal::float2x2 axes;
    float2 center;
    float2 offset;
    float distance;
    float2 heading;

    auto footprint(const float2 normal) const -> float { return metal::abs(metal::dot(normal, axes[0])) + metal::abs(metal::dot(normal, axes[1])); }

    auto footprint_angle() const -> float { return metal::min(safe_div(footprint(float2(-heading.y, heading.x)), distance, M_PI_F), M_PI_F); }

    auto colored(const Flare_ramp ramp, const float3 light, const float place) const -> float3 {
        const float4 color = metal::any(light > 0.0F) ? spectrum(ramp, place) : float4(0.0F);
        return metal::max(light, 0.0F) * color.rgb * color.a;
    }

    auto glow() const -> float3 {
        constexpr float half_of_light = 3.0F;
        const float spread = metal::max(record.hotspot_size, footprint(heading));
        const float softness = record.hotspot_band / side;
        const float scatter = 1.0F + half_of_light * distance * distance / (spread * spread + softness * softness);
        return colored(record.spectra.hotspot, float3(record.hotspot_gain * metal::powr(scatter, -1.5F)), metal::saturate(0.5F * distance / spread));
    }

    auto rays() const -> float {
        constexpr float2 noise_range(0.26F, 0.83F);
        const float turns = record.starburst_density / math_tau;
        const float resolved = metal::saturate(1.0F - footprint_angle() * turns);
        const float grain = resolved > 0.0F ? metal::mix(0.5F, basis_sample(record.streaks, float4(turns * heading, record.shimmer, 0.0F), seeded(record.field)).value, resolved) : 0.5F;
        return metal::saturate((grain - noise_range.x) / (noise_range.y - noise_range.x));
    }

    auto spikes() const -> float {
        const metal_iris_parameters iris = record.lens.pupil.iris;
        const float blades = float(metal::max(3, iris.blades));
        const float repeats = iris.blades % 2 == 0 ? 0.5F * blades : blades;
        const float bent = repeats * metal::asin(metal::saturate(iris.roundness) * metal::sinpi(1.0F / blades));
        const float slit = repeats * (metal::min(safe_div(record.hotspot_size, distance, M_PI_F), M_PI_F) + 0.5F * footprint_angle());
        const float width = slit + metal::tan(metal::min(bent, M_PI_2_F * (1.0F - 0x1p-12F)));
        const float across = repeats * (metal::precise::atan2(heading.y, heading.x) - iris.rotation - M_PI_F / blades);
        const float ratio = metal::sin(across) / metal::sinh(metal::min(width, 0.5F * float(FLT_MAX_EXP)));
        return slit / (width * (1.0F + ratio * ratio));
    }

    auto starburst() const -> float3 {
        const float3 fade = metal::saturate(1.0F - safe_div(float3(distance), record.starburst_length * channels, float3(1.0F)));
        const auto light = [&](const float shape) { return metal::powr(metal::max(shape, FLT_MIN), record.starburst_sharpness); };
        return metal::any(fade > 0.0F) ? colored(record.spectra.starburst, record.starburst_gain * fade * fade * (light(rays()) + light(spikes())), distance / record.starburst_length) : float3(0.0F);
    }

    auto streak() const -> float3 {
        const float2 turn = float2(record.bar_turn);
        const float share = metal::abs(wedge(offset, turn)) / record.bar_length;
        const float width = metal::max(record.bar_thickness, footprint(turn) * side);
        const float across = 2.0F * metal::dot(offset, turn) * side / width;
        return colored(record.spectra.bar, float3(record.bar_gain * falloff_power(1.0F - share, record.bar_falloff) * record.bar_thickness / (width * (1.0F + across * across))), share);
    }

    auto ring() const -> float3 {
        const float2 radial = center + offset - record.ring_magnification * center;
        const float3 delta = metal::length(radial) - record.ring_radius * channels;
        const float band = metal::max(record.ring_band, footprint(safe_normalize(radial)) * side);
        const auto light = [&](const float across) { return outline_coverage(across * side, record.ring_width * side, band); };
        return colored(record.spectra.ring, record.ring_gain * float3(light(delta.r), light(delta.g), light(delta.b)), delta.g / record.ring_width + 0.5F);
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
            const auto opening = lens_opening(record.lens.pupil, safe_div(middle, float2(corner)) * image_to_view_axis);
            return record.ghost_gain * iris_area(iris) * record.ghost_size * record.ghost_size * opening(metal::copysign(1.0F, size) * delta * image_to_view_axis, float4(radius), 1.0F, softness).rgb;
        };
        return radius > 0.0F && metal::length(delta) <= (iris.circumradius * radius + 0.5F * (softness + 1.0F)) / metal::min(iris.squeeze, 1.0F) ? held + colored(record.spectra.ghosts, light(), place)
                                                                                                                                                 : held;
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
    const Flare<Spectrum> flare{
        record,
        spectrum,
        pixel.z,
        metal::length(frame[2]),
        record.lens.pupil.channels().rgb,
        axes,
        frame * float3(source.xy, 1.0F),
        offset,
        distance,
        distance > 0.0F ? offset / distance : float2(1.0F, 0.0F)
    };
    return metal::isnan(source.z) ? float4(0.0F) : float4(flare.light(), 1.0F);
}

// --- [SHAFTS]

template <typename Tap>
static inline auto ray_light(const Ray_march record, const float2 point, const Tap tap) -> float4 {
    const float3 source = anchor_point(record.anchor);
    const float2 delta = record.density * (source.xy - point);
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
