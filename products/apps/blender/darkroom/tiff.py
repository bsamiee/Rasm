"""Inspection of Photoshop layer names in TIFF files."""

from functools import partial
from pathlib import Path
from typing import Annotated, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq

from rasm.addons.commands.calls import Call
from rasm.addons.commands.file_browser import Open
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.rna.paths import PropertyRows, rooted, Struct
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.containers import aligned
from rasm.editors.layout.controls import Collapsible
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import Member
from rasm.editors.layout.rows import Layout
from rasm.editors.layout.text import Label
from rasm.editors.layout.widgets import FilePath
from rasm.rasters.files.documents import Document
from rasm.records.faults import Fault, Outcome, Reason

from .review.viewer import IMAGE_SPACE

# --- [MODELS] ---------------------------------------------------------------------------


class TiffLayerRow(bpy.types.PropertyGroup):
    """A named Photoshop layer marked for delivery inspection."""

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


def inspected(call: Call[Empty], selected: Option[Path] = NOTHING, /) -> Outcome[Answer]:
    """Reads layer headers from the selected TIFF or the scene's current path."""

    def read(scene: bpy.types.Scene, held: TiffInspection) -> Outcome[Answer]:
        def replaced(path: Path, names: tuple[str, ...]) -> Answer:
            held.filepath = str(path)
            held.layers.clear()

            def added(name: str) -> None:
                held.layers.add().name = name

            seq.iter(added)(names)
            return Done(notes=(("INFO", f"Read {len(names)} TIFF layer(s)"),))

        configured = Some(held.filepath.strip()).filter(bool).map(lambda raw: Path(bpy.path.abspath(raw, library=scene.library)))
        return (
            selected
            .or_else(configured)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, "Layered TIFF", member="Select a layered TIFF path"))
            .bind(lambda path: Document.layer_names(path).map(partial(replaced, path)))
        )

    return rooted(bpy.types.Scene, call.context).bind(lambda scene: TIFF_INSPECTION.read(call.identity, scene).bind(partial(read, scene)))


# --- [COMMANDS] -------------------------------------------------------------------------


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: TIFF_EXTENSIONS)), icon=Some("FILE_FOLDER"), options=frozenset())
def open_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Browse for a layered TIFF and read its layer names."""
    return option.of_optional(next(iter(call.paths), None)).map(lambda path: inspected(call, Some(path))).default_value(Ok(Unchanged(reason="No TIFF file selected")))


@Operator.of(Empty, icon=Some("FILE_REFRESH"), options=frozenset())
def inspect_layered_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Read layer names from the configured TIFF path."""
    return inspected(call)


@Operator.of(Empty, condition=Some(IMAGE_SPACE), icon=Some("IMAGE_DATA"), options=frozenset())
def inspect_active_tiff(call: Call[Empty]) -> Outcome[Answer]:
    """Read layer names from the TIFF open in the Image Editor."""
    match call.context.space_data:
        case bpy.types.SpaceImageEditor(image=bpy.types.Image() as image, image_user=user) if (raw := image.filepath_from_user(image_user=user)).strip():
            source = bpy.path.abspath(raw, library=image.library)
        case _:
            source = ""

    return (
        Some(source)
        .filter(bool)
        .map(Path)
        .filter(lambda path: path.suffix.lower() in TIFF_EXTENSIONS)
        .to_result_with(lambda: Fault.of(Reason.UNMET, "Active Image", member="Open a layered TIFF in the Image Editor"))
        .bind(lambda path: inspected(call, Some(path)))
    )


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
