"""Shader-library materials placed on objects as baked OpenPBR surfaces."""

from functools import partial
from typing import Unpack

import bpy
from expression import Error, Ok
import numpy

from rasm.datablocks.ids.blocks import kept_block
from rasm.datablocks.rna.units import length_scale
from rasm.materials.baking.positions import surface_domain, SurfaceDomain, Surroundings
from rasm.materials.surfaces.fields import REFERENCE_WHITE, SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import label
from rasm.textures.materials.library import Design, Material, MaterialBake, texel_pitch, TILE_TEXELS
from rasm.textures.materials.maps import MaterialMaps

# --- [OPERATIONS] -----------------------------------------------------------------------


def baked_material(
    context: bpy.types.Context,
    surface: Material | Design,
    receiver: bpy.types.Object | None = None,
    /,
    *,
    into: bpy.types.Material | None = None,
    name: str | None = None,
    uv_map: str | None = None,
    texels: int | tuple[int, int] = TILE_TEXELS,
    surroundings: float | None = None,
    subdivided: bool = False,
    white_luminance: float = REFERENCE_WHITE,
    namespace: str = __name__,
    **options: Unpack[MaterialBake],
) -> Outcome[bpy.types.Material]:
    """Bakes a material or design over an object's UV map and puts it in the active slot, or bakes a repeating tile without an object.

    The object keeps its scale in meters, and its active UV map serves unless `uv_map` names another.
    A tile spans the UV square. Relief moves the mesh as far as its vertices reach and shades the rest.
    `options` are those of `MaterialLibrary.bake`.

    - `into`: Material to rebuild in place of a new one, whose other nodes stay
    - `surroundings`: Meters within which the object's form and the scene hide the sky, so wear follows them beside the relief
    - `subdivided`: Whether renders dice the object to two texels
    - `namespace`: Owner of the shader nodes

    Returns:
        Material, or the fault of the first step to fail, which leaves object and file as they were.
    """
    scene, title = context.scene, name or label(surface.substance.name.partition("_")[2])
    if scene is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    mesh = receiver.data if receiver is not None else None
    active = mesh.uv_layers.active if isinstance(mesh, bpy.types.Mesh) else None
    chart, unit = uv_map or (active.name if active is not None else ""), length_scale(scene.unit_settings)
    shape = (texels, texels) if isinstance(texels, int) else texels
    baked = partial(surface.library.bake, surface, texels=shape, **options)

    def installed(maps: MaterialMaps, /) -> Outcome[bpy.types.Material]:
        terms = SurfaceFields.from_maps(maps, uv_map=chart, name=title, white_luminance=white_luminance).outputs(unit)

        def shaded(held: bpy.types.Material, /) -> Outcome[bpy.types.Material]:
            return install_surface(held, terms["surface"], namespace, displacement=terms["displacement"], thickness=terms.get("thickness"), method="BOTH")

        return shaded(into) if into is not None else kept_block(Ok(bpy.data.materials.new(title)), lambda made: emptied(made).bind(lambda _: shaded(made)))

    def placed(at: SurfaceDomain, item: bpy.types.Object, /) -> Outcome[bpy.types.Material]:
        here = partial(baked, positions=at.positions, charts=at.charts)
        edge = 2.0 * texel_pitch(at.positions, at.charts) / unit if subdivided else None
        maps = here() if (around := at.around) is None else here(channels=("sky", "visibility", "convexity")).bind(lambda own: here(**_surrounded(own, around)))
        return maps.bind(installed).map(partial(_assigned, item, edge))

    return baked().bind(installed) if receiver is None else surface_domain(context, receiver, shape, uv_map=chart, reach=surroundings).bind(lambda at: placed(at, receiver))


def _surrounded(own: MaterialMaps, around: Surroundings, /) -> MaterialBake:
    """Joins what the relief hides of the sky and how it bends with those of the object that carries it."""
    seen = own["visibility"] * around.openness
    return {"sky": numpy.dstack((numpy.broadcast_to(own["sky"], (*seen.shape[:2], 3)), seen)), "curvature": own["convexity"] + around.convexity}


def _assigned(receiver: bpy.types.Object, edge: float | None, made: bpy.types.Material, /) -> bpy.types.Material:
    receiver.active_material = made
    if edge is not None:
        held = (item for item in receiver.modifiers if isinstance(item, bpy.types.SubsurfModifier) and item.use_adaptive_subdivision)
        match next(held, None) or receiver.modifiers.new(made.name, "SUBSURF"):
            case bpy.types.SubsurfModifier() as dicing:
                dicing.subdivision_type, dicing.use_adaptive_subdivision, dicing.adaptive_space, dicing.adaptive_object_edge_length = "SIMPLE", True, "OBJECT", edge
            case refused:
                raise TypeError(refused)
    return made


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["baked_material"]
