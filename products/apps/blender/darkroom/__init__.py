"""Darkroom extension registration."""

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.settings.preferences import PreferencesPage
from rasm.render.execution.slots import RENDER_HISTORY

from . import interchange, sidebar, viewport, views
from .catalog import effect_chain
from .looks import commands
from .render import export, queue
from .review import color_chart, image_editor, metering

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(
    __name__,
    (
        PreferencesPage(preferences=(queue.batch.preference, RENDER_HISTORY)),
        effect_chain,
        *export.declarations,
        *queue.declarations,
        *commands.declarations,
        *image_editor.declarations,
        *metering.declarations,
        *color_chart.declarations,
        *views.declarations,
        *viewport.declarations,
        *interchange.declarations,
        *sidebar.declarations,
    ),
    log=Telemetry,
)
register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
