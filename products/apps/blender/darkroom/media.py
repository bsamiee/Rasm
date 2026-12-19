"""LUT and plate imports through Blender's file browser and drop targets."""

from pathlib import Path
from typing import Final

import bpy
from expression import Error, Ok, Some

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


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: IMPORT_EXTENSIONS)), icon=Some("IMPORT"))
def import_darkroom_file(call: Call[Empty]) -> Outcome[Answer]:
    """Import an OCIO LUT into the compositor or open an EXR or PNG plate."""
    space = call.context.space_data

    def show(image: bpy.types.Image) -> Outcome[None]:
        return written(space, ("image",), image).map(lambda _: None) if isinstance(space, bpy.types.SpaceImageEditor) else Ok(None)

    def lut(path: Path) -> Outcome[None]:
        entry = Entry(lookup.record(source=str(path)))
        return rooted(bpy.types.Scene, call.context).bind(lambda scene: effect_chain.rows.placed(call.identity, scene, lookup, entry)).map(lambda _: None)

    def unsupported(path: Path) -> Outcome[None]:
        return Error(Fault.of(Reason.OUTSIDE, path, path.suffix.lower(), member="LUT or image format"))

    routes = dict.fromkeys(PLATE_EXTENSIONS, lambda path: loaded(str(path), Tag(), use=show)) | dict.fromkeys(LUT_EXTENSIONS, lut)
    return tallied(tuple(routes.get(path.suffix.lower(), unsupported)(path) for path in call.paths))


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
