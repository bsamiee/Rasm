#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/textures.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
typedef metal::texture2d<float, metal::access::sample> shading_texture_picture;
#else
typedef struct shading_texture_picture {
    uint64_t handle SLOT(gpu);
} shading_texture_picture;
#endif

enum { shading_most_lamps = 256, shading_light_most_masks = 8 };

typedef enum __attribute__((enum_extensibility(closed))) shading_light_shape : uint32_t {
    shading_light_shape_rectangle,
    shading_light_shape_ellipse,
    shading_light_shape_sphere,
    shading_light_shape_tube,
    shading_light_shape_distant
} shading_light_shape;

typedef struct SUBJECT(light) shading_light_mask {
    shading_texture_picture picture
        MEANING("Light each part lets pass, in color, as a window, a blind or leaves. Its rim goes on outside. Null for a dark card, which passes nothing inside its rim and hides nothing outside");
    packed_float3 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Where the middle of the picture stands, in meters");
    uint32_t repeats MEANING("1 to repeat the picture over the whole plane in place of its rim");
    packed_float3 across PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Half its width in meters. Its direction is the right of the picture");
    packed_float3 up PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Half its height in meters");
} shading_light_mask;

typedef struct SUBJECT(light) shading_light {
    shading_texture_picture picture MEANING("Emission across the face a point sees, which multiplies the radiance. Null for an even one");
    shading_texture_picture profile
        MEANING("Intensity of a luminaire over its largest, the angle off the axis across from 0 to 180 degrees and the turn about it down. Null for the beam focus states");
    DEVICE_POINTER(shading_light_mask) masks MEANING("Address of the first mask before it. All of them hide the same lamp, so a bar behind a leaf hides nothing twice");
    shading_light_shape shape;
    float focus PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Power of the cosine off the axis of a face. 0 shines evenly, as a softbox does") USUAL(0.0F, 16.0F);
    packed_float3 center PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Position in meters. Direction toward a distant light");
    float angular_radius PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Half the angle a distant light covers. 0.00465 for the sun") USUAL(0.0F, 0.1F);
    packed_float3 across PARAMETER(
        parameter_unit_meter, -INFINITY, INFINITY, "Half the width of a face in meters, half the length of a tube, or the radius of a sphere. Its direction is the right of the picture");
    uint32_t mask_count PARAMETER(parameter_unit_one, 0U, shading_light_most_masks, "Masks before it, which lie in a row");
    packed_float3 up PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Half the height of a face in meters, or the radius of a tube. A face shines along across × up");
    float edge PARAMETER(
        parameter_unit_one, -1.0F, 0.5F, "Light at the rim over that in the middle, less 1, at the same power. 0 shines evenly, -0.6 as a softbox fades toward its rim, 0.3 as tubes around a frame");
    packed_float3 radiance PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Light each point of the source sends into each direction");
    uint32_t emitter ENTRY("emitters", "Place of its spectrum in the list of shading_lamp_source that follows the lamps, counted from 1. 0 for a lamp known by its color alone");
    float fade PARAMETER(parameter_unit_one, -1.0F, 1.0F, "How much the light rises toward the end across points to and falls toward the other, as a share of its mean, at the same power");
    float beam PARAMETER(
        parameter_unit_radian, 0.0F, 6.2831853F, "Whole angle of the cone a rectangle or an ellipse shines within, about its axis. 0 for none, as a sphere, a tube and a distant light have")
        USUAL(0.1745329F, 3.1415927F);
    float blend PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cone, inward from its rim, over which its light fades out. The light on the axis stays");
    uint32_t reserved;
} shading_light;

typedef struct SUBJECT(light) shading_light_environment {
    shading_texture_picture radiance MEANING("Equal-area octahedral map with every level, the weight each texel is sampled by in alpha");
    shading_texture_picture filtered
        MEANING("The same map seen by rougher mirrors on each level, and by a diffuse surface on the last. Its outer texels lie on the rim of the map, so the rim closes without a seam");
    packed_quaternion turn MEANING("Rotation from the scene to the map");
    packed_float3 gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the radiance of the map") USUAL(0.0F, 4.0F);
    uint32_t reserved;
} shading_light_environment;

typedef struct SUBJECT(light) shading_light_studio {
    packed_float3 sky PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Radiance from above");
    float ground PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky that comes from below");
    packed_float3 horizon PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Radiance of a glow along the horizon");
    float horizon_height PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Sine of the angle the glow stands above level");
    packed_float3 softbox PARAMETER(parameter_unit_watt_per_square_meter_steradian, 0.0F, INFINITY, "Radiance of an upright strip of light");
    float softbox_side PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of its direction the strip stands to the right");
    float horizon_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sine over which the glow falls to a third") USUAL(0.02F, 0.5F);
    float softbox_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of direction over which the strip falls to a third") USUAL(0.02F, 0.5F);
    float gradation PARAMETER(parameter_unit_one,
        0.0F,
        100.0F,
        "Radiance of the sky at the horizon over that overhead. At a height g it is h + (1 - h) exp(0.54 (1 - 1 / sin g)), and the ground lies even below. 0 for a room, whose sky fades into its "
        "ground") USUAL(0.0F, 4.0F);
} shading_light_studio;

static_assert(sizeof(shading_light_studio) == 60U && alignof(shading_light_studio) == 4U);
static_assert(sizeof(shading_texture_picture) == 8U && alignof(shading_texture_picture) == 8U);
static_assert(sizeof(shading_light_mask) == 48U && alignof(shading_light_mask) == 8U && __builtin_offsetof(shading_light_mask, across) == 24U);
static_assert(sizeof(shading_light) == 112U && alignof(shading_light) == 8U);
static_assert(__builtin_offsetof(shading_light, center) == 32U && __builtin_offsetof(shading_light, radiance) == 80U);
static_assert(sizeof(shading_light_environment) == 48U && __builtin_offsetof(shading_light_environment, gain) == 32U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(shading_light_studio, photographic) = {
    .sky = {0.39F, 0.47F, 0.59F},
    .ground = 0.25F,
    .horizon = {0.56F, 0.42F, 0.3F},
    .horizon_height = -0.18F,
    .softbox = {0.85F, 0.85F, 0.85F},
    .softbox_side = -0.37F,
    .horizon_width = 0.12F,
    .softbox_width = 0.11F
};

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Lamp by the light that falls on a surface facing it: a distant one of half that angle, else a ball of that radius, a meter from the surface. None is smaller than the sun, as a point has no "
        "radiance") static inline shading_light
shading_light_facing(const shading_light_shape shape, const packed_float3 center, const float size, const packed_float3 irradiance) {
    const float smallest = 0.00465F;
    const float widest = 1.5F;
    const bool distant = shape == shading_light_shape_distant;
    const float held = size < smallest ? smallest : distant && size > widest ? widest : size;
    const float radius = distant ? __builtin_sinf(held) : held;
    const float spread = 0.5F * math_tau * radius * radius;
    shading_light_shape shown = shape;
    if (!distant) {
        shown = shading_light_shape_sphere;
    }
    const shading_light lamp = {
        .shape = shown,
        .center = center,
        .angular_radius = distant ? held : 0.0F,
        .across = {radius, 0.0F, 0.0F},
        .radiance = {irradiance.x / spread, irradiance.y / spread, irradiance.z / spread},
    };
    return lamp;
}

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#if defined(__cplusplus) || defined(__METAL_VERSION__)

namespace graphics::shading {

// --- [ENVIRONMENT]

CONSTANT packed_float2 sky_rise = {-0.75F, 0.75F};
CONSTANT packed_float2 softbox_rise = {-0.45F, 0.3F};

template <typename Vector>
static inline auto studio_diffuse(const shading_light_studio held, const Vector facing) -> Vector {
    const auto moments = [](const float center, const float width) {
        const auto part = [&](const float extent) {
            const float depth = SCALAR(fmin)(extent / SCALAR(fmax)(width, __FLT_MIN__), 64.0F);
            const float left = SCALAR(exp)(-depth);
            return Vector{1.0F - left, 1.0F - left * (1.0F + depth), 2.0F - left * (2.0F + depth * (2.0F + depth))};
        };
        const Vector first = part(1.0F - center);
        const Vector last = part(1.0F + center);
        const float whole = width * (first.x + last.x);
        const float leaning = width * width * (first.y - last.y);
        const float spread = width * width * width * (first.z + last.z);
        return 0.5F * Vector{whole, center * whole + leaning, center * (center * whole + 2.0F * leaning) + spread};
    };
    const auto gathered = [](const float mean, const float along, const float squared) { return SCALAR(fmax)(mean + 2.0F * along + 0.625F * (3.0F * squared - mean), 0.0F); };
    const auto level = [&](const Vector band) {
        const float squared = facing.z * facing.z;
        return gathered(band.x, band.y * facing.z, band.z * squared + 0.5F * (band.x - band.z) * (1.0F - squared));
    };
    const auto sky = [&] {
        const Vector above{0.5F, 0.25F, 1.0F / 6.0F};
        const Vector overhead{0.261851F, 0.1793F, 0.134393F};
        const float rise = 0.5F * (sky_rise.y - sky_rise.x);
        const float lit = SCALAR(fmin)(SCALAR(fmax)(0.5F + (0.5F - 0.1F * rise * rise) * facing.z, 0.0F), 1.0F);
        return held.gradation > 0.0F ? level(overhead + (above - overhead) * held.gradation + held.ground * above * Vector{1.0F, -1.0F, 1.0F}) : held.ground + (1.0F - held.ground) * lit;
    };
    const auto softbox = [&] {
        const float middle = 0.5F * (softbox_rise.x + softbox_rise.y);
        const float square = middle * middle + (softbox_rise.y - softbox_rise.x) * (softbox_rise.y - softbox_rise.x) / 20.0F;
        const Vector band = moments(held.softbox_side, held.softbox_width);
        const float radius = SCALAR(fmax)(SCALAR(sqrt)(SCALAR(fmax)(1.0F - held.softbox_side * held.softbox_side, 0.0F)), -softbox_rise.x);
        const float shown = 0.5F - (2.0F / math_tau) * middle / radius;
        const float raised = (2.0F / math_tau) * radius * band.x * (1.0F - 0.5F * square / (radius * radius));
        const float around = band.x - band.z;
        const float squared =
            shown * band.z * facing.x * facing.x + around * (0.25F * facing.z * facing.z + (shown - 0.25F) * facing.y * facing.y) + 2.0F * held.softbox_side * raised * facing.x * facing.z;
        return gathered(shown * band.x, shown * band.y * facing.x + raised * facing.z, squared);
    };
    const auto color = [](const packed_float3 light) { return Vector{light.x, light.y, light.z}; };
    return sky() * color(held.sky) + level(moments(held.horizon_height, held.horizon_width)) * color(held.horizon) + softbox() * color(held.softbox);
}

}

#endif

#ifdef __METAL_VERSION__

namespace graphics::shading {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant metal::sampler anisotropic_clamped(metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge, metal::max_anisotropy(16));
constexpr constant uint map_taps = 4U;
constexpr constant float map_reach = 2.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Light_sample {
    float3 direction;
    float3 radiance;
    float distance;
    float density;
    float3 passed = float3(1.0F);

    static auto absent(const float3 direction) -> Light_sample { return {direction, float3(0.0F), INFINITY, 0.0F}; }
};

// --- [ENVIRONMENT]

struct Studio {
    shading_light_studio held;
    float4 turn = float4(0.0F, 0.0F, 0.0F, 1.0F);

    auto radiance(const float3 direction, const float solid_angle = 0.0F) const -> float3 {
        const float3 facing = rotated(turn, direction);
        const float spread = metal::sqrt(M_1_PI_F * solid_angle);
        const auto graded = [&] {
            const float sky = metal::mix(metal::exp(0.54F * (1.0F - 1.0F / metal::max(facing.z, FLT_EPSILON))), 1.0F, held.gradation);
            return metal::mix(held.ground, sky, metal::saturate(0.5F + 0.5F * facing.z / metal::max(spread, FLT_EPSILON)));
        };
        const float sky = held.gradation > 0.0F ? graded() : metal::mix(held.ground, 1.0F, metal::smoothstep(sky_rise.x - spread, sky_rise.y + spread, facing.z));
        const float upright = metal::smoothstep(softbox_rise.x - spread, softbox_rise.y + spread, facing.z);
        const float2 away = metal::abs(facing.zx - float2(held.horizon_height, held.softbox_side));
        const float2 width(held.horizon_width, held.softbox_width);
        const float2 blurred = metal::max(width + spread, FLT_MIN);
        const float2 glow = width / blurred * metal::exp(-away / blurred);
        return sky * float3(held.sky) + glow.x * float3(held.horizon) + glow.y * upright * float3(held.softbox);
    }

    auto arriving(const Mirror_lobe lobe) const -> float3 { return lobe.diffuse ? M_1_PI_F * irradiance(lobe.axis) : radiance(lobe.axis, M_PI_F * lobe.slope() * lobe.slope()); }

    auto irradiance(const float3 normal) const -> float3 { return M_PI_F * studio_diffuse(held, rotated(turn, normal)); }
};

struct Environment {
    shading_light_environment held;

    auto inward(const float3 direction) const -> float3 { return rotated(float4(held.turn), direction); }

    auto outward(const float3 direction) const -> float3 { return inverse_rotated(float4(held.turn), direction); }

    // --- [FILTERED]

    auto radiance(const float3 direction, const float solid_angle = 0.0F) const -> float3;

    auto reflected(const float3 direction, const float roughness) const -> float3 {
        const uint roughest = held.filtered.get_num_mip_levels() - 2U;
        const float level = float(roughest) * metal::saturate(roughness);
        const uint sharper = uint(level);
        return metal::mix(filtered(direction, sharper), filtered(direction, metal::min(sharper + 1U, roughest)), level - float(sharper));
    }

    auto irradiance(const float3 normal) const -> float3 { return M_PI_F * filtered(normal, held.filtered.get_num_mip_levels() - 1U); }

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const float seen = M_PI_F * lobe.slope() * lobe.slope();
        const float texels = seen * isotropic_share * float(held.filtered.get_width()) * float(held.filtered.get_height());
        const auto mirrored = [&] { return mixed(texels, [&] { return radiance(lobe.axis, seen); }, [&] { return reflected(lobe.axis, metal::sqrt(lobe.alpha())); }); };
        return lobe.diffuse ? M_1_PI_F * irradiance(lobe.axis) : mirrored();
    }

    // --- [SAMPLING]

    auto found(const float3, const float3 direction) const -> Light_sample;
    auto sample(const float3, const float2 random) const -> Light_sample;

private:
    static constexpr constant float isotropic_share = 0.25F * M_1_PI_F;
    static constexpr constant uint most_halvings = 14U;

    auto filtered(const float3 direction, const uint level) const -> float3;

    auto shone(const float3 direction, const float2 at) const -> Light_sample {
        const uint2 size = texture_extent(held.radiance);
        const float lit = held.radiance.read(metal::min(uint2(at * float2(size)), size - 1U)).a;
        const float mean = held.radiance.read(uint2(0U), held.radiance.get_num_mip_levels() - 1U).a;
        return {direction, float3(held.gain) * held.radiance.sample(edge_trilinear, at, metal::level(0.0F)).rgb, INFINITY, safe_div(lit, mean) * isotropic_share};
    }
};

// --- [LIGHTS]

struct Lit {
    float3 answered;
    float3 passed;
};

struct Received {
    float3 radiance;
    float3 glow;
};

struct Seen_lamp {
    float3 radiance;
    shading_lamp_source source;

    auto lit(const float3 value, const float4 metamerism) const -> float3 {
        return source.emitter.spectrum == shading_lamp_spectrum_color ? radiance * value : luminance(radiance) * source.rendering(value, metamerism * mean_level(value));
    }

    auto fluoresced(const shading_fluorescence body, const float3 passed) const -> float3 { return body.yield > 0.0F ? source.emitter.fluoresced(body, radiance * passed) : float3(0.0F); }
};

struct Face {
    float3 middle;
    float3 across;
    float3 up;

    auto along(const float2 step) const -> float3 { return step.x * across + step.y * up; }

    auto at(const float2 place) const -> float3 { return middle + along(place); }

    auto normal() const -> float3 { return metal::cross(across, up); }

    auto placed(const float3 offset) const -> float2 {
        const float3 axis = normal();
        const float3 place = offset - middle;
        const float2 projected(metal::dot(place, metal::cross(up, axis)), metal::dot(place, metal::cross(axis, across)));
        return safe_div(projected, float2(metal::length_squared(axis)), float2(INFINITY));
    }

    auto reach(const float3 direction) const -> float { return safe_div(metal::dot(middle, normal()), metal::dot(direction, normal()), -1.0F); }
};

struct Masks {
    const device shading_light_mask* held;
    uint count;
    bool endless = true;

    auto finest(const float3 point, const float3 covered, const float3 offset, const float least) const -> float {
        return fold(Steps<shading_light_most_masks>(count), least, [&](const uint index, const float most) {
            const Crossing crossing = crossed(held[index], point, covered, offset);
            return crossing.between ? metal::max(most, crossing.texel * crossing.texel) : most;
        });
    }

    MEANING("Light they let through from a place on the lamp to a point. One of the two can run on both ways, the point before a lamp that stands, or the place on the lamp before a point that "
            "does") auto
    passed(const float3 point, const float3 covered, const float3 offset, const float3 half_run = float3(0.0F), const float3 half_sweep = float3(0.0F)) const -> float3 {
        const auto through = [&](const uint index, const float3 kept) {
            const shading_light_mask mask = held[index];
            const Crossing crossing = crossed(mask, point, covered, offset);
            const auto blocked = [&] {
                const float3 turning = half_sweep - (endless ? float3(0.0F) : half_run);
                const auto place = [&](const float side) {
                    const float3 middle = float3(mask.center) - point - side * half_run;
                    const float3 ray = offset + side * turning;
                    return float2(0.5F, -0.5F) * ((safe_div(metal::dot(middle, crossing.axis), metal::dot(ray, crossing.axis), -1.0F) * ray - middle) * crossing.dual) + 0.5F;
                };
                const float2 travel = metal::any(half_run != 0.0F || half_sweep != 0.0F) ? place(1.0F) - place(-1.0F) : float2(0.0F);
                const auto pictured = [&] {
                    constexpr metal::sampler around(metal::filter::linear, metal::mip_filter::linear, metal::address::repeat, metal::max_anisotropy(16));
                    const float2 size = float2(texture_extent(mask.picture));
                    const float texel = metal::max(crossing.texel, 1.0F);
                    const float2 pixels = travel * size;
                    const float span = metal::length(pixels);
                    const float2 heading = span > 0.0F ? pixels / span : float2(1.0F, 0.0F);
                    const metal::gradient2d steps((span + texel) * heading / size, texel * float2(-heading.y, heading.x) / size);
                    return (mask.repeats != 0U ? mask.picture.sample(around, crossing.place, steps) : mask.picture.sample(anisotropic_clamped, crossing.place, steps)).rgb;
                };
                const auto carded = [&] {
                    const float2 width = metal::max(metal::abs(travel) + crossing.width, FLT_EPSILON);
                    const float2 covering = metal::saturate((metal::min(crossing.place + 0.5F * width, 1.0F) - metal::max(crossing.place - 0.5F * width, 0.0F)) / width);
                    return float3(1.0F - covering.x * covering.y);
                };
                return kept * (metal::is_null_texture(mask.picture) ? carded() : pictured());
            };
            return crossing.between ? blocked() : kept;
        };
        return fold(Steps<shading_light_most_masks>(count), float3(1.0F), through);
    }

private:
    struct Crossing {
        float3 axis;
        metal::float2x3 dual;
        float2 place;
        float2 width;
        float texel;
        bool between;
    };

    auto crossed(const shading_light_mask mask, const float3 point, const float3 covered, const float3 offset) const -> Crossing {
        const float3 across(mask.across);
        const float3 up(mask.up);
        const float3 middle = float3(mask.center) - point;
        const float3 axis = metal::cross(across, up);
        const float aligned = metal::dot(offset, axis);
        const float reach = safe_div(metal::dot(middle, axis), aligned, -1.0F);
        const metal::float2x3 dual = metal::float2x3(metal::cross(up, axis), metal::cross(axis, across)) * safe_div(1.0F, metal::length_squared(axis));
        const float share = 0.25F * reach * reach * metal::abs(safe_div(metal::dot(covered, offset), aligned));
        const float narrowing = metal::length(up) / metal::length(across);
        const float2 width = metal::sqrt(share * float2(narrowing, 1.0F / narrowing));
        const float2 texels = width * (metal::is_null_texture(mask.picture) ? float2(8.0F) : float2(texture_extent(mask.picture)));
        const float error = FLT_EPSILON * metal::dot(metal::abs(axis), metal::abs(offset) + metal::abs(middle));
        const bool between = reach > 0.0F && (endless || (reach < 1.0F && metal::abs(metal::dot(offset - middle, axis)) > error));
        return {axis, dual, float2(0.5F, -0.5F) * ((reach * offset - middle) * dual) + 0.5F, width, metal::max(texels.x, texels.y), between};
    }
};

template <typename Room>
struct Masked_room {
    Room room;
    Masks masks;
    float3 point;

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const auto looked = [&] {
            constexpr uint looks = 16U;
            const auto to_cosine = lobe.to_cosine();
            return fold(Steps<looks>(), float3(0.0F), [&](const uint index, const float3 sum) {
                const float3 toward = safe_normalize(lobe.from_cosine(fibonacci_point(index, looks, float2(0.5F)).hemisphere()));
                const float covered = 1.0F / (float(looks) * metal::max(lobe.density(to_cosine * toward), FLT_EPSILON));
                return sum + masks.passed(point, covered * toward, toward) * room.radiance(toward, covered) / float(looks);
            });
        };
        return masks.count > 0U ? looked() : room.arriving(lobe);
    }
};

template <typename Room>
Masked_room(Room, Masks, float3) -> Masked_room<Room>;

struct Light {
    shading_light held;

    auto distant() const -> bool { return held.shape == shading_light_shape_distant; }

    auto flat() const -> bool { return held.shape == shading_light_shape_rectangle || held.shape == shading_light_shape_ellipse; }

    auto round() const -> bool { return held.shape != shading_light_shape_rectangle && held.shape != shading_light_shape_tube; }

    auto seen_from(const float3 point) const -> Face {
        const float3 across(held.across);
        const float3 up(held.up);
        const float3 offset = distant() ? safe_normalize(float3(held.center)) : float3(held.center) - point;
        const auto silhouette = [&] {
            const bool tube = held.shape == shading_light_shape_tube;
            const float3 axis = tube ? safe_normalize(across) : float3(0.0F);
            const float3 reach = offset - metal::dot(offset, axis) * axis;
            const float radius = distant() ? metal::sin(held.angular_radius) : metal::length(tube ? up : across);
            const float share = metal::min(safe_div(radius * radius, metal::length_squared(reach), 1.0F), 1.0F);
            const metal::float3x3 frame = basis(-reach, across) * (radius * metal::sqrt(1.0F - share));
            return Face{offset - share * reach, tube ? across : frame[0], frame[1]};
        };
        return flat() ? Face{offset, across, up} : silhouette();
    }

    // --- [SAMPLING]

    auto sample(const float3 point, const float2 random) const -> Light_sample { return shone(point, seen_from(point), spot(random)); }

    auto sample(const float3 point, const float2 random, const float3 middle, const float3 half_run) const -> Light_sample {
        const Face face = seen_from(middle);
        const Light_sample open = shone(point, distant() ? face : seen_from(point), spot(random), false);
        const float3 through = open.density > 0.0F ? masks().passed(middle, area(face), face.middle, half_run) : float3(1.0F);
        return with<&Light_sample::radiance, &Light_sample::passed>(open, open.radiance * through, open.passed * through);
    }

    auto found(const float3 point, const float3 direction) const -> Light_sample {
        const Face face = seen_from(point);
        const float distance = face.reach(direction);
        const float2 at = face.placed(distance * direction);
        return distance > 0.0F && covers(at) ? shone(point, face, at) : Light_sample::absent(direction);
    }

    // --- [INTEGRATION]

    template <typename Response>
    auto received(const float3 point, const Mirror_lobe lobe, const Response& response) const -> Lit {
        const Face face = seen_from(point);
        const metal::float3x3 to_cosine = lobe.to_cosine();
        const Sight sight = sighted(face, lobe, to_cosine);
        const auto shining = [&]() -> Lit {
            struct Gathered {
                float3 answered;
                float3 passed;
                float whole;
            };

            constexpr float outside = 0x1p-20F;
            const Part part = part_seen(face, lobe.index != 1.0F ? lobe.leaving().to_cosine() : to_cosine, sight.heading);
            const float3 normal = face.normal();
            const float3 whole = 4.0F * part.area() * normal;
            const float3 center = face.at(part.mean);
            const float texels = pictured();
            const float finest = masks().finest(point, whole, center, part.area() * metal::max(texels, graded() ? graded_points : 0.0F));
            const Steps<most_points> points(metal::max(finest, response.fewest));
            const float share = 1.0F / float(points.count);
            const float level = 0.5F * metal::log2(metal::max(share * part.area() * texels, 1.0F));
            const float middle = metal::length(center);
            const float breadth = metal::sqrt((round() ? 0.25F : 1.0F / 3.0F) * share * part.area() * metal::length(normal)) / lobe.index;
            const Gathered sum = fold(points, Gathered{float3(0.0F), float3(0.0F), 0.0F}, [&](const uint index, const Gathered before) {
                const float2 at = part.spot(index, points.count);
                const float3 offset = face.at(at);
                const float distance = metal::length(offset);
                const float3 toward = offset / distance;
                const float3 within = lobe.inward(toward);
                const float nearness = middle / distance;
                const float weight = nearness * nearness * nearness * (covers(at) ? 1.0F : outside);
                const Incidence met{.outside = toward, .inside = within, .radius = breadth / distance, .density = lobe.density(to_cosine * within)};
                const float3 passed = patterned(face, at, edge_trilinear, metal::level(level)) * masks().passed(point, share * whole, offset);
                return Gathered{before.answered + weight * response.value(met) * passed, before.passed + weight * met.density * passed, before.whole + weight * met.density};
            });
            const float scale = safe_div(sight.share, sum.whole);
            return {scale * sum.answered, scale * sum.passed};
        };
        return sight.share > 0.0F ? shining() : Lit{};
    }

    MEANING("Light a response around an axis gives back of the whole face. Runs lie square to the way the sine toward that axis changes fastest, as many side by side as its spread needs") template <
        typename Response>
    auto gathered(const float3 point, const Response& response) const -> Lit {
        const Face face = seen_from(point);
        const float3 whole = area(face);
        const float facing = -metal::dot(whole, face.middle);
        const auto shining = [&] {
            constexpr float most_strips = 8.0F;
            const float distance = metal::length(face.middle);
            const float longest = 2.0F * metal::max(metal::length(face.across), metal::length(face.up)) / distance;
            const float finest = masks().finest(point, whole, face.middle, metal::max(pictured(), graded() ? graded_points : 0.0F));
            const float wanted = metal::max(finest, metal::max(facing / (distance * distance * distance) * response.fineness, longest * metal::sqrt(response.fineness)));
            const uint most = uint(metal::clamp(metal::ceil(wanted), 1.0F, float(most_points)));
            const float3 leaning = (response.axis - metal::dot(response.axis, face.middle) / (distance * distance) * face.middle) / distance;
            const float2 rise(metal::dot(leaning, face.across), metal::dot(leaning, face.up));
            const uint strips = metal::min(uint(metal::clamp(metal::ceil(2.0F * (metal::abs(rise.x) + metal::abs(rise.y)) / response.spread), 1.0F, most_strips)), most);
            const uint pieces = most / strips;
            const float span = 1.0F / float(pieces);
            const float share = span / float(strips);
            const auto stepped = [&](const uint index, const Lit sum) {
                const Strip own = strip(rise, index % strips, strips);
                const float2 middle = metal::mix(own.from, own.to, (float(index / strips) + 0.5F) * span);
                const float2 step = span * (own.to - own.from);
                const float3 offset = face.at(middle);
                const float3 half_run = 0.5F * face.along(step);
                const float slimness = metal::min(safe_div(share * metal::length(whole), 4.0F * metal::length_squared(half_run), 1.0F), 1.0F);
                const float3 from = offset - half_run;
                const float3 to = offset + half_run;
                const float2 ways(metal::length(from), metal::length(to));
                const float both = ways.x * ways.y;
                const float alike = metal::dot(from, to);
                const float closing = alike < 0.0F ? metal::length_squared(metal::cross(from, to)) / (both - alike) : both + alike;
                const float seen = share * facing * (ways.x + ways.y) / (both * closing);
                const float3 passed = seen * patterned(face, middle, anisotropic_clamped, metal::gradient2d(picture_scale * step, picture_scale * own.step))
                                      * masks().passed(point, share * slimness * whole, offset, float3(0.0F), half_run);
                const float length = metal::length(offset);
                const float3 toward = offset / length;
                const float across = metal::dot(response.axis - metal::dot(response.axis, toward) * toward, face.along(own.step)) / length;
                const Directions_run run{from / ways.x, toward, to / ways.y, across};
                return Lit{sum.answered + passed * response.value(run), sum.passed + passed};
            };
            return fold(Steps<most_points>(strips * pieces), Lit{}, stepped);
        };
        return facing > 0.0F ? shining() : Lit{};
    }

    auto irradiance(const float3 point, const float3 normal) const -> float3 { return M_PI_F * float3(held.radiance) * received(point, Mirror_lobe::lambertian(normal), cosine_response()).passed; }

private:
    static constexpr constant uint most_corners = 24U;
    static constexpr constant uint most_points = 16U;
    static constexpr constant float graded_points = 12.0F;
    static constexpr constant float2 picture_scale = float2(0.5F, -0.5F);

    struct Part {
        float2 mean;
        float2 middle;
        float2 half_extent;

        auto area() const -> float { return half_extent.x * half_extent.y; }

        auto spot(const uint index, const uint count) const -> float2 { return count > 1U ? middle + half_extent * (2.0F * fibonacci_point(index, count, float2(0.5F)).square.yx - 1.0F) : mean; }
    };

    struct Sight {
        float share;
        float3 heading;
    };

    struct Strip {
        float2 from;
        float2 to;
        float2 step MEANING("Way across it to the next");
    };

    MEANING("One of a count of strips of equal area that lie side by side the way a number rises over the face") auto strip(const float2 rise, const uint index, const uint count) const -> Strip {
        const float level = (2.0F * float(index) + 1.0F) / float(count) - 1.0F;
        const auto of_disc = [&] {
            constexpr uint rounds = 3U;
            const float2 heading = metal::any(rise != 0.0F) ? metal::normalize(rise) : float2(1.0F, 0.0F);
            const float start = metal::copysign(M_PI_2_F - 0.5F * metal::powr(6.0F * M_PI_F * (1.0F - metal::abs(level)), 1.0F / 3.0F), level);
            const float turn = fold(
                Steps<rounds>(), start, [&](const uint, const float angle) { return angle - (2.0F * angle + metal::sin(2.0F * angle) - M_PI_F * level) / (2.0F + 2.0F * metal::cos(2.0F * angle)); });
            const float2 middle = metal::sin(turn) * heading;
            const float2 half_chord = metal::cos(turn) * float2(-heading.y, heading.x);
            return Strip{middle - half_chord, middle + half_chord, M_PI_2_F / (metal::cos(turn) * float(count)) * heading};
        };
        const auto of_rectangle = [&] {
            const bool steep = metal::abs(rise.y) > metal::abs(rise.x);
            const float slant = steep ? safe_div(rise.x, rise.y) : safe_div(rise.y, rise.x);
            const float lean = metal::abs(slant);
            const float beyond = 1.0F + lean - metal::sqrt(4.0F * lean * (1.0F - metal::abs(level)));
            const float place = metal::abs(level) <= 1.0F - lean ? level : metal::copysign(beyond, level);
            const float chord = metal::min(1.0F, safe_div(1.0F + lean - metal::abs(place), 2.0F * lean, 1.0F));
            const float ahead = metal::copysign(place, slant * place);
            const float2 ends(metal::max(-1.0F, safe_div(ahead - 1.0F, lean, -1.0F)), metal::min(1.0F, safe_div(ahead + 1.0F, lean, 1.0F)));
            const auto laid = [&](const float along, const float over) { return steep ? float2(over, along) : float2(along, over); };
            return Strip{laid(place - slant * ends.x, ends.x), laid(place - slant * ends.y, ends.y), laid(2.0F / (chord * float(count)), 0.0F)};
        };
        return round() ? of_disc() : of_rectangle();
    }

    auto covers(const float2 at) const -> bool { return round() ? metal::length_squared(at) <= 1.0F : metal::all(metal::abs(at) <= 1.0F); }

    auto masks() const -> Masks { return {held.masks, held.mask_count, distant()}; }

    auto graded() const -> bool { return held.edge != 0.0F || held.fade != 0.0F; }

    auto pictured() const -> float { return metal::is_null_texture(held.picture) ? 0.0F : float(held.picture.get_width()) * float(held.picture.get_height()); }

    auto emitted(const Face face, const float2 at) const -> float3 {
        const auto toned = [&] {
            const float2 squared = at * at;
            const float2 light = metal::fma(float2(held.edge), round() ? float2(squared.x + squared.y, 0.5F) : float2(squared.x + squared.y - squared.x * squared.y, 5.0F / 9.0F), float2(1.0F));
            return light.x / light.y * metal::fma(held.fade, at.x, 1.0F);
        };
        const auto aimed = [&] {
            const float3 toward = -safe_normalize(face.at(at));
            const float cosine = metal::max(metal::dot(safe_normalize(face.normal()), toward), 0.0F);
            const auto measured = [&] {
                constexpr metal::sampler around(metal::filter::linear, metal::s_address::clamp_to_edge, metal::t_address::repeat);
                const float turn = metal::precise::atan2(metal::dot(toward, safe_normalize(face.up)), metal::dot(toward, safe_normalize(face.across))) / math_tau;
                return held.profile.sample(around, float2(metal::acos(metal::min(cosine, 1.0F)) * M_1_PI_F, turn), metal::level(0.0F)).rgb;
            };
            const auto coned = [&] {
                const float rim = metal::cos(0.5F * held.beam);
                return metal::smoothstep(rim, metal::mix(rim, 1.0F, metal::max(held.blend, 1.0e-4F)), cosine);
            };
            const float kept = (held.focus > 0.0F ? metal::powr(cosine, held.focus) : 1.0F) * (held.beam > 0.0F && flat() ? coned() : 1.0F);
            return kept * (metal::is_null_texture(held.profile) ? float3(1.0F) : measured());
        };
        return (graded() ? toned() : 1.0F) * (held.focus > 0.0F || (held.beam > 0.0F && flat()) || !metal::is_null_texture(held.profile) ? aimed() : float3(1.0F));
    }

    template <typename Lod>
    auto patterned(const Face face, const float2 at, const metal::sampler by, const Lod lod) const -> float3 {
        const auto shown = [&] { return held.picture.sample(by, picture_scale * at + 0.5F, lod).rgb; };
        return emitted(face, at) * (!metal::is_null_texture(held.picture) ? shown() : float3(1.0F));
    }

    auto area(const Face face) const -> float3 { return (round() ? M_PI_F : 4.0F) * face.normal(); }

    auto spot(const float2 random) const -> float2 { return round() ? Sample_point{random.yx}.disc() : 2.0F * random - 1.0F; }

    auto shone(const float3 point, const Face face, const float2 at, const bool masked = true) const -> Light_sample {
        const float3 whole = area(face);
        const float3 offset = face.at(at);
        const float squared = metal::length_squared(offset);
        const float distance = metal::sqrt(squared);
        const float facing = -metal::dot(whole, offset);
        const auto lit = [&] {
            const float3 passed = patterned(face, at, edge_trilinear, metal::level(0.0F)) * (masked ? masks().passed(point, float3(0.0F), offset) : float3(1.0F));
            return Light_sample{offset / distance, float3(held.radiance) * passed, distant() ? INFINITY : distance, squared * distance / facing, passed};
        };
        return facing > 0.0F ? lit() : Light_sample::absent(safe_normalize(offset));
    }

    auto sighted(const Face face, const Mirror_lobe& lobe, const metal::float3x3 to_cosine) const -> Sight {
        struct Outline {
            float3 flux;
            float3 leaving;
            float3 entering;
            float3 from;
        };

        constexpr float fewest = 6.0F;
        const bool bends = lobe.index != 1.0F;
        const float breadth = metal::max(metal::length(face.across), metal::length(face.up)) / metal::length(face.middle);
        const auto corners = round() ? Steps<most_corners>(fewest + 2.0F * breadth / metal::max(lobe.slope(), Mirror_lobe::narrowest)) : Steps<most_corners>(bends ? 8U : 4U);
        const float turn = math_tau / float(corners.count);
        const float first = round() || !bends ? 0.5F : 0.0F;
        const auto corner = [&](const uint index) {
            const float2 at = bearing((float(index) + first) * turn);
            return to_cosine * lobe.inward(face.at(round() ? metal::sqrt(turn / metal::sin(turn)) * at : at / metal::max(metal::abs(at.x), metal::abs(at.y))));
        };
        const auto edge = [&](const float3 from, const float3 to) {
            const float3 swept = metal::cross(from, to);
            const float sine = metal::length(swept);
            return sine > 0.0F ? swept * (metal::precise::atan2(sine, metal::dot(from, to)) / sine) : float3(0.0F);
        };
        const float3 start = corner(0U);
        const Outline outline = fold(corners, Outline{float3(0.0F), float3(0.0F), float3(0.0F), start}, [&](const uint index, const Outline sum) {
            const float3 to = index + 1U < corners.count ? corner(index + 1U) : start;
            const float3 crossing = metal::mix(sum.from, to, metal::saturate(safe_div(sum.from.z, sum.from.z - to.z)));
            const bool2 above = float2(sum.from.z, to.z) > 0.0F;
            return Outline{
                sum.flux + (metal::any(above) ? edge(above.x ? sum.from : crossing, above.y ? to : crossing) : float3(0.0F)),
                above.x && !above.y ? crossing : sum.leaving,
                !above.x && above.y ? crossing : sum.entering,
                to
            };
        });
        const float3 flux = (outline.flux + edge(outline.leaving, outline.entering)) / -math_tau;
        return {metal::saturate(flux.z), lobe.emerging(lobe.from_cosine(flux))};
    }

    auto part_seen(const Face face, const metal::float3x3 to_cosine, const float3 heading) const -> Part {
        const float widths = held.mask_count > 0U || pictured() > 0.0F || graded() ? 2.0F : 1.5F;
        const float2 met = face.placed(face.reach(heading) * heading);
        const float2 mean = round() ? met / metal::max(metal::length(met), 1.0F) : metal::clamp(met, -1.0F, 1.0F);
        const float3 across = to_cosine * face.across;
        const float3 up = to_cosine * face.up;
        const float2 reach =
            safe_div(widths * metal::length(to_cosine * face.at(mean)) * float2(metal::length(up), metal::length(across)), float2(metal::length(metal::cross(across, up))), float2(INFINITY));
        const float2 least = metal::max(mean - reach, -1.0F);
        const float2 most = metal::min(mean + reach, 1.0F);
        return {mean, 0.5F * (least + most), 0.5F * (most - least)};
    }
};

template <uint Most = shading_most_lamps, typename Records = constant shading_light*>
struct Lamps {
    struct Choice {
        Light_sample light;
        float strength;
        uint lamp;
    };

    Records held;
    uint count;
    const thread float* transmission = nullptr;

    // --- [PROBABILITIES]

    auto strength(const uint lamp, const float3 point) const -> float {
        const Light light{held[lamp]};
        const float3 across(light.held.across);
        const float3 up(light.held.up);
        const float3 offset = float3(light.held.center) - float(!light.distant()) * point;
        const float width = metal::length(across);
        const float size = light.distant() ? light.held.angular_radius * light.held.angular_radius : width * (light.held.shape == shading_light_shape_tube ? metal::length(up) : width);
        const float seen = light.flat() ? metal::max(-metal::dot(metal::cross(across, up), safe_normalize(offset)), 0.0F) : size;
        return luminance(float3(light.held.radiance)) * safe_div(seen, light.distant() ? 1.0F : metal::max(metal::length_squared(offset), size));
    }

    // --- [SAMPLING]

    auto sample(const float3 point, const float3 random) const -> Choice {
        struct Reservoir {
            float total;
            float held;
            float draw;
            uint lamp;
        };

        const Reservoir chosen = fold(Steps<Most>(count), Reservoir{0.0F, 0.0F, random.z, 0U}, [&](const uint lamp, const Reservoir kept) {
            const float weight = strength(lamp, point);
            const float total = kept.total + weight;
            const float reached = kept.draw * total;
            return reached < weight ? Reservoir{total, weight, reached / weight, lamp} : Reservoir{total, kept.held, safe_div(reached - weight, kept.total, kept.draw), kept.lamp};
        });
        const auto drawn = [&] { return Light{held[chosen.lamp]}.sample(point, random.xy); };
        const Light_sample found = chosen.held > 0.0F ? drawn() : Light_sample::absent(float3(0.0F));
        return {with<&Light_sample::density>(found, found.density * safe_div(chosen.held, chosen.total)), chosen.total, chosen.lamp};
    }

    template <typename Transmission>
    auto balanced(const float3 point, const float3 direction, const float2 interval, const float density, const float whole, const bool viewed, const Transmission& carried) const -> float3 {
        return fold(Steps<Most>(count), float3(0.0F), [&](const uint lamp, const float3 sum) {
            const Light source{held[lamp]};
            const Light_sample light = !viewed || source.distant() ? source.found(point, direction) : Light_sample::absent(direction);
            const auto weighed = [&] {
                const float weight = whole > 0.0F ? safe_div(density, density + light.density * strength(lamp, point) / whole) : 1.0F;
                return weight * lamp_seen(lamp).lit(light.passed * carried(light.distance - interval.x), float4(0.0F));
            };
            return light.density > 0.0F && light.distance > interval.x && light.distance <= interval.y ? sum + weighed() : sum;
        });
    }

    // --- [INTEGRATION]

    template <typename Response>
    [[gnu::noinline]] auto received(const float3 point, const Mirror_lobe& lobe, const Response& response, const shading_fluorescence body = {}) const -> Received {
        return summed(response.metamerism, body, [&](const Light light) { return light.received(point, lobe, response); });
    }

    template <typename Response>
    auto gathered(const float3 point, const Response& response) const -> float3 {
        return summed(response.metamerism, shading_fluorescence{}, [&](const Light light) { return light.gathered(point, response); }).radiance;
    }

    auto irradiance(const float3 point, const float3 normal) const -> float3 { return M_PI_F * received(point, Mirror_lobe::lambertian(normal), cosine_response()).radiance; }

    // --- [SPECTRA]

    [[gnu::always_inline]] static auto source_after(constant shading_light* const lamps, const uint place) -> shading_lamp_source {
        return reinterpret_cast<constant shading_lamp_source*>(lamps)[place - 1U];
    }

    [[gnu::always_inline]] static auto source_after(const shading_light* const lamps, const uint place) -> shading_lamp_source {
        return reinterpret_cast<const shading_lamp_source*>(lamps)[place - 1U];
    }

    [[gnu::always_inline]] auto lamp_seen(const uint lamp) const -> Seen_lamp {
        const shading_light light = held[lamp];
        return {float3(light.radiance), light.emitter > 0U ? source_after(held + count, light.emitter) : shading_lamp_source{}};
    }

private:
    template <typename Integral>
    auto summed(const float4 metamerism, const shading_fluorescence body, const Integral& integral) const -> Received {
        return fold(Steps<Most>(count), Received{}, [&](const uint lamp, const Received sum) {
            const Lit lit = integral(Light{held[lamp]});
            const auto shining = [&] {
                const Seen_lamp seen = lamp_seen(lamp);
                const float share = transmission != nullptr ? transmission[lamp] : 1.0F;
                return Received{sum.radiance + share * seen.lit(lit.answered, metamerism), sum.glow + share * seen.fluoresced(body, lit.passed)};
            };
            return metal::any(lit.passed > 0.0F) ? shining() : sum;
        });
    }
};

// --- [SURROUNDINGS]

template <typename Room, typename Lights>
struct Surroundings {
    Room room;
    Lights lamps;
    float3 point;

    auto arriving(const Mirror_lobe shown) const -> float3 {
        return shown.reflected([&](const Mirror_lobe look) { return room.arriving(look); });
    }

    template <typename Response>
    auto gathered(const Response& response) const -> float3 {
        return lamps.gathered(point, response);
    }

    template <typename Response>
    auto received(const Mirror_lobe& lobe, const Response& response, const shading_fluorescence body = {}) const -> Received {
        const Mirror_lobe shown = lobe.leaving();
        const auto around = [&] {
            const float3 mirrored = arriving(shown);
            const float weight = response.flashing(lobe.axis, lobe.slope());
            return weight == 1.0F ? mirrored : mirrored + (weight - 1.0F) * metal::fdim(mirrored, room.arriving(Mirror_lobe::lambertian(shown.axis)));
        };
        const bool glows = body.yield > 0.0F;
        const float3 surrounded = glows || metal::any(response.color != 0.0F) ? around() : float3(0.0F);
        const Received lit = lamps.received(point, lobe, response, body);
        return {response.color * surrounded + lit.radiance, (glows ? shading_lamp{}.fluoresced(body, surrounded) : float3(0.0F)) + lit.glow};
    }
};

template <typename Room, typename Lights>
Surroundings(Room, Lights, float3) -> Surroundings<Room, Lights>;

// --- [OCCLUSION]

struct Foreground {
    Mirror_lobe lobe;
    float3 transmittance = float3(1.0F);
    float3 radiance = float3(0.0F);
};

template <typename Around, typename Front>
struct Occluded_surroundings {
    Around around;
    Front front;

    auto arriving(const Mirror_lobe lobe) const -> float3 {
        const Foreground seen = front(lobe);
        return seen.radiance + contribution(seen.transmittance, [&] { return around.arriving(seen.lobe); });
    }

    template <typename Response>
    auto received(const Mirror_lobe& lobe, const Response& response, const shading_fluorescence body = {}) const -> Received {
        const Foreground seen = front(lobe);
        const auto passed = [&](const Incidence at) { return seen.transmittance * response.value(at); };
        const Light_response passing{seen.transmittance * response.color, passed, response.metamerism, response.fewest, response.flashing};
        const Received beyond = metal::any(seen.transmittance > 0.0F) ? around.received(seen.lobe, passing, body) : Received{};
        const float3 excited = body.yield > 0.0F ? shading_lamp{}.fluoresced(body, seen.radiance) + seen.transmittance.b * beyond.glow : float3(0.0F);
        return {response.color * seen.radiance + beyond.radiance, excited};
    }
};

template <typename Around, typename Front>
Occluded_surroundings(Around, Front) -> Occluded_surroundings<Around, Front>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OCTAHEDRAL_MAP]

static inline auto octahedral_position(const float3 direction) -> float2 {
    const float3 size = metal::abs(direction);
    const float radius = metal::length(direction.xy) / metal::sqrt(1.0F + size.z);
    const float eighth = metal::atan(safe_div(metal::min(size.x, size.y), metal::max(size.x, size.y))) * (2.0F * M_1_PI_F);
    const float turn = (size.x < size.y ? 1.0F - eighth : eighth) * radius;
    const float2 above(radius - turn, turn);
    return 0.5F * metal::copysign(direction.z < 0.0F ? 1.0F - above.yx : above, direction.xy) + 0.5F;
}

static inline auto octahedral_direction(const float2 position) -> float3 {
    const float2 centered = 2.0F * position - 1.0F;
    const float2 size = metal::abs(centered);
    const float fold = 1.0F - size.x - size.y;
    const float radius = 1.0F - metal::abs(fold);
    const float turn = 0.25F * (safe_div(size.y - size.x, radius) + 1.0F);
    const float squared = radius * radius;
    return float3(metal::copysign(bearing_pi(turn), centered) * radius * metal::sqrt(2.0F - squared), metal::copysign(1.0F - squared, fold));
}

static inline auto octahedral_wrapped(const float2 position) -> float2 {
    const auto mirrored = [](const float along, const float beside) {
        const float inside = metal::saturate(along);
        return along == inside ? float2(along, beside) : float2(2.0F * inside - along, 1.0F - beside);
    };
    const float2 across = mirrored(position.x, position.y);
    return mirrored(across.y, across.x).yx;
}

template <typename Radiance>
static inline auto integrate_environment_texel(const uint2 texel, const float2 size, const Radiance radiance) -> float4 {
    constexpr float center_weight = map_taps * map_taps / (map_reach * map_reach);
    return fold(Steps<4U * map_taps * map_taps>(), float4(0.0F), [&](const uint tap, const float4 sum) {
        const float2 offset = map_reach * ((float2(tap % (2U * map_taps), tap / (2U * map_taps)) + 0.5F) / float(map_taps) - 1.0F);
        const float2 beside = 1.0F - metal::abs(offset) / map_reach;
        const float3 light = metal::max(radiance(octahedral_wrapped((sample_position(texel) + offset) / size)), 0.0F);
        return sum + float4(float(metal::all(metal::abs(offset) < 0.5F)) * light, beside.x * beside.y * luminance(light) / (map_reach * map_reach));
    }) / center_weight;
}

// --- [ENVIRONMENT]

inline auto Environment::radiance(const float3 direction, const float solid_angle) const -> float3 {
    const float covered = solid_angle * isotropic_share * float(held.radiance.get_width()) * float(held.radiance.get_height());
    return float3(held.gain) * held.radiance.sample(edge_trilinear, octahedral_position(inward(direction)), metal::level(0.5F * metal::log2(metal::max(covered, 1.0F)))).rgb;
}

inline auto Environment::found(const float3, const float3 direction) const -> Light_sample { return shone(direction, octahedral_position(inward(direction))); }

inline auto Environment::sample(const float3, const float2 random) const -> Light_sample {
    struct Descent {
        int2 cell;
        float2 random;
    };

    const auto split = [](const float2 weight, const float draw) { return chosen(draw, safe_div(weight.x, weight.x + weight.y, 0.5F)); };
    const Steps<most_halvings> steps(held.radiance.get_num_mip_levels() - 1U);
    const Descent reached = fold(steps, Descent{int2(0), random}, [&](const uint step, const Descent at) {
        const uint level = steps.count - 1U - step;
        const auto [north_west, north_east] = held.radiance.block_read<2, 1>(2 * at.cell, int2(0), level);
        const auto [south_west, south_east] = held.radiance.block_read<2, 1>(2 * at.cell, int2(0, 1), level);
        const Choice across = split(float2(north_west.a + south_west.a, north_east.a + south_east.a), at.random.x);
        const Choice down = split(across.first ? float2(north_west.a, south_west.a) : float2(north_east.a, south_east.a), at.random.y);
        return Descent{2 * at.cell + int2(!across.first, !down.first), float2(across.rest, down.rest)};
    });
    const float2 at = (float2(reached.cell) + reached.random) / float2(texture_extent(held.radiance));
    return shone(outward(octahedral_direction(at)), at);
}

inline auto Environment::filtered(const float3 direction, const uint level) const -> float3 {
    const float rim = float(held.filtered.get_width(level) - 1U);
    return float3(held.gain) * held.filtered.sample(edge_trilinear, (octahedral_position(inward(direction)) * rim + 0.5F) / (rim + 1.0F), metal::level(float(level))).rgb;
}

// --- [OCCLUSION]

template <typename Around, typename Front>
static inline auto sheltered_by(const Around& around, const Front& front) {
    return Occluded_surroundings{around, front};
}

template <typename Room, typename Lights, typename Front>
static inline auto sheltered_by(const Surroundings<Room, Lights>& around, const Front& front) {
    return Surroundings{Occluded_surroundings{around.room, front}, around.lamps, around.point};
}

template <typename Around, typename Beneath>
[[gnu::always_inline]] static inline auto backed(const Around& around, const float3 outward, const Beneath& beneath) {
    return Occluded_surroundings{around, [=](const Mirror_lobe lobe) -> Foreground {
                                     const Mirror_lobe shown = lobe.leaving();
                                     return metal::dot(shown.axis, outward) < 0.0F ? Foreground{lobe, float3(0.0F), beneath(shown)} : Foreground{lobe};
                                 }};
}

}

#endif
