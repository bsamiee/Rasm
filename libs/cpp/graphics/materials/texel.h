#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/properties.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/textures.h"
#elifdef __cplusplus
#include <array>
#include <bit>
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
#define SOURCES(...) DESCRIBED("", "sources" __VA_ARGS__)
#define TRANSFORM(transform) ANNOTATED("transform", material_transform_##transform)
#define EXCHANGE(first, last) ANNOTATED("exchange", first, last)
#define EXCHANGED ANNOTATED("exchanged", 1)
#define CHANNEL(source, lanes) ANNOTATED("channel", source, lanes)
#endif

#define UNBOUNDED __FLT_MAX__

#define MATERIAL_SURFACE(SURFACE, FOURTH) \
    SURFACE(base, 4, base, COLORED EXCHANGE("base_color", "base_weight")) \
    SURFACE(conductor, 4, conductor, COLORED) \
    FOURTH(base_metalness, 1, conductor, EXCHANGED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the surface that is metal")) \
    SURFACE(edge_tint, 3, edge, COLORED) \
    SURFACE(base_diffuse_roughness, 1, diffuse_roughness, EXCHANGED) \
    SURFACE(specular, 4, specular, COLORED EXCHANGE("specular_color", "specular_weight")) \
    SURFACE(specular_roughness, 1, roughness, EXCHANGED) \
    SURFACE(specular_ior, 1, ior, EXCHANGED) \
    SURFACE(anisotropy, 2, anisotropy, TRANSFORM(moment)) \
    SURFACE(haze_roughness, 1, haze_roughness,) \
    SURFACE(retroreflection, 1, retroreflection,) \
    SURFACE(haze_anisotropy, 2, haze_anisotropy, TRANSFORM(moment)) \
    SURFACE(transmission, 4, transmission, COLORED EXCHANGE("transmission_color", "transmission_weight")) \
    SURFACE(scattering, 3, scattering, COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Cloudiness of the clear body, linear Rec.709")) \
    FOURTH(transmission_scatter_anisotropy, 1, scattering, EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the clear body scatters light in, from backward to forward")) \
    SURFACE(transmission_depth, 1, transmission_depth, EXCHANGED) \
    SURFACE(dispersion, 1, dispersion,) \
    SURFACE(thickness, 1, thickness,) \
    SURFACE(geometry_thin_walled, 1, thin_wall, EXCHANGED) \
    SURFACE(subsurface, 4, subsurface, COLORED EXCHANGE("subsurface_color", "subsurface_weight")) \
    SURFACE(subsurface_radius, 3, subsurface_radius, EXCHANGE("subsurface_radius_scale", "") PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Mean free path for each band")) \
    FOURTH(subsurface_scatter_anisotropy, 1, subsurface_radius, EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the body scatters light in, from backward to forward")) \
    SURFACE(coat, 4, coat, COLORED EXCHANGE("coat_color", "coat_weight")) \
    SURFACE(coat_roughness, 1, coat_roughness, EXCHANGED) \
    SURFACE(coat_ior, 1, coat_ior, EXCHANGED) \
    SURFACE(coat_anisotropy, 2, coat_anisotropy, TRANSFORM(moment)) \
    SURFACE(coat_darkening, 1, coat_darkening, EXCHANGED) \
    SURFACE(coat_thickness, 1, coat_thickness,) \
    SURFACE(fuzz_roughness, 1, fuzz_roughness, EXCHANGED) \
    SURFACE(geometry_opacity, 1, opacity, EXCHANGED) \
    SURFACE(fuzz, 4, fuzz, COLORED EXCHANGE("fuzz_color", "fuzz_weight")) \
    SURFACE(thin_film_thickness, 1, film_thickness, EXCHANGED) \
    SURFACE(thin_film_ior, 1, film_ior, EXCHANGED) \
    SURFACE(conductor_weight, 1, conductor_weight,) \
    SURFACE(thin_film_weight, 1, film_weight, EXCHANGED) \
    SURFACE(emission, 4, emission, COLORED EXCHANGE("emission_color", "emission_luminance")) \
    SURFACE(haze, 4, haze, COLORED) \
    SURFACE(fluorescence, 4, fluorescence, COLORED) \
    SURFACE(fluorescence_band, 2, fluorescence_band,) \
    SURFACE(fuzz_lean, 2, fuzz_lean, TRANSFORM(gradient)) \
    SURFACE(metamerism, 4, metamerism,) \
    SURFACE(haze_within, 1, haze_within,) \
    SURFACE(thin_film_on_coat, 1, film_on_coat,) \
    SURFACE(haze_lean, 2, haze_lean, TRANSFORM(gradient))

#define JOIN_WEIGHT(joined, averaged, stated) joined
#define AREA_WEIGHT(joined, averaged, stated) averaged
#define STATED_WEIGHT(joined, averaged, stated) stated
#define MATERIAL_PROPERTIES(HELD, AROUND, SEEN) MATERIAL_CHANNELS(HELD, AROUND, SEEN, SEEN, SEEN, JOIN_WEIGHT)
#define MATERIAL_CHANNELS(HELD, AROUND, SEEN, NAMED, GLINT, BY) \
    HELD(height, 1, (0.0F), area, Dual<2>, height, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the substance")) \
    SEEN(slope, 2, (0.0F, 0.0F), area, base.slope, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the substance per meter to the right and down")) \
    SEEN(slope_variance, 1, (0.0F), with_spread(base.x), base.slope_variance(), PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope a texel hides, both axes together")) \
    HELD(coat_height, 1, (0.0F), BY(coating, area, lifted), Dual<2>, coat, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the outermost surface, loose matter and clear coats included, equal to height where nothing lies on top")) \
    SEEN(coat_slope, 2, (0.0F, 0.0F), area, coat.slope, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise of the outermost surface per meter to the right and down")) \
    SEEN(coat_slope_variance, 1, (0.0F), with_spread(coat.x), coat.slope_variance(), PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Mean squared length of the slope the outermost surface hides, both axes together")) \
    HELD(pores, 1, (0.0F), area, Dual<2>, pores, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Porosity of the substance, including fine cells that hold moisture")) \
    HELD(pore_depth, 1, (0.0F), BY(open, open, area), Dual<2>, pore_depth, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth the open pores reach below the face")) \
    HELD(moisture, 1, (0.0F), BY(porous, porous, area), Filtered, moisture, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores holding water")) \
    HELD(hardness, 1, (0.3F), BY(solid, area, area), Dual<2>, hardness, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Hardness on the scale of Mohs over 10")) \
    HELD(oxide, 1, (0.0F), area, float, oxide, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of corrosion")) \
    HELD(deposit, 1, (0.0F), area, float, deposit, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share under settled matter")) \
    HELD(wear, 1, (0.0F), area, float, wear, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Progress of abrasion")) \
    HELD(worn, 1, (0.0F), area, Differential, taken, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Depth events took off the surface here, over the whole of its history")) \
    HELD(edge_distance, 1, (-__FLT_MAX__), BY(front, area, front), Dual<2>, edge, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the edge of the unit, negative inside")) \
    HELD(corner_distance, 1, (UNBOUNDED), front, float, corner_distance, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance to the nearest inside corner, the largest number where none is near")) \
    HELD(boundary_distance, 1, (UNBOUNDED), front, float, boundary_distance, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance to the nearest free boundary, the largest number where none is near")) \
    HELD(contact, 1, (UNBOUNDED), front, float, contact, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way through the air to the nearest other piece, 0 where they touch and the largest number where none is near")) \
    AROUND(contact_height, 1, (UNBOUNDED), front, float, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Rise above the line where the body meets what it stands on, against gravity and negative below it, the largest number where it meets nothing")) \
    SEEN(projection, 1, (0.0F), area, held.unit.projection, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way the layout sets the unit proud of its wall")) \
    AROUND(rain, 1, (1.0F), area, float, PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the rain a free face there takes that arrives, over 1 where a roof edge or the wind brings more")) \
    AROUND(washed, 1, (0.0F), area, float, PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "What water carried here, in the unit of the property it was taken from")) \
    HELD(heat, 1, (0.0F), BY(fired, fired, area), float, heat, PARAMETER(parameter_unit_kelvin, 0.0F, __FLT_MAX__, "Temperature the piece reached in firing, 0 where it was never fired")) \
    HELD(age, 1, (UNBOUNDED), front, float, age, PARAMETER(parameter_unit_year, 0.0F, __FLT_MAX__, "Time since this face was laid or opened, the largest number where it is as old as the body")) \
    AROUND(loose, 1, (0.0F), area, Dual<2>, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of loose matter, which the height of the coat includes")) \
    AROUND(water, 1, (0.0F), area, Dual<2>, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of standing water")) \
    AROUND(matter, 3, (0.0F, 0.0F, 0.0F), BY(gathered, gathered, area), float3, COLORED PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Color of the loose matter when dry, linear Rec.709")) \
    SEEN(piece_depth, 1, (0.0F), front, piece.depth, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth the walls around that piece reach below the face")) \
    SEEN(sky, 3, (0.0F, 0.0F, 1.0F), area, around.sky, TRANSFORM(direction_down) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Mean direction of the open sky, x to the right, y down and z outward")) \
    SEEN(visibility, 1, (1.0F), area, held.sky_visibility().value, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sky before its face the texel sees, 1 for a wall or a floor in the open")) \
    AROUND(facing, 3, (0.0F, 1.0F, 0.0F), area, float3, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Unit gravity to the right and down, and the outward normal against up")) \
    AROUND(splash, 1, (0.0F), area, float, PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the rain thrown back from the ground that arrives")) \
    SEEN(convexity, 2, (0.0F, 0.0F), area, around.shapes[0].convexity, PARAMETER(parameter_unit_per_meter, -__FLT_MAX__, __FLT_MAX__, "Largest and smallest curvature, positive on crests")) \
    SEEN(runoff, 2, (0.0F, 0.0F), area, float2(around.runoff[0].value, around.runoff[1].value), TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Water leaving to the right and down")) \
    AROUND(flow, 2, (0.0F, 0.0F), area, float2, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Length of surface above whose rain passes here to the right and down")) \
    HELD(displacement, 2, (0.0F, 0.0F), area, float2, displacement, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way the surface moved to the right and down beside its height, as an overhang or a curl does")) \
    NAMED(element, 2, (0.0F, 0.0F), front, halves(held.element), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the unit the texel belongs to")) \
    SEEN(piece, 2, (0.0F, 0.0F), front, halves(piece.key), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the smallest piece the cracks and cuts leave around the texel, 0 where none part it")) \
    SEEN(object, 2, (0.0F, 0.0F), front, halves(held.object.object), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the object the host names")) \
    SEEN(instance, 2, (0.0F, 0.0F), front, halves(held.object.instance), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the copy of that object")) \
    SEEN(face, 2, (0.0F, 0.0F), front, halves(held.object.face), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the face of its mesh")) \
    NAMED(lot, 2, (0.0F, 0.0F), front, halves(held.lot), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Low and high 16 bits of the name of the lot the unit came from")) \
    NAMED(constituent, 1, (0.0F), front, named(held.constituent), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Substance at the texel")) \
    SEEN(region, 1, (0.0F), front, float(around.region), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Region the texel lies in")) \
    NAMED(part, 1, (0.0F), front, named(held.part), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 65535.0F, "Kind of the unit within its pattern")) \
    SEEN(coverage, 1, (1.0F), summed, coverage, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the texel the domain covers")) \
    HELD(constituent_edge, 1, (-__FLT_MAX__), front, Dual<2>, constituent_edge, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the border of the grain in view, negative inside, the lowest number where the body has none")) \
    HELD(constituent_breadth, 1, (UNBOUNDED), front, float, constituent_breadth, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of that grain, the largest number where the body has none")) \
    HELD(joint_width, 1, (0.0F), BY(front, area, front), Dual<2>, gap, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the joint the texel lies in")) \
    SEEN(joint_depth, 1, (0.0F), area, metal::abs(held.gap_depth), PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of that joint below the units")) \
    GLINT(glint_density, 1, (0.0F), area, flakes.density.x, PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Facets that flash on their own, 0 where none stand out")) \
    GLINT(glint_roughness, 1, (0.0F), area, flakes.roughness.x, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the face of one facet")) \
    SEEN(spread_slope, 2, (0.0F, 0.0F), area, reach > 0.0F ? held.shape(reach).slope : base.slope, TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Rise per meter to the right and down of the relief as light sees it that spread under the surface")) \
    SEEN(slope_covariance, 2, (0.0F, 0.0F), with_spread(float2(base.yz)), directional(base.slope_covariance), TRANSFORM(moment) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved slope variances and twice their covariance, y down")) \
    SEEN(coat_slope_covariance, 2, (0.0F, 0.0F), with_spread(float2(coat.yz)), directional(coat.slope_covariance), TRANSFORM(moment) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Difference of the two unresolved coat slope variances and twice their covariance, y down")) \
    HELD(recess, 1, (0.0F), area, Dual<2>, recess, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth of the face below the ground a groove, a scratch or an engraving was cut into")) \
    HELD(recess_extent, 2, (0.0F, 0.0F), BY(deeper, deeper, area), float2, recess_extent, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth and width of the deepest marks below that ground, 0 where none states them")) \
    HELD(constituent_cleavage, 1, (0.0F), front, Dual<2>, constituent_cleavage, PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Distance to the plane that grain splits along, through its middle, 0 where the body has none")) \
    GLINT(coarse_glint_density, \
        1, \
        (0.0F), \
        area, \
        flakes.density.y, \
        PARAMETER(parameter_unit_per_square_meter, 0.0F, __FLT_MAX__, "Coarser facets among those that flash on their own, 0 where all are of one kind")) \
    GLINT(coarse_glint_roughness, 1, (0.0F), area, flakes.roughness.y, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of the face of one of them")) \
    GLINT(coarse_glint_share, 1, (0.0F), area, flakes.coarse, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light all facets mirror that comes off them")) \
    HELD(leveled, 1, (0.0F), area, Differential, leveled, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Way the line of the face came down under tools that plane it, which a chip or a dent leaves alone")) \
    SEEN(wall, 2, (0.0F, 0.0F), front, way, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way to the right and down to the nearest wall inside the body, as a crack, a cut edge or a cleft, the largest number where none is near")) \
    SEEN(wall_lean, 1, (0.0F), front, wall.lean, PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Angle that wall leans from square to the face, above 0 where its foot lies farther off than its mouth")) \
    SEEN(wall_roughness, 1, (0.0F), front, wall.roughness, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of that wall, 0 for a clean break")) \
    SEEN(wall_depth, 1, (0.0F), front, walled ? wall.depth : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth that wall reaches below the face, 0 where none is near and the largest number where it goes through the body")) \
    SEEN(wall_share, 1, (1.0F), front, wall.share, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of that wall that stands open and mirrors, less than 1 where a crack closed again")) \
    SEEN(wall_from, 1, (0.0F), front, walled ? wall.from : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth below the face that wall begins at, 0 for one that meets the face and more in a second ply or a far pane")) \
    AROUND(dustfall, 1, (1.0F), area, float, PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Share of the dust, soot and sand falling on a free face there that arrives")) \
    SEEN(second_wall, 2, (0.0F, 0.0F), front, other, TRANSFORM(gradient) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Way to the right and down to the second wall inside the body, as a crack, a cut edge or a cleft")) \
    SEEN(second_wall_lean, 1, (0.0F), front, second.lean, PARAMETER(parameter_unit_radian, -1.5707964F, 1.5707964F, "Angle that wall leans from square to the face, above 0 where its foot lies farther off than its mouth")) \
    SEEN(second_wall_roughness, 1, (0.0F), front, second.roughness, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Perceptual roughness of that wall, 0 for a clean break")) \
    SEEN(second_wall_depth, 1, (0.0F), front, paired ? second.depth : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth that wall reaches below the face, 0 where none is near and the largest number where it goes through the body")) \
    SEEN(second_wall_share, 1, (1.0F), front, second.share, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Part of that wall that stands open and mirrors, less than 1 where a crack closed again")) \
    SEEN(second_wall_from, 1, (0.0F), front, paired ? second.from : 0.0F, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Depth below the face that wall begins at, 0 for one that meets the face and more in a second ply or a far pane")) \
    SEEN(cavity, 1, (0.0F), front, held.cavity, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the gas between panes, 0 for one pane")) \
    SEEN(drop_slope, 2, (0.0F, 0.0F), front, float2(held.drop_slope), TRANSFORM(gradient) PARAMETER(parameter_unit_one, -__FLT_MAX__, __FLT_MAX__, "Slope of liquid on the far face of the cavity")) \
    SEEN(front_glass, 1, (0.0F), front, held.front_glass, PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Thickness of the pane before the cavity")) \
    SEEN(drop_index, 1, (1.0F), front, held.drop_index, PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index of liquid on the far face of the cavity")) \
    SEEN(open_pores, 1, (0.0F), area, held.opened().value, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the face open to a filler, excluding fine cells")) \
    SEEN(stage, 1, (0.0F), front, named(held.formed_by), TRANSFORM(identity) PARAMETER(parameter_unit_one, 0.0F, 16777215.0F, "Node of the last visible material at a sampled point, counting from 1, 0 for none or outside point sampling")) \
    SEEN(sheet_ior, 1, (1.0F), suspended, held.sheet.ior, PARAMETER(parameter_unit_one, 1.0F, 5.0F, "Refractive index at the free sheet")) \
    SEEN(reverse_roughness, 1, (0.0F), suspended, held.sheet.roughness.y, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness on the underside of the sheet")) \
    SEEN(sheet_height, 1, (0.0F), suspended, held.sheet.height.x, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the outer face above the reference plane")) \
    SEEN(reverse_height, 1, (0.0F), suspended, held.sheet.height.y, TRANSFORM(height) PARAMETER(parameter_unit_meter, -__FLT_MAX__, __FLT_MAX__, "Height of the underside of the sheet")) \
    SEEN(sheet_coverage, 1, (0.0F), footprint, held.sheet.cover, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Projected area fraction of suspended material")) \
    SEEN(sheet_roughness, 1, (0.0F), suspended, held.sheet.roughness.x, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the top face of the sheet")) \
    SEEN(sheet_color, 3, (0.0F, 0.0F, 0.0F), suspended, held.sheet.face.rgb, COLORED PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Color of the sheet from above, linear Rec.709")) \
    SEEN(sheet_metalness, 1, (0.0F), suspended, held.sheet.face.a, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Metal share of the sheet face")) \
    SEEN(reverse_color, 3, (0.0F, 0.0F, 0.0F), suspended, held.sheet.back.rgb, COLORED PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Color of the sheet from below and along its cut, linear Rec.709")) \
    SEEN(reverse_metalness, 1, (0.0F), suspended, held.sheet.back.a, PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Metal share of the underside"))

#define MATERIAL_DERIVED(DERIVED, FROM) \
    DERIVED(color, 4, 256U, material_property_base, FROM(base) FROM(conductor) FROM(conductor_weight) FROM(haze) FROM(haze_within) FROM(geometry_opacity), sent_back(), COLORED PARAMETER(parameter_unit_one, 0.0F, 1.1F, "Color of the body and the metal together, linear Rec.709, and opacity")) \
    DERIVED(geometry_normal, 3, 260U, material_property_sky, FROM(slope), normal(material_property_slope), TRANSFORM(direction_up) EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the substance faces, x to the right and y up")) \
    DERIVED(geometry_coat_normal, 3, 264U, material_property_sky, FROM(coat_slope), normal(material_property_coat_slope), TRANSFORM(direction_up) EXCHANGED PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Direction the outermost surface faces, x to the right and y up")) \
    DERIVED(resolved_roughness, 1, 268U, material_property_specular_roughness, FROM(specular_roughness) FROM(slope_variance), width(resolved(core())), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness with the relief a texel hides")) \
    DERIVED(coat_resolved_roughness, 1, 272U, material_property_coat_roughness, FROM(coat_roughness) FROM(coat_slope_variance), width(coat()), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the coat with the relief a texel hides")) \
    DERIVED(haze_resolved_roughness, 1, 276U, material_property_haze_roughness, FROM(haze_roughness) FROM(slope_variance), width(resolved(broad())), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the second highlight with the relief a texel hides")) \
    DERIVED(direction, 2, 280U, material_property_anisotropy, FROM(specular_roughness) FROM(anisotropy) FROM(slope_variance) FROM(slope_covariance), direction(resolved(core())), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy and its angle in radians, y up, with the relief a texel hides")) \
    DERIVED(coat_direction, 2, 284U, material_property_coat_anisotropy, FROM(coat_roughness) FROM(coat_anisotropy) FROM(coat_slope_variance) FROM(coat_slope_covariance), direction(coat()), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of the coat and its angle in radians, y up, with the relief a texel hides")) \
    DERIVED(haze_direction, 2, 288U, material_property_haze_anisotropy, FROM(haze_roughness) FROM(haze_anisotropy) FROM(slope_variance) FROM(slope_covariance), direction(resolved(broad())), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of the second highlight and its angle in radians, y up, with the relief a texel hides")) \
    DERIVED(joined_roughness, 1, 292U, material_property_specular_roughness, FROM(specular_roughness) FROM(haze_roughness) FROM(haze) FROM(haze_within) FROM(slope_variance), width(resolved(joined())), PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of one highlight that stands for both, with the relief a texel hides, for a reader that has one")) \
    DERIVED(joined_direction, 2, 296U, material_property_anisotropy, FROM(specular_roughness) FROM(anisotropy) FROM(haze_roughness) FROM(haze_anisotropy) FROM(haze) FROM(haze_within) FROM(slope_variance) FROM(slope_covariance), direction(resolved(joined())), TRANSFORM(axis) PARAMETER(parameter_unit_one, -1.5707964F, 1.5707964F, "Strength of the anisotropy of that one highlight and its angle in radians, y up"))

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_transform : uint32_t {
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
#define TEXEL_ROW(name, lanes, ...) TEXEL_##lanes name;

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

#define TEXEL_OFFSET(member) (__builtin_offsetof(material_texel, member) / sizeof(float))
#define CHANNEL_ROW(name, lanes, position, ...) material_property_##name CHANNEL(position, lanes) __VA_ARGS__ = position,
#define SURFACE_ROW(name, lanes, member, ...) CHANNEL_ROW(name, lanes, TEXEL_OFFSET(surface.member), STATED_BY(shading_surface_properties, member) __VA_ARGS__)
#define FOURTH_ROW(name, lanes, member, ...) CHANNEL_ROW(name, lanes, TEXEL_OFFSET(surface.member) + 3U, STATED_BY(shading_surface_properties, member) __VA_ARGS__)
#define HELD_ROW(name, lanes, start, weight, type, member, ...) CHANNEL_ROW(name, lanes, TEXEL_OFFSET(name), __VA_ARGS__)
#define SEEN_ROW(name, lanes, start, weight, source, ...) CHANNEL_ROW(name, lanes, TEXEL_OFFSET(name), __VA_ARGS__)
#define CHANNEL_SOURCE(name) , material_property_##name
#define DERIVED_ROW(name, lanes, number, source, sources, expression, ...) material_property_##name CHANNEL(source, lanes) SOURCES(sources) __VA_ARGS__ = number,

typedef enum __attribute__((enum_extensibility(closed))) material_property : uint32_t {
    MATERIAL_SURFACE(SURFACE_ROW, FOURTH_ROW) MATERIAL_PROPERTIES(HELD_ROW, SEEN_ROW, SEEN_ROW) MATERIAL_DERIVED(DERIVED_ROW, CHANNEL_SOURCE)
} material_property;

enum { material_texel_rows = sizeof(material_texel) / sizeof(packed_float4) };

#define TEXEL_PLACE(name, lanes, ...) static_assert(material_property_##name % 4U + lanes <= 4U);

MATERIAL_SURFACE(TEXEL_PLACE, TEXEL_PLACE)
MATERIAL_PROPERTIES(TEXEL_PLACE, TEXEL_PLACE, TEXEL_PLACE)
static_assert(material_texel_rows * sizeof(packed_float4) == sizeof(material_texel) && alignof(material_texel) == 16U);
static_assert(material_texel_rows <= sizeof(uint64_t) * 8U && material_property_color >= material_texel_rows * 4U);
static_assert(material_property_constituent - material_property_element == 12U && material_property_part - material_property_element == 14U);
static_assert(sizeof(material_survey) == sizeof(material_texel) + 16U && __builtin_offsetof(material_survey, varying) == sizeof(material_texel));

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROPERTIES]

#define MEASURED_CHANNEL(property) ((property) == material_property_sky || (property) == material_property_visibility || (property) == material_property_convexity)

#ifdef __cplusplus
static constexpr bool material_property_is_measured(const uint32_t property) { return MEASURED_CHANNEL(property); }

static inline bool material_property_is_split(const uint32_t property) { return property >= material_property_element && property < material_property_constituent; }

static inline bool material_property_is_identity(const uint32_t property) {
#else
PROPERTY(material_property, isIdentity) static inline bool material_property_is_identity(const material_property property) {
#endif
    return (property >= material_property_element && property <= material_property_part) || property == material_property_stage;
}

// --- [DERIVED]

static inline packed_float3 material_slope_normal(const packed_float2 slope) {
    const float outward = 1.0F / PRECISE(sqrt)(slope.x * slope.x + slope.y * slope.y + 1.0F);
    const packed_float3 normal = {-slope.x * outward, slope.y * outward, outward};
    return normal;
}

static inline material_highlight material_highlight_resolved(const material_highlight own, const float slope_variance, const packed_float2 slope_covariance) {
    const float power = own.roughness * own.roughness * (own.roughness * own.roughness);
    const float whole = power + slope_variance;
    const packed_float2 leaning = {power * own.moment.x + slope_covariance.x, power * own.moment.y + slope_covariance.y};
    const float length = PRECISE(sqrt)(leaning.x * leaning.x + leaning.y * leaning.y);
    const float most = whole > length ? whole : length;
    const float share = most >= __FLT_MIN__ ? 1.0F / most : 0.0F;
    const material_highlight resolved = {PRECISE(sqrt)(PRECISE(sqrt)(whole < 1.0F ? whole : 1.0F)), {leaning.x * share, leaning.y * share}};
    return resolved;
}

static inline material_highlight material_highlight_joined(const material_highlight first, const material_highlight second, const float second_share) {
    const float own = (1.0F - second_share) * first.roughness * first.roughness * (first.roughness * first.roughness);
    const float other = second_share * second.roughness * second.roughness * (second.roughness * second.roughness);
    const float power = own + other;
    const float share = power >= __FLT_MIN__ ? 1.0F / power : 0.0F;
    const material_highlight joined = {PRECISE(sqrt)(PRECISE(sqrt)(power)), {(own * first.moment.x + other * second.moment.x) * share, (own * first.moment.y + other * second.moment.y) * share}};
    return joined;
}

static inline packed_float2 material_moment_direction(const packed_float2 moment) {
    const float length = PRECISE(sqrt)(moment.x * moment.x + moment.y * moment.y);
    const float strength = length < 1.0F ? length : 1.0F;
    const float turn = PRECISE(atan2)(moment.y, moment.x);
    const packed_float2 direction = {1.0F - PRECISE(sqrt)((1.0F - strength) / (1.0F + strength)), strength > 0.0F ? -0.5F * turn : 0.0F};
    return direction;
}

// --- [ROWS]

#ifdef __cplusplus
static constexpr auto material_row(material_property property) -> uint32_t { return property / (sizeof(packed_float4) / sizeof(float)); }

template <typename... Properties>
static constexpr auto material_stored_rows(Properties... properties) -> uint64_t {
    return (... | (uint64_t{1} << material_row(properties)));
}

#define CHANNEL_END(name, lanes, ...) material_property_##name + lanes,

static constexpr auto material_property_capacity() -> uint32_t {
    constexpr uint32_t ends[] = {MATERIAL_DERIVED(CHANNEL_END, CHANNEL_SOURCE)};
    return ends[sizeof(ends) / sizeof(ends[0]) - 1U];
}

#undef CHANNEL_END
#endif
#undef CHANNEL_SOURCE

#define CHANNEL_BIT(name) (STATIC_CAST(uint64_t, 1U) << (material_property_##name / (sizeof(packed_float4) / sizeof(float))))
#define SOURCE_BIT(name) | CHANNEL_BIT(name)
#define STATED_ROW(name, lanes, ...) CHANNEL_AT(name, lanes, true, CHANNEL_BIT(name))
#define OBSERVED_ROW(name, lanes, ...) \
    CHANNEL_AT( \
        name, lanes, MEASURED_CHANNEL(material_property_##name) || material_property_##name == material_property_runoff || material_property_##name == material_property_region, CHANNEL_BIT(name))
#define ROWS_ROW(name, lanes, number, source, sources, ...) CHANNEL_AT(name, lanes, false, 0U sources)
#define LISTED_CHANNELS \
    MATERIAL_SURFACE(STATED_ROW, STATED_ROW) \
    MATERIAL_CHANNELS(STATED_ROW, STATED_ROW, OBSERVED_ROW, STATED_ROW, STATED_ROW, STATED_WEIGHT) \
    MATERIAL_DERIVED(ROWS_ROW, SOURCE_BIT)

#ifndef __METAL_VERSION__
struct Material_property_layout {
    uint8_t lanes;
    bool stated;
    uint64_t dependencies;
};
#endif

#ifdef __cplusplus
struct Material_channels {
#ifdef __METAL_VERSION__
    uint8_t rows[material_property_capacity()];
#define CHANNEL_AT(name, lanes, ...) table.rows[material_property_##name] = (lanes);
#else
    std::array<Material_property_layout, material_property_capacity()> rows;
#define CHANNEL_AT(name, width, held, bits) table.rows[material_property_##name] = {.lanes = (width), .stated = (held), .dependencies = (bits)};
#endif

    static constexpr auto listed() -> Material_channels {
        Material_channels table{};
        LISTED_CHANNELS
        return table;
    }
};

CONSTANT auto material_channels = Material_channels::listed();

#ifdef __METAL_VERSION__
static inline uint32_t material_property_lanes(const uint32_t property) { return property < material_property_capacity() ? material_channels.rows[property] : 0U; }
#else
static constexpr auto material_channel_at(uint32_t property) -> Material_property_layout {
    return property < material_channels.rows.size() ? material_channels.rows[property] : Material_property_layout{};
}

static constexpr auto material_property_lanes(uint32_t property) -> uint32_t { return material_channel_at(property).lanes; }

#define CHANNEL_GETTER(name) static constexpr
#endif
#else
static inline struct Material_property_layout material_channel_at(const uint32_t property) {
#define CHANNEL_AT(name, width, held, bits) \
    case material_property_##name: \
        return (struct Material_property_layout){.lanes = (width), .stated = (held), .dependencies = (bits)};
    switch (property) {
        LISTED_CHANNELS
    default:
        return (struct Material_property_layout){};
    }
}

#define CHANNEL_GETTER(name) PROPERTY(material_property, name) static inline

CHANNEL_GETTER(lanes) uint32_t material_property_lanes(const material_property property) { return material_channel_at(property).lanes; }
#endif
#undef CHANNEL_AT
#undef LISTED_CHANNELS
#undef ROWS_ROW
#undef OBSERVED_ROW
#undef STATED_ROW
#undef SOURCE_BIT
#undef CHANNEL_BIT

#ifndef __METAL_VERSION__
CHANNEL_GETTER(rows) uint64_t material_property_rows(const material_property property) { return material_channel_at(property).dependencies; }

MEANING("One a surface holds and does not work out of others, so a supply, a join and an adjustment can state it") CHANNEL_GETTER(isStated) bool material_property_is_stated(
    const material_property property) {
    return material_channel_at(property).stated;
}

#undef CHANNEL_GETTER
#endif

#ifdef __cplusplus

static inline uint32_t material_row_slice(const uint64_t rows, const uint32_t row) {
    const uint64_t below = rows & ((uint64_t(1U) << row) - 1U);
#ifdef __METAL_VERSION__
    return metal::popcount(uint32_t(below)) + metal::popcount(uint32_t(below >> 32U));
#else
    return static_cast<uint32_t>(std::popcount(below));
#endif
}
#endif

#define START_1(value) value
#define START_2(...) {__VA_ARGS__}
#define START_3(...) {__VA_ARGS__}
#define START_4(...) {__VA_ARGS__}
#define START_ROW(name, lanes, start, ...) .name = START_##lanes start,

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

#endif

#ifdef __cplusplus
template <typename Read>
static inline auto derived_value(const Read held, const uint32_t property) -> decltype(held(0U)) {
    const bool scalar = material_property_lanes(property) == 1U;
    const auto moment = [&](const uint32_t named) -> packed_float2 {
        const auto pair = [&] {
            const auto read = held(named);
            return packed_float2{read.x, read.y};
        };
        return scalar ? packed_float2{0.0F, 0.0F} : pair();
    };
    const auto normal = [&](const uint32_t slope) -> decltype(held(0U)) {
        const auto up = material_slope_normal(moment(slope));
        return {up.x, up.y, up.z, 0.0F};
    };
    const auto highlight = [&](const uint32_t roughness, const uint32_t anisotropy) { return material_highlight{held(roughness).x, moment(anisotropy)}; };
    const auto resolved = [&](const material_highlight own) { return material_highlight_resolved(own, held(material_property_slope_variance).x, moment(material_property_slope_covariance)); };
    const auto core = [&] { return highlight(material_property_specular_roughness, material_property_anisotropy); };
    const auto broad = [&] { return highlight(material_property_haze_roughness, material_property_haze_anisotropy); };
    const auto joined = [&] {
        const auto haze = held(material_property_haze);
#ifdef __METAL_VERSION__
        const float share = haze.a * metal::dot(haze.rgb, float3(1.0F / 3.0F));
#else
        const float share = (haze.x + haze.y + haze.z) / 3.0F * haze.w;
#endif
        return material_highlight_joined(core(), broad(), share * (1.0F - held(material_property_haze_within).x));
    };
    const auto coat = [&] {
        return material_highlight_resolved(
            highlight(material_property_coat_roughness, material_property_coat_anisotropy), held(material_property_coat_slope_variance).x, moment(material_property_coat_slope_covariance));
    };
    const auto sent_back = [&]() -> decltype(held(0U)) {
        const auto color = shading_surface_color(packed_float4(held(material_property_base)),
            packed_float4(held(material_property_conductor)),
            held(material_property_conductor_weight).x,
            packed_float4(held(material_property_haze)),
            held(material_property_haze_within).x);
        return {color.x, color.y, color.z, held(material_property_geometry_opacity).x};
    };
    const auto width = [](const material_highlight seen) -> decltype(held(0U)) { return {seen.roughness, 0.0F, 0.0F, 0.0F}; };
    const auto direction = [](const material_highlight seen) -> decltype(held(0U)) {
        const auto axis = material_moment_direction(seen.moment);
        return {axis.x, axis.y, 0.0F, 0.0F};
    };
    switch (property) {
#define VALUE_ROW(name, lanes, number, source, sources, expression, ...) \
    case material_property_##name: \
        return expression;
        MATERIAL_DERIVED(VALUE_ROW, CHANNEL_SOURCE)
#undef VALUE_ROW
    }
    return held(property);
}
#endif

#ifdef __METAL_VERSION__
template <typename Row>
static inline auto property_value(const Row row, const uint property) -> float4 {
    constexpr uint lanes = sizeof(float4) / sizeof(float);
    return derived_value(
        [&](const uint named) {
            const uint count = material_property_lanes(named);
            const float4 stored = named < material_texel_rows * lanes && count != 0U ? row(named / lanes) : float4(0.0F);
            return lanes_of<lanes, float>([&](const int next) { return uint(next) < count ? stored[(named + uint(next)) % lanes] : 0.0F; });
        },
        property);
}

template <typename Step>
[[gnu::always_inline]] static inline auto each_row(const material_texel& texel, const Step step) -> void {
    [&]<uint... Row>(metal::integer_sequence<uint, Row...>)
        __attribute__((always_inline)) { (step(Row, reinterpret_cast<const float4*>(&texel)[Row]), ...); }(metal::make_integer_sequence<uint, material_texel_rows>{});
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
#define AVERAGE_ROW(name, lanes, start, weight, ...) .name = weight(WIDE_##lanes(mean.name), WIDE_##lanes(next.name)),
#define GLINT_ROW(name, lanes, start, weight, source, ...) .name = source,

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
        const auto parted = [&](const float2 d) { return share * (1.0F - share) * float3(metal::dot(d, d), d.x * d.x - d.y * d.y, 2.0F * d.x * d.y); };
        const float3 base = parted(float2(next.slope) - float2(mean.slope));
        const float3 coat = parted(float2(next.coat_slope) - float2(mean.coat_slope));
        const auto flakes = flakes_of(mean).mixed(flakes_of(next), share);
        const auto with_spread = [&](const auto spread) { return [&, spread](const auto a, const auto b) { return area(a, b) + spread; }; };
        return {.surface = phase_mixed(mean.surface, next.surface, fraction, true), MATERIAL_CHANNELS(AVERAGE_ROW, AVERAGE_ROW, AVERAGE_ROW, AVERAGE_ROW, GLINT_ROW, AREA_WEIGHT)};
    };
    const bool both = (retained > 0.0F) == (visible > 0.0F) || mean.sheet_coverage + next.sheet_coverage > 0.0F;
    return {mean.coverage == 0.0F ? next : both ? together() : alone(), metal::max(largest, visible), fired_area + hot};
}

#endif
