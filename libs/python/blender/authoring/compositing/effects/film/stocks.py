"""Scene light exposed on a negative, printed and projected."""

from collections.abc import Mapping
from math import log2, tau
from types import MappingProxyType
from typing import Annotated, Final, override, Self

import bpy
from expression import Ok
import msgspec
import numpy

from rasm.compositing.color.transforms import extreme
from rasm.compositing.color.working_space import Unmanaged
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix
from rasm.compositing.effects.graphs import GraphInputs
from rasm.nodes.expressions.values import clamp, combine_matrix, combine_xyz, Expr, Input, invert_matrix, math, mix, positive, transform_direction, vector_math, XYZ
from rasm.nodes.groups.definitions import node_group
from rasm.rasters.color.film import Film
from rasm.rasters.color.processors import REC709_SCENE
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Unit

# --- [VALUES] ---------------------------------------------------------------------------

POINTS_PER_STOP: Final = 12.0
BASE: Final = Film()

STOCKS: Final[Mapping[str, Film]] = MappingProxyType({
    "Film": BASE,
    "Film Nostalgia": msgspec.structs.replace(
        BASE,
        pre_exposure=5.563035,
        gains=(1.1, BASE.gains[1], 1.2),
        span=23.0 - BASE.low,
        negative=msgspec.structs.replace(BASE.negative, exposure=5.8),
        backlight=(0.99, 1.1, 1.035989),
        positive=msgspec.structs.replace(BASE.positive, density=40.0),
        black_point=-0.005,
        saturation=1.1,
    ),
    "Film Silver": msgspec.structs.replace(
        BASE,
        pre_exposure=3.9,
        pre_filter=(0.95, 0.975, 1.0),
        gains=(BASE.gains[0], BASE.gains[1], 1.06),
        negative=msgspec.structs.replace(BASE.negative, exposure=4.7, density=7.0),
        backlight=(0.9992, 0.99, 1.0),
        positive=msgspec.structs.replace(BASE.positive, exposure=4.7, density=30.0),
        black_point=0.0005,
        post_filter=(1.0, 1.0, 0.96),
        saturation=1.0,
    ),
})

# --- [TYPES] ----------------------------------------------------------------------------

type Filter = Annotated[tuple[Unit, Unit, Unit], Unmanaged, msgspec.Meta(extra={"color": True})]
type Triple[T = float] = tuple[T, T, T]


class Negative(msgspec.Struct, frozen=True, kw_only=True):
    """Camera negative the scene exposes."""

    exposure: Annotated[Input[float], msgspec.Meta(ge=-16.0, le=16.0, description="Stops over or under the stock's normal exposure", extra={"usual": (-3.0, 3.0)})] = 0.0
    density: Annotated[Input[float], msgspec.Meta(ge=0.01, le=64.0, description="Densest the negative gets, in stops, more for more contrast", extra={"usual": (3.0, 8.0)})] = BASE.negative.density
    filter: Annotated[Input[Filter], msgspec.Meta(description="Filter in front of the lens")] = BASE.pre_filter
    speed: Annotated[Input[float], msgspec.Meta(ge=-32.0, le=32.0, description="Stops of light the stock gathers at normal exposure")] = BASE.pre_exposure + BASE.negative.exposure


class Printer(msgspec.Struct, frozen=True, kw_only=True):
    """Light of the printer shining through the negative."""

    lights: Annotated[
        Input[Triple[Annotated[float, msgspec.Meta(ge=-50.0, le=50.0)]]],
        msgspec.Meta(description="Red, green and blue printer points, 12 to a stop, more for more of that color", extra={"usual": (-12.0, 12.0)}),
    ] = (0.0, 0.0, 0.0)


class Print(msgspec.Struct, frozen=True, kw_only=True):
    """Print film the negative is printed onto, seen by projector light."""

    density: Annotated[Input[float], msgspec.Meta(ge=0.01, le=100.0, description="Densest the print gets, in stops, more for deeper blacks", extra={"usual": (15.0, 45.0)})] = BASE.positive.density
    black: Annotated[Input[float], msgspec.Meta(ge=-0.1, le=0.5, description="Light left in the deepest black, lower to crush it", extra={"usual": (-0.02, 0.05)})] = 0.0
    filter: Annotated[Input[Filter], msgspec.Meta(description="Tint of the projector lamp")] = BASE.post_filter
    saturation: Annotated[Input[float], msgspec.Meta(ge=0.0, le=4.0, description="Color of the midtones", extra={"usual": (0.5, 1.5)})] = BASE.saturation
    speed: Annotated[Input[float], msgspec.Meta(ge=-32.0, le=32.0, description="Stops of light the print film gathers")] = BASE.positive.exposure


class Dyes(msgspec.Struct, frozen=True, kw_only=True):
    """Layers sensitive to red, green and blue, and how far their dyes overlap."""

    purity: Annotated[
        Input[Triple[Annotated[float, msgspec.Meta(ge=1.0, le=8.0)]]], msgspec.Meta(description="Separation of the red, green and blue layers, 1 without overlap", extra={"usual": (1.0, 1.5)})
    ] = BASE.scales
    hue: Annotated[Input[Triple[Annotated[float, msgspec.Meta(ge=-tau / 12.0, le=tau / 12.0)]]], msgspec.Meta(description="Hue turn of the red, green and blue layers", extra={"unit": "rad"})] = (
        BASE.rotations
    )
    gain: Annotated[
        Input[Triple[Annotated[float, msgspec.Meta(ge=0.01, le=16.0)]]], msgspec.Meta(description="Speed of the red, green and blue layers against each other", extra={"usual": (0.8, 1.25)})
    ] = BASE.gains
    weights: Annotated[Input[Triple[Annotated[float, msgspec.Meta(ge=0.001, le=1.0)]]], msgspec.Meta(description="Share of the red, green and blue layers in brightness")] = BASE.weights


class Characteristic(msgspec.Struct, frozen=True, kw_only=True):
    """Density both films form over exposure, straight between a toe and a shoulder."""

    low: Annotated[Input[float], msgspec.Meta(ge=-32.0, le=0.0, description="Darkest exposure that leaves a density, in stops")] = BASE.low
    span: Annotated[Input[float], msgspec.Meta(ge=1.0, le=64.0, description="Stops from there to full density")] = BASE.span
    toe_x: Annotated[Input[float], msgspec.Meta(ge=0.01, le=0.99, description="Exposure where the toe ends")] = BASE.toe_x
    toe_y: Annotated[Input[float], msgspec.Meta(ge=0.01, le=0.99, description="Density where the toe ends")] = BASE.toe_y
    across: Annotated[Input[float], msgspec.Meta(ge=0.01, le=0.99, description="Exposure the straight line crosses, of what is left")] = BASE.across
    up: Annotated[Input[float], msgspec.Meta(ge=0.01, le=0.99, description="Density the straight line gains, of what is left")] = BASE.up

    def __call__(self, light: Expr, speed: Input, /) -> Expr:
        """Density share each layer forms under straight light."""
        exposed = vector_math("SCALE", light, math("POWER", 2.0, speed)) + math("POWER", 2.0, self.low)
        stops = combine_xyz(*(math("LOGARITHM", exposed[axis], 2.0) for axis in XYZ))
        position = clamp((stops - self.low) / self.span)
        relative = positive(position - self.toe_x) / (1.0 - self.toe_x)
        rise = math("DIVIDE", self.up, self.across)
        bent = math("MULTIPLY", rise, (1.0 - self.toe_y) * self.toe_x / (self.toe_y * (1.0 - self.toe_x)))
        rounded = math("MULTIPLY", rise, (1.0 - self.across) / (1.0 - self.up))
        toe = vector_math("POWER", vector_math("MINIMUM", position, self.toe_x) / self.toe_x, bent) * self.toe_y
        line = vector_math("MINIMUM", relative, self.across) * rise
        shoulder = (1.0 - vector_math("POWER", vector_math("MINIMUM", (1.0 - relative) / (1.0 - self.across), 1.0), rounded)) * (1.0 - self.up)
        return toe + (line + shoulder) * (1.0 - self.toe_y)


class FilmStock(CompositorRecord, frozen=True, kw_only=True):
    """Exposes the scene on a negative, prints it and projects the print."""

    negative: Negative = Negative()
    printer: Printer = Printer()
    print: Print = Print()
    dyes: Dyes = Dyes()
    characteristic: Characteristic = Characteristic()

    @classmethod
    def of(cls, stock: Film, /) -> Outcome[Self]:
        """Returns the controls that develop as a stock does.

        A black point the stock states becomes the light left in unexposed print. The layers pass
        that light unevenly, so it is read against the same print with its black out of reach.

        Returns:
            Controls, or the fault of a stock whose layers cannot be told apart.
        """
        red, green, blue = (-POINTS_PER_STOP * log2(light) for light in stock.backlight)

        def unexposed(black_point: float | None) -> Outcome[float]:
            plain = msgspec.structs.replace(stock, post_filter=(1.0, 1.0, 1.0), saturation=1.0, black_point=black_point)
            return plain.developed(numpy.zeros((1, 3), dtype=numpy.float32)).map(lambda light: float(light.min()))

        def controlled(light: float, whole: float) -> Self:
            black = light / whole * (1.0 - (stock.black_point or 0.0))
            return cls(
                negative=Negative(density=stock.negative.density, filter=stock.pre_filter, speed=stock.pre_exposure + stock.negative.exposure),
                printer=Printer(lights=(red, green, blue)),
                print=Print(density=stock.positive.density, black=black, filter=stock.post_filter, saturation=stock.saturation, speed=stock.positive.exposure),
                dyes=Dyes(purity=stock.scales, hue=stock.rotations, gain=stock.gains, weights=stock.weights),
                characteristic=Characteristic(low=stock.low, span=stock.span, toe_x=stock.toe_x, toe_y=stock.toe_y, across=stock.across, up=stock.up),
            )

        return combined(unexposed(stock.black_point), unexposed(-1e6)).map(controlled)

    @property
    @override
    def operation_space(self) -> str:
        return REC709_SCENE

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Develops straight linear Rec.709 scene light as `Film.developed` computes it."""
        return Ok(developed(inputs.color, self))


# --- [OPERATIONS] -----------------------------------------------------------------------


def layers(dyes: Dyes) -> Expr:
    """Matrix from RGB to the light each layer takes in."""
    sectors = (vector_math("MODULO", vector_math("MULTIPLY_ADD", dyes.hue, (6.0 / tau,) * 3, (5.0 - 2.0 * column, 7.0 - 2.0 * column, 9.0 - 2.0 * column)), (6.0, 6.0, 6.0)) for column in range(3))
    red, green, blue = (1.0 - clamp(vector_math("MINIMUM", sector, 4.0 - sector)) / dyes.purity for sector in sectors)
    total = red + green + blue
    normalized = (channel / total for channel in (red, green, blue))
    return combine_matrix({(row, column): held[axis] for column, held in enumerate(normalized, 1) for row, axis in enumerate(XYZ, 1)})


@node_group(bpy.types.CompositorNodeTree)
def developed(color: Annotated[Expr, bpy.types.NodeSocketVector], stock: FilmStock = FilmStock()) -> Expr:
    """Exposes a negative, prints it, and projects the print."""
    negative, printer, print_, dyes, curve = stock.negative, stock.printer, stock.print, stock.dyes, stock.characteristic
    sensitivity = layers(dyes)
    weights = vector_math("SCALE", dyes.weights, 1.0 / vector_math("DOT_PRODUCT", dyes.weights, (1.0, 1.0, 1.0)))

    def taken(light: Input) -> Expr:
        return transform_direction(light, sensitivity) * dyes.gain

    def transmitted(density: Expr | float, peak: Input[float]) -> Expr:
        return vector_math("POWER", (2.0, 2.0, 2.0), vector_math("SCALE", (1.0, 1.0, 1.0), math("MULTIPLY", peak, -1.0)) * density)

    lamp = taken(vector_math("POWER", (2.0, 2.0, 2.0), vector_math("SCALE", printer.lights, -1.0 / POINTS_PER_STOP)))
    white = curve(lamp * transmitted(1.0, negative.density), print_.speed)
    exposed = curve(taken(vector_math("MULTIPLY", positive(color), negative.filter)), math("ADD", negative.speed, negative.exposure))
    projected = transmitted(curve(lamp * transmitted(exposed, negative.density), print_.speed) - white, print_.density)
    darkest = vector_math("DOT_PRODUCT", transmitted(curve(lamp, print_.speed) - white, print_.density), weights)
    level = vector_math("DOT_PRODUCT", projected, weights)
    floor = darkest - print_.black
    luminance = clamp((level - floor) / (1.0 - floor))
    dyed = transform_direction(vector_math("SCALE", projected / dyes.gain, luminance / level), invert_matrix(sensitivity))
    formed = vector_math("MINIMUM", positive(dyed) * print_.filter, (1.0, 1.0, 1.0))
    peak = extreme("MAXIMUM", formed)
    chroma = peak - formed
    saturated = peak - vector_math("MINIMUM", chroma * print_.saturation, chroma * (peak / extreme("MAXIMUM", chroma)))
    midtone = positive(1.0 - abs(vector_math("DOT_PRODUCT", formed, weights) - 0.5) / 0.45)
    return mix(midtone, formed, saturated)


# --- [COMPOSITION] ----------------------------------------------------------------------

film_stock: Final = CompositorEffect(
    FilmStock, mix=Mix.STRAIGHT, pointwise=True, synonyms=("film", "flim", "print", "negative", "printer lights", "push", "pull", "nostalgia", "silver", "analog", "stock", "tonemap")
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STOCKS", "Characteristic", "Dyes", "FilmStock", "Negative", "Print", "Printer", "film_stock"]
