#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/image_pair.h"
#include "graphics/effects/transitions/planes.h"
#include "graphics/shading/hash.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Drape_point {
    float2 place;
    float2 tangent;
    float width;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto bessel(const uint order, const float argument) -> float {
    constexpr uint terms = 7U;
    const float half_argument = 0.5F * argument;
    const float first = fold(0U, order, 1U, 1.0F, [&](const uint index, const float held) { return held * half_argument / float(index + 1U); });
    return fold(1U, terms, 1U, float2(first), [&](const uint index, const float2 held) {
        const float term = -held.y * half_argument * half_argument / float(index * (index + order));
        return float2(held.x + term, term);
    }).x;
}

// --- [FOLDS]

struct Meander {
    float amplitude;

    static auto gathered(const float share) -> Meander {
        const float start = 2.0F * metal::sqrt(2.0F * metal::max(1.0F - metal::sqrt(metal::min(share, 1.0F)), 0.0F));
        return {fold(0U, 2U, 1U, start, [&](const uint, const float held) { return held + safe_div(bessel(0U, held) - share, bessel(1U, held)); })};
    }

    auto operator()(const float along) const -> Drape_point {
        const float phase = math_tau * along;
        const auto wave = [&](const uint order, const float shape) { return bessel(order, amplitude) * shape / float(order); };
        const float across = bessel(0U, amplitude) * along + M_1_PI_F * (wave(2U, metal::sin(2.0F * phase)) + wave(4U, metal::sin(4.0F * phase)));
        const float height = M_1_PI_F * (wave(1U, 1.0F - metal::cos(phase)) + wave(3U, 1.0F - metal::cos(3.0F * phase)));
        return {float2(across, height), bearing(amplitude * metal::sin(phase)), 1.0F};
    }
};

struct Drape {
    float folds;
    float irregularity;
    float share;
    float start;
    uint field;

    auto bound(const float index) const -> float2 {
        constexpr float2 widest(0.7F, 0.3F);
        const bool inner = index > 0.0F && index < folds;
        const float2 draw = inner ? irregularity * widest * (unit_draws(int4(int(index), 0, 0, 0), field).xy - 0.5F) : float2(0.0F);
        const float material = (index + draw.x) / folds;
        return float2(material, start + share * (material + (1.0F - share) * draw.y / folds));
    }

    auto operator()(const float along) const -> Drape_point {
        const float index = metal::clamp(metal::floor(along * folds), 0.0F, folds - 1.0F);
        const float home = index - float(along < bound(index).x) + float(along >= bound(index + 1.0F).x && index + 1.0F < folds);
        const float2 low = bound(home);
        const float2 size = bound(home + 1.0F) - low;
        const Drape_point point = Meander::gathered(size.y / size.x)((along - low.x) / size.x);
        return {float2(low.y, 0.0F) + point.place * size.x, point.tangent, size.x};
    }
};

// --- [TRANSITION]

template <typename Pictures>
inline auto shader_cloth_transition::operator()(const Transition_location at, const Pictures pictures) const -> float4 {
    constexpr float samples_per_fold = 12.0F;
    constexpr uint most_samples = 40U;
    constexpr float highest_fold = 1.4F * M_1_PI_F;
    const float2 drawn = bearing(angle);
    const float2 hanging = float2(-drawn.y, drawn.x) * (drawn.x < 0.0F ? -1.0F : 1.0F);
    const Eye_ray sight = Eye_ray::through(at, perspective, at.jitter);
    const Lamp lamp = Lamp::of(light);
    const float2 half_size(metal::dot(metal::abs(drawn), at.half_size()), metal::dot(metal::abs(hanging), at.half_size()));
    const bool parted = leaves > 1U;
    const float sense = parted && metal::dot(sight.point, drawn) < 0.0F ? -1.0F : 1.0F;
    const float2 heading = sense * drawn;
    const float size = parted ? half_size.x : 2.0F * half_size.x;
    const float origin = parted ? 0.0F : -half_size.x;
    const float down = metal::saturate(0.5F + 0.5F * metal::dot(sight.point, hanging) / half_size.y);
    const float opened = at.progress * (1.0F - metal::min(4.0F * sway / size, 1.0F) * down * down * (1.0F - at.progress));
    const Drape drape{metal::max(metal::floor(folds / float(leaves)), 1.0F), irregularity, metal::max(1.0F - opened, 1.0F / fullness), opened, branch(frame.seed, parted && sense < 0.0F ? 1U : 0U)};
    const float deepest = highest_fold / drape.folds * metal::sqrt(1.0F - drape.share);
    const float2 beneath((metal::dot(sight.point, heading) - origin) / size, metal::dot(sight.rising().xy, heading));
    const auto gap = [&](const Drape_point point) { return point.place.x - beneath.x - beneath.y * point.place.y; };
    const auto rate = [&](const Drape_point point) { return point.tangent.x - beneath.y * point.tangent.y; };
    const float2 ends = (beneath.x + beneath.y * float2(0.0F, deepest) - drape.start) / drape.share;
    const float slack = 0.75F * (1.0F - drape.share) / drape.folds;
    const float low = metal::max(metal::min(ends.x, ends.y) - slack, 0.0F);
    const float high = metal::min(metal::max(ends.x, ends.y) + slack, 1.0F);
    const uint steps = high > low ? metal::min(uint(metal::ceil((high - low) * drape.folds * samples_per_fold)), most_samples) : 0U;
    const float stride = (high - low) / float(metal::max(steps, 1U));
    const float3 found = fold(0U, steps, 1U, float3(gap(drape(low)), -1.0F, -1.0F), [&](const uint index, const float3 held) {
        const float first = low + float(index) * stride;
        const float after = gap(drape(first + stride));
        const auto crossed = [&] {
            const float root = fold(0U, 3U, 1U, first + stride * held.x / (held.x - after), [&](const uint, const float along) {
                const Drape_point point = drape(along);
                return metal::clamp(along - safe_div(gap(point), rate(point)), first, first + stride);
            });
            const float height = drape(root).place.y;
            return height > held.z ? float3(after, root, height) : float3(after, held.yz);
        };
        return held.x * after <= 0.0F && held.x != after ? crossed() : float3(after, held.yz);
    });
    const auto hung = [&] {
        constexpr float edge_on = 0.05F;
        const Drape_point point = drape(found.y);
        const float turned = metal::copysign(metal::max(metal::abs(rate(point)), edge_on), rate(point));
        const auto step = [&](const float2 offset) { return (heading * (metal::dot(offset, heading) / turned) + hanging * metal::dot(offset, hanging)) * at.pixel / at.extent; };
        const metal::float2x2 steps_across(step(float2(1.0F, 0.0F)), step(float2(0.0F, 1.0F)));
        const float2 source = heading * (origin + found.y * size) + hanging * metal::dot(sight.at(point.place.y * size).xy, hanging);
        const float3 front(-point.tangent.y * heading, point.tangent.x);
        const float groove = 0.5F * point.width * drape.share;
        const float sky = groove / metal::length(float2(groove, metal::max(deepest - point.place.y, 0.0F)));
        return lit(light, pictures.first(at.frame_uv(source) - steps_across * at.jitter, steps_across), front.z < 0.0F ? -front : front, sight.toward(), 1.0F, metal::mix(1.0F, sky, light.shadow));
    };
    const auto bared = [&] {
        const float height = 0.5F * deepest * size;
        const float along = (metal::dot(sight.point + lamp.slide() * height, heading) - origin) / size - drape.start;
        const float shade = lamp.shaded(metal::min(along, drape.share - along) * size, height / metal::max(lamp.direction.z, FLT_EPSILON), at.step().y + 0.5F * height);
        return dimmed(printed(at, perspective, [](const Eye_ray eye) { return eye.point; }, pictures.second), shade);
    };
    return found.y >= 0.0F ? hung() : bared();
}

#endif
