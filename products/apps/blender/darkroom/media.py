"""LUT and plate imports through Blender's file browser and drop targets."""

from pathlib import Path
from typing import Final

import bpy
from expression import Ok, Some

from rasm.blender.commands.invocations import Open
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator
from rasm.blender.data.ids.images import loaded, Tag
from rasm.blender.data.rna.descriptors import written
from rasm.blender.data.rna.paths import rooted
from rasm.blender.files.interchange import dropped_in, Interchange
from rasm.blender.render.compositor.effects import Entry
from rasm.imaging.color.luts import LutFormat
from rasm.records.faults import accumulated, Outcome

from .catalog import effect_chain
from .effects.grade.luts import Lookup, lookup

# --- [CONSTANTS] ------------------------------------------------------------------------

LUT_EXTENSIONS: Final = LutFormat.readable_suffixes()
IMPORT_EXTENSIONS: Final = (*LUT_EXTENSIONS, ".exr", ".png")

# --- [OPERATIONS] -----------------------------------------------------------------------


def import_one(call: Call[Empty], scene: bpy.types.Scene, path: Path, /) -> Outcome[None]:
    """Places a LUT in the compositor or opens a plate in the active editor."""

    def shown(image: bpy.types.Image) -> Outcome[None]:
        match call.context.space_data:
            case bpy.types.SpaceImageEditor() as space:
                return written(space, ("image",), image).map(lambda _: None)
            case _:
                return Ok(None)

    return (
        effect_chain.rows.placed(call.identity, scene, lookup, Entry(Lookup(source=str(path)))).map(lambda _: None) if path.suffix.lower() in LUT_EXTENSIONS else loaded(str(path), Tag()).bind(shown)
    )


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: IMPORT_EXTENSIONS)), icon=Some("IMPORT"))
def import_darkroom_file(call: Call[Empty]) -> Outcome[Answer]:
    """Import an OCIO LUT into the compositor or open an EXR or PNG plate."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: accumulated(import_one(call, scene, path) for path in call.paths)).map(lambda _: Done())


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
