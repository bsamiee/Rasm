"""Darkroom extension registration."""

from rasm.addons.registration.declarations import Registration
from rasm.editors.elements.preferences import PreferencesPage

from . import sidebar
from .catalog import effect_chain
from .color import looks
from .media import media_importer
from .render import workflow
from .review import calibration, metering, proof, results

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(
    __name__, (PreferencesPage(), media_importer, *effect_chain.declarations, *workflow.rows, *looks.rows, *metering.rows, *calibration.rows, *proof.rows, *results.rows, *sidebar.rows)
)
register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
