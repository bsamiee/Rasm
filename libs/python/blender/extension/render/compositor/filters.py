"""Compositor filters, GPU FFT PSF convolution, separable Blender 5.4 Repeat Zone block means, and emitted light spectra."""

from collections.abc import Iterator, Mapping
from functools import reduce
from itertools import starmap
from typing import Annotated, Final, get_args, Literal

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color import colorimetry
from rasm.imaging.color.processors import rgb, Stops
from rasm.records import accumulated, Case, Outcome

from ...data.lifecycle.identity import Identity, Key
from ...data.rna.descriptors import Value
from ...nodes.expressions import float_to_int, integer_math, sampled, W
from ...nodes.graph import Component, Expr, Generated, math, menus, mixed, Ramp, repeat_zone, rgba, Scalar, switched, Term, vector, where, xyz
from ...nodes.interface import decoded, Interface, InterfacePanel, item_key, MenuItem, MenuItems, Socket, StockInput
from .effects import chosen, GraphInputs, path_key, Step
from .geometry import cased, dimensions, FrameSpace, luminance, PixelGrid, uv_mapped

# --- [TYPES] ----------------------------------------------------------------------------

type Spectrum = Tint | Incandescence | Gradient
type ColorField = Annotated[tuple[float, float, float, float], bpy.types.NodeSocketColor]
type TemperatureField = Annotated[float, StockInput(node=bpy.types.ShaderNodeBlackbody, input="Temperature")]

# --- [CONSTANTS] ------------------------------------------------------------------------

SPECTRUM: Final[Key] = "spectrum"

# --- [MODELS] ---------------------------------------------------------------------------


class Tint(Case, frozen=True, kw_only=True):
    """Color graded from start to end by field tone."""

    start: Annotated[ColorField, msgspec.Meta(description="Scene-linear color at tone 0")] = (1.0, 1.0, 1.0, 1.0)
    end: Annotated[ColorField, msgspec.Meta(description="Scene-linear color at tone 1")] = (1.0, 1.0, 1.0, 1.0)


class Incandescence(Case, frozen=True, kw_only=True):
    """Unit-luminance blackbody color graded from cool to hot temperature by field tone."""

    cool: Annotated[TemperatureField, msgspec.Meta(description="Temperature at tone 0")] = 1000.0
    hot: Annotated[TemperatureField, msgspec.Meta(description="Temperature at tone 1")] = 2000.0


class Gradient(Case, frozen=True, kw_only=True):
    """Color read from a color ramp at field tone."""

    ramp: Ramp = Ramp()


class Emission(msgspec.Struct, frozen=True, kw_only=True):
    """Light a generator adds over its coverage, colored by tone, its luminance at full density in stops."""

    spectrum: Spectrum = Incandescence()
    intensity: Annotated[Stops, msgspec.Meta(description="Luminance at full density in stops")] = 2.0


# --- [INTERFACES] -----------------------------------------------------------------------

SPECTRUM_KINDS: Final = get_args(Spectrum.__value__)
COLOR_MENU: Final = Socket(key="color", kind=bpy.types.NodeSocketMenu, description="Spectrum coloring each tone", items=MenuItems.of(Spectrum).items)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STATISTICS]


def ranked(source: Expr, offsets: tuple[tuple[float, float], ...], rank: int) -> tuple[Expr, Expr]:
    """Orders a single-channel source over pixel offsets through a Batcher merge network, taps outside the data window ordered first."""
    grid = PixelGrid.of(source)
    count = len(offsets)
    stages = (
        ((i + j, i + j + k) for j in range(k % p, count - k, 2 * k) for i in range(min(k, count - j - k)) if (i + j) // (2 * p) == (i + j + k) // (2 * p))
        for p in (1 << exponent for exponent in range((count - 1).bit_length()))
        for k in (p >> shift for shift in range(p.bit_length()))
    )

    def tap(dx: float, dy: float) -> tuple[Expr, Expr]:
        uv = grid.at((dx, dy, 0.0), grid.inverse)
        return uv_mapped(source, uv, interpolation="Nearest", socket_type=bpy.types.NodeSocketFloat), (uv["X"] > 0.0) * (uv["X"] < 1.0) * ((uv["Y"] > 0.0) * (uv["Y"] < 1.0))

    def compared(low: int, high: int, left: tuple[Expr, Expr], right: tuple[Expr, Expr]) -> tuple[tuple[int, tuple[Expr, Expr]], tuple[int, tuple[Expr, Expr]]]:
        value, valid = left
        peer, peer_valid = right
        choose = (valid > peer_valid) + math("COMPARE", valid, peer_valid, 0.0) * (value > peer)
        return (low, (where(choose, peer, value), math("MINIMUM", valid, peer_valid))), (high, (where(choose, value, peer), math("MAXIMUM", valid, peer_valid)))

    def staged(wires: tuple[tuple[Expr, Expr], ...], pairs: Iterator[tuple[int, int]]) -> tuple[tuple[Expr, Expr], ...]:
        updates = dict(row for low, high in pairs for row in compared(low, high, wires[low], wires[high]))
        return tuple(starmap(updates.get, enumerate(wires)))

    taps = tuple(starmap(tap, offsets))
    return reduce(staged, stages, taps)[count - rank][0], sum((valid for _, valid in taps[1:]), taps[0][1])


def bilateral(value: Expr, guide: Expr, coverage: Expr, frame: FrameSpace, fallback: Scalar, *, bounds: tuple[float, float], pairs: int, radius: float) -> Expr:
    """Smooths a value within guide slices through a coverage-weighted bilateral grid, cells holding no coverage reading the fallback."""
    low, high = bounds
    position = math("MULTIPLY_ADD", guide, 1.0 / (high - low), low / (low - high), clamp=True)
    weights = tuple(math("SUBTRACT", 1.0, abs(math("MULTIPLY_ADD", position, float(2 * pairs - 1), float(-index))), clamp=True) for index in range(2 * pairs))
    weighted = coverage * value
    sides: tuple[tuple[Component, Component], ...] = (("Red", "Green"), ("Blue", "Alpha"))

    def blurred_pair(lower: int, upper: int) -> Expr:
        red, green, blue, alpha = weighted * weights[lower], coverage * weights[lower], weighted * weights[upper], coverage * weights[upper]
        return Expr(
            kind=bpy.types.CompositorNodeBlur,
            inputs=(("Image", rgba(red, green, blue, alpha)), ("Size", frame.pixel_size((radius, radius, 0.0)))),
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )

    cells = tuple(
        (weights[index], grid[moment], grid[mass]) for lower in range(0, 2 * pairs, 2) for grid in (blurred_pair(lower, lower + 1),) for index, (moment, mass) in zip((lower, lower + 1), sides)
    )
    first, *rest = cells
    numerator, denominator = (reduce(lambda total, cell: math("MULTIPLY_ADD", cell[0], cell[side], total), rest, math("MULTIPLY", first[0], first[side])) for side in (1, 2))
    return where(denominator > 0.0, numerator / denominator, fallback)


# --- [SAMPLING]


def tiled(tile: Expr, position: Expr, density: Scalar, correlation: NDArray[numpy.float64]) -> Expr:
    """Samples a wrapped tile of standard normal scores, each channel divided by the deviation bilinear interpolation leaves at its sub-texel phase."""
    step = 1.0 / 256.0
    sides = dimensions(tile)
    scale = xyz(sides["X"], sides["Y"], 1.0)
    texel = vector("SNAP", vector("MULTIPLY_ADD", vector("SCALE", position, density), (1.0, 1.0, 0.0), (0.5 * step, 0.5 * step, 0.0)), (step, step, step))
    sample = uv_mapped(tile, vector("ADD", texel / scale, (0.0, 0.0, 1.0)), extension=("Repeat", "Repeat"))
    phase = vector("FRACTION", texel - (0.5, 0.5, 0.5))
    spread = phase * ((1.0, 1.0, 1.0) - phase)
    across, up = spread["X"], spread["Y"]

    def restored(channel: Component, width: float, height: float, diagonal: float, antidiagonal: float) -> Expr:
        variance = math(
            "MULTIPLY_ADD",
            up,
            math("MULTIPLY_ADD", across, 4.0 - 4.0 * width - 4.0 * height + 2.0 * (diagonal + antidiagonal), -2.0 * (1.0 - height)),
            math("MULTIPLY_ADD", across, -2.0 * (1.0 - width), 1.0),
        )
        return sample[channel] / math("SQRT", variance)

    red, green, blue, alpha = map(restored, ("Red", "Green", "Blue", "Alpha"), *map(tuple, numpy.asarray(correlation, dtype=numpy.float64).tolist()))
    return rgba(red, green, blue, alpha)


# --- [CONVOLUTION]


def blurred(image: Term, size: Term, *, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
    """Blurs an image through the exact Gaussian over a pixel size per axis, its result read in `socket_type`."""
    return Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", image), ("Size", size), ("Type", "Gaussian")), socket="Image", socket_type=socket_type)


def filtered(image: Term, kind: str) -> Expr:
    """Filters an image through the Filter node's kernel of `kind`, a `Type` menu item (`Laplace`, `Sobel`, `Soften`)."""
    return Expr(kind=bpy.types.CompositorNodeFilter, inputs=(("Image", image), ("Type", kind)), socket="Image", socket_type=bpy.types.NodeSocketColor)


def convolve_psf(image: Term, kernel_image: Term, /, *, color: bool = True, normalize: bool = False) -> Expr:
    """Convolves `image` with a point-spread function image on Blender 5.4's GPU FFT `CompositorNodeConvolve`."""
    kernel_type, kernel_socket = ("Color", "Color Kernel") if color else ("Float", "Float Kernel")
    return Expr(
        kind=bpy.types.CompositorNodeConvolve,
        inputs=(("Image", image), ("Kernel Data Type", kernel_type), (kernel_socket, kernel_image), ("Normalize Kernel", normalize)),
        socket="Image",
        socket_type=bpy.types.NodeSocketColor,
    )


def convolved(source: Term, kernel: Generated) -> Expr:
    """Convolves a source by a generated color kernel, unnormalized."""
    image = Expr(kind=bpy.types.CompositorNodeImage, content=Some(kernel), socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(kernel.ownership.key)
    return convolve_psf(source, image, color=True, normalize=False)


def rgba_add(a: Expr, b: Expr) -> Expr:
    """Adds two RGBA images component-wise across Red, Green, Blue, and Alpha."""
    return rgba(a["Red"] + b["Red"], a["Green"] + b["Green"], a["Blue"] + b["Blue"], a["Alpha"] + b["Alpha"])


def rgba_scale(color: Expr, factor: Scalar) -> Expr:
    """Scales all four RGBA channels by a scalar factor."""
    return rgba(color["Red"] * factor, color["Green"] * factor, color["Blue"] * factor, color["Alpha"] * factor)


def block_mean(frame: FrameSpace, source: Scalar, length: Scalar) -> Expr:
    """Averages occupied displayed-square bins via two separable 1D binary-lifting pyramid Repeat Zones (0 `CompositorNodeConvolve` passes, exact float32 HDR arithmetic on CPU and GPU)."""
    sides = dimensions(source)
    span = switched(math("GREATER_THAN", length, 0.0), (1.0, 1.0, 0.0), frame.pixel_size(length))
    origin = vector("MULTIPLY", sides, frame.margin)
    grid = PixelGrid.of(source)
    center = vector("DIVIDE", grid.base, grid.inverse)
    pixel = vector("FLOOR", center)
    cell = vector("FLOOR", vector("DIVIDE", vector("SUBTRACT", center, origin), span))
    lower = vector("MAXIMUM", vector("CEIL", vector("MULTIPLY_ADD", cell, span, origin) - (0.5, 0.5, 0.0)), (0.0, 0.0, 0.0))
    upper = vector("MINIMUM", vector("CEIL", vector("MULTIPLY_ADD", vector("ADD", cell, (1.0, 1.0, 0.0)), span, origin) - (0.5, 0.5, 0.0)), sides)
    count = vector("MAXIMUM", upper - lower, (1.0, 1.0, 0.0))

    def pass_1d(image: Term, axis: Literal["X", "Y"]) -> Expr:
        max_count = math("MAXIMUM", math("MINIMUM", math("CEIL", span[axis]), sides[axis]), 1.0)
        iterations = integer_math("ADD", float_to_int(math("LOGARITHM", max_count + 1.5, 2.0), rounding_mode="FLOOR"), 1)

        def step_body(_iteration: Expr, state: Mapping[str, Expr]) -> Mapping[str, Term]:
            block, accum, cursor, remaining, step = state["Block"], state["Accum"], state["Cursor"], state["Remaining"], state["Step"]
            next_remaining = math("FLOOR", remaining * 0.5)
            take = (remaining - next_remaining * 2.0) > 0.5
            sample_uv = xyz((cursor + 0.5) / sides["X"], (pixel["Y"] + 0.5) / sides["Y"], 1.0) if axis == "X" else xyz((pixel["X"] + 0.5) / sides["X"], (cursor + 0.5) / sides["Y"], 1.0)
            neighbor_uv = (
                xyz((pixel["X"] + step + 0.5) / sides["X"], (pixel["Y"] + 0.5) / sides["Y"], 1.0) if axis == "X" else xyz((pixel["X"] + 0.5) / sides["X"], (pixel["Y"] + step + 0.5) / sides["Y"], 1.0)
            )
            sampled_block = uv_mapped(block, sample_uv, interpolation="Nearest", extension=("Clip", "Clip"))
            neighbor_block = uv_mapped(block, neighbor_uv, interpolation="Nearest", extension=("Clip", "Clip"))
            return {
                "Block": rgba_add(block, neighbor_block),
                "Accum": where(take, rgba_add(accum, sampled_block), accum),
                "Cursor": cursor + take * step,
                "Remaining": next_remaining,
                "Step": step * 2.0,
            }

        finished = repeat_zone(
            iterations,
            (
                ("Block", bpy.types.NodeSocketColor, image),
                ("Accum", bpy.types.NodeSocketColor, (0.0, 0.0, 0.0, 0.0)),
                ("Cursor", bpy.types.NodeSocketFloat, lower[axis]),
                ("Remaining", bpy.types.NodeSocketFloat, count[axis]),
                ("Step", bpy.types.NodeSocketFloat, 1.0),
            ),
            step_body,
        )
        return rgba_scale(finished["Accum"], math("DIVIDE", 1.0, count[axis]))

    averaged = pass_1d(pass_1d(source, "X"), "Y")
    return switched(math("GREATER_THAN", length, 0.0), source, averaged)


# --- [EMISSION]


def spectra(key: Key, chosen_spectrum: Spectrum, description: str, toggle: Option[bool] = NOTHING) -> InterfacePanel:
    """Spectrum panel at `key`: color menu defaulting to the chosen case, then tint and blackbody panels, the ramp held by the record."""
    cases = tuple(InterfacePanel.of(item_key(type(case)), case, name=MenuItem.of(type(case)).name) for case in cased(SPECTRUM_KINDS, chosen_spectrum) if not isinstance(case, Gradient))
    color_menu = msgspec.structs.replace(COLOR_MENU, default_value=MenuItem.of(type(chosen_spectrum)).name)
    return InterfacePanel.of(key, Interface(inputs=(color_menu,), panels=cases), description=description, toggle=toggle)


def emission(key: Key, light: Emission, description: str, toggle: Option[bool] = NOTHING) -> InterfacePanel:
    """Emission panel at `key`: luminance in stops, then the spectrum panel defaulting to the light's case."""
    own = InterfacePanel.of(key, light, description=description, toggle=toggle)
    return msgspec.structs.replace(own, panels=InterfacePanel.of(key, Interface(panels=(spectra(SPECTRUM, light.spectrum, "Color emitted at each tone"),))).panels)


def emitted(shell: GraphInputs, panel: InterfacePanel, light: Emission, tones: tuple[Scalar, *tuple[Scalar, ...]]) -> Outcome[tuple[Expr, ...]]:
    """Returns scene-linear emitted light at each tone through the color menu of an emission panel."""

    def read(*path: object) -> Expr:
        return shell.input(panel.socket(*path))

    ramp = light.spectrum.ramp if isinstance(light.spectrum, Gradient) else Gradient().ramp
    brightness = math("POWER", 2.0, read(Emission.intensity))

    def toned(index: int, tone: Scalar) -> Outcome[tuple[Expr, Expr, Expr]]:
        body = Expr(
            kind=bpy.types.ShaderNodeBlackbody,
            inputs=(("Temperature", mixed(tone, read(SPECTRUM, Incandescence, Incandescence.cool), read(SPECTRUM, Incandescence, Incandescence.hot))),),
            socket="Color",
            socket_type=bpy.types.NodeSocketColor,
        )
        gradient = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", tone),), content=Some(ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)
        named = item_key(panel.key, SPECTRUM, Gradient, Gradient.ramp) if index == 0 else item_key(panel.key, index, Gradient.ramp)
        tint = mixed(tone, read(SPECTRUM, Tint, Tint.start), read(SPECTRUM, Tint, Tint.end))
        return luminance(shell.config, body).map(lambda level: (tint, vector("DIVIDE", body, level), gradient.keyed(named)))

    def lit(cases: tuple[tuple[Expr, Expr, Expr], ...]) -> tuple[Expr, ...]:
        columns = {MenuItem.of(kind): tuple(case[position] for case in cases) for position, kind in enumerate(SPECTRUM_KINDS)}
        return tuple(vector("SCALE", color, brightness) for color in menus(shell.input(panel, SPECTRUM, COLOR_MENU), columns))

    return accumulated(starmap(toned, enumerate(tones))).map(lit)


def colored(values: Mapping[Key, Value], current: Spectrum, /, *path: Step) -> Outcome[Spectrum]:
    """Returns the selected spectrum under a panel path, retaining its current ramp."""
    return (
        chosen(values, SPECTRUM_KINDS, *path, COLOR_MENU)
        .map(lambda kind: current if isinstance(current, kind) else kind())
        .bind(lambda case: decoded(case, values, item_key(path_key(*path), type(case))))
    )


def spectrum(identity: Identity, request: Spectrum, tones: NDArray[numpy.float64], config: PyOpenColorIO.Config) -> Outcome[NDArray[numpy.float64]]:
    """Evaluates scene-linear RGB of linear tints, host ramps, or unit-luminance blackbodies integrated against the observer at each tone."""
    match request:
        case Tint(start=start, end=end):
            return Ok((1.0 - tones[:, None]) * numpy.asarray(start[:3]) + tones[:, None] * numpy.asarray(end[:3]))
        case Gradient(ramp=ramp):
            gradient = Expr(kind=bpy.types.ShaderNodeValToRGB, inputs=(("Fac", W),), content=Some(ramp), socket="Color", socket_type=bpy.types.NodeSocketColor)
            return sampled(identity, {"w": tones}, gradient).map(lambda values: values[0][:, :3].astype(numpy.float64))
        case Incandescence(cool=cool, hot=hot):
            return rgb(config, PyOpenColorIO.ROLE_SCENE_LINEAR, colorimetry.blackbody((1.0 - tones) * cool + tones * hot))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "SPECTRUM",
    "Emission",
    "Gradient",
    "Incandescence",
    "Spectrum",
    "Tint",
    "bilateral",
    "block_mean",
    "blurred",
    "colored",
    "convolve_psf",
    "convolved",
    "emission",
    "emitted",
    "filtered",
    "ranked",
    "spectra",
    "spectrum",
    "tiled",
]
