"""Values of a MaterialX document as constants, affine UV coordinates and arithmetic over sampled texture channels."""

from collections.abc import Callable, Mapping
from functools import partial
from math import atan2, cos, degrees, radians, sin
from types import MappingProxyType
from typing import Final, Self

from MaterialX.PyMaterialXCore import Document, Input, Node, NodeDef, NodeGraph, Output, PortElement
from msgspec import Struct
from msgspec.structs import replace
import numpy
from numpy.typing import ArrayLike, NDArray
import PyOpenColorIO

from rasm.materials.interchange.values import interchange_space
from rasm.materials.texture_maps.sampling import ADDRESS_MODES
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.networks import component_count, component_index, graph_values, selected_output

# --- [TYPES] ----------------------------------------------------------------------------

type Calculation = (
    Callable[[NDArray[numpy.float32]], object]
    | Callable[[NDArray[numpy.float32], NDArray[numpy.float32]], object]
    | Callable[[NDArray[numpy.float32], NDArray[numpy.float32], NDArray[numpy.float32]], object]
    | Callable[[NDArray[numpy.float32], NDArray[numpy.float32], NDArray[numpy.float32], NDArray[numpy.float32]], object]
)
type Field = float | tuple[float, ...] | Coordinates | Sample | Expression
type Operand = Field | ImageAsset | str


class Coordinates(Struct, frozen=True):
    """Affine map of one UV chart, each row of `matrix` giving a component over U and V."""

    chart: str
    matrix: tuple[float, ...] = (1.0, 0.0, 0.0, 1.0)
    offset: tuple[float, ...] = (0.0, 0.0)

    def affine(self, scale: float | tuple[float, ...], bias: float | tuple[float, ...], /) -> Self:
        """Scales then shifts each component."""
        return replace(self, matrix=float_values(numpy.reshape(self.matrix, (-1, 2)) * numpy.asarray(scale)[..., None]), offset=float_values(numpy.add(numpy.multiply(self.offset, scale), bias)))

    def transformed(self, matrix: NDArray[numpy.float64], offset: ArrayLike, /) -> Self:
        """Applies a linear map then an offset to the components."""
        return replace(self, matrix=float_values(matrix @ numpy.reshape(self.matrix, (-1, 2))), offset=float_values(numpy.add(matrix @ self.offset, offset)))

    def scale_rotation(self, /) -> tuple[float, float, float] | None:
        """Factors the map into U scale, V scale and degrees of rotation, absent for a sheared map."""
        a, b, c, d = self.matrix
        angle = atan2(c, a) if a or c else atan2(-b, d)
        ca, sa = cos(angle), sin(angle)
        sx, sy = a * ca + c * sa, d * ca - b * sa
        sheared = max(abs(b * ca + d * sa), abs(c * ca - a * sa)) > 1e-8 * max(abs(sx), abs(sy))
        return None if sheared else (sx, sy, degrees(angle))


class Texture(Struct, frozen=True):
    """Image file placed over a UV chart with its color space, wrap, border and filter."""

    asset: str
    coordinates: Coordinates
    source_space: str
    wrap: tuple[str, str]
    fallback: tuple[float, ...]
    filter: str = "linear"
    color: bool = False


class Sample(Struct, frozen=True):
    """Selected channels of one texture, each scaled then shifted."""

    texture: Texture
    components: tuple[int, ...]
    scale: tuple[float, ...] = ()
    bias: tuple[float, ...] = ()

    def coefficients(self, /) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64]]:
        """Reads the scale and shift of each selected channel."""
        width = len(self.components)
        return numpy.broadcast_to(self.scale or 1.0, (width,)), numpy.broadcast_to(self.bias or 0.0, (width,))

    def affine(self, scale: float | tuple[float, ...], bias: float | tuple[float, ...] = 0.0, /) -> Self:
        """Scales then shifts the sample, repeating one channel across a wider scale."""
        gain, offset = self.coefficients()
        channels = numpy.broadcast_to(self.components, numpy.broadcast_shapes(gain.shape, numpy.shape(scale)))
        return replace(self, components=tuple(map(int, channels)), scale=float_values(gain * scale), bias=float_values(offset * scale + bias))


class Expression(Struct, frozen=True):
    """Array calculation over fields that samples at least one texture."""

    calculate: Calculation
    operands: tuple[Field, ...]
    textures: tuple[Texture, ...]

    @staticmethod
    def arguments(field: Field, calculation: Calculation, /) -> tuple[Field, ...]:
        """Return the original operands when this operation produced the field."""
        return field.operands if isinstance(field, Expression) and field.calculate is calculation else ()


class ImageAsset(Struct, frozen=True):
    """File name operand with its color space."""

    path: str
    space: str = ""


# --- [VALUES] ---------------------------------------------------------------------------

FLAT_NORMAL: Final = (0.0, 0.0, 1.0)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [FIELDS]


def float_values(value: object, /) -> tuple[float, ...]:
    """Flattens numbers into a tuple of floats."""
    return tuple(map(float, numpy.asarray(value, dtype=numpy.float64).flat))


def constant_field(value: object, /) -> float | tuple[float, ...]:
    """Reads numbers as a constant field, one number as a scalar."""
    match float_values(value):
        case (only,):
            return only
        case values:
            return values


def field_textures(field: Field, /) -> tuple[Texture, ...]:
    """Lists the textures a field samples."""
    match field:
        case Sample(texture=texture):
            return (texture,)
        case Expression(textures=textures):
            return textures
        case _:
            return ()


def expression(calculate: Calculation, /, *operands: Field) -> Field:
    """Applies a calculation to fields, evaluating it at once over constants."""
    if all(isinstance(operand, float | tuple) for operand in operands):
        return constant_field(calculate(*(numpy.atleast_1d(numpy.asarray(operand, dtype=numpy.float32)) for operand in operands)))
    return Expression(calculate, operands, tuple(dict.fromkeys(texture for operand in operands for texture in field_textures(operand))))


# --- [COMPONENTS]


def joined(*values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Concatenates components along the last axis."""
    shape = numpy.broadcast_shapes(*(value.shape[:-1] for value in values))
    return numpy.concatenate(tuple(numpy.broadcast_to(value, (*shape, value.shape[-1])) for value in values), axis=-1)


def combined(*fields: Field) -> Field:
    """Joins fields into one, keeping coordinates of one chart affine and channels of one texture sampled."""
    if coordinates := tuple(field for field in fields if isinstance(field, Coordinates)):
        chart = coordinates[0].chart
        if any(not isinstance(field, Coordinates | float) or (isinstance(field, Coordinates) and field.chart != chart) for field in fields):
            raise MaterialXError(chart, "incompatible affine coordinate inputs")
        rows = tuple(field if isinstance(field, Coordinates) else Coordinates(chart, (0.0, 0.0), (field,)) for field in fields if isinstance(field, Coordinates | float))
        return Coordinates(chart, tuple(value for row in rows for value in row.matrix), tuple(value for row in rows for value in row.offset))
    samples = tuple(field for field in fields if isinstance(field, Sample))
    if samples and all(isinstance(field, Sample | float) and (not isinstance(field, Sample) or field.texture == samples[0].texture) for field in fields):
        channels = tuple(field if isinstance(field, Sample) else Sample(samples[0].texture, (0,), (0.0,), (field,)) for field in fields if isinstance(field, Sample | float))
        gain, bias = map(numpy.concatenate, zip(*(channel.coefficients() for channel in channels), strict=True))
        return Sample(samples[0].texture, tuple(index for channel in channels for index in channel.components), float_values(gain), float_values(bias))
    return expression(joined, *fields)


def selected_channels(field: Field, channels: tuple[int, ...], /) -> Field:
    """Selects components without evaluating the field."""
    match field:
        case Sample():
            gain, bias = field.coefficients()
            return replace(field, components=tuple(field.components[channel] for channel in channels), scale=float_values(numpy.take(gain, channels)), bias=float_values(numpy.take(bias, channels)))
        case Coordinates():
            matrix = numpy.take(numpy.reshape(field.matrix, (-1, 2)), channels, axis=0)
            return replace(field, matrix=float_values(matrix), offset=float_values(numpy.take(field.offset, channels)))
        case _ if joined_fields := Expression.arguments(field, joined):
            selected = tuple(joined_fields[channel] for channel in channels)
            return selected[0] if len(selected) == 1 else combined(*selected)
        case _:
            return expression(partial(numpy.take, indices=channels, axis=-1), field)


# --- [ARITHMETIC]


def componentwise(calculate: numpy.ufunc, /, *operands: Field) -> Field:
    """Applies a sum, difference, product or quotient, keeping a sample or coordinates affine against a constant."""
    match operands:
        case (Sample() | Coordinates()) as varying, fixed if not isinstance(fixed, Sample | Coordinates | Expression):
            return varying.affine(*affine_terms(calculate, fixed, reverse=False))
        case fixed, (Sample() | Coordinates()) as varying if not isinstance(fixed, Sample | Coordinates | Expression) and calculate in {numpy.add, numpy.subtract, numpy.multiply}:
            return varying.affine(*affine_terms(calculate, fixed, reverse=True))
        case _:
            return expression(calculate, *operands)


def affine_terms(calculate: numpy.ufunc, fixed: float | tuple[float, ...], /, *, reverse: bool) -> tuple[float | tuple[float, ...], float | tuple[float, ...]]:
    """Recovers the scale and shift of a calculation with one fixed operand from its value at the imaginary unit."""
    value = numpy.asarray(fixed, dtype=numpy.float64)
    operands = (value, 1j) if reverse else (1j, value)
    with numpy.errstate(divide="raise", invalid="raise"):
        image = numpy.asarray(calculate(*operands), dtype=numpy.complex128)

    def part(values: NDArray[numpy.float64]) -> float | tuple[float, ...]:
        return float_values(values) if values.ndim else float(values)

    return part(image.imag), part(image.real)


def dot(left: NDArray[numpy.float32], right: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Calculates the dot product over components."""
    return numpy.asarray(numpy.sum(left * right, axis=-1, keepdims=True), dtype=numpy.float32)


def mix(foreground: NDArray[numpy.float32], background: NDArray[numpy.float32], weight: NDArray[numpy.float32], /) -> object:
    """Interpolates from the background to the foreground by a weight."""
    return background + weight * (foreground - background)


def remapped(value: Field, low: Field, high: Field, least: Field, most: Field, /) -> Field:
    """Moves a range onto another, keeping a sample between fixed limits a sample."""
    share = componentwise(numpy.divide, componentwise(numpy.subtract, value, low), componentwise(numpy.subtract, high, low))
    return componentwise(numpy.add, componentwise(numpy.multiply, share, componentwise(numpy.subtract, most, least)), least)


def chosen(compare: numpy.ufunc, left: NDArray[numpy.float32], right: NDArray[numpy.float32], held: NDArray[numpy.float32], other: NDArray[numpy.float32], /) -> object:
    """Selects the third operand where the comparison of the first two holds, else the fourth."""
    return numpy.where(compare(left, right), held, other)


def normalized(vector: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Scales vectors to unit length, a zero vector becoming +Z."""
    length = numpy.linalg.norm(vector, axis=-1, keepdims=True)
    return numpy.asarray(numpy.divide(vector, length, out=numpy.broadcast_to((0.0, 0.0, 1.0), vector.shape).copy(), where=length > 0.0), dtype=numpy.float32)


# --- [NORMALS]


def height_normal(height: Field, strength: Field, reference: Coordinates, /) -> Field:
    """Encodes the slope of a height over its own chart as a tangent normal."""
    textures = field_textures(height)
    if not textures:
        return (0.5, 0.5, 1.0)
    if any(image.coordinates.chart != reference.chart for image in textures):
        raise MaterialXError(reference.chart, "height and normal use different charts")

    def encoded(values: NDArray[numpy.float32], gain: NDArray[numpy.float32], basis: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
        if values.ndim < 3:
            return numpy.array((0.5, 0.5, 1.0), dtype=numpy.float32)
        v, u = numpy.gradient(values, -1.0 / values.shape[0], 1.0 / values.shape[1], axis=(0, 1))
        gradient = numpy.concatenate((u, v), axis=-1) @ numpy.linalg.pinv(basis.reshape((2, 2)))
        return normalized(numpy.concatenate((-gradient * gain / 16.0, numpy.ones_like(values)), axis=-1)) * 0.5 + 0.5

    return expression(encoded, height, strength, reference)


def decoded_normal(image: Field, strength: Field, base: Field, /, *, axes: int) -> Field:
    """Decodes a tangent normal, scaling its slope by one strength or by one per axis."""
    if any(texture.source_space != PyOpenColorIO.ROLE_DATA for texture in field_textures(image)):
        raise MaterialXError("normalmap", "normal texture needs numeric components")
    x, y = (selected_channels(strength, (index,)) for index in range(2)) if axes == 2 else (strength, strength)
    decoded = componentwise(numpy.multiply, componentwise(numpy.subtract, componentwise(numpy.multiply, image, 2.0), 1.0), combined(x, y, 1.0))
    return decoded if base == FLAT_NORMAL else expression(layered_normal, base, decoded)


def layered_normal(surface: NDArray[numpy.float32], detail: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Reorients a detail normal around a base normal."""
    tangent = numpy.add(surface, FLAT_NORMAL)
    flipped = detail * (-1.0, -1.0, 1.0)
    return normalized(tangent * dot(tangent, flipped) - flipped * tangent[..., 2:3])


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


def node_field(declaration: NodeDef, output: Output, read: Callable[[str], Operand], names: Mapping[str, str], primary: str, /, *, primary_frame: bool = True) -> Field:
    """Evaluate a MaterialX node directly or through its implementation graph."""
    name, kind = declaration.getNodeString(), output.getType()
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
            return Coordinates(names.get(str(read("geomprop")), ""))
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
            if isinstance(graph, NodeGraph) and not isinstance(value := graph_fields(graph, names, primary, read)(selected_output(graph, output.getName())), str | ImageAsset):
                return value
    raise MaterialXError(name, kind, output.getName(), "unsupported Preview field")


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
    u, v = (ADDRESS_MODES[str(read(key))][1] for key in ("uaddressmode", "vaddressmode"))
    texture = Texture(asset.path, uv, asset.space if color else PyOpenColorIO.ROLE_DATA, (u, v), fill, str(read("filtertype")), color)
    return Sample(texture, tuple(range(width)))


def graph_fields(graph: Document | NodeGraph, names: Mapping[str, str], primary: str, external: Callable[[str], Operand] | None = None, /) -> Callable[[PortElement], Operand]:
    """Returns a reader of the values in a document, or in the graph of a node over the inputs of that node.

    Args:
        graph: Document or implementation graph.
        names: Property of each UV map the meshes have.
        primary: Property of the drawn UV map.
        external: Reads an input of the node the graph implements.
    """

    def evaluated(node: Node, declaration: NodeDef, terminal: Output, operand: Callable[[Input], Operand], /) -> Operand:
        ports = {port.getName(): port for port in declaration.getActiveInputs()}
        framed = declaration.getNodeString() != "normalmap" or all(node.getInput(axis) is None for axis in ("tangent", "bitangent"))
        return node_field(declaration, terminal, lambda key: operand(ports[key]), names, primary, primary_frame=framed)

    def literal(port: PortElement, /) -> Operand:
        match port.getType(), port.getAttribute("defaultgeomprop"):
            case "filename", _:
                return ImageAsset(port.getValueString(), interchange_space(port.getActiveColorSpace()))
            case "string", _:
                return port.getValueString()
            case _, "UV0":
                return Coordinates(primary)
            case _, "Nworld":
                return FLAT_NORMAL
            case _:
                return constant_field(port.getValue())

    return graph_values(graph, evaluated, literal, interface=external)


# --- [COMPOSITION] ----------------------------------------------------------------------

FIELD_OPERATIONS: Final[Mapping[str, Callable[[*tuple[Field, ...]], Field]]] = MappingProxyType({
    **{operation.__name__: partial(componentwise, operation) for operation in (numpy.add, numpy.subtract, numpy.multiply, numpy.divide)},
    **{name: partial(expression, partial(chosen, compare)) for name, compare in (("ifgreater", numpy.greater), ("ifgreatereq", numpy.greater_equal), ("ifequal", numpy.equal))},
    **{operation.__name__: partial(expression, operation) for operation in (numpy.power, numpy.sqrt, numpy.sign, numpy.sin, numpy.cos, numpy.tan, numpy.exp, numpy.floor, numpy.ceil, numpy.trunc)},
    **dict.fromkeys(("combine2", "combine3", "combine4"), combined),
    "min": partial(expression, numpy.minimum),
    "remap": remapped,
    "max": partial(expression, numpy.maximum),
    "absval": partial(expression, numpy.abs),
    "atan2": partial(expression, numpy.arctan2),
    "asin": partial(expression, numpy.arcsin),
    "acos": partial(expression, numpy.arccos),
    "ln": partial(expression, numpy.log),
    "modulo": partial(expression, numpy.remainder),
    "round": partial(expression, numpy.round),
    "clamp": partial(expression, numpy.clip),
    "dotproduct": partial(expression, dot),
    "crossproduct": partial(expression, numpy.cross),
    "magnitude": partial(expression, partial(numpy.linalg.norm, axis=-1, keepdims=True)),
    "distance": partial(expression, lambda first, second: numpy.linalg.norm(first - second, axis=-1, keepdims=True)),
    "mix": partial(expression, mix),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
