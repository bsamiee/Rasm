#pragma once

#ifdef __METAL_VERSION__

#include "fibers.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/texel.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/microflake.h"
#include "graphics/shading/surfaces/properties.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Cloth_layer {
    Surface_state state;
    Dual<2> opacity;
};

struct Cloth_sample {
    float3 color;
    float3 normal;
    float3 power;
    float cover;
    float height;
    float relief MEANING("Mean square of that height, which leaves the spread a texel hides once the mean is taken off");
    float2 edge;
    float2 grade;
    float passing;
    float ior;
    float open;
    float lead;
    float solid MEANING("Share of that cover made of the substance the thread is laid on, whose color, index and passing stay out of the ones above");
    uint element;

    friend auto operator+(const Cloth_sample a, const Cloth_sample b) -> Cloth_sample {
        return {
            .color = a.color + b.color,
            .normal = a.normal + b.normal,
            .power = a.power + b.power,
            .cover = a.cover + b.cover,
            .height = a.height + b.height,
            .relief = a.relief + b.relief,
            .edge = a.edge + b.edge,
            .grade = a.grade + b.grade,
            .passing = a.passing + b.passing,
            .ior = a.ior + b.ior,
            .open = a.open + b.open,
            .lead = metal::max(a.lead, b.lead),
            .solid = a.solid + b.solid,
            .element = b.lead > a.lead ? b.element : a.element
        };
    }

    friend auto operator*(const Cloth_sample a, const Dual<2> share) -> Cloth_sample {
        const float weight = share.value;
        return {
            .color = a.color * weight,
            .normal = a.normal * weight,
            .power = a.power * weight,
            .cover = a.cover * weight,
            .height = a.height * weight,
            .relief = a.relief * weight,
            .edge = a.edge * weight + a.cover * share.slope,
            .grade = a.grade * weight + a.height * share.slope,
            .passing = a.passing * weight,
            .ior = a.ior * weight,
            .open = a.open * weight,
            .lead = a.lead * weight,
            .solid = a.solid * weight,
            .element = a.element
        };
    }

    static auto lying(const material_fiber fiber, const float3 color, const float3 tangent, const float3 normal, const Dual<2> height, const float packing, const uint element) -> Cloth_sample {
        const float loose = metal::min(fiber.disorder * fiber.disorder, 1.0F);
        const float alpha = metal::clamp(fiber.roughness * fiber.roughness, shading::slimmest_fiber * shading::slimmest_fiber, 1.0F);
        const float slender = 1.0F - alpha * alpha;
        const float even = 1.0F - slender * loose / 3.0F;
        const float drawn_out = slender * (1.0F - loose);
        const float2 along = normal.z * tangent.xy - tangent.z * normal.xy;
        const float3 leaned(normal.xy * normal.xy, normal.x * normal.y);
        const float3 lobe = even * (leaned + normal.z * normal.z * float3(1.0F, 1.0F, 0.0F)) - drawn_out * float3(along * along, along.x * along.y);
        const auto lost = height.slope_covariance * (normal.z * normal.z);
        const float spun = float(fiber.diameter > 0.0F);
        const float3 packed = lobe * safe_div(packing * spun, metal::max(even - drawn_out * tangent.z * tangent.z, packing * (lobe.x + lobe.y)));
        return {
            .color = color * spun,
            .normal = normal,
            .power = leaned + float3(lost[0].x, lost[1].y, lost[0].y) + packed,
            .cover = 1.0F,
            .height = height.value,
            .relief = height.value * height.value,
            .edge = 0.0F,
            .grade = height.slope,
            .passing = fiber.passing * spun,
            .ior = fiber.ior * spun,
            .open = 1.0F,
            .lead = 1.0F,
            .solid = 1.0F - spun,
            .element = element
        };
    }

    auto warped(const metal::float2x2 deformation, const float2 climb = float2(0.0F)) const -> Cloth_sample {
        const metal::float2x2 across = metal::transpose(deformation);
        const float2 flat = across * normal.xy;
        const float2 lift = climb * normal.z;
        const float3 facing(flat - lift, normal.z);
        const float scaled = safe_div(1.0F, metal::length(facing));
        const metal::float2x2 energy(power.x, power.z, power.z, power.y);
        const metal::float2x2 next = across * energy * deformation + Dual<2>::outer(lift, lift) - Dual<2>::outer(flat, lift) - Dual<2>::outer(lift, flat);
        return with<&Cloth_sample::normal, &Cloth_sample::power, &Cloth_sample::edge, &Cloth_sample::grade>(
            *this, facing * scaled, float3(next[0].x, next[1].y, next[0].y) * (scaled * scaled), across * edge, across * grade + cover * climb);
    }

    auto area() const -> Dual<2> { return {cover, edge}; }

    auto resolved() const -> Cloth_sample {
        const float inverse = safe_div(1.0F, cover);
        const Cloth_sample mean = *this * inverse;
        return with<&Cloth_sample::edge, &Cloth_sample::grade>(mean, float2(0.0F), (grade - mean.height * edge) * inverse);
    }

    auto lean() const -> float2 { return normal_slope(normal); }

    auto lit(const metal_surface_properties beneath) const -> metal_surface_properties { return lit(beneath, lean()); }

    auto lit(const metal_surface_properties beneath, const float2 shared) const -> metal_surface_properties {
        const Cloth_sample mean = resolved();
        const float2 own = lean();
        const float upright = safe_div(1.0F, mean.normal.z);
        const float3 hidden = mean.power * upright * upright + float3(shared * (shared - 2.0F * own), shared.x * shared.y - shared.x * own.y - shared.y * own.x);
        const float rounding = float(CHAR_BIT) * FLT_EPSILON * (metal::length_squared(shared) + 1.0F);
        const float total = metal::max(hidden.x + hidden.y, 0.0F);
        const float2 leaning(hidden.x - hidden.y, 2.0F * hidden.z);
        const auto fibered = [&] {
            const float share = safe_div(1.0F, 1.0F - mean.solid);
            const float2 spread = safe_div(leaning, float2(total));
            const float3 body = metal::saturate(mean.color * share);
            return with<&metal_surface_properties::base,
                &metal_surface_properties::diffuse_roughness,
                &metal_surface_properties::roughness,
                &metal_surface_properties::anisotropy,
                &metal_surface_properties::ior,
                &metal_surface_properties::opacity,
                &metal_surface_properties::thin_wall,
                &metal_surface_properties::subsurface>(dielectric_surface(),
                float4(body, 1.0F),
                1.0F,
                metal::sqrt(metal::sqrt(metal::saturate(total))),
                total > rounding ? spread / metal::max(metal::length(spread), 1.0F) : float2(0.0F),
                cover > 0.0F ? mean.ior * share : metal_surface_properties_dielectric.ior,
                metal::saturate(cover),
                float(mean.passing > 0.0F),
                float4(body, mean.passing * share));
        };
        const auto drawn = [&] {
            const auto widened = [&](const float roughness, const float2 moment) {
                return material_highlight_resolved(material_highlight{roughness, packed_float2(moment)}, total, packed_float2(leaning));
            };
            const material_highlight core = widened(beneath.roughness, beneath.anisotropy);
            const material_highlight broad = widened(beneath.haze_roughness, beneath.haze_anisotropy);
            return with<&metal_surface_properties::roughness,
                &metal_surface_properties::anisotropy,
                &metal_surface_properties::haze_roughness,
                &metal_surface_properties::haze_anisotropy,
                &metal_surface_properties::opacity>(beneath, core.roughness, float2(core.moment), broad.roughness, float2(broad.moment), beneath.opacity * metal::saturate(cover));
        };
        return mean.solid <= 0.0F ? fibered() : mean.solid >= 1.0F ? drawn() : phase_mixed(fibered(), drawn(), mean.solid);
    }

    auto raised(const float level, const float beneath, const float2 slope) const -> Dual<2> { return {level, slope, metal::float2x2(0.0F), metal::max(relief + beneath - level * level, 0.0F)}; }

    auto over(const Surface_state held, const float depth, const metal_surface_properties surface) const -> Surface_state {
        const Cloth_sample layer = cover > 1.0F ? resolved() : *this;
        const float open_share = 1.0F - layer.cover;
        const Dual<2> rise = layer.raised(layer.height - depth * open_share, depth * depth * open_share, held.stock.differential(float3(layer.grade + depth * layer.edge, 0.0F)));
        const float visible = held.local_visibility * metal::saturate(safe_div(open, cover, 1.0F));
        return held.raised(rise).with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility>(surface, element, visible);
    }

    auto over(const Surface_state held, const float depth) const -> Surface_state { return over(held, depth, lit(held.surface)); }

    auto bedded(const Surface_state ground) const -> Surface_state;
};

struct Crossed_sample {
    Cloth_sample first;
    Cloth_sample second;

    friend auto operator+(const Crossed_sample a, const Crossed_sample b) -> Crossed_sample { return {a.first + b.first, a.second + b.second}; }

    friend auto operator*(const Crossed_sample a, const Dual<2> weight) -> Crossed_sample { return {a.first * weight, a.second * weight}; }

    auto over(const Surface_state held, const float depth, const bool supported) const -> Surface_state {
        const Cloth_sample whole = first + second;
        const auto optics = whole.lit(held.surface);
        const auto crossed = [&] {
            const auto one = [&](const Cloth_sample system) { return with<&metal_surface_properties::opacity>(system.lit(held.surface, whole.lean()), 1.0F); };
            return with<&metal_surface_properties::opacity>(phase_mixed(one(first), one(second), second.cover / whole.cover), optics.opacity);
        };
        return (supported ? whole.resolved() : whole).over(held, depth, metal::min(first.cover, second.cover) > 0.0F ? crossed() : optics);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMPOSITING]

static inline auto laid_in(const Surface_state ground, const Surface_state fibers, const Dual<2> amount) -> Surface_state {
    const float share = amount.value;
    const auto surface = phase_mixed(ground.surface, with<&metal_surface_properties::opacity>(fibers.surface, 1.0F), share);
    return fibers.with<&Surface_state::surface, &Surface_state::height, &Surface_state::coat, &Surface_state::element, &Surface_state::local_visibility>(surface,
        mix(ground.height, fibers.height, amount, 1.0F),
        mix(ground.coat, fibers.coat, amount, 1.0F),
        share > 0.5F ? fibers.element : ground.element,
        metal::mix(ground.local_visibility, fibers.local_visibility, share));
}

inline auto Cloth_sample::bedded(const Surface_state ground) const -> Surface_state {
    const float share = metal::saturate(cover);
    const Cloth_sample layer = cover > 1.0F ? resolved() : *this;
    const auto surface = phase_mixed(ground.surface, with<&metal_surface_properties::opacity>(lit(ground.surface), 1.0F), share);
    const Dual<2> rise = layer.raised(layer.height, 0.0F, ground.stock.differential(float3(layer.grade, 0.0F)));
    return ground.raised(rise).with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility>(
        surface, share > 0.5F ? element : ground.element, ground.local_visibility * metal::saturate(1.0F - share + layer.open));
}

// --- [SHELTER]

static inline auto fiber_horizon(const float gap, const float aperture) -> float { return safe_div(gap * gap, aperture * aperture + gap * gap); }

// --- [FILTERING]

template <uint Finest, typename Near, typename Far>
static inline auto sample_filtered_cloth(const Surface_location at, const float feature, const Near near, const Far far, const Dual<2> unresolved = 0.0F, const float aperture = 0.0F)
    -> decltype(far(0.0F)) {
    constexpr float resolved = 0.4F;
    const float width = at.footprint();
    const float2 lengths(metal::length(at.dx), metal::length(at.dy));
    const float2 wanted = lengths / metal::max(resolved * feature, FLT_MIN);
    const float2 samples = metal::max(wanted, safe_div(2.0F * lengths, float2(aperture)));
    const uint2 sides = uint2(metal::clamp(metal::ceil(samples), 1.0F, float(Finest)));
    const uint count = sides.x * sides.y;
    const float filtered = feature > 0.0F ? metal::smoothstep(0.7F, 1.0F, metal::max(wanted.x, wanted.y) / float(Finest)) : 1.0F;
    const Dual<2> distance = mix(filtered, 1.0F, unresolved);
    const auto close = [&] {
        const metal::float2x2 footprint(at.dx.xy / float(sides.x), at.dy.xy / float(sides.y));
        return fold(Steps<Finest * Finest>(count), decltype(far(0.0F)){}, [&](const uint tap, const decltype(far(0.0F)) sum) {
            const float2 shift = (float2(tap % sides.x, tap / sides.x) + 0.5F) / float2(sides) - 0.5F;
            return sum + near(at.point.xy + at.dx.xy * shift.x + at.dy.xy * shift.y, footprint);
        }) * ((1.0F - distance) / float(count));
    };
    const auto seen = distance.value < 1.0F ? close() : decltype(far(0.0F)){};
    return distance.value > 0.0F ? seen + far(width) * distance : seen;
}

// --- [LOOSE_FIBERS]

static inline auto laid_fibers(
    const Surface_state held, const Strand_sample sample, const material_fiber fiber, const float3 color, const float2 tangent, const float open, const float2 inclination = 0.0F) -> Surface_state {
    const float cover = sample.coverage();
    const Strand_texture detail = sample.texture;
    const Dual<2> rise = sample.height + detail.rise.field();
    const float2 grade = metric_relief(held.stock, rise).slope + inclination;
    const float2 way = tangent + safe_div(detail.drift, cover) * float2(-tangent.y, tangent.x);
    const float3 heading = safe_normalize(float3(way, metal::dot(way, grade)));
    const float3 facing = metal::normalize(float3(-grade, 1.0F));
    const float tone = safe_div(detail.tone, cover);
    const Cloth_sample laid = Cloth_sample::lying(fiber, color * metal::exp(tone), heading, facing, 0.0F, 0.5F * fiber.roundness * fiber.roundness, sample.element);
    const auto surface = phase_mixed(held.surface, laid.lit(held.surface), cover);
    return held.raised(rise + hidden(detail.spread)).with<&Surface_state::surface, &Surface_state::local_visibility>(surface, held.local_visibility * metal::mix(1.0F, open, cover));
}

#endif
