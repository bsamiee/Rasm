"""Import texture sets into the active object's material slot."""

from collections.abc import Sequence
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from typing import Annotated, Literal

import bpy
from expression import identity, Ok
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.files import OpenFiles
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.image_data.images import IMAGE_EXTENSIONS
from rasm.materials.baking.positions import unfold
from rasm.materials.designs.materials import active_item
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import shared_name, Textured
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import Outcome
from rasm.records.names import label
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class TextureImport(bpy.types.PropertyGroup):
    """Texture placement and relief controls in the file browser."""

    openpbr: Annotated[bool, bpy.props.BoolProperty(name="OpenPBR", description="Use OpenPBR shading and native map values in place of Principled BSDF", default=Textured().openpbr)]
    projection: Annotated[
        Literal["FLAT", "BOX"],
        bpy.props.EnumProperty(
            name="Projection",
            items=enum_items(item for item in Descriptor.of(bpy.types.ShaderNodeTexImage, "projection", bpy.types.EnumProperty).prop.enum_items if item.identifier in {"FLAT", "BOX"}),
            default=Textured().projection,
        ),
    ]
    projection_blend: Annotated[float, bpy.props.FloatProperty(name="Box Blend", min=0.0, max=1.0, subtype="FACTOR")]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="UV layer used by image sampling and tangent normals")]
    repeat: Annotated[Sequence[float], bpy.props.FloatVectorProperty(name="Repeat", size=len(Textured().repeat), default=Textured().repeat)]
    opacity_channel: Annotated[
        Literal["Color", "Alpha"], bpy.props.EnumProperty(name="Opacity Channel", items=enum_items((channel, channel, None) for channel in ("Color", "Alpha")), default=Textured().opacity_channel)
    ]
    deform: Annotated[bool, bpy.props.BoolProperty(name="Displacement", description="Use the selected height map for material displacement")]
    displacement_scale: Annotated[float, bpy.props.FloatProperty(name="Scale", subtype="DISTANCE", default=1.0)]
    midlevel: Annotated[float, bpy.props.FloatProperty(name="Midlevel", description="Texture value at rest", default=Textured().midlevel)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _texture_controls(layout: bpy.types.UILayout, context: bpy.types.Context, setup: TextureImport, _addon: Addon, /) -> None:
    layout.prop(setup, "openpbr")
    layout.prop(setup, "projection")
    match setup.projection, context.active_object:
        case "BOX", _:
            layout.prop(setup, "projection_blend")
        case _, bpy.types.Object(data=bpy.types.Mesh() as mesh):
            layout.prop_search(setup, "uv_map", mesh, "uv_layers")
        case _:
            layout.prop(setup, "uv_map")
    layout.prop(setup, "repeat")
    layout.prop(setup, "opacity_channel")
    layout.prop(setup, "deform")
    relief = layout.column()
    relief.enabled = setup.deform
    relief.prop(setup, "displacement_scale")
    relief.prop(setup, "midlevel")


@Operator.of(TextureImport, condition=ACTIVE_OBJECT, invoke=OpenFiles[TextureImport](extensions=IMAGE_EXTENSIONS), draw=_texture_controls)
def import_texture_set(call: Call[TextureImport]) -> Outcome[OperatorResult]:
    """Shade the active object with the texture files chosen, a new material named by the words their names share. An object without a UV map gets one."""

    def assigned(found: Textured, unmatched: tuple[Path, ...]) -> Outcome[OperatorResult]:
        if not found.maps:
            return Ok(Cancelled(reason="No chosen file matches a map kind"))
        form = call.properties
        name = shared_name(path for path in call.paths if path not in unmatched) or label(found.ownership.key)

        def shaded(rollback: ExitStack, item: bpy.types.Object, /) -> Outcome[None]:
            chart = form.uv_map if form.projection == "BOX" else unfold(rollback, call.context, item, item, form.uv_map, repeats=True)
            laid = msgspec.structs.replace(
                found,
                openpbr=form.openpbr,
                projection=form.projection,
                projection_blend=form.projection_blend,
                opacity_channel=form.opacity_channel,
                uv_map=form.uv_map if isinstance(item.data, bpy.types.Mesh) and chart in item.data.uv_layers else chart,
                repeat=tuple(form.repeat),
                midlevel=form.midlevel,
                displacement_scale=form.displacement_scale if form.deform else None,
            )
            made = laid.ownership.acquire(call.addon.manifest.id, lambda: bpy_call(name, bpy.data.materials.new, name).bind(emptied), scope=rollback)
            surfaced = made.bind(lambda material: install_surface(material, laid.outputs(), call.addon.manifest.id, method="BOTH" if form.deform else None, scope=rollback))
            return surfaced.bind(partial(assign_material, rollback, item))

        with ExitStack() as rollback:
            return commit(
                active_item(call.context)
                .bind(lambda item: bpy_call(item, shaded, rollback, item).bind(identity))
                .map(lambda _: Finished(reports=tuple(("INFO", f"{path.name} matches no map kind") for path in unmatched))),
                rollback,
            )

    return Textured.from_paths(call.paths).bind(lambda found: assigned(*found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_texture_set"]
