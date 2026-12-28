"""CIE 1931 2° observer, blackbody color, Robertson white points, chromaticity, Bradford adaptation and transfer functions over `colour`."""

from functools import cache
from typing import Annotated, ClassVar, Final, Literal, Self

from expression import Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from scipy import constants

from rasm.rasters.color.colour_science import colour
from rasm.records.fields import Finite

# --- [VALUES] ---------------------------------------------------------------------------

BT709_RGB_TO_XYZ: Final[NDArray[numpy.float64]] = numpy.array(colour.models.RGB_COLOURSPACE_BT709.matrix_RGB_to_XYZ, dtype=numpy.float64)
BT709_RGB_TO_XYZ.setflags(write=False)

BT709_XYZ_TO_RGB: Final[NDArray[numpy.float64]] = numpy.array(colour.models.RGB_COLOURSPACE_BT709.matrix_XYZ_to_RGB, dtype=numpy.float64)
BT709_XYZ_TO_RGB.setflags(write=False)

# --- [TYPES] ----------------------------------------------------------------------------

type Rgb = tuple[Finite, Finite, Finite]
type YCbCrStandard = Literal["BT.601", "BT.709", "BT.2020"]


class St2084Constants(msgspec.Struct, frozen=True, kw_only=True):
    """Exact rational constants for SMPTE ST.2084:2014 Perceptual Quantizer."""

    m1: float = float(colour.models.rgb.transfer_functions.st_2084.CONSTANTS_ST2084.m_1)
    m2: float = float(colour.models.rgb.transfer_functions.st_2084.CONSTANTS_ST2084.m_2)
    c1: float = float(colour.models.rgb.transfer_functions.st_2084.CONSTANTS_ST2084.c_1)
    c2: float = float(colour.models.rgb.transfer_functions.st_2084.CONSTANTS_ST2084.c_2)
    c3: float = float(colour.models.rgb.transfer_functions.st_2084.CONSTANTS_ST2084.c_3)
    peak: float = 10000.0


ST2084_CONSTANTS: Final = St2084Constants()


class WhitePoint(msgspec.Struct, frozen=True, kw_only=True):
    """Color temperature and signed Duv from the Planckian locus, bounded by the isotherms Robertson 1968 inverts."""

    coolest: ClassVar[float] = 1.0e6 / colour.temperature.robertson1968.DATA_ISOTEMPERATURE_LINES_ROBERTSON1968[-1][0]
    hottest: ClassVar[float] = 1.0e6 / colour.temperature.robertson1968.DATA_ISOTEMPERATURE_LINES_ROBERTSON1968[1][0]
    tint_per_duv: ClassVar[float] = 3000.0
    temperature: Annotated[float, msgspec.Meta(ge=coolest, le=hottest)] = 6500.0
    duv: Annotated[float, msgspec.Meta(ge=-0.05, le=0.05)] = 0.0

    @classmethod
    def from_tint(cls, temperature: float, tint: float, /) -> Self:
        """Returns the white point of a photo editor's temperature and tint, 3000 tint units to one Duv, keeping a tint past the field bound."""
        return cls(temperature=temperature, duv=tint / cls.tint_per_duv)

    @property
    def tint(self) -> float:
        """Duv in the tint units of photo editors and Blender."""
        return self.duv * self.tint_per_duv

    @property
    def xyz(self) -> NDArray[numpy.float64]:
        """Float64 XYZ at Y = 1."""
        return numpy.asarray(colour.models.xy_to_XYZ(colour.models.UCS_uv_to_xy(colour.temperature.CCT_to_uv_Robertson1968((self.temperature, self.duv)))), dtype=numpy.float64)

    @classmethod
    def of(cls, tristimulus: NDArray[numpy.float64]) -> Option[Self]:
        """Solves the white point of a neutral XYZ pick of shape `(3,)`, absent off the uv plane, at or past the hottest isotherm, or outside field bounds."""

        def solved(neutral: NDArray[numpy.float64]) -> Option[Self]:
            temperature, duv = colour.temperature.uv_to_CCT_Robertson1968(colour.models.UCS_to_uv(colour.models.XYZ_to_UCS(neutral))).tolist()
            return catch(lambda: msgspec.convert({"temperature": temperature, "duv": duv}, type=cls), exception=msgspec.ValidationError)().to_option()

        return Some(tristimulus).filter(lambda neutral: bool(neutral @ (1.0, 15.0, 3.0) > 0.0)).bind(solved).filter(lambda white: white.temperature < cls.hottest)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPECTRA]


@cache
def observer() -> NDArray[numpy.float64]:
    """CIE 1931 2° observer rows of wavelength in nm and XYZ color matching values."""
    observer = colour.colorimetry.MSDS_CMFS["CIE 1931 2 Degree Standard Observer"]
    rows = numpy.column_stack((observer.wavelengths, observer.values))
    rows.setflags(write=False)
    return rows


def spectral_samples(bands: int, *, interval: tuple[float, float] | None = None) -> NDArray[numpy.float64]:
    """Samples the observer at descending wavelength midpoints, with zero response outside its range."""
    rows = observer()
    low, high = (rows[0, 0], rows[-1, 0]) if interval is None else interval
    wavelengths = high - (numpy.arange(bands, dtype=numpy.float64) + 0.5) * (high - low) / bands
    return numpy.column_stack((wavelengths, *(numpy.interp(wavelengths, rows[:, 0], column, left=0.0, right=0.0) for column in rows[:, 1:].T)))


def blackbody(temperatures: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns float64 XYZ at Y = 1 of Planckian emission at each kelvin temperature, integrated against the CIE 1931 2° observer."""
    rows = observer()
    meters = rows[:, 0] * 1e-9
    exponent = constants.h * constants.c / constants.k / (meters * numpy.asarray(temperatures, dtype=numpy.float64)[..., None])
    emitted = numpy.exp(exponent.min(axis=-1, keepdims=True) - exponent) / (-numpy.expm1(-exponent) * (meters / meters[0]) ** 5)
    tristimulus = emitted @ rows[:, 1:]
    return numpy.asarray(tristimulus / tristimulus[..., 1:2], dtype=numpy.float64)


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


def bradford_matrix(source: NDArray[numpy.float64], target: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns float64 3x3 Bradford chromatic adaptation matrix mapping `source` white to `target` white, each normalized to `Y = 1`."""
    return numpy.asarray(colour.adaptation.matrix_chromatic_adaptation_VonKries(source / source[1], target / target[1], transform="Bradford"), dtype=numpy.float64)


# --- [OKLAB]


def xyz_to_oklab(tristimulus: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE D65 XYZ tristimulus to Björn Ottosson Oklab `(L, a, b)`."""
    lms = numpy.asarray(tristimulus, dtype=numpy.float64) @ colour.models.oklab.MATRIX_1_XYZ_TO_LMS.T
    return numpy.asarray(numpy.cbrt(lms) @ colour.models.oklab.MATRIX_2_LMS_TO_LAB.T, dtype=numpy.float64)


def oklab_to_xyz(lab: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float64]:
    """Converts Björn Ottosson Oklab `(L, a, b)` to CIE D65 XYZ tristimulus."""
    lms = numpy.asarray(lab, dtype=numpy.float64) @ colour.models.oklab.MATRIX_2_LAB_TO_LMS.T
    return numpy.asarray(numpy.power(lms, 3) @ colour.models.oklab.MATRIX_1_LMS_TO_XYZ.T, dtype=numpy.float64)


# --- [TRANSFER_FUNCTIONS]


def srgb_eotf(signal: NDArray[numpy.float32 | numpy.float64] | float) -> NDArray[numpy.float64]:
    """Applies the IEC 61966-2-1 sRGB EOTF decoding electrical signal to display-linear light."""
    return numpy.asarray(colour.models.eotf_sRGB(signal), dtype=numpy.float64)


def srgb_oetf(linear: NDArray[numpy.float32 | numpy.float64] | float) -> NDArray[numpy.float64]:
    """Applies the IEC 61966-2-1 sRGB inverse EOTF (OETF) encoding linear light to electrical signal."""
    return numpy.asarray(colour.models.eotf_inverse_sRGB(linear), dtype=numpy.float64)


# --- [YCBCR]


def ycbcr_weights(standard: YCbCrStandard = "BT.709") -> tuple[float, float]:
    """Returns `(Kr, Kb)` luma weights for ITU-R BT.601, BT.709, or BT.2020."""
    kr, kb = colour.models.WEIGHTS_YCBCR[f"ITU-R {standard}"]
    return float(kr), float(kb)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BT709_RGB_TO_XYZ",
    "BT709_XYZ_TO_RGB",
    "ST2084_CONSTANTS",
    "Rgb",
    "St2084Constants",
    "WhitePoint",
    "YCbCrStandard",
    "blackbody",
    "bradford_matrix",
    "coordinates",
    "diagram_extent",
    "observer",
    "oklab_to_xyz",
    "spectral_locus",
    "spectral_samples",
    "srgb_eotf",
    "srgb_oetf",
    "xyz_to_oklab",
    "ycbcr_weights",
]
