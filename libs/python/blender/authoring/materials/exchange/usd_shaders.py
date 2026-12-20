"""Read composed USD shader connections, definitions and authored color spaces."""

import PyOpenColorIO

from rasm.materials.exchange.bindings import CONTEXT, sdf, sdr, shade, usd
from rasm.textures.errors import MaterialXError

# --- [OPERATIONS] ---------------------------------------------------------------------------


# --- [CONNECTIONS]


def value_producer(port: object, /) -> object | None:
    """Resolves the one attribute supplying a port through its connections, absent for an unauthored port."""
    if not port:
        return None
    attr = shade.Input.GetAttr(port)
    values: tuple[object, ...] = tuple(shade.Input.GetValueProducingAttributes(port))
    match values:
        case (value,) if usd.Attribute.GetTypeName(value) == attr.GetTypeName():
            if not shade.Output(value) and usd.Attribute.GetNumTimeSamples(value):
                raise MaterialXError(usd.Attribute.GetPath(value), "time-varying shader input")
            return value
        case () if not attr.GetConnections() and not attr.HasAuthoredValueOpinion():
            return None
        case _:
            raise MaterialXError(attr.GetPath(), "missing, multiple, or incompatible shader producers")


def shader_definition(registry: object, shader: object, /) -> object:
    """Resolves a composed shader's MaterialX definition by its source or its registered identifier."""
    definition = shade.Shader.GetShaderNodeForSourceType(shader, CONTEXT)
    identifier = shade.Shader.GetIdAttr(shader).Get() if shade.Shader.GetImplementationSourceAttr(shader).Get() == shade.Tokens.id else None
    return definition or (sdr.Registry.GetShaderNodeByIdentifierAndType(registry, identifier, CONTEXT) if identifier else None)


def shader_output(registry: object, attr: object, /) -> tuple[object, object, str]:
    """Reads the shader, the definition and the output name behind a composed output attribute."""
    shader = shade.Shader(usd.Attribute.GetPrim(attr))
    definition = shader_definition(registry, shader) if shader else None
    if not definition:
        raise MaterialXError(usd.Attribute.GetPath(attr), "unregistered MaterialX shader")
    output = shade.Output(attr).GetBaseName()
    outputs = tuple(sdr.ShaderNode.GetShaderOutputNames(definition))
    if output in {shade.Tokens.surface, shade.Tokens.displacement, shade.Tokens.volume} and output not in outputs and len(outputs) == 1:
        (output,) = outputs
    port = sdr.ShaderNode.GetShaderOutput(definition, output)
    if not port or port.GetTypeAsSdfType().GetSdfType() != usd.Attribute.GetTypeName(attr):
        raise MaterialXError(usd.Attribute.GetPath(attr), "incompatible MaterialX output", sdr.ShaderNode.GetIdentifier(definition), output)
    return shader, definition, output


def input_value(shader: object, definition: object, name: str, /) -> tuple[object, object | None]:
    """Reads an input's value with the attribute authoring it, or the connected shader output with no value."""
    port = shade.Shader.GetInput(shader, name)
    prop = sdr.ShaderNode.GetShaderInput(definition, name)
    if not prop or (port and port.GetTypeName() != prop.GetTypeAsSdfType().GetSdfType()):
        raise MaterialXError(shade.Shader.GetPath(shader), "incompatible MaterialX input", name)
    attr = value_producer(port)
    if attr is None:
        return prop.GetDefaultValue(), None
    if shade.Output(attr):
        return None, attr
    value = usd.Attribute.Get(attr)
    if value is None:
        raise MaterialXError(usd.Attribute.GetPath(attr), "unresolved shader input")
    return value, attr


# --- [LAYERS]


def authored_layer(attr: object, /) -> object:
    """Finds the layer authoring an attribute's static value, which anchors its relative asset paths."""
    root = usd.Attribute.GetPrim(attr).GetStage().GetRootLayer()
    specs = tuple(usd.Attribute.GetPropertyStack(attr))
    layer: object = next((spec.layer for spec in specs if spec.HasDefaultValue()), specs[0].layer if specs else root)
    return layer


def written_by_blender(layer: object, /) -> bool:
    """Identifies a layer Blender's USD exporter wrote."""
    return str(sdf.Layer.documentation.__get__(layer)).startswith("Blender v")


# --- [COLOR_SPACES]


def color_space_name(token: object, /) -> str:
    """Names a USD color space token for OpenColorIO, empty for an automatic or missing one."""
    match token:
        case str() if token.lower() in {"raw", "data"}:
            return PyOpenColorIO.ROLE_DATA
        case str() if token.lower() not in {"auto", "none"}:
            return token
        case _:
            return ""


def color_space(attr: object, /, *, explicit: str = "", inherit: bool = True) -> str:
    """Resolves an explicit token, then the attribute's color space, then its prim's or legacy layer's when inherited."""
    inherited = (usd.ColorSpaceAPI.ComputeColorSpaceName(attr, None) or sdf.Layer.customLayerData.__get__(authored_layer(attr)).get("colorSpace", "")) if inherit else ""
    return color_space_name(explicit) or color_space_name(usd.Attribute.GetColorSpace(attr) or inherited)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["authored_layer", "color_space", "color_space_name", "input_value", "shader_definition", "shader_output", "value_producer", "written_by_blender"]
