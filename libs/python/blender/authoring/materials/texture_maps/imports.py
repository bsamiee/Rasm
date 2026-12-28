"""Command that shades the active object with texture files."""

from contextlib import ExitStack
from functools import partial
from itertools import takewhile
from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import Ok, option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.file_browser import OpenFiles
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult, Report
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.conditions import ACTIVE_OBJECT
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import enum_items
from rasm.materials.slots import assign_material
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import Textured
from rasm.nodes.trees.editing import emptied
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.names import label, words
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

_IMAGE_EXTENSIONS: Final[tuple[str, ...]] = tuple(sorted(bpy.path.__dict__["extensions_image"]))

# --- [TYPES] ----------------------------------------------------------------------------


class TextureImport(bpy.types.PropertyGroup):
    """Texture placement and relief controls in the file browser."""

    openpbr: Annotated[bool, bpy.props.BoolProperty(name="OpenPBR", description="Use OpenPBR shading and native map values in place of Principled BSDF", default=True)]
    projection: Annotated[
        str,
        bpy.props.EnumProperty(
            name="Projection",
            items=enum_items(item for item in Descriptor.of(bpy.types.ShaderNodeTexImage, "projection", bpy.types.EnumProperty).prop.enum_items if item.identifier in {"FLAT", "BOX"}),
            default="FLAT",
        ),
    ]
    projection_blend: Annotated[float, bpy.props.FloatProperty(name="Box Blend", min=0.0, max=1.0, subtype="FACTOR")]
    uv_map: Annotated[str, bpy.props.StringProperty(name="UV Map", description="UV layer used by image sampling and tangent normals")]
    repeat: Annotated[tuple[float, float], bpy.props.FloatVectorProperty(name="Repeat", size=2, default=(1.0, 1.0))]
    opacity_channel: Annotated[str, bpy.props.EnumProperty(name="Opacity Channel", items=enum_items((channel, channel, None) for channel in ("Color", "Alpha")), default="Color")]
    deform: Annotated[bool, bpy.props.BoolProperty(name="Displacement", description="Use the selected height map for material displacement")]
    displacement_scale: Annotated[float, bpy.props.FloatProperty(name="Scale", subtype="DISTANCE", default=1.0)]
    midlevel: Annotated[float, bpy.props.FloatProperty(name="Midlevel", description="Texture value at rest", default=0.5)]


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


@Operator.of(TextureImport, condition=ACTIVE_OBJECT, invoke=OpenFiles[TextureImport](extensions=lambda _: _IMAGE_EXTENSIONS), draw=_texture_controls)
def import_texture_set(call: Call[TextureImport]) -> Outcome[OperatorResult]:
    """Shade the active object with the texture files chosen, a new material named by the words their names share."""

    def assigned(setup: Textured, unmatched: tuple[Path, ...]) -> Outcome[OperatorResult]:
        if not setup.maps:
            return Ok(Cancelled(reason="No chosen file matches a map kind"))

        form = call.properties
        setup = msgspec.structs.replace(
            setup,
            openpbr=form.openpbr,
            projection="BOX" if form.projection == "BOX" else "FLAT",
            projection_blend=form.projection_blend,
            uv_map=form.uv_map,
            repeat=(form.repeat[0], form.repeat[1]),
            opacity_channel="Alpha" if form.opacity_channel == "Alpha" else "Color",
            displacement_scale=form.displacement_scale if form.deform else None,
            midlevel=form.midlevel,
        )
        notes: tuple[Report, ...] = tuple(("INFO", f"{path.name} matches no map kind") for path in unmatched)
        shared = takewhile(lambda row: len(set(row)) == 1, zip(*(words(path.stem) for path in call.paths if path not in unmatched), strict=False))
        name = " ".join(first for first, *_ in shared) or label(setup.ownership.key)
        shader, displacement = setup.shader()

        def shaded(rollback: ExitStack, item: bpy.types.Object, /) -> Outcome[None]:
            made = setup.ownership.acquire(call.addon.manifest.id, lambda: bpy_call(name, bpy.data.materials.new, name).bind(emptied), scope=rollback)
            surfaced = made.bind(lambda material: install_surface(material, shader, call.addon.manifest.id, displacement=displacement, scope=rollback))
            return surfaced.bind(partial(assign_material, rollback, item))

        with ExitStack() as rollback:
            item = option.of_optional(call.context.active_object).to_result_with(lambda: Fault.of(Reason.ABSENT, call.context, member="active_object"))
            return commit(item.bind(partial(shaded, rollback)).map(lambda _: Finished(reports=notes)), rollback)

    return Textured.from_paths(call.paths).bind(lambda found: assigned(*found))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["import_texture_set"]
