#pragma once

#include "../aggregates/matrix.h"
#include "../structure/fractures.h"
#include "../weathering/growth.h"
#include "log.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_bark_part : uint32_t { material_bark_part_scale, material_bark_part_break } material_bark_part;

typedef struct ROLE(substance, 1.0F) material_bark {
    simd_float4 fresh COLOR("Color of a face the scale above has just left, linear Rec.709, and its roughness");
    simd_float4 broken COLOR("Color of broken cork in a furrow and on the edge of a scale, and its roughness");
    material_matrix skin MEANING("Weathered face of a scale, its grit being lenticels, which the growing stem stretches around it");
    material_fractures furrows MEANING("Cracks the growing stem opens along it, spaced around it and then along it, no sheets and no divisions for a smooth bark");
    material_sequence periderms MEANING("Layers of cork laid down one under another, the first grade being depth of color, a thickness of 0 for bark in one layer");
    material_fold shedding MEANING("Depth to which scales have fallen, its wavelength running around the stem and its hinge along it");
    material_growth growth MEANING("Moss, lichen or algae on the finished bark, an age of 0 for none");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the stem on the surface, 1.57 for a standing tree");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.3F, "Depth of a furrow open to its floor") USUAL(0.005F, 0.04F);
    float batter PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip of a furrow to its floor, a furrow narrower than twice that closing to a V above it") USUAL(0.002F, 0.02F);
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Part of that depth a ridge loses before its lip") USUAL(0.0F, 0.006F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip over which a ridge rounds, 0 leaving it flat") USUAL(0.003F, 0.03F);
    float steepness PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Slope of the broken edge of a scale") USUAL(0.5F, 4.0F);
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the free edge of a scale lifts") USUAL(0.0F, 0.004F);
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from its edge over which it lifts") USUAL(0.001F, 0.01F);
    float interval PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which one scale leaves the whole of a place") USUAL(0.5F, 10.0F);
    float turning PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which light and rain turn a fresh face to a weathered one, 0 where it stays") USUAL(0.3F, 5.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Deviation of the logarithm of that interval between scales") USUAL(0.3F, 1.5F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between plates") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the stem");
    STAGE
} material_bark;

#ifdef __METAL_VERSION__

struct Flaked {
    Dual<2> depth;
    float broken = 0.0F;
    float fresh = 0.0F;
    float grade = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto lifted(const Dual<2> at) -> Dual<3> {
    return {at.value, float3(at.slope, 0.0F), metal::float3x3(float3(at.curvature[0], 0.0F), float3(at.curvature[1], 0.0F), float3(0.0F)), at.variance, at.slope_variance};
}

static inline auto furrowed(const material_bark bark, const Dual<2> edge) -> Dual<2> {
    return swept([&](const float outside) {
        const float deep = metal::saturate(safe_div(-outside, bark.batter, float(outside < 0.0F)));
        return bark.crown * metal::exp(-safe_div(metal::max(outside, 0.0F), bark.reach, INFINITY)) + (bark.relief - bark.crown) * deep * (2.0F - deep);
    }, edge);
}

static inline auto flaked(const material_bark bark, const Strata_point worn, const float open, const uint plate, const float2 pixel) -> Flaked {
    const Layer scale = layer(bark.periderms, worn, branch(bark.seed, 2U));
    const Dual<2> place(scale.place.value, scale.place.slope.xy);
    const Dual<2> loss(worn.depth.value, worn.depth.slope.xy, metal::float2x2(worn.depth.curvature[0].xy, worn.depth.curvature[1].xy), worn.depth.variance, worn.depth.slope_variance);
    const float thickness = safe_div(scale.height.value, scale.place.value);
    const float grade = metal::length(loss.slope / pixel);
    const float ramp = metal::clamp(grade / bark.steepness, FLT_EPSILON, 1.0F);
    const float width = metal::max(metal::length(place.slope), FLT_EPSILON);

    const auto stair = [&](const float at) {
        const float whole = metal::floor(at);
        const float past = metal::max(at - whole - 1.0F + ramp, 0.0F);
        return float2(whole * (0.5F * (whole + ramp - 1.0F) + at - whole) + 0.5F * past * past / ramp, whole + past / ramp);
    };
    const float2 step = (stair(place.value + 0.5F * width) - stair(place.value - 0.5F * width)) / width;
    const float hidden = step.y * (1.0F / ramp - step.y);

    const float free = safe_div(thickness, grade * bark.curl_reach, INFINITY);
    const Dual<2> lift = swept([&](const float at) {
        const float along = metal::fract(at);
        return along * (1.0F - stair(along).y) * metal::exp(-free * (1.0F - along));
    }, place);

    const float standard = normal_quantile(unit_draws(uint2(scale.key, plate)).x);
    const float aging = safe_div(bark.interval * lognormal(bark.unevenness, standard), bark.turning);
    const float turned = metal::mix(safe_div(1.0F - metal::exp(-aging), aging, 1.0F), metal::exp(-aging * place.value), scale.resolved);
    return {.depth = loss + place.mapped(thickness * (step.x - place.value), thickness * (step.y - 1.0F)) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, metal::max(hidden, 0.0F) * metal::length_squared(loss.slope)) - lift * bark.curl,
        .broken = step.y * ramp,
        .fresh = turned * (1.0F - open),
        .grade = scale.grade.x};
}

inline auto material_bark::operator()(const Surface_state held) const -> Surface_state {
    const material_fractures cracks = furrows;
    const float2 up = bearing(heading);
    const Surface_location stem = metal::float3x3(float3(up.x, -up.y, 0.0F), float3(up.y, up.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * held.stock;
    const bool split = cracks.divisions + cracks.sheets > 0U;
    const Fractured crack = split ? fractures(cracks, stem) : Fractured{.edge = INFINITY, .stock = stem};
    const float open = split ? crack.within(crack.opening).value : 0.0F;
    const uint plate = cracks.divisions > 0U ? crack.piece : held.element;

    const auto carried = [&](const int axis) { return Dual<3>(stem.point[axis], float3(stem.dx[axis], stem.dy[axis], 0.0F)); };
    const Strata_point whole{carried(1), lifted(split ? furrowed(*this, crack.edge) : Dual<2>()), carried(0), 0.0F, metal::float2x3(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F))};
    const Strata_point worn = unfolded(shedding, whole, branch(seed, 1U));
    const float2 pixel(metal::length(stem.dx), metal::length(stem.dy));
    const Flaked left = periderms.thickness > 0.0F ? flaked(*this, worn, open, plate, pixel) : Flaked{.depth = along(worn.depth, worn.pixel[0], worn.pixel[1])};

    const Surface_state weathered = held.with<&Surface_state::stock>(stem) >> skin;
    const float tone = left.grade * metal::exp(variety * triangular_quantile(unit_draws(int4(as_type<int>(plate), 0, 0, 0), seed).x));
    auto face = weathered.surface;
    face.base.rgb = metal::exp(-tone * metal::max(absorbance(face.base.rgb) + left.fresh * (absorbance(fresh.rgb) - absorbance(skin.color.rgb)), 0.0F));
    face.roughness = fourth_mean(face.roughness, fresh.a, left.fresh);
    face.diffuse_roughness = face.roughness;
    auto torn = dielectric_surface(metal::exp(-tone * absorbance(broken.rgb)), broken.a);
    torn.diffuse_roughness = broken.a;
    const float bare = 1.0F - (1.0F - open) * (1.0F - left.broken);
    return weathered.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(face, held.stock, max(held.edge, -crack.edge), plate, uint(material_bark_part_scale))
               .replaced(torn, bare, material_bark_part_break)
               .raised(-left.depth)
           >> growth;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [FURROWS]

PRESET material_fracture_walls material_fracture_walls_bark = {.amplitude = 0.004F, .reach = 0.06F, .hurst = 0.8F};
PRESET material_fractures material_fractures_ridged MEANING("Furrows 25 to 40 mm apart, 3 to 7 mm wide and 40 to 120 mm long, joining in V shapes: measured on Poly Haven bark_brown_02") = {
    .walls = material_fracture_walls_bark, .spacing = {0.033F, 0.12F, 0.0F}, .turn = 0.22F, .spread = 0.7F, .bend = 0.25F, .share = 0.95F, .aperture = 0.0065F, .aperture_spread = 0.35F, .scaling = 0.8F, .zone = 0.4F, .zoning = 0.2F, .curl_reach = 0.01F,
    .sheets = 2U, .ratio = 0.35F, .taper = 0.5F, .segment = 1.0F, .branches = 1U, .branch_angle = 0.35F, .branch_length = 0.45F, .seed = 51U};
PRESET material_fractures material_fractures_plated MEANING("Plates 75 to 100 by 150 to 290 mm between fissures 25 to 60 mm wide: measured on Poly Haven pine_bark") = {
    .walls = {.amplitude = 0.011F, .reach = 0.09F, .hurst = 0.8F}, .spacing = {0.13F, 0.26F, 0.0F}, .turn = 0.2F, .spread = 0.45F, .bend = 0.25F, .share = 1.0F, .aperture = 0.04F, .aperture_spread = 0.3F, .scaling = 0.8F, .bias = 0.5F, .zone = 0.6F, .divisions = 1U, .division = 0.5F, .rounding = 0.06F,
    .curl_reach = 0.01F, .ratio = 0.5F, .taper = 0.5F, .segment = 1.0F, .seed = 52U};
PRESET material_fractures material_fractures_diamond = {
    .walls = material_fracture_walls_bark, .spacing = {0.22F, 0.3F, 0.0F}, .turn = 0.1F, .spread = 0.9F, .share = 0.3F, .aperture = 0.035F, .aperture_spread = 0.5F, .scaling = 1.0F, .zone = 1.0F, .zoning = 0.6F, .curl_reach = 0.01F, .sheets = 1U, .ratio = 0.4F, .taper = 1.0F, .segment = 1.0F, .seed = 53U};
PRESET material_fractures material_fractures_corky = {
    .walls = {.amplitude = 0.008F, .reach = 0.08F, .hurst = 0.8F}, .spacing = {0.075F, 0.3F, 0.0F}, .turn = 0.3F, .spread = 0.7F, .bend = 0.3F, .share = 1.0F, .aperture = 0.018F, .aperture_spread = 0.4F, .scaling = 0.8F, .zone = 0.5F, .zoning = 0.2F, .curl_reach = 0.01F,
    .sheets = 2U, .ratio = 0.4F, .taper = 0.6F, .segment = 1.0F, .branches = 2U, .branch_angle = 0.45F, .branch_length = 0.5F, .seed = 54U};

// --- [SKINS]

PRESET material_spots material_spots_lenticels_birch MEANING("10.1 by 0.7 mm on a stem of 145 mm, black: US Plant Patent 15768, Betula papyrifera") = {
    .color = {0.045F, 0.038F, 0.03F, 0.0F}, .dark = {0.018F, 0.015F, 0.012F, 0.95F}, .size = 0.0007F, .share = 0.03F, .relief = 0.4F, .raggedness = 0.12F, .running = 13.4F, .fall = 1.5708F, .roughness = 0.85F, .halvings = 1U, .seed = 61U};
PRESET material_spots material_spots_lenticels_beech = {
    .color = {0.12F, 0.1F, 0.075F, 0.0F}, .dark = {0.07F, 0.055F, 0.04F, 0.8F}, .size = 0.0012F, .share = 0.012F, .relief = 0.5F, .raggedness = 0.15F, .running = 2.5F, .fall = 1.5708F, .roughness = 0.85F, .halvings = 2U, .seed = 62U};
PRESET material_matrix material_matrix_bark_oak MEANING("Color: palest tenth of 20 stems of Quercus robur, Juola 2022, 10.17632/pwfxgzz5fj") = {
    .color = {0.228F, 0.187F, 0.141F, 0.5F}, .relief = 0.0006F, .pitch = 0.006F, .persistence = 0.6F, .mottle = 0.18F, .patch = 0.03F, .marbling = 0.7F, .roughness = 0.92F, .seed = 63U};
PRESET material_matrix material_matrix_bark_pine MEANING("Color: palest tenth of 20 stems of Pinus sylvestris, Juola 2022, 10.17632/pwfxgzz5fj") = {
    .color = {0.173F, 0.137F, 0.107F, 0.4F}, .relief = 0.00025F, .pitch = 0.01F, .persistence = 0.55F, .mottle = 0.16F, .patch = 0.04F, .marbling = 0.65F, .roughness = 0.85F, .seed = 64U};
PRESET material_matrix material_matrix_bark_birch MEANING("Color: mean of Betula pendula, Juola 2020, 10.17632/bzwd9fx45s") = {
    .color = {0.455F, 0.38F, 0.278F, 0.15F}, .grit = material_spots_lenticels_birch, .relief = 0.00006F, .pitch = 0.012F, .persistence = 0.5F, .mottle = 0.1F, .patch = 0.05F, .marbling = 0.65F, .roughness = 0.62F, .seed = 65U};
PRESET material_matrix material_matrix_bark_beech MEANING("Lightness: 15 % of visible light from trunks of Fagus sylvatica, Polish Journal of Environmental Studies") = {
    .color = {0.168F, 0.15F, 0.126F, 0.25F}, .grit = material_spots_lenticels_beech, .relief = 0.0002F, .pitch = 0.015F, .persistence = 0.55F, .mottle = 0.2F, .patch = 0.1F, .marbling = 0.7F, .roughness = 0.78F, .seed = 66U};
PRESET material_matrix material_matrix_bark_cork = {
    .color = {0.21F, 0.18F, 0.145F, 0.6F}, .relief = 0.0008F, .pitch = 0.008F, .persistence = 0.6F, .mottle = 0.2F, .patch = 0.04F, .marbling = 0.7F, .roughness = 0.94F, .seed = 67U};

// --- [LAYERS]

PRESET material_sequence material_periderms_corky = {.contrast = {0.12F, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = 0.0013F, .variation = 0.5F, .correlation = 0.2F, .extent = 15.0F, .pinching = 1.0F, .doublings = 2U, .seed = 1U};
PRESET material_sequence material_periderms_scaly = {.contrast = {0.08F, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = 0.0007F, .variation = 0.6F, .correlation = 0.2F, .extent = 40.0F, .pinching = 0.8F, .doublings = 2U, .seed = 2U};
PRESET material_sequence material_periderms_papery = {.contrast = {0.1F, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = 0.0001F, .variation = 0.4F, .correlation = 0.2F, .extent = 200.0F, .doublings = 1U, .seed = 3U};
PRESET material_sequence material_periderms_cork_years MEANING("Years of 1 to 3 mm: cork facades review, PMC11396231") = {.contrast = {0.15F, 0.0F, 0.0F, 0.0F}, .coherence = {0.3F, 0.0F, 0.0F, 0.0F}, .thickness = 0.002F, .variation = 0.3F, .correlation = 0.2F, .extent = 20.0F, .pinching = 0.8F, .doublings = 2U, .seed = 4U};

// --- [TREES]

PRESET material_bark material_bark_oak MEANING("Relief: Poly Haven bark_brown_02. Colors: mean and darkest tenth of Quercus robur, Juola 2022") = {.fresh = {0.193F, 0.151F, 0.102F, 0.9F}, .broken = {0.164F, 0.122F, 0.078F, 0.95F}, .skin = material_matrix_bark_oak, .furrows = material_fractures_ridged, .periderms = material_periderms_corky,
    .shedding = {.amplitude = 0.0016F, .wavelength = 0.017F, .hinge = 0.026F, .persistence = 0.02F, .cuspation = 0.3F, .roughness = 0.5F, .octaves = 3U}, .heading = 1.5708F, .relief = 0.0265F, .batter = 0.004F, .crown = 0.004F, .reach = 0.006F, .steepness = 1.5F, .interval = 4.0F, .turning = 2.0F, .unevenness = 0.6F, .variety = 0.1F, .seed = 71U};
PRESET material_bark material_bark_oak_mossy = {.fresh = {0.193F, 0.151F, 0.102F, 0.9F}, .broken = {0.164F, 0.122F, 0.078F, 0.95F}, .skin = material_matrix_bark_oak, .furrows = material_fractures_ridged, .periderms = material_periderms_corky,
    .shedding = {.amplitude = 0.0016F, .wavelength = 0.017F, .hinge = 0.026F, .persistence = 0.02F, .cuspation = 0.3F, .roughness = 0.5F, .octaves = 3U}, .growth = material_growth_moss, .heading = 1.5708F, .relief = 0.0265F, .batter = 0.004F, .crown = 0.004F, .reach = 0.006F, .steepness = 1.5F, .interval = 4.0F, .turning = 2.0F, .unevenness = 0.6F, .variety = 0.1F, .seed = 71U};
PRESET material_bark material_bark_pine MEANING("Relief, fresh and fissure colors: Poly Haven pine_bark, its reddest twentieth and lowest tenth") = {.fresh = {0.197F, 0.074F, 0.031F, 0.7F}, .broken = {0.125F, 0.087F, 0.051F, 0.95F}, .skin = material_matrix_bark_pine, .furrows = material_fractures_plated, .periderms = material_periderms_scaly,
    .shedding = {.amplitude = 0.0024F, .wavelength = 0.05F, .hinge = 0.075F, .persistence = 0.03F, .cuspation = 0.4F, .roughness = 0.5F, .octaves = 4U}, .heading = 1.5708F, .relief = 0.019F, .batter = 0.011F, .crown = 0.003F, .reach = 0.015F, .steepness = 1.2F, .curl = 0.0004F, .curl_reach = 0.003F, .interval = 3.0F, .turning = 1.2F, .unevenness = 1.0F, .variety = 0.12F, .seed = 72U};
PRESET material_bark material_bark_birch MEANING("Colors: palest tenth of Betula pendula, Juola 2020, and its darkest stem, Juola 2022") = {.fresh = {0.515F, 0.44F, 0.33F, 0.45F}, .broken = {0.101F, 0.082F, 0.054F, 0.95F}, .skin = material_matrix_bark_birch, .furrows = material_fractures_diamond, .periderms = material_periderms_papery,
    .shedding = {.amplitude = 0.0003F, .wavelength = 0.14F, .hinge = 0.03F, .persistence = 0.05F, .cuspation = 0.3F, .roughness = 0.45F, .calm = 0.55F, .octaves = 3U}, .heading = 1.5708F, .relief = 0.007F, .batter = 0.012F, .crown = 0.0008F, .reach = 0.008F, .steepness = 1.0F, .curl = 0.0018F, .curl_reach = 0.0035F, .interval = 2.0F, .turning = 3.0F, .unevenness = 0.5F, .seed = 73U};
PRESET material_bark material_bark_beech = {.fresh = {0.168F, 0.15F, 0.126F, 0.78F}, .broken = {0.12F, 0.1F, 0.075F, 0.9F}, .skin = material_matrix_bark_beech,
    .shedding = {.amplitude = 0.0012F, .wavelength = 0.16F, .hinge = 0.1F, .persistence = 0.2F, .roughness = 0.4F, .octaves = 3U}, .heading = 1.5708F, .steepness = 1.0F, .seed = 74U};
PRESET material_bark material_bark_cork_oak MEANING("Relief: cork of 6 to 46 mm, Forest Ecology and Management 2018, S0378112718310181. Broken color: darker tenth of a cork photograph") = {.fresh = {0.266F, 0.151F, 0.081F, 0.9F}, .broken = {0.266F, 0.151F, 0.081F, 0.95F}, .skin = material_matrix_bark_cork, .furrows = material_fractures_corky, .periderms = material_periderms_cork_years,
    .shedding = {.amplitude = 0.0025F, .wavelength = 0.03F, .hinge = 0.05F, .persistence = 0.04F, .cuspation = 0.2F, .roughness = 0.5F, .octaves = 3U}, .heading = 1.5708F, .relief = 0.035F, .batter = 0.012F, .crown = 0.008F, .reach = 0.012F, .steepness = 1.5F, .interval = 10.0F, .turning = 3.0F, .unevenness = 0.8F, .variety = 0.1F, .seed = 75U};
