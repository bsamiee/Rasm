"""Inspection of Photoshop layer names in TIFF files."""

from functools import partial
from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import Error, Ok, Some
from expression.collections import seq

from rasm.blender.commands.invocations import Open
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from rasm.blender.data.rna.paths import PropertyRows, rooted, Struct
from rasm.blender.settings.attachments import Attachment
from rasm.blender.ui.layout.lists import ItemList
from rasm.blender.ui.layout.members import Member
from rasm.blender.ui.layout.rows import aligned, Collapsible, Layout, OperatorButton
from rasm.blender.ui.layout.text import Label
from rasm.blender.ui.layout.widgets import FilePath
from rasm.imaging.files.documents import Document
from rasm.records.faults import Fault, Outcome, Reason

from .review.viewer import IMAGE_SPACE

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


def included(layout: bpy.types.UILayout, item: Struct, _context: bpy.types.Context) -> None:
    layout.prop(item, "included", text="")


def replaced(held: TiffInspection, path: Path, names: tuple[str, ...], /) -> Answer:
    """Replaces the displayed TIFF and layer names after a successful read."""
    held.filepath = str(path)
    held.layers.clear()

    def added(name: str) -> None:
        held.layers.add().name = name

    seq.iter(added)(names)
    return Done(notes=(("INFO", f"Read {len(names)} TIFF layer(s)"),))


def inspected(call: Call[Empty], selected: Path | None = None, /) -> Outcome[Answer]:
    """Reads layer headers from the selected TIFF or the scene's current path."""

    def read(held: TiffInspection) -> Outcome[Answer]:
        raw = held.filepath.strip()
        match selected or (Path(bpy.path.abspath(raw)) if raw else None):
            case None:
                return Error(Fault.of(Reason.ABSENT, "Layered TIFF", member="Select a layered TIFF path"))
            case path:
                return Document.layer_names(path).map(partial(replaced, held, path))

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: TIFF_INSPECTION.read(call.identity, scene)).bind(read)


# --- [COMMANDS] -------------------------------------------------------------------------


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: TIFF_EXTENSIONS)), icon=Some("FILE_FOLDER"), options=frozenset())
def open_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Browse for a layered TIFF and read its layer names."""
    match call.paths:
        case (chosen, *_):
            return inspected(call, chosen)
        case _:
            return Ok(Unchanged(reason="No TIFF file selected"))


@Operator.of(Empty, icon=Some("FILE_REFRESH"), options=frozenset())
def inspect_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Read layer names from the configured TIFF path."""
    return inspected(call)


@Operator.of(Empty, condition=Some(IMAGE_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def inspect_active_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Read layer names from the TIFF open in the Image Editor."""
    match call.context.space_data:
        case bpy.types.SpaceImageEditor(image=bpy.types.Image(filepath=raw, library=library)) if (source := raw.strip()) and (
            path := Path(bpy.path.abspath(source, library=library))
        ).suffix.lower() in TIFF_EXTENSIONS:
            return inspected(call, path)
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
        ItemList(key="tiff_layers", collection=Member(root=TIFF_INSPECTION, path=("layers",)), cells=(included,), absent=(Label(text="Inspect a layered TIFF to list its layers."),)),
    ),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["inspection"]
