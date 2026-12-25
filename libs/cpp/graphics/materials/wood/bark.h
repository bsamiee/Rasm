#pragma once

#include "../aggregates/matrix.h"
#include "../structure/fractures.h"
#include "../weathering/growth.h"
#include "log.h"
#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/layering.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_bark_part : uint32_t { material_bark_part_scale, material_bark_part_break } material_bark_part;

typedef struct material_periderms {
    material_rhythm rhythm;
    material_variation shade MEANING("Change of the depth of color from layer to layer");
} material_periderms;

typedef struct ROLE(substance, 1.0F) material_bark {
    material_matrix skin MEANING("Weathered face of a scale, its grit being lenticels, which the growing stem stretches around it");
    material_matrix cork MEANING("Broken cork in a furrow and on the edge of a scale");
    packed_float3 fresh COLOR("Color of a face the scale above has just left, linear Rec.709");
    float fresh_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of that face") USUAL(0.4F, 0.95F);
    material_fractures furrows MEANING("Cracks the growing stem opens along it, spaced around it and then along it, no divisions and no sheets for a smooth bark");
    material_periderms periderms MEANING("Layers of cork laid down one under another, a thickness of 0 for bark in one layer");
    material_fold shedding MEANING("Depth to which scales have fallen, its wavelength running around the stem and its hinge along it");
    material_growth growth MEANING("Moss, lichen or algae on the finished bark, an age of 0 for none");
    float heading PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the stem on the surface, 1.57 for a standing tree");
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.3F, "Depth of a furrow open to its floor") USUAL(0.005F, 0.04F);
    float batter PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip of a furrow to its floor, a narrower furrow closing to a V above it") USUAL(0.002F, 0.02F);
    float crown PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Part of that depth a ridge loses before its lip") USUAL(0.0F, 0.015F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the lip over which a ridge rounds, 0 leaving it flat") USUAL(0.003F, 0.03F);
    float steepness PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Slope of the broken edge of a scale, 0 for scales worn into one slope") USUAL(0.5F, 4.0F);
    float curl PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the free edge of a scale lifts") USUAL(0.0F, 0.004F);
    float curl_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from its edge over which it lifts") USUAL(0.001F, 0.01F);
    float interval PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which one scale leaves the whole of a place") USUAL(0.5F, 10.0F);
    float turning PARAMETER(parameter_unit_year, 0.0F, 200.0F, "Time in which light and rain turn a fresh face to a weathered one, 0 where it stays") USUAL(0.3F, 5.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Deviation of the logarithm of that interval between scales") USUAL(0.3F, 1.5F);
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of absorption between plates") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the stem");
#ifdef __METAL_VERSION__
    auto furrowed(const Dual<2> outside) const -> Dual<2>;

    auto scaled(const Dual<2> loss, const Dual<2> around, const Dual<2> up, const uint plate) const -> struct Bark_scale;
#endif
    STAGE
} material_bark;

#ifdef __METAL_VERSION__

struct Bark_scale {
    Dual<2> depth;
    float broken;
    float fresh;
    float shade;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_bark::furrowed(const Dual<2> outside) const -> Dual<2> {
    return swept([this](const float at) {
        const float deep = metal::saturate(safe_div(-at, batter, float(at < 0.0F)));
        return crown * metal::exp(-safe_div(metal::max(at, 0.0F), reach, INFINITY)) + (relief - crown) * deep * (2.0F - deep);
    }, outside);
}

inline auto material_bark::scaled(const Dual<2> loss, const Dual<2> around, const Dual<2> up, const uint plate) const -> Bark_scale {
    const auto parted = [&]() -> Bark_scale {
        const metal::float2x3 pixel(float3(1.0F, 0.0F, 0.0F), float3(0.0F, 1.0F, 0.0F));
        const auto seated = [&](const Dual<2> at) { return Dual<3>(at.value, pixel * at.slope, metal::float3x3(pixel * at.curvature[0], pixel * at.curvature[1], float3(0.0F)), at.variance); };
        const Layer scale = layer(periderms.rhythm, Gradings::of(periderms.shade), Strata_point{seated(around), seated(loss), seated(up), 0.0F, pixel}, branch(seed, 2U));
        const Dual<2> place = along(scale.place, pixel[0], pixel[1]);
        const float thickness = safe_div(scale.height.value, scale.place.value);
        const float grade = metal::sqrt(safe_div(metal::length_squared(loss.slope), 0.5F * (metal::length_squared(around.slope) + metal::length_squared(up.slope))));
        const float ramp = metal::clamp(safe_div(grade, steepness, 1.0F), FLT_EPSILON, 1.0F);
        const float width = metal::max(metal::length(place.slope), FLT_EPSILON);
        const auto stair = [&](const float at) {
            const float whole = metal::floor(at);
            const float past = metal::max(at - whole - 1.0F + ramp, 0.0F) / ramp;
            return float2(whole * (at - 0.5F * (whole + 1.0F - ramp)) + 0.5F * ramp * past * past, whole + past);
        };
        const float2 step = (stair(place.value + 0.5F * width) - stair(place.value - 0.5F * width)) / width;
        const float unresolved = metal::max(step.y * (1.0F / ramp - step.y), 0.0F) * metal::length_squared(loss.slope);
        const float free = safe_div(thickness, grade * curl_reach, INFINITY);
        const Dual<2> lift = swept([&](const float at) {
            const float held = metal::fract(at);
            return held * (1.0F - stair(held).y) * metal::exp(-free * (1.0F - held));
        }, place);
        const auto draw = unit_draws(uint2(scale.key, plate));
        const float aging = safe_div(interval * lognormal(unevenness, normal_quantile(draw.x)), turning);
        const float mean = safe_div(1.0F - metal::exp(-aging), aging, 1.0F);
        return {.depth = loss + place.mapped(thickness * (step.x - place.value), thickness * (step.y - 1.0F)) + Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), 0.0F, unresolved) - lift * curl,
            .broken = step.y * ramp,
            .fresh = metal::mix(mean * mean, metal::exp(-aging * (draw.y + place.value)), scale.resolved),
            .shade = scale.grade.x};
    };
    return periderms.rhythm.thickness > 0.0F ? parted() : Bark_scale{loss, 0.0F, 0.0F, 1.0F};
}

inline auto material_bark::operator()(const Surface_state held) const -> Surface_state {
    const float2 upward = bearing(heading);
    const Surface_location stem = metal::float3x3(float3(upward.x, -upward.y, 0.0F), float3(upward.y, upward.x, 0.0F), float3(0.0F, 0.0F, 1.0F)) * held.stock;
    const material_fractures cracks = furrows;
    const Fractured crack = fractures(cracks, stem);
    const uint plate = cracks.divisions > 0U ? crack.piece : held.element;
    const bool split = crack.edge.value < INFINITY;
    const float open = split ? crack.within(crack.opening).value : 0.0F;

    const metal::float3x3 axes(1.0F);
    const Strata_point fallen = unfolded(shedding, Strata_point::framed(metal::float3x3(axes[1], axes[2], axes[0]), stem), branch(seed, 1U));
    const Dual<2> loss = along(fallen.depth, stem) + (split ? furrowed(crack.edge) : Dual<2>());
    const Bark_scale scale = scaled(loss, plane_axis(stem, float2(0.0F, 1.0F)), plane_axis(stem, float2(1.0F, 0.0F)), plate);

    const Surface_state bed = held.with<&Surface_state::stock>(stem);
    const Surface_state face = bed >> skin;
    const float bare = 1.0F - (1.0F - open) * (1.0F - scale.broken);
    const float recent = scale.fresh * (1.0F - open);
    const float depth = scale.shade * metal::exp(variety * triangular_quantile(unit_draws(int4(as_type<int>(plate), 0, 0, 0), seed).x));
    const auto toned = [&](const metal_surface_properties surface, const float3 further, const float roughness) {
        const float3 absorbed = depth * metal::max(absorption_ratio(surface.base.rgb) + further, 0.0F);
        return with<&metal_surface_properties::base, &metal_surface_properties::roughness, &metal_surface_properties::diffuse_roughness>(surface, float4(deep_reflectance(absorbed, float3(1.0F)), 1.0F), roughness, roughness);
    };
    const auto weathered = toned(face.surface, recent * (absorption_ratio(float3(fresh)) - absorption_ratio(float3(skin.color))), fourth_mean(face.surface.roughness, fresh_roughness, recent));
    const Surface_state sound = face.with<&Surface_state::surface, &Surface_state::stock, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(weathered, held.stock, max(held.edge, -crack.edge), plate, uint(material_bark_part_scale));
    const auto torn = [&] {
        const Surface_state inside = bed >> cork;
        return sound.replaced(toned(inside.surface, float3(0.0F), inside.surface.roughness), bare, material_bark_part_break).raised((inside.height - face.height) * bare);
    };
    return (bare > 0.0F ? torn() : sound).raised(-scale.depth) >> growth;
}

#endif

// --- [PRESETS] -------------------------------------------------------------------------

// --- [FURROWS]

PRESET material_fractures material_fractures_ridged MEANING("Furrows 25 to 40 mm apart, 3 to 7 mm wide and 40 to 120 mm long, joining in V shapes: measured on Poly Haven bark_brown_02") = {
    .walls = {.amplitude = 0.007F, .reach = 0.06F, .hurst = 0.8F}, .across = 0.045F, .along = 0.2F, .turn = 0.12F, .spread = 0.8F, .bend = 0.3F, .share = 0.9F, .aperture = 0.008F, .aperture_spread = 0.4F, .scaling = 0.5F, .zone = 0.4F, .zoning = 0.2F, .divisions = 2U, .division = 0.4F, .healing = 1.0F, .rounding = 0.12F,
    .sheets = 2U, .ratio = 0.5F, .taper = 0.5F, .seed = 51U};
PRESET material_fractures material_fractures_plated MEANING("Plates 75 to 100 by 150 to 290 mm between fissures 25 to 60 mm wide: measured on Poly Haven pine_bark") = {
    .walls = {.amplitude = 0.016F, .reach = 0.11F, .hurst = 0.8F}, .across = 0.16F, .along = 0.36F, .turn = 0.2F, .spread = 0.8F, .bend = 0.25F, .share = 0.95F, .aperture = 0.032F, .aperture_spread = 0.35F, .scaling = 0.6F, .zone = 0.6F, .divisions = 1U, .healing = 1.0F, .rounding = 0.2F, .seed = 52U};
PRESET material_fractures material_fractures_diamond = {
    .walls = {.amplitude = 0.004F, .reach = 0.06F, .hurst = 0.8F}, .across = 0.22F, .along = 0.3F, .turn = 0.1F, .spread = 0.9F, .share = 0.3F, .aperture = 0.035F, .aperture_spread = 0.5F, .scaling = 1.0F, .zone = 1.0F, .zoning = 0.6F, .sheets = 1U, .ratio = 0.4F, .taper = 1.0F, .seed = 53U};
PRESET material_fractures material_fractures_corky = {
    .walls = {.amplitude = 0.01F, .reach = 0.08F, .hurst = 0.8F}, .across = 0.09F, .along = 0.4F, .turn = 0.2F, .spread = 0.8F, .bend = 0.3F, .share = 1.0F, .aperture = 0.022F, .aperture_spread = 0.4F, .scaling = 0.6F, .zone = 0.5F, .zoning = 0.2F, .divisions = 2U, .division = 0.5F, .healing = 1.0F, .rounding = 0.12F,
    .sheets = 2U, .ratio = 0.5F, .taper = 0.6F, .seed = 54U};

// --- [SKINS]

PRESET material_spots material_spots_lenticels_birch MEANING("10.1 by 0.7 mm on a stem of 145 mm, black: US Plant Patent 15768, Betula papyrifera") = {
    .color = {0.045F, 0.038F, 0.03F}, .dark = {0.018F, 0.015F, 0.012F}, .opacity = 0.95F, .size = 0.0007F, .share = 0.03F, .relief = 0.4F, .raggedness = 0.12F, .running = 13.4F, .fall = 1.5708F, .roughness = 0.85F, .halvings = 1U, .seed = 61U};
PRESET material_spots material_spots_lenticels_beech = {
    .color = {0.12F, 0.1F, 0.075F}, .dark = {0.07F, 0.055F, 0.04F}, .opacity = 0.8F, .size = 0.0012F, .share = 0.012F, .relief = 0.5F, .raggedness = 0.15F, .running = 2.5F, .fall = 1.5708F, .roughness = 0.85F, .halvings = 2U, .seed = 62U};
PRESET material_matrix material_matrix_bark_oak MEANING("Color: palest tenth of 20 stems of Quercus robur, Juola 2022, 10.17632/pwfxgzz5fj") = {
    .color = {0.228F, 0.187F, 0.141F}, .porosity = 0.5F, .relief = 0.0009F, .pitch = 0.007F, .persistence = 0.62F, .mottle = 0.25F, .patch = 0.03F, .marbling = 0.7F, .roughness = 0.92F, .seed = 63U};
PRESET material_matrix material_matrix_bark_pine MEANING("Color: palest tenth of 20 stems of Pinus sylvestris, Juola 2022, 10.17632/pwfxgzz5fj") = {
    .color = {0.173F, 0.137F, 0.107F}, .porosity = 0.4F, .relief = 0.00025F, .pitch = 0.01F, .persistence = 0.55F, .mottle = 0.16F, .patch = 0.04F, .marbling = 0.65F, .roughness = 0.85F, .seed = 64U};
PRESET material_matrix material_matrix_bark_birch MEANING("Color: mean of Betula pendula, Juola 2020, 10.17632/bzwd9fx45s") = {
    .color = {0.455F, 0.38F, 0.278F}, .porosity = 0.15F, .grit = material_spots_lenticels_birch, .relief = 0.00006F, .pitch = 0.012F, .persistence = 0.5F, .mottle = 0.1F, .patch = 0.05F, .marbling = 0.65F, .roughness = 0.62F, .seed = 65U};
PRESET material_matrix material_matrix_bark_beech MEANING("Lightness: 15 % of visible light from trunks of Fagus sylvatica, Polish Journal of Environmental Studies") = {
    .color = {0.168F, 0.15F, 0.126F}, .porosity = 0.25F, .grit = material_spots_lenticels_beech, .relief = 0.0002F, .pitch = 0.015F, .persistence = 0.55F, .mottle = 0.2F, .patch = 0.1F, .marbling = 0.7F, .roughness = 0.78F, .seed = 66U};
PRESET material_matrix material_matrix_bark_cork = {
    .color = {0.21F, 0.18F, 0.145F}, .porosity = 0.6F, .relief = 0.0008F, .pitch = 0.008F, .persistence = 0.6F, .mottle = 0.2F, .patch = 0.04F, .marbling = 0.7F, .roughness = 0.94F, .seed = 67U};
PRESET material_matrix material_matrix_bark_palm MEANING("Color: median of the scan of a king palm") = {
    .color = {0.125F, 0.092F, 0.057F}, .porosity = 0.25F, .grit = material_spots_lenticels_beech, .relief = 0.0012F, .pitch = 0.015F, .persistence = 0.55F, .mottle = 0.2F, .patch = 0.1F, .marbling = 0.7F, .roughness = 0.78F, .seed = 68U};
PRESET material_matrix material_matrix_bark_fern MEANING("Color: darker half of the scan of Cyathea arborea") = {
    .color = {0.06F, 0.05F, 0.034F}, .porosity = 0.6F, .relief = 0.0022F, .pitch = 0.008F, .persistence = 0.6F, .mottle = 0.2F, .patch = 0.04F, .marbling = 0.7F, .roughness = 0.94F, .seed = 69U};
PRESET material_matrix material_matrix_bark_tropical MEANING("Color: median of the scan") = {
    .color = {0.078F, 0.052F, 0.021F}, .porosity = 0.5F, .relief = 0.0009F, .pitch = 0.007F, .persistence = 0.62F, .mottle = 0.25F, .patch = 0.03F, .marbling = 0.7F, .roughness = 0.92F, .seed = 70U};

// --- [CORK]

PRESET material_matrix material_matrix_cork_oak MEANING("Color: darkest tenth of 20 stems of Quercus robur, Juola 2022, 10.17632/pwfxgzz5fj") = {
    .color = {0.164F, 0.122F, 0.078F}, .porosity = 0.7F, .relief = 0.001F, .pitch = 0.008F, .persistence = 0.65F, .mottle = 0.18F, .patch = 0.02F, .marbling = 0.7F, .roughness = 0.95F, .seed = 81U};
PRESET material_matrix material_matrix_cork_pine MEANING("Color: lowest tenth of Poly Haven pine_bark") = {
    .color = {0.125F, 0.087F, 0.051F}, .porosity = 0.7F, .relief = 0.0009F, .pitch = 0.012F, .persistence = 0.62F, .mottle = 0.14F, .patch = 0.03F, .marbling = 0.75F, .roughness = 0.95F, .seed = 82U};
PRESET material_matrix material_matrix_cork_birch MEANING("Color: darkest of 20 stems of Betula pendula, Juola 2022, 10.17632/pwfxgzz5fj") = {
    .color = {0.101F, 0.082F, 0.054F}, .porosity = 0.7F, .relief = 0.0012F, .pitch = 0.01F, .persistence = 0.65F, .mottle = 0.3F, .patch = 0.02F, .marbling = 0.7F, .roughness = 0.95F, .seed = 83U};
PRESET material_matrix material_matrix_cork_beech = {
    .color = {0.12F, 0.1F, 0.075F}, .porosity = 0.5F, .relief = 0.0004F, .pitch = 0.006F, .persistence = 0.6F, .mottle = 0.2F, .patch = 0.02F, .marbling = 0.7F, .roughness = 0.9F, .seed = 84U};
PRESET material_matrix material_matrix_cork_natural MEANING("Color: darker tenth of a photograph of cork") = {
    .color = {0.266F, 0.151F, 0.081F}, .porosity = 0.7F, .relief = 0.0007F, .pitch = 0.006F, .persistence = 0.6F, .mottle = 0.25F, .patch = 0.02F, .marbling = 0.7F, .roughness = 0.95F, .seed = 85U};

// --- [LAYERS]

PRESET material_periderms material_periderms_corky = {.rhythm = {.thickness = 0.003F, .variation = 0.7F, .correlation = 0.2F, .extent = 15.0F, .pinching = 1.0F, .doublings = 2U}, .shade = {.contrast = 0.2F, .coherence = 0.2F}};
PRESET material_periderms material_periderms_scaly = {.rhythm = {.thickness = 0.0011F, .variation = 0.8F, .correlation = 0.2F, .extent = 60.0F, .pinching = 0.8F, .doublings = 2U}, .shade = {.contrast = 0.12F, .coherence = 0.2F}};
PRESET material_periderms material_periderms_papery = {.rhythm = {.thickness = 0.0001F, .variation = 0.4F, .correlation = 0.2F, .extent = 200.0F, .doublings = 1U}, .shade = {.contrast = 0.1F, .coherence = 0.2F}};
PRESET material_periderms material_periderms_cork_years MEANING("Years of 1 to 3 mm: cork facades review, PMC11396231") = {.rhythm = {.thickness = 0.002F, .variation = 0.3F, .correlation = 0.2F, .extent = 20.0F, .pinching = 0.8F, .doublings = 2U}, .shade = {.contrast = 0.15F, .coherence = 0.2F}};

// --- [TREES]

PRESET material_bark material_bark_oak MEANING("Relief: Poly Haven bark_brown_02. Fresh color: mean of Quercus robur, Juola 2022") = {
    .skin = material_matrix_bark_oak, .cork = material_matrix_cork_oak, .fresh = {0.193F, 0.151F, 0.102F}, .fresh_roughness = 0.9F, .furrows = material_fractures_ridged, .periderms = material_periderms_corky,
    .shedding = {.amplitude = 0.0032F, .wavelength = 0.013F, .hinge = 0.024F, .persistence = 0.03F, .cuspation = 0.3F, .roughness = 0.6F, .octaves = 4U}, .heading = 1.5708F, .relief = 0.0265F, .batter = 0.008F, .crown = 0.008F, .reach = 0.009F, .steepness = 1.5F, .interval = 4.0F, .turning = 2.0F, .unevenness = 0.6F, .variety = 0.1F, .seed = 71U};
PRESET material_bark material_bark_oak_mossy = {
    .skin = material_matrix_bark_oak, .cork = material_matrix_cork_oak, .fresh = {0.193F, 0.151F, 0.102F}, .fresh_roughness = 0.9F, .furrows = material_fractures_ridged, .periderms = material_periderms_corky,
    .shedding = {.amplitude = 0.0032F, .wavelength = 0.013F, .hinge = 0.024F, .persistence = 0.03F, .cuspation = 0.3F, .roughness = 0.6F, .octaves = 4U}, .growth = material_growth_moss, .heading = 1.5708F, .relief = 0.0265F, .batter = 0.008F, .crown = 0.008F, .reach = 0.009F, .steepness = 1.5F, .interval = 4.0F, .turning = 2.0F, .unevenness = 0.6F, .variety = 0.1F, .seed = 71U};
PRESET material_bark material_bark_pine MEANING("Relief and fresh color: Poly Haven pine_bark, its reddest hundredth") = {
    .skin = material_matrix_bark_pine, .cork = material_matrix_cork_pine, .fresh = {0.262F, 0.074F, 0.022F}, .fresh_roughness = 0.7F, .furrows = material_fractures_plated, .periderms = material_periderms_scaly,
    .shedding = {.amplitude = 0.0024F, .wavelength = 0.05F, .hinge = 0.075F, .persistence = 0.03F, .cuspation = 0.4F, .roughness = 0.5F, .octaves = 4U}, .heading = 1.5708F, .relief = 0.019F, .batter = 0.012F, .crown = 0.0012F, .reach = 0.03F, .steepness = 1.2F, .curl = 0.0004F, .curl_reach = 0.003F, .interval = 3.0F, .turning = 1.6F, .unevenness = 1.0F, .variety = 0.12F, .seed = 72U};
PRESET material_bark material_bark_birch MEANING("Fresh color: palest tenth of Betula pendula, Juola 2020") = {
    .skin = material_matrix_bark_birch, .cork = material_matrix_cork_birch, .fresh = {0.515F, 0.44F, 0.33F}, .fresh_roughness = 0.45F, .furrows = material_fractures_diamond, .periderms = material_periderms_papery,
    .shedding = {.amplitude = 0.0003F, .wavelength = 0.14F, .hinge = 0.03F, .persistence = 0.05F, .cuspation = 0.3F, .roughness = 0.45F, .calm = 0.55F, .octaves = 3U}, .heading = 1.5708F, .relief = 0.007F, .batter = 0.012F, .crown = 0.0008F, .reach = 0.008F, .steepness = 1.0F, .curl = 0.0018F, .curl_reach = 0.0035F, .interval = 2.0F, .turning = 3.0F, .unevenness = 0.5F, .seed = 73U};
PRESET material_bark material_bark_beech = {
    .skin = material_matrix_bark_beech, .cork = material_matrix_cork_beech, .fresh = {0.168F, 0.15F, 0.126F}, .fresh_roughness = 0.78F,
    .shedding = {.amplitude = 0.0012F, .wavelength = 0.16F, .hinge = 0.1F, .persistence = 0.2F, .roughness = 0.4F, .octaves = 3U}, .heading = 1.5708F, .seed = 74U};
PRESET material_bark material_bark_cork_oak MEANING("Relief: cork of 6 to 46 mm, Forest Ecology and Management 2018, S0378112718310181") = {
    .skin = material_matrix_bark_cork, .cork = material_matrix_cork_natural, .fresh = {0.266F, 0.151F, 0.081F}, .fresh_roughness = 0.9F, .furrows = material_fractures_corky, .periderms = material_periderms_cork_years,
    .shedding = {.amplitude = 0.0025F, .wavelength = 0.03F, .hinge = 0.05F, .persistence = 0.04F, .cuspation = 0.2F, .roughness = 0.5F, .octaves = 3U}, .heading = 1.5708F, .relief = 0.035F, .batter = 0.016F, .crown = 0.012F, .reach = 0.016F, .steepness = 1.5F, .interval = 10.0F, .turning = 3.0F, .unevenness = 0.8F, .variety = 0.1F, .seed = 75U};
PRESET material_bark material_bark_palm MEANING("Leaf scars ring the stem") = {
    .skin = material_matrix_bark_palm, .cork = material_matrix_cork_beech, .fresh = {0.168F, 0.15F, 0.126F}, .fresh_roughness = 0.78F,
    .shedding = {.amplitude = 0.0016F, .wavelength = 0.3F, .hinge = 0.03F, .persistence = 0.2F, .roughness = 0.5F, .octaves = 4U}, .growth = material_growth_lichen, .heading = 1.5708F, .seed = 76U};
PRESET material_bark material_bark_fern MEANING("Roots of Cyathea arborea run down the stem") = {
    .skin = material_matrix_bark_fern, .cork = material_matrix_cork_beech, .fresh = {0.168F, 0.15F, 0.126F}, .fresh_roughness = 0.78F,
    .shedding = {.amplitude = 0.004F, .wavelength = 0.02F, .hinge = 0.09F, .persistence = 0.05F, .roughness = 0.65F, .octaves = 4U}, .growth = material_growth_lichen, .heading = 1.5708F, .seed = 77U};
PRESET material_bark material_bark_tropical MEANING("Fresh color: cracks of the scan") = {
    .skin = material_matrix_bark_tropical, .cork = material_matrix_cork_oak, .fresh = {0.24F, 0.075F, 0.018F}, .fresh_roughness = 0.9F, .furrows = material_fractures_ridged, .periderms = material_periderms_corky,
    .shedding = {.amplitude = 0.0032F, .wavelength = 0.013F, .hinge = 0.024F, .persistence = 0.03F, .cuspation = 0.3F, .roughness = 0.6F, .octaves = 4U}, .growth = material_growth_algae, .heading = 1.5708F, .relief = 0.012F, .batter = 0.008F, .crown = 0.008F, .reach = 0.009F, .steepness = 1.5F, .interval = 4.0F, .turning = 2.0F, .unevenness = 0.6F, .variety = 0.1F, .seed = 71U};
