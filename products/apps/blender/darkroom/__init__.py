"""Darkroom registration over preferences, effects, renders, color, and review."""

from rasm.blender.data import Registration
from rasm.blender.ui import PreferencesPage

from . import catalog, interface
from .color import looks, luts, response
from .render import renders
from .review import calibration, metering, results

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(__name__, (PreferencesPage(), *catalog.rows, *renders.rows, *luts.rows, *looks.rows, *response.rows, *metering.rows, *calibration.rows, *results.rows, *interface.rows))
register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
