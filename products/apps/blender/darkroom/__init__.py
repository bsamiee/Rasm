"""Darkroom registration over preferences, preset paths, manual map, Blender 5.4 file importer, effects, renders, looks, and review."""

from functools import partial
from pathlib import Path
from typing import Final, TYPE_CHECKING

import bpy
from expression import Ok, Some

from rasm.blender.commands.invocations import Open
from rasm.blender.commands.operators import Answer, Call, Done, Empty, Operator
from rasm.blender.data.ids.images import loaded, Tag
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import ManualMap, mapped, PresetPath, Registration
from rasm.blender.data.rna.descriptors import written
from rasm.blender.data.rna.paths import rooted
from rasm.blender.files.interchange import dropped_in, Importer
from rasm.blender.render.compositor.effects import Entry
from rasm.blender.ui.elements.panels import PreferencesPage
from rasm.records import accumulated, Outcome

from . import catalog, interface
from .color import looks
from .effects.grade.luts import Lookup, lookup
from .render import renders
from .review import calibration, metering, proof, results

if TYPE_CHECKING:
    from bpy.stub_internal.rna_enums import SpaceTypeItems

# --- [CONSTANTS] ------------------------------------------------------------------------

MANUAL_URL: Final = "https://github.com/bsamiee/Rasm/tree/main/products/apps/blender/darkroom"
IMPORT_EXTENSIONS: Final = (".cube", ".clf", ".spi3d", ".exr", ".png")
LUT_EXTENSIONS: Final = frozenset({".cube", ".clf", ".spi3d"})
IMPORT_SPACES: Final[frozenset["SpaceTypeItems"]] = frozenset({"IMAGE_EDITOR", "NODE_EDITOR", "VIEW_3D"})

# --- [OPERATIONS] -----------------------------------------------------------------------


def darkroom_manual() -> tuple[str, list[tuple[str, str]]]:
    """Returns Blender Online Manual URL mapping for Darkroom operators, types, and properties."""
    return Identity.read(__name__).map(lambda identity: mapped(identity, MANUAL_URL)).default_value((MANUAL_URL, [("bpy.ops.darkroom.*", ""), ("bpy.types.DARKROOM_*", "")]))


def import_one(call: Call[Empty], scene: bpy.types.Scene, path: Path) -> Outcome[object]:
    """Places a LUT file into the compositor chain or loads an EXR/PNG image into the active editor."""

    def shown(image: bpy.types.Image) -> Outcome[object]:
        match call.context.space_data:
            case bpy.types.SpaceImageEditor() as space:
                return written(space, ("image",), image)
            case _:
                return Ok(image)

    return catalog.chain.placed(call.identity, scene, lookup, Entry(record=Lookup(source=str(path)))) if path.suffix.lower() in LUT_EXTENSIONS else loaded(str(path), Tag()).bind(shown)


@Operator.of(Empty, invoke=Some(Open[Empty](extensions=lambda _: IMPORT_EXTENSIONS)), icon=Some("IMPORT"))
def import_darkroom_file(call: Call[Empty]) -> Outcome[Answer]:
    """Import a LUT (`.cube`, `.clf`, `.spi3d`) into the compositor stack or open an `.exr`/`.png` plate."""
    return rooted(bpy.types.Scene, call.context).bind(lambda scene: accumulated(import_one(call, scene, path) for path in call.paths)).map(lambda _: Done())


# --- [COMPOSITION] ----------------------------------------------------------------------

media_importer: Final = Importer(key="darkroom_media", title=Some("Darkroom LUT or Image"), extensions=IMPORT_EXTENSIONS, operator=import_darkroom_file, drop=partial(dropped_in, IMPORT_SPACES))
registration: Final = Registration(
    __name__,
    (
        PreferencesPage(),
        PresetPath(),
        ManualMap(hook=darkroom_manual, subject=MANUAL_URL),
        media_importer,
        *catalog.rows,
        *renders.rows,
        *looks.rows,
        *metering.rows,
        *calibration.rows,
        *proof.rows,
        *results.rows,
        *interface.rows,
    ),
)
register, unregister = registration.register, registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
