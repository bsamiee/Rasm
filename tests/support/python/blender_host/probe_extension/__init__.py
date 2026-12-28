"""Extension that library suites register their declarations under."""

from rasm.addons.lifecycle.telemetry import Telemetry
from rasm.addons.registration.declarations import Registration

# --- [COMPOSITION] ----------------------------------------------------------------------

registration = Registration(__name__, (), log=Telemetry)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

register = registration.register
unregister = registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
