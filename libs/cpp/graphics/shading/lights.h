#pragma once

#include "parameter.h"
#include "primitives.h"
#ifdef __METAL_VERSION__
#include "color.h"
#include "geometry.h"
#include "microfacet.h"
#include "sampling.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

#ifdef __METAL_VERSION__
typedef metal::texture2d<float, metal::access::sample> metal_filtered_texture;
#else
typedef struct metal_filtered_texture {
    uint64_t handle;
} metal_filtered_texture;
#endif

typedef enum metal_light_shape : uint32_t {
    metal_light_shape_rectangle,
    metal_light_shape_ellipse,
    metal_light_shape_sphere,
    metal_light_shape_tube,
    metal_light_shape_distant
} metal_light_shape;

typedef struct metal_light {
    metal_filtered_texture picture MEANING("Emission across the face of a rectangle, an ellipse or a tube, which multiplies its radiance");
    metal_light_shape shape;
    float focus PARAMETER(parameter_unit_one, 0.0F, 1024.0F, "Power of the cosine off the axis of a face. 0 shines evenly, as a softbox does") USUAL(0.0F, 16.0F);
    packed_float3 center MEANING("Position in meters. Direction toward a distant light");
    float angular_radius PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Half the angle a distant light covers. 0.00465 for the sun") USUAL(0.0F, 0.1F);
    packed_float3 across MEANING("Half the width of a face in meters, half the length of a tube, or the radius of a sphere");
    float reserved;
    packed_float3 up MEANING("Half the height of a face in meters, or the radius of a tube. A face shines along across × up");
    float reserved_up;
    packed_float3 radiance MEANING("Light each point of the source sends into each direction, in W/(m² sr)");
    float reserved_radiance;
} metal_light;

typedef struct metal_environment {
    metal_filtered_texture radiance MEANING("Equal-area octahedral map with every level, the weight each texel is sampled by in alpha");
    metal_filtered_texture filtered MEANING("The same map seen by rougher mirrors on each level, and by a diffuse surface on the last");
    metal_packed_quaternion turn MEANING("Rotation from the scene to the map");
    packed_float3 gain PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Factor on the radiance of the map") USUAL(0.0F, 4.0F);
    uint32_t reserved;
} metal_environment;

typedef struct metal_studio {
    packed_float3 sky MEANING("Radiance from above, in W/(m² sr)");
    float ground PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky that comes from below");
    packed_float3 horizon MEANING("Radiance of a glow along the horizon");
    float horizon_height PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Sine of the angle the glow stands above level");
    packed_float3 softbox MEANING("Radiance of an upright strip of light");
    float softbox_side PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of its direction the strip stands to the right");
    float horizon_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Sine over which the glow falls to a third") USUAL(0.02F, 0.5F);
    float softbox_width PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of direction over which the strip falls to a third") USUAL(0.02F, 0.5F);
} metal_studio;

static_assert(sizeof(metal_studio) == 56U && alignof(metal_studio) == 4U);
static_assert(sizeof(metal_filtered_texture) == 8U && alignof(metal_filtered_texture) == 8U);
static_assert(sizeof(metal_light) == 80U && alignof(metal_light) == 8U);
static_assert(__builtin_offsetof(metal_light, center) == 16U && __builtin_offsetof(metal_light, radiance) == 64U);
static_assert(sizeof(metal_environment) == 48U && __builtin_offsetof(metal_environment, gain) == 32U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__
namespace shading {

struct Emission {
    float3 direction;
    float distance;
    float3 radiance;
    float density;

    static auto absent(const float3 direction) -> Emission { return {direction, INFINITY, float3(0.0F), 0.0F}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OCTAHEDRAL_MAP]

static inline auto octahedral_position(const float3 direction) -> float2 {
    const float3 size = metal::abs(direction);
    const float radius = metal::sqrt(metal::max(1.0F - size.z, 0.0F));
    const float least = metal::min(size.x, size.y);
    const float most = metal::max(size.x, size.y);
    const float eighth = metal::atan(safe_div(least, most)) * (2.0F * M_1_PI_F);
    const float turn = (size.x < size.y ? 1.0F - eighth : eighth) * radius;
    const float2 above(radius - turn, turn);
    const float2 folded = direction.z < 0.0F ? 1.0F - above.yx : above;
    return 0.5F * metal::copysign(folded, direction.xy) + 0.5F;
}

static inline auto octahedral_direction(const float2 position) -> float3 {
    const float2 centered = 2.0F * position - 1.0F;
    const float2 size = metal::abs(centered);
    const float fold = 1.0F - size.x - size.y;
    const float radius = 1.0F - metal::abs(fold);
    const float turn = 0.25F * (safe_div(size.y - size.x, radius) + 1.0F);
    const float2 heading(metal::cospi(turn), metal::sinpi(turn));
    const float squared = radius * radius;
    return float3(metal::copysign(heading, centered) * radius * metal::sqrt(2.0F - squared), metal::copysign(1.0F - squared, fold));
}

static inline auto octahedral_wrapped(const float2 position) -> float2 {
    const float2 across = position.x < 0.0F || position.x > 1.0F ? float2(2.0F * metal::saturate(position.x) - position.x, 1.0F - position.y) : position;
    return across.y < 0.0F || across.y > 1.0F ? float2(1.0F - across.x, 2.0F * metal::saturate(across.y) - across.y) : across;
}

static inline auto turned(const metal_packed_quaternion turn, const float3 vector) -> float3 {
    const float4 q(turn);
    return vector + 2.0F * metal::cross(q.xyz, metal::cross(q.xyz, vector) + q.w * vector);
}

// --- [ENVIRONMENT]

static inline auto studio_radiance(const metal_studio studio, const float3 direction, const float spread = 0.0F) -> float3 {
    const float2 rise = metal::smoothstep(float2(-0.75F, -0.45F), float2(0.75F, 0.3F), float2(direction.z));
    const float2 away = metal::abs(direction.zx - float2(studio.horizon_height, studio.softbox_side));
    const float2 glow = metal::exp(-away / (float2(studio.horizon_width, studio.softbox_width) + spread));
    return metal::mix(studio.ground, 1.0F, rise.x) * float3(studio.sky) + glow.x * float3(studio.horizon) + glow.y * rise.y * float3(studio.softbox);
}

struct Environment {
    metal_environment held;

    auto levels() const -> uint { return held.radiance.get_num_mip_levels(); }

    auto texels() const -> float { return float(held.radiance.get_width()) * float(held.radiance.get_height()); }

    auto inward(const float3 direction) const -> float3 { return turned(held.turn, direction); }

    auto outward(const float3 direction) const -> float3 { return turned(metal_packed_quaternion(float4(-held.turn.x, -held.turn.y, -held.turn.z, held.turn.w)), direction); }

    static auto looked_up(const metal_filtered_texture map, const float2 at, const float level) -> float4 {
        constexpr metal::sampler smooth(metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
        return map.sample(smooth, at, metal::level(level));
    }

    auto radiance(const float3 direction, const float solid_angle = 0.0F) const -> float3 {
        const float covered = solid_angle * texels() * isotropic_share;
        return float3(held.gain) * looked_up(held.radiance, octahedral_position(inward(direction)), 0.5F * metal::log2(metal::max(covered, 1.0F))).rgb;
    }

    auto reflected(const float3 direction, const float roughness) const -> float3 {
        const float rough = float(held.filtered.get_num_mip_levels() - 2U);
        return float3(held.gain) * looked_up(held.filtered, octahedral_position(inward(direction)), rough * metal::saturate(roughness)).rgb;
    }

    auto irradiance(const float3 normal) const -> float3 {
        return M_PI_F * float3(held.gain) * looked_up(held.filtered, octahedral_position(inward(normal)), float(held.filtered.get_num_mip_levels() - 1U)).rgb;
    }

    auto density(const float2 at) const -> float {
        const uint2 size = texture_extent(held.radiance);
        const float lit = held.radiance.read(metal::min(uint2(at * float2(size)), size - 1U)).a;
        return safe_div(lit, held.radiance.read(uint2(0U), levels() - 1U).a) * isotropic_share;
    }

    auto found(const float3 direction) const -> Emission { return {direction, INFINITY, radiance(direction), density(octahedral_position(inward(direction)))}; }

    auto sample(const float2 random) const -> Emission {
        struct Descent {
            uint2 cell;
            float2 random;
        };
        const auto split = [](const float2 share, const float draw) {
            const float first = safe_div(share.x, share.x + share.y, 0.5F);
            const bool second = draw >= first;
            return float2(second ? (draw - first) / (1.0F - first) : draw / first, float(second));
        };
        const uint coarsest = levels() - 1U;
        const Descent reached = fold(0U, coarsest, 1U, Descent{uint2(0U), random}, [&](const uint step, const Descent at) {
            const uint2 corner = 2U * at.cell;
            const auto lit = [&](const uint x, const uint y) { return held.radiance.read(corner + uint2(x, y), coarsest - 1U - step).a; };
            const float4 quarters(lit(0U, 0U), lit(1U, 0U), lit(0U, 1U), lit(1U, 1U));
            const float2 across = split(quarters.xy + quarters.zw, at.random.x);
            const float2 down = split(across.y > 0.0F ? quarters.yw : quarters.xz, at.random.y);
            return Descent{corner + uint2(float2(across.y, down.y)), float2(across.x, down.x)};
        });
        const float2 at = (float2(reached.cell) + metal::saturate(reached.random)) / float2(texture_extent(held.radiance));
        return found(outward(octahedral_direction(at)));
    }

    static constexpr constant float isotropic_share = 0.25F * M_1_PI_F;
};

// --- [LIGHTS]

struct Light {
    metal_light held;

    auto across() const -> float3 { return float3(held.across); }

    auto up() const -> float3 { return float3(held.up); }

    auto cap(const float3 offset) const -> float {
        const float half_sine = metal::sin(0.5F * held.angular_radius);
        const float sine = metal::min(metal::length_squared(across()) / metal::length_squared(offset), 1.0F);
        return held.shape == metal_light_shape_distant ? 2.0F * half_sine * half_sine : sine / (1.0F + metal::sqrt(1.0F - sine));
    }

    auto shone(const float cosine, const float2 at) const -> float3 {
        constexpr metal::sampler smooth(metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
        const float beam = held.focus > 0.0F ? metal::powr(cosine, held.focus) : 1.0F;
        return beam * float3(held.radiance) * (metal::is_null_texture(held.picture) ? float3(1.0F) : held.picture.sample(smooth, float2(0.5F, -0.5F) * at + 0.5F).rgb);
    }

    auto seen(const float3 offset, const float3 area, const float2 at) const -> Emission {
        const float squared = metal::length_squared(offset);
        const float distance = metal::sqrt(squared);
        const float facing = -metal::dot(area, offset);
        const float3 direction = offset / distance;
        return facing > 0.0F ? Emission{direction, distance, shone(facing / (distance * metal::length(area)), at), squared * distance / facing} : Emission::absent(direction);
    }

    auto covers(const float2 at) const -> bool { return held.shape == metal_light_shape_ellipse ? metal::length_squared(at) <= 1.0F : metal::all(metal::abs(at) <= 1.0F); }

    auto face() const -> float3 { return (held.shape == metal_light_shape_ellipse ? M_PI_F : 4.0F) * metal::cross(across(), up()); }

    auto spherical(const float3 offset, const float height, const float3 direction) const -> Emission {
        const float squared = metal::length_squared(across());
        const float along = metal::dot(offset, direction);
        const float outside = metal::length_squared(offset) - squared;
        const float distance = held.shape == metal_light_shape_distant ? INFINITY : outside / (along + metal::sqrt(metal::max(along * along - outside, 0.0F)));
        return {direction, distance, float3(held.radiance), 1.0F / (math_tau * height)};
    }

    auto tubular(const float3 offset, const float3 radial, const float along) const -> Emission {
        const float3 facing = safe_normalize(metal::cross(metal::cross(across(), offset), across()));
        const float width = metal::length(up()) * metal::length(across());
        const float cosine = metal::max(-metal::dot(radial, facing), FLT_EPSILON);
        return seen(offset + along * across() + metal::length(up()) * radial, 4.0F * width / cosine * radial, float2(along, metal::sqrt(metal::max(1.0F - cosine * cosine, 0.0F))));
    }

    auto sample(const float3 point, const float2 random) const -> Emission {
        const float3 offset = float3(held.center) - (held.shape == metal_light_shape_distant ? float3(0.0F) : point);
        const float2 square = 2.0F * random - 1.0F;
        switch (held.shape) {
        case metal_light_shape_rectangle:
            return seen(offset + square.x * across() + square.y * up(), face(), square);
        case metal_light_shape_ellipse: {
            const float2 disc = metal::sqrt(random.x) * bearing(math_tau * random.y);
            return seen(offset + disc.x * across() + disc.y * up(), face(), disc);
        }
        case metal_light_shape_sphere:
        case metal_light_shape_distant: {
            const float height = cap(offset);
            return spherical(offset, height, cone_offset(basis(offset), height * random.x, random.y));
        }
        case metal_light_shape_tube: {
            const float3 facing = safe_normalize(metal::cross(metal::cross(across(), offset), across()));
            const float3 side = safe_normalize(metal::cross(across(), facing));
            return tubular(offset, square.y * side - metal::sqrt(1.0F - square.y * square.y) * facing, square.x);
        }
        }
    }

    auto found(const float3 point, const float3 direction) const -> Emission {
        const float3 offset = float3(held.center) - (held.shape == metal_light_shape_distant ? float3(0.0F) : point);
        const Emission none = Emission::absent(direction);
        switch (held.shape) {
        case metal_light_shape_rectangle:
        case metal_light_shape_ellipse: {
            const float3 area = metal::cross(across(), up());
            const float distance = safe_div(metal::dot(offset, area), metal::dot(direction, area), -1.0F);
            const float3 place = distance * direction - offset;
            const float2 at(metal::dot(place, across()) / metal::length_squared(across()), metal::dot(place, up()) / metal::length_squared(up()));
            return distance > 0.0F && covers(at) ? seen(distance * direction, face(), at) : none;
        }
        case metal_light_shape_sphere:
        case metal_light_shape_distant: {
            const float height = cap(offset);
            return 0.5F * metal::length_squared(direction - safe_normalize(offset)) <= height ? spherical(offset, height, direction) : none;
        }
        case metal_light_shape_tube: {
            const float3 axis = safe_normalize(across());
            const float3 heading = direction - metal::dot(direction, axis) * axis;
            const float3 reach = offset - metal::dot(offset, axis) * axis;
            const float a = metal::length_squared(heading);
            const float b = metal::dot(heading, reach);
            const float discriminant = b * b - a * (metal::length_squared(reach) - metal::length_squared(up()));
            const float distance = safe_div(b - metal::sqrt(metal::max(discriminant, 0.0F)), a, -1.0F);
            const float3 place = distance * direction - offset;
            const float along = metal::dot(place, across()) / metal::length_squared(across());
            return discriminant > 0.0F && distance > 0.0F && metal::abs(along) <= 1.0F ? tubular(offset, safe_normalize(place - along * across()), along) : none;
        }
        }
    }

    auto irradiance(const float3 point, const float3 normal) const -> float3 {
        const float3 offset = float3(held.center) - (held.shape == metal_light_shape_distant ? float3(0.0F) : point);
        const float height = cap(offset);
        const float3 axis = safe_normalize(offset);
        const float slope = metal::sqrt(height * (2.0F - height)) / (1.0F - height);
        const metal::float3x3 round = basis(-axis);
        const float3 side = metal::length(up()) * safe_normalize(metal::cross(across(), offset));
        const bool ball = held.shape == metal_light_shape_sphere || held.shape == metal_light_shape_distant;
        const float3 middle = ball ? axis : offset;
        const float3 right = ball ? slope * round[0] : across();
        const float3 above = ball ? slope * round[1] : held.shape == metal_light_shape_tube ? side : up();
        const bool cornered = held.shape == metal_light_shape_rectangle || held.shape == metal_light_shape_tube;
        const uint corners = cornered ? 4U : 24U;
        const float turn = math_tau / float(corners);
        const float reach = cornered ? M_SQRT2_F : metal::sqrt(turn / metal::sin(turn));
        const auto corner = [&](const uint at) {
            const float2 heading = reach * bearing((float(at) + 0.5F) * turn);
            return middle + heading.x * right + heading.y * above;
        };
        struct Outline {
            float flux;
            float3 leaving;
            float3 entering;
        };
        const auto edge = [&](const float3 from, const float3 to) {
            const float3 swept = metal::cross(from, to);
            const float sine = metal::length(swept);
            return sine > 0.0F ? metal::dot(normal, swept) / sine * metal::precise::atan2(sine, metal::dot(from, to)) : 0.0F;
        };
        const Outline outline = fold(0U, corners, 1U, Outline{0.0F, float3(0.0F), float3(0.0F)}, [&](const uint at, const Outline held_outline) {
            const float3 from = corner(at);
            const float3 to = corner((at + 1U) % corners);
            const float2 rise(metal::dot(from, normal), metal::dot(to, normal));
            const float3 crossing = metal::mix(from, to, metal::saturate(safe_div(rise.x, rise.x - rise.y)));
            const bool2 up_side = rise > 0.0F;
            return Outline{held_outline.flux + (metal::any(up_side) ? edge(up_side.x ? from : crossing, up_side.y ? to : crossing) : 0.0F),
                up_side.x && !up_side.y ? crossing : held_outline.leaving,
                !up_side.x && up_side.y ? crossing : held_outline.entering};
        });
        const float flux = -0.5F * (outline.flux + edge(outline.leaving, outline.entering));
        return float3(held.radiance) * (ball ? metal::abs(flux) : metal::max(flux, 0.0F));
    }
};

}
#endif
