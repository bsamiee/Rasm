#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __cplusplus
#define CHANNEL(source, lanes)
#define EXCHANGE(color, first, last)
#define STORED(member)
#else
#define EXCHANGE(color, first, last) ANNOTATED("exchange", color, first, last)
#define CHANNEL(source, lanes) ANNOTATED("channel", source, lanes)
#define STORED(member) CHANNEL(__builtin_offsetof(material_texel, member) / sizeof(float), sizeof(((material_texel*)nullptr)->member) / sizeof(uint32_t))
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_texel {
    metal_surface_properties surface;
    float height;
    packed_float2 slope;
    float slope_variance;
    float coat_height;
    packed_float2 coat_slope;
    float coat_slope_variance;
    float pores;
    float moisture;
    float oxide;
    float deposit;
    float wear;
    float edge_distance;
    float worn;
    float coverage;
    packed_float3 sky;
    float visibility;
    packed_float2 convexity;
    float loose;
    float water;
    packed_float2 element;
    float constituent;
    float region;
    packed_float2 runoff;
    float washed;
    float part;
    float glint_density;
    float glint_roughness;
    packed_float2 spread_slope;
    packed_float2 slope_covariance;
    packed_float2 coat_slope_covariance;
} material_texel;

typedef struct material_survey {
    material_texel texel MEANING("Rows of the first texel");
    uint32_t varying MEANING("Bit of every row another texel differs in");
    uint32_t reserved[3];
} material_survey;

typedef enum material_property : uint32_t {

    // --- [SURFACE]

    material_property_base STORED(surface.base) EXCHANGE(1U, "base_color", "base_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color light leaves the body with, linear Rec.709, and its weight") = 0U,
    material_property_conductor STORED(surface.conductor) EXCHANGE(1U, "", "")
        PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Reflectance of the metal at normal incidence, linear Rec.709, where gold and copper pass 1 in red, and its share of the surface") = 4U,
    material_property_metalness CHANNEL(7U, 1U) EXCHANGE(0U, "base_metalness", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface that is metal") = 7U,
    material_property_edge_tint STORED(surface.edge) EXCHANGE(1U, "", "") PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Tint of the metal at 82 degrees, linear Rec.709") = 8U,
    material_property_diffuse_roughness STORED(surface.diffuse_roughness) EXCHANGE(0U, "base_diffuse_roughness", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the diffuse falloff") =
        11U,
    material_property_specular STORED(surface.specular) EXCHANGE(1U, "specular_color", "specular_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tint of the dielectric highlight, linear Rec.709, and its weight") = 12U,
    material_property_roughness STORED(surface.roughness) EXCHANGE(0U, "specular_roughness", "")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the highlight, stating all relief finer than 0.1 mm, without the coarser relief a texel hides") = 16U,
    material_property_ior STORED(surface.ior) EXCHANGE(0U, "specular_ior", "") PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of the body") = 17U,
    material_property_anisotropy STORED(surface.anisotropy) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes, its length the strength and half its angle the direction") = 18U,
    material_property_haze STORED(surface.haze) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the highlight in the wider lobe") = 20U,
    material_property_haze_spread STORED(surface.haze_spread) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Way of that lobe from the roughness to 1") = 21U,
    material_property_retroreflection STORED(surface.retroreflection) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the highlight sent back to the light") = 22U,
    material_property_opacity STORED(surface.opacity) EXCHANGE(0U, "geometry_opacity", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel matter covers") = 23U,
    material_property_transmission STORED(surface.transmission) EXCHANGE(1U, "transmission_color", "transmission_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of light through the clear body at transmission_depth, linear Rec.709, and its weight") = 24U,
    material_property_scattering STORED(surface.scattering) EXCHANGE(1U, "", "")
        PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Cloudiness of the clear body, linear Rec.709, and its direction from backward to forward") = 28U,
    material_property_transmission_depth STORED(surface.transmission_depth) EXCHANGE(0U, "transmission_depth", "")
        PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth at which the clear body reaches its color") = 32U,
    material_property_dispersion STORED(surface.dispersion) PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number, the spread of the refractive index between wavelengths") = 33U,
    material_property_thickness STORED(surface.thickness) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the body behind the surface, 0 for a deep one") = 34U,
    material_property_thin_wall STORED(surface.thin_wall) EXCHANGE(0U, "geometry_thin_walled", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "1 for a sheet seen from both sides") = 35U,
    material_property_subsurface STORED(surface.subsurface) EXCHANGE(1U, "subsurface_color", "subsurface_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of light leaving beside where it entered, linear Rec.709, and its weight") = 36U,
    material_property_subsurface_radius STORED(surface.subsurface_radius) EXCHANGE(0U, "subsurface_radius_scale", "subsurface_scatter_anisotropy")
        PARAMETER(parameter_unit_meter, -1.0F, __FLT_MAX__, "Mean free path for each band, and the direction light scatters in") = 40U,
    material_property_coat STORED(surface.coat) EXCHANGE(1U, "coat_color", "coat_weight") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the coat, linear Rec.709, and the share it covers") = 44U,
    material_property_coat_roughness STORED(surface.coat_roughness) EXCHANGE(0U, "coat_roughness", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the coat") = 48U,
    material_property_coat_ior STORED(surface.coat_ior) EXCHANGE(0U, "coat_ior", "") PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of the coat") = 49U,
    material_property_coat_anisotropy STORED(surface.coat_anisotropy) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes of the coat") = 50U,
    material_property_coat_darkening STORED(surface.coat_darkening) EXCHANGE(0U, "coat_darkening", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the coat traps over the body") = 52U,
    material_property_coat_thickness STORED(surface.coat_thickness) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the coat that sets its color") = 53U,
    material_property_fuzz_roughness STORED(surface.fuzz_roughness) EXCHANGE(0U, "fuzz_roughness", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the fibers or dust") = 54U,
    material_property_film_weight STORED(surface.film_weight) EXCHANGE(0U, "thin_film_weight", "") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the interference film covers") = 55U,
    material_property_fuzz STORED(surface.fuzz) EXCHANGE(1U, "fuzz_color", "fuzz_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of upright fibers or dust, linear Rec.709, and their weight") = 56U,
    material_property_film_thickness STORED(surface.film_thickness) EXCHANGE(0U, "thin_film_thickness", "")
        PARAMETER(parameter_unit_micrometer, 0.0F, __FLT_MAX__, "Thickness of the interference film") = 60U,
    material_property_film_ior STORED(surface.film_ior) EXCHANGE(0U, "thin_film_ior", "") PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of that film") = 61U,
    material_property_conductor_weight STORED(surface.conductor_weight) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of the light the metal reflects") = 62U,
    material_property_haze_crossing STORED(surface.haze_crossing) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Turn of the wider lobe, 0 stretched along the highlight, 0.5 round, 1 across it") = 63U,
    material_property_emission STORED(surface.emission) EXCHANGE(1U, "emission_color", "emission_luminance")
        PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, __FLT_MAX__, "Color of emitted light, linear Rec.709, and its luminance") = 64U,

    // --- [RELIEF]

    material_property_height STORED(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the substance") = 68U,
    material_property_slope STORED(slope) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the substance per meter to the right and down") = 69U,
    material_property_slope_variance STORED(slope_variance) PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope a texel hides, both axes together") = 71U,
    material_property_coat_height STORED(coat_height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the outermost surface, equal to height where nothing lies on top") = 72U,
    material_property_coat_slope STORED(coat_slope) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the outermost surface per meter to the right and down") = 73U,
    material_property_coat_slope_variance STORED(coat_slope_variance)
        PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope the outermost surface hides, both axes together") = 75U,

    // --- [STATE]

    material_property_pores STORED(pores) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Open share of the substance") = 76U,
    material_property_moisture STORED(moisture) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores holding water") = 77U,
    material_property_oxide STORED(oxide) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of corrosion") = 78U,
    material_property_deposit STORED(deposit) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share under settled matter") = 79U,
    material_property_wear STORED(wear) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of abrasion") = 80U,
    material_property_edge_distance STORED(edge_distance) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the edge of the unit, negative inside") = 81U,
    material_property_worn STORED(worn) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Depth erosion removed") = 82U,
    material_property_coverage STORED(coverage) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel the domain covers") = 83U,

    // --- [SURROUNDINGS]

    material_property_sky STORED(sky) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Mean direction of the open sky") = 84U,
    material_property_visibility STORED(visibility) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky the texel sees") = 87U,
    material_property_convexity STORED(convexity) PARAMETER(parameter_unit_per_meter, -__FLT_MAX__, __FLT_MAX__, "Largest and smallest curvature, positive on crests") = 88U,
    material_property_loose STORED(loose) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of loose matter") = 90U,
    material_property_water STORED(water) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of standing water") = 91U,
    material_property_runoff STORED(runoff) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Water leaving to the right and down") = 96U,
    material_property_washed STORED(washed) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "What water carried here, in the unit of the property it was taken from") = 98U,

    // --- [IDENTITY]

    material_property_part STORED(part) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Kind of the unit within its pattern") = 99U,
    material_property_element STORED(element) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the unit the texel belongs to") = 92U,
    material_property_constituent STORED(constituent) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Substance at the texel") = 94U,
    material_property_region STORED(region) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Region the texel lies in") = 95U,

    // --- [FACETS]

    material_property_glint_density STORED(glint_density) PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Facets that flash on their own, 0 where none stand out") = 100U,
    material_property_glint_roughness STORED(glint_roughness) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the face of one facet") = 101U,
    material_property_spread_slope STORED(spread_slope)
        PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise per meter to the right and down of the relief as light sees it that spread under the surface") = 102U,
    material_property_slope_covariance STORED(slope_covariance)
        PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved slope variances and twice their covariance") = 104U,
    material_property_coat_slope_covariance STORED(coat_slope_covariance)
        PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved coat slope variances and twice their covariance") = 106U,

    // --- [DERIVED]

    material_property_color CHANNEL(material_property_base, 4U) EXCHANGE(1U, "", "")
        PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Color of the body and the metal together, linear Rec.709, and opacity") = 108U,
    material_property_normal CHANNEL(material_property_sky, 3U) EXCHANGE(0U, "geometry_normal", "")
        PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the substance faces, x to the right and y up") = 112U,
    material_property_coat_normal CHANNEL(material_property_sky, 3U) EXCHANGE(0U, "geometry_coat_normal", "")
        PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the outermost surface faces, x to the right and y up") = 116U,
    material_property_resolved_roughness CHANNEL(material_property_roughness, 1U) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness with the relief a texel hides") = 120U,
    material_property_coat_resolved_roughness CHANNEL(material_property_coat_roughness, 1U) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the coat with the relief a texel hides") = 124U,
    material_property_direction CHANNEL(material_property_anisotropy, 2U) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy and its angle in radians") = 128U
} material_property;

static_assert(sizeof(material_texel) == 432U && alignof(material_texel) == 16U);
static_assert(__builtin_offsetof(material_texel, height) == 272U && __builtin_offsetof(material_texel, pores) == 304U);
static_assert(__builtin_offsetof(material_texel, sky) == 336U && __builtin_offsetof(material_texel, element) == 368U);

enum { material_texel_rows = sizeof(material_texel) / sizeof(packed_float4) };

static_assert(material_texel_rows * sizeof(packed_float4) == sizeof(material_texel));
static_assert(material_texel_rows <= sizeof(uint32_t) * 8U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
static constexpr auto material_row(material_property property) -> uint32_t { return property / (sizeof(packed_float4) / sizeof(float)); }

template <typename... Properties>
static constexpr auto material_stored_rows(Properties... properties) -> uint32_t {
    return (... | (1U << material_row(properties)));
}
#endif

#ifdef __cplusplus
static inline uint32_t material_row_slice(const uint32_t rows, const uint32_t row) { return uint32_t(__builtin_popcount(rows & ((1U << row) - 1U))); }
#endif

static inline material_texel material_texel_unformed(void) {
    const material_texel texel = {.surface = metal_surface_properties_dielectric, .edge_distance = -__FLT_MAX__, .coverage = 1.0F, .sky = {0.0F, 0.0F, 1.0F}, .visibility = 1.0F};
    return texel;
}
