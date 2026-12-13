"""CIE 1931 2° observer, blackbody emission, xy chromaticity, spectral RGB matching, Robertson white points, and Bradford adaptation."""

from functools import cache, partial
from typing import Annotated, ClassVar, Self

import colour
from colour.hints import NDArrayFloat
from colour.temperature.robertson1968 import DATA_ISOTEMPERATURE_LINES_ROBERTSON1968
from expression import Error, Ok, Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.records import Fault, Outcome, Reason

from .processors import basis, converted, xyz

# --- [MODELS] ---------------------------------------------------------------------------


class WhitePoint(msgspec.Struct, frozen=True, kw_only=True):
    """Color temperature and signed Duv from the Planckian locus, bounded by the isotherms Robertson 1968 inverts."""

    coolest: ClassVar[float] = float(colour.temperature.mired_to_CCT(DATA_ISOTEMPERATURE_LINES_ROBERTSON1968[-1][0]))
    hottest: ClassVar[float] = float(colour.temperature.mired_to_CCT(DATA_ISOTEMPERATURE_LINES_ROBERTSON1968[1][0]))
    temperature: Annotated[float, msgspec.Meta(ge=coolest, le=hottest)] = 6500.0
    duv: Annotated[float, msgspec.Meta(ge=-0.05, le=0.05)] = 0.0

    @property
    def xyz(self) -> NDArray[numpy.float64]:
        """Float64 XYZ at Y = 1."""
        return numpy.asarray(colour.xy_to_XYZ(colour.UCS_uv_to_xy(colour.temperature.CCT_to_uv_Robertson1968(numpy.array((self.temperature, self.duv))))), dtype=numpy.float64)

    @classmethod
    def of(cls, tristimulus: NDArray[numpy.float64]) -> Option[Self]:
        """Solves the white point of a neutral XYZ pick of shape `(3,)`, absent off the uv plane, at or past the hottest isotherm, or outside field bounds."""

        def solved(ucs: NDArrayFloat) -> Option[Self]:
            temperature, duv = colour.temperature.uv_to_CCT_Robertson1968(colour.UCS_to_uv(ucs)).tolist()
            return catch(lambda: msgspec.convert({"temperature": temperature, "duv": duv}, type=cls), exception=msgspec.ValidationError)().to_option()

        return Some(colour.XYZ_to_UCS(tristimulus)).filter(lambda ucs: float(ucs.sum()) > 0.0).bind(solved).filter(lambda white: white.temperature < cls.hottest)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [OBSERVER]


@cache
def observer() -> NDArray[numpy.float64]:
    """Returns read-only float64 rows (λ, x̄, ȳ, z̄) at every nanometer from 360 to 830 nm."""
    matching = colour.MSDS_CMFS["CIE 1931 2 Degree Standard Observer"]
    rows = numpy.column_stack((matching.wavelengths, matching.values)).astype(numpy.float64, copy=False)
    rows.setflags(write=False)
    return rows


def spectral_samples(count: int) -> NDArray[numpy.float64]:
    """Returns rows (λ, x̄, ȳ, z̄) at `count` midpoint wavelengths spanning the table, long wavelengths first."""
    rows = observer()
    wavelengths = rows[-1, 0] - (numpy.arange(count, dtype=numpy.float64) + 0.5) * (rows[-1, 0] - rows[0, 0]) / count
    return numpy.column_stack((wavelengths, *(numpy.interp(wavelengths, rows[:, 0], column) for column in rows[:, 1:].T)))


def blackbody(temperatures: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns float64 XYZ at Y = 1 of Planckian emission at each kelvin temperature, integrated against the observer."""
    rows = observer()
    tristimulus = colour.colorimetry.planck_law(rows[:, 0] * 1e-9, temperatures).reshape(len(rows), -1).T.reshape(*temperatures.shape, len(rows)) @ rows[:, 1:]
    return tristimulus / tristimulus[..., 1:2]


# --- [CHROMATICITY]


def coordinates(tristimulus: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float64]:
    """Returns float64 xy over last axis, NaN where X + Y + Z is nonpositive."""
    xy = tristimulus[..., :2]
    total = tristimulus.sum(axis=-1, keepdims=True, dtype=numpy.float64)
    return numpy.asarray(numpy.divide(xy, total, out=numpy.full_like(xy, numpy.nan, dtype=numpy.float64), where=total > 0.0), dtype=numpy.float64)


def spectral_locus() -> NDArray[numpy.float64]:
    """Returns spectral xy coordinates in wavelength order as an open curve."""
    return coordinates(observer()[:, 1:])


@cache
def diagram_extent() -> NDArray[numpy.float64]:
    """Returns the read-only diagram frame's far xy corner from the origin, the spectral locus maxima rounded up to tenths."""
    extent: NDArray[numpy.float64] = numpy.ceil(spectral_locus().max(axis=0) * 10.0) / 10.0
    extent.setflags(write=False)
    return extent


def chromaticities(config: PyOpenColorIO.Config, space: str) -> Outcome[NDArray[numpy.float64]]:
    """Returns float64 xy rows of red, green, blue, and white from unit codes every display encoding fixes, or `FAILED` fault."""
    return converted(config, xyz(config, space), numpy.vstack((numpy.eye(3, dtype=numpy.float32), numpy.ones((1, 3), dtype=numpy.float32)))).map(coordinates)


# --- [MATCHING]


def rgb(config: PyOpenColorIO.Config, space: str, tristimulus: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
    """Returns linear RGB rows in `space` of XYZ `tristimulus` rows, or `FAILED` fault for a singular basis."""

    @catch(exception=numpy.linalg.LinAlgError)
    def solved(values: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return numpy.asarray(numpy.linalg.solve(values, tristimulus.T).T, dtype=numpy.float64)

    return basis(config, space).bind(lambda values: solved(values).map_error(partial(Fault.of, Reason.FAILED, space)))


def matching(config: PyOpenColorIO.Config, space: str, tristimulus: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
    """Returns signed RGB matching weights of observer `tristimulus` rows in `space`, each channel integrating to one."""

    @numpy.errstate(all="ignore")
    def normalized(weights: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        integral = weights.sum(axis=0)
        held = numpy.isfinite(weights).all() and numpy.isfinite(integral).all() and (integral != 0.0).all()
        return Ok(weights / integral) if held else Error(Fault.of(Reason.INVALID, space, integral, member="finite spectral weights with nonzero finite RGB integrals"))

    return rgb(config, space, tristimulus).bind(normalized)


def adaptation(source: NDArray[numpy.float64], target: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns float64 Bradford matrix between whites normalized to Y = 1."""
    return numpy.asarray(colour.adaptation.matrix_chromatic_adaptation_VonKries(source / source[1], target / target[1], transform="Bradford"), dtype=numpy.float64)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WhitePoint", "adaptation", "blackbody", "chromaticities", "coordinates", "diagram_extent", "matching", "observer", "rgb", "spectral_locus", "spectral_samples"]
