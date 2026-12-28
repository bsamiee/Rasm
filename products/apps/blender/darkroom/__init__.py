"""Darkroom extension registration."""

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
    (PreferencesPage(), *effect_chain.declarations, *export.rows, *queue.rows, *looks.rows, *image_editor.rows, *metering.rows, *color_chart.rows, *views.rows, *interchange.rows, *sidebar.rows),
)
register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
