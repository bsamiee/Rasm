"""An extension consuming the packaged Rasm Blender library."""

from rasm.blender.data import Registration

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(__name__, ())
register = _registration.register
unregister = _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
