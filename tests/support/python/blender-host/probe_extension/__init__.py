"""An extension consuming the packaged Rasm Blender library."""

from .registration import register, unregister

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["register", "unregister"]
