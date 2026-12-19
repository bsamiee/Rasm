"""Inspection of Photoshop layer names in TIFF files."""

from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import Error, Ok, option, Some
from expression.collections import seq

from rasm.blender.commands.invocations import Open
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.conditions import Setting
from rasm.blender.data.rna.descriptors import Descriptor
from rasm.blender.data.rna.paths import PropertyRows, rooted
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.layout.lists import ItemList
from rasm.blender.ui.layout.members import Member
from rasm.blender.ui.layout.rows import aligned, Collapsible, Layout, OperatorButton, Property, RowContent
from rasm.blender.ui.layout.text import Label
from rasm.blender.ui.layout.widgets import FilePath
from rasm.imaging.files.documents import Document
from rasm.records.faults import Fault, Outcome, Reason

# --- [MODELS] ---------------------------------------------------------------------------


class TiffLayerRow(bpy.types.PropertyGroup):
    """Inspected layer row from a layered TIFF's tag 37724 header."""

    included: Annotated[bool, bpy.props.BoolProperty(name="Include", description="Mark layer for delivery inspection", default=True)]


class TiffInspection(bpy.types.PropertyGroup):
    """Scene state holding the inspected layered TIFF path and its read layer names."""

    filepath: Annotated[str, bpy.props.StringProperty(name="Layered TIFF", description="Layered TIFF path to inspect for Photoshop layer names", subtype="FILE_PATH")]
    layers: Annotated[PropertyRows[TiffLayerRow], bpy.props.CollectionProperty(type=TiffLayerRow, name="Layers", description="Layer names read from the inspected TIFF")]


# --- [CONSTANTS] ------------------------------------------------------------------------

TIFF_EXTENSIONS: Final = (".tif", ".tiff")
TIFF_INSPECTION: Final = Attachment(key="tiff_inspector", form=TiffInspection, owner=bpy.types.Scene)

# --- [OPERATIONS] -----------------------------------------------------------------------


def tiff_layer_included(identity: Identity) -> Outcome[tuple[RowContent, ...]]:
    """Resolves the registered `TiffLayerRow` collection subclass to build a declarative `Property` cell."""

    def row_cell(descriptor: Descriptor[bpy.types.CollectionProperty]) -> Outcome[tuple[RowContent, ...]]:
        row_type = option.of_optional(descriptor.prop.fixed_type).bind(lambda fixed: option.of_optional(bpy.types.PropertyGroup.bl_rna_get_subclass_py(fixed.identifier)))
        return row_type.to_result_with(lambda: Fault.of(Reason.ABSENT, TiffLayerRow, member="registered row class")).map(
            lambda form: (Property(target=Member(root=form, path=("included",)), keywords={"text": ""}),)
        )

    return TIFF_INSPECTION.bound(identity).bind(lambda attached: Descriptor.resolve(attached.form, ("layers",), bpy.types.CollectionProperty)).bind(row_cell)


def settings(call: Call[Empty], /) -> Outcome[TiffInspection]:
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: TIFF_INSPECTION.read(call.identity, scene))


def inspected(held: TiffInspection, path: Path, /) -> Outcome[Answer]:
    """Reads layer headers off the draw callback, replacing the inspection after a successful read."""

    def loaded(names: tuple[str, ...]) -> Answer:
        held.filepath = str(path)
        held.layers.clear()

        def added(name: str) -> None:
            held.layers.add().name = name

        seq.iter(added)(names)
        return Done(notes=(("INFO", f"Read {len(names)} TIFF layer(s)"),))

    return Document.layer_names(path).map(loaded)


# --- [COMMANDS] -------------------------------------------------------------------------


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: TIFF_EXTENSIONS)), icon=Some("FILE_FOLDER"), options=frozenset())
def open_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Browse for a layered TIFF and read its layer names."""
    match call.paths:
        case (chosen, *_):
            return settings(call).bind(lambda held: inspected(held, chosen))
        case _:
            return Ok(Unchanged(reason="No TIFF file selected"))


@Operator.of(Empty, icon=Some("FILE_REFRESH"), options=frozenset())
def inspect_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Read layer names from the configured TIFF path."""

    def read_path(held: TiffInspection) -> Outcome[Answer]:
        match held.filepath.strip():
            case "":
                return Error(Fault.of(Reason.ABSENT, "Layered TIFF", member="Select a layered TIFF path"))
            case path:
                return inspected(held, Path(bpy.path.abspath(path)))

    return settings(call).bind(read_path)


@Operator.of(
    Empty,
    condition=Some(Setting(descriptor=Descriptor(root=bpy.types.SpaceImageEditor, prop=bpy.types.Space.bl_rna.properties["type"]), accepted=("IMAGE_EDITOR",))),
    icon=Some("IMAGE_DATA"),
    options=frozenset(),
)
def inspect_active_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Read layer names from the TIFF open in the Image Editor."""
    match call.context.space_data:
        case bpy.types.SpaceImageEditor(image=bpy.types.Image(filepath=raw)) if raw.strip() and (path := Path(bpy.path.abspath(raw.strip()))).suffix.lower() in TIFF_EXTENSIONS:
            return settings(call).bind(lambda held: inspected(held, path))
        case _:
            return Error(Fault.of(Reason.UNMET, "Active Image", member="Open a layered TIFF in the Image Editor"))


# --- [COMPOSITION] ----------------------------------------------------------------------

inspection: Final = Collapsible(
    key=Some("layered_tiff_inspector"),
    title=Some("Layered TIFF Inspector"),
    default_closed=True,
    rows=(
        FilePath(
            target=Member(root=TIFF_INSPECTION, path=("filepath",)),
            open_operator=Some(open_layered_tiff),
            filter_glob=";".join(f"*{suffix}" for suffix in TIFF_EXTENSIONS),
            placeholder="Select layered TIFF…",
        ),
        Layout(
            rows=(OperatorButton(target=inspect_layered_tiff, keywords={"text": "Read Layers"}), OperatorButton(target=inspect_active_tiff, keywords={"text": "Active Image"})), container=Some(aligned)
        ),
        ItemList(
            key="tiff_layers",
            collection=Member(root=TIFF_INSPECTION, path=("layers",)),
            cells=(Layout(builder=Some(tiff_layer_included)),),
            absent=(Label(text="Inspect a layered TIFF to list its layers."),),
        ),
    ),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TIFF_INSPECTION", "inspection"]
