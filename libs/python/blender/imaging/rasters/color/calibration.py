"""Color correction from measured RGB patches and Oklab residuals."""

import functools
import math
from typing import Final, Self

from expression import Error, NOTHING, Ok, Option
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
import scipy.linalg

from rasm.rasters.color.colorimetry import Rgb, xyz_to_oklab
from rasm.rasters.color.colour_science import colour
from rasm.rasters.color.processors import basis, called, matrix, space_processor, Stops, WorkingSpace
from rasm.rasters.errors import RasterReason
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.structs import ArrayRecord

# --- [VALUES] ---------------------------------------------------------------------------

CEILING: Final = 1.0 / (3 * float(numpy.finfo(numpy.float64).eps))

# --- [TYPES] ----------------------------------------------------------------------------

type Colors = tuple[Rgb, ...]


class CalibrationReport(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Per-patch Oklab residuals and Euclidean ΔE statistics of a color calibration fit in explicit working space."""

    terms: int
    condition: float
    oklab_residuals: NDArray[numpy.float64]
    delta_e: NDArray[numpy.float64]
    mean_delta_e: float
    max_delta_e: float

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, working: WorkingSpace | str, predicted: NDArray[numpy.float64], reference: NDArray[numpy.float64], *, terms: int, condition: float) -> Outcome[Self]:
        """Evaluates per-patch Oklab and Euclidean ΔE residuals between `predicted` and `reference` RGB rows in `working`."""

        def measured(space_basis: NDArray[numpy.float64], report: type[Self] = cls) -> Self:
            pred_lab = xyz_to_oklab(predicted @ space_basis.T)
            ref_lab = xyz_to_oklab(reference @ space_basis.T)
            residuals = pred_lab - ref_lab
            delta = numpy.linalg.norm(residuals, axis=-1)
            return report(
                terms=terms,
                condition=condition,
                oklab_residuals=residuals,
                delta_e=delta,
                mean_delta_e=float(delta.sum(dtype=numpy.float64)) / max(delta.size, 1),
                max_delta_e=float(delta.max(initial=0.0)),
            )

        return basis(config, working).map(measured)


class PolynomialCalibration(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Least-squares fit of a Cheung polynomial to reference RGB values."""

    terms: int
    coefficients: NDArray[numpy.float64]
    condition: float

    @classmethod
    def fit(cls, samples: tuple[tuple[Rgb, Rgb], ...], *, terms: int = 14) -> Outcome[Self]:
        """Fit the requested Cheung expansion when the measured patches span its basis."""
        source, target = numpy.unstack(numpy.array(samples, dtype=numpy.float64).reshape(-1, 2, 3), axis=1)
        try:
            design = colour.characterisation.matrix_augmented_Cheung2004(source, terms=terms)
        except ValueError as error:
            return Error(Fault.of(Reason.INVALID, cls, error, member="terms"))
        if design.shape[0] < terms:
            return Error(Fault.of(RasterReason.RANK_DEFICIENT, cls, f"requires at least {terms} patches, got {design.shape[0]}"))
        try:
            solution, _, rank, singular = scipy.linalg.lstsq(design, target, lapack_driver="gelsd")
        except (scipy.linalg.LinAlgError, ValueError) as error:
            return Error(Fault.of(Reason.FAILED, cls, error))
        largest, smallest = float(singular[0]), float(singular[-1])
        condition = largest / smallest if smallest > 0.0 else math.inf
        return (
            Ok(cls(terms=terms, coefficients=solution.T, condition=condition))
            if rank >= terms and condition < CEILING
            else Error(Fault.of(RasterReason.RANK_DEFICIENT, cls, (rank, condition), member=f"{terms} independent patches with condition below {CEILING:.3g}"))
        )

    def predict(self, values: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        """Evaluates the fitted Cheung polynomial on `(..., 3)` RGB rows."""
        return numpy.asarray(colour.characterisation.matrix_augmented_Cheung2004(values, terms=self.terms) @ self.coefficients.T, dtype=numpy.float64)

    def evaluate(self, samples: tuple[tuple[Rgb, Rgb], ...], config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[CalibrationReport]:
        """Evaluates per-patch Oklab residuals of this fit against `(measured, reference)` pairs in `working`."""
        source, target = numpy.unstack(numpy.array(samples, dtype=numpy.float64).reshape(-1, 2, 3), axis=1)
        return CalibrationReport.of(config, working, self.predict(source), target, terms=self.terms, condition=self.condition)


class Calibration(msgspec.Struct, frozen=True, kw_only=True):
    """Invertible 3x3 output-channel RGB rows with factored exposure in stops."""

    color_matrix: tuple[Rgb, Rgb, Rgb] = ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, 0.0, 1.0))
    exposure: Stops = 0.0

    def __post_init__(self) -> None:
        """Refuses rows whose condition number reaches the float64 inversion ceiling."""
        match self.condition:
            case condition if not condition < CEILING:
                raise ValueError(condition, CEILING)
            case _:
                return

    @classmethod
    def fit(cls, samples: tuple[tuple[Rgb, Rgb], ...]) -> Outcome[Self]:
        """Returns the Cheung 2004 3x3 linear fit via `scipy.linalg.lstsq`, refusing rank-deficient or ill-conditioned fits with `RANK_DEFICIENT`."""
        return PolynomialCalibration.fit(samples, terms=3).bind(
            lambda poly: catch(lambda: msgspec.convert({"color_matrix": poly.coefficients.tolist()}, cls), exception=ValueError)().map_error(
                functools.partial(Fault.of, RasterReason.RANK_DEFICIENT, cls)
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

    @property
    def matrix(self) -> NDArray[numpy.float64]:
        """RGB rows without factored exposure."""
        return numpy.array(self.color_matrix, dtype=numpy.float64) * math.exp2(-self.exposure)

    @property
    def transform(self) -> PyOpenColorIO.MatrixTransform:
        """OCIO matrix transform with exposure."""
        return matrix(numpy.array(self.color_matrix, dtype=numpy.float64))

    def normalized(
        self,
        source: Rgb,
        target: Rgb,
        config: PyOpenColorIO.Config,
        *,
        source_space: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
        target_space: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR,
    ) -> Outcome[Option[Self]]:
        """Returns calibration with neutral luminance ratio as exposure in explicit spaces, or absence for nonpositive luminance or out-of-range stops."""

        def factored(matrices: tuple[NDArray[numpy.float64], NDArray[numpy.float64]]) -> Option[Self]:
            source_luma, target_luma = (float(held[1] @ numpy.asarray(sample)) for held, sample in zip(matrices, (source, target)))
            return (
                catch(lambda: msgspec.convert(math.log2(target_luma) - math.log2(source_luma), Stops), exception=msgspec.ValidationError)().to_option()
                if source_luma > 0.0 and target_luma > 0.0
                else NOTHING
            ).map(lambda exposure: msgspec.structs.replace(self, exposure=exposure))

        return combined(basis(config, source_space), basis(config, target_space)).outcome.map(factored)

    def evaluate(self, samples: tuple[tuple[Rgb, Rgb], ...], config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[CalibrationReport]:
        """Evaluates per-patch Oklab residuals of this 3x3 calibration against `(measured, reference)` pairs in `working`."""
        source, target = numpy.unstack(numpy.array(samples, dtype=numpy.float64).reshape(-1, 2, 3), axis=1)
        predicted = source @ numpy.array(self.color_matrix, dtype=numpy.float64).T
        return CalibrationReport.of(config, working, predicted, target, terms=3, condition=self.condition)


# --- [OPERATIONS] -----------------------------------------------------------------------


@numpy.errstate(over="raise")
def converted_colors(config: PyOpenColorIO.Config, source: WorkingSpace | str, target: WorkingSpace | str, values: Colors) -> Outcome[Colors]:
    """Returns finite RGB rows converted from explicit `source` to explicit `target`, or `INVALID_SPACE`, `FAILED`, and `INVALID` faults."""

    def applied(cpu: PyOpenColorIO.CPUProcessor) -> Outcome[Colors]:
        return (
            catch(lambda: numpy.array(values, dtype=numpy.float32).reshape(-1, 3), exception=FloatingPointError)()
            .map_error(functools.partial(Fault.of, Reason.FAILED, target))
            .bind(lambda rows: called(cpu.applyRGB, target, rows).bind(lambda _: validated_colors(rows)))
        )

    return space_processor(config, source, target).bind(applied)


def validated_colors(values: NDArray[numpy.float32 | numpy.float64]) -> Outcome[Colors]:
    """Validates an array of RGB triples into finite `Colors`."""
    return catch(lambda: msgspec.convert(values.tolist(), tuple[Rgb, ...]), exception=msgspec.ValidationError)().map_error(functools.partial(Fault.of, Reason.INVALID, Colors))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Calibration", "CalibrationReport", "Colors", "PolynomialCalibration", "converted_colors"]
