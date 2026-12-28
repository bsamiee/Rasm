#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "noise.h"

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ONE_KIND]

struct Mark_law {
    static constexpr constant float widest MEANING("Deviations past which no mark is drawn") = 2.5F;

    float size MEANING("Median length or diameter");
    float size_spread MEANING("Deviation of the logarithm of size") = 0.0F;
    float angle = 0.0F;
    float angle_spread MEANING("Deviation of the direction. Past 1 every direction up to it is as likely") = 0.0F;

    auto sized(const float draw) const -> float { return size * metal::exp(size_spread * metal::clamp(normal_quantile(draw), -widest, widest)); }

    auto turned(const float draw) const -> float { return angle + angle_spread * (angle_spread > 1.0F ? 2.0F * draw - 1.0F : metal::clamp(normal_quantile(draw), -widest, widest)); }

    auto mean_square() const -> float { return size * size * metal::exp(2.0F * size_spread * size_spread); }

    auto longest() const -> float { return size * metal::exp(widest * size_spread); }

    auto leaning(const float bent = 0.0F) const -> float { return metal::sin(metal::min(metal::abs(angle) + widest * angle_spread + bent, M_PI_2_F)); }
};

struct Mark_bursts {
    float clear MEANING("Share of the area left clear between bursts, 0 for marks spread evenly");
    float size MEANING("Size of a burst");

    auto strongest() const -> float {
        constexpr float ramped = 0.875F;
        return clear > 0.0F ? 1.0F / (ramped * (1.0F - clear)) : 1.0F;
    }

    auto operator()(const float2 site, const uint field) const -> float {
        constexpr float ramp = 0.25F;
        const auto level = [&] { return normal_survival(-gradient_noise(site / size, field) / noise_deviation); };
        return clear > 0.0F ? metal::saturate((level() - clear) / (ramp * (1.0F - clear))) * strongest() : 1.0F;
    }
};

// --- [SEARCH]

struct Strewn_mark {
    float2 apart MEANING("Way from the mark to the point");
    float2 site MEANING("Place of the mark on the whole field");
    uint key;
    float rank MEANING("Marks its cell must want for this one to be there. A higher density adds marks and moves none");
    bool near;
};

struct Strewn_marks {
    float2 place;
    float2 margin;
    float2 cell;
    int2 shift;
    Cell_window<2> window;
    uint slots;
    uint field;

    static auto cell_of(const float2 reach, const float least) -> float2 { return metal::exp2(metal::ceil(metal::log2(metal::max(2.0F * reach, least)))); }

    static auto around(const float2 place, const int2 shift, const float2 cell, const float2 margin, const float most, const uint crowd, const uint field) -> Strewn_marks {
        constexpr uint widest = 256U;
        const Cell_window<2> window = Cell_window<2>::between(int2(metal::floor((place - margin) / cell)), int2(metal::floor((place + margin) / cell)), widest);
        return {place, margin, cell, shift, window, uint(metal::clamp(metal::ceil(most * cell.x * cell.y), 0.0F, float(crowd))), field};
    }

    auto count() const -> uint { return window.count() * slots; }

    static auto mean_share(const float density, const float area, const float seen) -> float { return -expm1(-density * area) * (1.0F - seen); }

    auto wanted(const float density) const -> float { return density * cell.x * cell.y; }

    auto operator()(const uint step) const -> Strewn_mark {
        const uint slot = step % slots;
        const int2 beside = window[step / slots];
        const int2 whole = beside + shift;
        const uint4 words = pcg(uint4(uint2(whole), slot, field));
        const float4 where = unit_draws(words);
        const float2 apart = place - (float2(beside) + where.xy) * cell;
        return {apart, (float2(whole) + where.xy) * cell, words.w, float(slot) + where.z, metal::all(metal::abs(apart) < margin)};
    }
};

// --- [PATHS]

struct Path_touch {
    float squared MEANING("Square of the distance to the path, infinite before any segment") = INFINITY;
    float aside = 0.0F;
    float side MEANING("1 left of the path, -1 right of it") = 1.0F;
    float run MEANING("Way along the path to the nearest place") = 0.0F;
    float share MEANING("Share of its segment before that place") = 0.0F;
    uint segment = 0U;
    float2 offset MEANING("Way from that place to the point") = float2(0.0F);
    float2 heading = float2(1.0F, 0.0F);

    auto against(const float2 at, const float3 from, const float3 to, const uint index) const -> Path_touch {
        constexpr float level = 0x1p-12F;
        const float2 edge = to.xy - from.xy;
        const float2 reach = at - from.xy;
        const float span = metal::length_squared(edge);
        const float along = metal::saturate(safe_div(metal::dot(reach, edge), span));
        const float2 beside = reach - along * edge;
        const float found = metal::length_squared(beside);
        const float inverse = metal::rsqrt(metal::max(span, FLT_MIN));
        const float turned = wedge(edge, reach) * inverse;
        const bool nearer = found < squared * (1.0F - level) || (found <= squared * (1.0F + level) && metal::abs(turned) > aside);
        return nearer && span > 0.0F ? Path_touch{found, metal::abs(turned), turned < 0.0F ? -1.0F : 1.0F, metal::mix(from.z, to.z, along), along, index, beside, edge * inverse} : *this;
    }
};

#endif
