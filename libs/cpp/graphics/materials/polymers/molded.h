#pragma once

#include "../organic/hide.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_granule_colors = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_polymer {
    simd_float4 color MEANING("Color of the filled body, linear Rec.709, and the share of light that scatters inside it");
    simd_float4 radius MEANING("Mean free path of that light per channel in meters");
    simd_float4 tint MEANING("Color light reaches after the depth, linear Rec.709, and the share of light that crosses the body");
    simd_float4 cloudiness MEANING("Scattering of that light per channel over the depth");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance inside the body after which light has the tint");
    float abbe PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Abbe number of the body, 0 for no dispersion") USUAL(25.0F, 60.0F);
    float ior PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Index of refraction") USUAL(1.4F, 1.6F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a polished mold leaves");
    STAGE
} material_polymer;

typedef struct material_cavities {
    float size PARAMETER(parameter_unit_meter, 0.000001F, 1.0F, "Median diameter of the largest cavities");
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the diameter over its median");
    float density PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Mean number of cavities over a point in each generation");
    float depth PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Depth over the radius, 1 for a round bubble and little for a crater, a boss below 0");
    float cut PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the face cuts cavities anywhere between pole and pole, all at the middle at 0");
    float stretch PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Length over width of a cavity");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of that length");
    uint32_t generations PARAMETER(parameter_unit_one, 0U, 5U, "Sizes of cavity, 0 for a solid face");
    float ratio PARAMETER(parameter_unit_one, 0.1F, 0.9F, "Size of each generation over the one before");
    uint32_t seed MEANING("Draw of the cavities");
} material_cavities;

typedef struct material_erosion {
    float grade PARAMETER(parameter_unit_one, 0.0F, 45.0F, "VDI 3400 number of the eroded mold, 20 more for ten times the roughness, 0 for a polished one") USUAL(12.0F, 45.0F);
    float breadth PARAMETER(parameter_unit_one, 5.0F, 200.0F, "Width of a crater over the mean roughness") USUAL(20.0F, 60.0F);
    uint32_t seed MEANING("Draw of the sparks");
    STAGE
} material_erosion;

typedef struct material_etching {
    float pitch PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Distance between islands of the resist") USUAL(0.0002F, 0.003F);
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the mold the acid reached, 0 for none");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth of the bite, which stands up on the part") USUAL(0.00001F, 0.0002F);
    float undercut PARAMETER(parameter_unit_one, 0.01F, 4.0F, "Width of a wall over its depth");
    uint32_t seed MEANING("Draw of the resist");
    STAGE
} material_etching;

typedef struct material_bosses {
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between bosses along a row and between rows") USUAL(0.002F, 0.04F);
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Half the length and width of a boss");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in bosses");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the rows");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of a corner seen from the front");
    float height PARAMETER(parameter_unit_meter, -0.1F, 0.1F, "Height of a boss, a dimple below 0 and none at 0");
    float draft PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Width of the sloping side");
    STAGE
} material_bosses;

typedef struct material_molding {
    packed_float2 gate PARAMETER(parameter_unit_meter, -10.0F, 10.0F, "Place the melt entered the mold");
    float surge PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance the front moved between two stalls, 0 for an even flow") USUAL(0.002F, 0.03F);
    float dulling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a stalled front adds");
    float ripple PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Height of the marks it leaves");
    float rib PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between ribs behind the face, 0 for none");
    float rib_width PARAMETER(parameter_unit_meter, 0.0001F, 0.1F, "Width of the hollow over a rib");
    float sink PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth the face sinks over a rib as it cools") USUAL(0.00001F, 0.0002F);
    float parting PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between parting lines of the mold, 0 for none");
    float flash PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of the plastic squeezed into a parting line");
    float mismatch PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Step between the two halves");
    float gap PARAMETER(parameter_unit_meter, 0.00001F, 0.01F, "Width of the line");
    uint32_t seed MEANING("Draw of the shot");
    STAGE
} material_molding;

typedef struct material_granules {
    material_creases bed MEANING("Network of the pressed granules, none at a depth of 0");
    simd_float4 colors MEANING("Colors of granules, linear Rec.709, and the share each takes, the body keeping the rest")[material_granule_colors];
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of tone between granules");
    uint32_t seed MEANING("Draw of the mix");
    STAGE
} material_granules;

typedef struct material_foaming {
    material_cavities cells;
    float skin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a closed skin levels the cells at the face");
    float glow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color light gathers deep in a cell over that of the cut walls, 0 for walls alone");
    STAGE
} material_foaming;

typedef struct material_bloom {
    simd_float4 color MEANING("Color of the wax or sulfur that rose to the face, linear Rec.709");
    float cover PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face under it, 0 for none");
    float patch PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance between thick places");
    float contrast PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Contrast between thick and bare places");
    uint32_t seed MEANING("Draw of the film");
    STAGE
} material_bloom;

typedef struct material_molded {
    material_polymer body;
    material_granules granules;
    material_foaming foam;
    material_emboss grain MEANING("Skin or cloth copied into the mold");
    material_etching etching;
    material_erosion erosion;
    material_bosses bosses;
    material_molding molding;
    material_bloom bloom;
    STAGE
} material_molded;

#ifdef __METAL_VERSION__

struct Cavity_sample {
    Dual<2> height;
    float depth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [BODY]

inline auto material_polymer::operator()(const Surface_state held) const -> Surface_state {
    auto surface = held.surface;
    surface.base = float4(color.rgb, 1.0F);
    surface.subsurface = color;
    surface.subsurface_radius = radius;
    surface.transmission = tint;
    surface.transmission_depth = depth;
    surface.scattering = cloudiness;
    surface.dispersion = abbe;
    surface.ior = ior;
    surface.roughness = roughness;
    return held.with<&Surface_state::surface>(surface);
}

// --- [CAVITIES]

static inline auto carved(const material_cavities set, const Surface_location at) -> Cavity_sample {
    constexpr float rim = 0.02F;
    const float pixel = at.footprint();
    const Strand_guide axes = straight_guide(at, set.turn);
    return fold(0U, set.generations, 1U, Cavity_sample{Dual<2>(), 0.0F}, [&](const uint generation, const Cavity_sample held) {
        const float radius = 0.5F * set.size * metal::powr(set.ratio, float(generation));
        const float2 reach = radius * (1.0F + set.size_spread) * float2(metal::sqrt(set.stretch), metal::rsqrt(set.stretch));
        const float mean = M_PI_F * radius * radius * (1.0F + set.size_spread * set.size_spread / 3.0F) * (1.0F - set.cut / 3.0F);
        const float count = set.density * 4.0F * reach.x * reach.y / mean;
        const uint members = uint(metal::ceil(count));
        const float visible = noise_visibility(0.5F * pixel / radius);
        const uint field = branch(set.seed, generation);
        const float2 place = float2(axes.along.value, axes.across.value) / (2.0F * reach);
        const float2 first = metal::floor(place - 0.5F);
        const auto nearest = [&](const uint index, const Cavity_sample sum) {
            const int2 cell = int2(first) + int2(int(index & 1U), int((index >> 1U) & 1U));
            const uint4 words = hashed(int4(cell, int(index >> 2U), 0), field);
            const float4 draw = unit_draws(words);
            const float4 form = unit_draws(pcg(words));
            const float size = radius * (1.0F + set.size_spread * (2.0F * draw.z - 1.0F));
            const float offset = set.cut * (2.0F * draw.w - 1.0F);
            const Dual<2> x = (axes.along - (float(cell.x) + draw.x) * 2.0F * reach.x) * (metal::rsqrt(set.stretch) / size);
            const Dual<2> y = (axes.across - (float(cell.y) + draw.y) * 2.0F * reach.y) * (metal::sqrt(set.stretch) / size);
            const Dual<2> within = 1.0F - (x * x + y * y);
            const auto sunk = [&] {
                const Dual<2> bowl = sqrt(within + rim) + -(metal::abs(offset) + metal::sqrt(rim)) * metal::sign(offset);
                const Dual<2> hollow = max(bowl, 0.0F) * (size * set.depth);
                return metal::abs(hollow.value) > sum.depth ? Cavity_sample{-hollow, metal::abs(hollow.value)} : sum;
            };
            return form.x * float(members) < count && within.value > offset * offset * float(offset > 0.0F) ? sunk() : sum;
        };
        const Cavity_sample found = visible > 0.0F ? fold(0U, 4U * members, 1U, Cavity_sample{Dual<2>(), 0.0F}, nearest) : Cavity_sample{Dual<2>(), 0.0F};
        Dual<2> height = found.height * visible;
        height.slope_variance = 2.0F * set.depth * set.depth * metal::saturate(set.density) * (1.0F - visible * visible) * pixel * pixel;
        return Cavity_sample{held.height + height, held.depth + found.depth * visible};
    });
}

// --- [MOLD]

inline auto material_erosion::operator()(const Surface_state held) const -> Surface_state {
    constexpr float overlap = 2.5F;
    constexpr float mean_over_depth = 0.17F;
    const float roughness = 1.0E-7F * metal::exp2(grade * (M_LOG2E_F * M_LN10_F / 20.0F));
    const float size = breadth * roughness;
    const material_cavities craters{.size = size, .size_spread = 0.4F, .density = overlap, .depth = -2.0F * roughness / (mean_over_depth * size), .stretch = 1.0F, .generations = 2U, .ratio = 0.5F, .seed = seed};
    return grade > 0.0F ? held.raised(carved(craters, held.stock).height) : held;
}

inline auto material_etching::operator()(const Surface_state held) const -> Surface_state {
    const auto bitten = [&] {
        constexpr float deviation = 0.28F;
        const float pixel = held.stock.footprint();
        const float visible = noise_visibility(pixel / pitch);
        const float4 coarse = gradient_noise_slope(held.stock.point / pitch, branch(seed, 1U));
        const float4 fine = gradient_noise_slope(held.stock.point * (2.17F / pitch), branch(seed, 2U));
        const float3 climb = (coarse.xyz + 0.5F * 2.17F * fine.xyz) / pitch;
        const Dual<2> level(coarse.w + 0.5F * fine.w - deviation * normal_quantile(metal::clamp(1.0F - share, FLT_EPSILON, 1.0F - FLT_EPSILON)), held.stock.differential(climb));
        const float inverse = metal::rsqrt(metal::length_squared(climb) + 1.0F / (pitch * pitch));
        Dual<2> rise = coverage(-(level * inverse), undercut * depth) * (depth * visible);
        rise.slope_variance += depth / (undercut * pitch) * (1.0F - visible * visible) * pixel * pixel;
        return held.raised(rise);
    };
    return share > 0.0F ? bitten() : held;
}

inline auto material_bosses::operator()(const Surface_state held) const -> Surface_state {
    const auto formed = [&] {
        const Strand_guide rows = straight_guide(held.site, turn);
        const float row = metal::floor(rows.across.value / pitch[1]);
        const float shift = metal::fract(stagger * row);
        const Dual<2> x = abs(rows.along - (metal::floor(rows.along.value / pitch[0] - shift) + shift + 0.5F) * pitch[0]) - (extent[0] - corner);
        const Dual<2> y = abs(rows.across - (row + 0.5F) * pitch[1]) - (extent[1] - corner);
        const Dual<2> outside = length(max(x, 0.0F), max(y, 0.0F)) + min(max(x, y), 0.0F) - corner;
        return held.raised(coverage(outside + 0.5F * draft, draft) * height).with<&Surface_state::edge>(outside);
    };
    return height != 0.0F ? formed() : held;
}

inline auto material_molding::operator()(const Surface_state held) const -> Surface_state {
    const Surface_location at = held.site;
    const auto stalled = [&](const Surface_state shot) {
        const Strand_guide spread = round_guide(at, float2(gate));
        const Wander strayed = wander(at.point, 8.0F * surge, 0.7F, 1.0F, metal::max(at.footprint(), 0.2F * surge), branch(seed, 1U));
        const Dual<2> front = (spread.across + Dual<2>(2.0F * surge * strayed.shift.x, 2.0F * surge * at.differential(wandered_climb(strayed, 0)))) * (1.0F / surge);
        const float phase = math_tau * front.value;
        const Dual<2> wave = front.mapped(metal::cos(phase), -math_tau * metal::sin(phase));
        const float stall = metal::saturate(0.5F + 0.5F * wave.value + strayed.shift.w);
        auto surface = shot.surface;
        surface.roughness = metal::mix(surface.roughness, 1.0F, dulling * stall * stall);
        return shot.raised(wave * ripple).with<&Surface_state::surface>(surface);
    };
    const auto sunken = [&](const Surface_state shot) {
        const Dual<2> x = plane_axis(at, float2(1.0F, 0.0F));
        const Dual<2> from = (x - (metal::floor(x.value / rib) + 0.5F) * rib) * (1.0F / rib_width);
        return shot.raised(exp(-(from * from)) * -sink);
    };
    const auto parted = [&](const Surface_state shot) {
        const Dual<2> y = plane_axis(at, float2(0.0F, 1.0F));
        const Dual<2> from = y - (metal::floor(y.value / parting) + 0.5F) * parting;
        const Dual<2> near = from * (1.0F / gap);
        const float ragged = 1.0F + 0.8F * wander(at.point, 6.0F * gap, 0.6F, 1.0F, at.footprint(), branch(seed, 2U)).shift.x;
        return shot.raised(exp(-(near * near)) * (flash * ragged) + coverage(from, gap) * mismatch * (1.0F - metal::smoothstep(0.1F * parting, 0.45F * parting, metal::abs(from.value))));
    };
    const Surface_state flowed = surge > 0.0F ? stalled(held) : held;
    const Surface_state cooled = rib > 0.0F ? sunken(flowed) : flowed;
    return parting > 0.0F ? parted(cooled) : cooled;
}

// --- [FILLING]

inline auto material_granules::operator()(const Surface_state held) const -> Surface_state {
    const auto pressed = [&] {
        const Surface_location at = held.stock;
        const Creased found = creased(bed, level_frame(at), at, 1.0F, branch(seed, 1U));
        const float4 draw = unit_draws(pcg(uint4(found.element, seed, 0U, 0U)));
        const float seen = noise_visibility(at.footprint() / metal::min(bed.pitch[0], bed.pitch[1]));
        const auto mixed = fold(0U, uint(material_granule_colors), 1U, float4(held.surface.base.rgb, draw.x), [&](const uint index, const float4 sum) {
            return sum.w >= 0.0F && sum.w < colors[index].a ? float4(colors[index].rgb, -1.0F) : float4(sum.rgb, sum.w - colors[index].a);
        });
        const auto mean = fold(0U, uint(material_granule_colors), 1U, held.surface.base.rgb, [&](const uint index, const float3 sum) { return sum + colors[index].a * (colors[index].rgb - held.surface.base.rgb); });
        const float3 color = metal::mix(mean, mixed.rgb * metal::exp(shade * (2.0F * draw.y - 1.0F)), seen);
        auto surface = held.surface;
        surface.base.rgb = color;
        surface.subsurface.rgb = color;
        return held.raised(found.height).with<&Surface_state::surface, &Surface_state::pores, &Surface_state::edge, &Surface_state::element>(surface, metal::max(held.pores, found.openness), found.wall, found.element);
    };
    return bed.depth != 0.0F ? pressed() : held;
}

inline auto material_foaming::operator()(const Surface_state held) const -> Surface_state {
    const auto opened = [&] {
        const Cavity_sample found = carved(cells, held.stock);
        const float buried = 1.0F - metal::exp(-3.0F * found.depth / cells.size);
        const float3 gathered = metal::powr(held.surface.base.rgb, 1.0F + 2.0F * glow * buried);
        auto surface = held.surface;
        surface.base.rgb = gathered;
        surface.subsurface.rgb = gathered;
        return held.raised(found.height * (1.0F - skin)).with<&Surface_state::surface, &Surface_state::pores>(surface, metal::max(held.pores, buried * (1.0F - skin)));
    };
    return cells.generations > 0U ? opened() : held;
}

inline auto material_bloom::operator()(const Surface_state held) const -> Surface_state {
    const auto risen = [&] {
        const float uneven = wander(held.site.point, patch, 0.5F, 1.0F, held.site.footprint(), branch(seed, 1U)).shift.x;
        const float share = metal::saturate(cover * (1.0F + contrast * uneven));
        auto wax = held.surface;
        wax.base = float4(color.rgb, 1.0F);
        wax.roughness = 0.9F;
        wax.ior = 1.45F;
        return held.replaced(wax, share, held.constituent).with<&Surface_state::deposit>(share);
    };
    return cover > 0.0F ? risen() : held;
}

// --- [MOLDED]

inline auto material_molded::operator()(const Surface_state held) const -> Surface_state {
    return held >> body >> granules >> foam >> grain >> etching >> erosion >> bosses >> molding >> bloom;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_polymer material_polymer_abs_white = {.color = {0.55F, 0.56F, 0.55F, 0.4F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.53F, .roughness = 0.12F};
PRESET material_polymer material_polymer_abs_black = {.color = {0.018F, 0.018F, 0.019F, 0.0F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.53F, .roughness = 0.33F};
PRESET material_polymer material_polymer_polypropylene = {.color = {0.03F, 0.03F, 0.032F, 0.1F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.49F, .roughness = 0.38F};
PRESET material_polymer material_polymer_vinyl = {.color = {0.045F, 0.04F, 0.036F, 0.05F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.54F, .roughness = 0.42F};
PRESET material_polymer material_polymer_acrylic = {.color = {0.8F, 0.8F, 0.8F, 0.0F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {0.96F, 0.985F, 0.98F, 1.0F}, .depth = 0.05F, .abbe = 58.0F, .ior = 1.491F, .roughness = 0.02F};
PRESET material_polymer material_polymer_polycarbonate = {.color = {0.8F, 0.8F, 0.8F, 0.0F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {0.93F, 0.96F, 0.97F, 1.0F}, .depth = 0.01F, .abbe = 30.0F, .ior = 1.585F, .roughness = 0.2F};
PRESET material_polymer material_polymer_silicone = {.color = {0.72F, 0.71F, 0.68F, 0.9F}, .radius = {0.004F, 0.0032F, 0.0026F, 0.0F}, .tint = {0.88F, 0.87F, 0.82F, 0.25F}, .cloudiness = {0.5F, 0.5F, 0.5F, 0.0F}, .depth = 0.004F, .abbe = 0.0F, .ior = 1.41F, .roughness = 0.42F};
PRESET material_polymer material_polymer_polyethylene = {.color = {0.62F, 0.63F, 0.63F, 0.6F}, .radius = {0.0015F, 0.0013F, 0.0012F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.52F, .roughness = 0.3F};
PRESET material_polymer material_polymer_natural_rubber = {.color = {0.022F, 0.022F, 0.023F, 0.0F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.52F, .roughness = 0.5F};
PRESET material_polymer material_polymer_styrene_butadiene = {.color = {0.026F, 0.026F, 0.027F, 0.0F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.52F, .roughness = 0.45F};
PRESET material_polymer material_polymer_epdm_red = {.color = {0.26F, 0.052F, 0.03F, 0.0F}, .radius = {0.0008F, 0.0006F, 0.0005F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.5F, .roughness = 0.75F};
PRESET material_polymer material_polymer_polystyrene = {.color = {0.86F, 0.87F, 0.87F, 0.8F}, .radius = {0.002F, 0.002F, 0.002F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.55F, .roughness = 0.55F};
PRESET material_polymer material_polymer_polyurethane = {.color = {0.72F, 0.62F, 0.36F, 0.6F}, .radius = {0.002F, 0.0016F, 0.001F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.5F, .roughness = 0.7F};
PRESET material_polymer material_polymer_cellulose = {.color = {0.8F, 0.52F, 0.12F, 0.6F}, .radius = {0.002F, 0.0015F, 0.0007F, 0.0F}, .tint = {1.0F, 1.0F, 1.0F, 0.0F}, .ior = 1.5F, .roughness = 0.8F};

PRESET material_erosion material_erosion_vdi_18 = {.grade = 18.0F, .breadth = 35.0F, .seed = 2U};
PRESET material_erosion material_erosion_vdi_21 = {.grade = 21.0F, .breadth = 35.0F, .seed = 2U};
PRESET material_erosion material_erosion_vdi_24 = {.grade = 24.0F, .breadth = 35.0F, .seed = 2U};
PRESET material_erosion material_erosion_vdi_27 = {.grade = 27.0F, .breadth = 35.0F, .seed = 2U};
PRESET material_erosion material_erosion_vdi_30 = {.grade = 30.0F, .breadth = 35.0F, .seed = 2U};
PRESET material_erosion material_erosion_vdi_33 = {.grade = 33.0F, .breadth = 35.0F, .seed = 2U};
PRESET material_erosion material_erosion_vdi_39 = {.grade = 39.0F, .breadth = 35.0F, .seed = 2U};

PRESET material_etching material_etching_stipple = {.pitch = 0.0009F, .share = 0.55F, .depth = 0.00004F, .undercut = 2.0F, .seed = 4U};

PRESET material_bosses material_bosses_dimples = {.pitch = {0.004F, 0.0035F}, .extent = {0.0014F, 0.0014F}, .stagger = 0.5F, .corner = 0.0014F, .height = 0.0005F, .draft = 0.0011F};
PRESET material_bosses material_bosses_studs = {.pitch = {0.034F, 0.034F}, .extent = {0.0125F, 0.0125F}, .corner = 0.0125F, .height = 0.0012F, .draft = 0.0012F};

PRESET material_molding material_molding_pinpoint_gate = {.gate = {-0.05F, 0.04F}, .surge = 0.012F, .dulling = 0.05F, .ripple = 0.0000004F, .rib = 0.06F, .rib_width = 0.0035F, .sink = 0.00002F, .seed = 1U};

PRESET material_granules material_granules_sports_floor = {.bed = {.pitch = {0.0030F, 0.0026F}, .irregularity = {1.0F, 1.0F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.45F, .wander = 0.25F, .share = 1.0F, .taper = 0.1F, .depth = 0.0011F, .depth_spread = 0.5F, .width = 0.0007F, .fullness = 1.3F, .rounding = 0.0001F},
        .colors = {{0.36F, 0.085F, 0.050F, 0.25F}, {0.17F, 0.032F, 0.020F, 0.2F}},
        .shade = 0.2F, .seed = 6U};
PRESET material_granules material_granules_expanded_beads = {.bed = {.pitch = {0.0037F, 0.0033F}, .irregularity = {0.85F, 0.85F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.25F, .wander = 0.05F, .share = 0.97F, .taper = 0.2F, .depth = 0.00016F, .depth_spread = 0.6F, .width = 0.0004F, .fullness = 1.1F, .rounding = 0.00005F},
        .shade = 0.02F, .seed = 7U};

PRESET material_foaming material_foaming_flexible_slab = {.cells = {.size = 0.0009F, .size_spread = 0.4F, .density = 2.2F, .depth = 1.0F, .cut = 1.0F, .stretch = 1.1F, .generations = 2U, .ratio = 0.6F, .seed = 8U}, .glow = 0.5F};
PRESET material_foaming material_foaming_cellulose_sponge = {.cells = {.size = 0.006F, .size_spread = 0.6F, .density = 0.16F, .depth = 0.9F, .cut = 0.8F, .stretch = 1.6F, .turn = 1.3F, .generations = 5U, .ratio = 0.52F, .seed = 9U}, .glow = 0.8F};

PRESET material_bloom material_bloom_wax = {.color = {0.30F, 0.29F, 0.26F, 1.0F}, .cover = 0.07F, .patch = 0.06F, .contrast = 2.0F, .seed = 3U};
PRESET material_bloom material_bloom_sulfur = {.color = {0.42F, 0.39F, 0.25F, 1.0F}, .cover = 0.05F, .patch = 0.1F, .contrast = 2.0F, .seed = 3U};

PRESET material_molded material_molded_abs_gloss = {
    .body = material_polymer_abs_white,
    .molding = material_molding_pinpoint_gate
};

PRESET material_molded material_molded_abs_eroded = {
    .body = material_polymer_abs_black,
    .erosion = material_erosion_vdi_30
};

PRESET material_molded material_molded_polypropylene_etched = {
    .body = material_polymer_polypropylene,
    .etching = material_etching_stipple,
    .erosion = material_erosion_vdi_24
};

PRESET material_molded material_molded_vinyl_leather_grain = {
    .body = material_polymer_vinyl,
    .grain = {.plate = {.pitch = {0.0021F, 0.0015F}, .irregularity = {0.9F, 0.9F}, .stagger = 0.5F, .squareness = 2.0F, .variety = 0.2F, .wander = 0.2F, .share = 0.95F, .taper = 0.2F, .depth = 0.00011F, .depth_spread = 0.25F, .width = 0.00022F, .fullness = 1.2F, .rounding = 0.00005F}, .seed = 52U},
    .erosion = material_erosion_vdi_21
};

PRESET material_molded material_molded_acrylic_clear = {
    .body = material_polymer_acrylic
};

PRESET material_molded material_molded_polycarbonate_frosted = {
    .body = material_polymer_polycarbonate,
    .erosion = material_erosion_vdi_33
};

PRESET material_molded material_molded_silicone = {
    .body = material_polymer_silicone,
    .erosion = material_erosion_vdi_18
};

PRESET material_molded material_molded_polyethylene_dimpled = {
    .body = material_polymer_polyethylene,
    .bosses = material_bosses_dimples,
    .erosion = material_erosion_vdi_18
};

PRESET material_molded material_molded_rubber = {
    .body = material_polymer_natural_rubber,
    .erosion = material_erosion_vdi_27,
    .bloom = material_bloom_wax
};

PRESET material_molded material_molded_rubber_studded = {
    .body = material_polymer_styrene_butadiene,
    .erosion = material_erosion_vdi_24,
    .bosses = material_bosses_studs,
    .bloom = material_bloom_sulfur
};

PRESET material_molded material_molded_epdm_granules = {
    .body = material_polymer_epdm_red,
    .granules = material_granules_sports_floor,
    .erosion = material_erosion_vdi_39
};

PRESET material_molded material_molded_polystyrene_beads = {
    .body = material_polymer_polystyrene,
    .granules = material_granules_expanded_beads,
    .erosion = material_erosion_vdi_24
};

PRESET material_molded material_molded_polyurethane_foam = {
    .body = material_polymer_polyurethane,
    .foam = material_foaming_flexible_slab
};

PRESET material_molded material_molded_sponge = {
    .body = material_polymer_cellulose,
    .foam = material_foaming_cellulose_sponge
};
