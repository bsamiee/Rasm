"""Darkroom extension registration."""

from rasm.blender.data.lifecycle.registration import Registration
from rasm.blender.ui.elements.panels import PreferencesPage

from . import catalog, sidebar
from .color import looks
from .media import media_importer
from .render import workflow
from .review import calibration, metering, proof, results

# --- [COMPOSITION] ----------------------------------------------------------------------

registration = Registration(
    __name__, (PreferencesPage(), media_importer, *catalog.effect_chain.declarations, *workflow.rows, *looks.rows, *metering.rows, *calibration.rows, *proof.rows, *results.rows, *sidebar.rows)
)
register, unregister = registration.register, registration.unregister
