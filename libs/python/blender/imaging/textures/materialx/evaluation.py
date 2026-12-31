"""Values of a MaterialX graph over points of UV charts, calculated on the processor."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final

from MaterialX.PyMaterialXCore import Document, FILENAME_TYPE_STRING, Input, Node, NodeDef, NodeGraph, Output, PortElement, STRING_TYPE_STRING
from msgspec import Struct
import numpy
from numpy.typing import NDArray

from rasm.rasters.frames import unit_vectors
from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.networks import component_count, graph_values, selected_output

# --- [VALUES] ---------------------------------------------------------------------------

_FRAME: Final[Mapping[str, NDArray[numpy.float64]]] = MappingProxyType({
    name: axis for names, axis in zip((("tangent", "Tworld"), ("bitangent", "Bworld"), ("normal", "Nworld")), numpy.eye(3), strict=True) for name in names
})

# --- [TYPES] ----------------------------------------------------------------------------

type Samples = NDArray[numpy.float32 | numpy.float64]
type Read = Samples | str | Input

type Calculation = (
    Callable[[Samples], object]
    | Callable[[Samples, Samples], object]
    | Callable[[Samples, Samples, Samples], object]
    | Callable[[Samples, Samples, Samples, Samples], object]
    | Callable[[Samples, Samples, Samples, Samples, Samples], object]
)


class SampledImage(Struct, frozen=True):
    """An image file as one node samples it.

    - `space`: MaterialX color space of its colors, `None` where it holds numbers
    - `wrap`: MaterialX address modes across and up
    - `border`: Lanes that stand outside the image
    """

    file: str
    space: str | None
    wrap: tuple[str, str]
    filter: str
    border: tuple[float, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SAMPLING]


def graph_samples(graph: Document | NodeGraph, charts: Mapping[str, Samples], primary: str, image: Callable[[SampledImage, Samples], Samples], /) -> Callable[[PortElement], Samples]:
    """Returns a reader of the values a port takes over some points, lanes along the last axis and one row alone where nothing varies.

    Points laid out in rows and columns give a height its slope, and any others leave that slope undefined. Directions
    are read in the tangent frame, and a normal keeps the length its map gives it.

    Args:
        graph: Document or implementation graph.
        charts: Coordinates of the points on each UV property.
        primary: UV property that coordinates without a name read.
        image: Reads four lanes of an image at some coordinates. It is asked in the same order at every call of a port.
    """

    def evaluated(node: Node, declaration: NodeDef, output: Output, read: Callable[[str], Read], /) -> Read:
        category, kind, place = declaration.getNodeString(), output.getType(), node.getNamePath()
        ports = {port.getName(): port for port in declaration.getActiveInputs()}

        def number(name: str, /) -> Samples:
            return _numbers(ports[name], read(name))

        match category:
            case "image":
                return sampled(kind, read, number)
            case "texcoord" if not number("index").any() and primary in charts:
                return charts[primary]
            case "geompropvalue" if kind == "vector2" and (chart := charts.get(str(read("geomprop")))) is not None:
                return chart
            case "normal" | "tangent" | "bitangent":
                return _FRAME[category]
            case "convert":
                return _resized(number("in"), component_count(kind))
            case "extract" if 0 <= (index := int(number("index").item())) < component_count(ports["in"].getType()):
                return number("in")[..., [index]]
            case _ if (calculate := _CALCULATIONS.get(category)) is not None:
                with numpy.errstate(all="ignore"):
                    return numpy.asarray(calculate(*map(number, ports)))
            case _ if isinstance(body := declaration.getImplementation(), NodeGraph):
                return graph_values(body, evaluated, literal, interface=read)(selected_output(body, output.getName()))
            case _:
                pass
        raise MaterialXError(place, "states nothing a UV chart can hold", category)

    def sampled(kind: str, read: Callable[[str], Read], number: Callable[[str], Samples], /) -> Samples:
        """Samples an image, whose default stands for one that names no file."""
        file, width, default = read("file"), component_count(kind), number("default")
        if not isinstance(file, Input) or not file.getValueString():
            return default
        lanes = tuple(map(float, default.reshape((-1, width))[0]))
        border = lanes if width == 4 else (*(*lanes, 0.0, 0.0)[:3], 1.0)
        space = file.getActiveColorSpace() if kind.startswith("color") else None
        source = SampledImage(file.getValueString(), space, (str(read("uaddressmode")), str(read("vaddressmode"))), str(read("filtertype")), border)
        return image(source, number("texcoord"))[..., :width]

    def literal(port: PortElement, /) -> Read:
        match port.getType(), port.getAttribute("defaultgeomprop"), port.getValue():
            case kind, _, _ if kind == FILENAME_TYPE_STRING and isinstance(port, Input):
                return port
            case kind, _, _ if kind == STRING_TYPE_STRING:
                return port.getValueString()
            case _, "UV0", _ if primary in charts:
                return charts[primary]
            case _, name, _ if name in _FRAME:
                return _FRAME[name]
            case _, _, None:
                raise MaterialXError(port.getNamePath(), "states no value")
            case _, _, value:
                return numpy.atleast_1d(numpy.asarray(value, dtype=numpy.float64))

    values = graph_values(graph, evaluated, literal)
    return lambda port: _numbers(port, values(port))


def _numbers(port: PortElement, held: Read, /) -> Samples:
    """Refuses a text or a file where a calculation takes a number."""
    if isinstance(held, str | Input):
        raise MaterialXError(port.getNamePath(), "expected a number")
    return held


# --- [CALCULATIONS]


def _resized(value: Samples, size: int, /) -> Samples:
    """Repeats one lane, or drops lanes and adds missing ones as black with an opaque alpha."""
    width = value.shape[-1]
    if width == 1 or width >= size:
        return numpy.broadcast_to(value[..., :size], (*value.shape[:-1], size))
    return _combined(value, (numpy.arange(width, size) == 3).astype(value.dtype))


def _combined(*lanes: Samples) -> Samples:
    points = numpy.broadcast_shapes(*(lane.shape[:-1] for lane in lanes))
    return numpy.concatenate([numpy.broadcast_to(lane, (*points, lane.shape[-1])) for lane in lanes], axis=-1)


def _dot(first: Samples, second: Samples, /) -> Samples:
    return numpy.asarray(numpy.vecdot(first, second))[..., None]


def _rotated(value: Samples, degrees: Samples, axis: Samples, /) -> Samples:
    """Turns vectors clockwise about an axis."""
    turn, width = numpy.radians(-degrees), value.shape[-1]
    vector, unit = _resized(value, 3), unit_vectors(axis)
    cosine = numpy.cos(turn)
    rotated: Samples = vector * cosine + numpy.cross(unit, vector) * numpy.sin(turn) + unit * _dot(unit, vector) * (1.0 - cosine)
    return rotated[..., :width]


def _height_normal(height: Samples, scale: Samples, coordinates: Samples, /) -> Samples:
    """Encodes the slope of a height over its own coordinates, by a sixteenth of its scale as MaterialX does."""
    if height.ndim == 1:
        return numpy.array((0.5, 0.5, 1.0))
    if height.ndim == 2 or min(height.shape[:2]) < 2:
        return numpy.full((*height.shape[:-1], 3), numpy.nan)
    raised = _combined(coordinates, height * scale / 16.0)
    down, across = numpy.gradient(raised, axis=(0, 1))
    normal = numpy.cross(across, down)
    facing: Samples = normal * numpy.where(normal[..., 2:] < 0.0, -1.0, 1.0)
    return numpy.asarray(unit_vectors(facing) * 0.5 + 0.5, dtype=facing.dtype)


def _mapped_normal(encoded: Samples, scale: Samples, normal: Samples, tangent: Samples, bitangent: Samples, /) -> Samples:
    x, y, z = (encoded[..., [index]] * 2.0 - 1.0 for index in range(3))
    return tangent * x * scale[..., [0]] + bitangent * y * scale[..., [-1]] + normal * z


# --- [COMPOSITION] ----------------------------------------------------------------------

_CALCULATIONS: Final[Mapping[str, Calculation]] = MappingProxyType({
    **{operation.__name__: operation for operation in (numpy.add, numpy.subtract, numpy.multiply, numpy.divide, numpy.power, numpy.sqrt, numpy.sign, numpy.sin, numpy.cos, numpy.tan, numpy.exp)},
    **{operation.__name__: operation for operation in (numpy.floor, numpy.ceil, numpy.round)},
    **dict.fromkeys(("constant", "dot"), lambda value: value),
    **dict.fromkeys((f"combine{lanes}" for lanes in range(2, 5)), _combined),
    **{
        name: lambda left, right, held=1.0, other=0.0, compare=compare: numpy.where(compare(left, right), held, other)
        for name, compare in (("ifequal", numpy.equal), ("ifgreater", numpy.greater), ("ifgreatereq", numpy.greater_equal))
    },
    "absval": numpy.absolute,
    "acos": numpy.arccos,
    "asin": numpy.arcsin,
    "atan2": numpy.arctan2,
    "clamp": numpy.clip,
    "crossproduct": numpy.cross,
    "dotproduct": _dot,
    "fract": lambda value: value - numpy.floor(value),
    "heighttonormal": _height_normal,
    "invert": lambda value, amount: amount - value,
    "ln": numpy.log,
    "luminance": lambda color, weights: _combined(*(_dot(color[..., :3], weights),) * 3, color[..., 3:]),
    "magnitude": lambda value: numpy.linalg.norm(value, axis=-1, keepdims=True),
    "max": numpy.maximum,
    "min": numpy.minimum,
    "mix": lambda front, back, share: back + (front - back) * share,
    "modulo": numpy.remainder,
    "normalize": unit_vectors,
    "normalmap": _mapped_normal,
    "remap": lambda value, low, high, least, most: least + (value - low) / (high - low) * (most - least),
    "rotate2d": lambda value, degrees: _rotated(value, degrees, _FRAME["normal"]),
    "rotate3d": _rotated,
    "smoothstep": lambda value, low, high: numpy.polyval((-2.0, 3.0, 0.0, 0.0), numpy.clip((value - low) / (high - low), 0.0, 1.0)),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SampledImage", "Samples", "graph_samples"]
