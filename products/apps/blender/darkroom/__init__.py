"""Darkroom registration over preferences, preset paths, manual map, Blender 5.4 file importer, effects, renders, looks, and review."""

from typing import Final

from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.lifecycle.registration import Registration
from rasm.blender.data.lifecycle.registries import ManualMap, mapped, PresetPath
from rasm.blender.ui.elements.panels import PreferencesPage

from . import catalog, interface
from .color import looks
from .media import media_importer
from .render import workflow
from .review import calibration, metering, proof, results

# --- [CONSTANTS] ------------------------------------------------------------------------

MANUAL_URL: Final = "https://github.com/bsamiee/Rasm/tree/main/products/apps/blender/darkroom"

# --- [OPERATIONS] -----------------------------------------------------------------------


def darkroom_manual() -> tuple[str, list[tuple[str, str]]]:
    """Returns Blender Online Manual URL mapping for Darkroom operators, types, and properties."""
    key = __name__.rsplit(".", maxsplit=1)[-1]
    return Identity.read(__name__).map(lambda identity: mapped(identity, MANUAL_URL)).default_value((MANUAL_URL, [(f"bpy.ops.{key}.*", ""), (f"bpy.types.{key.upper()}_*", "")]))


# --- [COMPOSITION] ----------------------------------------------------------------------

registration: Final = Registration(
    __name__,
    (
        PreferencesPage(),
        PresetPath(),
        ManualMap(hook=darkroom_manual, subject=MANUAL_URL),
        media_importer,
        *catalog.effect_chain.declarations,
        *workflow.rows,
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
