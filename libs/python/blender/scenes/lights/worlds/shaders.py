"""Author world shader graphs from ray-dependent environment sources."""

from collections.abc import Iterable, Mapping
from functools import reduce
from itertools import starmap
from pathlib import Path

import bpy
from expression import NOTHING, Option, option, Some
import numpy
from rasm.nodes.expressions.values import Expr, Input, mix
from rasm.nodes.groups.graphs import Graph
from rasm.nodes.settings.images import FileImage

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.lighting_design.solar import SunPosition
from rasm.lights.worlds.atmosphere import SKY, Sky, SKY_DEFAULT, SKY_FIELDS
from rasm.lights.worlds.backdrops import active_slots, Backdrop, BackdropSource, Environment, RaySlot
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

# --- [OPERATIONS] -----------------------------------------------------------------------


def shaders(lighting: Input, overrides: Iterable[tuple[Input, Input]] = (), *, volume: Option[Input] = NOTHING) -> Outcome[Graph]:
    """Builds an active world output with ray-specific surface overrides and optional volume shading."""

    def joined_ray(shader: Input, override: tuple[Input, Input]) -> Expr:
        mask, alternate = override
        return Expr.of(bpy.types.ShaderNodeMixShader, mask, shader, alternate, socket_type=bpy.types.NodeSocketShader)

    surface = reduce(joined_ray, overrides, lighting)
    inputs = (("Surface", surface), *(("Volume", medium) for medium in volume.to_list()))
    return Graph.of(bpy.types.ShaderNodeTree, Expr(kind=bpy.types.ShaderNodeOutputWorld, inputs=inputs, members={"is_active_output": True}))


def world_graph(environment: Environment) -> Outcome[Graph]:
    """Builds world graph from switched-on ray slots, each source node under its slot key."""
    window = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Window", socket_type=bpy.types.NodeSocketVector)

    def image(kind: type[bpy.types.Node], key: Identifier, backdrop: Backdrop, inputs: tuple[tuple[str, Input], ...], members: Mapping[str | RnaPath, Value]) -> Expr:
        held = option.of_optional(backdrop.image).map(IdName.of)
        path = option.of_optional(backdrop.path or None).filter(lambda _: held.is_none())
        image_member: dict[str | RnaPath, Value] = {"image": held.to_optional()} if path.is_none() else {}
        return Expr(
            kind=kind,
            inputs=inputs,
            members={**members, **image_member},
            content=path.map(lambda chosen: FileImage(path=Path(bpy.path.abspath(chosen)))),
            socket="Color",
            socket_type=bpy.types.NodeSocketColor,
            key=Some(key),
        )

    def sourced(key: Identifier, backdrop: Backdrop) -> Input:
        match BackdropSource.__members__.get(backdrop.source):
            case BackdropSource.COLOR:
                return (*backdrop.color[:], 1.0)
            case BackdropSource.HDRI:
                rotated: dict[str | RnaPath, Value] = dict[str | RnaPath, Value]() if backdrop.use_sun else {("texture_mapping", "rotation"): (0.0, 0.0, backdrop.rotation)}
                return image(bpy.types.ShaderNodeTexEnvironment, key, backdrop, (), {"projection": backdrop.projection, **rotated})
            case BackdropSource.GRADIENT:
                return mix(window["Y"], (*backdrop.bottom[:], 1.0), (*backdrop.top[:], 1.0)).keyed(key)
            case BackdropSource.IMAGE:
                return image(bpy.types.ShaderNodeTexImage, key, backdrop, (("Vector", window),), {})
            case None:
                model, sky = backdrop.sky_model.default_value(SKY_DEFAULT), backdrop.sky
                fields = SKY_FIELDS[model]
                scattering = {field: Descriptor(root=Sky, prop=SKY[field]).read(sky) for field in fields}
                legacy = (
                    {"sun_direction": tuple(map(float, SunPosition.toward(numpy.asarray(-sky.sun_rotation), numpy.asarray(sky.sun_elevation))))}
                    if "sun_direction" in fields and not sky.is_property_set("sun_direction")
                    else {}
                )
                members: dict[str | RnaPath, Value] = {"sky_type": model, ("texture_mapping", "rotation"): (0.0, 0.0, 0.0), **scattering, **legacy}
                return Expr(kind=bpy.types.ShaderNodeTexSky, members=members, socket="Color", socket_type=bpy.types.NodeSocketColor, key=Some(key))

    def background(source: Input, backdrop: Backdrop) -> Expr:
        tinted = mix(1.0, source, (*backdrop.tint[:], 1.0), blend="MULTIPLY")
        blackbody = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", backdrop.temperature),), socket="Color", socket_type=bpy.types.NodeSocketColor)
        color = mix(1.0, tinted, blackbody, blend="MULTIPLY") if backdrop.use_temperature else tinted
        return Expr.of(bpy.types.ShaderNodeBackground, color, backdrop.strength, socket_type=bpy.types.NodeSocketShader)

    def override(slot: RaySlot, backdrop: Backdrop) -> tuple[Input, Input]:
        source = sourced(slot.source, backdrop)
        mask = slot.mask * source.at("Alpha", bpy.types.NodeSocketFloat) if backdrop.use_alpha and isinstance(source, Expr) and source.kind is bpy.types.ShaderNodeTexImage else slot.mask
        return mask, background(source, backdrop)

    (first, lighting), *overrides = active_slots(environment)
    return shaders(background(sourced(first.source, lighting), lighting), starmap(override, overrides))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["shaders", "world_graph"]
