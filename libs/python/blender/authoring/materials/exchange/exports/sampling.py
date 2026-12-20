"""Evaluate composed MaterialX shaders as fields over texture samples and UV charts."""

from collections.abc import Callable, Mapping
from functools import cache
from math import cos, radians, sin
from pathlib import PurePosixPath
from types import MappingProxyType
from typing import Final

from MaterialX.PyMaterialXCore import Input, NodeDef, NodeGraph, Output, PortElement
from msgspec import Struct
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.image_data.color.views import working_space
from rasm.materials.exchange.bindings import CONTEXT, sdf, sdr, shade, usd
from rasm.materials.exchange.exports.fields import (
    combined,
    componentwise,
    constant_field,
    Coordinates,
    dot,
    expression,
    Field,
    FIELD_OPERATIONS,
    field_textures,
    float_values,
    normalized,
    Sample,
    selected_channels,
    Texture,
)
from rasm.materials.exchange.exports.meshes import UvCharts
from rasm.materials.exchange.usd_shaders import authored_layer, color_space, input_value, shader_output, value_producer
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.documents import materialx_document, materialx_filename, materialx_library, materialx_search
from rasm.textures.materialx.graph import component_count, component_index, graph_values, selected_output, unwrap

# --- [TYPES] --------------------------------------------------------------------------------

type Operand = Field | ImageAsset | str


# --- [CONSTANTS] ----------------------------------------------------------------------------

WRAP_MODES: Final[Mapping[str, str]] = MappingProxyType({"periodic": "repeat", "clamp": "clamp", "mirror": "mirror", "constant": "black"})
IMAGE_INPUTS: Final = frozenset(("file", "texcoord", "uaddressmode", "vaddressmode", "filtertype", "default", "sourceColorSpace"))
FLAT_NORMAL: Final = (0.0, 0.0, 1.0)


# --- [MODELS] -------------------------------------------------------------------------------


class ImageAsset(Struct, frozen=True):
    """File name operand with its authored color space."""

    path: str
    space: str = ""


# --- [OPERATIONS] ---------------------------------------------------------------------------


# --- [NORMALS]


def height_normal(height: Field, strength: Field, reference: Coordinates, /) -> Field:
    """Encodes the slope of a height over its own chart as a tangent normal."""
    textures = field_textures(height)
    if not textures:
        return (0.5, 0.5, 1.0)
    if any(image.coordinates.chart != reference.chart for image in textures):
        raise MaterialXError(reference.chart, "height and normal use different charts")

    def encoded(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
        values, gain, basis = operands
        if values.ndim < 3:
            return numpy.array((0.5, 0.5, 1.0), dtype=numpy.float32)
        v, u = numpy.gradient(values, -1.0 / values.shape[0], 1.0 / values.shape[1], axis=(0, 1))
        gradient = numpy.concatenate((u, v), axis=-1) @ numpy.linalg.pinv(basis.reshape((2, 2)))
        return normalized(numpy.concatenate((-gradient * gain / 16.0, numpy.ones_like(values)), axis=-1)) * 0.5 + 0.5

    return expression(encoded, height, strength, reference)


def layered_normal(operands: tuple[NDArray[numpy.float32], ...], /) -> NDArray[numpy.float32]:
    """Reorients a detail normal around a base normal."""
    surface, detail = operands
    tangent = numpy.add(surface, FLAT_NORMAL)
    flipped = detail * (-1.0, -1.0, 1.0)
    return normalized(tangent * dot((tangent, flipped)) - flipped * tangent[..., 2:3])


def decoded_normal(image: Field, strength: Field, base: Field, /, *, axes: int) -> Field:
    """Decodes a tangent normal, scaling its slope by one strength or by one per axis."""
    if any(texture.source_space != PyOpenColorIO.ROLE_DATA for texture in field_textures(image)):
        raise MaterialXError("normalmap", "normal texture needs numeric components")
    x, y = (selected_channels(strength, (index,)) for index in range(2)) if axes == 2 else (strength, strength)
    decoded = componentwise(numpy.multiply, componentwise(numpy.subtract, componentwise(numpy.multiply, image, 2.0), 1.0), combined(x, y, 1.0))
    return decoded if base == FLAT_NORMAL else expression(layered_normal, base, decoded)


# --- [COORDINATES]


def placed_chart(field: Field, primary: str, /) -> Coordinates:
    """Reads a field as UV coordinates, a constant pair as one point of the primary chart."""
    match field:
        case Coordinates() if len(field.offset) == 2:
            return field
        case (float(u), float(v)):
            return Coordinates(primary, (0.0,) * 4, (u, v))
        case _:
            raise MaterialXError(primary, "unresolved affine texture coordinates")


def rotation_matrix(angle: float, /) -> NDArray[numpy.float64]:
    """Builds a counterclockwise rotation from degrees."""
    c, s = cos(radians(angle)), sin(radians(angle))
    return numpy.array(((c, -s), (s, c)))


def placed_2d(coordinates: Coordinates, scale: Field, rotate: Field, offset: Field, pivot: Field, order: Field, /) -> Coordinates:
    """Applies MaterialX `place2d`, scaling first at order 0 and translating first at order 1."""
    center, shift, scaling = (numpy.asarray(field, dtype=numpy.float64) for field in (pivot, offset, scale))
    (angle,) = float_values(rotate)
    rotation, scaled = rotation_matrix(-angle), numpy.diag(1.0 / scaling)
    if order == 1.0:
        linear = scaled @ rotation
        return coordinates.transformed(linear, center - linear @ (center + shift))
    linear = rotation @ scaled
    return coordinates.transformed(linear, center - shift - linear @ center)


def rotated_coordinates(coordinates: Coordinates, amount: Field, axis: Field, /) -> Coordinates:
    """Rotates coordinates clockwise in their plane."""
    (angle,), (x, y, z) = float_values(amount), float_values(axis)
    if angle and (x or y or not z):
        raise MaterialXError(coordinates.chart, "nonplanar texture rotation")
    matrix = numpy.eye(len(coordinates.offset))
    matrix[:2, :2] = rotation_matrix(angle if z < 0 else -angle)
    return coordinates.transformed(matrix, 0.0)


# --- [NODES]


def image_sample(kind: str, read: Callable[[str], Operand], fallback: Field, coordinates: Callable[[], Coordinates], /) -> Field:
    """Samples the channels a MaterialX image type reads, its default value when it names no file."""
    asset = read("file")
    if not isinstance(asset, ImageAsset) or not asset.path:
        return fallback
    uv = coordinates()
    if not uv.chart:
        raise MaterialXError(asset.path, "unresolved image coordinates")
    color, width = kind.startswith("color"), component_count(kind)
    border = (*float_values(fallback), 0.0, 0.0, 1.0)
    fill = (*border[:width], *((0.0,) * (3 - width)), 1.0)[:4]
    u, v = (WRAP_MODES[str(read(key))] for key in ("uaddressmode", "vaddressmode"))
    texture = Texture(asset.path, uv, asset.space if color else PyOpenColorIO.ROLE_DATA, (u, v), fill, str(read("filtertype")), color)
    return Sample(texture, tuple(range(width)))


def node_field(declaration: NodeDef, output: Output, read: Callable[[str], Operand], charts: UvCharts, /, *, primary_frame: bool = True) -> Field:
    """Evaluate a MaterialX node directly or through its implementation graph."""
    name, kind, primary = declaration.getNodeString(), output.getType(), charts.primary

    widths = {port.getName(): component_count(port.getType()) for port in declaration.getActiveInputs()}

    def field(key: str, /) -> Field:
        match read(key):
            case str() | ImageAsset():
                raise MaterialXError(name, key, "expected a numeric field")
            case value:
                return value

    match name:
        case "constant":
            return field("value")
        case "extract" | "separate2" | "separate3" | "separate4":
            index = field("index") if name == "extract" else None
            channel = component_index(name, output.getName(), widths["in"], index=int(index) if isinstance(index, float) else index)
            if channel is not None:
                return selected_channels(field("in"), (channel,))
        case "image":
            return image_sample(kind, read, field("default"), lambda: placed_chart(field("texcoord"), primary))
        case "heighttonormal":
            return height_normal(field("in"), field("scale"), placed_chart(field("texcoord"), primary))
        case "normal":
            return FLAT_NORMAL
        case "normalmap" if primary_frame:
            return decoded_normal(field("in"), field("scale"), field("normal"), axes=widths["scale"])
        case "normalmap":
            raise MaterialXError(name, primary, "unsupported Preview normal reference")
        case "geompropvalue" if kind == "vector2":
            return Coordinates(charts.names.get(str(read("geomprop")), ""))
        case "texcoord" if field("index") == 0.0:
            return Coordinates(primary)
        case "place2d":
            return placed_2d(placed_chart(field("texcoord"), primary), *map(field, ("scale", "rotate", "offset", "pivot", "operationorder")))
        case "rotate2d" | "rotate3d" if isinstance(coordinates := field("in"), Coordinates):
            return rotated_coordinates(coordinates, field("amount"), field("axis") if name == "rotate3d" else FLAT_NORMAL)
        case _ if (operation := FIELD_OPERATIONS.get(name)) is not None:
            return operation(*map(field, widths))
        case _:
            graph = declaration.getImplementation()
            if isinstance(graph, NodeGraph) and not isinstance(value := implementation_field(graph, output.getName(), read, charts), str | ImageAsset):
                return value
    raise MaterialXError(name, kind, output.getName(), "unsupported Preview field")


def implementation_field(graph: NodeGraph, output: str, external: Callable[[str], Operand], charts: UvCharts, /) -> Operand:
    """Evaluates an implementation graph over the inputs of the node it implements."""

    def evaluated(declaration: NodeDef, terminal: Output, operand: Callable[[Input], Operand], /) -> Operand:
        ports = {port.getName(): port for port in declaration.getActiveInputs()}
        return node_field(declaration, terminal, lambda key: operand(ports[key]), charts)

    def literal(port: PortElement, /) -> Operand:
        match port.getType(), port.getAttribute("defaultgeomprop"):
            case "filename", _:
                return ImageAsset(materialx_filename(port, materialx_search()), port.getActiveColorSpace())
            case "string", _:
                return port.getValueString()
            case _, "UV0":
                return Coordinates(charts.primary)
            case _, "Nworld":
                return FLAT_NORMAL
            case _:
                return constant_field(port.getValue())

    return graph_values(graph, evaluated, literal, interface=external)(selected_output(graph, output))


# --- [SHADERS]


def linear_color(value: object, space: str, /) -> object:
    """Converts a color from its authored space, or Blender's working space, to linear Rec. 709."""
    if space == PyOpenColorIO.ROLE_DATA:
        return value
    processor, components = unwrap(space, space_processor(PyOpenColorIO.GetCurrentConfig(), space or working_space(), REC709_SCENE)), float_values(value)
    return (*processor.applyRGB(list(components[:3])), *components[3:])


def operand_field(sample: Callable[[object], Field], value: object, /) -> Field:
    """Evaluates a shader output through a reader of shader fields, or reads any other operand as a constant."""
    return sample(shade.Output.GetAttr(value)) if isinstance(value, shade.Output) else constant_field(value)


def shader_fields(registry: object, charts: UvCharts, spaces: Mapping[PurePosixPath, str], /) -> Callable[[object], Field]:
    """Returns a reader of composed shader outputs that evaluates each output once.

    Args:
        registry: Shader registry holding the MaterialX definitions.
        charts: UV charts of the material's meshes.
        spaces: Color space of each exported texture by its authored path.
    """

    @cache
    def sampled(attr: object, /) -> Field:
        node, definition, output = shader_output(registry, attr)
        identifier = str(sdr.ShaderNode.GetIdentifier(definition))
        declaration = materialx_library().getNodeDef(identifier)
        if declaration is None and (asset := shade.Shader.GetSourceAsset(node, CONTEXT)) and asset.resolvedPath:
            declaration = materialx_document(asset.resolvedPath).getNodeDef(shade.Shader.GetSourceAssetSubIdentifier(node, CONTEXT))
        if declaration is None:
            raise MaterialXError(identifier, "MaterialX declaration unavailable")
        ports = {port.getName(): port for port in declaration.getActiveInputs()}

        def constant(name: str, /) -> object:
            value, linked = input_value(node, definition, name)
            if linked is not None and shade.Output(linked):
                raise MaterialXError(usd.Attribute.GetPath(linked))
            return value

        @cache
        def read(name: str, /) -> Operand:
            value, linked = input_value(node, definition, name)
            if linked is not None and shade.Output(linked):
                return sampled(linked)
            match ports[name].getType(), ports[name].getDefaultGeomPropString():
                case "filename", _ if linked is not None and isinstance(value, sdf.AssetPath):
                    layer = authored_layer(linked)
                    relative = usd.Attribute.GetPrim(linked).GetStage().GetEditTarget().GetLayer() == layer
                    token = constant("sourceColorSpace") if sdr.ShaderNode.GetShaderInput(definition, "sourceColorSpace") else ""
                    return ImageAsset(
                        value.path if relative else sdf.ComputeAssetPathRelativeToLayer(layer, value.path), spaces.get(PurePosixPath(value.path)) or color_space(linked, explicit=str(token))
                    )
                case "filename", _:
                    return ImageAsset("")
                case "string", _:
                    return str(value)
                case _, "UV0" if linked is None:
                    return Coordinates(charts.primary)
                case _, "Nworld" if linked is None:
                    return FLAT_NORMAL
                case kind, _ if kind.startswith("color"):
                    return constant_field(linear_color(value, color_space(linked) if linked is not None else ""))
                case _:
                    return constant_field(value)

        if declaration.getNodeString() == "image":
            changed = tuple(key for key in ports if key not in IMAGE_INPUTS and constant(key) != sdr.ShaderNode.GetShaderInput(definition, key).GetDefaultValue())
            if changed:
                raise MaterialXError(shade.Shader.GetPath(node), "unsupported image inputs", changed)
        frame = shade.Shader.GetPrim(node).GetCustomDataByKey("blender:normalChart") or charts.primary
        framed = declaration.getNodeString() != "normalmap" or (
            bool(frame) and frame == charts.primary and all(value_producer(shade.Shader.GetInput(node, key)) is None for key in ("tangent", "bitangent"))
        )
        return node_field(declaration, selected_output(declaration, output), read, charts, primary_frame=framed)

    return sampled


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["linear_color", "operand_field", "shader_fields"]
