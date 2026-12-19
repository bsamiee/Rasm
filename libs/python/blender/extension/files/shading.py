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
    values: tuple[object, ...] = tuple(shade.Input.GetValueProducingAttributes(port))
    match values:
        case (value,) if usd.Attribute.GetTypeName(value) == attr.GetTypeName():
            if not shade.Output(value) and usd.Attribute.GetNumTimeSamples(value):
                raise GraphError(usd.Attribute.GetPath(value), "time-varying shader input")
            return value
        case () if not attr.GetConnections() and not attr.HasAuthoredValueOpinion():
            return None
        case _:
            raise GraphError(attr.GetPath(), "missing, multiple, or incompatible shader producers")


def operation(registry: object, attr: object, /) -> tuple[object, object, str]:
    """Read a MaterialX shader and its registered output from a composed USD property."""
    shader = shade.Shader(usd.Attribute.GetPrim(attr))
    identifier = shader.GetIdAttr().Get() if shader else None
    definition = sdr.Registry.GetShaderNodeByIdentifierAndType(registry, identifier, CONTEXT) if identifier else None
    if not definition:
        raise GraphError(usd.Attribute.GetPath(attr), "unregistered MaterialX operation", identifier)
    output = shade.Output(attr).GetBaseName()
    outputs = tuple(definition.GetShaderOutputNames())
    if output in {shade.Tokens.surface, shade.Tokens.displacement} and output not in outputs and len(outputs) == 1:
        (output,) = outputs
    port = definition.GetShaderOutput(output)
    if not port or port.GetTypeAsSdfType().GetSdfType() != usd.Attribute.GetTypeName(attr):
        raise GraphError(usd.Attribute.GetPath(attr), "incompatible MaterialX output", identifier, output)
    return shader, definition, output


def input_value(shader: object, definition: object, name: str, /) -> tuple[object, object | None]:
    """Read a static value or graph output, keeping the authored value's provenance."""
    port = shade.Shader.GetInput(shader, name)
    prop = sdr.ShaderNode.GetShaderInput(definition, name)
    if not prop or (port and port.GetTypeName() != prop.GetTypeAsSdfType().GetSdfType()):
        raise GraphError(shade.Shader.GetPath(shader), "incompatible MaterialX input", name)
    attr = source(port)
    if attr is None:
        return prop.GetDefaultValue(), None
    if shade.Output(attr):
        return None, attr
    value = usd.Attribute.Get(attr)
    if value is None:
        raise GraphError(usd.Attribute.GetPath(attr), "unresolved shader input")
    return value, attr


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
    specs = tuple(usd.Attribute.GetPropertyStack(attr))
    layer: object = next((spec.layer for spec in specs if spec.HasDefaultValue()), specs[0].layer if specs else root)
    return layer


def blender_layer(layer: object, /) -> bool:
    """Identifies a layer written by Blender."""
    return str(sdf.Layer.documentation.__get__(layer)).startswith("Blender v")


def color_space(attr: object, /, *, explicit: str = "", inherit: bool = True) -> str:
    """Resolves an attribute's color space, including inherited and legacy layer metadata."""
    opinion = explicit if explicit.lower() not in {"auto", "none"} else ""
    inherited = (usd.ColorSpaceAPI.ComputeColorSpaceName(attr, None) or sdf.Layer.customLayerData.__get__(authored_layer(attr)).get("colorSpace", "")) if inherit else ""
    space: object = opinion or usd.Attribute.GetColorSpace(attr) or inherited
    match space:
        case str() if space.lower() in {"raw", "data"}:
            return PyOpenColorIO.ROLE_DATA
        case str() if space.lower() not in {"auto", "none"}:
            return space
        case _:
            return ""
