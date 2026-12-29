#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

#ifdef __cplusplus
#define CHANNEL(source, lanes)
#define COLORED
#define SOURCES(...)
#define TRANSFORM(transform)
#define EXCHANGE(first, last)
#define EXCHANGED
#else
#define COLORED ANNOTATED("colored", 1)
#define SOURCES(...) ANNOTATED("sources", __VA_ARGS__)
#define TRANSFORM(transform) ANNOTATED("transform", material_transform_##transform)
#define EXCHANGE(first, last) ANNOTATED("exchange", first, last)
#define EXCHANGED ANNOTATED("exchanged", 1)
#define CHANNEL(source, lanes) ANNOTATED("channel", source, lanes)
#endif

#define UNBOUNDED __FLT_MAX__

#define MATERIAL_SURFACE(SURFACE) \
    SURFACE(base, 0U, 4, base, COLORED EXCHANGE("base_color", "base_weight")) \
    SURFACE(conductor, 4U, 4, conductor, COLORED) \
    SURFACE(base_metalness, 7U, 1, conductor, EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface that is metal")) \
    SURFACE(edge_tint, 8U, 3, edge, COLORED) \
    SURFACE(base_diffuse_roughness, 11U, 1, diffuse_roughness, EXCHANGED) \
    SURFACE(specular, 12U, 4, specular, COLORED EXCHANGE("specular_color", "specular_weight")) \
    SURFACE(specular_roughness, 16U, 1, roughness, EXCHANGED) \
    SURFACE(specular_ior, 17U, 1, ior, EXCHANGED) \
    SURFACE(anisotropy, 18U, 2, anisotropy, TRANSFORM(moment)) \
    SURFACE(haze_roughness, 20U, 1, haze_roughness,) \
    SURFACE(retroreflection, 21U, 1, retroreflection,) \
    SURFACE(haze_anisotropy, 22U, 2, haze_anisotropy, TRANSFORM(moment)) \
    SURFACE(transmission, 24U, 4, transmission, COLORED EXCHANGE("transmission_color", "transmission_weight")) \
    SURFACE(scattering, 28U, 3, scattering, COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cloudiness of the clear body, linear Rec.709")) \
    SURFACE(transmission_scatter_anisotropy, 31U, 1, scattering, EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the clear body scatters light in, from backward to forward")) \
    SURFACE(transmission_depth, 32U, 1, transmission_depth, EXCHANGED) \
    SURFACE(dispersion, 33U, 1, dispersion,) \
    SURFACE(thickness, 34U, 1, thickness,) \
    SURFACE(geometry_thin_walled, 35U, 1, thin_wall, EXCHANGED) \
    SURFACE(subsurface, 36U, 4, subsurface, COLORED EXCHANGE("subsurface_color", "subsurface_weight")) \
    SURFACE(subsurface_radius, 40U, 3, subsurface_radius, EXCHANGE("subsurface_radius_scale", "") PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Mean free path for each band")) \
    SURFACE(subsurface_scatter_anisotropy, 43U, 1, subsurface_radius, EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the body scatters light in, from backward to forward")) \
    SURFACE(coat, 44U, 4, coat, COLORED EXCHANGE("coat_color", "coat_weight")) \
    SURFACE(coat_roughness, 48U, 1, coat_roughness, EXCHANGED) \
    SURFACE(coat_ior, 49U, 1, coat_ior, EXCHANGED) \
    SURFACE(coat_anisotropy, 50U, 2, coat_anisotropy, TRANSFORM(moment)) \
    SURFACE(coat_darkening, 52U, 1, coat_darkening, EXCHANGED) \
    SURFACE(coat_thickness, 53U, 1, coat_thickness,) \
    SURFACE(fuzz_roughness, 54U, 1, fuzz_roughness, EXCHANGED) \
    SURFACE(geometry_opacity, 55U, 1, opacity, EXCHANGED) \
    SURFACE(fuzz, 56U, 4, fuzz, COLORED EXCHANGE("fuzz_color", "fuzz_weight")) \
    SURFACE(thin_film_thickness, 60U, 1, film_thickness, EXCHANGED) \
    SURFACE(thin_film_ior, 61U, 1, film_ior, EXCHANGED) \
    SURFACE(conductor_weight, 62U, 1, conductor_weight,) \
    SURFACE(thin_film_weight, 63U, 1, film_weight, EXCHANGED) \
    SURFACE(emission, 64U, 4, emission, COLORED EXCHANGE("emission_color", "emission_luminance")) \
    SURFACE(haze, 68U, 4, haze, COLORED) \
    SURFACE(fluorescence, 72U, 4, fluorescence, COLORED) \
    SURFACE(fluorescence_band, 76U, 2, fluorescence_band,) \
    SURFACE(fuzz_lean, 78U, 2, fuzz_lean, TRANSFORM(gradient)) \
    SURFACE(metamerism, 80U, 4, metamerism,) \
    SURFACE(haze_within, 84U, 1, haze_within,) \
    SURFACE(thin_film_on_coat, 85U, 1, film_on_coat,) \
    SURFACE(haze_lean, 86U, 2, haze_lean, TRANSFORM(gradient))

#define MATERIAL_PROPERTIES(HELD, AROUND, SEEN) \
    HELD(height, 88U, 1, (0.0F), area, Dual<2>, height, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the substance")) \
    SEEN(slope, 89U, 2, (0.0F, 0.0F), area, base.slope, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the substance per meter to the right and down")) \
    SEEN(slope_variance, 91U, 1, (0.0F), area, base.slope_variance(), PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope a texel hides, both axes together")) \
    HELD(coat_height, 92U, 1, (0.0F), area, Dual<2>, coat, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the outermost surface, loose matter and clear coats included, equal to height where nothing lies on top")) \
    SEEN(coat_slope, 93U, 2, (0.0F, 0.0F), area, coat.slope, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the outermost surface per meter to the right and down")) \
    SEEN(coat_slope_variance, 95U, 1, (0.0F), area, coat.slope_variance(), PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope the outermost surface hides, both axes together")) \
    HELD(pores, 96U, 1, (0.0F), area, Dual<2>, pores, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of the substance, including fine cells that hold moisture")) \
    HELD(pore_depth, 97U, 1, (0.0F), open, Dual<2>, pore_depth, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth the open pores reach below the face")) \
    HELD(moisture, 98U, 1, (0.0F), porous, Filtered, moisture, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores holding water")) \
    HELD(hardness, 99U, 1, (0.3F), solid, Dual<2>, hardness, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hardness on the scale of Mohs over 10")) \
    HELD(oxide, 100U, 1, (0.0F), area, float, oxide, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of corrosion")) \
    HELD(deposit, 101U, 1, (0.0F), area, float, deposit, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share under settled matter")) \
    HELD(wear, 102U, 1, (0.0F), area, float, wear, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of abrasion")) \
    HELD(worn, 103U, 1, (0.0F), area, Differential, taken, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Depth events took off the surface here, over the whole of its history")) \
    HELD(edge_distance, 104U, 1, (-__FLT_MAX__), own, Dual<2>, edge, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the edge of the unit, negative inside")) \
    HELD(corner_distance, 105U, 1, (UNBOUNDED), front, float, corner_distance, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance to the nearest inside corner, the largest number where none is near")) \
    HELD(boundary_distance, 106U, 1, (UNBOUNDED), front, float, boundary_distance, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance to the nearest free boundary, the largest number where none is near")) \
    HELD(contact, 107U, 1, (UNBOUNDED), front, float, contact, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way through the air to the nearest other piece, 0 where they touch and the largest number where none is near")) \
    AROUND(contact_height, 108U, 1, (UNBOUNDED), front, float, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Rise above the line where the body meets what it stands on, against gravity and negative below it, the largest number where it meets nothing")) \
    SEEN(projection, 109U, 1, (0.0F), area, held.unit.projection, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way the layout sets the unit proud of its wall")) \
    AROUND(rain, 110U, 1, (1.0F), area, float, PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the rain a free face there takes that arrives, over 1 where a roof edge or the wind brings more")) \
    AROUND(washed, 111U, 1, (0.0F), area, float, PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "What water carried here, in the unit of the property it was taken from")) \
    HELD(heat, 112U, 1, (0.0F), fired, float, heat, PARAMETER(parameter_unit_kelvin, 0.0F, __FLT_MAX__, "Temperature the piece reached in firing, 0 where it was never fired")) \
    HELD(age, 113U, 1, (UNBOUNDED), front, float, age, PARAMETER(parameter_unit_year, 0.0F, __FLT_MAX__, "Time since this face was laid or opened, the largest number where it is as old as the body")) \
    AROUND(loose, 114U, 1, (0.0F), area, Dual<2>, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of loose matter, which the height of the coat includes")) \
    AROUND(water, 115U, 1, (0.0F), area, Dual<2>, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of standing water")) \
    AROUND(matter, 116U, 3, (0.0F, 0.0F, 0.0F), gathered, float3, COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the loose matter when dry, linear Rec.709")) \
    SEEN(piece_depth, 119U, 1, (0.0F), front, piece.depth, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth the walls around that piece reach below the face")) \
    SEEN(sky, 120U, 3, (0.0F, 0.0F, 1.0F), area, around.sky, TRANSFORM(direction_down) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Mean direction of the open sky, x to the right, y down and z outward")) \
    SEEN(visibility, 123U, 1, (1.0F), area, around.visibility.value * held.local_visibility, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky before its face the texel sees, 1 for a wall or a floor in the open")) \
    AROUND(facing, 124U, 3, (0.0F, 1.0F, 0.0F), area, float3, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit gravity to the right and down, and the outward normal against up")) \
    AROUND(splash, 127U, 1, (0.0F), area, float, PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the rain thrown back from the ground that arrives")) \
    SEEN(convexity, 128U, 2, (0.0F, 0.0F), area, around.shapes[0].convexity, PARAMETER(parameter_unit_per_meter, -__FLT_MAX__, __FLT_MAX__, "Largest and smallest curvature, positive on crests")) \
    SEEN(runoff, 130U, 2, (0.0F, 0.0F), area, float2(around.runoff[0].value, around.runoff[1].value), TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Water leaving to the right and down")) \
    AROUND(flow, 132U, 2, (0.0F, 0.0F), area, float2, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Length of surface above whose rain passes here to the right and down")) \
    HELD(displacement, 134U, 2, (0.0F, 0.0F), area, float2, displacement, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way the surface moved to the right and down beside its height, as an overhang or a curl does")) \
    SEEN(element, 136U, 2, (0.0F, 0.0F), front, halves(held.element), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the unit the texel belongs to")) \
    SEEN(piece, 138U, 2, (0.0F, 0.0F), front, halves(piece.key), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the smallest piece the cracks and cuts leave around the texel, 0 where none part it")) \
    SEEN(object, 140U, 2, (0.0F, 0.0F), front, halves(held.object.object), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the object the host names")) \
    SEEN(instance, 142U, 2, (0.0F, 0.0F), front, halves(held.object.instance), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the copy of that object")) \
    SEEN(face, 144U, 2, (0.0F, 0.0F), front, halves(held.object.face), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the face of its mesh")) \
    SEEN(lot, 146U, 2, (0.0F, 0.0F), front, halves(held.lot), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the name of the lot the unit came from")) \
    SEEN(constituent, 148U, 1, (0.0F), front, named(held.constituent), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Substance at the texel")) \
    SEEN(region, 149U, 1, (0.0F), front, float(around.region), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Region the texel lies in")) \
    SEEN(part, 150U, 1, (0.0F), front, named(held.part), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Kind of the unit within its pattern")) \
    SEEN(coverage, 151U, 1, (1.0F), summed, coverage, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel the domain covers")) \
    HELD(constituent_edge, 152U, 1, (-__FLT_MAX__), front, Dual<2>, constituent_edge, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the border of the grain in view, negative inside, the lowest number where the body has none")) \
    HELD(constituent_breadth, 153U, 1, (UNBOUNDED), front, float, constituent_breadth, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of that grain, the largest number where the body has none")) \
    HELD(joint_width, 154U, 1, (0.0F), own, Dual<2>, gap, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the joint the texel lies in")) \
    SEEN(joint_depth, 155U, 1, (0.0F), area, metal::abs(held.gap_depth), PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of that joint below the units")) \
    SEEN(glint_density, 156U, 1, (0.0F), area, held.flakes.density.x, PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Facets that flash on their own, 0 where none stand out")) \
    SEEN(glint_roughness, 157U, 1, (0.0F), area, held.flakes.roughness.x, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the face of one facet")) \
    SEEN(spread_slope, 158U, 2, (0.0F, 0.0F), area, reach > 0.0F ? held.shape(reach).slope : base.slope, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise per meter to the right and down of the relief as light sees it that spread under the surface")) \
    SEEN(slope_covariance, 160U, 2, (0.0F, 0.0F), area, directional(base.slope_covariance), TRANSFORM(moment) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved slope variances and twice their covariance, y down")) \
    SEEN(coat_slope_covariance, 162U, 2, (0.0F, 0.0F), area, directional(coat.slope_covariance), TRANSFORM(moment) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved coat slope variances and twice their covariance, y down")) \
    HELD(recess, 164U, 1, (0.0F), area, Dual<2>, recess, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the face below the ground a groove, a scratch or an engraving was cut into")) \
    HELD(recess_extent, 165U, 2, (0.0F, 0.0F), deeper, float2, recess_extent, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth and width of the deepest marks below that ground, 0 where none states them")) \
    HELD(constituent_cleavage, 167U, 1, (0.0F), front, Dual<2>, constituent_cleavage, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the plane that grain splits along, through its middle, 0 where the body has none")) \
    SEEN(coarse_glint_density, 168U, 1, (0.0F), area, held.flakes.density.y, PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Coarser facets among those that flash on their own, 0 where all are of one kind")) \
    SEEN(coarse_glint_roughness, 169U, 1, (0.0F), area, held.flakes.roughness.y, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the face of one of them")) \
    SEEN(coarse_glint_share, 170U, 1, (0.0F), area, held.flakes.coarse, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light all facets mirror that comes off them")) \
    HELD(leveled, 171U, 1, (0.0F), area, Differential, leveled, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way the line of the face came down under tools that plane it, which a chip or a dent leaves alone")) \
    SEEN(wall, 172U, 2, (0.0F, 0.0F), front, way, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way to the right and down to the nearest wall inside the body, as a crack, a cut edge or a cleft, the largest number where none is near")) \
    SEEN(wall_lean, 174U, 1, (0.0F), front, wall.lean, PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Angle that wall leans from square to the face, above 0 where its foot lies farther off than its mouth")) \
    SEEN(wall_roughness, 175U, 1, (0.0F), front, wall.roughness, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of that wall, 0 for a clean break")) \
    SEEN(wall_depth, 176U, 1, (0.0F), front, walled ? wall.depth : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth that wall reaches below the face, 0 where none is near and the largest number where it goes through the body")) \
    SEEN(wall_share, 177U, 1, (1.0F), front, wall.share, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of that wall that stands open and mirrors, less than 1 where a crack closed again")) \
    SEEN(wall_from, 178U, 1, (0.0F), front, walled ? wall.from : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth below the face that wall begins at, 0 for one that meets the face and more in a second ply or a far pane")) \
    AROUND(dustfall, 179U, 1, (1.0F), area, float, PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the dust, soot and sand falling on a free face there that arrives")) \
    SEEN(second_wall, 180U, 2, (0.0F, 0.0F), front, other, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way to the right and down to the second wall inside the body, as a crack, a cut edge or a cleft")) \
    SEEN(second_wall_lean, 182U, 1, (0.0F), front, second.lean, PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Angle that wall leans from square to the face, above 0 where its foot lies farther off than its mouth")) \
    SEEN(second_wall_roughness, 183U, 1, (0.0F), front, second.roughness, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of that wall, 0 for a clean break")) \
    SEEN(second_wall_depth, 184U, 1, (0.0F), front, paired ? second.depth : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth that wall reaches below the face, 0 where none is near and the largest number where it goes through the body")) \
    SEEN(second_wall_share, 185U, 1, (1.0F), front, second.share, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of that wall that stands open and mirrors, less than 1 where a crack closed again")) \
    SEEN(second_wall_from, 186U, 1, (0.0F), front, paired ? second.from : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth below the face that wall begins at, 0 for one that meets the face and more in a second ply or a far pane")) \
    SEEN(cavity, 187U, 1, (0.0F), front, held.cavity, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the gas between panes, 0 for one pane")) \
    SEEN(drop_slope, 188U, 2, (0.0F, 0.0F), front, float2(held.drop_slope), TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Slope of liquid on the far face of the cavity")) \
    SEEN(front_glass, 190U, 1, (0.0F), front, held.front_glass, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Thickness of the pane before the cavity")) \
    SEEN(drop_index, 191U, 1, (1.0F), front, held.drop_index, PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of liquid on the far face of the cavity")) \
    SEEN(open_pores, 192U, 1, (0.0F), area, held.opened().value, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face open to a filler, excluding fine cells")) \
    SEEN(stage, 193U, 1, (0.0F), front, named(held.formed_by), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 16777215.0F, "Node of the last visible material at a sampled point, counting from 1, 0 for none or outside point sampling")) \
    SEEN(sheet_ior, 194U, 1, (1.0F), suspended, held.sheet.ior, PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index at the free sheet")) \
    SEEN(reverse_roughness, 195U, 1, (0.0F), suspended, held.sheet.roughness.y, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness on the underside of the sheet")) \
    SEEN(sheet_height, 196U, 1, (0.0F), suspended, held.sheet.height.x, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the outer face above the reference plane")) \
    SEEN(reverse_height, 197U, 1, (0.0F), suspended, held.sheet.height.y, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the underside of the sheet")) \
    SEEN(sheet_coverage, 198U, 1, (0.0F), footprint, held.sheet.cover, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Projected area fraction of suspended material")) \
    SEEN(sheet_roughness, 199U, 1, (0.0F), suspended, held.sheet.roughness.x, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the top face of the sheet")) \
    SEEN(sheet_color, 200U, 3, (0.0F, 0.0F, 0.0F), suspended, held.sheet.face.rgb, COLORED PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Color of the sheet from above, linear Rec.709")) \
    SEEN(sheet_metalness, 203U, 1, (0.0F), suspended, held.sheet.face.a, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Metal share of the sheet face")) \
    SEEN(reverse_color, 204U, 3, (0.0F, 0.0F, 0.0F), suspended, held.sheet.back.rgb, COLORED PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Color of the sheet from below and along its cut, linear Rec.709")) \
    SEEN(reverse_metalness, 207U, 1, (0.0F), suspended, held.sheet.back.a, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Metal share of the underside"))

#define MATERIAL_DERIVED(DERIVED) \
    DERIVED(color, 256U, 4, material_property_base, (material_property_base, material_property_conductor, material_property_conductor_weight, material_property_haze, material_property_haze_within, material_property_geometry_opacity), float4(sent_back(), held(material_property_geometry_opacity).x), COLORED PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Color of the body and the metal together, linear Rec.709, and opacity")) \
    DERIVED(geometry_normal, 260U, 3, material_property_sky, (material_property_slope), normal(material_property_slope), TRANSFORM(direction_up) EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the substance faces, x to the right and y up")) \
    DERIVED(geometry_coat_normal, 264U, 3, material_property_sky, (material_property_coat_slope), normal(material_property_coat_slope), TRANSFORM(direction_up) EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the outermost surface faces, x to the right and y up")) \
    DERIVED(resolved_roughness, 268U, 1, material_property_specular_roughness, (material_property_specular_roughness, material_property_slope_variance), width(resolved(core())), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness with the relief a texel hides")) \
    DERIVED(coat_resolved_roughness, 272U, 1, material_property_coat_roughness, (material_property_coat_roughness, material_property_coat_slope_variance), width(coat()), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the coat with the relief a texel hides")) \
    DERIVED(haze_resolved_roughness, 276U, 1, material_property_haze_roughness, (material_property_haze_roughness, material_property_slope_variance), width(resolved(broad())), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the second highlight with the relief a texel hides")) \
    DERIVED(direction, 280U, 2, material_property_anisotropy, (material_property_specular_roughness, material_property_anisotropy, material_property_slope_variance, material_property_slope_covariance), direction(resolved(core())), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy and its angle in radians, y up, with the relief a texel hides")) \
    DERIVED(coat_direction, 284U, 2, material_property_coat_anisotropy, (material_property_coat_roughness, material_property_coat_anisotropy, material_property_coat_slope_variance, material_property_coat_slope_covariance), direction(coat()), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of the coat and its angle in radians, y up, with the relief a texel hides")) \
    DERIVED(haze_direction, 288U, 2, material_property_haze_anisotropy, (material_property_haze_roughness, material_property_haze_anisotropy, material_property_slope_variance, material_property_slope_covariance), direction(resolved(broad())), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of the second highlight and its angle in radians, y up, with the relief a texel hides")) \
    DERIVED(joined_roughness, 292U, 1, material_property_specular_roughness, (material_property_specular_roughness, material_property_haze_roughness, material_property_haze, material_property_haze_within, material_property_slope_variance), width(resolved(joined())), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of one highlight that stands for both, with the relief a texel hides, for a reader that has one")) \
    DERIVED(joined_direction, 296U, 2, material_property_anisotropy, (material_property_specular_roughness, material_property_anisotropy, material_property_haze_roughness, material_property_haze_anisotropy, material_property_haze, material_property_haze_within, material_property_slope_variance, material_property_slope_covariance), direction(resolved(joined())), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of that one highlight and its angle in radians, y up"))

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

#define TEXEL_1 float
#define TEXEL_2 packed_float2
#define TEXEL_3 packed_float3
#define TEXEL_4 packed_float4
#define TEXEL_ROW(name, number, lanes, ...) TEXEL_##lanes name;

typedef struct material_texel {
    shading_surface_properties surface;
    MATERIAL_PROPERTIES(TEXEL_ROW, TEXEL_ROW, TEXEL_ROW)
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
    float fired_area MEANING("Visible area that was fired, which weighs heat");
#ifdef __METAL_VERSION__
    auto joined(const thread material_texel& next) const -> Material_area;
#endif
};
#endif

#define SURFACE_ROW(name, number, lanes, member, ...) material_property_##name CHANNEL(number, lanes) STATED_BY(shading_surface_properties, member) __VA_ARGS__ = number,
#define HELD_ROW(name, number, lanes, start, weight, type, member, ...) material_property_##name CHANNEL(number, lanes) __VA_ARGS__ = number,
#define SEEN_ROW(name, number, lanes, start, weight, source, ...) material_property_##name CHANNEL(number, lanes) __VA_ARGS__ = number,
#define DERIVED_ROW(name, number, lanes, source, sources, expression, ...) \
    material_property_##name CHANNEL(source, lanes) \
    SOURCES sources __VA_ARGS__ = number,

typedef enum __attribute__((enum_extensibility(closed))) material_property : uint32_t {
    MATERIAL_SURFACE(SURFACE_ROW) MATERIAL_PROPERTIES(HELD_ROW, SEEN_ROW, SEEN_ROW) MATERIAL_DERIVED(DERIVED_ROW)
} material_property;

enum { material_texel_rows = sizeof(material_texel) / sizeof(packed_float4) };

#define SURFACE_PLACE(name, number, lanes, member, ...) static_assert(__builtin_offsetof(shading_surface_properties, member) <= number * sizeof(float) && number % 4U + lanes <= 4U);
#define TEXEL_PLACE(name, number, lanes, ...) static_assert(__builtin_offsetof(material_texel, name) == number * sizeof(float) && number % 4U + lanes <= 4U);

MATERIAL_SURFACE(SURFACE_PLACE)
MATERIAL_PROPERTIES(TEXEL_PLACE, TEXEL_PLACE, TEXEL_PLACE)
static_assert(material_texel_rows * sizeof(packed_float4) == sizeof(material_texel) && alignof(material_texel) == 16U);
static_assert(material_texel_rows <= sizeof(uint64_t) * 8U && material_property_color >= material_texel_rows * 4U);
static_assert(material_property_constituent - material_property_element == 12U && material_property_part - material_property_element == 14U);
static_assert(sizeof(material_survey) == sizeof(material_texel) + 16U && __builtin_offsetof(material_survey, varying) == sizeof(material_texel));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROPERTIES]

#ifdef __cplusplus
static inline bool material_property_is_identity(const uint32_t property) {
    return (property >= material_property_element && property <= material_property_part) || property == material_property_stage;
}

static inline bool material_property_is_measured(const uint32_t property) {
    return property == material_property_sky || property == material_property_visibility || property == material_property_convexity;
}

static inline bool material_property_is_split(const uint32_t property) { return property >= material_property_element && property < material_property_constituent; }
#endif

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
    const float share = most >= __FLT_MIN__ ? 1.0F / most : 0.0F;
    const material_highlight resolved = {__builtin_sqrtf(__builtin_sqrtf(whole < 1.0F ? whole : 1.0F)), {leaning.x * share, leaning.y * share}};
    return resolved;
}

static inline material_highlight material_highlight_joined(const material_highlight first, const material_highlight second, const float second_share) {
    const float own = (1.0F - second_share) * first.roughness * first.roughness * (first.roughness * first.roughness);
    const float other = second_share * second.roughness * second.roughness * (second.roughness * second.roughness);
    const float power = own + other;
    const float share = power >= __FLT_MIN__ ? 1.0F / power : 0.0F;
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

#define ROWS_ROW(name, number, lanes, source, sources, ...) property == material_property_##name ? material_stored_rows sources:

static constexpr auto material_property_rows(material_property property) -> uint64_t { return MATERIAL_DERIVED(ROWS_ROW) material_stored_rows(property); }

#define STATED_ROW(name, ...) property == material_property_##name ||
#define DERIVED_FROM(...)

MEANING("One a surface holds and does not work out of others, so a supply, a join and an adjustment can state it") static constexpr auto material_property_is_stated(material_property property)
    -> bool {
    return MATERIAL_SURFACE(STATED_ROW) MATERIAL_PROPERTIES(STATED_ROW, STATED_ROW, DERIVED_FROM) material_property_is_measured(property) || property == material_property_runoff
           || property == material_property_element || property == material_property_lot || property == material_property_constituent || property == material_property_region
           || property == material_property_part || property == material_property_glint_density || property == material_property_glint_roughness || property == material_property_coarse_glint_density
           || property == material_property_coarse_glint_roughness || property == material_property_coarse_glint_share;
}
#endif

#ifdef __cplusplus
#define LANES_ROW(name, number, lanes, ...) property == material_property_##name ? lanes##U:

static inline uint32_t material_property_lanes(const uint32_t property) { return MATERIAL_SURFACE(LANES_ROW) MATERIAL_PROPERTIES(LANES_ROW, LANES_ROW, LANES_ROW) MATERIAL_DERIVED(LANES_ROW) 0U; }

static inline uint32_t material_row_slice(const uint64_t rows, const uint32_t row) {
    const uint64_t below = rows & ((uint64_t(1U) << row) - 1U);
    return uint32_t(__builtin_popcount(uint32_t(below))) + uint32_t(__builtin_popcount(uint32_t(below >> 32U)));
}
#endif

#define START_1(value) value
#define START_2(...) {__VA_ARGS__}
#define START_3(...) {__VA_ARGS__}
#define START_4(...) {__VA_ARGS__}
#define START_ROW(name, number, lanes, start, ...) .name = START_##lanes start,

static inline material_texel material_texel_unformed(void) {
    const material_texel texel = {.surface = shading_surface_properties_dielectric, MATERIAL_PROPERTIES(START_ROW, START_ROW, START_ROW)};
    return texel;
}

#undef UNBOUNDED

#ifdef __METAL_VERSION__

template <typename Texture>
static inline auto texel_weights(const Texture texture, const float2 uv) -> float4 {
    const float2 t = metal::fract(uv * float2(texture_extent(texture)) - 0.5F);
    return float4(1.0F - t.x, t.xx, 1.0F - t.x) * float4(t.yy, 1.0F - t.yy);
}

template <typename Texture, typename... Slice>
[[gnu::always_inline]] static inline auto sampled_properties(const Texture texture, const metal::sampler by, const float2 uv, const uint4 properties, const Slice... slice) -> float4 {
    const float4 value = texture.sample(by, uv, slice..., metal::level(0.0F));
    const auto lane = [&](const uint property, const float held, const auto& gather) {
        return (property == material_property_thickness || property == material_property_transmission_depth) && held > 0.0F ? mean_depth(gather(), texel_weights(texture, uv)) : held;
    };
    return float4(lane(properties.x, value.x, [&] { return texture.gather(by, uv, slice..., int2(0), metal::component::x); }),
        lane(properties.y, value.y, [&] { return texture.gather(by, uv, slice..., int2(0), metal::component::y); }),
        lane(properties.z, value.z, [&] { return texture.gather(by, uv, slice..., int2(0), metal::component::z); }),
        lane(properties.w, value.w, [&] { return texture.gather(by, uv, slice..., int2(0), metal::component::w); }));
}

#define VALUE_ROW(name, number, lanes, source, sources, expression, ...) property == material_property_##name ? expression:

template <typename Row>
static inline auto property_value(const Row row, const uint property) -> float4 {
    constexpr uint lanes = sizeof(float4) / sizeof(float);
    const auto held = [&](const uint named) {
        const float4 stored = row(named / lanes);
        const auto lane = [&](const uint next) { return named % lanes + next < lanes ? stored[named % lanes + next] : 0.0F; };
        return float4(lane(0U), lane(1U), lane(2U), lane(3U));
    };
    const auto normal = [&](const uint slope) { return float4(float3(material_slope_normal(packed_float2(held(slope).xy))), 0.0F); };
    const auto moment = [&](const uint named) { return packed_float2(held(named).xy); };
    const auto highlight = [&](const uint roughness, const uint anisotropy) { return material_highlight{held(roughness).x, moment(anisotropy)}; };
    const auto resolved = [&](const material_highlight own) { return material_highlight_resolved(own, held(material_property_slope_variance).x, moment(material_property_slope_covariance)); };
    const auto core = [&] { return highlight(material_property_specular_roughness, material_property_anisotropy); };
    const auto broad = [&] { return highlight(material_property_haze_roughness, material_property_haze_anisotropy); };
    const auto joined = [&] {
        const float4 haze = held(material_property_haze);
        return material_highlight_joined(core(), broad(), haze.a * metal::dot(haze.rgb, float3(1.0F / 3.0F)) * (1.0F - held(material_property_haze_within).x));
    };
    const auto coat = [&] {
        return material_highlight_resolved(
            highlight(material_property_coat_roughness, material_property_coat_anisotropy), held(material_property_coat_slope_variance).x, moment(material_property_coat_slope_covariance));
    };
    const auto sent_back = [&] {
        const auto whole = [&](const uint named) { return packed_float4(held(named)); };
        return float3(shading_surface_color(
            whole(material_property_base), whole(material_property_conductor), held(material_property_conductor_weight).x, whole(material_property_haze), held(material_property_haze_within).x));
    };
    const auto width = [](const material_highlight seen) { return float4(seen.roughness, 0.0F, 0.0F, 0.0F); };
    const auto direction = [](const material_highlight seen) { return float4(float2(material_moment_direction(seen.moment)), 0.0F, 0.0F); };
    return MATERIAL_DERIVED(VALUE_ROW) held(property);
}

template <typename Step>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step) {
    return [&]<uint... Row>(metal::integer_sequence<uint, Row...>)
               __attribute__((always_inline)) { return (... + step(Row, reinterpret_cast<const float4*>(&texel)[Row])); }(metal::make_integer_sequence<uint, material_texel_rows>{});
}

// --- [FACETS]

static inline auto flakes_of(const material_texel& texel) -> graphics::shading::Flakes {
    return {float2(texel.glint_density, texel.coarse_glint_density), float2(texel.glint_roughness, texel.coarse_glint_roughness), texel.coarse_glint_share};
}

// --- [REDUCTION]

#define WIDE_1 float
#define WIDE_2 float2
#define WIDE_3 float3
#define WIDE_4 float4
#define AVERAGE_ROW(name, number, lanes, start, weight, ...) .name = weight(WIDE_##lanes(mean.name), WIDE_##lanes(next.name)),

[[gnu::always_inline]] inline auto Material_area::joined(const thread material_texel& next) const -> Material_area {
    const float covered = mean.coverage + next.coverage;
    const float retained = mean.coverage * mean.surface.opacity;
    const float visible = next.coverage * next.surface.opacity;
    const float hot = visible * float(next.heat > 0.0F);
    const auto alone = [&]() __attribute__((always_inline)) {
        const auto& shown = retained > 0.0F ? mean : next;
        const auto surface = with<&shading_surface_properties::opacity>(shown.surface, (retained + visible) / covered);
        return with<&material_texel::surface, &material_texel::coverage>(shown, surface, covered);
    };
    const auto together = [&]() __attribute__((always_inline)) -> material_texel {
        const float fraction = next.coverage / covered;
        const float share = safe_div(visible, retained + visible, fraction);
        const auto front = [nearer = visible > largest](const auto a, const auto b) { return nearer ? b : a; };
        const auto area = [&](const auto a, const auto b) { return metal::mix(a, b, share); };
        const auto summed = [](const float a, const float b) { return a + b; };
        const auto deeper = [&](const float2 a, const float2 b) { return (1.0F - share) * a.x < share * b.x ? b : a; };
        const auto carried = [](const float part, const float a, const float b) { return [weight = Mixture::of(part, {a, b})](const auto x, const auto y) { return weight.mean(x, y); }; };
        const auto footprint = [&](const float a, const float b) { return metal::mix(a, b, fraction); };
        const auto suspended = carried(fraction, mean.sheet_coverage, next.sheet_coverage);
        const auto open = carried(share, mean.open_pores, next.open_pores);
        const auto porous = carried(share, mean.pores, next.pores);
        const auto gathered = carried(share, mean.loose, next.loose);
        const auto fired = carried(0.5F, fired_area, hot);
        const auto solid = area;
        const auto own = area;
        const auto parted = [&](const float2 d) { return share * (1.0F - share) * float3(metal::dot(d, d), d.x * d.x - d.y * d.y, 2.0F * d.x * d.y); };
        const float3 base = parted(float2(next.slope) - float2(mean.slope));
        const float3 coat = parted(float2(next.coat_slope) - float2(mean.coat_slope));
        const auto flakes = flakes_of(mean).mixed(flakes_of(next), share);
        const material_texel texel = {.surface = phase_mixed(mean.surface, next.surface, fraction, true), MATERIAL_PROPERTIES(AVERAGE_ROW, AVERAGE_ROW, AVERAGE_ROW)};
        return with<&material_texel::slope_variance,
            &material_texel::slope_covariance,
            &material_texel::coat_slope_variance,
            &material_texel::coat_slope_covariance,
            &material_texel::glint_density,
            &material_texel::glint_roughness,
            &material_texel::coarse_glint_density,
            &material_texel::coarse_glint_roughness,
            &material_texel::coarse_glint_share>(texel,
            texel.slope_variance + base.x,
            float2(texel.slope_covariance) + base.yz,
            texel.coat_slope_variance + coat.x,
            float2(texel.coat_slope_covariance) + coat.yz,
            flakes.density.x,
            flakes.roughness.x,
            flakes.density.y,
            flakes.roughness.y,
            flakes.coarse);
    };
    const bool both = (retained > 0.0F) == (visible > 0.0F) || mean.sheet_coverage + next.sheet_coverage > 0.0F;
    return {mean.coverage == 0.0F ? next : both ? together() : alone(), metal::max(largest, visible), fired_area + hot};
}

#endif
