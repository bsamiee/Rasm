"""What an expression comes to once constants are computed and terms that decide nothing are left out, over the values it reads or over others."""

from collections.abc import Callable, Mapping
from functools import cache
from graphlib import TopologicalSorter
from types import MappingProxyType
from typing import Final

import bpy
import msgspec.structs
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.values import Value
from rasm.nodes.expressions.values import broadcast, combine_color, combine_xyz, Expr, Input, math, SCALAR_OPERANDS
from rasm.records.fields import Identifier
from rasm.records.iterables import reachable

# --- [VALUES] ---------------------------------------------------------------------------

CALCULATIONS: Final[Mapping[object, numpy.ufunc]] = MappingProxyType({
    "ABSOLUTE": numpy.absolute,
    "ADD": numpy.add,
    "ARCSINE": numpy.arcsin,
    "ARCTAN2": numpy.arctan2,
    "CEIL": numpy.ceil,
    "COSINE": numpy.cos,
    "DARKEN": numpy.minimum,
    "DIVIDE": numpy.divide,
    "DOT_PRODUCT": numpy.vecdot,
    "EXPONENT": numpy.exp,
    "FLOOR": numpy.floor,
    "GREATER_THAN": numpy.greater,
    "LESS_THAN": numpy.less,
    "LIGHTEN": numpy.maximum,
    "MAXIMUM": numpy.maximum,
    "MINIMUM": numpy.minimum,
    "MULTIPLY": numpy.multiply,
    "POWER": numpy.power,
    "SCALE": numpy.multiply,
    "SIGN": numpy.sign,
    "SINE": numpy.sin,
    "SQRT": numpy.sqrt,
    "SUBTRACT": numpy.subtract,
})
CHANNELS: Final[Mapping[str | int, int]] = MappingProxyType({"X": 0, "Y": 1, "Z": 2, "Red": 0, "Green": 1, "Blue": 2, "Alpha": 3, 0: 0, 1: 1, 2: 2, 3: 3})
KEEPING_BLACK: Final = frozenset({bpy.types.CompositorNodeBlur, bpy.types.CompositorNodeDisplace, bpy.types.CompositorNodeExposure, bpy.types.CompositorNodeMapUV})
MEASURING: Final = frozenset({bpy.types.CompositorNodeImageCoordinates, bpy.types.CompositorNodeImageInfo, bpy.types.CompositorNodeRelativeToPixel})
NEUTRAL: Final[Mapping[numpy.ufunc, float]] = MappingProxyType({numpy.add: 0.0, numpy.divide: 1.0, numpy.multiply: 1.0, numpy.power: 1.0, numpy.subtract: 0.0})

# --- [TYPES] ----------------------------------------------------------------------------

type Inputs = Callable[[Expr], tuple[tuple[str | int, Input], ...]]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EXPRESSIONS]


def simplified(expr: Expr, /) -> Input:
    """Constant or operand a shader expression comes to by its own terms, else the expression."""
    found = shorter(expr, lambda held: held.inputs, shader=True)
    return expr if found is None else found


def substituted(expr: Expr, held: Expr, value: Input, suffix: Identifier, /) -> Input:
    """What an expression comes to over another value in place of one it reads.

    Returns:
        A constant, or an expression that shares with the first every node the value does not reach
        and every node that only measures an image. The others add the suffix to their keys, so that
        both can stand in one graph. A constant takes no canvas from what it replaced.
    """

    def followed(node: Expr, address: str | int) -> bool:
        return address != "Image" or node.kind not in MEASURING

    def sources(node: Expr) -> tuple[Expr, ...]:
        terms = (term for address, term in node.inputs if isinstance(term, Expr) and followed(node, address))
        return () if node is held else (*terms, *filter(None, (node.paired,)))

    order = tuple(TopologicalSorter({node: sources(node) for node in reachable((expr,), sources)}).static_order())

    def reached(seeds: frozenset[Expr]) -> frozenset[Expr]:
        """Nodes that read a seed. A zone one of them ends is reached as a whole."""

        @cache
        def reads(node: Expr) -> bool:
            return node in seeds or any(map(reads, sources(node)))

        found = frozenset(filter(reads, order))
        zones = {node.paired.region for node in found if node.paired is not None}
        opened = frozenset(node for node in order if node.region in zones)
        return found if opened <= found else reached(seeds | opened)

    changed, region = reached(frozenset({held})), cache(lambda _: object())

    @cache
    def rebuilt(node: Expr) -> Expr:
        inputs = ((address, fitted(over(term), input_shape(node, address)) if isinstance(term, Expr) and followed(node, address) else term) for address, term in node.inputs)
        return msgspec.structs.replace(
            node,
            inputs=tuple(inputs),
            key=None if node.key is None else f"{node.key}_{suffix}",
            kept=(),
            paired=None if node.paired is None else rebuilt(node.paired),
            region=None if node.region is None else region(node.region),
        )

    @cache
    def over(node: Expr) -> Input:
        return value if node is held else simplified(rebuilt(node)) if node in changed else node

    return tuple(map(over, order))[-1]


def shorter(expr: Expr, operands: Inputs, /, *, shader: bool) -> Input:
    """Constant, operand or shorter node an expression comes to over simplified operands, none where it stays as it is."""
    inputs, members, shape = dict(operands(expr.occurrence)), expr.members, expr.socket_type
    terms = tuple(inputs.values()) if tuple(inputs) == tuple(range(len(inputs))) else ()

    def channels(source: Input) -> dict[int, Input]:
        match source:
            case Expr(kind=bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor) if operation(source) == "RGB":
                return {CHANNELS[address]: term for address, term in operands(source.occurrence)}
            case tuple(constant):
                return {index: lane for index, lane in enumerate(constant) if isinstance(lane, int | float)}
            case _:
                return {}

    def renamed(name: str, *held: Input) -> Expr:
        return msgspec.structs.replace(expr, inputs=tuple(enumerate(held)), members={**members, "operation": name})

    match expr.kind, operation(expr), terms:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath, "MULTIPLY_ADD", (a, b, c):
            product = computed("MULTIPLY", shape, a, b, shader=shader)
            return renamed("ADD", product, c) if product is not None else renamed("MULTIPLY", a, b) if uniform(c) == 0.0 else None
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath, name, _:
            match computed(name, shape, *terms, shader=shader):
                case found if not bool(members.get("use_clamp")):
                    return found
                case int() | float() as number:
                    return min(max(number, 0.0), 1.0)
                case Expr(kind=bpy.types.ShaderNodeMath) as source if source.key is None:
                    return msgspec.structs.replace(source, members={**source.members, "use_clamp": True})
                case _:
                    return None
        case bpy.types.ShaderNodeMix, "MIX", (factor, a, b) if a == b and spare(factor, shader=shader):
            return a
        case bpy.types.ShaderNodeMix, "MIX", (int() | float() as factor, int() | float() | tuple() as a, int() | float() | tuple() as b) if 0.0 <= factor <= 1.0:
            first, second = map(components, (a, b))
            return constant(first + factor * (second - first), shape)
        case bpy.types.ShaderNodeMix, "MIX" | "ADD" | "SUBTRACT" | "MULTIPLY" | "DIVIDE" | "LIGHTEN" | "DARKEN", (factor, a, b) if uniform(factor) == 0.0 and spare(b, shader=shader):
            return a
        case bpy.types.ShaderNodeMix, "MIX", (factor, a, b) if uniform(factor) == 1.0 and spare(a, shader=shader):
            return b
        case bpy.types.ShaderNodeMix, "ADD" | "SUBTRACT" | "MULTIPLY" | "DIVIDE" | "LIGHTEN" | "DARKEN" as blend, (factor, a, b) if uniform(factor) == 1.0:
            found = computed(blend, shape, a, b, shader=shader)
            return found if shader or found is a else None
        case bpy.types.ShaderNodeMix, "MULTIPLY" | "DIVIDE", (factor, a, b) if uniform(a) == 0.0 and spare(factor, shader=shader) and spare(b, shader=shader):
            return a
        case bpy.types.ShaderNodeSeparateXYZ | bpy.types.ShaderNodeSeparateColor, "RGB", (source,):
            lanes = channels(source)
            found = lanes.pop(CHANNELS[expr.socket], None)
            return found if all(spare(lane, shader=shader) for lane in lanes.values() if lane is not found) else None
        case bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor, "RGB", _:
            lanes = channels(expr)
            numbers = tuple(term for term in (*(lanes.get(index, 0.0) for index in range(3)), lanes.get(3, 1.0)) if isinstance(term, int | float))
            return broadcast(numbers, shape) if len(numbers) == 4 else None
        case kind, _, _ if kind in KEEPING_BLACK:
            image, others = inputs.get("Image"), (term for address, term in inputs.items() if address != "Image")
            lanes = channels(image)
            return image if all(lanes.get(index) == 0.0 for index in range(3)) and all(spare(term, shader=shader) for term in others) else None
        case _:
            return None


def operation(expr: Expr, /) -> Value:
    """Member naming what an arithmetic, mix or channel node does, none for a mix that clamps its result."""
    match expr.kind:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeVectorMath:
            return expr.members.get("operation", "ADD")
        case bpy.types.ShaderNodeMix if expr.socket_type is not bpy.types.NodeSocketColor:
            return "MIX"
        case bpy.types.ShaderNodeMix:
            return None if bool(expr.members.get("clamp_result")) else expr.members.get("blend_type", "MIX")
        case _:
            return expr.members.get("mode", "RGB")


@numpy.errstate(all="ignore")
def computed(name: Value, shape: type[bpy.types.NodeSocket], /, *terms: Input, shader: bool) -> Input:
    """An operation over constants in Blender's precision, or the operand that decides it alone, none where the node has to run."""
    calculate = CALCULATIONS.get(name)
    numbers = tuple(components(term) for term in terms if isinstance(term, int | float | tuple))
    match terms:
        case _ if calculate is None or calculate.nin != len(terms):
            return None
        case _ if len(numbers) == len(terms) and numpy.isfinite(lanes := calculate(*numbers)).all():
            return constant(lanes, shape)
        case a, b if uniform(b) == NEUTRAL.get(calculate, numpy.nan):
            return a
        case a, b if uniform(a) == (numpy.nan if calculate.identity is None else calculate.identity):
            return b
        case (Expr() as a, Expr() as b) if name == "SUBTRACT" and a.occurrence is b.occurrence and a.socket == b.socket and spare(a, shader=shader):
            return broadcast(0.0, shape)
        case a, b if (name in {"DOT_PRODUCT", "MULTIPLY", "SCALE"} or (name == "DIVIDE" and shape is not bpy.types.NodeSocketColor)) and 0.0 in {uniform(a), uniform(b)}:
            return broadcast(0.0, shape) if spare(a, shader=shader) and spare(b, shader=shader) else None
        case _:
            return None


# --- [OPERANDS]


def components(term: Input, /) -> NDArray[numpy.float32]:
    """Lanes of a constant in Blender's precision, without opacity."""
    return numpy.asarray(term[:3] if isinstance(term, tuple) else term, numpy.float32)


def constant(lanes: NDArray[numpy.float32 | numpy.bool], shape: type[bpy.types.NodeSocket], /) -> Input:
    """Writes computed lanes as the literal a socket shape takes."""
    held = lanes.astype(float)
    return broadcast(tuple(held.tolist()) if held.ndim else held.item(), shape)


def spare(term: Input, /, *, shader: bool) -> bool:
    """Whether a result may leave an operand out. Outside shader trees a connected one also gives it its canvas, grid or list."""
    match term:
        case Expr(structure_type=structure):
            return shader or structure == "SINGLE"
        case _:
            return True


def fitted(found: Input, shape: type[bpy.types.NodeSocket] | None, /) -> Input:
    """Writes a constant into an input whose shape holds it, and gives any other input one node that does."""
    match found, shape:
        case Expr(), _:
            return found
        case (int() | float(), bpy.types.NodeSocketFloat) | (int() | float() | tuple(), bpy.types.NodeSocketVector | bpy.types.NodeSocketColor):
            return broadcast(found, shape)
        case (float() | int() as x, float() | int() as y, float() | int() as z), _:
            return combine_xyz(x, y, z)
        case (float() | int() as red, float() | int() as green, float() | int() as blue, float() | int() as alpha), _:
            return combine_color(red, green, blue, alpha)
        case _:
            return math("ADD", found, 0.0)


def input_shape(expr: Expr, address: str | int, /) -> type[bpy.types.NodeSocket] | None:
    """Carrier an input takes, none for nodes that state no shape."""
    match expr.kind, address:
        case bpy.types.ShaderNodeMath | bpy.types.ShaderNodeCombineXYZ | bpy.types.ShaderNodeCombineColor, _:
            return bpy.types.NodeSocketFloat
        case bpy.types.ShaderNodeVectorMath, int():
            return bpy.types.NodeSocketFloat if SCALAR_OPERANDS.get(expr.members.get("operation")) == address else bpy.types.NodeSocketVector
        case bpy.types.ShaderNodeSeparateXYZ, _:
            return bpy.types.NodeSocketVector
        case bpy.types.ShaderNodeSeparateColor, _:
            return bpy.types.NodeSocketColor
        case bpy.types.ShaderNodeMix, 0:
            return bpy.types.NodeSocketVector if expr.members.get("factor_mode") == "NON_UNIFORM" else bpy.types.NodeSocketFloat
        case (bpy.types.ShaderNodeMix | bpy.types.GeometryNodeMenuSwitch, int()) | (bpy.types.GeometryNodeSwitch, "False" | "True"):
            return expr.socket_type
        case _:
            return None


def uniform(term: Input, /) -> float | None:
    """Number every channel of a constant holds, opacity aside."""
    match term:
        case int() | float():
            return float(term)
        case (int() | float() as x, y, z, *_) if x == y == z:
            return float(x)
        case _:
            return None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["simplified", "substituted"]
