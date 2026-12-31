"""Material Studio extension registration."""

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration
from rasm.addons.settings.preferences import PreferencesPage
from rasm.material_pictures.looks import LOOKS
from rasm.materials.registration import MaterialRegistration
from rasm.materials.texture_maps.photographs import Photographs
from rasm.rasters.files import photos

from . import usd

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(
    __name__,
    (
        PreferencesPage(),
        MaterialRegistration(looks=LOOKS, photographs=Photographs(suffixes=photos.RAW_HEIF_SUFFIXES, developed=photos.cached_photo, distinct=photos.without_companion_files)),
        *usd.declarations,
    ),
    log=Telemetry,
)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

register, unregister = _registration.register, _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
