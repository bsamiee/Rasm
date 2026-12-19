"""Read composed USD shader connections and MaterialX definitions."""

from importlib import import_module

import bpy
import PyOpenColorIO

bpy.utils.expose_bundled_modules()
ar, geom, gf, sdf, sdr, shade, usd = map(import_module, ("pxr.Ar", "pxr.UsdGeom", "pxr.Gf", "pxr.Sdf", "pxr.Sdr", "pxr.UsdShade", "pxr.Usd"))

CONTEXT = "mtlx"
SURFACE = "open_pbr_surface"
IMAGE_INPUTS = ("file", "texcoord", "uaddressmode", "vaddressmode", "filtertype")
TYPES = sdf.ValueTypeNames
WIDTHS = {TYPES.Float2: 2, TYPES.Float3: 3, TYPES.Float4: 4, TYPES.Color3f: 3, TYPES.Color4f: 4}
COLORS = {TYPES.Color3f, TYPES.Color4f}


class GraphError(ValueError):
    """An unsupported MaterialX operation, operand, or USD connection."""


def source(port: object, /) -> object | None:
    """Resolves a single static value through USD's shader and interface connections."""
    if not port:
        return None
    attr = shade.Input.GetAttr(port)
    values = shade.Input.GetValueProducingAttributes(port)
    match tuple(values):
        case (value,) if value.GetTypeName() == attr.GetTypeName() and (shade.Output(value) or (not value.GetNumTimeSamples() and value.Get() is not None)):
            resolved: object = value
            return resolved
        case () if not attr.GetConnections() and not attr.HasAuthoredValueOpinion():
            return None
        case _:
            raise GraphError(attr.GetPath())


def component(operation: str, name: str, width: int, /, *, index: object = None) -> int | None:
    """Resolve a MaterialX extraction or named component to its channel index."""
    match operation, name:
        case "extract", _ if isinstance(index, int) and 0 <= index < width:
            return index
        case "separate2" | "separate3" | "separate4", "outr" | "outg" | "outb" | "outa" | "outx" | "outy" | "outz" | "outw":
            position = "rgbaxyzw".index(name[-1]) % 4
            return position if position < width else None
        case _:
            return None


def authored_layer(attr: object, /) -> object:
    """Finds the contributing layer for a static value or a relative asset path."""
    root = usd.Attribute.GetPrim(attr).GetStage().GetRootLayer()
    layer: object = next((spec.layer for spec in usd.Attribute.GetPropertyStack(attr) if spec.HasDefaultValue()), root)
    return layer


def color_space(attr: object, /, *, explicit: str = "") -> str:
    """Resolves an attribute's color space, including inherited and legacy layer metadata."""
    space = explicit or usd.ColorSpaceAPI.ComputeColorSpaceName(attr, None) or getattr(authored_layer(attr), "customLayerData", {}).get("colorSpace", "")
    return {"raw": PyOpenColorIO.ROLE_DATA, "data": PyOpenColorIO.ROLE_DATA, "auto": "", "none": ""}.get(space.lower(), space) if isinstance(space, str) else ""
