"""OpenUSD modules Blender bundles, with the shading types both exchange directions read."""

from importlib import import_module
from typing import Final

ar, geom, gf, sdf, sdr, shade, usd = map(import_module, ("pxr.Ar", "pxr.UsdGeom", "pxr.Gf", "pxr.Sdf", "pxr.Sdr", "pxr.UsdShade", "pxr.Usd"))

# --- [VALUES] ---------------------------------------------------------------------------

CONTEXT: Final = "mtlx"
THICKNESS: Final = "blender:thickness"
TYPES: Final = sdf.ValueTypeNames
COLORS: Final = frozenset((TYPES.Color3f, TYPES.Color4f))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
