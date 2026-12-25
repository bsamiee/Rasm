"""Shader-library materials placed on objects as baked OpenPBR surfaces."""

from functools import partial
from typing import Unpack

import bpy
from expression import Error, Ok

from rasm.datablocks.ids.blocks import kept_block
from rasm.datablocks.rna.units import length_scale
from rasm.materials.baking.positions import surface_positions
from rasm.materials.surfaces.fields import REFERENCE_WHITE, SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import label
from rasm.textures.materials.library import Material, MaterialBake, TILE_TEXELS
from rasm.textures.materials.maps import MaterialMaps

# --- [OPERATIONS] -----------------------------------------------------------------------


def baked_material(
    context: bpy.types.Context,
    wall: Material,
    receiver: bpy.types.Object | None = None,
    /,
    *,
    name: str | None = None,
    uv_map: str | None = None,
    texels: int | tuple[int, int] = TILE_TEXELS,
    white_luminance: float = REFERENCE_WHITE,
    namespace: str = __name__,
    **options: Unpack[MaterialBake],
) -> Outcome[bpy.types.Material]:
    """Bakes a material over an object's UV map and puts it in the active slot, or bakes a repeating tile without an object.

    The object keeps its scale in meters, and its active UV map serves unless `uv_map` names another.
    A tile spans the UV square. `namespace` owns the shader nodes, and `options` are those of
    `MaterialLibrary.bake`.

    Returns:
        New material, or the fault of the first step to fail, which leaves object and file as they were.
    """
    scene, title = context.scene, name or label(wall.substance.stage.name.partition("_")[2])
    if scene is None:
        return Error(Fault.of(Reason.ABSENT, context, member="scene"))
    mesh = receiver.data if receiver is not None else None
    active = mesh.uv_layers.active if isinstance(mesh, bpy.types.Mesh) else None
    chart = uv_map or (active.name if active is not None else "")
    baked = partial(wall.library.bake, wall, **options)

    def installed(maps: MaterialMaps, /) -> Outcome[bpy.types.Material]:
        terms = SurfaceFields.from_maps(maps, uv_map=chart, name=title, white_luminance=white_luminance).outputs(length_scale(scene.unit_settings))
        return kept_block(Ok(bpy.data.materials.new(title)), lambda held: install_surface(held, terms["surface"], namespace, displacement=terms["displacement"], thickness=terms.get("thickness")))

    def assigned(made: bpy.types.Material, /) -> bpy.types.Material:
        if receiver is not None:
            receiver.active_material = made
        return made

    shape = (texels, texels) if isinstance(texels, int) else texels
    maps = baked(texels=shape) if receiver is None else surface_positions(context, receiver, shape, uv_map=chart).bind(lambda at: baked(positions=at[0], charts=at[1]))
    return maps.bind(installed).map(assigned)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["baked_material"]
