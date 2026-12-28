"""Blender value nodes and the MaterialX nodes that compute the same values, one statement for both directions."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from itertools import chain, pairwise, repeat, starmap
from math import e, pi
from types import MappingProxyType
from typing import Final

import bpy
from msgspec import Struct
import numpy

from rasm.datablocks.rna.values import Value
from rasm.materials.surfaces.inputs import arithmetic, lanes, product
from rasm.materials.surfaces.normals import geometry_normal, shading_vector
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, is_vector_operation, math, mix, vector_math, vector_rotate
from rasm.nodes.settings.curves import ColorRamp, ColorStop, CurvePoints, Points
from rasm.textures.materialx.documents import data_library

# --- [TYPES] ----------------------------------------------------------------------------

type Given = Mapping[str, Input[float]]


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


class Composite(Struct, frozen=True):
    """A Blender node MaterialX states as several, written out in simpler Blender nodes.

    Attributes:
        body: Writes the node out from its linked and settled inputs by socket and the node itself, or answers nothing for a mode MaterialX cannot state.
        settled: Inputs that decide the shape of the body, so a linked one leaves the node without an equivalent.
    """

    body: Callable[[Given, Expr], Input]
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


def _bounded(value: Input[float], low: Input[float] = 0.0, high: Input[float] = 1.0, /) -> Input[float]:
    return arithmetic("MINIMUM", arithmetic("MAXIMUM", value, low), high)


def _eased(share: Input[float], /) -> Input[float]:
    """Bends a share of the unit interval into an S."""
    return share * share * (3.0 - share * 2.0)


def _stepped(value: Input[float], step: Input[float], /) -> Input[float]:
    """Finds the whole steps that lie below a value."""
    return product(arithmetic("FLOOR", arithmetic("DIVIDE", value, step)), step)


def _truncated(value: Input[float], /) -> Input[float]:
    return product(arithmetic("SIGN", value), arithmetic("FLOOR", arithmetic("ABSOLUTE", value)))


def _smooth_minimum(a: Input[float], b: Input[float], distance: Input[float], /) -> Input[float]:
    share = arithmetic("DIVIDE", arithmetic("MAXIMUM", arithmetic("SUBTRACT", distance, abs(arithmetic("SUBTRACT", a, b))), 0.0), distance)
    return arithmetic("MINIMUM", a, b) - share * share * share * product(distance, 1.0 / 6.0)


_ARITHMETIC: Final[Mapping[str, Callable[..., Input]]] = MappingProxyType({
    "MULTIPLY_ADD": lambda a, b, c: arithmetic("ADD", product(a, b), c),
    "LESS_THAN": lambda a, b: math("GREATER_THAN", b, a),
    "LOGARITHM": lambda a, b: math("LOGARITHM", a, e) / math("LOGARITHM", b, e),
    "INVERSE_SQRT": lambda a: math("DIVIDE", 1.0, math("SQRT", a)),
    "COMPARE": lambda a, b, c: 1.0 - math("GREATER_THAN", abs(math("SUBTRACT", a, b)), math("MAXIMUM", c, 1e-5)),
    "TRUNC": _truncated,
    "SNAP": _stepped,
    "WRAP": lambda a, high, low: arithmetic("SUBTRACT", a, _stepped(arithmetic("SUBTRACT", a, low), arithmetic("SUBTRACT", high, low))),
    "MODULO": lambda a, b: arithmetic("SUBTRACT", a, product(b, _truncated(arithmetic("DIVIDE", a, b)))),
    "PINGPONG": lambda a, b: abs(math("FRACT", math("SUBTRACT", a, b) / math("MULTIPLY", b, 2.0)) * math("MULTIPLY", b, 2.0) - b),
    "SMOOTH_MIN": _smooth_minimum,
    "SMOOTH_MAX": lambda a, b, c: product(_smooth_minimum(math("MULTIPLY", a, -1.0), math("MULTIPLY", b, -1.0), c), -1.0),
    "SINH": lambda a: (math("EXPONENT", a) - math("EXPONENT", math("MULTIPLY", a, -1.0))) * 0.5,
    "COSH": lambda a: (math("EXPONENT", a) + math("EXPONENT", math("MULTIPLY", a, -1.0))) * 0.5,
    "TANH": lambda a: (math("EXPONENT", math("MULTIPLY", a, 2.0)) - 1.0) / (math("EXPONENT", math("MULTIPLY", a, 2.0)) + 1.0),
    "RADIANS": lambda a: math("MULTIPLY", a, pi / 180.0),
    "DEGREES": lambda a: math("MULTIPLY", a, 180.0 / pi),
    "PROJECT": lambda a, b: vector_math("SCALE", b, vector_math("DOT_PRODUCT", a, b) / vector_math("DOT_PRODUCT", b, b)),
    "REFLECT": lambda a, b: arithmetic("SUBTRACT", a, vector_math("SCALE", vector_math("NORMALIZE", b), 2.0 * vector_math("DOT_PRODUCT", a, vector_math("NORMALIZE", b)))),
    "FACEFORWARD": lambda a, b, c: vector_math("SCALE", a, 2.0 * math("GREATER_THAN", 0.0, vector_math("DOT_PRODUCT", c, b)) - 1.0),
})


def _calculated(given: Given, expr: Expr, /) -> Input:
    """Writes out Math and Vector Math modes, a clamped one over the same mode unclamped."""
    match expr.members:
        case {"operation": str(operation), "use_clamp": True}:
            held = Expr.of(bpy.types.ShaderNodeMath, *given.values(), socket="Value", socket_type=bpy.types.NodeSocketFloat, members={"operation": operation, "use_clamp": False})
            return Expr.of(bpy.types.ShaderNodeClamp, held, 0.0, 1.0, members={"clamp_type": "MINMAX"})
        case {"operation": str(operation)} if operation in _ARITHMETIC:
            return _ARITHMETIC[operation](*given.values())
        case _:
            return None


def _ranged(given: Given, expr: Expr, /) -> Input:
    """Writes out Map Range over numbers or vectors."""
    value, low, high, start, end, *steps = given.values()
    share = arithmetic("DIVIDE", arithmetic("SUBTRACT", value, low), arithmetic("SUBTRACT", high, low))
    match expr.members["interpolation_type"], steps:
        case "LINEAR", _:
            shaped = share
        case "STEPPED", (count, *_):
            shaped = arithmetic("DIVIDE", arithmetic("FLOOR", product(share, arithmetic("ADD", count, 1.0))), count)
        case "SMOOTHSTEP", _:
            shaped = _eased(_bounded(share))
        case "SMOOTHERSTEP", _:
            held = _bounded(share)
            shaped = held * held * held * (held * (held * 6.0 - 15.0) + 10.0)
        case _:
            return None
    result = arithmetic("ADD", start, product(shaped, arithmetic("SUBTRACT", end, start)))
    clamps = expr.members["clamp"] is True and expr.members["interpolation_type"] in {"LINEAR", "STEPPED"}
    return _bounded(result, arithmetic("MINIMUM", start, end), arithmetic("MAXIMUM", start, end)) if clamps else result


_BLENDS: Final[Mapping[str, Callable[..., Input]]] = MappingProxyType({
    "MIX": lambda _, b: b,
    **{name: partial(vector_math, name) for name in ("ADD", "SUBTRACT", "MULTIPLY", "DIVIDE")},
    "DARKEN": partial(vector_math, "MINIMUM"),
    "LIGHTEN": partial(vector_math, "MAXIMUM"),
    "DIFFERENCE": lambda a, b: abs(a - b),
    "SCREEN": lambda a, b: 1.0 - (1.0 - a) * (1.0 - b),
    "EXCLUSION": lambda a, b: a + b - a * b * 2.0,
    "SOFT_LIGHT": lambda a, b: (1.0 - a) * b * a + a * (1.0 - (1.0 - b) * (1.0 - a)),
    "LINEAR_LIGHT": lambda a, b: a + b * 2.0 - 1.0,
})
"""What each blend mode that treats every channel alike reaches at full strength."""


def _blended(given: Given, expr: Expr, /) -> Input:
    """Writes out Mix with its clamps and blend modes."""
    factor, a, b = given.values()
    colored = expr.members["data_type"] == "RGBA"
    mode, clamps = (str(expr.members["blend_type"]), expr.members["clamp_result"] is True) if colored else ("MIX", False)
    if mode not in _BLENDS or expr.members["data_type"] == "ROTATION":
        return None
    left, right = (vector_math("ADD", term, 0.0) for term in (a, b)) if mode != "MIX" else (a, b)
    result = _blend(_bounded(factor) if expr.members["clamp_factor"] is True else factor, a, _BLENDS[mode](left, right), expr.socket_type)
    held = vector_math("MAXIMUM", result, 0.0) if mode == "EXCLUSION" or clamps else result
    return vector_math("MINIMUM", held, 1.0) if clamps else held


# --- [COLOR]


def _shifted(given: Given, _expr: Expr, /) -> Input:
    """Writes out Hue/Saturation/Value over the channels of an HSV color."""
    source = Expr.of(bpy.types.ShaderNodeSeparateColor, given["Color"], members={"mode": "HSV"})
    channels = (math("FRACT", source.at("Red") + math("ADD", given["Hue"], 0.5)), _bounded(source.at("Green") * given["Saturation"]), source.at("Blue") * given["Value"])
    shifted = Expr.of(bpy.types.ShaderNodeCombineColor, *channels, members={"mode": "HSV"}, socket_type=bpy.types.NodeSocketColor)
    return _blend(given["Fac"], given["Color"], shifted, bpy.types.NodeSocketColor)


def _brightened(given: Given, _expr: Expr, /) -> Input:
    gain, offset = math("ADD", given["Contrast"], 1.0), math("SUBTRACT", given["Bright"], math("MULTIPLY", given["Contrast"], 0.5))
    return vector_math("MAXIMUM", vector_math("ADD", vector_math("SCALE", given["Color"], gain), offset), 0.0)


def _ramped(given: Given, expr: Expr, /) -> Input:
    """Writes out a color ramp between its stops, for the interpolations a few nodes state exactly."""
    ramp, factor = expr.content, given["Fac"]
    if not isinstance(ramp, ColorRamp) or ramp.color_mode != "RGB" or ramp.interpolation not in {"LINEAR", "EASE", "CONSTANT"}:
        return None

    def shown(stop: ColorStop, /) -> Input:
        return stop.alpha if expr.socket == "Alpha" else (*stop.color, 1.0)

    def reached(held: Input, pair: tuple[ColorStop, ColorStop], /) -> Input:
        before, after = pair
        if ramp.interpolation == "CONSTANT":
            return _blend(1.0 - math("GREATER_THAN", after.position, factor), held, shown(after), expr.socket_type)
        share = _bounded(arithmetic("SUBTRACT", factor, before.position) / max(after.position - before.position, 1e-6))
        return _blend(_eased(share) if ramp.interpolation == "EASE" else share, held, shown(after), expr.socket_type)

    stops = sorted(ramp.stops, key=lambda stop: stop.position)
    return reduce(reached, pairwise(stops), shown(stops[0]))


def _curved(points: Points, value: Input[float], /, *, extended: bool) -> Input[float]:
    """States a curve of straight segments as the sum of what each adds."""
    ends = (-1e9, 1e9) if extended else (points[0][0], points[-1][0])
    lows, highs = (ends[0], *(x for x, _ in points[1:-1])), (*(x for x, _ in points[1:-1]), ends[1])
    climbs = (
        product(arithmetic("SUBTRACT", _bounded(value, low, high), start), (right - left) / (end - start))
        for ((start, left), (end, right)), low, high in zip(pairwise(points), lows, highs, strict=True)
    )
    return reduce(partial(arithmetic, "ADD"), climbs, points[0][1])


def _drawn(given: Given, expr: Expr, /) -> Input:
    """Writes out curve nodes whose segments are straight, three channels each through its own curve and then all through a fourth."""
    curves = expr.content
    if not isinstance(curves, CurvePoints) or curves.tone == "FILMLIKE" or {handle for row in curves.handle for handle in row} != {"VECTOR"}:
        return None
    curved = partial(_curved, extended=curves.extend == "EXTRAPOLATED")
    factor, value = given.values()
    if len(curves.maps) == 1:
        return _blend(factor, value, curved(curves.maps[0], value), expr.socket_type)
    channels = starmap(curved, zip(curves.maps[:3], lanes(value), strict=True))
    return _blend(factor, value, combine_xyz(*(reduce(lambda held, points: curved(points, held), curves.maps[3:], channel) for channel in channels)), expr.socket_type)


# --- [COORDINATES]


def _turned(value: Expr, angles: Input[float], /, *, inverse: bool = False) -> Expr:
    """Rotates a vector by XYZ Euler angles, or back."""
    turns = tuple(zip(lanes(angles), ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0)), strict=True))
    return reduce(lambda held, turn: vector_rotate(held, *turn), ((product(angle, -1.0), axis) for angle, axis in reversed(turns)) if inverse else turns, value)


def _mapped(given: Given, expr: Expr, /) -> Input:
    """Writes out the four kinds of Mapping."""
    point, rotation, scale = (given[name] for name in ("Vector", "Rotation", "Scale"))
    match expr.members["vector_type"]:
        case "POINT":
            return vector_math("ADD", _turned(vector_math("MULTIPLY", point, scale), rotation), given["Location"])
        case "TEXTURE":
            return vector_math("DIVIDE", _turned(vector_math("SUBTRACT", point, given["Location"]), rotation, inverse=True), scale)
        case "VECTOR":
            return _turned(vector_math("MULTIPLY", point, scale), rotation)
        case _:
            return vector_math("NORMALIZE", _turned(vector_math("DIVIDE", point, scale), rotation))


def _rotated(given: Given, expr: Expr, /) -> Input:
    """Writes out Vector Rotate about a center, by an angle on an axis or by Euler angles."""
    inverse, offset = expr.members["invert"] is True, vector_math("SUBTRACT", given["Vector"], given["Center"])
    mode = str(expr.members["rotation_type"])
    if mode == "EULER_XYZ":
        return vector_math("ADD", _turned(offset, given["Rotation"], inverse=inverse), given["Center"])
    axis = given["Axis"] if mode == "AXIS_ANGLE" else tuple(float(mode[0] == name) for name in "XYZ")
    return vector_math("ADD", vector_rotate(offset, product(given["Angle"], -1.0 if inverse else 1.0), axis), given["Center"])


def _tilted(given: Given, expr: Expr, /) -> Input:
    """Writes out Normal Map strength and a DirectX green channel as a plain OpenGL normal."""
    if expr.members["space"] != "TANGENT":
        return None
    strength, up = given["Strength"], -1.0 if expr.members["convention"] == "DIRECTX" else 1.0
    signed = vector_math("SUBTRACT", vector_math("MULTIPLY", given["Color"], (2.0, 2.0 * up, 2.0)), (1.0, up, 1.0))
    lane = combine_xyz(signed["X"] * strength, signed["Y"] * strength, 1.0 + (signed["Z"] - 1.0) * _bounded(strength))
    plain = vector_math("ADD", vector_math("SCALE", lane, 0.5), 0.5)
    return Expr.of(bpy.types.ShaderNodeNormalMap, 1.0, plain, socket_type=bpy.types.NodeSocketVector, members=expr.members, convention="OPENGL")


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
    x, y, z = (100.0 + 100.0 * _hashed(seed, float(axis)) if axis < axes else 0.0 for axis in range(3))
    return x, y, z


def fractal(point: Input, octaves: int, roughness: Input, lacunarity: Input, /, *, dimensions: str) -> Expr:
    """Places plain fractal noise, the sum both hosts compute alike."""
    given, plain = (point, 1.0, float(octaves - 1), roughness, lacunarity, 0.0), {"noise_dimensions": dimensions, "noise_type": "FBM", "normalize": False}
    return Expr.of(bpy.types.ShaderNodeTexNoise, *given, socket="Fac", socket_type=bpy.types.NodeSocketFloat, members=plain)


def _noise(point: Input, detail: float, roughness: Input[float], lacunarity: Input[float], /, *, dimensions: str, normalize: bool) -> Expr:
    """Sums the octaves of Blender's noise, a fraction of one blending the next in."""
    whole, part = divmod(min(max(detail, 0.0), 15.0), 1.0)

    def summed(octaves: int, /) -> Expr:
        total = fractal(point, octaves, roughness, lacunarity, dimensions=dimensions)
        reach = reduce(lambda held, _: arithmetic("ADD", product(held, roughness), 1.0), range(octaves - 1), 1.0)
        return total * arithmetic("DIVIDE", 0.5, reach) + 0.5 if normalize else total

    octaves = int(whole) + 1
    return summed(octaves) if part == 0.0 else _blend(part, summed(octaves), summed(octaves + 1), bpy.types.NodeSocketFloat)


def _clouded(given: Given, expr: Expr, /) -> Input:
    """Writes out fractal noise in two or three dimensions with its distortion and colors."""
    dimensions, detail, distortion = str(expr.members["noise_dimensions"]), given["Detail"], given["Distortion"]
    if dimensions not in {"2D", "3D"} or expr.members["noise_type"] != "FBM" or isinstance(detail, Expr):
        return None
    axes, plain = int(dimensions[0]), vector_math("SCALE", given["Vector"], given["Scale"])
    moved = (product(fractal(vector_math("ADD", plain, _offset(float(seed), axes)), 1, 0.5, 2.0, dimensions=dimensions), distortion) for seed in range(axes))
    point = plain if distortion == 0.0 else vector_math("ADD", plain, combine_xyz(*moved))
    read = partial(_noise, dimensions=dimensions, normalize=expr.members["normalize"] is True)
    places = (point, *(vector_math("ADD", point, _offset(float(axes + index), axes)) for index in range(2)))
    channels = tuple(read(place, detail, given["Roughness"], given["Lacunarity"]) for place in places)
    return channels[0] if expr.socket == "Fac" else combine_xyz(*channels)


def _steadied(given: Given, /) -> Expr:
    """Scales a place and moves it off the edges between cells, as Blender does."""
    return vector_math("SCALE", vector_math("ADD", vector_math("SCALE", given["Vector"], given["Scale"]), 1e-6), 0.999999)


def _waved(given: Given, expr: Expr, /) -> Input:
    """Writes out bands and rings with their profile and noise."""
    detail, distortion, point = given["Detail"], given["Distortion"], _steadied(given)
    if isinstance(detail, Expr):
        return None
    across = {"X": point["X"], "Y": point["Y"], "Z": point["Z"]}
    match expr.members["wave_type"], expr.members["bands_direction"], expr.members["rings_direction"]:
        case "BANDS", "DIAGONAL", _:
            bands = (across["X"] + across["Y"] + across["Z"]) * 10.0
        case "BANDS", axis, _:
            bands = across[str(axis)] * 20.0
        case _, _, direction:
            bands = vector_math("LENGTH", vector_math("MULTIPLY", point, tuple(float(name != direction) for name in "XYZ"))) * 20.0
    cloud = _noise(vector_math("SCALE", point, given["Detail Scale"]), detail, given["Detail Roughness"], 2.0, dimensions="3D", normalize=True)
    calm = bands + given["Phase Offset"]
    phase = calm if distortion == 0.0 else calm + (cloud * 2.0 - 1.0) * distortion
    turns = phase / (2.0 * pi)
    match expr.members["wave_profile"]:
        case "SIN":
            return math("SINE", phase - pi / 2.0) * 0.5 + 0.5
        case "SAW":
            return math("FRACT", turns)
        case _:
            return abs(turns - math("FLOOR", turns + 0.5)) * 2.0


_SWIRLS: Final[tuple[tuple[int, Callable[[Expr, Expr, Expr], Expr]], ...]] = (
    (1, lambda a, b, c: -math("COSINE", a - b + c)),
    (0, lambda a, b, c: math("COSINE", a - b - c)),
    (2, lambda a, b, c: math("SINE", -a - b - c)),
    (0, lambda a, b, c: -math("COSINE", b - a - c)),
    (1, lambda a, b, c: -math("SINE", b - a + c)),
    (1, lambda a, b, c: -math("COSINE", b - a + c)),
    (0, lambda a, b, c: math("COSINE", a + b + c)),
    (2, lambda a, b, c: math("SINE", a + b - c)),
    (0, lambda a, b, c: -math("COSINE", c - a - b)),
    (1, lambda a, b, c: -math("SINE", a - b + c)),
)
"""Lane that each step of Magic Texture replaces, and by what."""


def _swirled(given: Given, expr: Expr, /) -> Input:
    """Writes out Magic Texture, one trigonometric step for each level of its depth."""
    point, gain, depth = vector_math("SCALE", given["Vector"], given["Scale"]), given["Distortion"], expr.members["turbulence_depth"]
    if not isinstance(depth, int):
        return None
    x, y, z = lanes(point)
    first = (math("SINE", (x + y + z) * 5.0), math("COSINE", (y - x - z) * 5.0), -math("COSINE", (z - x - y) * 5.0))
    swirl = reduce(lambda held, step: (*held[: step[0]], step[1](*held) * gain, *held[step[0] + 1 :]), _SWIRLS[:depth], tuple(lane * gain for lane in first) if depth > 0 else first)
    color = vector_math("SUBTRACT", 0.5, combine_xyz(*swirl) if gain == 0.0 else vector_math("SCALE", combine_xyz(*swirl), arithmetic("DIVIDE", 0.5, gain)))
    return vector_math("DOT_PRODUCT", color, 1.0 / 3.0) if expr.socket == "Fac" else color


def _graded(given: Given, expr: Expr, /) -> Input:
    """Writes out Gradient Texture."""
    x, y, _ = lanes(given["Vector"])
    away = math("MAXIMUM", 0.999999 - vector_math("LENGTH", given["Vector"]), 0.0)
    match expr.members["gradient_type"]:
        case "LINEAR":
            return _bounded(x)
        case "QUADRATIC":
            return _bounded(math("MAXIMUM", x, 0.0) * math("MAXIMUM", x, 0.0))
        case "EASING":
            return _bounded(_eased(_bounded(x)))
        case "DIAGONAL":
            return _bounded((x + y) * 0.5)
        case "RADIAL":
            return _bounded(math("ARCTAN2", y, x) / (2.0 * pi) + 0.5)
        case "QUADRATIC_SPHERE":
            return _bounded(away * away)
        case _:
            return _bounded(away)


def _checked(given: Given, expr: Expr, /) -> Input:
    """Writes out Checker Texture from the parity of its cells."""
    x, y, z = lanes(vector_math("FLOOR", _steadied(given)))
    odd = math("FLOORED_MODULO", x + y + z, 2.0)
    return odd if expr.socket == "Fac" else _blend(odd, given["Color2"], given["Color1"], bpy.types.NodeSocketColor)


# --- [VIEW]


def _facing(normal: Input, /) -> Expr:
    """Reads the cosine between the view and a normal, the shading normal unless one is linked."""
    shading = geometry_normal()
    return abs(vector_math("DOT_PRODUCT", shading.at("Incoming", bpy.types.NodeSocketVector), shading if normal is None else vector_math("NORMALIZE", normal)))


def _reflected(cosine: Expr, index: Input[float], /) -> Input:
    """Computes the share of light a clear surface of one refractive index reflects."""
    away = math("SQRT", math("MAXIMUM", product(index, index) - 1.0 + cosine * cosine, 1e-6))
    across = (away - cosine) / (away + cosine)
    along = (cosine * (away + cosine) - 1.0) / (cosine * (away - cosine) + 1.0)
    return across * across * 0.5 * (along * along + 1.0)


def _weighed(given: Given, expr: Expr, /) -> Input:
    """Writes out Layer Weight."""
    blend, cosine = given["Blend"], _facing(given.get("Normal"))
    if isinstance(blend, Expr):
        return None
    if expr.socket == "Fresnel":
        return _reflected(cosine, 1.0 / max(1.0 - blend, 1e-5))
    held = min(max(blend, 0.0), 1.0 - 1e-5)
    return 1.0 - (cosine if blend == 0.5 else math("POWER", cosine, 2.0 * held if held < 0.5 else 0.5 / (1.0 - held)))


def _circled(axis: str, /) -> Input:
    """Writes the direction around an axis of the object, along its surface."""
    x, y, z = (lane - 0.5 for lane in lanes(Expr.of(bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector)))
    around = {"X": combine_xyz(0.0, -z, y), "Y": combine_xyz(-z, 0.0, x), "Z": combine_xyz(-y, x, 0.0)}[axis]
    turned, normal = shading_vector(around, vector_type="NORMAL", to="WORLD"), geometry_normal()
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
    bpy.types.ShaderNodeClamp: Composite(lambda given, _: _bounded(given["Value"], math("MINIMUM", given["Min"], given["Max"]), math("MAXIMUM", given["Min"], given["Max"]))),
    bpy.types.ShaderNodeMapRange: Composite(_ranged),
    bpy.types.ShaderNodeMix: Composite(_blended),
    bpy.types.ShaderNodeHueSaturation: Composite(_shifted),
    bpy.types.ShaderNodeBrightContrast: Composite(_brightened),
    bpy.types.ShaderNodeInvert: Composite(lambda given, _: _blend(given["Fac"], given["Color"], vector_math("SUBTRACT", 1.0, given["Color"]), bpy.types.NodeSocketColor)),
    bpy.types.ShaderNodeValToRGB: Composite(_ramped),
    bpy.types.ShaderNodeFloatCurve: Composite(_drawn),
    bpy.types.ShaderNodeRGBCurve: Composite(_drawn),
    bpy.types.ShaderNodeVectorCurve: Composite(_drawn),
    bpy.types.ShaderNodeMapping: Composite(_mapped),
    bpy.types.ShaderNodeVectorRotate: Composite(_rotated),
    bpy.types.ShaderNodeNormalMap: Composite(_tilted),
    bpy.types.ShaderNodeTangent: Composite(lambda _, expr: _circled(str(expr.members["axis"])) if expr.members["direction_type"] == "RADIAL" else None),
    bpy.types.ShaderNodeNewGeometry: Composite(lambda _, expr: _circled("Z") if expr.socket == "Tangent" else None),
    bpy.types.ShaderNodeTexNoise: Composite(_clouded, frozenset(("Detail", "Distortion"))),
    bpy.types.ShaderNodeTexWave: Composite(_waved, frozenset(("Detail", "Distortion"))),
    bpy.types.ShaderNodeTexMagic: Composite(_swirled, frozenset(("Distortion",))),
    bpy.types.ShaderNodeTexGradient: Composite(_graded),
    bpy.types.ShaderNodeTexChecker: Composite(_checked),
    bpy.types.ShaderNodeFresnel: Composite(lambda given, _: _reflected(_facing(given.get("Normal")), arithmetic("MAXIMUM", given["IOR"], 1e-5))),
    bpy.types.ShaderNodeLayerWeight: Composite(_weighed, frozenset(("Blend",))),
})

CONTENTS: Final[Mapping[type[bpy.types.Node], type[ColorRamp | CurvePoints]]] = MappingProxyType({
    bpy.types.ShaderNodeValToRGB: ColorRamp,
    **dict.fromkeys((bpy.types.ShaderNodeFloatCurve, bpy.types.ShaderNodeRGBCurve, bpy.types.ShaderNodeVectorCurve), CurvePoints),
})
"""Ramp or curves a composite is written out from."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
