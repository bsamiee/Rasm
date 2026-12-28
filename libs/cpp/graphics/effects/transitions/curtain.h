#pragma once

#ifdef __METAL_VERSION__

#include "exposure.h"
#include "fronts.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "scene.h"
#include "solids.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Drape_point {
    float2 place;
    float2 tangent;
};

struct Meander {
    float share;
    float amplitude;
    float4 waves;

    static auto gathered(const float share) -> Meander {
        const float start = 2.0F * metal::sqrt(2.0F * metal::max(1.0F - metal::sqrt(metal::min(share, 1.0F)), 0.0F));
        const float amplitude = fold(Steps<2U>(), start, [&](const uint, const float held) { return held + safe_div(bessel<0U>(held) - share, bessel<1U>(held)); });
        return {share, amplitude, M_1_PI_F * float4(bessel<1U>(amplitude), bessel<2U>(amplitude), bessel<3U>(amplitude), bessel<4U>(amplitude)) / float4(1.0F, 2.0F, 3.0F, 4.0F)};
    }

    auto crest() const -> float { return 2.0F * (waves.x + waves.z); }

    auto operator()(const float along) const -> Drape_point {
        const float2 phase = bearing(math_tau * along);
        const float2 twice(2.0F * phase.x * phase.x - 1.0F, 2.0F * phase.x * phase.y);
        const float across = share * along + waves.y * twice.y + 2.0F * waves.w * twice.x * twice.y;
        return {float2(across, waves.x * (1.0F - phase.x) + waves.z * (1.0F - phase.x * (2.0F * twice.x - 1.0F))), bearing(amplitude * phase.y)};
    }
};

struct Pleat {
    float2 low;
    float2 size;
    Meander curve;

    auto operator()(const float along) const -> Drape_point {
        const Drape_point point = curve(along);
        return {float2(low.y, 0.0F) + point.place * size.x, point.tangent};
    }
};

struct Drape {
    float folds;
    float width_spread;
    float place_spread;
    float share;
    float start;
    uint field;

    static auto of(const effect_transition_curtain& settings, const float opened, const uint field) -> Drape {
        constexpr float widest_width = 0.7F;
        constexpr float widest_place = 0.3F;
        return {
            metal::max(metal::floor(settings.folds / float(settings.leaves)), 1.0F),
            settings.irregularity * widest_width,
            settings.irregularity * widest_place,
            metal::max(1.0F - opened, 1.0F / settings.fullness),
            opened,
            field
        };
    }

    auto bound(const float index) const -> float2 {
        const float inner = float(index > 0.0F && index < folds);
        const float2 draw = inner * float2(width_spread, place_spread) * (unit_draws(int4(int(index), 0, 0, 0), field).xy - 0.5F);
        const float material = (index + draw.x) / folds;
        return float2(material, start + share * (material + (1.0F - share) * draw.y / folds));
    }

    auto pleat(const float index) const -> Pleat {
        const float2 low = bound(index);
        const float2 size = bound(index + 1.0F) - low;
        return {low, size, Meander::gathered(size.y / size.x)};
    }

    auto highest() const -> float { return M_2_PI_F * (1.0F + width_spread) / folds; }

    auto crest() const -> float { return M_2_PI_F * metal::sqrt(1.0F - share) / folds; }

    auto pleats(const float2 beneath) const -> float2 {
        constexpr float overhang = 0.25F * M_1_PI_F;
        const float2 crossed = folds * (beneath.x + beneath.y * float2(0.0F, crest() * (1.0F + width_spread)) - start) / share;
        const float slack = (1.0F - share) * (0.5F * place_spread + overhang * (1.0F + width_spread) / share) + 0.5F * width_spread;
        return metal::floor(float2(metal::max(metal::min(crossed.x, crossed.y) - slack, 0.0F), metal::min(metal::max(crossed.x, crossed.y) + slack, folds - 1.0F)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Pictures>
[[gnu::always_inline]] static inline auto drawn(const effect_transition_scene& scene, const effect_transition_curtain& settings, const Transition_location at, const Pictures pictures) -> float4 {
    const effect_transition_light& light = scene.light;
    constexpr uint most_pleats = 16U;
    constexpr uint samples = 12U;
    const float2 drawn = bearing(settings.angle);
    const float2 hanging = float2(-drawn.y, drawn.x) * metal::copysign(1.0F, drawn.x);
    const float2 seen = at.point() + at.jitter * at.step();
    const float2 half_size = extent_along(drawn, at.half_size());
    const bool parted = settings.leaves > 1U;
    const float sense = parted && metal::dot(seen, drawn) < 0.0F ? -1.0F : 1.0F;
    const float2 heading = sense * drawn;
    const float size = parted ? half_size.x : 2.0F * half_size.x;
    const float origin = parted ? 0.0F : -half_size.x;
    const float down = metal::saturate(0.5F + 0.5F * metal::dot(seen, hanging) / half_size.y);
    const float opened = at.progress * (1.0F - metal::min(4.0F * settings.sway / size, 1.0F) * down * down * (1.0F - at.progress));
    const Drape drape = Drape::of(settings, opened, branch(scene.frame.seed, sense < 0.0F ? 1U : 0U));
    const Eye_ray sight = Eye_ray::through(scene, at, drape.highest() * size);
    const float2 beneath((metal::dot(seen, heading) - origin) / size, metal::dot(sight.rising().xy, heading));
    const auto rate = [&](const Drape_point point) { return point.tangent.x - beneath.y * point.tangent.y; };
    const float2 ends = drape.pleats(beneath);
    const float3 found = fold(Steps<most_pleats>(ends.y - ends.x + 1.0F), float3(-1.0F), [&](const uint offset, const float3 highest) {
        const float index = ends.x + float(offset);
        const Pleat pleat = drape.pleat(index);
        const auto gap = [&](const Drape_point point) { return (point.place.x - beneath.x - beneath.y * point.place.y) / pleat.size.x; };
        return fold(Steps<samples>(), float4(highest, gap(pleat(0.0F))), [&](const uint sample, const float4 held) {
            const float2 span = float2(uint2(sample, sample + 1U)) / float(samples);
            const float after = gap(pleat(span.y));
            const auto crossed = [&] {
                const float root = fold(Steps<3U>(), metal::mix(span.x, span.y, held.w / (held.w - after)), [&](const uint, const float along) {
                    const Drape_point point = pleat(along);
                    return metal::clamp(along - safe_div(gap(point), rate(point)), span.x, span.y);
                });
                const float height = pleat(root).place.y;
                return height > held.x ? float3(height, root, index) : held.xyz;
            };
            return float4(held.w * after <= 0.0F && held.w != after ? crossed() : held.xyz, after);
        }).xyz;
    });
    const auto hung = [&]() -> Sheet_layer {
        constexpr float edge_on = 0.05F;
        const Pleat pleat = drape.pleat(found.z);
        const Drape_point point = pleat(found.y);
        const float turned = metal::copysign(metal::max(metal::abs(rate(point)), edge_on), rate(point));
        const auto step = [&](const float2 offset) { return (heading * (metal::dot(offset, heading) / turned) + hanging * metal::dot(offset, hanging)) * at.pixel / at.extent; };
        const metal::float2x2 steps(step(float2(1.0F, 0.0F)), step(float2(0.0F, 1.0F)));
        const float2 source = heading * (origin + (pleat.low.x + found.y * pleat.size.x) * size) + hanging * metal::dot(sight.at(point.place.y * size).xy, hanging);
        const float3 front(-point.tangent.y * heading, point.tangent.x);
        const float groove = 0.5F * pleat.size.y;
        const float sky = groove / metal::length(float2(groove, metal::max(pleat.curve.crest() * pleat.size.x - point.place.y, 0.0F)));
        const Sheet_view seen{
            .normal = front.z < 0.0F ? -front : front,
            .ways = sheet_ways(heading, float3(heading * point.tangent.x, point.tangent.y), float3(-heading.y, heading.x, 0.0F)),
            .toward = sight.toward(),
            .reverse = front.z < 0.0F,
            .opacity = 1.0F - left(scene.camera.dissolve, at.progress),
            .sky = metal::mix(1.0F, sky, light.shadow)
        };
        return sheet_layer(scene, at, at.frame_uv(source) - steps * at.jitter, steps, seen, pictures);
    };
    const Sheet_layer sheet = found.x >= 0.0F ? hung() : Sheet_layer{};
    const auto behind = [&] {
        const Lamp lamp = Lamp::leaving(light, at.progress);
        const float height = 0.5F * drape.crest() * size;
        const float along = (metal::dot(seen + lamp.slide(height), heading) - origin) / size - drape.start;
        const float shade = lamp.shaded(metal::min(along, drape.share - along) * size, lamp.travel(height), at.step().y + 0.5F * height);
        const auto second = [&](const float2 uv, const metal::float2x2 steps) { return pictures.second(uv + sheet.beyond, steps); };
        return bared(scene, at, printed(at, sight.perspective, [](const Eye_ray eye) { return eye.point; }, second), sheet.left * shade);
    };
    return sheet.open() ? sheet.over(behind()) : sheet.color;
}

#endif
