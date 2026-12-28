"""Material Studio extension registration."""

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.settings.preferences import PreferencesPage
from rasm.material_pictures.looks import LOOKS
from rasm.materials.registration import MaterialRegistration

from . import usd

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(__name__, (PreferencesPage(), MaterialRegistration(looks=LOOKS), *usd.declarations), log=Telemetry)
register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
