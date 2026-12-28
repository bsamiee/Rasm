#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __cplusplus
#define CHANNEL(source, lanes)
#define COLORED
#define SOURCES(...)
#define TRANSFORM(transform)
#define EXCHANGE(first, last)
#define EXCHANGED
#define STORED(member)
#else
#define COLORED ANNOTATED("colored", 1)
#define SOURCES(...) ANNOTATED("sources", __VA_ARGS__)
#define TRANSFORM(transform) ANNOTATED("transform", material_transform_##transform)
#define EXCHANGE(first, last) ANNOTATED("exchange", first, last)
#define EXCHANGED ANNOTATED("exchanged", 1)
#define CHANNEL(source, lanes) ANNOTATED("channel", source, lanes)
#define STORED(member) CHANNEL(__builtin_offsetof(material_texel, member) / sizeof(float), sizeof(((material_texel*)nullptr)->member) / sizeof(uint32_t))
#endif

#define COLOR_SOURCES material_property_base, material_property_conductor, material_property_conductor_weight, material_property_geometry_opacity
#define GEOMETRY_NORMAL_SOURCES material_property_slope
#define GEOMETRY_COAT_NORMAL_SOURCES material_property_coat_slope
#define RESOLVED_ROUGHNESS_SOURCES material_property_specular_roughness, material_property_slope_variance
#define COAT_RESOLVED_ROUGHNESS_SOURCES material_property_coat_roughness, material_property_coat_slope_variance
#define HAZE_RESOLVED_ROUGHNESS_SOURCES material_property_haze_roughness, material_property_slope_variance
#define DIRECTION_SOURCES material_property_specular_roughness, material_property_anisotropy, material_property_slope_variance, material_property_slope_covariance
#define COAT_DIRECTION_SOURCES material_property_coat_roughness, material_property_coat_anisotropy, material_property_coat_slope_variance, material_property_coat_slope_covariance
#define HAZE_DIRECTION_SOURCES material_property_haze_roughness, material_property_haze_anisotropy, material_property_slope_variance, material_property_slope_covariance
#define JOINED_ROUGHNESS_SOURCES material_property_specular_roughness, material_property_haze_roughness, material_property_haze, material_property_slope_variance
#define JOINED_DIRECTION_SOURCES \
    material_property_specular_roughness, material_property_anisotropy, material_property_haze_roughness, material_property_haze_anisotropy, material_property_haze, material_property_slope_variance, \
        material_property_slope_covariance

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_transform : uint32_t {
    material_transform_none MEANING("Stays as it is however the surface is turned, mirrored, moved or raised"),
    material_transform_height MEANING("Takes the meters the surface is raised by"),
    material_transform_gradient MEANING("First two lanes are a vector in the plane, right and down, which turns with it. Lanes after them stay"),
    material_transform_direction_up MEANING("Unit direction, right, up and outward"),
    material_transform_direction_down MEANING("Unit direction, right, down and outward"),
    material_transform_moment MEANING("Two lanes at twice the angle of a direction, y down, which turn by twice the turn"),
    material_transform_axis MEANING("Strength, then an angle with y up that takes the turn"),
    material_transform_position MEANING("Point in the plane, which moves with it"),
    material_transform_identity MEANING("Name of a thing, taken whole from the nearest texel. Two lanes are its low and high 16 bits")
} material_transform;

typedef struct material_texel {
    metal_surface_properties surface;
    float height;
    packed_float2 slope;
    float slope_variance;
    float coat_height;
    packed_float2 coat_slope;
    float coat_slope_variance;
    float pores;
    float pore_depth;
    float moisture;
    float hardness;
    float oxide;
    float deposit;
    float wear;
    float worn;
    float edge_distance;
    float corner_distance;
    float boundary_distance;
    float contact;
    float contact_height;
    float projection;
    float rain;
    float washed;
    float heat;
    float age;
    float loose;
    float water;
    packed_float3 matter;
    float piece_depth;
    packed_float3 sky;
    float visibility;
    packed_float3 facing;
    float splash;
    packed_float2 convexity;
    packed_float2 runoff;
    packed_float2 flow;
    packed_float2 displacement;
    packed_float2 element;
    packed_float2 piece;
    packed_float2 object;
    packed_float2 instance;
    packed_float2 face;
    packed_float2 lot;
    float constituent;
    float region;
    float part;
    float coverage;
    float constituent_edge;
    float constituent_breadth;
    float joint_width;
    float joint_depth;
    float glint_density;
    float glint_roughness;
    packed_float2 spread_slope;
    packed_float2 slope_covariance;
    packed_float2 coat_slope_covariance;
    float recess;
    packed_float2 recess_extent;
    float constituent_cleavage;
    float coarse_glint_density;
    float coarse_glint_roughness;
    float coarse_glint_share;
    float leveled;
    packed_float4 wall;
} material_texel;

typedef struct material_highlight {
    float roughness MEANING("Perceptual roughness");
    packed_float2 moment MEANING("Moment of the slopes, its length the strength and half its angle the direction, y down");
} material_highlight;

typedef struct material_survey {
    material_texel texel MEANING("Rows of the first texel");
    uint32_t varying MEANING("Bit of every row another texel differs in, rows from 32 on in the second")[2];
    uint32_t reserved[2];
} material_survey;

#ifdef __cplusplus
struct Material_area {
    material_texel mean;
    float largest MEANING("Greatest visible area of one texel so far, whose names the mean keeps");
    float fired MEANING("Visible area that was fired, which weighs heat");
#ifdef __METAL_VERSION__
    auto joined(const thread material_texel& next) const -> Material_area;
#endif
};
#endif

typedef enum material_property : uint32_t {

    // --- [SURFACE]

    material_property_base STORED(surface.base) COLORED EXCHANGE("base_color", "base_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color light leaves the body with, linear Rec.709, and its weight") = 0U,
    material_property_conductor STORED(surface.conductor)
        COLORED PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Reflectance of the metal at normal incidence, linear Rec.709, where gold and copper pass 1 in red, and its share of the surface") = 4U,
    material_property_base_metalness CHANNEL(7U, 1U) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface that is metal") = 7U,
    material_property_edge_tint STORED(surface.edge) COLORED PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Tint of the metal at 82 degrees, linear Rec.709") = 8U,
    material_property_base_diffuse_roughness STORED(surface.diffuse_roughness) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Flattening of the diffuse falloff") = 11U,
    material_property_specular STORED(surface.specular) COLORED EXCHANGE("specular_color", "specular_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tint of the dielectric highlight, linear Rec.709, and its weight") = 12U,
    material_property_specular_roughness STORED(surface.roughness)
        EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the highlight, stating all relief finer than 0.1 mm, without the coarser relief a texel hides") = 16U,
    material_property_specular_ior STORED(surface.ior) EXCHANGED PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of the body") = 17U,
    material_property_anisotropy STORED(surface.anisotropy) TRANSFORM(moment)
        PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes, its length the strength and half its angle the direction, y down") = 18U,
    material_property_haze_roughness STORED(surface.haze_roughness) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the second highlight") = 20U,
    material_property_retroreflection STORED(surface.retroreflection) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the highlight sent back to the light") = 21U,
    material_property_haze_anisotropy STORED(surface.haze_anisotropy) TRANSFORM(moment)
        PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes of the second highlight, its length the strength and half its angle the direction, y down") = 22U,
    material_property_transmission STORED(surface.transmission) COLORED EXCHANGE("transmission_color", "transmission_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of light through the clear body at transmission_depth, linear Rec.709, and its weight") = 24U,
    material_property_scattering CHANNEL(28U, 3U) COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cloudiness of the clear body, linear Rec.709") = 28U,
    material_property_transmission_scatter_anisotropy CHANNEL(31U, 1U) EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the clear body scatters light in, from backward to forward") =
        31U,
    material_property_transmission_depth STORED(surface.transmission_depth) EXCHANGED PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth at which the clear body reaches its color") = 32U,
    material_property_dispersion STORED(surface.dispersion) PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Reciprocal of the Abbe number, the spread of the refractive index between wavelengths") = 33U,
    material_property_thickness STORED(surface.thickness) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the body behind the surface, 0 for a deep one") = 34U,
    material_property_geometry_thin_walled STORED(surface.thin_wall) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "1 for a sheet seen from both sides") = 35U,
    material_property_subsurface STORED(surface.subsurface) COLORED EXCHANGE("subsurface_color", "subsurface_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of light leaving beside where it entered, linear Rec.709, and its weight") = 36U,
    material_property_subsurface_radius CHANNEL(40U, 3U) EXCHANGE("subsurface_radius_scale", "") PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Mean free path for each band") = 40U,
    material_property_subsurface_scatter_anisotropy CHANNEL(43U, 1U) EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the body scatters light in, from backward to forward") = 43U,
    material_property_coat STORED(surface.coat) COLORED EXCHANGE("coat_color", "coat_weight") PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the coat, linear Rec.709, and the share it covers") =
        44U,
    material_property_coat_roughness STORED(surface.coat_roughness) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the coat") = 48U,
    material_property_coat_ior STORED(surface.coat_ior) EXCHANGED PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of the coat") = 49U,
    material_property_coat_anisotropy STORED(surface.coat_anisotropy) TRANSFORM(moment)
        PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Moment of the slopes of the coat, its length the strength and half its angle the direction, y down") = 50U,
    material_property_coat_darkening STORED(surface.coat_darkening) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the coat traps over the body") = 52U,
    material_property_coat_thickness STORED(surface.coat_thickness) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the coat that sets its color") = 53U,
    material_property_fuzz_roughness STORED(surface.fuzz_roughness) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the fibers or dust") = 54U,
    material_property_thin_film_weight STORED(surface.film_weight) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the interference film covers") = 63U,
    material_property_fuzz STORED(surface.fuzz) COLORED EXCHANGE("fuzz_color", "fuzz_weight")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of upright fibers or dust, linear Rec.709, and their weight") = 56U,
    material_property_thin_film_thickness STORED(surface.film_thickness) EXCHANGED PARAMETER(parameter_unit_micrometer, 0.0F, __FLT_MAX__, "Thickness of the interference film") = 60U,
    material_property_thin_film_ior STORED(surface.film_ior) EXCHANGED PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of that film") = 61U,
    material_property_conductor_weight STORED(surface.conductor_weight) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of the light the metal reflects") = 62U,
    material_property_geometry_opacity STORED(surface.opacity) EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel matter covers") = 55U,
    material_property_emission STORED(surface.emission) COLORED EXCHANGE("emission_color", "emission_luminance")
        PARAMETER(parameter_unit_candela_per_square_meter, 0.0F, __FLT_MAX__, "Color of emitted light, linear Rec.709, and its luminance") = 64U,
    material_property_haze STORED(surface.haze)
        COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the second highlight over that of the whole, linear Rec.709, and its share of it. The first highlight keeps what it leaves") = 68U,
    material_property_fluorescence STORED(surface.fluorescence)
        COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the light given off, linear Rec.709, and the share it gives back of what fluorescence_band absorbs") = 72U,
    material_property_fluorescence_band STORED(surface.fluorescence_band) PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Center of the band that excites it, and its width at half height") = 76U,
    material_property_fuzz_lean STORED(surface.fuzz_lean) TRANSFORM(gradient)
        PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Mean direction the fibers lean to the right and down, its length the sine of their lean") = 78U,
    material_property_metamerism STORED(surface.metamerism) PARAMETER(parameter_unit_one,
        -__FLT_MAX__,
        __FLT_MAX__,
        "What the spectrum of the body holds beyond the one its color gives, as four amounts of metameric black over the mean of that color. By day it changes nothing") = 80U,

    // --- [RELIEF]

    material_property_height STORED(height) TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the substance") = 84U,
    material_property_slope STORED(slope) TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the substance per meter to the right and down") = 85U,
    material_property_slope_variance STORED(slope_variance) PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope a texel hides, both axes together") = 87U,
    material_property_coat_height STORED(coat_height) TRANSFORM(height)
        PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the outermost surface, loose matter and clear coats included, equal to height where nothing lies on top") = 88U,
    material_property_coat_slope STORED(coat_slope) TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the outermost surface per meter to the right and down") = 89U,
    material_property_coat_slope_variance STORED(coat_slope_variance)
        PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope the outermost surface hides, both axes together") = 91U,
    material_property_recess STORED(recess) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the face below the ground a groove, a scratch or an engraving was cut into") = 160U,
    material_property_recess_extent STORED(recess_extent) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth and width of the deepest marks below that ground, 0 where none states them") = 161U,
    material_property_leveled STORED(leveled) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way the line of the face came down under tools that plane it, which a chip or a dent leaves alone") =
        167U,
    material_property_displacement STORED(displacement) TRANSFORM(gradient)
        PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way the surface moved to the right and down beside its height, as an overhang or a curl does") = 130U,

    // --- [STATE]

    material_property_pores STORED(pores) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Open share of the substance") = 92U,
    material_property_pore_depth STORED(pore_depth) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth the open pores reach below the face") = 93U,
    material_property_moisture STORED(moisture) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores holding water") = 94U,
    material_property_hardness STORED(hardness) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hardness on the scale of Mohs over 10") = 95U,
    material_property_oxide STORED(oxide) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of corrosion") = 96U,
    material_property_deposit STORED(deposit) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share under settled matter") = 97U,
    material_property_wear STORED(wear) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of abrasion") = 98U,
    material_property_worn STORED(worn) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Depth events took off the surface here, over the whole of its history") = 99U,
    material_property_edge_distance STORED(edge_distance) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the edge of the unit, negative inside") = 100U,
    material_property_constituent_edge STORED(constituent_edge)
        PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the border of the grain in view, negative inside, the lowest number where the body has none") = 148U,
    material_property_constituent_breadth STORED(constituent_breadth) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of that grain, the largest number where the body has none") = 149U,
    material_property_constituent_cleavage STORED(constituent_cleavage)
        PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the plane that grain splits along, through its middle, 0 where the body has none") = 163U,
    material_property_joint_width STORED(joint_width) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the joint the texel lies in") = 150U,
    material_property_joint_depth STORED(joint_depth) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of that joint below the units") = 151U,
    material_property_corner_distance STORED(corner_distance) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance to the nearest inside corner, the largest number where none is near") = 101U,
    material_property_boundary_distance STORED(boundary_distance) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance to the nearest free boundary, the largest number where none is near") =
        102U,
    material_property_contact STORED(contact)
        PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way through the air to the nearest other piece, 0 where they touch and the largest number where none is near") = 103U,
    material_property_contact_height STORED(contact_height) PARAMETER(parameter_unit_meter,
        -__FLT_MAX__,
        __FLT_MAX__,
        "Rise above the line where the body meets what it stands on, against gravity and negative below it, the largest number where it meets nothing") = 104U,
    material_property_projection STORED(projection) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way the layout sets the unit proud of its wall") = 105U,
    material_property_coverage STORED(coverage) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel the domain covers") = 147U,
    material_property_heat STORED(heat) PARAMETER(parameter_unit_kelvin, 0.0F, __FLT_MAX__, "Temperature the piece reached in firing, 0 where it was never fired") = 108U,
    material_property_age STORED(age) PARAMETER(parameter_unit_year, 0.0F, __FLT_MAX__, "Time since this face was laid or opened, the largest number where it is as old as the body") = 109U,

    // --- [SURROUNDINGS]

    material_property_loose STORED(loose) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of loose matter, which coat_height includes") = 110U,
    material_property_water STORED(water) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of standing water") = 111U,
    material_property_matter STORED(matter) COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the loose matter when dry, linear Rec.709") = 112U,
    material_property_washed STORED(washed) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "What water carried here, in the unit of the property it was taken from") = 107U,
    material_property_sky STORED(sky) TRANSFORM(direction_down) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Mean direction of the open sky, x to the right, y down and z outward") = 116U,
    material_property_visibility STORED(visibility) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky the texel sees") = 119U,
    material_property_facing STORED(facing) TRANSFORM(gradient) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit gravity to the right and down, and the outward normal against up") = 120U,
    material_property_flow STORED(flow) TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Length of surface above whose rain passes here to the right and down") = 128U,
    material_property_convexity STORED(convexity) PARAMETER(parameter_unit_per_meter, -__FLT_MAX__, __FLT_MAX__, "Largest and smallest curvature, positive on crests") = 124U,
    material_property_runoff STORED(runoff) TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Water leaving to the right and down") = 126U,
    material_property_rain STORED(rain) PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of open rain that arrives, over 1 where a roof edge or the wind brings more") = 106U,
    material_property_splash STORED(splash) PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the rain thrown back from the ground that arrives") = 123U,

    // --- [IDENTITY]

    material_property_element STORED(element) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the unit the texel belongs to") = 132U,
    material_property_piece STORED(piece) TRANSFORM(identity)
        PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the smallest piece the cracks and cuts leave around the texel, 0 where none part it") = 134U,
    material_property_object STORED(object) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the object the host names") = 136U,
    material_property_instance STORED(instance) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the copy of that object") = 138U,
    material_property_face STORED(face) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the face of its mesh") = 140U,
    material_property_lot STORED(lot) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the name of the lot the unit came from") = 142U,
    material_property_constituent STORED(constituent) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Substance at the texel") = 144U,
    material_property_region STORED(region) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Region the texel lies in") = 145U,
    material_property_part STORED(part) TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Kind of the unit within its pattern") = 146U,
    material_property_piece_depth STORED(piece_depth) PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth the walls around that piece reach below the face") = 115U,
    material_property_wall STORED(wall) TRANSFORM(gradient)
        PARAMETER(parameter_unit_one,
            -__FLT_MAX__,
            __FLT_MAX__,
            "Way in meters to the right and down to the nearest wall inside the body, as a crack, a cut edge or a cleft, the largest number where none is near. Then the angle it leans from square, above 0 where its foot lies farther off, and its roughness") = 168U,

    // --- [FACETS]

    material_property_glint_density STORED(glint_density) PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Facets that flash on their own, 0 where none stand out") = 152U,
    material_property_glint_roughness STORED(glint_roughness) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the face of one facet") = 153U,
    material_property_coarse_glint_density STORED(coarse_glint_density)
        PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Coarser facets among those of glint_density, 0 where all are of one kind") = 164U,
    material_property_coarse_glint_roughness STORED(coarse_glint_roughness) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the face of one of them") = 165U,
    material_property_coarse_glint_share STORED(coarse_glint_share) PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light all facets mirror that comes off them") = 166U,
    material_property_spread_slope STORED(spread_slope) TRANSFORM(gradient)
        PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise per meter to the right and down of the relief as light sees it that spread under the surface") = 154U,
    material_property_slope_covariance STORED(slope_covariance) TRANSFORM(moment)
        PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved slope variances and twice their covariance, y down") = 156U,
    material_property_coat_slope_covariance STORED(coat_slope_covariance) TRANSFORM(moment)
        PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved coat slope variances and twice their covariance, y down") = 158U,

    // --- [DERIVED]

    material_property_color CHANNEL(material_property_base, 4U) SOURCES(COLOR_SOURCES)
        COLORED PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Color of the body and the metal together, linear Rec.709, and opacity") = 172U,
    material_property_geometry_normal CHANNEL(material_property_sky, 3U) SOURCES(GEOMETRY_NORMAL_SOURCES) TRANSFORM(direction_up)
        EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the substance faces, x to the right and y up") = 176U,
    material_property_geometry_coat_normal CHANNEL(material_property_sky, 3U) SOURCES(GEOMETRY_COAT_NORMAL_SOURCES) TRANSFORM(direction_up)
        EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the outermost surface faces, x to the right and y up") = 180U,
    material_property_resolved_roughness CHANNEL(material_property_specular_roughness, 1U) SOURCES(RESOLVED_ROUGHNESS_SOURCES)
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness with the relief a texel hides") = 184U,
    material_property_coat_resolved_roughness CHANNEL(material_property_coat_roughness, 1U) SOURCES(COAT_RESOLVED_ROUGHNESS_SOURCES)
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the coat with the relief a texel hides") = 188U,
    material_property_haze_resolved_roughness CHANNEL(material_property_haze_roughness, 1U) SOURCES(HAZE_RESOLVED_ROUGHNESS_SOURCES)
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the second highlight with the relief a texel hides") = 192U,
    material_property_direction CHANNEL(material_property_anisotropy, 2U) SOURCES(DIRECTION_SOURCES) TRANSFORM(axis)
        PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy and its angle in radians, y up, with the relief a texel hides") = 196U,
    material_property_coat_direction CHANNEL(material_property_coat_anisotropy, 2U) SOURCES(COAT_DIRECTION_SOURCES) TRANSFORM(axis)
        PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of the coat and its angle in radians, y up, with the relief a texel hides") = 200U,
    material_property_haze_direction CHANNEL(material_property_haze_anisotropy, 2U) SOURCES(HAZE_DIRECTION_SOURCES) TRANSFORM(axis)
        PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of the second highlight and its angle in radians, y up, with the relief a texel hides") = 204U,
    material_property_joined_roughness CHANNEL(material_property_specular_roughness, 1U) SOURCES(JOINED_ROUGHNESS_SOURCES)
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of one highlight that stands for both, with the relief a texel hides, for a reader that has one") = 208U,
    material_property_joined_direction CHANNEL(material_property_anisotropy, 2U) SOURCES(JOINED_DIRECTION_SOURCES) TRANSFORM(axis)
        PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of that one highlight and its angle in radians, y up") = 212U
} material_property;

static_assert(sizeof(material_texel) == 688U && alignof(material_texel) == 16U);
static_assert(__builtin_offsetof(material_texel, height) == 336U && __builtin_offsetof(material_texel, pores) == 368U);
static_assert(__builtin_offsetof(material_texel, sky) == 464U && __builtin_offsetof(material_texel, element) == 528U && __builtin_offsetof(material_texel, recess) == 640U);

enum { material_texel_rows = sizeof(material_texel) / sizeof(packed_float4) };

static_assert(material_texel_rows * sizeof(packed_float4) == sizeof(material_texel));
static_assert(material_texel_rows <= sizeof(uint64_t) * 8U);
static_assert(material_property_constituent - material_property_element == 12U && material_property_part - material_property_element == 14U);
static_assert(material_property_color == sizeof(material_texel) / sizeof(float));
static_assert(sizeof(material_survey) == sizeof(material_texel) + 16U && __builtin_offsetof(material_survey, varying) == sizeof(material_texel));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROPERTIES]

static inline bool material_property_is_identity(const uint32_t property) { return property >= material_property_element && property <= material_property_part; }

static inline bool material_property_is_split(const uint32_t property) { return property >= material_property_element && property < material_property_constituent; }

// --- [DERIVED]

static inline packed_float3 material_slope_normal(const packed_float2 slope) {
    const float outward = 1.0F / __builtin_sqrtf(slope.x * slope.x + slope.y * slope.y + 1.0F);
    const packed_float3 normal = {-slope.x * outward, slope.y * outward, outward};
    return normal;
}

static inline material_highlight material_highlight_resolved(const material_highlight own, const float slope_variance, const packed_float2 slope_covariance) {
    const float power = own.roughness * own.roughness * (own.roughness * own.roughness);
    const float whole = power + slope_variance;
    const packed_float2 leaning = {power * own.moment.x + slope_covariance.x, power * own.moment.y + slope_covariance.y};
    const float length = __builtin_sqrtf(leaning.x * leaning.x + leaning.y * leaning.y);
    const float most = whole > length ? whole : length;
    const float share = most > 0.0F ? 1.0F / most : 0.0F;
    const material_highlight resolved = {__builtin_sqrtf(__builtin_sqrtf(whole < 1.0F ? whole : 1.0F)), {leaning.x * share, leaning.y * share}};
    return resolved;
}

static inline material_highlight material_highlight_joined(const material_highlight first, const material_highlight second, const float second_share) {
    const float own = (1.0F - second_share) * first.roughness * first.roughness * (first.roughness * first.roughness);
    const float other = second_share * second.roughness * second.roughness * (second.roughness * second.roughness);
    const float power = own + other;
    const float share = power > 0.0F ? 1.0F / power : 0.0F;
    const material_highlight joined = {__builtin_sqrtf(__builtin_sqrtf(power)), {(own * first.moment.x + other * second.moment.x) * share, (own * first.moment.y + other * second.moment.y) * share}};
    return joined;
}

static inline packed_float2 material_moment_direction(const packed_float2 moment) {
    const float length = __builtin_sqrtf(moment.x * moment.x + moment.y * moment.y);
    const float strength = length < 1.0F ? length : 1.0F;
#ifdef __METAL_VERSION__
    const float turn = metal::precise::atan2(moment.y, moment.x);
#else
    const float turn = __builtin_atan2f(moment.y, moment.x);
#endif
    const packed_float2 direction = {1.0F - __builtin_sqrtf((1.0F - strength) / (1.0F + strength)), strength > 0.0F ? -0.5F * turn : 0.0F};
    return direction;
}

// --- [ROWS]

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
static constexpr auto material_row(material_property property) -> uint32_t { return property / (sizeof(packed_float4) / sizeof(float)); }

template <typename... Properties>
static constexpr auto material_stored_rows(Properties... properties) -> uint64_t {
    return (... | (uint64_t{1} << material_row(properties)));
}

static constexpr auto material_property_rows(material_property property) -> uint64_t {
    switch (uint32_t{property}) {
    case material_property_color:
        return material_stored_rows(COLOR_SOURCES);
    case material_property_geometry_normal:
        return material_stored_rows(GEOMETRY_NORMAL_SOURCES);
    case material_property_geometry_coat_normal:
        return material_stored_rows(GEOMETRY_COAT_NORMAL_SOURCES);
    case material_property_resolved_roughness:
        return material_stored_rows(RESOLVED_ROUGHNESS_SOURCES);
    case material_property_coat_resolved_roughness:
        return material_stored_rows(COAT_RESOLVED_ROUGHNESS_SOURCES);
    case material_property_haze_resolved_roughness:
        return material_stored_rows(HAZE_RESOLVED_ROUGHNESS_SOURCES);
    case material_property_direction:
        return material_stored_rows(DIRECTION_SOURCES);
    case material_property_coat_direction:
        return material_stored_rows(COAT_DIRECTION_SOURCES);
    case material_property_haze_direction:
        return material_stored_rows(HAZE_DIRECTION_SOURCES);
    case material_property_joined_roughness:
        return material_stored_rows(JOINED_ROUGHNESS_SOURCES);
    case material_property_joined_direction:
        return material_stored_rows(JOINED_DIRECTION_SOURCES);
    }
    return material_stored_rows(property);
}
#endif

#ifdef __cplusplus
static inline uint32_t material_row_slice(const uint64_t rows, const uint32_t row) {
    const uint64_t below = rows & ((uint64_t(1U) << row) - 1U);
    return uint32_t(__builtin_popcount(uint32_t(below))) + uint32_t(__builtin_popcount(uint32_t(below >> 32U)));
}
#endif

static inline material_texel material_texel_unformed(void) {
    const material_texel texel = {
        .surface = metal_surface_properties_dielectric,
        .hardness = 0.3F,
        .edge_distance = -__FLT_MAX__,
        .corner_distance = __FLT_MAX__,
        .boundary_distance = __FLT_MAX__,
        .contact = __FLT_MAX__,
        .contact_height = __FLT_MAX__,
        .rain = 1.0F,
        .age = __FLT_MAX__,
        .sky = {0.0F, 0.0F, 1.0F},
        .visibility = 1.0F,
        .facing = {0.0F, 1.0F, 0.0F},
        .coverage = 1.0F,
        .constituent_edge = -__FLT_MAX__,
        .constituent_breadth = __FLT_MAX__
    };
    return texel;
}

#ifdef __METAL_VERSION__

template <typename Row>
static inline auto property_value(const Row row, const uint property) -> float4 {
    constexpr uint lanes = sizeof(float4) / sizeof(float);
    const auto held = [&](const uint named) {
        const float4 stored = row(named / lanes);
        const auto lane = [&](const uint next) { return named % lanes + next < lanes ? stored[named % lanes + next] : 0.0F; };
        return float4(lane(0U), lane(1U), lane(2U), lane(3U));
    };
    const auto normal = [&](const uint slope) { return float4(float3(material_slope_normal(packed_float2(held(slope).xy))), 0.0F); };
    const auto highlight = [&](const uint roughness, const uint moment) { return material_highlight{held(roughness).x, packed_float2(held(moment).xy)}; };
    const auto roughened = [&](const material_highlight own, const uint variance) {
        return float4(material_highlight_resolved(own, held(variance).x, packed_float2(0.0F)).roughness, 0.0F, 0.0F, 0.0F);
    };
    const auto directed = [&](const material_highlight own, const uint variance, const uint covariance) {
        const auto found = material_highlight_resolved(own, held(variance).x, packed_float2(held(covariance).xy));
        return float4(float2(material_moment_direction(found.moment)), 0.0F, 0.0F);
    };
    const auto core = [&] { return highlight(material_property_specular_roughness, material_property_anisotropy); };
    const auto coat = [&] { return highlight(material_property_coat_roughness, material_property_coat_anisotropy); };
    const auto broad = [&] { return highlight(material_property_haze_roughness, material_property_haze_anisotropy); };
    const auto joined = [&] {
        const float4 haze = held(material_property_haze);
        return material_highlight_joined(core(), broad(), haze.a * metal::dot(haze.rgb, float3(1.0F / 3.0F)));
    };
    switch (property) {
    case material_property_color:
        return float4(float3(surface_color(packed_float4(held(material_property_base)), packed_float4(held(material_property_conductor)), held(material_property_conductor_weight).x)),
            held(material_property_geometry_opacity).x);
    case material_property_geometry_normal:
        return normal(material_property_slope);
    case material_property_geometry_coat_normal:
        return normal(material_property_coat_slope);
    case material_property_resolved_roughness:
        return roughened(core(), material_property_slope_variance);
    case material_property_coat_resolved_roughness:
        return roughened(coat(), material_property_coat_slope_variance);
    case material_property_haze_resolved_roughness:
        return roughened(broad(), material_property_slope_variance);
    case material_property_direction:
        return directed(core(), material_property_slope_variance, material_property_slope_covariance);
    case material_property_coat_direction:
        return directed(coat(), material_property_coat_slope_variance, material_property_coat_slope_covariance);
    case material_property_haze_direction:
        return directed(broad(), material_property_slope_variance, material_property_slope_covariance);
    case material_property_joined_roughness:
        return roughened(joined(), material_property_slope_variance);
    case material_property_joined_direction:
        return directed(joined(), material_property_slope_variance, material_property_slope_covariance);
    }
    return held(property);
}

template <typename Step, uint... Row>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step, metal::integer_sequence<uint, Row...>) {
    return (... + step(Row, reinterpret_cast<const float4*>(&texel)[Row]));
}

template <typename Step>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step) {
    return each_row(texel, step, metal::make_integer_sequence<uint, material_texel_rows>{});
}

// --- [REDUCTION]

[[gnu::always_inline]] inline auto Material_area::joined(const thread material_texel& next) const -> Material_area {
    const float covered = mean.coverage + next.coverage;
    const float retained = mean.coverage * mean.surface.opacity;
    const float visible = next.coverage * next.surface.opacity;
    const float hot = visible * float(next.heat > 0.0F);
    const auto alone = [&] {
        const auto& shown = retained > 0.0F ? mean : next;
        const auto surface = with<&metal_surface_properties::opacity>(shown.surface, (retained + visible) / covered);
        return with<&material_texel::surface, &material_texel::coverage>(shown, surface, covered);
    };
    const auto together = [&]() -> material_texel {
        const float area = next.coverage / covered;
        const float share = safe_div(visible, retained + visible, area);
        const auto average = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
        const auto carried = [&](const float a, const float b) { return Mixture::of(share, {a, b}); };
        const auto spread = [&](const float2 d) { return share * (1.0F - share) * float3(metal::dot(d, d), d.x * d.x - d.y * d.y, 2.0F * d.x * d.y); };
        const float3 base = spread(float2(next.slope) - float2(mean.slope));
        const float3 coat = spread(float2(next.coat_slope) - float2(mean.coat_slope));
        const float density = average(mean.glint_density, next.glint_density);
        const float coarse = average(mean.coarse_glint_density, next.coarse_glint_density);
        const auto glinting = [](const float crowd, const float roughness) { return crowd * roughness * roughness; };
        const auto porous = carried(mean.pores, next.pores);
        const auto& front = visible > largest ? next : mean;
        return {
            .surface = phase_mixed(mean.surface, next.surface, area, true),
            .height = average(mean.height, next.height),
            .slope = average(float2(mean.slope), float2(next.slope)),
            .slope_variance = average(mean.slope_variance, next.slope_variance) + base.x,
            .coat_height = average(mean.coat_height, next.coat_height),
            .coat_slope = average(float2(mean.coat_slope), float2(next.coat_slope)),
            .coat_slope_variance = average(mean.coat_slope_variance, next.coat_slope_variance) + coat.x,
            .pores = average(mean.pores, next.pores),
            .pore_depth = porous.mean(mean.pore_depth, next.pore_depth),
            .moisture = porous.mean(mean.moisture, next.moisture),
            .hardness = average(mean.hardness, next.hardness),
            .oxide = average(mean.oxide, next.oxide),
            .deposit = average(mean.deposit, next.deposit),
            .wear = average(mean.wear, next.wear),
            .worn = average(mean.worn, next.worn),
            .edge_distance = average(mean.edge_distance, next.edge_distance),
            .corner_distance = front.corner_distance,
            .boundary_distance = front.boundary_distance,
            .contact = front.contact,
            .contact_height = front.contact_height,
            .projection = average(mean.projection, next.projection),
            .rain = average(mean.rain, next.rain),
            .washed = average(mean.washed, next.washed),
            .heat = Mixture::of(0.5F, {fired, hot}).mean(mean.heat, next.heat),
            .age = front.age,
            .loose = average(mean.loose, next.loose),
            .water = average(mean.water, next.water),
            .matter = carried(mean.loose, next.loose).mean(float3(mean.matter), float3(next.matter)),
            .piece_depth = front.piece_depth,
            .sky = average(float3(mean.sky), float3(next.sky)),
            .visibility = average(mean.visibility, next.visibility),
            .facing = average(float3(mean.facing), float3(next.facing)),
            .splash = average(mean.splash, next.splash),
            .convexity = average(float2(mean.convexity), float2(next.convexity)),
            .runoff = average(float2(mean.runoff), float2(next.runoff)),
            .flow = average(float2(mean.flow), float2(next.flow)),
            .displacement = average(float2(mean.displacement), float2(next.displacement)),
            .element = front.element,
            .piece = front.piece,
            .object = front.object,
            .instance = front.instance,
            .face = front.face,
            .lot = front.lot,
            .constituent = front.constituent,
            .region = front.region,
            .part = front.part,
            .coverage = covered,
            .constituent_edge = front.constituent_edge,
            .constituent_breadth = front.constituent_breadth,
            .joint_width = average(mean.joint_width, next.joint_width),
            .joint_depth = average(mean.joint_depth, next.joint_depth),
            .glint_density = density,
            .glint_roughness = metal::sqrt(safe_div(average(glinting(mean.glint_density, mean.glint_roughness), glinting(next.glint_density, next.glint_roughness)), density)),
            .spread_slope = average(float2(mean.spread_slope), float2(next.spread_slope)),
            .slope_covariance = average(float2(mean.slope_covariance), float2(next.slope_covariance)) + base.yz,
            .coat_slope_covariance = average(float2(mean.coat_slope_covariance), float2(next.coat_slope_covariance)) + coat.yz,
            .recess = average(mean.recess, next.recess),
            .recess_extent = (1.0F - share) * mean.recess_extent[0] < share * next.recess_extent[0] ? float2(next.recess_extent) : float2(mean.recess_extent),
            .constituent_cleavage = front.constituent_cleavage,
            .coarse_glint_density = coarse,
            .coarse_glint_roughness =
                metal::sqrt(safe_div(average(glinting(mean.coarse_glint_density, mean.coarse_glint_roughness), glinting(next.coarse_glint_density, next.coarse_glint_roughness)), coarse)),
            .coarse_glint_share = safe_div(average(mean.coarse_glint_share * mean.coarse_glint_density, next.coarse_glint_share * next.coarse_glint_density), coarse),
            .leveled = average(mean.leveled, next.leveled),
            .wall = front.wall,
        };
    };
    return {mean.coverage == 0.0F ? next : (retained > 0.0F) == (visible > 0.0F) ? together() : alone(), metal::max(largest, visible), fired + hot};
}

#endif
