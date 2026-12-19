"""CIE 1931 2° observer, Planckian blackbody emission, Robertson white points, Bradford adaptation, Oklab, SMPTE ST.2084, sRGB, YCbCr, and ColorChecker Classic 24 reference colorimetry."""

from functools import cache
from importlib import resources
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Literal, Self

from expression import Option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from scipy import constants

from rasm.records.fields import Finite

# --- [TYPES] ----------------------------------------------------------------------------

type Rgb = tuple[Finite, Finite, Finite]
type YCbCrStandard = Literal["BT.601", "BT.709", "BT.2020"]

# --- [CONSTANTS] ------------------------------------------------------------------------

PLANCK_C1: Final = 2.0 * constants.h * constants.c**2
PLANCK_C2: Final = constants.h * constants.c / constants.k
SRGB_LINEAR_BREAK: Final = 0.0031308
SRGB_SIGNAL_BREAK: Final = SRGB_LINEAR_BREAK * 12.92
SRGB_OFFSET: Final = 0.055
SRGB_SCALE: Final = 1.055
SRGB_GAMMA: Final = 2.4
D50_ILLUMINANT_XY: Final[tuple[float, float]] = (0.3457, 0.3585)
COLORCHECKER_CLASSIC_ILLUMINANT: Final[tuple[float, float]] = (0.345702914918791, 0.358538596679933)

# --- [TABLES] ---------------------------------------------------------------------------

ROBERTSON_1968_TABLE: Final[tuple[tuple[float, float, float, float], ...]] = (
    (0.0, 0.18006, 0.26352, -0.24341),
    (10.0, 0.18066, 0.26589, -0.25479),
    (20.0, 0.18133, 0.26846, -0.26876),
    (30.0, 0.18208, 0.27119, -0.28539),
    (40.0, 0.18293, 0.27407, -0.3047),
    (50.0, 0.18388, 0.27709, -0.32675),
    (60.0, 0.18494, 0.28021, -0.35156),
    (70.0, 0.18611, 0.28342, -0.37915),
    (80.0, 0.1874, 0.28668, -0.40955),
    (90.0, 0.1888, 0.28997, -0.44278),
    (100.0, 0.19032, 0.29326, -0.47888),
    (125.0, 0.19462, 0.30141, -0.58204),
    (150.0, 0.19962, 0.30921, -0.70471),
    (175.0, 0.20525, 0.31647, -0.84901),
    (200.0, 0.21142, 0.32312, -1.0182),
    (225.0, 0.21807, 0.32909, -1.2168),
    (250.0, 0.22511, 0.33439, -1.4512),
    (275.0, 0.23247, 0.33904, -1.7298),
    (300.0, 0.2401, 0.34308, -2.0637),
    (325.0, 0.24792, 0.34655, -2.4681),
    (350.0, 0.25591, 0.34951, -2.9641),
    (375.0, 0.264, 0.352, -3.5814),
    (400.0, 0.27218, 0.35407, -4.3633),
    (425.0, 0.28039, 0.35577, -5.3762),
    (450.0, 0.28863, 0.35714, -6.7262),
    (475.0, 0.29685, 0.35823, -8.5955),
    (500.0, 0.30505, 0.35907, -11.324),
    (525.0, 0.3132, 0.35968, -15.628),
    (550.0, 0.32129, 0.36011, -23.325),
    (575.0, 0.32931, 0.36038, -40.77),
    (600.0, 0.33724, 0.36051, -116.45),
)

M_BFD: Final[NDArray[numpy.float64]] = numpy.array([[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]], dtype=numpy.float64)
M_BFD.setflags(write=False)

OKLAB_M1: Final[NDArray[numpy.float64]] = numpy.array(
    [[0.8189330101, 0.3618667424, -0.1288597137], [0.0329845436, 0.9293118715, 0.0361456387], [0.0482003018, 0.2643662691, 0.6338517070]], dtype=numpy.float64
)
OKLAB_M1.setflags(write=False)

OKLAB_M2: Final[NDArray[numpy.float64]] = numpy.array(
    [[0.2104542553, 0.7936177850, -0.0040720468], [1.9779984951, -2.4285922050, 0.4505937099], [0.0259040371, 0.7827717662, -0.8086757660]], dtype=numpy.float64
)
OKLAB_M2.setflags(write=False)

OKLAB_M1_INV: Final[NDArray[numpy.float64]] = numpy.asarray(numpy.linalg.inv(OKLAB_M1), dtype=numpy.float64)
OKLAB_M1_INV.setflags(write=False)

OKLAB_M2_INV: Final[NDArray[numpy.float64]] = numpy.asarray(numpy.linalg.inv(OKLAB_M2), dtype=numpy.float64)
OKLAB_M2_INV.setflags(write=False)

BT709_RGB_TO_XYZ: Final[NDArray[numpy.float64]] = numpy.array(
    [[0.41239079926595934, 0.35758433938387796, 0.18048078840183432], [0.2126390058715103, 0.7151686787677559, 0.07219231536073373], [0.019330818715591825, 0.11919477979462595, 0.9505321522496608]],
    dtype=numpy.float64,
)
BT709_RGB_TO_XYZ.setflags(write=False)

BT709_XYZ_TO_RGB: Final[NDArray[numpy.float64]] = numpy.array(
    [[3.2409699419045226, -1.537383177570094, -0.49861076029300344], [-0.9692436362808798, 1.8759675015077206, 0.04155505740717561], [0.055630079696993635, -0.2039769588889765, 1.0569715142428784]],
    dtype=numpy.float64,
)
BT709_XYZ_TO_RGB.setflags(write=False)

YCBCR_WEIGHTS_TABLE: Final = MappingProxyType({"BT.601": (0.299, 0.114), "BT.709": (0.2126, 0.0722), "BT.2020": (0.2627, 0.0593)})

COLORCHECKER_CLASSIC_NAMES: Final[tuple[str, ...]] = (
    "dark skin",
    "light skin",
    "blue sky",
    "foliage",
    "blue flower",
    "bluish green",
    "orange",
    "purplish blue",
    "moderate red",
    "purple",
    "yellow green",
    "orange yellow",
    "blue",
    "green",
    "red",
    "yellow",
    "magenta",
    "cyan",
    "white 9.5 (.05 D)",
    "neutral 8 (.23 D)",
    "neutral 6.5 (.44 D)",
    "neutral 5 (.70 D)",
    "neutral 3.5 (1.05 D)",
    "black 2 (1.5 D)",
)

COLORCHECKER_CLASSIC_XYY: Final[NDArray[numpy.float64]] = numpy.array(
    (
        (0.43748359776589135, 0.37852284252367574, 0.09832436104903851),
        (0.4222494414825217, 0.37249368511754133, 0.3362023039946287),
        (0.27614744043207645, 0.2983815721208263, 0.178551934765673),
        (0.37331612820722, 0.45116913568963873, 0.13467926789228754),
        (0.3028905214310583, 0.286286909325318, 0.22871759975296238),
        (0.28640482815577994, 0.3897177845237023, 0.4143554687769077),
        (0.5281477218315832, 0.4053349677195299, 0.3126416158520489),
        (0.23238584983686839, 0.2112037154829227, 0.10910902328342183),
        (0.504447547136753, 0.3270647451424294, 0.18899995604639894),
        (0.3334711475089796, 0.25055230112263344, 0.0627666295512321),
        (0.3988934507833836, 0.5041491488388328, 0.43317594089100103),
        (0.49357600127214574, 0.44428320198333177, 0.4293377577692557),
        (0.2052207685222249, 0.16866547571361887, 0.055962140625000024),
        (0.32303796463349593, 0.5104181832990494, 0.2233437582465455),
        (0.5628723227211951, 0.33556280741805006, 0.12780083497363057),
        (0.4677593492335331, 0.47602443369004865, 0.5992976803066956),
        (0.421310886084705, 0.2669246232731137, 0.18951145768007596),
        (0.20912871882445683, 0.30265801492415445, 0.18060991295576384),
        (0.34891449451162004, 0.364212580001662, 0.8806903202769434),
        (0.3455838580957924, 0.35988061288500306, 0.5899709701921204),
        (0.3441498292049951, 0.3591850701198528, 0.3648652066306788),
        (0.3457692225227178, 0.35909382718958216, 0.19062287543564713),
        (0.34264843258988703, 0.3575835153536729, 0.08817234828393437),
        (0.3437674672618446, 0.356057629662105, 0.03151319430890977),
    ),
    dtype=numpy.float64,
)
COLORCHECKER_CLASSIC_XYY.setflags(write=False)


ROBERTSON_ARRAY: Final[NDArray[numpy.float64]] = numpy.array(ROBERTSON_1968_TABLE, dtype=numpy.float64)
ROBERTSON_ARRAY.setflags(write=False)

# --- [MODELS] ---------------------------------------------------------------------------


class St2084Constants(msgspec.Struct, frozen=True, kw_only=True):
    """Exact rational constants for SMPTE ST.2084:2014 Perceptual Quantizer."""

    m1: float = 2610.0 / 16384.0
    m2: float = 2523.0 / 4096.0 * 128.0
    c1: float = 3424.0 / 4096.0
    c2: float = 2413.0 / 4096.0 * 32.0
    c3: float = 2392.0 / 4096.0 * 32.0
    peak: float = 10000.0


ST2084_CONSTANTS: Final = St2084Constants()


class WhitePoint(msgspec.Struct, frozen=True, kw_only=True):
    """Color temperature and signed Duv from the Planckian locus, bounded by the isotherms Robertson 1968 inverts."""

    coolest: ClassVar[float] = 1.0e6 / ROBERTSON_1968_TABLE[-1][0]
    hottest: ClassVar[float] = 1.0e6 / ROBERTSON_1968_TABLE[1][0]
    temperature: Annotated[float, msgspec.Meta(ge=coolest, le=hottest)] = 6500.0
    duv: Annotated[float, msgspec.Meta(ge=-0.05, le=0.05)] = 0.0

    @property
    def xyz(self) -> NDArray[numpy.float64]:
        """Float64 XYZ at Y = 1."""
        uv = cct_to_uv(numpy.array((self.temperature, self.duv), dtype=numpy.float64))
        return xy_to_xyz(ucs1960_uv_to_xy(uv))

    @classmethod
    def of(cls, tristimulus: NDArray[numpy.float64]) -> Option[Self]:
        """Solves the white point of a neutral XYZ pick of shape `(3,)`, absent off the uv plane, at or past the hottest isotherm, or outside field bounds."""
        x_val, y_val, z_val = float(tristimulus[0]), float(tristimulus[1]), float(tristimulus[2])
        ucs_sum = (x_val + 15.0 * y_val + 3.0 * z_val) / 6.0

        def solved(denominator: float) -> Option[Self]:
            uv = numpy.array((4.0 * x_val / denominator, 6.0 * y_val / denominator), dtype=numpy.float64)
            temperature, duv = uv_to_cct(uv).tolist()
            return catch(lambda: msgspec.convert({"temperature": temperature, "duv": duv}, type=cls), exception=msgspec.ValidationError)().to_option()

        return Some(ucs_sum * 6.0).filter(lambda denom: denom > 0.0).bind(solved).filter(lambda white: white.temperature < cls.hottest)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [HELPERS]


def signed_power(values: NDArray[numpy.float64], exponent: float) -> NDArray[numpy.float64]:
    """Computes sign-preserving real power `sign(x) * |x|^p` without complex NaNs on negative inputs."""
    return numpy.asarray(numpy.sign(values) * numpy.power(numpy.abs(values), exponent), dtype=numpy.float64)


# --- [OBSERVER]


@cache
def observer() -> NDArray[numpy.float64]:
    """Returns read-only float64 rows `(λ, x̄, ȳ, z̄)` at every nanometer from 360 to 830 nm (ISO/CIE 1931 2°)."""
    with resources.files(__package__).joinpath("cie_1931_2deg.tsv").open("r", encoding="utf-8") as stream:
        rows = numpy.loadtxt(stream, dtype=numpy.float64, delimiter="\t", skiprows=1)
    rows.setflags(write=False)
    return rows


def spectral_samples(bands: int = 31) -> NDArray[numpy.float64]:
    """Returns rows `(λ, x̄, ȳ, z̄)` at `bands` midpoint wavelengths spanning 360..830 nm, long wavelengths first."""
    rows = observer()
    wavelengths = rows[-1, 0] - (numpy.arange(bands, dtype=numpy.float64) + 0.5) * (rows[-1, 0] - rows[0, 0]) / bands
    return numpy.column_stack((wavelengths, *(numpy.interp(wavelengths, rows[:, 0], column) for column in rows[:, 1:].T)))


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


def cct_to_uv(cct_duv: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts `(CCT, Duv)` pairs to CIE 1960 UCS `(u, v)` chromaticity via Robertson 1968."""
    data = numpy.asarray(cct_duv, dtype=numpy.float64)
    shape = data.shape
    pairs = data.reshape(-1, 2)
    r_itl, u_itl, v_itl, t_itl = ROBERTSON_ARRAY.T
    length = numpy.hypot(1.0, t_itl)
    du_itl, dv_itl = 1.0 / length, t_itl / length
    mired = 1.0e6 / pairs[:, 0]
    duv = pairs[:, 1]
    mask = mired[:, None] < r_itl[1:]
    index = numpy.where(numpy.any(mask, axis=1), numpy.argmax(mask, axis=1), len(ROBERTSON_1968_TABLE) - 2)
    factor = (r_itl[index + 1] - mired) / (r_itl[index + 1] - r_itl[index])
    u_val = u_itl[index] * factor + u_itl[index + 1] * (1.0 - factor)
    v_val = v_itl[index] * factor + v_itl[index + 1] * (1.0 - factor)
    du_val = du_itl[index] * factor + du_itl[index + 1] * (1.0 - factor)
    dv_val = dv_itl[index] * factor + dv_itl[index + 1] * (1.0 - factor)
    norm = numpy.hypot(du_val, dv_val)
    out = numpy.stack((u_val - duv * du_val / norm, v_val - duv * dv_val / norm), axis=-1)
    return numpy.asarray(out.reshape(shape), dtype=numpy.float64)


def uv_to_cct(uv: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE 1960 UCS `(u, v)` chromaticity pairs to `(CCT, Duv)` via Robertson 1968."""
    data = numpy.asarray(uv, dtype=numpy.float64)
    shape = data.shape
    pairs = data.reshape(-1, 2)
    r_itl, u_itl, v_itl, t_itl = ROBERTSON_ARRAY.T
    length = numpy.hypot(1.0, t_itl)
    du_itl, dv_itl = 1.0 / length, t_itl / length
    u_col = pairs[:, 0:1]
    v_col = pairs[:, 1:2]
    dt = -(u_col - u_itl[1:]) * dv_itl[1:] + (v_col - v_itl[1:]) * du_itl[1:]
    mask = dt <= 0.0
    index = numpy.where(numpy.any(mask, axis=1), numpy.argmax(mask, axis=1) + 1, len(ROBERTSON_1968_TABLE) - 1)
    rows = numpy.arange(len(index))
    dt_curr = -numpy.minimum(dt[rows, index - 1], 0.0)
    dt_prev = dt[rows, numpy.maximum(index - 2, 0)]
    denom = dt_prev + dt_curr
    safe_ratio = numpy.divide(dt_curr, denom, out=numpy.zeros_like(dt_curr), where=denom != 0.0)
    factor = numpy.where(index > 1, safe_ratio, 0.0)
    cct = 1.0e6 / (r_itl[index - 1] * factor + r_itl[index] * (1.0 - factor))
    u_iso = u_itl[index - 1] * factor + u_itl[index] * (1.0 - factor)
    v_iso = v_itl[index - 1] * factor + v_itl[index] * (1.0 - factor)
    du_iso = du_itl[index] * (1.0 - factor) + du_itl[index - 1] * factor
    dv_iso = dv_itl[index] * (1.0 - factor) + dv_itl[index - 1] * factor
    norm = numpy.hypot(du_iso, dv_iso)
    duv = -((pairs[:, 0] - u_iso) * (du_iso / norm) + (pairs[:, 1] - v_iso) * (dv_iso / norm))
    return numpy.asarray(numpy.stack((cct, duv), axis=-1).reshape(shape), dtype=numpy.float64)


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


# --- [ADAPTATION_AND_PERCEPTUAL]


def bradford_matrix(source: NDArray[numpy.float64], target: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
    """Returns float64 3x3 Bradford chromatic adaptation matrix mapping `source` white to `target` white, each normalized to `Y = 1`."""
    src_cone = M_BFD @ (source / source[1])
    dst_cone = M_BFD @ (target / target[1])
    return numpy.asarray(numpy.linalg.solve(M_BFD, (dst_cone / src_cone)[:, None] * M_BFD), dtype=numpy.float64)


def xyz_to_oklab(tristimulus: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float64]:
    """Converts CIE D65 XYZ tristimulus to Björn Ottosson Oklab `(L, a, b)`."""
    lms = numpy.asarray(tristimulus, dtype=numpy.float64) @ OKLAB_M1.T
    return numpy.asarray(numpy.cbrt(lms) @ OKLAB_M2.T, dtype=numpy.float64)


def oklab_to_xyz(lab: NDArray[numpy.float32 | numpy.float64]) -> NDArray[numpy.float64]:
    """Converts Björn Ottosson Oklab `(L, a, b)` to CIE D65 XYZ tristimulus."""
    lms_root = numpy.asarray(lab, dtype=numpy.float64) @ OKLAB_M2_INV.T
    return numpy.asarray((lms_root * lms_root * lms_root) @ OKLAB_M1_INV.T, dtype=numpy.float64)


# --- [TRANSFER_FUNCTIONS]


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
    return YCBCR_WEIGHTS_TABLE[standard]


def rgb_to_ycbcr(rgb: NDArray[numpy.float32 | numpy.float64], weights: tuple[float, float] | None = None, *, standard: YCbCrStandard = "BT.709") -> NDArray[numpy.float64]:
    """Converts full-range normalized RGB to centered full-range `(Y, Cb, Cr)` with `Cb, Cr in [-0.5, 0.5]`."""
    kr, kb = YCBCR_WEIGHTS_TABLE[standard] if weights is None else weights
    kg = 1.0 - kr - kb
    values = numpy.asarray(rgb, dtype=numpy.float64)
    red, green, blue = values[..., 0], values[..., 1], values[..., 2]
    luma = kr * red + kg * green + kb * blue
    cb = 0.5 * (blue - luma) / (1.0 - kb)
    cr = 0.5 * (red - luma) / (1.0 - kr)
    return numpy.asarray(numpy.stack((luma, cb, cr), axis=-1), dtype=numpy.float64)


def ycbcr_to_rgb_matrix(weights: tuple[float, float] | None = None, *, standard: YCbCrStandard = "BT.709") -> NDArray[numpy.float64]:
    """Returns the exact closed-form 3x3 full-range `YCbCr -> RGB` conversion matrix for `(Kr, Kb)` or `standard`."""
    kr, kb = YCBCR_WEIGHTS_TABLE[standard] if weights is None else weights
    kg = 1.0 - kr - kb
    return numpy.array([[1.0, 0.0, 2.0 * (1.0 - kr)], [1.0, -2.0 * kb * (1.0 - kb) / kg, -2.0 * kr * (1.0 - kr) / kg], [1.0, 2.0 * (1.0 - kb), 0.0]], dtype=numpy.float64)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "BT709_RGB_TO_XYZ",
    "BT709_XYZ_TO_RGB",
    "COLORCHECKER_CLASSIC_ILLUMINANT",
    "COLORCHECKER_CLASSIC_NAMES",
    "COLORCHECKER_CLASSIC_XYY",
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
