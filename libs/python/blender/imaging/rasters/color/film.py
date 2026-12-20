"""Negative and print-stock development into a display-linear film formation with OCIO `GroupTransform` and `Lut3DTransform` export."""

from functools import partial
import math
import sys
from typing import Annotated, ClassVar

from expression import Error
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.special import exprel

from rasm.rasters.color.lattices import Lattice, Logarithmic
from rasm.rasters.color.processors import bracketed, REC709_SCENE, WorkingSpace
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import AtLeastOne, Finite, NonNegative, Positive, Unit

# --- [TYPES] ----------------------------------------------------------------------------

type Share = Annotated[float, msgspec.Meta(ge=sys.float_info.min, lt=1.0)]
type Rotation = Annotated[float, msgspec.Meta(gt=-math.pi / 6.0, lt=math.pi / 6.0)]

# --- [MODELS] ---------------------------------------------------------------------------


class FilmStock(msgspec.Struct, frozen=True, kw_only=True):
    """Photographic stock's exposure and maximum density in stops."""

    exposure: Finite = 6.0
    density: Positive = 5.0


class Film(msgspec.Struct, frozen=True, kw_only=True):
    """Editable negative and print stocks sampled into an OCIO formation.

    Each primary's sensitivity is a reciprocal saturation scale, hue rotation, and photographic gain, and both stocks share one characteristic: a logarithmic
    exposure window from `low` over `span` stops with a tangent-continuous toe at (`toe_x`, `toe_y`) and a shoulder `across` and `up` the rest of the window.
    """

    # --- [STATE]

    space: ClassVar[WorkingSpace] = WorkingSpace(name="Linear Rec.709 (sRGB)", interop_id=REC709_SCENE)
    pre_exposure: Finite = 4.3
    pre_filter: tuple[Unit, Unit, Unit] = (1.0, 1.0, 1.0)
    scales: tuple[AtLeastOne, AtLeastOne, AtLeastOne] = (1.05, 1.12, 1.045)
    rotations: tuple[Rotation, Rotation, Rotation] = (math.radians(0.5), math.radians(2.0), math.radians(0.1))
    gains: tuple[Positive, Positive, Positive] = (1.0, 1.0, 1.0)
    low: Finite = -10.0
    span: Positive = 22.0 - low
    toe_x: Share = 0.44
    toe_y: Share = 0.28
    across: Share = (0.591 - toe_x) / (1.0 - toe_x)
    up: Share = (0.779 - toe_y) / (1.0 - toe_y)
    negative: FilmStock = FilmStock()
    backlight: tuple[Positive, Positive, Positive] = (1.0, 1.0, 1.0)
    positive: FilmStock = FilmStock(density=27.5)
    black_point: Annotated[float, msgspec.Meta(ge=-sys.float_info.max, lt=1.0)] | None = None
    post_filter: tuple[Unit, Unit, Unit] = (1.0, 1.0, 1.0)
    saturation: NonNegative = 1.02
    weights: tuple[Positive, Positive, Positive] = (0.3, 0.5, 0.2)
    lattice: Lattice = Lattice(size=80, shaper=Logarithmic())

    # --- [DEVELOPMENT]

    def developed(self, values: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
        """Develops scene-linear Rec.709 RGB into display-linear Rec.709 RGB."""

        def logged(value: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            return numpy.log2(value, out=numpy.full_like(value, -numpy.inf), where=value > 0.0)

        sectors = (numpy.array([5.0, 3.0, 1.0]) + 6.0 * (numpy.arange(3)[:, None] / 3.0 + numpy.array(self.rotations)[:, None] / math.tau)) % 6.0
        primaries = 1.0 - numpy.clip(numpy.minimum(sectors, 4.0 - sectors), 0.0, 1.0) / numpy.array(self.scales)[:, None]
        matrix = primaries / primaries.sum(axis=1, keepdims=True)
        log_matrix = logged(matrix)
        weight_stops = numpy.log2(self.weights)
        log_weights = weight_stops - numpy.logaddexp2.reduce(weight_stops)
        weights = numpy.exp2(log_weights)
        log_gains = numpy.log2(self.gains)
        pre = numpy.array(self.pre_filter)
        log_toe = math.log(self.up) - math.log(self.across) + math.log(self.toe_x) - math.log(self.toe_y) + math.log1p(-self.toe_y) - math.log1p(-self.toe_x)
        log_shoulder = math.log(self.up) - math.log(self.across) + math.log1p(-self.across) - math.log1p(-self.up)
        log_maximum = math.log(sys.float_info.max)

        def sensitized(light: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            def contribution(channel: NDArray[numpy.float64], coefficients: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
                return numpy.add(channel[..., None], coefficients, out=numpy.full_like(light, -numpy.inf), where=numpy.isfinite(coefficients))

            red, green, blue = zip(numpy.moveaxis(light, -1, 0), log_matrix.T, strict=True)
            signal = numpy.logaddexp2(numpy.logaddexp2(contribution(*red), contribution(*green)), contribution(*blue))
            return numpy.asarray(signal + log_gains, dtype=numpy.float64)

        def powered(ratio: NDArray[numpy.float64], logarithm: float) -> NDArray[numpy.float64]:
            """Evaluates a power from its exponent's logarithm, including endpoint limits."""
            magnitude = -numpy.log(ratio, out=numpy.full_like(ratio, -numpy.inf), where=ratio > 0.0)
            exponent = logarithm + numpy.log(magnitude, out=numpy.full_like(magnitude, -numpy.inf), where=magnitude > 0.0)
            return numpy.asarray(numpy.exp(-numpy.exp(exponent, out=numpy.full_like(exponent, numpy.inf), where=exponent < log_maximum)), dtype=numpy.float64)

        def density(light: NDArray[numpy.float64], stock: FilmStock) -> NDArray[numpy.float64]:
            """Develops logarithmic light into the shared characteristic's density fraction."""
            u = numpy.clip(numpy.logaddexp2(light + stock.exposure, self.low) - self.low, 0.0, self.span) / self.span
            relative = numpy.maximum(u - self.toe_x, 0.0) / (1.0 - self.toe_x)
            toe = self.toe_y * powered(numpy.minimum(u, self.toe_x) / self.toe_x, log_toe)
            line = self.up * (numpy.minimum(relative, self.across) / self.across)
            shoulder = (1.0 - self.up) * (1.0 - powered(numpy.minimum((1.0 - relative) / (1.0 - self.across), 1.0), log_shoulder))
            return toe + (1.0 - self.toe_y) * (line + shoulder)

        log_backlight = sensitized(numpy.log2(self.backlight))
        white = density(log_backlight - self.negative.density, self.positive)
        light = values.astype(numpy.float64)
        filtered = numpy.add(logged(light), logged(pre), out=numpy.full_like(light, -numpy.inf), where=pre > 0.0) + self.pre_exposure
        extended = sensitized(filtered)
        printed = density(log_backlight - self.negative.density * density(extended, self.negative), self.positive)
        log_printed = -self.positive.density * (printed - white)
        log_mono = numpy.logaddexp2.reduce(log_printed + log_weights, axis=-1, keepdims=True)
        match self.black_point:
            case None:
                black = density(log_backlight, self.positive)
                interval = black - white
                if not numpy.any(interval):
                    return Error(Fault.of(Reason.OUTSIDE, type(self), (black, white), member="black and white print densities that differ"))
                scale = -math.log(2.0) * self.positive.density
                rise = black - printed
                denominator = numpy.logaddexp2.reduce(logged(interval) + numpy.log2(exprel(scale * interval)) + log_weights)
                numerator = numpy.logaddexp2.reduce(log_printed + logged(rise) + numpy.log2(exprel(scale * rise)) + log_weights, axis=-1, keepdims=True)
                log_luminance = numpy.minimum(numerator - denominator, 0.0)
            case level:
                log_luminance = logged(numpy.clip((numpy.exp2(log_mono) - level) / (1.0 - level), 0.0, 1.0))
        log_right = log_printed - log_mono - log_gains + log_luminance
        log_scale = -numpy.maximum(log_right.max(axis=-1, keepdims=True), 0.0)
        right = numpy.exp2(log_right + log_scale)

        def finished(solved: NDArray[numpy.float64]) -> NDArray[numpy.float32]:
            formed: NDArray[numpy.float64] = numpy.exp2(numpy.minimum(logged(numpy.maximum(solved.T.reshape(light.shape), 0.0)) + logged(numpy.array(self.post_filter)) - log_scale, 0.0))
            peak = formed.max(axis=-1, keepdims=True)
            chroma = peak - formed
            width = chroma.max(axis=-1, keepdims=True)
            saturated = peak - numpy.minimum(chroma * self.saturation, peak * numpy.divide(chroma, width, out=numpy.zeros_like(chroma), where=width > 0.0))
            blend = numpy.maximum(1.0 - numpy.abs((formed @ weights)[..., None] - 0.5) / 0.45, 0.0)
            return numpy.asarray(formed + (saturated - formed) * blend, dtype=numpy.float32)

        return catch(lambda: numpy.linalg.solve(matrix, right.reshape(-1, 3).T), exception=numpy.linalg.LinAlgError)().map(finished).map_error(partial(Fault.of, Reason.FAILED, matrix))

    # --- [TABLES]

    def lut3d(self) -> Outcome[PyOpenColorIO.Lut3DTransform]:
        """Builds the tetrahedral OCIO `Lut3DTransform` of `developed` over the lattice."""
        return self.lattice.samples().bind(self.developed).map(self.lattice.lut3d)

    def transform(self) -> Outcome[PyOpenColorIO.GroupTransform]:
        """Builds the shaper and tetrahedral OCIO `GroupTransform` of `developed` over the lattice."""
        return self.lattice.samples().bind(self.developed).map(self.lattice.transform)

    def in_working_space(self, config: PyOpenColorIO.Config, working: WorkingSpace) -> Outcome[PyOpenColorIO.GroupTransform]:
        """Builds a compositor-ready OCIO `GroupTransform` bracketing film formation from and back to `working`, resolving `Film.space` via `interop_id`."""
        return self.transform().bind(lambda group: bracketed(config, self.space, group, working=working))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Film", "FilmStock"]
