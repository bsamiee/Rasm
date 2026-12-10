"""Registers the packaged Rasm Blender library through its public lifecycle."""

from rasm_extension.data import Registration

# --- [COMPOSITION] ----------------------------------------------------------------------

_registration = Registration(__name__.rpartition(".")[0], ())
register = _registration.register
unregister = _registration.unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
