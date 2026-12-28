"""Values of a MaterialX graph over points of UV charts, calculated on the processor."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final

from MaterialX.PyMaterialXCore import Document, FILENAME_TYPE_STRING, Input, Node, NodeDef, NodeGraph, Output, PortElement, STRING_TYPE_STRING
from msgspec import Struct
import numpy
from numpy.typing import NDArray

from rasm.textures.errors import MaterialXError
from rasm.textures.materialx.networks import component_count, component_index, graph_values, selected_output

# --- [TYPES] ----------------------------------------------------------------------------

type Samples = NDArray[numpy.floating]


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


def graph_samples(
    graph: Document | NodeGraph, charts: Mapping[str, Samples], primary: str, image: Callable[[SampledImage, Samples], Samples], /, *, interface: Callable[[str], Samples | str | Input] | None = None
) -> Callable[[PortElement], Samples]:
    """Returns a reader of the values a port takes over some points, lanes along the last axis and one row alone where nothing varies.

    Points laid out in rows and columns give a height its slope, and any others leave that slope undefined. Directions
    are read in the tangent frame, and a normal keeps the length its map gives it.

    Args:
        graph: Document or implementation graph.
        charts: Coordinates of the points on each UV property.
        primary: UV property that coordinates without a name read.
        image: Reads four lanes of an image at some coordinates. It is asked in the same order at every call of a port.
        interface: Reads an input of the node that `graph` implements.
    """

    def evaluated(node: Node, declaration: NodeDef, output: Output, operand: Callable[[Input], Samples | str | Input], /) -> Samples | str | Input:
        category, kind, place = declaration.getNodeString(), output.getType(), node.getNamePath()
        ports = {port.getName(): port for port in declaration.getActiveInputs()}

        def number(name: str, /) -> Samples:
            value = operand(ports[name])
            if not isinstance(value, numpy.ndarray):
                raise MaterialXError(place, name, "expected a number")
            return value

        match category:
            case "image":
                return sampled(kind, lambda name: operand(ports[name]), number)
            case "texcoord" if not number("index").any() and primary in charts:
                return charts[primary]
            case "geompropvalue" if kind == "vector2" and (chart := charts.get(str(operand(ports["geomprop"])))) is not None:
                return chart
            case "normal" | "tangent" | "bitangent":
                return _FRAME[category]
            case "convert":
                return _resized(number("in"), component_count(kind))
            case "extract" | "separate2" | "separate3" | "separate4":
                index = int(number("index").item()) if category == "extract" else None
                if (channel := component_index(category, output.getName(), component_count(ports["in"].getType()), index=index)) is not None:
                    return number("in")[..., [channel]]
            case _ if (calculate := _CALCULATIONS.get(category)) is not None:
                with numpy.errstate(all="ignore"):
                    return numpy.asarray(calculate(*map(number, ports)))
            case _ if isinstance(body := declaration.getImplementation(), NodeGraph):
                return graph_samples(body, charts, primary, image, interface=lambda name: operand(ports[name]))(selected_output(body, output.getName()))
            case _:
                pass
        raise MaterialXError(place, "states nothing a UV chart can hold", category)

    def sampled(kind: str, read: Callable[[str], object], number: Callable[[str], Samples], /) -> Samples:
        """Samples an image, whose default stands for one that names no file."""
        file, width, default = read("file"), component_count(kind), number("default")
        if not isinstance(file, Input) or not file.getValueString():
            return default
        border = (*map(float, default.reshape((-1, width))[0]), 0.0, 0.0)[:3] if width < 4 else tuple(map(float, default.reshape((-1, 4))[0, :3]))
        alpha = float(default.reshape((-1, width))[0, 3]) if width == 4 else 1.0
        space = file.getActiveColorSpace() if kind.startswith("color") else None
        source = SampledImage(file.getValueString(), space, (str(read("uaddressmode")), str(read("vaddressmode"))), str(read("filtertype")), (*border, alpha))
        return image(source, number("texcoord"))[..., :width]

    def literal(port: PortElement, /) -> Samples | str | Input:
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

    read = graph_values(graph, evaluated, literal, interface=interface)

    def values(port: PortElement, /) -> Samples:
        match read(port):
            case numpy.ndarray() as held:
                return held
            case _:
                raise MaterialXError(port.getNamePath(), "expected a number")

    return values if interface is None else read


# --- [CALCULATIONS]


def _resized(value: Samples, size: int, /) -> Samples:
    """Repeats one lane, or drops lanes and adds missing ones as black with an opaque alpha."""
    width = value.shape[-1]
    if width == 1 or width >= size:
        return value[..., [min(index, width - 1) for index in range(size)]]
    return _combined(value, numpy.array([float(index == 3) for index in range(width, size)]))


def _combined(*lanes: Samples) -> Samples:
    points = numpy.broadcast_shapes(*(lane.shape[:-1] for lane in lanes))
    return numpy.concatenate([numpy.broadcast_to(lane, (*points, lane.shape[-1])) for lane in lanes], axis=-1)


def _dot(first: Samples, second: Samples, /) -> Samples:
    return numpy.sum(first * second, axis=-1, keepdims=True)


def _rotated(value: Samples, degrees: Samples, axis: Samples, /) -> Samples:
    """Turns vectors clockwise about an axis."""
    turn, width = numpy.radians(-degrees), value.shape[-1]
    vector, unit = _resized(value, 3) if width > 2 else _combined(value[..., [0]], value[..., [1]], numpy.zeros(1)), axis / numpy.linalg.norm(axis, axis=-1, keepdims=True)
    return (vector * numpy.cos(turn) + numpy.cross(unit, vector) * numpy.sin(turn) + unit * _dot(unit, vector) * (1.0 - numpy.cos(turn)))[..., :width]


def _height_normal(height: Samples, scale: Samples, coordinates: Samples, /) -> Samples:
    """Encodes the slope of a height over its own coordinates, by a sixteenth of its scale as MaterialX does."""
    if height.ndim == 1:
        return numpy.array((0.5, 0.5, 1.0))
    if height.ndim == 2:
        return numpy.full((len(height), 3), numpy.nan)
    raised = _combined(coordinates, height * scale / 16.0)
    down, across = numpy.gradient(raised, axis=(0, 1))
    normal = numpy.cross(across, down)
    facing = normal * numpy.where(normal[..., 2:] < 0.0, -1.0, 1.0)
    return facing / numpy.linalg.norm(facing, axis=-1, keepdims=True) * 0.5 + 0.5


def _mapped_normal(encoded: Samples, scale: Samples, normal: Samples, tangent: Samples, bitangent: Samples, /) -> Samples:
    x, y, z = (encoded[..., [index]] * 2.0 - 1.0 for index in range(3))
    return tangent * x * scale[..., [0]] + bitangent * y * scale[..., [-1]] + normal * z


_FRAME: Final[Mapping[str, Samples]] = MappingProxyType({
    name: numpy.array(axis) for names, axis in ((("tangent", "Tworld"), (1.0, 0.0, 0.0)), (("bitangent", "Bworld"), (0.0, 1.0, 0.0)), (("normal", "Nworld"), (0.0, 0.0, 1.0))) for name in names
})
_CALCULATIONS: Final[Mapping[str, Callable[..., object]]] = MappingProxyType({
    **{operation.__name__: operation for operation in (numpy.add, numpy.subtract, numpy.multiply, numpy.divide, numpy.power, numpy.sqrt, numpy.sign, numpy.sin, numpy.cos, numpy.tan, numpy.exp)},
    **{operation.__name__: operation for operation in (numpy.floor, numpy.ceil, numpy.round)},
    **dict.fromkeys(("constant", "dot"), lambda value: value),
    **dict.fromkeys(("combine2", "combine3", "combine4"), _combined),
    **{
        name: lambda left, right, held, other, compare=compare: numpy.where(compare(left, right), held, other) for name, compare in (("ifgreater", numpy.greater), ("ifgreatereq", numpy.greater_equal))
    },
    "absval": numpy.absolute,
    "acos": numpy.arccos,
    "asin": numpy.arcsin,
    "atan2": numpy.arctan2,
    "clamp": numpy.clip,
    "crossproduct": numpy.cross,
    "distance": lambda first, second: numpy.linalg.norm(first - second, axis=-1, keepdims=True),
    "dotproduct": _dot,
    "fract": lambda value: value - numpy.floor(value),
    "heighttonormal": _height_normal,
    "ifequal": lambda left, right, held, other: numpy.where(left == right, held, other),
    "invert": lambda value, amount: amount - value,
    "ln": numpy.log,
    "luminance": lambda color, weights: numpy.broadcast_to(_dot(color[..., :3], weights), color[..., :3].shape),
    "magnitude": lambda value: numpy.linalg.norm(value, axis=-1, keepdims=True),
    "max": numpy.maximum,
    "min": numpy.minimum,
    "mix": lambda front, back, share: back + (front - back) * share,
    "modulo": numpy.remainder,
    "normalize": lambda value: value / numpy.linalg.norm(value, axis=-1, keepdims=True),
    "normalmap": _mapped_normal,
    "remap": lambda value, low, high, least, most: least + (value - low) / (high - low) * (most - least),
    "rotate2d": lambda value, degrees: _rotated(value, degrees, _FRAME["normal"]),
    "rotate3d": _rotated,
    "smoothstep": lambda value, low, high: numpy.polyval((-2.0, 3.0, 0.0, 0.0), numpy.clip((value - low) / (high - low), 0.0, 1.0)),
})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SampledImage", "Samples", "graph_samples"]
