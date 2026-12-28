#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

namespace shading {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float slimmest_fiber = 0x1p-4F;

constexpr constant float double_crossing = 0.73F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Scattered {
    float3 value;
    float density;
    float3 mirrored = float3(0.0F);

    friend auto operator+(const Scattered a, const Scattered b) -> Scattered { return {a.value + b.value, a.density + b.density, a.mirrored + b.mirrored}; }

    friend auto operator*(const Scattered a, const float share) -> Scattered { return {a.value * share, a.density * share, a.mirrored * share}; }

    friend auto operator*(const Scattered a, const float3 share) -> Scattered { return {a.value * share, a.density * luminance(share), a.mirrored * share}; }
};

struct Choice {
    bool first;
    float rest;
};

struct Mirror_lobe {
    float3 axis;
    float3 normal;
    float along;
    float across;
    float facets;
    float cosine;
    float correlation = 0.0F;
    float3 outward = float3(0.0F);
    float index = 1.0F;
    bool diffuse = false;

    static constexpr constant float narrowest = 0x1p-8F;
    static constexpr constant float steepest_moment = 1.0F - 0x1p-12F;
    static constexpr constant float width_over_quartile MEANING("The square root of 3, as a lobe holds x / sqrt(x² + width²) of its light within x of the middle") = 1.7320508F;

    // --- [CONSTRUCTION]

    static auto about(const float3 mirrored, const float3 normal, const metal::float3x3 slopes, const float alpha) -> Mirror_lobe {
        const auto variance = [&](const metal::float3x3 axes) {
            const float3 ahead = slopes * axes[0];
            return float3(metal::dot(axes[0], ahead), metal::dot(axes[1], slopes * axes[1]), metal::dot(axes[1], ahead));
        };
        const float rising = metal::dot(mirrored, normal);
        const float cosine = metal::saturate(rising);
        const float slant = 1.0F - cosine;
        const metal::float3x3 plane = basis(normal, mirrored);
        const float3 met = variance(plane);
        const float2 eased = metal::fma(float2(leaning), met.xy, float2(1.0F));
        const float2 bent(metal::fma(eased.y, 1.0F - met.x, leaning * met.z * met.z), -met.z * (1.0F + leaning));
        const float3 level = plane * float3(bent * (metal::dot(mirrored, plane[0]) / metal::fma(eased.x, eased.y, -leaning * leaning * met.z * met.z)), 0.0F);
        const float rise = metal::sqrt(metal::max(1.0F - metal::length_squared(level), narrowest * narrowest));
        const float3 axis = level + rise * normal;
        const float3 seen = variance(basis(normal, axis));
        const float2 spread = metal::min(seen.xy, 1.0F);
        const float2 widths =
            metal::max(2.0F * metal::sqrt(spread) / metal::fma(float2(rounding), spread, float2(1.0F)), narrowest) * metal::fma(stretching * metal::sqrt(spread.x), slant * slant, 1.0F);
        return {
            .axis = axis,
            .normal = normal,
            .along = widths.x / rise,
            .across = widths.y * rise,
            .facets = alpha,
            .cosine = cosine,
            .correlation = metal::clamp(safe_div(seen.z, metal::sqrt(seen.x * seen.y)), -steepest_moment, steepest_moment)
        };
    }

    static auto lambertian(const float3 normal) -> Mirror_lobe { return {.axis = normal, .normal = normal, .along = 1.0F, .across = 1.0F, .facets = 1.0F, .cosine = 1.0F, .diffuse = true}; }

    // --- [WIDTH]

    auto rise() const -> float { return metal::max(metal::dot(axis, normal), narrowest); }

    auto slope() const -> float { return metal::sqrt(rise() * along * across * upright()); }

    auto breadth(const float3 way) const -> float {
        const float3 beside = basis(normal, axis)[1];
        const float2 reach = float2(metal::dot(way, metal::cross(beside, axis)), metal::dot(way, beside)) * float2(rise() * along, across);
        return metal::sqrt(metal::max(metal::length_squared(reach) + 2.0F * correlation * reach.x * reach.y, 0.0F));
    }

    auto alpha() const -> float {
        const float width = slope();
        return metal::min(width / (1.0F + metal::sqrt(metal::max(1.0F - rounding * width * width, 0.0F))), 1.0F);
    }

    // --- [REFRACTION]

    auto immersed(const float3 through, const float density) const -> Mirror_lobe {
        return density != 1.0F ? with<&Mirror_lobe::outward, &Mirror_lobe::index>(*this, through, index * density) : *this;
    }

    auto inward(const float3 direction) const -> float3 {
        const auto entering = [&] {
            const float3 heading = safe_normalize(direction);
            const float rising = metal::dot(heading, outward);
            const float3 level = heading - rising * outward;
            const float sine = metal::min((rising > 0.0F ? metal::length(level) : 1.0F) / index, 1.0F);
            return sine * safe_normalize(level) + metal::sqrt(1.0F - sine * sine) * outward;
        };
        return index != 1.0F ? entering() : direction;
    }

    auto emerging(const float3 inside) const -> float3 {
        const auto bent = [&] {
            const float3 heading = safe_normalize(inside);
            const float3 level = index * (heading - metal::dot(heading, outward) * outward);
            return level + metal::sqrt(metal::max(1.0F - metal::length_squared(level), narrowest * narrowest)) * outward;
        };
        return index != 1.0F ? bent() : inside;
    }

    auto leaving() const -> Mirror_lobe {
        const auto refracted = [&]() -> Mirror_lobe {
            constexpr float steepest = 0x1p-12F;
            const metal::float3x3 surface = basis(outward, axis);
            const float3 ahead = metal::cross(surface[1], axis);
            const float2 widths(breadth(ahead), breadth(surface[1]));
            const float joined = breadth(ahead + surface[1]);
            const float rising = metal::max(metal::dot(axis, outward), narrowest);
            const float critical = 1.0F / metal::max((index - 1.0F) * (index + 1.0F), narrowest * narrowest);
            const auto slope_at = [&](const float share, const float center, const float width, const float squared) {
                const float limit = metal::sqrt(metal::max(squared, narrowest * narrowest));
                const float2 margin = float2(-limit, limit) - center;
                const float2 escaping = margin * metal::rsqrt(width * width + margin * margin);
                const float rank = metal::mix(escaping.x, escaping.y, share);
                return metal::clamp(metal::fma(width, rank * metal::rsqrt(metal::max(1.0F - rank * rank, steepest)), center), -limit, limit);
            };
            const auto forward = [&](const float share) { return float3(slope_at(share, metal::dot(axis, surface[0]) / rising, widths.x / (rising * rising), critical), 0.0F, 1.0F); };
            const float3 center = forward(0.5F);
            const float aside = slope_at(0.75F, 0.0F, widths.y / rising, critical - center.x * center.x);
            const float3 middle = safe_normalize(emerging(surface * center));
            const auto beside = [&](const float3 inside, const float3 way) {
                const float3 out = emerging(surface * inside);
                return width_over_quartile * metal::dot(out, way) / metal::max(metal::dot(out, middle), narrowest);
            };
            const float3 front = metal::cross(surface[1], middle);
            return {
                .axis = middle,
                .normal = outward,
                .along = metal::max(0.5F * (beside(forward(0.75F), front) - beside(forward(0.25F), front)) / metal::dot(middle, outward), narrowest),
                .across = metal::max(beside(float3(center.x, aside, 1.0F), surface[1]), narrowest),
                .facets = metal::min(index * facets, 1.0F),
                .cosine = refraction_cosine(cosine, 1.0F / index),
                .correlation = metal::clamp(0.5F * safe_div(joined * joined - metal::length_squared(widths), widths.x * widths.y), -steepest_moment, steepest_moment),
            };
        };
        return index != 1.0F ? refracted() : *this;
    }

    // --- [INTEGRATION]

    auto to_cosine() const -> metal::float3x3 {
        const metal::float3x3 surface = basis(normal, axis);
        const float lean = metal::dot(axis, surface[0]) / rise();
        const float3 beside = surface[1] / metal::max(across, narrowest * narrowest);
        return metal::transpose(metal::float3x3(((surface[0] - lean * normal) / along - correlation * beside) / upright(), beside, normal / rise()));
    }

    auto from_cosine(const float3 drawn) const -> float3 {
        const metal::float3x3 surface = basis(normal, axis);
        return along * metal::fma(upright(), drawn.x, correlation * drawn.y) * surface[0] + across * drawn.y * surface[1] + drawn.z * axis;
    }

    auto density(const float3 drawn) const -> float {
        const float squared = metal::length_squared(drawn);
        return M_1_PI_F * metal::max(drawn.z, 0.0F) / (squared * squared * along * metal::max(across, narrowest * narrowest) * rise() * upright());
    }

    template <typename Room>
    auto reflected(const Room room) const -> float3 {
        const metal::float3x3 surface = basis(normal, axis);
        const float2 widths(rise() * along, across);
        const float2 power = widths * widths;
        const float2 lean(0.5F * (power.x - power.y), correlation * widths.x * widths.y);
        const float reach = metal::length(lean);
        const float mean = 0.5F * (power.x + power.y);
        const float major = metal::sqrt(mean + reach);
        const float minor = metal::sqrt(metal::max(mean - reach, narrowest * narrowest));
        const Steps<most_looks> looks(metal::max(metal::rint(major / minor), 1.0F));
        const auto streaked = [&] {
            const float2 turned = safe_normalize(lean.x < 0.0F ? float2(lean.y, reach - lean.x) : float2(reach + lean.x, lean.y));
            const float3 way = metal::cross(surface[1], axis) * turned.x + surface[1] * turned.y;
            const float share = 1.0F / float(looks.count);
            return share * fold(looks, float3(0.0F), [&](const uint look, const float3 sum) {
                const float rank = metal::fma(2.0F * float(look) + 1.0F, share, -1.0F);
                const float secant = metal::rsqrt(1.0F - rank * rank);
                const float width = metal::max(minor, major * secant * secant * share) * secant;
                const float3 aside = safe_normalize(axis + way * (major * rank * secant));
                const float3 toward = safe_normalize(aside + metal::fdim(narrowest, metal::dot(aside, normal)) * normal);
                const float raised = metal::max(metal::dot(toward, normal), narrowest);
                return sum + room(with<&Mirror_lobe::axis, &Mirror_lobe::along, &Mirror_lobe::across, &Mirror_lobe::correlation>(*this, toward, width / raised, width, 0.0F));
            });
        };
        return looks.count > 1U ? streaked() : room(*this);
    }

private:
    static constexpr constant uint most_looks = 8U;

    // --- [LEAST_SQUARES_FITS]

    static constexpr constant float rounding = 0.797F;
    static constexpr constant float leaning = 1.0822F;
    static constexpr constant float stretching = 0.2857F;

    auto upright() const -> float { return metal::sqrt(1.0F - correlation * correlation); }
};

struct Visible_facets {
    float lost;
    float cosine;

    // --- [CONSTRUCTION]

    static auto at(const float cosine, const float alpha) -> Visible_facets {
        const float3 place(metal::saturate(cosine), alpha, 0.0F);
        return {rational(shadowed_share, place), rational(facet_cosine, place)};
    }

    static auto at(const float alpha) -> Visible_facets {
        const float3 place(0.0F, alpha, 0.0F);
        return {rational(mean_shadowed_share, place), rational(mean_facet_cosine, place)};
    }

private:
    // --- [MONTE_CARLO_FITS]

    static constexpr constant Rational<3U, 5U> shadowed_share{
        {{4.5163F, {1, 4, 0}}, {2.8178F, {2, 3, 0}}, {0.7979F, {1, 2, 0}}}, {{1.0F, {3, 0, 0}}, {4.7381F, {1, 4, 0}}, {4.631F, {1, 2, 0}}, {-0.9495F, {0, 4, 0}}, {2.288F, {0, 3, 0}}}
    };
    static constexpr constant Rational<1U, 3U> mean_shadowed_share{{{3.2119F, {0, 2, 0}}}, {{1.0F, {0, 0, 0}}, {2.2715F, {0, 1, 0}}, {2.1445F, {0, 2, 0}}}};
    static constexpr constant Rational<4U, 4U> facet_cosine{
        {{1.0F, {2, 0, 0}}, {3.7373F, {0, 2, 0}}, {1.319F, {1, 2, 0}}, {1.4569F, {1, 1, 0}}}, {{1.0F, {1, 0, 0}}, {6.2883F, {0, 2, 0}}, {-0.7086F, {0, 3, 0}}, {1.6963F, {0, 1, 0}}}
    };
    static constexpr constant Rational<2U, 2U> mean_facet_cosine{{{0.4858F, {0, 0, 0}}, {1.3405F, {0, 1, 0}}}, {{1.0F, {0, 0, 0}}, {1.5847F, {0, 1, 0}}}};
};

struct Microfacets {
    float3 variance;

    auto tensor(const metal::float3x3 frame) const -> metal::float3x3 {
        const metal::float2x2 slopes(variance.x, variance.z, variance.z, variance.y);
        const metal::float2x3 tangent(frame[0], frame[1]);
        return tangent * slopes * metal::transpose(tangent);
    }

    static auto rough(const float roughness, const float2 moment, const float3 added) -> Microfacets {
        const float alpha = roughness * roughness;
        return Microfacets{alpha * alpha * float3(1.0F + moment.x, 1.0F - moment.x, moment.y)}.widened(added);
    }

    static auto rough(const float roughness, const float2 moment = float2(0.0F), const float added = 0.0F) -> Microfacets { return rough(roughness, moment, float3(added, added, 0.0F)); }

    auto alpha(const float3 direction) const -> float {
        const float2 squared = direction.xy * direction.xy;
        const float leaning = metal::dot(float2(0.5F * (variance.x - variance.y), variance.z), float2(squared.x - squared.y, 2.0F * direction.x * direction.y));
        const float spread = safe_div(leaning, squared.x + squared.y) * metal::fma(metal::abs(direction.z), turned_spread.x, turned_spread.y);
        return metal::min(metal::sqrt(metal::max(mean_variance() + spread, smoothest_variance)), 1.0F);
    }

    auto widened(const float3 added) const -> Microfacets {
        const float3 combined = variance + added;
        const float width = metal::max(0.5F * combined.x + 0.5F * combined.y, smoothest_variance);
        const float2 moment = float2(0.5F * (combined.x - combined.y), combined.z) / width;
        const float limit = metal::min(Mirror_lobe::steepest_moment, 1.0F - smoothest_variance / width);
        const float2 stretch = moment * metal::min(1.0F, safe_div(limit, metal::length(moment), 1.0F));
        return {metal::min(width, 1.0F) * float3(1.0F + stretch.x, 1.0F - stretch.x, stretch.y)};
    }

    auto widened(const float added) const -> Microfacets { return {(variance + float3(added, added, 0.0F)) / metal::max(mean_variance() + added, 1.0F)}; }

    auto scaled(const float factor, const float added = 0.0F) const -> Microfacets { return Microfacets{variance * factor}.widened(smoothest_variance + added); }

    static auto leaned(const float cosine, const float roughness) -> float {
        const float away = 1.0F - cosine;
        return metal::sqrt(metal::fma(cosine, cosine, coat_blur * roughness * away * away));
    }

    auto leaned(const float3 direction) const -> float { return leaned(direction.z, alpha(direction)); }

    template <typename... At>
    auto visible(const At... direction) const -> Visible_facets {
        return Visible_facets::at(direction.z..., alpha(direction...));
    }

    auto mean_variance() const -> float { return 0.5F * (variance.x + variance.y); }

    auto alpha() const -> float { return metal::min(metal::sqrt(mean_variance()), 1.0F); }

    auto masking(const float3 direction) const -> float {
        const float cosine = metal::abs(direction.z);
        return 2.0F * cosine / (cosine + stretched(direction));
    }

    auto distribution(const float3 half_vector) const -> float {
        const float area = determinant();
        const float2 squared = half_vector.xy * half_vector.xy;
        const float slope = metal::dot(variance.yxz, float3(squared, -2.0F * half_vector.x * half_vector.y)) / area;
        const float quadratic = metal::fma(half_vector.z, half_vector.z, slope);
        return half_vector.z > 0.0F ? M_1_PI_F / (metal::sqrt(area) * quadratic * quadratic) : 0.0F;
    }

    auto visible_normal(const float3 view, const float2 random, const float bound = 1.0F) const -> float3 {
        const float root = metal::sqrt(determinant());
        const metal::float2x2 widths = metal::float2x2(float2(variance.x + root, variance.z), float2(variance.z, variance.y + root)) * metal::rsqrt(variance.x + variance.y + 2.0F * root);
        const float3 visible = safe_normalize(float3(widths * view.xy, view.z));
        const float3 cap = cap_direction(float2(metal::cospi(2.0F * random.x), metal::sinpi(2.0F * random.x)), random.y * metal::fma(bound, visible.z, 1.0F));
        const float3 normal = cap + visible;
        return safe_normalize(float3(widths * normal.xy, metal::max(normal.z, 0.0F)));
    }

    auto reflection(const float3 view, const float2 random) const -> float3 { return metal::reflect(-view, visible_normal(view, random, reflection_bound(view))); }

    auto reflected(const float3 view, const float3 light, const float3 half_vector) const -> float2 {
        const auto facing = [&] {
            const float seen = stretched(view);
            return 0.5F * distribution(half_vector) * float2(light.z / metal::fma(light.z, seen, view.z * stretched(light)), 1.0F / metal::fma(reflection_bound(view), view.z, seen));
        };
        return view.z > 0.0F && light.z > 0.0F ? facing() : float2(0.0F);
    }

    template <typename Value>
    [[gnu::always_inline]] auto mirrored(const float3 view, const float3 light, const float radius, const Value value) const -> Scattered {
        const float tilt = 0.5F * radius;
        const float3 half_vector = safe_normalize(view + light);
        const float2 sharp = reflected(view, light, half_vector);
        const float lobe = tilt > 0.0F ? widened(tilt * tilt).reflected(view, light, half_vector).x : sharp.x;
        const float3 turned = lobe * value(metal::dot(view, half_vector));
        return {turned, sharp.y, turned};
    }

    auto refracted(const float3 view, const float3 light, const float3 half_vector, const float index) const -> float2 {
        const float entering = metal::dot(view, half_vector);
        const float leaving = metal::dot(light, half_vector);
        const float denominator = metal::fma(index, leaving, entering);
        const auto crossing = [&] {
            const float density = distribution(half_vector) * masking(view) * index * index * (-entering * leaving) / (view.z * denominator * denominator);
            return density * float2(masking(light), 1.0F);
        };
        return entering > 0.0F && leaving < 0.0F && denominator != 0.0F ? crossing() : float2(0.0F);
    }

private:
    static constexpr constant float smoothest_variance = FLT_EPSILON;
    static constexpr constant float2 turned_spread = float2(1.014F, -0.887F);
    static constexpr constant float coat_blur = 0.132F;

    auto determinant() const -> float { return metal::fma(variance.x, variance.y, -variance.z * variance.z); }

    auto stretched(const float3 direction) const -> float {
        const float2 squared = direction.xy * direction.xy;
        return metal::sqrt(metal::fma(direction.z, direction.z, metal::dot(variance, float3(squared, 2.0F * direction.x * direction.y))));
    }

    auto reflection_bound(const float3 view) const -> float {
        const float narrow = 0.5F * (variance.x + variance.y - metal::length(float2(variance.x - variance.y, 2.0F * variance.z)));
        const float least = metal::saturate(narrow);
        const float reach = 1.0F + metal::length(view.xy);
        return (1.0F - least) * reach * reach / metal::fma(reach, reach, least * view.z * view.z);
    }
};

struct Rough_diffuse {
    float3 albedo;
    float roughness;

    auto operator()(const float3 view, const float3 light) const -> float3 {
        const float scale = 1.0F / metal::fma(roughness, flattening, 1.0F);
        const float mean = scale * metal::fma(roughness, mean_rise, 1.0F);
        const float aligned = metal::dot(view.xy, light.xy);
        const float facing = aligned > 0.0F ? aligned / metal::max(view.z, light.z) : aligned;
        const float lost = 1.0F - mean;
        const float3 repeated = albedo * albedo * mean / (1.0F - albedo * lost);
        const float spread = safe_div((1.0F - directional(view.z)) * (1.0F - directional(light.z)), lost);
        return metal::fma(albedo, float3(scale * metal::fma(roughness, facing, 1.0F)), repeated * spread);
    }

private:
    static constexpr constant float flattening = 0.5F - 2.0F * M_1_PI_F / 3.0F;
    static constexpr constant float mean_rise = 2.0F / 3.0F - 28.0F * M_1_PI_F / 15.0F;
    static constexpr constant Monomial returned[]{{0.0571085289F, {1, 0, 0}}, {0.491881867F, {2, 0, 0}}, {-0.332181442F, {3, 0, 0}}, {0.0714429953F, {4, 0, 0}}};

    auto directional(const float cosine) const -> float { return metal::fma(roughness, polynomial(returned, float3(1.0F - cosine)), 1.0F) / metal::fma(roughness, flattening, 1.0F); }
};

struct Microflakes {
    float3 diagonal;
    float3 lower;

    // --- [CONSTRUCTION]

    static auto fibers(const metal::float3x3 directions, const float along) -> Microflakes {
        const float alpha = metal::clamp(along * along, slimmest_fiber * slimmest_fiber, 1.0F);
        const metal::float3x3 area = metal::float3x3(1.0F) - (1.0F - alpha * alpha) * directions;
        const float l00 = metal::sqrt(area[0].x);
        const float2 lower_column = area[0].yz / l00;
        const float l11 = metal::sqrt(metal::fma(-lower_column.x, lower_column.x, area[1].y));
        const float l21 = metal::fma(-lower_column.x, lower_column.y, area[1].z) / l11;
        const float l22 = metal::sqrt(metal::fma(-l21, l21, metal::fma(-lower_column.y, lower_column.y, area[2].z)));
        return {float3(l00, l11, l22), float3(lower_column, l21)};
    }

    static auto upright(const float roughness) -> Microflakes { return fibers(metal::float3x3(float3(0.0F), float3(0.0F), float3(0.0F, 0.0F, 1.0F)), roughness); }

    auto reflected(const float cosine) const -> float { return rational(reflected_share, float3(cosine, roughness(), 0.0F)); }

    auto reflected(const float3 direction) const -> float {
        const float more = leaned(direction);
        return (reflected(incidence(direction)) + more) / (1.0F + more);
    }

    auto reflected() const -> float { return rational(mean_reflected_share, float3(0.0F, roughness(), 0.0F)); }

    auto trapped(const float alpha_beneath, const float cosine) const -> float { return rational(trapped_share, float3(cosine, roughness(), alpha_beneath)); }

    auto trapped(const float alpha_beneath, const float3 direction) const -> float { return trapped(alpha_beneath, incidence(direction)); }

    auto trapped(const float alpha_beneath) const -> float { return rational(mean_trapped_share, float3(0.0F, roughness(), alpha_beneath)); }

    auto operator()(const float3 view, const float3 light) const -> float {
        const auto facing = [&] {
            const float projected = projected_area(view) * light.z + projected_area(light) * view.z;
            const float depth = projected / (view.z * light.z);
            const float single = 0.25F * distribution(safe_normalize(view + light)) * -expm1(-depth) * (light.z / projected);
            return metal::fma(M_1_PI_F * light.z / repeated(), repeated(view) * repeated(light), single);
        };
        return view.z > 0.0F && light.z > 0.0F ? facing() : 0.0F;
    }

private:
    // --- [MONTE_CARLO_FITS]

    static constexpr constant Rational<5U, 5U> reflected_share{
        {{0.51174F, {0, 3, 0}}, {0.67761F, {0, 5, 0}}, {0.46927F, {0, 6, 0}}, {-0.0343F, {1, 1, 0}}, {-0.64002F, {1, 4, 0}}},
        {{1.0F, {1, 2, 0}}, {0.66935F, {0, 3, 0}}, {1.50533F, {0, 5, 0}}, {2.83092F, {3, 0, 0}}, {-3.08059F, {3, 1, 0}}}
    };
    static constexpr constant Rational<4U, 6U> repeated_share{
        {{0.18239F, {1, 3, 0}}, {0.20519F, {1, 5, 0}}, {0.01114F, {0, 5, 0}}, {-0.08296F, {2, 2, 0}}},
        {{0.02275F, {1, 2, 0}}, {1.0F, {1, 4, 0}}, {0.1215F, {2, 4, 0}}, {0.11199F, {3, 0, 0}}, {0.36327F, {4, 0, 0}}, {0.05321F, {0, 5, 0}}}
    };
    static constexpr constant Rational<6U, 4U> trapped_share{
        {{0.59414F, {0, 2, 0}}, {46.90616F, {0, 3, 2}}, {0.88131F, {1, 3, 0}}, {-0.25088F, {1, 3, 1}}, {-0.21649F, {2, 1, 0}}, {-0.0326F, {1, 0, 0}}},
        {{1.0F, {0, 2, 0}}, {78.2695F, {0, 2, 2}}, {3.05891F, {2, 0, 0}}, {22.56354F, {0, 0, 2}}}
    };
    static constexpr constant Rational<2U, 3U> mean_reflected_share{{{0.2046F, {0, 2, 0}}, {0.3437F, {0, 3, 0}}}, {{1.0F, {0, 0, 0}}, {-1.03F, {0, 1, 0}}, {1.2565F, {0, 2, 0}}}};
    static constexpr constant Rational<2U, 3U> mean_repeated_share{{{0.2209F, {0, 2, 0}}, {0.0955F, {0, 3, 0}}}, {{1.0F, {0, 0, 0}}, {-1.4223F, {0, 1, 0}}, {1.6872F, {0, 2, 0}}}};
    static constexpr constant Rational<3U, 5U> mean_trapped_share{
        {{0.30674F, {0, 2, 0}}, {0.41325F, {0, 2, 1}}, {-0.01832F, {0, 1, 0}}}, {{1.0F, {0, 0, 0}}, {0.59208F, {0, 0, 1}}, {-0.69335F, {0, 1, 0}}, {0.90536F, {0, 3, 0}}, {0.97951F, {0, 3, 1}}}
    };

    // --- [LEAST_SQUARES_FITS]

    static constexpr constant float3 sharpening = float3(0.35F, 0.37F, 0.24F);

    auto projected_area(const float3 direction) const -> float { return metal::length(diagonal * direction + float3(metal::dot(lower.xy, direction.yz), lower.z * direction.z, 0.0F)); }

    auto upright_area_squared() const -> float { return metal::dot(lower.yz, lower.yz) + diagonal.z * diagonal.z; }

    auto incidence(const float3 direction) const -> float {
        const float area = projected_area(direction);
        return metal::saturate(direction.z * metal::rsqrt(metal::fma(1.0F - upright_area_squared(), direction.z * direction.z, area * area)));
    }

    auto roughness() const -> float { return metal::sqrt(metal::sqrt(upright_area_squared())); }

    auto distribution(const float3 half_vector) const -> float {
        const float x = half_vector.x / diagonal.x;
        const float y = metal::fma(-x, lower.x, half_vector.y) / diagonal.y;
        const float z = (half_vector.z - metal::dot(float2(x, y), lower.yz)) / diagonal.z;
        const float quadratic = metal::length_squared(float3(x, y, z));
        return M_1_PI_F / (diagonal.x * diagonal.y * diagonal.z * quadratic * quadratic);
    }

    MEANING("Light a leaning pile sends back at its first bounce beyond an upright one, over what that leaves for further ones. Below 0 along its lie") auto leaned(const float3 direction) const
        -> float {
        const float cosine = incidence(direction);
        const float2 lie(diagonal.x * lower.y, metal::fma(lower.x, lower.y, diagonal.y * lower.z));
        const float sharpness = metal::dot(sharpening, float3(metal::length(lie), diagonal.x * diagonal.y * diagonal.z, direction.z));
        return (reflected(cosine) - repeated(cosine)) * expm1(metal::dot(direction.xy, lie) / sharpness);
    }

    auto repeated(const float cosine) const -> float { return metal::min(rational(repeated_share, float3(cosine, roughness(), 0.0F)), reflected(cosine)); }

    auto repeated(const float3 direction) const -> float { return repeated(incidence(direction)) / (1.0F + leaned(direction)); }

    auto repeated() const -> float { return rational(mean_repeated_share, float3(0.0F, roughness(), 0.0F)); }
};

// --- [RESPONSES]

struct Incidence {
    float3 outside;
    float3 inside;
    float radius;
    float density;
};

struct Steady {
    auto operator()(const float3, const float) const -> float { return 1.0F; }
};

struct Cosine_response {
    enum : uint { fewest = 1U };

    float3 color = float3(1.0F);
    float4 metamerism = float4(0.0F);
    Steady flashing = {};

    auto operator()(const Incidence at) const -> float3 { return at.density * color; }
};

template <uint Fewest, typename Flash, typename Value>
struct Light_response {
    enum : uint { fewest = Fewest };

    float3 color;
    float4 metamerism;
    Flash flashing;
    Value value;

    auto operator()(const Incidence at) const -> float3 { return value(at); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <uint Fewest, typename Flash, typename Value>
static inline auto responding(const float3 color, const float4 metamerism, const Flash flashing, const Value value) -> Light_response<Fewest, Flash, Value> {
    return {color, metamerism, flashing, value};
}

template <typename Response, typename Value>
static inline auto seen_through(const Response response, const float3 passed, const Value value) {
    return responding<Response::fewest>(passed * response.color, response.metamerism, response.flashing, value);
}

// --- [FRESNEL_WEIGHTS]

static inline auto chosen(const float draw, const float share) -> Choice {
    const bool first = draw < share;
    return {first, metal::min(first ? draw / share : (draw - share) / (1.0F - share), 1.0F - 0x1p-24F)};
}

template <typename Share, typename First, typename Second>
static inline auto mixed(const Share share, const First first, const Second second) {
    const Share part = metal::saturate(share);
    return (metal::any(float3(part) < 1.0F) ? first() : decltype(first()){}) * (1.0F - part) + (metal::any(float3(part) > 0.0F) ? second() : decltype(first()){}) * part;
}

template <typename Source>
[[gnu::always_inline]] static inline auto contribution(const float3 share, const Source source) -> float3 {
    return metal::any(share != 0.0F) ? share * source() : float3(0.0F);
}

// --- [ENERGY]

static inline auto crossing_spread(const float bend) -> float { return double_crossing * bend * bend; }

// --- [LOBE_MIXTURES]

struct Hazy_facets {
    Microfacets core;
    Microfacets broad;
    float3 haze;

    // --- [MIXTURE]

    template <typename Value>
    auto over(const Value value) const {
        return mixed(haze, [&] { return value(core); }, [&] { return value(broad); });
    }

    template <typename Value>
    auto mean(const Value value) const {
        return mixed(share(), [&] { return value(core); }, [&] { return value(broad); });
    }

    auto drawn(const float draw) const -> Microfacets { return draw < share() ? broad : core; }

    auto scaled(const float factor, const float added = 0.0F) const -> Hazy_facets { return {core.scaled(factor, added), broad.scaled(factor, added), float3(share())}; }

    auto alpha() const -> float {
        return mean([](const Microfacets lobe) { return lobe.alpha(); });
    }

    template <typename... At>
    auto visible(const At... at) const -> Visible_facets {
        const float2 seen = mean([&](const Microfacets lobe) {
            const auto [lost, cosine] = lobe.visible(at...);
            return float2(lost, cosine);
        });
        return {seen.x, seen.y};
    }

    template <typename... At>
    auto strayed(const float index, const At... direction) const -> float {
        return mean([&](const Microfacets lobe) { return strayed_energy(index, lobe.alpha(direction...), direction.z...); });
    }

    auto refracted(const float3 view, const float3 light, const float3 half_vector, const float index) const -> float2 {
        return mean([&](const Microfacets lobe) { return lobe.refracted(view, light, half_vector, index); });
    }

private:
    // --- [MONTE_CARLO_FITS]

    static constexpr constant Rational<5U, 5U> strayed_entering{
        {{0.07578F, {0, 1, 0}}, {0.59046F, {0, 3, 0}}, {0.09138F, {1, 3, 0}}, {1.18121F, {0, 3, 2}}, {-1.98756F, {1, 3, 2}}},
        {{1.0F, {1, 0, 1}}, {1.24723F, {0, 1, 0}}, {1.67224F, {0, 3, 1}}, {3.24314F, {3, 0, 2}}, {-1.03098F, {0, 1, 2}}}
    };
    static constexpr constant Rational<4U, 4U> mean_strayed_entering{
        {{0.09067F, {0, 1, 1}}, {0.36498F, {0, 2, 1}}, {0.10045F, {0, 3, 0}}, {-0.05082F, {0, 1, 3}}}, {{1.0F, {0, 2, 3}}, {0.35328F, {0, 2, 0}}, {4.23288F, {0, 0, 2}}, {-3.30931F, {0, 0, 3}}}
    };
    static constexpr constant Rational<7U, 5U> strayed_leaving{
        {{0.46347F, {3, 3, 0}}, {0.94101F, {0, 2, 2}}, {4.41609F, {1, 2, 1}}, {-5.49765F, {1, 2, 2}}, {0.05836F, {0, 1, 0}}, {-0.0449F, {0, 1, 2}}, {-0.13333F, {3, 1, 1}}},
        {{1.0F, {0, 1, 0}}, {-0.6566F, {0, 1, 2}}, {0.38614F, {2, 0, 0}}, {1.69402F, {2, 2, 1}}, {0.5769F, {0, 3, 2}}}
    };
    static constexpr constant Rational<2U, 6U> mean_strayed_leaving{
        {{1.45655F, {0, 2, 0}}, {-0.8513F, {0, 2, 2}}}, {{1.0F, {0, 2, 0}}, {5.20752F, {0, 1, 1}}, {-10.8328F, {0, 1, 2}}, {7.04594F, {0, 1, 3}}, {0.61412F, {0, 0, 0}}, {-0.5602F, {0, 0, 1}}}
    };

    static auto strayed_energy(const float index, const float alpha, const float cosine) -> float {
        return index >= 1.0F ? rational(strayed_entering, float3(cosine, alpha, 1.0F / index)) : rational(strayed_leaving, float3(cosine, alpha, index));
    }

    static auto strayed_energy(const float index, const float alpha) -> float {
        return index >= 1.0F ? rational(mean_strayed_entering, float3(0.0F, alpha, 1.0F / index)) : rational(mean_strayed_leaving, float3(0.0F, alpha, index));
    }

    auto share() const -> float { return luminance(haze); }
};

}

#endif
