"""Darkroom extension registration."""

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.editors.elements.preferences import PreferencesPage

from . import interchange, sidebar, views
from .catalog import effect_chain
from .color import looks
from .render import export, queue
from .review import color_chart, image_editor, metering

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(
    __name__,
    (
        PreferencesPage(),
        *effect_chain.declarations,
        *export.declarations,
        *queue.declarations,
        *looks.declarations,
        *image_editor.declarations,
        *metering.declarations,
        *color_chart.declarations,
        *views.declarations,
        *interchange.declarations,
        *sidebar.declarations,
    ),
    log=Telemetry,
)
register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
