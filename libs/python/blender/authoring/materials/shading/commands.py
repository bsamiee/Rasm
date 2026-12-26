"""Assign a material from texture maps chosen in the file browser."""

from contextlib import ExitStack
from functools import partial
from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import Ok, option, Some
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Open
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Answer, Done, ReportEntry, Unchanged
from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.rna.enums import choices
from rasm.materials.shading.presets import material
from rasm.materials.shading.slots import ACTIVE_OBJECT, assign_material
from rasm.materials.texture_maps.sets import DisplacementMap, Textured, TextureProjection
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import label

# --- [VALUES] ---------------------------------------------------------------------------

_IMAGE_EXTENSIONS: Final[tuple[str, ...]] = tuple(sorted(bpy.path.__dict__["extensions_image"]))

# --- [TYPES] ----------------------------------------------------------------------------


class TextureImport(bpy.types.PropertyGroup):
    """Texture placement and relief controls in the file browser."""

    openpbr: Annotated[bool, bpy.props.BoolProperty(name="OpenPBR", description="Use OpenPBR shading and native map values in place of Principled BSDF", default=True)]
    projection: Annotated[
        str, bpy.props.EnumProperty(name="Projection", items=choices((mode.name, label(mode.name.lower()), mode.value) for mode in TextureProjection), default=TextureProjection.FLAT.name)
    ]
    projection_blend: Annotated[float, bpy.props.FloatProperty(name="Box Blend", min=0.0, max=1.0, subtype="FACTOR")]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="UV layer used by image sampling and tangent normals")]
    repeat: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(name="Repeat", size=2, default=(1.0, 1.0))]
    opacity_channel: Annotated[str, bpy.props.EnumProperty(name="Opacity Channel", items=choices((channel, channel, None) for channel in ("Color", "Alpha")), default="Color")]
    deform: Annotated[bool, bpy.props.BoolProperty(name="Displacement", description="Use the selected height map for material displacement")]
    displacement_scale: Annotated[float, bpy.props.FloatProperty(name="Scale", subtype="DISTANCE", default=1.0)]
    displacement_midlevel: Annotated[float, bpy.props.FloatProperty(name="Midlevel", description="Texture value at rest", default=0.5)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _texture_controls(layout: bpy.types.UILayout, context: bpy.types.Context, setup: TextureImport, _identity: Identity, /) -> None:
    layout.prop(setup, "openpbr")
    layout.prop(setup, "projection")
    match TextureProjection[setup.projection], context.active_object:
        case TextureProjection.BOX, _:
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
    relief.prop(setup, "displacement_midlevel")


@Operator.of(TextureImport, condition=Some(ACTIVE_OBJECT), invoke=Some(Open[TextureImport](extensions=lambda _: _IMAGE_EXTENSIONS)), draw=Some(_texture_controls))
def import_texture_set(call: Call[TextureImport]) -> Outcome[Answer]:
    """Builds texture set material from chosen files into active object's active slot, noting unmatched files."""

    def assigned(setup: Textured, unmatched: tuple[Path, ...]) -> Outcome[Answer]:
        if not setup.maps:
            return Ok(Unchanged(reason="No chosen file matches a map kind"))

        form = call.properties
        setup = msgspec.structs.replace(
            setup,
            openpbr=form.openpbr,
            projection=TextureProjection[form.projection],
            projection_blend=form.projection_blend,
            uv_map=form.uv_map,
            repeat=(form.repeat[0], form.repeat[1]),
            opacity_channel="Alpha" if form.opacity_channel == "Alpha" else "Color",
            displacement=DisplacementMap(scale=form.displacement_scale, midlevel=form.displacement_midlevel) if form.deform else None,
        )
        notes: tuple[ReportEntry, ...] = tuple(("INFO", f"{path.name} matches no map kind") for path in unmatched)
        with ExitStack() as rollback:
            return retained(
                option
                .of_optional(call.context.active_object)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active_object"))
                .bind(lambda item: material(setup, call.identity, Some(rollback)).bind(partial(assign_material, rollback, item)))
                .map(lambda _: Done(notes=notes)),
                rollback,
            )

    return Textured.from_paths(call.paths).bind(lambda found: assigned(*found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TextureImport", "import_texture_set"]
