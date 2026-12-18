"""Published chart data, perspective chart sampling, Cheung 2004 3×3 and 14-term color correction fits, and Oklab residual reporting."""

from collections.abc import Callable
from enum import IntEnum
import functools
import math
import sys
from typing import Annotated, Final, Literal, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
import scipy.linalg

from rasm.records import Case, Fault, Outcome, paired, Reason

from ..errors import ImagingReason
from ..files.buffers import Frozen
from ..geometry.frames import Homography, Quad, StMap
from ..geometry.panoramas import PanoramaView
from .colorimetry import (
    bradford_matrix,
    COLORCHECKER_CLASSIC_ILLUMINANT,
    COLORCHECKER_CLASSIC_NAMES,
    COLORCHECKER_CLASSIC_XYY,
    D50_ILLUMINANT_XY,
    Rgb,
    xy_to_xyz,
    xyy_to_xyz,
    xyz_to_oklab,
    xyz_to_xyy,
)
from .processors import basis, called, converted, matrix, Stops, WorkingSpace, xyz

# --- [TYPES] ----------------------------------------------------------------------------

type Colors = tuple[Rgb, ...]
type CheungTerms = Literal[3, 14]
type Finding = Reversed | Skewed | Wide | Clipped

# --- [CONSTANTS] ------------------------------------------------------------------------

CEILING: Final = 1.0 / (3 * float(numpy.finfo(numpy.float64).eps))

# --- [TABLES] ---------------------------------------------------------------------------

SPYDERCHECKR_24_PATCHES: Final[tuple[tuple[str, tuple[float, float, float]], ...]] = (
    ("H1 (Bluish Green)", (0.3076822512, 0.4234772396, 0.3374520529)),
    ("H2 (Blue Flower)", (0.2452835592, 0.2348654227, 0.3416765010)),
    ("H3 (Foliage)", (0.1037198781, 0.1279977883, 0.0523456534)),
    ("H4 (Blue Sky)", (0.1692686551, 0.1858660205, 0.2666809013)),
    ("H5 (Light Skin)", (0.3952982368, 0.3553099128, 0.1928659515)),
    ("H6 (Dark Skin)", (0.1113998964, 0.0966807861, 0.0490883941)),
    ("G1 (Orange)", (0.3888763433, 0.2946518384, 0.0431458486)),
    ("G2 (Purplish Blue)", (0.1172593609, 0.1098191865, 0.2771796138)),
    ("G3 (Moderate Red)", (0.2996723782, 0.1951990129, 0.1039804505)),
    ("G4 (Purple)", (0.0917247784, 0.0693130081, 0.1219016829)),
    ("G5 (Yellow Green)", (0.3562702838, 0.4446769162, 0.0880911399)),
    ("G6 (Orange Yellow)", (0.5038320114, 0.4391253963, 0.0603927928)),
    ("F1 (Cyan)", (0.1208589631, 0.1795378021, 0.2854043683)),
    ("F2 (Magenta)", (0.2990686680, 0.1930314394, 0.2271268085)),
    ("F3 (Yellow)", (0.6242483660, 0.6326192430, 0.0712084288)),
    ("F4 (Red)", (0.2194131115, 0.1230703602, 0.0384412857)),
    ("F5 (Green)", (0.1438849866, 0.2259240844, 0.0741006071)),
    ("F6 (Blue)", (0.0669023563, 0.0544993983, 0.2116807502)),
    ("E1 (White 9.5)", (0.8886310787, 0.9226861820, 0.7490419119)),
    ("E2 (Neutral 8)", (0.5669540573, 0.5894253744, 0.4798162851)),
    ("E3 (Neutral 6.5)", (0.3432548507, 0.3572595422, 0.2897947815)),
    ("E4 (Neutral 5)", (0.1838367508, 0.1913948585, 0.1556906989)),
    ("E5 (Neutral 3.5)", (0.0807065939, 0.0838392766, 0.0677486804)),
    ("E6 (Black 2)", (0.0248551698, 0.0258980980, 0.0222499522)),
)

# --- [MODELS] ---------------------------------------------------------------------------

# --- [CHARTS]


class ChartData(Frozen, frozen=True, kw_only=True, eq=False):
    """Published color chart reference chromaticities, illuminant xy, and printed grid shape."""

    name: str
    patches: tuple[str, ...]
    xyy: NDArray[numpy.float64]
    illuminant: tuple[float, float]
    rows: int = 4
    columns: int = 6


class PublishedChart(IntEnum):
    """Published color charts, each holding its reference data in printed grid order."""

    COLORCHECKER_CLASSIC = 1
    SPYDERCHECKR_24 = 2

    @property
    def checker(self) -> ChartData:
        """Published patch chromaticities, illuminant, and grid."""
        match self:
            case PublishedChart.COLORCHECKER_CLASSIC:
                return ChartData(
                    name="ColorChecker24 - After November 2014",
                    patches=COLORCHECKER_CLASSIC_NAMES,
                    xyy=COLORCHECKER_CLASSIC_XYY.copy(),
                    illuminant=COLORCHECKER_CLASSIC_ILLUMINANT,
                    rows=4,
                    columns=6,
                )
            case PublishedChart.SPYDERCHECKR_24:
                names = tuple(name for name, _ in SPYDERCHECKR_24_PATCHES)
                xyz_values = numpy.array(tuple(row for _, row in SPYDERCHECKR_24_PATCHES), dtype=numpy.float64)
                return ChartData(name="SpyderCheckr 24", patches=names, xyy=xyz_to_xyy(xyz_values), illuminant=D50_ILLUMINANT_XY, rows=4, columns=6)

    @property
    def neutral(self) -> int:
        """Index of the middle gray patch."""
        return 21

    @property
    def shape(self) -> NDArray[numpy.int64]:
        """Patch columns and rows of chart grid."""
        checker = self.checker
        return numpy.array((checker.columns, checker.rows), dtype=numpy.int64)

    def values(self, config: PyOpenColorIO.Config, working: WorkingSpace) -> Outcome[Colors]:
        """Returns Bradford white-adapted reference patch RGB in explicit `working` space."""
        checker = self.checker
        patches = xyy_to_xyz(checker.xyy)
        white = xy_to_xyz(checker.illuminant)
        return (
            paired(basis(config, working), xyz(config, working))
            .bind(
                lambda parts: converted(
                    config,
                    PyOpenColorIO.GroupTransform([
                        matrix(bradford_matrix(white, parts[0].sum(axis=1))),
                        PyOpenColorIO.GroupTransform([parts[1]], direction=PyOpenColorIO.TRANSFORM_DIR_INVERSE),
                    ]),
                    patches.astype(numpy.float32),
                )
            )
            .bind(validated_colors)
        )


# --- [PLACEMENT]


class Reversed(Case, frozen=True, kw_only=True):
    """Corner order reversing printed grid."""

    area: float


class Skewed(Case, frozen=True, kw_only=True):
    """Corner angles outside sampling limits."""

    narrowest: float
    widest: float


class Wide(Case, frozen=True, kw_only=True):
    """Panorama view wider than field-of-view limit."""

    field_of_view: float


class Clipped(Case, frozen=True, kw_only=True):
    """Patch indices with footprints past clipped source edge."""

    patches: tuple[int, ...]


class ChartPlacement(msgspec.Struct, frozen=True, kw_only=True):
    """Chart corners, patch size, and panorama alignment view, direct sampling while absent."""

    chart: PublishedChart = PublishedChart.COLORCHECKER_CLASSIC
    quad: Quad = Quad()
    footprint: Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=1.0)] = 0.8
    panorama: PanoramaView | None = None

    @property
    def footprints(self) -> NDArray[numpy.float64]:
        """Clockwise footprint corners in chart coordinates, top-left patch first."""
        checker = self.chart.checker
        shape = numpy.array((checker.columns, checker.rows), dtype=numpy.int64)
        rows, columns = numpy.divmod(numpy.arange(len(checker.patches)), shape[0])
        centers = (numpy.stack((columns, rows), axis=-1) + 0.5) / shape * (1.0, -1.0) + (0.0, 1.0)
        planar = centers[:, numpy.newaxis] + (Quad().samples[:, :2] - 0.5) * self.footprint / shape
        return numpy.concatenate((planar, numpy.ones_like(planar[..., :1])), axis=-1)

    @property
    def extension(self) -> tuple[OpenImageIO.Wrap, OpenImageIO.Wrap]:
        """Source edge wraps for direct or panorama sampling."""
        return option.of_optional(self.panorama).map(lambda panorama: panorama.source.extension).default_value((OpenImageIO.Wrap.Black, OpenImageIO.Wrap.Black))

    @property
    def viewed(self) -> Option[Quad]:
        """Corners in alignment frame, absent while a corner falls behind the panorama view."""
        return (
            option
            .of_optional(self.panorama)
            .map(lambda panorama: Some(panorama.to_view(self.quad.samples)).filter(lambda corners: bool(numpy.all(corners[:, 2] > 0.0))).map(Quad.of))
            .default_value(Some(self.quad))
        )

    @property
    def aligned(self) -> Outcome[Option[Homography]]:
        """Convex chart map in alignment frame, absent for undefined or nonconvex corners."""
        return self.viewed.map(Homography.of).default_value(Ok(NOTHING))

    def mapping(self, homography: Homography) -> Callable[[NDArray[numpy.float64]], NDArray[numpy.float64]]:
        """Returns chart-to-source map for aligned homography."""
        return option.of_optional(self.panorama).map(lambda panorama: lambda samples: panorama.to_panorama(homography.to_image(samples))).default_value(homography.to_image)

    def findings(
        self, aspect: float, /, *, narrowest: float = math.radians(60.0), widest: float = math.radians(120.0), field_of_view: float = math.radians(120.0)
    ) -> Outcome[Option[tuple[Finding, ...]]]:
        """Returns findings against corner angle and panorama field-of-view limits, or absence when chart cannot align."""
        view = option.of_optional(self.panorama).map(lambda panorama: panorama.view)
        clip = numpy.array([axis == OpenImageIO.Wrap.Black for axis in self.extension])

        def listed(homography: Homography) -> tuple[Finding, ...]:
            corners = homography.quad.samples[:, :2] * (view.map(lambda held: held.aspect).default_value(aspect), 1.0)
            following = numpy.roll(corners, -1, axis=0)
            before, after = numpy.roll(corners, 1, axis=0) - corners, following - corners
            angles = numpy.arctan2(numpy.abs(before[:, 0] * after[:, 1] - before[:, 1] * after[:, 0]), numpy.vecdot(before, after))
            least, most = float(angles.min()), float(angles.max())
            area = float((corners[:, 0] * following[:, 1] - corners[:, 1] * following[:, 0]).sum() / 2.0)
            positions = self.mapping(homography)(self.footprints)
            clipped = tuple(numpy.flatnonzero(numpy.any((((positions[..., :2] < 0.0) | (positions[..., :2] > 1.0)) & clip), axis=(1, 2)) | numpy.any(positions[..., 2] <= 0.0, axis=1)).tolist())
            return (
                *((Reversed(area=area),) if area > 0.0 else ()),
                *((Skewed(narrowest=least, widest=most),) if least < narrowest or most > widest else ()),
                *(Wide(field_of_view=held.field_of_view) for held in view.to_list() if held.field_of_view > field_of_view),
                *((Clipped(patches=clipped),) if clipped else ()),
            )

        return self.aligned.map(lambda aligned: aligned.map(listed))

    def means(self, plane: NDArray[numpy.float32]) -> Outcome[Option[tuple[Homography, Colors]]]:
        """Returns the solved chart map and alpha-weighted patch means, or absence when chart cannot align."""
        shape, channels = self.chart.shape, plane.shape[2]
        repeat = numpy.array([axis == OpenImageIO.Wrap.Periodic for axis in self.extension])

        def cells(samples: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
            grid = samples[..., :2] * shape
            return numpy.concatenate(((numpy.floor(grid) + 0.5 + (grid % 1.0 - 0.5) * self.footprint) / shape, samples[..., 2:]), axis=-1)

        def sampled(homography: Homography) -> Outcome[tuple[Homography, Colors]]:
            mapping = self.mapping(homography)
            corners = mapping(Quad().samples)[:, :2]
            edges = numpy.roll(corners, -1, axis=0) - corners
            lengths = numpy.hypot.reduce(numpy.where(repeat, (edges + 0.5) % 1.0 - 0.5, edges) * plane.shape[1::-1], axis=1)
            side = max(1, math.ceil(self.footprint * float(numpy.min((lengths[:2] + lengths[2:]) / (2.0 * shape)))))
            width, height = (int(size) * side for size in shape)

            return (
                StMap
                .bake(width, height, lambda samples: mapping(cells(samples)), self.extension, source_size=(plane.shape[1], plane.shape[0]))
                .warp(plane)
                .map(lambda warped: warped.reshape(shape[1], side, shape[0], side, channels).sum(axis=(1, 3), dtype=numpy.float64).reshape(-1, channels))
                .map(lambda sums: numpy.divide(sums[:, :3], sums[:, 3:], out=numpy.zeros_like(sums[:, :3]), where=sums[:, 3:] > 0.0))
                .bind(validated_colors)
                .map(lambda colors: (homography, colors))
            )

        return self.aligned.bind(lambda aligned: aligned.map(lambda homography: sampled(homography).map(Some)).default_value(Ok(NOTHING)))

    def framed(self, share: float) -> Option[Self]:
        """Returns placement with view framing its corners, or absence for undefined view."""
        return (self.panorama or PanoramaView()).framing(self.quad, share).map(lambda view: msgspec.structs.replace(self, panorama=view))

    def realigned(self, quad: Quad) -> Self:
        """Stores edited alignment-frame corners back in source coordinates."""
        return msgspec.structs.replace(self, quad=option.of_optional(self.panorama).map(lambda panorama: Quad.of(panorama.to_panorama(quad.samples))).default_value(quad))


# --- [FITS]


class CalibrationReport(Frozen, frozen=True, kw_only=True, eq=False):
    """Per-patch Oklab residuals and Euclidean ΔE statistics of a color calibration fit in explicit working space."""

    terms: CheungTerms
    condition: float
    oklab_residuals: NDArray[numpy.float64]
    delta_e: NDArray[numpy.float64]
    mean_delta_e: float
    max_delta_e: float

    @classmethod
    def of(
        cls,
        config: PyOpenColorIO.Config,
        working: WorkingSpace,
        predicted: NDArray[numpy.float64],
        reference: NDArray[numpy.float64],
        *,
        terms: CheungTerms,
        condition: float,
    ) -> Outcome[Self]:
        """Evaluates per-patch Oklab and Euclidean ΔE residuals between `predicted` and `reference` RGB rows in `working`."""

        def measured(space_basis: NDArray[numpy.float64]) -> Self:
            pred_lab = xyz_to_oklab(predicted @ space_basis.T)
            ref_lab = xyz_to_oklab(reference @ space_basis.T)
            residuals = pred_lab - ref_lab
            delta = numpy.linalg.norm(residuals, axis=-1)
            return cls(
                terms=terms,
                condition=condition,
                oklab_residuals=residuals,
                delta_e=delta,
                mean_delta_e=float(delta.mean(dtype=numpy.float64)) if delta.size else 0.0,
                max_delta_e=float(delta.max()) if delta.size else 0.0,
            )

        return basis(config, working).map(measured)


class PolynomialCalibration(Frozen, frozen=True, kw_only=True, eq=False):
    """Cheung 2004 3-term linear or 14-term polynomial color correction fit via `scipy.linalg.lstsq`."""

    terms: CheungTerms
    coefficients: NDArray[numpy.float64]
    condition: float

    @classmethod
    def fit(cls, samples: tuple[tuple[Rgb, Rgb], ...], *, terms: CheungTerms = 14) -> Outcome[Self]:
        """Fits Cheung 2004 `terms` (3 or 14) polynomial mapping measured to reference RGB, refusing rank-deficient or ill-conditioned systems with `RANK_DEFICIENT`."""
        source, target = numpy.unstack(numpy.array(samples, dtype=numpy.float64).reshape(-1, 2, 3), axis=1)
        design = cheung_features(source, terms)
        if design.shape[0] < terms:
            return Error(Fault.of(ImagingReason.RANK_DEFICIENT, cls, f"requires at least {terms} patches, got {design.shape[0]}"))
        design_cond = float(numpy.linalg.cond(design))
        if not math.isfinite(design_cond) or design_cond >= CEILING:
            return Error(Fault.of(ImagingReason.RANK_DEFICIENT, cls, f"design condition {design_cond:.3g} exceeds ceiling {CEILING:.3g}"))
        try:
            solution, _, rank, _ = scipy.linalg.lstsq(design, target)
        except (scipy.linalg.LinAlgError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, cls, error))
        if int(rank) < terms:
            return Error(Fault.of(ImagingReason.RANK_DEFICIENT, cls, f"rank {rank} < {terms}"))
        weights = numpy.asarray(solution.T, dtype=numpy.float64)
        return Ok(cls(terms=terms, coefficients=weights, condition=design_cond))

    def predict(self, values: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Evaluates the fitted Cheung polynomial on `(..., 3)` RGB rows."""
        shape = values.shape
        features = cheung_features(values.reshape(-1, 3), self.terms)
        return numpy.asarray((features @ self.coefficients.T).reshape(shape), dtype=numpy.float64)

    def evaluate(self, samples: tuple[tuple[Rgb, Rgb], ...], config: PyOpenColorIO.Config, working: WorkingSpace) -> Outcome[CalibrationReport]:
        """Evaluates per-patch Oklab residuals of this fit against `(measured, reference)` pairs in `working`."""
        source, target = numpy.unstack(numpy.array(samples, dtype=numpy.float64).reshape(-1, 2, 3), axis=1)
        return CalibrationReport.of(config, working, self.predict(source), target, terms=self.terms, condition=self.condition)


class Calibration(msgspec.Struct, frozen=True, kw_only=True):
    """Invertible 3×3 output-channel RGB rows with factored exposure in stops."""

    color_matrix: tuple[Rgb, Rgb, Rgb] = ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))
    exposure: Stops = 0.0

    def __post_init__(self) -> None:
        """Refuses rows whose condition number reaches the float64 inversion ceiling."""
        match self.condition:
            case condition if not condition < CEILING:
                raise ValueError(condition, CEILING)

    @classmethod
    def fit(cls, samples: tuple[tuple[Rgb, Rgb], ...]) -> Outcome[Self]:
        """Returns the Cheung 2004 3×3 linear fit via `scipy.linalg.lstsq`, refusing rank-deficient or ill-conditioned fits with `RANK_DEFICIENT`."""
        return PolynomialCalibration.fit(samples, terms=3).bind(
            lambda poly: (
                Error(Fault.of(ImagingReason.RANK_DEFICIENT, cls, f"matrix condition {float(numpy.linalg.cond(poly.coefficients)):.3g} exceeds ceiling {CEILING:.3g}"))
                if not float(numpy.linalg.cond(poly.coefficients)) < CEILING
                else catch(lambda: msgspec.convert({"color_matrix": poly.coefficients.tolist()}, cls), exception=msgspec.ValidationError)().map_error(
                    functools.partial(Fault.of, ImagingReason.RANK_DEFICIENT, cls)
                )
            )
        )

    @property
    def condition(self) -> float:
        """Condition number of the RGB rows."""
        return float(numpy.linalg.cond(numpy.array(self.color_matrix, dtype=numpy.float64)))

    @property
    def inverted(self) -> Self:
        """Calibration undoing this one, its exposure negated."""
        return msgspec.convert({"color_matrix": numpy.linalg.inv(numpy.array(self.color_matrix, dtype=numpy.float64)).tolist(), "exposure": -self.exposure}, type(self))

    def normalized(
        self,
        source: Rgb,
        target: Rgb,
        config: PyOpenColorIO.Config,
        *,
        source_space: WorkingSpace,
        target_space: WorkingSpace,
    ) -> Outcome[Option[Self]]:
        """Returns calibration with neutral luminance ratio as exposure in explicit spaces, or absence for nonpositive luminance or out-of-range stops."""

        def factored(matrices: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]) -> Option[Self]:
            source_luma, target_luma = (float(held[1] @ numpy.asarray(sample)) for held, sample in zip(matrices, (source, target)))
            return (
                catch(lambda: msgspec.convert(math.log2(target_luma) - math.log2(source_luma), Stops), exception=msgspec.ValidationError)().to_option()
                if source_luma > 0.0 and target_luma > 0.0
                else NOTHING
            ).map(lambda exposure: msgspec.structs.replace(self, exposure=exposure))

        return paired(basis(config, source_space), basis(config, target_space)).map(factored)

    def evaluate(self, samples: tuple[tuple[Rgb, Rgb], ...], config: PyOpenColorIO.Config, working: WorkingSpace) -> Outcome[CalibrationReport]:
        """Evaluates per-patch Oklab residuals of this 3×3 calibration against `(measured, reference)` pairs in `working`."""
        source, target = numpy.unstack(numpy.array(samples, dtype=numpy.float64).reshape(-1, 2, 3), axis=1)
        predicted = source @ numpy.array(self.color_matrix, dtype=numpy.float64).T
        return CalibrationReport.of(config, working, predicted, target, terms=3, condition=self.condition)

    @property
    def matrix(self) -> NDArray[numpy.float64]:
        """RGB rows without factored exposure."""
        return numpy.array(self.color_matrix, dtype=numpy.float64) * math.exp2(-self.exposure)

    @property
    def transform(self) -> PyOpenColorIO.MatrixTransform:
        """OCIO matrix transform with exposure."""
        return matrix(numpy.array(self.color_matrix, dtype=numpy.float64))


# --- [OPERATIONS] -----------------------------------------------------------------------


def cheung_features(rgb: NDArray[numpy.float64], terms: CheungTerms = 3) -> NDArray[numpy.float64]:
    """Expands `(N, 3)` RGB rows into Cheung 2004 3-term linear or 14-term cubic polynomial feature columns."""
    if terms == 3:
        return numpy.asarray(rgb, dtype=numpy.float64)
    red, green, blue = rgb[:, 0], rgb[:, 1], rgb[:, 2]
    ones = numpy.ones_like(red)
    return numpy.column_stack((
        red,
        green,
        blue,
        red * green,
        red * blue,
        green * blue,
        red * red,
        green * green,
        blue * blue,
        red * green * blue,
        red * red * red,
        green * green * green,
        blue * blue * blue,
        ones,
    ))


@numpy.errstate(over="raise")
def converted_colors(config: PyOpenColorIO.Config, source: WorkingSpace, target: WorkingSpace, values: Colors) -> Outcome[Colors]:
    """Returns finite RGB rows converted from explicit `source` to explicit `target`, or `INVALID_SPACE`, `FAILED`, and `INVALID` faults."""

    def converted_pair(names: tuple[str, str]) -> Outcome[Colors]:
        return (
            catch(lambda: numpy.array(values, dtype=numpy.float32).reshape(-1, 3), exception=FloatingPointError)()
            .map_error(functools.partial(Fault.of, Reason.FAILED, target.name))
            .bind(lambda rows: called(lambda: config.getProcessor(names[0], names[1]).getDefaultCPUProcessor().applyRGB(rows), target.name).bind(lambda _: validated_colors(rows)))
        )

    return paired(source.space_name(config), target.space_name(config)).bind(converted_pair)


def validated_colors(values: NDArray[numpy.float32 | numpy.float64]) -> Outcome[Colors]:
    """Validates an array of RGB triples into finite `Colors`."""
    return catch(lambda: msgspec.convert(values.tolist(), tuple[Rgb, ...]), exception=msgspec.ValidationError)().map_error(functools.partial(Fault.of, Reason.INVALID, Colors))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Calibration",
    "CalibrationReport",
    "ChartData",
    "ChartPlacement",
    "CheungTerms",
    "Clipped",
    "Colors",
    "Finding",
    "PolynomialCalibration",
    "PublishedChart",
    "Reversed",
    "Skewed",
    "Wide",
    "cheung_features",
    "converted_colors",
]
