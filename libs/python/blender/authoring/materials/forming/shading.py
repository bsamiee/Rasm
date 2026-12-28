"""Shading a formed surface, blending two of them, and the properties and surroundings a control can follow."""

from functools import reduce
from typing import Annotated

import bpy
import msgspec

from rasm.materials.forming.fields import profile
from rasm.materials.forming.processes import Amount, Direction, Formed, Layer, Length, number, Place, Share, Substance, SurfaceState
from rasm.materials.surfaces.anisotropy import Orientation
from rasm.materials.surfaces.closures import ThinFilm
from rasm.materials.surfaces.fields import Coat, SurfaceFields
from rasm.nodes.expressions.textures import AmbientOcclusion, Bevel, Raycast, WhiteNoise
from rasm.nodes.expressions.values import clamp, combine_color, combine_xyz, Expr, Input, math, mix, positive, vector_math
from rasm.nodes.groups.functions import node_group
from rasm.nodes.interfaces.sockets import Fixed

# --- [OPERATIONS] -----------------------------------------------------------------------


def soaked(color: Expr, filled: Expr, ior: Expr, /, liquid: Input[float] = 1.333) -> Expr:
    """Darkens a color as a liquid replaces the air in pores and weakens their scattering, by Kubelka and Munk."""

    def contrast(medium: Input[float], /) -> Expr:
        squared = (ior / medium) ** 2.0
        return ((squared - 1.0) / (squared + 2.0)) ** 2.0

    scattering = mix(filled, 1.0, contrast(liquid) / contrast(1.0))

    def kept(channel: Expr, /) -> Expr:
        reflected = math("MINIMUM", math("MAXIMUM", channel, 0.001), 0.999)
        absorption = (1.0 - reflected) * (1.0 - reflected) / (2.0 * reflected)
        return scattering / (absorption + scattering + (absorption * (absorption + 2.0 * scattering)) ** 0.5)

    return combine_color(kept(color["Red"]), kept(color["Green"]), kept(color["Blue"]))


def filmed(held: SurfaceState, liquid_roughness: Input[float], texture: Input[float], /) -> tuple[Coat, Expr, Expr]:
    """Joins the clear layers of a surface with the water on it.

    Water fills the valleys of relief too fine to resolve before it stands above them. A mean film `f`
    over a span `s` covers `sqrt(2 f / s)` of the area until its level meets the crests, and keeps its
    volume at every level.

    Returns:
        The coat, the share of the area it covers, and the share under water.
    """

    def stacked(lower: tuple[Expr, Substance], layer: Layer, /) -> tuple[Expr, Substance]:
        weight, glass = lower
        laid = layer.clear * (layer.thickness > 0.0)
        over = layer.substance.over(glass, laid)
        shown = weight * (1.0 - layer.opacity)
        return shown + laid * (1.0 - shown), msgspec.structs.replace(over, color=glass.color * layer.transmittance)

    bare = number(0.0), Substance.of((1.0, 1.0, 1.0, 1.0), 0.0)
    glazed, glass = reduce(stacked, held.layers, bare)
    film = positive(held.water)
    partial = film * 2.0 < texture
    wet = mix(partial, 1.0, math("SQRT", film * 2.0 / texture)) * (film > 0.0)
    weight = glazed + wet * (1.0 - glazed)
    top = Substance.of((1.0, 1.0, 1.0, 1.0), liquid_roughness, ior=1.333).over(glass, wet / weight)
    coat = Coat(
        weight=weight,
        roughness=top.roughness,
        ior=top.ior,
        color=glass.color,
        slope_variance=held.slope_variance * (1.0 - wet) ** 2.0,
        height_m=mix(wet, held.coat_height, held.coat_height + mix(partial, film, (wet - 0.5) * texture)),
        height_weight=1.0,
    )
    return coat, weight, wet


@node_group(bpy.types.ShaderNodeTree, members={"description": "Shades the surface the processes formed, wet where they left it wet", "color_tag": "OUTPUT", "default_group_node_width": 200})
def shade_surface(surface: Formed = None, /, *, arris: Length = 0.0, texture: Length = 0.000025, liquid_roughness: Share = 0.05, chalkiness: Share = 0.6) -> dict[str, Input]:
    """Shades a formed surface.

    Arris rounds the object's own hard edges in the light, with no change to the mesh. Texture is the
    relief too fine to resolve that water fills first. Chalkiness is how far a rough face scatters
    light as powder does.

    Returns:
        Closure and displacement for a material output, and every property a bake can take.
    """
    held = SurfaceState.entered(surface)
    dry = reduce(lambda lower, layer: layer.substance.over(lower, layer.opacity), held.layers, held.body)
    filled, uncovered = held.pores * held.moisture, held.bare
    color = soaked(dry.color, filled, dry.ior)
    coat, coated, wet = filmed(held, liquid_roughness, texture)
    strokes = vector_math("NORMALIZE", held.along * held.lay["X"] + held.upward * held.lay["Y"])
    reach = math("MAXIMUM", held.free_path["X"], math("MAXIMUM", held.free_path["Y"], held.free_path["Z"]))
    fields = SurfaceFields(
        base_color=color,
        roughness=dry.roughness,
        metalness=dry.metalness,
        specular_color=dry.edge_tint,
        substrate_ior=dry.ior,
        substrate_normal=Bevel(samples=8, radius=math("DIVIDE", arris, held.meters_per_unit)).node(),
        diffuse_roughness=dry.roughness * chalkiness * (1.0 - filled),
        height_m=held.height,
        geometry_m=held.carried * (held.step > 0.0),
        slope_variance=held.slope_variance,
        orientation=Orientation.from_tangent(strokes, held.anisotropy * uncovered),
        film=ThinFilm(held.thin_film_thickness * 1000000.0, held.thin_film_ior, uncovered * (held.thin_film_thickness > 0.0)),
        conductor=(held.refractive_index, held.extinction, (held.refractive_index["X"] > 0.0) * dry.metalness * uncovered * (1.0 - coated)),
        coat=coat,
        parameters={"Subsurface Weight": held.scattering * uncovered, "Subsurface Color": color, "Subsurface Radius Scale": held.free_path / reach},
        lengths={"Subsurface Radius": reach},
        element=WhiteNoise(noise_dimensions="4D").node(held.element, held.object),
        controls={
            "edge_distance_m": held.edge_distance,
            "hardness": held.hardness,
            "heat": held.heat,
            "age": held.age,
            "pores": held.pores,
            "moisture": held.moisture,
            "water_m": held.water,
            "wetness": wet,
            "deposit": held.deposit,
        },
    )
    return fields.outputs(held.meters_per_unit)


@node_group(bpy.types.ShaderNodeTree, members={"description": "Properties of a formed surface, for any control to follow", "color_tag": "INPUT"})
def surface_properties(surface: Formed = None, /, *, reach: Length = 0.02, seed: Amount = 0.0) -> dict[str, Input]:
    """Reads a formed surface, so a control of a later process can follow an earlier one.

    Draw is three uniform numbers a piece keeps, Center picks one value of a picture for a whole piece,
    and Cavity and Convexity look at the mesh within Reach. Both are 0 while Cycles moves the mesh, so
    they steer color and gloss and never height.

    Returns:
        One output for each property.
    """
    held = SurfaceState.entered(surface)
    distance = math("DIVIDE", reach, held.meters_per_unit)
    marks = held.draw(seed, 97.0)
    shown = held.visible
    return {
        "site": held.site,
        "stock": held.stock,
        "center": held.center,
        "draw": combine_xyz(marks["Red"], marks["Green"], marks["Blue"]),
        "part": held.part,
        "lot": held.lot,
        "edge_distance": held.edge_distance,
        "height": held.coat_height,
        "hollow": held.hollow,
        "facing": held.facing,
        "cavity": 1.0 - AmbientOcclusion(samples=8, distance=distance).node(),
        "convexity": 1.0 - AmbientOcclusion(samples=8, inside=True, distance=distance).node(),
        "color": shown.color,
        "roughness": shown.roughness,
        "hardness": held.hardness,
        "heat": held.heat,
        "age": held.age,
        "pores": held.pores,
        "moisture": held.moisture,
        "water": held.water,
        "deposit": held.deposit,
    }


@node_group(bpy.types.ShaderNodeTree, members={"description": "Shows one formed surface over another where an amount is painted", "color_tag": "SHADER", "default_group_node_width": 200})
def blend_surfaces(
    surface: Formed = None,
    second: Formed = None,
    /,
    *,
    amount: Annotated[Share, msgspec.Meta(description="0 shows the first surface and 1 the second. Link a painted attribute here")] = 0.5,
    hollows: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="How much sooner the second arrives in hollows, or on crests below 0")] = 0.5,
    depth: Annotated[Length, msgspec.Meta(description="Depth of a full hollow")] = 0.004,
    softness: Annotated[Share, msgspec.Meta(description="Width of the border between them")] = 0.15,
) -> dict[str, Input]:
    """Shows two states of a surface side by side, such as clean and stained, the relief of the first deciding where the second arrives first.

    Returns:
        One surface, each place keeping the pieces, relief and layers of the state it shows.
    """
    first, other = SurfaceState.entered(surface), SurfaceState.entered(second)
    leaning = clamp(first.hollow / depth, -1.0, 1.0) * hollows
    margin = math("MULTIPLY_ADD", softness, 0.5, 0.001)
    reach = math("ADD", math("ABSOLUTE", hollows), margin) + 1.0
    share = profile(leaning + mix(amount, reach * -1.0, reach), (margin * -1.0, margin))
    return first.joined(other, share).bundle


@node_group(bpy.types.ShaderNodeTree, members={"description": "What stands above a surface, toward the rain and below it", "color_tag": "INPUT", "default_group_node_width": 200})
def surroundings(
    *,
    reach: Annotated[Length, msgspec.Meta(description="Farthest eave or sill that shelters a place")] = 3.0,
    wind: Annotated[Place, msgspec.Meta(description="Meters rain drifts sideways for each meter it falls, in the world")] = (0.0, 0.0, 0.0),
    splash: Annotated[Length, msgspec.Meta(description="Height above the ground that splash reaches")] = 0.35,
    up: Direction = (0.0, 0.0, 1.0),
    meters_per_unit: Annotated[Amount, msgspec.Meta(description="Meters in one unit of the scene")] = 1.0,
    attribute: Annotated[str, Fixed] = "drip",
) -> dict[str, Input]:
    """Looks up, toward the rain and down from each place, at every object of the scene.

    Rays meet nothing while Cycles moves the mesh, so link these to color, gloss, films and stains. To
    shelter relief, bake them and link the image. Above reads the attribute of whatever stands over a
    place, so a lead flashing and a stone sill can stain it differently. EEVEE reads that as 0.

    Returns:
        Shares of open rain and of splash that arrive, whether an eave stands above and how high in
        meters, the height above the ground, and the attribute of the eave.
    """
    vectors = bpy.types.NodeSocketVector
    geometry = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=vectors)
    normal = geometry.at("True Normal", vectors)
    start, upward = geometry + normal * math("DIVIDE", 0.0005, meters_per_unit), vector_math("NORMALIZE", up)
    length = math("DIVIDE", reach, meters_per_unit)
    eave, above = Raycast(length=length).sampled({attribute: bpy.types.NodeSocketFloat}, start, upward)
    toward = vector_math("NORMALIZE", upward - wind)
    ceiling, ground = Raycast(length=length).node(start, toward), Raycast(length=length).node(start, upward * -1.0)
    covered, landed = (ray.at("Is Hit", bpy.types.NodeSocketFloat) for ray in (eave, ground))
    height = ground.at("Hit Distance", bpy.types.NodeSocketFloat) * meters_per_unit
    return {
        "rain": (1.0 - ceiling.at("Is Hit", bpy.types.NodeSocketFloat)) * positive(vector_math("DOT_PRODUCT", normal, toward) + 0.12) / 1.12,
        "splash": landed * math("EXPONENT", (height / splash) ** 2.0 * -1.0),
        "sheltered": covered,
        "eave_height": eave.at("Hit Distance", bpy.types.NodeSocketFloat) * meters_per_unit * covered,
        "ground_height": mix(landed, reach, height),
        "above": above[attribute] * covered,
    }


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["blend_surfaces", "shade_surface", "surface_properties", "surroundings"]
