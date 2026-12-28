"""CIE 1931 2° observer, Planckian blackbody emission, Robertson white points, Bradford adaptation, Oklab, SMPTE ST.2084, sRGB, and YCbCr colorimetry."""

from functools import cache
from typing import Annotated, ClassVar, Final, Literal, Self

from colour.adaptation import CAT_BRADFORD
from colour.colorimetry import CCS_ILLUMINANTS, MSDS_CMFS
from colour.models import RGB_COLOURSPACE_BT709, WEIGHTS_YCBCR
from colour.models.oklab import MATRIX_1_LMS_TO_XYZ, MATRIX_1_XYZ_TO_LMS, MATRIX_2_LAB_TO_LMS, MATRIX_2_LMS_TO_LAB
from colour.models.rgb.transfer_functions.st_2084 import CONSTANTS_ST2084
from colour.temperature.robertson1968 import DATA_ISOTEMPERATURE_LINES_ROBERTSON1968
from expression import Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from scipy import constants

from rasm.records.fields import Finite

# --- [VALUES] ---------------------------------------------------------------------------

PLANCK_C1: Final = 2.0 * constants.h * constants.c**2
PLANCK_C2: Final = constants.h * constants.c / constants.k
SRGB_LINEAR_BREAK: Final = 0.0031308
SRGB_SIGNAL_BREAK: Final = SRGB_LINEAR_BREAK * 12.92
SRGB_OFFSET: Final = 0.055
SRGB_SCALE: Final = 1.055
SRGB_GAMMA: Final = 2.4
_CIE_1931: Final = "CIE 1931 2 Degree Standard Observer"
_D50 = CCS_ILLUMINANTS[_CIE_1931]["D50"]
D50_ILLUMINANT_XY: Final = (float(_D50[0]), float(_D50[1]))
M_BFD: Final[NDArray[numpy.float64]] = numpy.array(CAT_BRADFORD, dtype=numpy.float64)
M_BFD.setflags(write=False)

BT709_RGB_TO_XYZ: Final[NDArray[numpy.float64]] = numpy.array(RGB_COLOURSPACE_BT709.matrix_RGB_to_XYZ, dtype=numpy.float64)
BT709_RGB_TO_XYZ.setflags(write=False)

BT709_XYZ_TO_RGB: Final[NDArray[numpy.float64]] = numpy.array(RGB_COLOURSPACE_BT709.matrix_XYZ_to_RGB, dtype=numpy.float64)
BT709_XYZ_TO_RGB.setflags(write=False)

# --- [TYPES] ----------------------------------------------------------------------------

type Rgb = tuple[Finite, Finite, Finite]
type YCbCrStandard = Literal["BT.601", "BT.709", "BT.2020"]


class St2084Constants(msgspec.Struct, frozen=True, kw_only=True):
    """Exact rational constants for SMPTE ST.2084:2014 Perceptual Quantizer."""

    m1: float = float(CONSTANTS_ST2084.m_1)
    m2: float = float(CONSTANTS_ST2084.m_2)
    c1: float = float(CONSTANTS_ST2084.c_1)
    c2: float = float(CONSTANTS_ST2084.c_2)
    c3: float = float(CONSTANTS_ST2084.c_3)
    peak: float = 10000.0


ST2084_CONSTANTS: Final = St2084Constants()


class WhitePoint(msgspec.Struct, frozen=True, kw_only=True):
    """Color temperature and signed Duv from the Planckian locus, bounded by the isotherms Robertson 1968 inverts."""

    coolest: ClassVar[float] = 1.0e6 / DATA_ISOTEMPERATURE_LINES_ROBERTSON1968[-1][0]
    hottest: ClassVar[float] = 1.0e6 / DATA_ISOTEMPERATURE_LINES_ROBERTSON1968[1][0]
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
        uv = cct_to_uv(numpy.array((self.temperature, self.duv), dtype=numpy.float64))
        return xy_to_xyz(ucs1960_uv_to_xy(uv))

    @classmethod
    def of(cls, tristimulus: NDArray[numpy.float64]) -> Option[Self]:
        """Solves the white point of a neutral XYZ pick of shape `(3,)`, absent off the uv plane, at or past the hottest isotherm, or outside field bounds."""
        x_val, y_val, z_val = float(tristimulus[0]), float(tristimulus[1]), float(tristimulus[2])
        denominator = x_val + 15.0 * y_val + 3.0 * z_val

        def solved(denominator: float) -> Option[Self]:
            uv = numpy.array((4.0 * x_val / denominator, 6.0 * y_val / denominator), dtype=numpy.float64)
            temperature, duv = uv_to_cct(uv).tolist()
            return catch(lambda: msgspec.convert({"temperature": temperature, "duv": duv}, type=cls), exception=msgspec.ValidationError)().to_option()

        return Some(denominator).filter(lambda total: total > 0.0).bind(solved).filter(lambda white: white.temperature < cls.hottest)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPECTRA]


@cache
def observer() -> NDArray[numpy.float64]:
    """CIE 1931 2° observer rows of wavelength in nm and XYZ color matching values."""
    observer = MSDS_CMFS[_CIE_1931]
    rows = numpy.column_stack((observer.wavelengths, observer.values))
    rows.setflags(write=False)
    return rows


def spectral_samples(bands: int, *, interval: tuple[float, float] | None = None) -> NDArray[numpy.float64]:
    """Samples the observer at descending wavelength midpoints, with zero response outside its range."""
    rows = observer()
    low, high = (rows[0, 0], rows[-1, 0]) if interval is None else interval
    wavelengths = high - (numpy.arange(bands, dtype=numpy.float64) + 0.5) * (high - low) / bands
    return numpy.column_stack((wavelengths, *(numpy.interp(wavelengths, rows[:, 0], column, left=0.0, right=0.0) for column in rows[:, 1:].T)))


def planck_law(wavelengths: NDArray[numpy.float64] | float, temperatures: NDArray[numpy.float64] | float) -> NDArray[numpy.float64]:
    """Returns spectral radiance (W·sr⁻¹·m⁻³) via CODATA 2018 Planck's law for wavelengths in meters and temperatures in kelvin."""
    lam = numpy.asarray(wavelengths, dtype=numpy.float64)
    temp = numpy.asarray(temperatures, dtype=numpy.float64)
    exponent = PLANCK_C2 / (lam * temp)
    safe = numpy.where(exponent < 709.0, exponent, 709.0)
    radiance = (PLANCK_C1 / numpy.power(lam, 5)) / numpy.expm1(safe)
    return numpy.asarray(numpy.where(exponent < 709.0, radiance, 0.0), dtype=numpy.float64)


def blackbody(temperatures: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns float64 XYZ at Y = 1 of Planckian emission at each kelvin temperature, integrated against the CIE 1931 2° observer."""
    rows = observer()
    radiance = planck_law(rows[:, 0] * 1e-9, numpy.asarray(temperatures, dtype=numpy.float64)[..., None])
    tristimulus = radiance @ rows[:, 1:]
    return numpy.asarray(tristimulus / tristimulus[..., 1:2], dtype=numpy.float64)


# --- [TEMPERATURE]


@cache
def robertson_isotherms() -> NDArray[numpy.float64]:
    table = numpy.asarray(DATA_ISOTEMPERATURE_LINES_ROBERTSON1968, dtype=numpy.float64)
    slopes = table[:, 3]
    directions = numpy.column_stack((numpy.ones_like(slopes), slopes)) / numpy.hypot(1.0, slopes)[:, None]
    isotherms = numpy.column_stack((table[:, :3], directions))
    isotherms.setflags(write=False)
    return isotherms


def interpolated_isotherms(upper: NDArray[numpy.intp], weight: NDArray[numpy.float64]) -> tuple[NDArray[numpy.float64], NDArray[numpy.float64], NDArray[numpy.float64]]:
    table = robertson_isotherms()
    rows = table[upper - 1] * weight[:, None] + table[upper] * (1.0 - weight[:, None])
    direction = rows[:, 3:]
    return rows[:, 0], rows[:, 1:3], direction / numpy.hypot.reduce(direction, axis=1, keepdims=True)


def cct_to_uv(cct_duv: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts `(CCT, Duv)` pairs to CIE 1960 UCS `(u, v)` chromaticity via Robertson 1968."""
    data = numpy.asarray(cct_duv, dtype=numpy.float64)
    temperature, duv = data.reshape(-1, 2).T
    mired = 1.0e6 / temperature
    stops = robertson_isotherms()[:, 0]
    upper = numpy.clip(numpy.searchsorted(stops, mired, side="right"), 1, len(stops) - 1)
    _, locus, direction = interpolated_isotherms(upper, (stops[upper] - mired) / (stops[upper] - stops[upper - 1]))
    return (locus - duv[:, None] * direction).reshape(data.shape)


def uv_to_cct(uv: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE 1960 UCS `(u, v)` chromaticity pairs to `(CCT, Duv)` via Robertson 1968."""
    data = numpy.asarray(uv, dtype=numpy.float64)
    pairs = data.reshape(-1, 2)
    table = robertson_isotherms()
    normals = table[1:, (4, 3)] * (-1.0, 1.0)
    distances = (pairs[:, 0:1] - table[1:, 1]) * normals[:, 0] + (pairs[:, 1:2] - table[1:, 2]) * normals[:, 1]
    indices = numpy.broadcast_to(numpy.arange(1, len(table)), distances.shape)
    upper = numpy.minimum.reduce(indices, where=distances <= 0.0, initial=len(table) - 1, axis=1)
    rows = numpy.arange(len(pairs))
    above = -numpy.minimum(distances[rows, upper - 1], 0.0)
    span = above + distances[rows, numpy.maximum(upper - 2, 0)]
    weight = numpy.divide(above, span, out=numpy.zeros_like(span), where=(upper > 1) & (span != 0.0))
    mired, locus, direction = interpolated_isotherms(upper, weight)
    return numpy.stack((1.0e6 / mired, -numpy.vecdot(pairs - locus, direction)), axis=-1).reshape(data.shape)


# --- [CHROMATICITY]


def ucs1960_uv_to_xy(uv: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE 1960 UCS `(u, v)` to CIE 1931 `(x, y)` chromaticity."""
    data = numpy.asarray(uv, dtype=numpy.float64)
    u_val, v_val = data[..., 0], data[..., 1]
    denom = 2.0 * u_val - 8.0 * v_val + 4.0
    return numpy.asarray(numpy.stack((3.0 * u_val / denom, 2.0 * v_val / denom), axis=-1), dtype=numpy.float64)


def xy_to_uv1976(xy: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE 1931 `(x, y)` chromaticity to CIE 1976 UCS `(u', v')`."""
    data = numpy.asarray(xy, dtype=numpy.float64)
    x_val, y_val = data[..., 0], data[..., 1]
    denom = -2.0 * x_val + 12.0 * y_val + 3.0
    return numpy.asarray(numpy.stack((4.0 * x_val / denom, 9.0 * y_val / denom), axis=-1), dtype=numpy.float64)


def xy_to_xyz(xy: NDArray[numpy.float64] | tuple[float, float]) -> NDArray[numpy.float64]:
    """Converts CIE 1931 `(x, y)` chromaticity to XYZ normalized to `Y = 1`."""
    data = numpy.asarray(xy, dtype=numpy.float64)
    x_val, y_val = data[..., 0], data[..., 1]
    return numpy.asarray(numpy.stack((x_val / y_val, numpy.ones_like(y_val), (1.0 - x_val - y_val) / y_val), axis=-1), dtype=numpy.float64)


def xyy_to_xyz(xyy: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE `xyY` coordinates to CIE `XYZ`, returning zero where `y == 0`."""
    data = numpy.asarray(xyy, dtype=numpy.float64)
    x_val, y_val, big_y = data[..., 0], data[..., 1], data[..., 2]
    scale = numpy.divide(big_y, y_val, out=numpy.zeros_like(big_y), where=y_val != 0.0)
    return numpy.asarray(numpy.stack((x_val * scale, big_y, (1.0 - x_val - y_val) * scale), axis=-1), dtype=numpy.float64)


def xyz_to_xyy(tristimulus: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE `XYZ` tristimulus to CIE `xyY`."""
    data = numpy.asarray(tristimulus, dtype=numpy.float64)
    xy = coordinates(data)
    return numpy.asarray(numpy.concatenate((xy, data[..., 1:2]), axis=-1), dtype=numpy.float64)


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
    src_cone = M_BFD @ (source / source[1])
    dst_cone = M_BFD @ (target / target[1])
    return numpy.asarray(numpy.linalg.solve(M_BFD, (dst_cone / src_cone)[:, None] * M_BFD), dtype=numpy.float64)


# --- [OKLAB]


def xyz_to_oklab(tristimulus: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE D65 XYZ tristimulus to Björn Ottosson Oklab `(L, a, b)`."""
    lms = numpy.asarray(tristimulus, dtype=numpy.float64) @ MATRIX_1_XYZ_TO_LMS.T
    return numpy.asarray(numpy.cbrt(lms) @ MATRIX_2_LMS_TO_LAB.T, dtype=numpy.float64)


def oklab_to_xyz(lab: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float64]:
    """Converts Björn Ottosson Oklab `(L, a, b)` to CIE D65 XYZ tristimulus."""
    lms_root = numpy.asarray(lab, dtype=numpy.float64) @ MATRIX_2_LAB_TO_LMS.T
    return (lms_root * lms_root * lms_root) @ MATRIX_1_LMS_TO_XYZ.T


# --- [TRANSFER_FUNCTIONS]


def signed_power(values: NDArray[numpy.float64], exponent: float) -> NDArray[numpy.float64]:
    """Computes sign-preserving real power `sign(x) * |x|^p` without complex NaNs on negative inputs."""
    return numpy.asarray(numpy.sign(values) * numpy.power(numpy.abs(values), exponent), dtype=numpy.float64)


def st2084_eotf(signal: NDArray[numpy.float32 | numpy.float64] | float, *, peak: float = ST2084_CONSTANTS.peak) -> NDArray[numpy.float64]:
    """Applies the SMPTE ST.2084:2014 PQ electro-optical transfer function, returning absolute luminance in cd/m²."""
    values = numpy.asarray(signal, dtype=numpy.float64)
    c = ST2084_CONSTANTS
    vp = signed_power(values, 1.0 / c.m2)
    numerator = numpy.maximum(0.0, vp - c.c1)
    return numpy.asarray(peak * signed_power(numerator / (c.c2 - c.c3 * vp), 1.0 / c.m1), dtype=numpy.float64)


def st2084_oetf(luminance: NDArray[numpy.float32 | numpy.float64] | float, *, peak: float = ST2084_CONSTANTS.peak) -> NDArray[numpy.float64]:
    """Applies the SMPTE ST.2084:2014 inverse EOTF (OETF), mapping absolute luminance in cd/m² to normalized PQ code."""
    values = numpy.asarray(luminance, dtype=numpy.float64)
    c = ST2084_CONSTANTS
    yp = signed_power(values / peak, c.m1)
    return numpy.asarray(signed_power((c.c1 + c.c2 * yp) / (1.0 + c.c3 * yp), c.m2), dtype=numpy.float64)


def srgb_eotf(signal: NDArray[numpy.float32 | numpy.float64] | float) -> NDArray[numpy.float64]:
    """Applies the IEC 61966-2-1 sRGB EOTF decoding electrical signal to display-linear light."""
    values = numpy.asarray(signal, dtype=numpy.float64)
    return numpy.asarray(numpy.where(values <= SRGB_SIGNAL_BREAK, values / 12.92, signed_power((values + SRGB_OFFSET) / SRGB_SCALE, SRGB_GAMMA)), dtype=numpy.float64)


def srgb_oetf(linear: NDArray[numpy.float32 | numpy.float64] | float) -> NDArray[numpy.float64]:
    """Applies the IEC 61966-2-1 sRGB inverse EOTF (OETF) encoding linear light to electrical signal."""
    values = numpy.asarray(linear, dtype=numpy.float64)
    return numpy.asarray(numpy.where(values <= SRGB_LINEAR_BREAK, values * 12.92, SRGB_SCALE * signed_power(values, 1.0 / SRGB_GAMMA) - SRGB_OFFSET), dtype=numpy.float64)


# --- [YCBCR]


def ycbcr_weights(standard: YCbCrStandard = "BT.709") -> tuple[float, float]:
    """Returns `(Kr, Kb)` luma weights for ITU-R BT.601, BT.709, or BT.2020."""
    kr, kb = WEIGHTS_YCBCR[f"ITU-R {standard}"]
    return float(kr), float(kb)


def rgb_to_ycbcr(rgb: NDArray[numpy.float32 | numpy.float64], weights: tuple[float, float] | None = None, *, standard: YCbCrStandard = "BT.709") -> NDArray[numpy.float64]:
    """Converts full-range normalized RGB to centered full-range `(Y, Cb, Cr)` with `Cb, Cr in [-0.5, 0.5]`."""
    kr, kb = ycbcr_weights(standard) if weights is None else weights
    kg = 1.0 - kr - kb
    values = numpy.asarray(rgb, dtype=numpy.float64)
    red, green, blue = values[..., 0], values[..., 1], values[..., 2]
    luma = kr * red + kg * green + kb * blue
    cb = 0.5 * (blue - luma) / (1.0 - kb)
    cr = 0.5 * (red - luma) / (1.0 - kr)
    return numpy.asarray(numpy.stack((luma, cb, cr), axis=-1), dtype=numpy.float64)


def ycbcr_to_rgb_matrix(weights: tuple[float, float] | None = None, *, standard: YCbCrStandard = "BT.709") -> NDArray[numpy.float64]:
    """Returns the exact closed-form 3x3 full-range `YCbCr -> RGB` conversion matrix for `(Kr, Kb)` or `standard`."""
    kr, kb = ycbcr_weights(standard) if weights is None else weights
    kg = 1.0 - kr - kb
    return numpy.array([[1.0, 0.0, 2.0 * (1.0 - kr)], [1.0, -2.0 * kb * (1.0 - kb) / kg, -2.0 * kr * (1.0 - kr) / kg], [1.0, 2.0 * (1.0 - kb), 0.0]], dtype=numpy.float64)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BT709_RGB_TO_XYZ",
    "BT709_XYZ_TO_RGB",
    "D50_ILLUMINANT_XY",
    "M_BFD",
    "ST2084_CONSTANTS",
    "Rgb",
    "St2084Constants",
    "WhitePoint",
    "YCbCrStandard",
    "blackbody",
    "bradford_matrix",
    "cct_to_uv",
    "coordinates",
    "diagram_extent",
    "observer",
    "oklab_to_xyz",
    "planck_law",
    "rgb_to_ycbcr",
    "spectral_locus",
    "spectral_samples",
    "srgb_eotf",
    "srgb_oetf",
    "st2084_eotf",
    "st2084_oetf",
    "ucs1960_uv_to_xy",
    "uv_to_cct",
    "xy_to_uv1976",
    "xy_to_xyz",
    "xyy_to_xyz",
    "xyz_to_oklab",
    "xyz_to_xyy",
    "ycbcr_to_rgb_matrix",
    "ycbcr_weights",
]
