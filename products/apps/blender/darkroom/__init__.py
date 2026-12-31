"""Darkroom extension registration."""

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.settings.preferences import PreferencesPage
from rasm.render.execution.slots import RENDER_HISTORY

from . import export, queue, review, sidebar, viewport
from .catalog import effect_chain
from .looks import commands

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(
    __name__,
    (
        PreferencesPage(preferences=(queue.batch.preference, RENDER_HISTORY)),
        effect_chain,
        *export.declarations,
        *queue.declarations,
        *commands.declarations,
        *review.declarations,
        queue.effects,
        queue.navigation,
        *viewport.declarations,
        *sidebar.declarations,
    ),
    log=Telemetry,
)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
