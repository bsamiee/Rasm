"""LUT and plate imports through Blender's file browser and drop targets."""

from pathlib import Path
from typing import Final

import bpy
from expression import Error, Some

from rasm.blender.commands.invocations import Open
from rasm.blender.commands.operators import Answer, Call, Empty, Operator, tallied
from rasm.blender.data.ids.images import loaded, Tag
from rasm.blender.data.rna.descriptors import written
from rasm.blender.data.rna.paths import rooted
from rasm.blender.files.interchange import dropped_in, Interchange
from rasm.blender.render.compositor.effects import Entry
from rasm.imaging.color.luts import LutFormat
from rasm.records.faults import Fault, Outcome, Reason

from .catalog import effect_chain
from .effects.grade.luts import lookup

# --- [CONSTANTS] ------------------------------------------------------------------------

LUT_EXTENSIONS: Final = LutFormat.readable_suffixes()
PLATE_EXTENSIONS: Final = (".exr", ".png")
IMPORT_EXTENSIONS: Final = (*LUT_EXTENSIONS, *PLATE_EXTENSIONS)

# --- [OPERATIONS] -----------------------------------------------------------------------


def import_one(call: Call[Empty], path: Path, /) -> Outcome[None]:
    """Places a LUT in the compositor or opens a plate in the active editor."""
    match path.suffix.lower():
        case suffix if suffix in LUT_EXTENSIONS:
            entry = Entry(lookup.record(source=str(path)))
            return rooted(bpy.types.Scene, call.context).bind(lambda scene: effect_chain.rows.placed(call.identity, scene, lookup, entry)).map(lambda _: None)
        case suffix if suffix in PLATE_EXTENSIONS:
            plate = loaded(str(path), Tag())
            match call.context.space_data:
                case bpy.types.SpaceImageEditor() as space:
                    return plate.bind(lambda image: written(space, ("image",), image)).map(lambda _: None)
                case _:
                    return plate.map(lambda _: None)
        case suffix:
            return Error(Fault.of(Reason.OUTSIDE, path, suffix, member="LUT or image format"))


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: IMPORT_EXTENSIONS)), icon=Some("IMPORT"))
def import_darkroom_file(call: Call[Empty]) -> Outcome[Answer]:
    """Import an OCIO LUT into the compositor or open an EXR or PNG plate."""
    return tallied(tuple(import_one(call, path) for path in call.paths))


# --- [COMPOSITION] ----------------------------------------------------------------------

media_importer: Final = Interchange(
    key="darkroom_media",
    title=Some("Darkroom LUT or Image"),
    extensions=IMPORT_EXTENSIONS,
    importing=Some(import_darkroom_file),
    drop=lambda context: dropped_in(frozenset({"IMAGE_EDITOR", "NODE_EDITOR", "VIEW_3D"}), context),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["media_importer"]
