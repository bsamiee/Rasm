"""Blender value nodes and the MaterialX nodes that compute the same values, one statement for both directions."""

from collections.abc import Callable, Mapping
from functools import cache, reduce
from itertools import chain, pairwise, repeat
from math import e, pi
from types import MappingProxyType
from typing import Final

import bpy
from msgspec import Struct
import numpy

from rasm.datablocks.rna.values import Value
from rasm.materials.surfaces.inputs import arithmetic
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, is_vector_operation, math, mix, vector_math, vector_rotate
from rasm.nodes.settings.curves import ColorRamp, CurvePoints
from rasm.textures.materialx.documents import data_library

# --- [TYPES] ----------------------------------------------------------------------------


class Operation(Struct, frozen=True, kw_only=True):
    """A Blender node in one mode and the standard MaterialX node with the same result.

    Attributes:
        category: MaterialX node category.
        kind: Blender node class.
        returns: MaterialX type of the result.
        members: Settings that select the mode.
        reads: MaterialX types of Blender's inputs in order, the last one repeating.
        order: MaterialX inputs in the order of Blender's enabled inputs, the order of the definition when empty.
        fixed: MaterialX inputs the mode holds at one value.
        constants: Values of Blender's last inputs, which MaterialX has no input for.
        socket: Blender output, needed where the node has several.
    """

    category: str
    kind: type[bpy.types.Node]
    returns: str
    members: Mapping[str, Value] = MappingProxyType({})
    reads: tuple[str, ...] = ("float",)
    order: tuple[str, ...] = ()
    fixed: Mapping[str, float | str] = MappingProxyType({})
    constants: tuple[float, ...] = ()
    socket: str | None = None

    @property
    def ports(self) -> tuple[str, ...]:
        """MaterialX inputs that Blender's inputs feed, in Blender's order."""
        return self.order or tuple(name for name in input_names(self.category, self.returns) if name not in self.fixed)

    def read(self, row: tuple[Input, ...], /) -> tuple[tuple[str, Input, str], ...]:
        """Pairs each Blender input with the MaterialX input it feeds and the type it carries."""
        return tuple(zip(self.ports, row, chain(self.reads, repeat(self.reads[-1]))))

    def matches(self, expr: Expr, /) -> bool:
        """Whether an expression places this node in this mode."""
        tail = tuple(term for _, term in expr.inputs)[len(expr.inputs) - len(self.constants) :]
        stated = all(expr.members.get(name) == value for name, value in self.members.items())
        return expr.kind is self.kind and self.socket in {None, expr.socket} and stated and tail == self.constants


class Port(Struct, frozen=True):
    """Settings and inputs a composite node is written out from.

    Attributes:
        settings: Members of the node.
        inputs: Terms by socket identifier.
        content: Ramp or curves the node holds.
        socket: Output being read.
    """

    settings: Mapping[str, Value]
    inputs: Mapping[str, Input]
    content: ColorRamp | CurvePoints | None
    socket: str

    def __getitem__(self, name: str, /) -> Input:
        """Reads an input by its socket identifier."""
        return self.inputs[name]


class Composite(Struct, frozen=True):
    """A Blender node MaterialX states as several, written out in simpler Blender nodes.

    Attributes:
        body: Writes the node out, or answers nothing for a mode MaterialX cannot state.
        settled: Inputs that decide the shape of the body, so a linked one leaves the node without an equivalent.
    """

    body: Callable[[Port], Input]
    settled: frozenset[str] = frozenset()


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def input_names(category: str, returns: str, /) -> tuple[str, ...]:
    """Lists the inputs of a standard node in the order its definition declares."""
    definitions = data_library().getMatchingNodeDefs(category)
    return tuple(port.getName() for port in next(definition for definition in definitions if definition.getType() == returns).getActiveInputs())


# --- [ARITHMETIC]


def _blend(factor: Input, a: Input, b: Input, shape: type[bpy.types.NodeSocket], /) -> Expr:
    """Mixes without clamping, as MaterialX does."""
    return mix(factor, a, b, socket_type=shape, clamp_factor=False, clamp_result=False)


def _truncated(value: Input, /) -> Input:
    return arithmetic("MULTIPLY", arithmetic("SIGN", value), arithmetic("FLOOR", arithmetic("ABSOLUTE", value)))


def _bounded(value: Input, low: Input, high: Input, /) -> Input:
    return arithmetic("MINIMUM", arithmetic("MAXIMUM", value, low), high)


def _smooth_minimum(a: Input, b: Input, distance: Input, /) -> Input:
    share = arithmetic("DIVIDE", arithmetic("MAXIMUM", arithmetic("SUBTRACT", distance, abs(arithmetic("SUBTRACT", a, b))), 0.0), distance)
    return arithmetic("MINIMUM", a, b) - share * share * share * arithmetic("MULTIPLY", distance, 1.0 / 6.0)


def _snapped(value: Input, step: Input, /) -> Input:
    return arithmetic("MULTIPLY", arithmetic("FLOOR", arithmetic("DIVIDE", value, step)), step)


def _wrapped(value: Input, high: Input, low: Input, /) -> Input:
    span = arithmetic("SUBTRACT", high, low)
    return arithmetic("SUBTRACT", value, arithmetic("MULTIPLY", span, arithmetic("FLOOR", arithmetic("DIVIDE", arithmetic("SUBTRACT", value, low), span))))


_ARITHMETIC: Final[Mapping[str, Callable[..., Input]]] = MappingProxyType({
    "MULTIPLY_ADD": lambda a, b, c: arithmetic("ADD", arithmetic("MULTIPLY", a, b), c),
    "LESS_THAN": lambda a, b: math("GREATER_THAN", b, a),
    "LOGARITHM": lambda a, b: math("LOGARITHM", a, e) / math("LOGARITHM", b, e),
    "INVERSE_SQRT": lambda a: math("DIVIDE", 1.0, math("SQRT", a)),
    "COMPARE": lambda a, b, c: 1.0 - math("GREATER_THAN", abs(math("SUBTRACT", a, b)), math("MAXIMUM", c, 1e-5)),
    "TRUNC": _truncated,
    "SNAP": _snapped,
    "WRAP": _wrapped,
    "MODULO": lambda a, b: arithmetic("SUBTRACT", a, arithmetic("MULTIPLY", b, _truncated(arithmetic("DIVIDE", a, b)))),
    "PINGPONG": lambda a, b: abs(math("FRACT", math("SUBTRACT", a, b) / math("MULTIPLY", b, 2.0)) * math("MULTIPLY", b, 2.0) - b),
    "SMOOTH_MIN": _smooth_minimum,
    "SMOOTH_MAX": lambda a, b, c: -_smooth_minimum(math("MULTIPLY", a, -1.0), math("MULTIPLY", b, -1.0), c),
    "SINH": lambda a: (math("EXPONENT", a) - math("EXPONENT", math("MULTIPLY", a, -1.0))) * 0.5,
    "COSH": lambda a: (math("EXPONENT", a) + math("EXPONENT", math("MULTIPLY", a, -1.0))) * 0.5,
    "TANH": lambda a: (math("EXPONENT", math("MULTIPLY", a, 2.0)) - 1.0) / (math("EXPONENT", math("MULTIPLY", a, 2.0)) + 1.0),
    "RADIANS": lambda a: math("MULTIPLY", a, pi / 180.0),
    "DEGREES": lambda a: math("MULTIPLY", a, 180.0 / pi),
    "PROJECT": lambda a, b: vector_math("SCALE", b, vector_math("DOT_PRODUCT", a, b) / vector_math("DOT_PRODUCT", b, b)),
    "REFLECT": lambda a, b: arithmetic("SUBTRACT", a, vector_math("SCALE", vector_math("NORMALIZE", b), 2.0 * vector_math("DOT_PRODUCT", a, vector_math("NORMALIZE", b)))),
    "FACEFORWARD": lambda a, b, c: vector_math("SCALE", a, 2.0 * math("GREATER_THAN", 0.0, vector_math("DOT_PRODUCT", c, b)) - 1.0),
})


def _calculated(port: Port, /) -> Input:
    """Writes out Math and Vector Math modes, a clamped one over the same mode unclamped."""
    operation, terms = str(port.settings["operation"]), tuple(port.inputs.values())
    if port.settings.get("use_clamp"):
        return Expr.of(bpy.types.ShaderNodeClamp, math(operation, *terms), 0.0, 1.0, members={"clamp_type": "MINMAX"})
    return write(*terms) if (write := _ARITHMETIC.get(operation)) is not None else None


def _ranged(port: Port, /) -> Input:
    """Writes out Map Range over numbers or vectors."""
    value, low, high, start, end, *steps = port.inputs.values()
    share = arithmetic("DIVIDE", arithmetic("SUBTRACT", value, low), arithmetic("SUBTRACT", high, low))
    match port.settings["interpolation_type"], steps:
        case "LINEAR", _:
            shaped = share
        case "STEPPED", (count, *_):
            shaped = arithmetic("DIVIDE", arithmetic("FLOOR", arithmetic("MULTIPLY", share, arithmetic("ADD", count, 1.0))), count)
        case "SMOOTHSTEP", _:
            held = _bounded(share, 0.0, 1.0)
            shaped = held * held * (3.0 - held * 2.0)
        case "SMOOTHERSTEP", _:
            held = _bounded(share, 0.0, 1.0)
            shaped = held * held * held * (held * (held * 6.0 - 15.0) + 10.0)
        case _:
            return None
    result = arithmetic("ADD", start, arithmetic("MULTIPLY", shaped, arithmetic("SUBTRACT", end, start)))
    clamps = port.settings["clamp"] and port.settings["interpolation_type"] in {"LINEAR", "STEPPED"}
    return _bounded(result, arithmetic("MINIMUM", start, end), arithmetic("MAXIMUM", start, end)) if clamps else result


def _blended(port: Port, /) -> Input:
    """Writes out Mix with its clamps and the blend modes that treat each channel alike."""
    factor, a, b = port.inputs.values()
    share = _bounded(factor, 0.0, 1.0) if port.settings["clamp_factor"] else factor
    shape = {"FLOAT": bpy.types.NodeSocketFloat, "VECTOR": bpy.types.NodeSocketVector, "RGBA": bpy.types.NodeSocketColor}.get(str(port.settings["data_type"]))
    if shape is None:
        return None

    def across(term: Input, /) -> Expr:
        return vector_math("ADD", term, (0.0, 0.0, 0.0))

    def toward(reached: Input, /) -> Expr:
        return _blend(share, a, reached, shape)

    left, right = (across(a), across(b)) if shape is bpy.types.NodeSocketColor else (a, b)
    match str(port.settings["blend_type"]) if shape is bpy.types.NodeSocketColor else "MIX":
        case "MIX":
            result = toward(b)
        case "ADD" | "SUBTRACT" | "MULTIPLY" | "DIVIDE" as name:
            result = toward(vector_math(name, left, right))
        case "DARKEN":
            result = toward(vector_math("MINIMUM", left, right))
        case "LIGHTEN":
            result = toward(vector_math("MAXIMUM", left, right))
        case "DIFFERENCE":
            result = toward(abs(left - right))
        case "SCREEN":
            result = toward(1.0 - (1.0 - left) * (1.0 - right))
        case "EXCLUSION":
            result = vector_math("MAXIMUM", toward(left + right - left * right * 2.0), (0.0, 0.0, 0.0))
        case "SOFT_LIGHT":
            result = toward((1.0 - left) * right * left + left * (1.0 - (1.0 - right) * (1.0 - left)))
        case "LINEAR_LIGHT":
            result = left + vector_math("SCALE", right * 2.0 - 1.0, share)
        case _:
            return None
    return vector_math("MINIMUM", vector_math("MAXIMUM", result, (0.0, 0.0, 0.0)), (1.0, 1.0, 1.0)) if port.settings["clamp_result"] and shape is bpy.types.NodeSocketColor else result


# --- [COLOR]


def _shifted(port: Port, /) -> Input:
    """Writes out Hue/Saturation/Value over the channels of an HSV color."""
    hue, saturation, value, factor, color = (port[name] for name in ("Hue", "Saturation", "Value", "Fac", "Color"))
    source = Expr.of(bpy.types.ShaderNodeSeparateColor, color, members={"mode": "HSV"})
    channels = (math("FRACT", source.at("Red") + math("ADD", hue, 0.5)), _bounded(source.at("Green") * saturation, 0.0, 1.0), source.at("Blue") * value)
    shifted = Expr.of(bpy.types.ShaderNodeCombineColor, *channels, members={"mode": "HSV"}, socket_type=bpy.types.NodeSocketColor)
    return _blend(factor, color, shifted, bpy.types.NodeSocketColor)


def _brightened(port: Port, /) -> Input:
    contrast = port["Contrast"]
    gain, offset = math("ADD", contrast, 1.0), math("SUBTRACT", port["Bright"], math("MULTIPLY", contrast, 0.5))
    return vector_math("MAXIMUM", vector_math("ADD", vector_math("SCALE", port["Color"], gain), offset), (0.0, 0.0, 0.0))


def _inverted(port: Port, /) -> Input:
    color = port["Color"]
    return _blend(port["Fac"], color, vector_math("SUBTRACT", (1.0, 1.0, 1.0), color), bpy.types.NodeSocketColor)


def _ramped(port: Port, /) -> Input:
    """Writes out a color ramp between its stops, for the interpolations a few nodes state exactly."""
    if not isinstance(ramp := port.content, ColorRamp) or ramp.color_mode != "RGB" or ramp.interpolation not in {"LINEAR", "EASE", "CONSTANT"}:
        return None
    first, *rest = sorted(ramp.stops, key=lambda stop: stop.position)
    alpha = port.socket == "Alpha"
    factor = port["Fac"]

    def reached(held: Input, pair: tuple[object, object], /) -> Input:
        before, after = pair
        value = after.alpha if alpha else (*after.color, 1.0)
        share = (
            1.0 - math("GREATER_THAN", after.position, factor)
            if ramp.interpolation == "CONSTANT"
            else _bounded(arithmetic("SUBTRACT", factor, before.position) / max(after.position - before.position, 1e-6), 0.0, 1.0)
        )
        eased = share * share * (3.0 - share * 2.0) if ramp.interpolation == "EASE" else share
        return _blend(eased, held, value, bpy.types.NodeSocketFloat if alpha else bpy.types.NodeSocketColor)

    return reduce(reached, pairwise((first, *rest)), first.alpha if alpha else (*first.color, 1.0))


def _curved(points: tuple[tuple[float, float], ...], value: Input, /, *, extended: bool) -> Input:
    """States a curve of straight segments as the sum of what each adds."""
    slopes = tuple((right - left) / (end - start) for (start, left), (end, right) in pairwise(points))
    (origin, base), *_ = points

    def climbed(held: Input, row: tuple[int, float], /) -> Expr:
        index, slope = row
        low = -1e9 if extended and index == 0 else points[index][0]
        high = 1e9 if extended and index == len(slopes) - 1 else points[index + 1][0]
        return arithmetic("ADD", held, arithmetic("SUBTRACT", _bounded(value, low, high), points[index][0]) * slope)

    return reduce(climbed, enumerate(slopes), base) if slopes and origin is not None else base


def _drawn(port: Port, /) -> Input:
    """Writes out curve nodes whose segments are straight."""
    curves = port.content
    if not isinstance(curves, CurvePoints) or curves.tone == "FILMLIKE" or {handle for row in curves.handle for handle in row} != {"VECTOR"}:
        return None
    extended = curves.extend == "EXTRAPOLATED"
    factor, color = tuple(port.inputs.values())
    if len(curves.maps) == 1:
        return _blend(factor, color, _curved(curves.maps[0], color, extended=extended), bpy.types.NodeSocketFloat)
    source = vector_math("ADD", color, (0.0, 0.0, 0.0))
    channels = (source["X"], source["Y"], source["Z"])
    mapped = tuple(_curved(points, channel, extended=extended) for points, channel in zip(curves.maps[:3], channels, strict=True))
    whole = tuple(_curved(curves.maps[3], channel, extended=extended) for channel in mapped) if len(curves.maps) > 3 else mapped
    shape = bpy.types.NodeSocketColor if len(curves.maps) > 3 else bpy.types.NodeSocketVector
    return _blend(factor, color, combine_xyz(*whole), shape)


# --- [COORDINATES]


def turned(value: Input, angles: Input, /, *, inverse: bool = False) -> Input:
    """Rotates a vector by XYZ Euler angles, or back."""
    lanes = angles if isinstance(angles, tuple) else tuple(vector_math("ADD", angles, (0.0, 0.0, 0.0))[axis] for axis in ("X", "Y", "Z"))
    turns = tuple(zip(lanes, ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)), strict=True))
    signed = tuple((arithmetic("MULTIPLY", angle, -1.0) if inverse and isinstance(angle, Expr) else -angle if inverse else angle, axis) for angle, axis in (reversed(turns) if inverse else turns))
    return reduce(lambda held, turn: held if turn[0] == 0.0 else vector_rotate(held, *turn), signed, value)


def _mapped(port: Port, /) -> Input:
    """Writes out the four kinds of Mapping."""
    point, rotation, scale = (port[name] for name in ("Vector", "Rotation", "Scale"))
    match port.settings["vector_type"]:
        case "POINT":
            return vector_math("ADD", turned(vector_math("MULTIPLY", point, scale), rotation), port["Location"])
        case "TEXTURE":
            return vector_math("DIVIDE", turned(vector_math("SUBTRACT", point, port["Location"]), rotation, inverse=True), scale)
        case "VECTOR":
            return turned(vector_math("MULTIPLY", point, scale), rotation)
        case _:
            return vector_math("NORMALIZE", turned(vector_math("DIVIDE", point, scale), rotation))


def _rotated(port: Port, /) -> Input:
    """Writes out Vector Rotate about a center, by an angle on an axis or by Euler angles."""
    center, inverse = port["Center"], bool(port.settings["invert"])
    offset = vector_math("SUBTRACT", port["Vector"], center)
    match port.settings["rotation_type"]:
        case "EULER_XYZ":
            spun = turned(offset, port["Rotation"], inverse=inverse)
        case mode:
            axis = port["Axis"] if mode == "AXIS_ANGLE" else tuple(float(mode[0] == name) for name in "XYZ")
            angle = port["Angle"]
            spun = vector_rotate(offset, arithmetic("MULTIPLY", angle, -1.0) if inverse else angle, axis)
    return vector_math("ADD", spun, center)


def _tilted(port: Port, /) -> Input:
    """Writes out Normal Map strength and a DirectX green channel as a plain OpenGL normal."""
    if port.settings["space"] != "TANGENT":
        return None
    signed = vector_math(
        "SUBTRACT", vector_math("MULTIPLY", port["Color"], (2.0, -2.0 if port.settings["convention"] == "DIRECTX" else 2.0, 2.0)), (1.0, -1.0 if port.settings["convention"] == "DIRECTX" else 1.0, 1.0)
    )
    strength = port["Strength"]
    flat = _bounded(strength, 0.0, 1.0)
    lanes = (signed["X"] * strength, signed["Y"] * strength, 1.0 + (signed["Z"] - 1.0) * flat)
    return Expr.of(
        bpy.types.ShaderNodeNormalMap,
        1.0,
        vector_math("ADD", vector_math("SCALE", combine_xyz(*lanes), 0.5), (0.5, 0.5, 0.5)),
        members={**port.settings, "convention": "OPENGL"},
        socket_type=bpy.types.NodeSocketVector,
    )


# --- [TEXTURES]


def _hashed(*seeds: float) -> float:
    """Draws the number in the unit interval Blender hashes from single-precision seeds."""
    words = [int(word) for word in numpy.array(seeds, numpy.float32).view(numpy.uint32)]
    mask = 0xFFFFFFFF
    start = (0xDEADBEEF + (len(words) << 2) + 13) & mask
    a, b, c = ((start + word) & mask for word in (*words, 0, 0)[:3])

    def turn(value: int, bits: int, /) -> int:
        return ((value << bits) | (value >> (32 - bits))) & mask

    for bits in ((14, 11, 25), (16, 4, 14)):
        c = ((c ^ b) - turn(b, bits[0])) & mask
        a = ((a ^ c) - turn(c, bits[1])) & mask
        b = ((b ^ a) - turn(a, bits[2])) & mask
    c = ((c ^ b) - turn(b, 24)) & mask
    return float(numpy.float32(c) / numpy.float32(mask))


def _offset(seed: float, axes: int, /) -> tuple[float, float, float]:
    lanes = tuple(100.0 + 100.0 * _hashed(seed, float(axis)) for axis in range(axes))
    x, y, z = (*lanes, 0.0)[:3]
    return x, y, z


def fractal(point: Input, octaves: int, roughness: Input, lacunarity: Input, /, *, dimensions: str) -> Expr:
    """Places plain fractal noise, the sum both hosts compute alike."""
    return Expr.of(
        bpy.types.ShaderNodeTexNoise,
        point,
        1.0,
        float(octaves - 1),
        roughness,
        lacunarity,
        0.0,
        socket="Fac",
        socket_type=bpy.types.NodeSocketFloat,
        members={"noise_dimensions": dimensions, "noise_type": "FBM", "normalize": False},
    )


def _noise(point: Input, detail: float, roughness: Input, lacunarity: Input, /, *, dimensions: str, normalize: bool) -> Expr:
    """Sums the octaves of Blender's noise, a fraction of one blending the next in."""
    whole, part = divmod(min(max(detail, 0.0), 15.0), 1.0)

    def summed(octaves: int, /) -> Expr:
        total = fractal(point, octaves, roughness, lacunarity, dimensions=dimensions)
        if not normalize:
            return total
        reach: Input = 1.0
        for _ in range(octaves - 1):
            reach = arithmetic("ADD", arithmetic("MULTIPLY", reach, roughness), 1.0) if isinstance(roughness, Expr) else 1.0 + float(reach) * float(roughness)
        return total * arithmetic("DIVIDE", 0.5, reach) + 0.5

    octaves = int(whole) + 1
    return summed(octaves) if part == 0.0 else _blend(part, summed(octaves), summed(octaves + 1), bpy.types.NodeSocketFloat)


def _clouded(port: Port, /) -> Input:
    """Writes out fractal noise in two or three dimensions with its distortion and colors."""
    dimensions, detail = str(port.settings["noise_dimensions"]), port["Detail"]
    if dimensions not in {"2D", "3D"} or port.settings["noise_type"] != "FBM" or not isinstance(detail, float):
        return None
    axes, distortion = int(dimensions[0]), port["Distortion"]
    point = vector_math("SCALE", port["Vector"], port["Scale"])
    if distortion != 0.0:
        moved = (arithmetic("MULTIPLY", fractal(vector_math("ADD", point, _offset(float(seed), axes)), 1, 0.5, 2.0, dimensions=dimensions), distortion) for seed in range(axes))
        point = vector_math("ADD", point, combine_xyz(*moved))

    def read(at: Input, /) -> Expr:
        return _noise(at, detail, port["Roughness"], port["Lacunarity"], dimensions=dimensions, normalize=bool(port.settings["normalize"]))

    if port.socket == "Fac":
        return read(point)
    return combine_xyz(read(point), *(read(vector_math("ADD", point, _offset(float(axes + index), axes))) for index in range(2)))


def _steadied(point: Input, /) -> Expr:
    return vector_math("SCALE", vector_math("ADD", point, (1e-6, 1e-6, 1e-6)), 0.999999)


def _waved(port: Port, /) -> Input:
    """Writes out bands and rings with their profile and noise."""
    detail = port["Detail"]
    if not isinstance(detail, float):
        return None
    point = _steadied(vector_math("SCALE", port["Vector"], port["Scale"]))
    match port.settings["wave_type"], port.settings["bands_direction"], port.settings["rings_direction"]:
        case "BANDS", "DIAGONAL", _:
            phase = (point["X"] + point["Y"] + point["Z"]) * 10.0
        case "BANDS", ("X" | "Y" | "Z") as axis, _:
            phase = point[axis] * 20.0
        case _, _, direction:
            phase = vector_math("LENGTH", vector_math("MULTIPLY", point, tuple(float(name != direction) for name in "XYZ"))) * 20.0
    phase += port["Phase Offset"]
    if port["Distortion"] != 0.0:
        phase += (_noise(vector_math("SCALE", point, port["Detail Scale"]), detail, port["Detail Roughness"], 2.0, dimensions="3D", normalize=True) * 2.0 - 1.0) * port["Distortion"]
    turns = phase / (2.0 * pi)
    match port.settings["wave_profile"]:
        case "SIN":
            return math("SINE", phase - pi / 2.0) * 0.5 + 0.5
        case "SAW":
            return math("FRACT", turns)
        case _:
            return abs(turns - math("FLOOR", turns + 0.5)) * 2.0


def _swirled(port: Port, /) -> Input:
    """Writes out Magic Texture, one trigonometric step for each level of its depth."""
    point = (
        vector_math("FLOORED_MODULO", vector_math("SCALE", port["Vector"], port["Scale"]), (2.0 * pi,) * 3)
        if is_vector_operation("FLOORED_MODULO")
        else vector_math("SCALE", port["Vector"], port["Scale"])
    )
    x, y, z = (point[axis] for axis in ("X", "Y", "Z"))
    gain, depth = port["Distortion"], int(port.settings["turbulence_depth"])
    a, b, c = math("SINE", (x + y + z) * 5.0), math("COSINE", (y - x - z) * 5.0), -math("COSINE", (z - x - y) * 5.0)
    if depth > 0:
        a, b, c = a * gain, b * gain, c * gain
        b = -math("COSINE", a - b + c) * gain
    steps = (
        (0, lambda p, q, r: math("COSINE", p - q - r)),
        (2, lambda p, q, r: math("SINE", -p - q - r)),
        (0, lambda p, q, r: -math("COSINE", q - p - r)),
        (1, lambda p, q, r: -math("SINE", q - p + r)),
        (1, lambda p, q, r: -math("COSINE", q - p + r)),
        (0, lambda p, q, r: math("COSINE", p + q + r)),
        (2, lambda p, q, r: math("SINE", p + q - r)),
        (0, lambda p, q, r: -math("COSINE", r - p - q)),
        (1, lambda p, q, r: -math("SINE", p - q + r)),
    )
    lanes = [a, b, c]
    for index, step in steps[: max(depth - 1, 0)]:
        lanes[index] = step(*lanes) * gain
    color = vector_math("SUBTRACT", (0.5, 0.5, 0.5), vector_math("SCALE", combine_xyz(*lanes), arithmetic("DIVIDE", 0.5, gain)) if gain != 0.0 else combine_xyz(*lanes))
    return vector_math("DOT_PRODUCT", color, (1.0 / 3.0,) * 3) if port.socket == "Fac" else color


def _graded(port: Port, /) -> Input:
    """Writes out Gradient Texture."""
    point = vector_math("ADD", port["Vector"], (0.0, 0.0, 0.0))
    x, y = point["X"], point["Y"]
    away = math("MAXIMUM", 0.999999 - vector_math("LENGTH", point), 0.0)
    match port.settings["gradient_type"]:
        case "LINEAR":
            share = x
        case "QUADRATIC":
            share = math("MAXIMUM", x, 0.0) * math("MAXIMUM", x, 0.0)
        case "EASING":
            held = _bounded(x, 0.0, 1.0)
            share = held * held * (3.0 - held * 2.0)
        case "DIAGONAL":
            share = (x + y) * 0.5
        case "RADIAL":
            share = math("ARCTAN2", y, x) / (2.0 * pi) + 0.5
        case "QUADRATIC_SPHERE":
            share = away * away
        case _:
            share = away
    return _bounded(share, 0.0, 1.0)


def _checked(port: Port, /) -> Input:
    """Writes out Checker Texture from the parity of its cells."""
    cell = vector_math("FLOOR", _steadied(vector_math("SCALE", port["Vector"], port["Scale"])))
    odd = math("FLOORED_MODULO", cell["X"] + cell["Y"] + cell["Z"], 2.0)
    return odd if port.socket == "Fac" else _blend(odd, port["Color2"], port["Color1"], bpy.types.NodeSocketColor)


# --- [VIEW]


def _facing(normal: Input, /) -> Expr:
    """Reads the cosine between the view and a normal, the shading normal unless one is linked."""
    geometry = Expr.of(bpy.types.ShaderNodeNewGeometry, socket_type=bpy.types.NodeSocketVector)
    return abs(
        vector_math("DOT_PRODUCT", geometry.at("Incoming", bpy.types.NodeSocketVector), geometry.at("Normal", bpy.types.NodeSocketVector) if normal is None else vector_math("NORMALIZE", normal))
    )


def _reflected(cosine: Expr, index: Input, /) -> Input:
    """Computes the share of light a clear surface of one refractive index reflects."""
    away = math("SQRT", math("MAXIMUM", arithmetic("MULTIPLY", index, index) - 1.0 + cosine * cosine, 1e-6))
    across = (away - cosine) / (away + cosine)
    along = (cosine * (away + cosine) - 1.0) / (cosine * (away - cosine) + 1.0)
    return across * across * 0.5 * (along * along + 1.0)


def _weighed(port: Port, /) -> Input:
    """Writes out Layer Weight."""
    blend = port["Blend"]
    if not isinstance(blend, float):
        return None
    cosine, held = _facing(port["Normal"]), min(max(blend, 0.0), 1.0 - 1e-5)
    if port.socket == "Fresnel":
        return _reflected(cosine, 1.0 / max(1.0 - blend, 1e-5))
    return 1.0 - (cosine if blend == 0.5 else math("POWER", cosine, 2.0 * held if held < 0.5 else 0.5 / (1.0 - held)))


def _circled(port: Port, /) -> Input:
    """Writes the direction around an axis of the object, along its surface."""
    generated = Expr.of(bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector)
    normal = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)
    if port.settings["direction_type"] != "RADIAL":
        return None
    x, y, z = (generated[lane] - 0.5 for lane in ("X", "Y", "Z"))
    around = {"X": combine_xyz(0.0, -z, y), "Y": combine_xyz(-z, 0.0, x), "Z": combine_xyz(-y, x, 0.0)}[str(port.settings["axis"])]
    turned = Expr.of(bpy.types.ShaderNodeVectorTransform, around, members={"vector_type": "NORMAL", "convert_from": "OBJECT", "convert_to": "WORLD"}, socket_type=bpy.types.NodeSocketVector)
    return vector_math("CROSS_PRODUCT", normal, vector_math("NORMALIZE", vector_math("CROSS_PRODUCT", turned, normal)))


# --- [COMPOSITION] ----------------------------------------------------------------------

SCALAR_MODES: Final[Mapping[str, str]] = MappingProxyType({
    **{mode.lower(): mode for mode in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE", "POWER", "FLOOR", "CEIL", "SQRT", "SIGN", "ROUND", "FRACT")},
    "atan2": "ARCTAN2",
    "absval": "ABSOLUTE",
    "min": "MINIMUM",
    "max": "MAXIMUM",
    "sin": "SINE",
    "cos": "COSINE",
    "tan": "TANGENT",
    "asin": "ARCSINE",
    "acos": "ARCCOSINE",
    "exp": "EXPONENT",
    "modulo": "FLOORED_MODULO",
})
VECTOR_MODES: Final[Mapping[str, str]] = MappingProxyType({
    **{name: mode for name, mode in SCALAR_MODES.items() if is_vector_operation(mode)},
    "fract": "FRACTION",
    "normalize": "NORMALIZE",
    "distance": "DISTANCE",
    "dotproduct": "DOT_PRODUCT",
    "crossproduct": "CROSS_PRODUCT",
    "magnitude": "LENGTH",
})
_MEASURES: Final = frozenset(("DISTANCE", "DOT_PRODUCT", "LENGTH"))
_PLAIN: Final[Mapping[str, Value]] = MappingProxyType({"blend_type": "MIX", "clamp_factor": False, "clamp_result": False})

OPERATIONS: Final[tuple[Operation, ...]] = (
    *(Operation(category=name, kind=bpy.types.ShaderNodeMath, returns="float", members={"operation": mode, "use_clamp": False}, socket="Value") for name, mode in SCALAR_MODES.items()),
    *(
        Operation(
            category=name,
            kind=bpy.types.ShaderNodeVectorMath,
            returns="float" if mode in _MEASURES else "vector3",
            members={"operation": mode},
            reads=("vector3",),
            socket="Value" if mode in _MEASURES else "Vector",
        )
        for name, mode in VECTOR_MODES.items()
    ),
    Operation(category="multiply", kind=bpy.types.ShaderNodeVectorMath, returns="vector3", members={"operation": "SCALE"}, reads=("vector3", "float"), socket="Vector"),
    Operation(category="ifgreater", kind=bpy.types.ShaderNodeMath, returns="float", members={"operation": "GREATER_THAN", "use_clamp": False}, fixed={"in1": 1.0, "in2": 0.0}, socket="Value"),
    Operation(category="ln", kind=bpy.types.ShaderNodeMath, returns="float", members={"operation": "LOGARITHM", "use_clamp": False}, constants=(e,), socket="Value"),
    Operation(category="clamp", kind=bpy.types.ShaderNodeClamp, returns="float", members={"clamp_type": "MINMAX"}),
    Operation(category="remap", kind=bpy.types.ShaderNodeMapRange, returns="float", members={"data_type": "FLOAT", "interpolation_type": "LINEAR", "clamp": False}),
    Operation(category="smoothstep", kind=bpy.types.ShaderNodeMapRange, returns="float", members={"data_type": "FLOAT", "interpolation_type": "SMOOTHSTEP"}, constants=(0.0, 1.0)),
    Operation(category="mix", kind=bpy.types.ShaderNodeMix, returns="float", members={**_PLAIN, "data_type": "FLOAT"}, order=("mix", "bg", "fg")),
    Operation(category="mix", kind=bpy.types.ShaderNodeMix, returns="vector3", members={**_PLAIN, "data_type": "VECTOR", "factor_mode": "NON_UNIFORM"}, reads=("vector3",), order=("mix", "bg", "fg")),
    Operation(category="mix", kind=bpy.types.ShaderNodeMix, returns="vector3", members={**_PLAIN, "data_type": "VECTOR"}, reads=("float", "vector3"), order=("mix", "bg", "fg")),
    Operation(category="mix", kind=bpy.types.ShaderNodeMix, returns="color3", members={**_PLAIN, "data_type": "RGBA"}, reads=("float", "color3"), order=("mix", "bg", "fg")),
    *(Operation(category="extract", kind=bpy.types.ShaderNodeSeparateXYZ, returns="float", reads=("vector3",), fixed={"index": index}, socket=lane) for index, lane in enumerate("XYZ")),
    *(
        Operation(category="extract", kind=bpy.types.ShaderNodeSeparateColor, returns="float", members={"mode": "RGB"}, reads=("color3",), fixed={"index": index}, socket=lane)
        for index, lane in enumerate(("Red", "Green", "Blue"))
    ),
    Operation(category="combine3", kind=bpy.types.ShaderNodeCombineXYZ, returns="vector3"),
    Operation(category="combine3", kind=bpy.types.ShaderNodeCombineColor, returns="color3", members={"mode": "RGB"}),
    Operation(category="power", kind=bpy.types.ShaderNodeGamma, returns="color3", reads=("color3", "float")),
    Operation(category="blackbody", kind=bpy.types.ShaderNodeBlackbody, returns="color3"),
    Operation(category="position", kind=bpy.types.ShaderNodeNewGeometry, returns="vector3", fixed={"space": "world"}, socket="Position"),
    Operation(category="normal", kind=bpy.types.ShaderNodeNewGeometry, returns="vector3", fixed={"space": "world"}, socket="Normal"),
    Operation(category="position", kind=bpy.types.ShaderNodeTexCoord, returns="vector3", fixed={"space": "object"}, socket="Object"),
    Operation(category="normal", kind=bpy.types.ShaderNodeTexCoord, returns="vector3", fixed={"space": "object"}, socket="Normal"),
    *(
        Operation(
            category=f"transform{kind.lower()}",
            kind=bpy.types.ShaderNodeVectorTransform,
            returns="vector3",
            members={"vector_type": kind, "convert_from": origin.upper(), "convert_to": target.upper()},
            reads=("vector3",),
            fixed={"fromspace": origin, "tospace": target},
        )
        for kind in ("VECTOR", "POINT", "NORMAL")
        for origin, target in (("world", "object"), ("object", "world"))
    ),
)
"""Rows of one Blender node are tried in order when writing, and those of one category when reading."""

COMPOSITES: Final[Mapping[type[bpy.types.Node], Composite]] = MappingProxyType({
    bpy.types.ShaderNodeMath: Composite(_calculated),
    bpy.types.ShaderNodeVectorMath: Composite(_calculated),
    bpy.types.ShaderNodeClamp: Composite(lambda port: _bounded(port["Value"], math("MINIMUM", port["Min"], port["Max"]), math("MAXIMUM", port["Min"], port["Max"]))),
    bpy.types.ShaderNodeMapRange: Composite(_ranged),
    bpy.types.ShaderNodeMix: Composite(_blended),
    bpy.types.ShaderNodeHueSaturation: Composite(_shifted),
    bpy.types.ShaderNodeBrightContrast: Composite(_brightened),
    bpy.types.ShaderNodeInvert: Composite(_inverted),
    bpy.types.ShaderNodeValToRGB: Composite(_ramped),
    bpy.types.ShaderNodeFloatCurve: Composite(_drawn),
    bpy.types.ShaderNodeRGBCurve: Composite(_drawn),
    bpy.types.ShaderNodeVectorCurve: Composite(_drawn),
    bpy.types.ShaderNodeMapping: Composite(_mapped),
    bpy.types.ShaderNodeVectorRotate: Composite(_rotated),
    bpy.types.ShaderNodeNormalMap: Composite(_tilted),
    bpy.types.ShaderNodeTangent: Composite(_circled),
    bpy.types.ShaderNodeTexNoise: Composite(_clouded, frozenset(("Detail", "Distortion"))),
    bpy.types.ShaderNodeTexWave: Composite(_waved, frozenset(("Detail", "Distortion"))),
    bpy.types.ShaderNodeTexMagic: Composite(_swirled, frozenset(("Distortion",))),
    bpy.types.ShaderNodeTexGradient: Composite(_graded),
    bpy.types.ShaderNodeTexChecker: Composite(_checked),
    bpy.types.ShaderNodeFresnel: Composite(lambda port: _reflected(_facing(port["Normal"]), arithmetic("MAXIMUM", port["IOR"], 1e-5))),
    bpy.types.ShaderNodeLayerWeight: Composite(_weighed, frozenset(("Blend",))),
})

CONTENTS: Final[Mapping[type[bpy.types.Node], type[ColorRamp | CurvePoints]]] = MappingProxyType({
    bpy.types.ShaderNodeValToRGB: ColorRamp,
    **dict.fromkeys((bpy.types.ShaderNodeFloatCurve, bpy.types.ShaderNodeRGBCurve, bpy.types.ShaderNodeVectorCurve), CurvePoints),
})
"""Ramp or curves a composite is written out from."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
