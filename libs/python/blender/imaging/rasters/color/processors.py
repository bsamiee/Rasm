"""OCIO working spaces, transforms, processor compilation, and linear RGB colorimetry."""

from collections.abc import Callable, Iterable
from copy import deepcopy
from functools import cache, partial
from itertools import chain
import math
from typing import Annotated, Final, Self

from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.interpolate import make_interp_spline
from scipy.linalg import block_diag

from rasm.rasters.color.colorimetry import coordinates
from rasm.rasters.errors import RasterReason
from rasm.rasters.files.buffers import applied
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Name

# --- [VALUES] ---------------------------------------------------------------------------

GRAY: Final = 0.18
REC709_SCENE: Final = "lin_rec709_scene"

# --- [TYPES] ----------------------------------------------------------------------------

type Stops = Annotated[float, msgspec.Meta(ge=-float(numpy.finfo(numpy.float32).maxexp), le=float(numpy.finfo(numpy.float32).maxexp))]


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True):
    """Explicit linear working colorspace resolved via `ColorSpace.getInteropID()` first with canonical name fallback."""

    name: Name
    interop_id: str | None = None

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, space: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Self]:
        """Resolves a name, alias, role, or interop ID into a portable working space."""
        return color_space(config, space).map(lambda cs: cls(name=cs.getName(), interop_id=Some(cs.getInteropID()).filter(bool).to_optional()))

    def resolved(self, config: PyOpenColorIO.Config) -> Outcome[PyOpenColorIO.ColorSpace]:
        """Resolves this working space against `config`, matching `interop_id` before canonical name fallback, or `INVALID_SPACE` fault."""
        by_interop = option.of_optional(self.interop_id).bind(lambda identifier: interop_space(config, identifier))
        return by_interop.or_else_with(lambda: option.of_optional(config.getColorSpace(self.name))).to_result_with(
            lambda: Fault.of(RasterReason.INVALID_SPACE, config.getName() or config, member=self.interop_id or self.name)
        )

    def space_name(self, config: PyOpenColorIO.Config) -> Outcome[str]:
        """Returns the resolved canonical OCIO colorspace name in `config`, or `INVALID_SPACE` fault."""
        return self.resolved(config).map(PyOpenColorIO.ColorSpace.getName)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COLOR_SPACES]


def color_space(config: PyOpenColorIO.Config, space: WorkingSpace | str, /, *, context: PyOpenColorIO.Context | None = None) -> Outcome[PyOpenColorIO.ColorSpace]:
    """Resolves a stored working space or an OCIO name, role, alias, or fallback interop ID."""
    match space:
        case WorkingSpace():
            return space.resolved(config)
        case str():
            name = space if context is None else context.resolveStringVar(space)
            return named_space(config, name).to_result_with(lambda: Fault.of(RasterReason.INVALID_SPACE, config.getName() or config, member=name))


def hdr(space: PyOpenColorIO.ColorSpace) -> bool:
    """Whether a display colorspace's OCIO encoding is hdr-video or edr-video."""
    return space.getEncoding() in {"hdr-video", "edr-video"}


def pq(space: PyOpenColorIO.ColorSpace) -> bool:
    """Whether a display colorspace's interop ID names absolute PQ luminance."""
    return space.getInteropID().rpartition(":")[2].startswith("pq_")


# --- [TRANSFORMS]


def curve_transform(lut: NDArray[numpy.float32], *, hue: PyOpenColorIO.Lut1DHueAdjust = PyOpenColorIO.HUE_NONE) -> Outcome[PyOpenColorIO.Lut1DTransform]:
    """Builds a half-domain 1D OCIO LUT with linear tangent extrapolation outside `[0, 1]` for finite master or RGB curves. Infinite inputs saturate to the half range and NaN samples use zero."""
    match lut.shape:
        case (size,) | (size, 3) if size >= 2 and bool(numpy.isfinite(lut).all()):
            samples = numpy.broadcast_to(lut.reshape(size, -1), (size, 3))
            interpolate = make_interp_spline(numpy.linspace(0.0, 1.0, size), samples, k=1, axis=0, check_finite=False)
            half = numpy.arange(numpy.iinfo(numpy.uint16).max + 1, dtype=numpy.uint16).view(numpy.float16)
            domain = numpy.nan_to_num(half, copy=False)
            limit = numpy.finfo(numpy.float32).max
            table = PyOpenColorIO.Lut1DTransform(length=half.size, inputHalfDomain=True, hueAdjust=hue)
            table.setData(interpolate(domain).clip(-limit, limit).astype(numpy.float32).ravel())
            return Ok(table)
        case shape:
            return Error(Fault.of(RasterReason.SHAPE_MISMATCH, curve_transform, shape, member="finite curve with at least two RGB triplets or scalar samples"))


def bracketed(
    config: PyOpenColorIO.Config, target: WorkingSpace | str, operation: PyOpenColorIO.Transform, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
) -> Outcome[PyOpenColorIO.GroupTransform]:
    """Returns `operation` run in `target` bracketed by conversions from and back to `working`."""
    return combined(color_space(config, working).map(PyOpenColorIO.ColorSpace.getName), color_space(config, target).map(PyOpenColorIO.ColorSpace.getName)).map(
        lambda outside, inside: PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=outside, dst=inside), operation, PyOpenColorIO.ColorSpaceTransform(src=inside, dst=outside)])
    )


def xyz(config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[PyOpenColorIO.Transform]:
    """Returns `working` conversion to CIE XYZ D65 through OCIO interchange roles, or `INVALID_SPACE` fault."""
    return color_space(config, working).map(xyz_transform)


def xyz_transform(space: PyOpenColorIO.ColorSpace) -> PyOpenColorIO.Transform:
    name = space.getName()
    if space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_DISPLAY:
        return PyOpenColorIO.ColorSpaceTransform(src=name, dst=PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY)
    return PyOpenColorIO.GroupTransform([
        PyOpenColorIO.ColorSpaceTransform(src=name, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE),
        PyOpenColorIO.BuiltinTransform(style="UTILITY - ACES-AP0_to_CIE-XYZ-D65_BFD"),
    ])


def matrix(values: NDArray[numpy.float64]) -> PyOpenColorIO.MatrixTransform:
    """Returns OCIO transform of 3 by 3 color matrix, alpha passed through."""
    return PyOpenColorIO.MatrixTransform(matrix=block_diag(values, [1.0]).ravel().tolist())


def lin_to_log() -> PyOpenColorIO.LogCameraTransform:
    """Returns OCIO 2.5's `GradingStyle.GRADING_LIN` stop axis as a forward `LogCameraTransform`."""
    lin_break, shift = grading_lin_parameters()
    slope = 1.0 / (GRAY + shift)
    return PyOpenColorIO.LogCameraTransform(linSideBreak=[lin_break] * 3, linSideSlope=[slope] * 3, linSideOffset=[shift * slope] * 3)


@cache
def grading_lin_parameters() -> tuple[float, float]:
    """Derives `(lin_side_break, lin_shift)` directly from OCIO 2.5 `GradingStyle.GRADING_LIN`."""
    raw = PyOpenColorIO.Config.CreateRaw()

    def probe(value: numpy.float32, stops: float) -> float:
        curve = PyOpenColorIO.GradingBSplineCurve([coordinate for stop in (-7.0, 0.0, 7.0) for coordinate in (stop, stop + stops)])
        transform = PyOpenColorIO.GradingRGBCurveTransform(PyOpenColorIO.GradingStyle.GRADING_LIN)
        transform.setValue(PyOpenColorIO.GradingRGBCurve(master=curve))
        return raw.getProcessor(transform).getDefaultCPUProcessor().applyRGB([float(value)] * 3)[0]

    above = numpy.float32(0.005)
    shift = probe(above, 1.0) - 2.0 * float(above)
    delta = 0.01
    return probe(numpy.float32(0.0), delta) / (delta * math.log(2.0)) - shift, shift


def first_transform[T: PyOpenColorIO.Transform](kind: type[T], transform: PyOpenColorIO.Transform, /) -> Option[T]:
    """Finds the first transform of `kind` in depth-first order, descending into groups and matching only their leaves."""
    return option.of_optional(next((stage for stage in _stages(transform) if isinstance(stage, kind)), None))


def _stages(transform: PyOpenColorIO.Transform) -> Iterable[PyOpenColorIO.Transform]:
    return chain.from_iterable(map(_stages, transform)) if isinstance(transform, PyOpenColorIO.GroupTransform) else (transform,)


# --- [PROCESSORS]


def ocio_call[**P, T](call: Callable[P, T], subject: object, *args: P.args, **kwargs: P.kwargs) -> Outcome[T]:
    """Returns the value of one OCIO call, or `FAILED` fault naming `subject` for either OCIO exception class."""
    try:
        return Ok(call(*args, **kwargs))
    except (PyOpenColorIO.Exception, PyOpenColorIO.ExceptionMissingFile) as error:
        return Error(Fault.of(Reason.FAILED, subject, error))


def processor(
    config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform, *, direction: PyOpenColorIO.TransformDirection = PyOpenColorIO.TRANSFORM_DIR_FORWARD, context: PyOpenColorIO.Context | None = None
) -> Outcome[PyOpenColorIO.Processor]:
    """Compiles inline LUTs on isolated configs. OCIO cache keys omit interior table samples."""
    embedded = any(isinstance(stage, PyOpenColorIO.Lut1DTransform | PyOpenColorIO.Lut3DTransform) for stage in _stages(transform))
    compiler = deepcopy(config) if embedded else config
    return ocio_call(compiler.getProcessor, type(transform), compiler.getCurrentContext() if context is None else context, transform, direction)


def optimized_group(built: PyOpenColorIO.Processor) -> PyOpenColorIO.GroupTransform:
    """Returns the default-optimized transform sequence of a compiled OCIO processor."""
    return built.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform()


def space_processor(config: PyOpenColorIO.Config, source: WorkingSpace | str, target: WorkingSpace | str, /, *, context: PyOpenColorIO.Context | None = None) -> Outcome[PyOpenColorIO.CPUProcessor]:
    """Compiles a conversion between colorspaces with the supplied context."""
    active = config.getCurrentContext() if context is None else context
    return (
        combined(color_space(config, source, context=active), color_space(config, target, context=active))
        .bind(lambda origin, end: ocio_call(config.getProcessor, (source, target), active, origin, end))
        .map(PyOpenColorIO.Processor.getDefaultCPUProcessor)
    )


def converted(
    config: PyOpenColorIO.Config,
    transform: PyOpenColorIO.Transform | WorkingSpace,
    values: NDArray[numpy.float32],
    *,
    working: WorkingSpace | str | None = None,
    context: PyOpenColorIO.Context | None = None,
) -> Outcome[NDArray[numpy.float32]]:
    """Applies `transform` (or converts from `working` to target `WorkingSpace`) on associated colors through its CPU processor."""
    match transform, working:
        case WorkingSpace(name=name), None:
            return Error(Fault.of(RasterReason.INVALID_SPACE, name, member="source working space"))
        case WorkingSpace() as target, source:
            return space_processor(config, source, target, context=context).map(lambda cpu: applied(cpu, values))
        case operation, None:
            grounded = Ok(operation)
        case operation, source:
            grounded = color_space(config, source, context=context).map(lambda space: grounded_transform(operation, space.getName()))
    return grounded.bind(lambda operation: processor(config, operation, context=context)).map(lambda built: applied(built.getDefaultCPUProcessor(), values))


def grounded_transform(transform: PyOpenColorIO.Transform, space_name: str) -> PyOpenColorIO.Transform:
    """Fills an empty `src` on a `ColorSpaceTransform` or `DisplayViewTransform` with `space_name`, leaving other transforms unchanged."""
    match transform:
        case PyOpenColorIO.ColorSpaceTransform() | PyOpenColorIO.DisplayViewTransform() if not transform.getSrc():
            grounded = deepcopy(transform)
            grounded.setSrc(space_name)
            return grounded
        case _:
            return transform


# --- [BASES]


def basis(config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float64]]:
    """Returns linear RGB-to-XYZ D65 matrix of explicit `working`, or `INVALID_SPACE`, `FAILED`, and `INVALID` faults."""
    return xyz(config, working).bind(partial(linear_basis, config, working))


def linear_basis(config: PyOpenColorIO.Config, working: WorkingSpace | str, transform: PyOpenColorIO.Transform) -> Outcome[NDArray[numpy.float64]]:
    def held(group: PyOpenColorIO.GroupTransform) -> Outcome[NDArray[numpy.float64]]:
        match tuple(group):
            case ():
                return Ok(numpy.eye(3))
            case (PyOpenColorIO.MatrixTransform() as op,) if not any(op.getOffset()) and numpy.isfinite(values := numpy.asarray(op.getMatrix(), dtype=numpy.float64).reshape(4, 4)[:3, :3]).all():
                return Ok(values)
            case _:
                return Error(Fault.of(Reason.INVALID, working, group, member="linear RGB geometry"))

    return processor(config, transform).map(optimized_group).bind(held)


def rendering_basis(config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float64]]:
    """Returns the RGB-to-XYZ basis of `working` when its primaries hold positive luminance and one white sign with an invertible white-normalized matrix."""

    @numpy.errstate(all="ignore")
    def invertible(values: NDArray[numpy.float64]) -> bool:
        sums = values.sum(axis=0)
        normalized = values / sums
        finite = numpy.isfinite([sums.sum(), *values.sum(axis=1), *normalized.flat]).all()
        return bool((values[1] > 0.0).all() and abs(numpy.sign(sums).sum()) == sums.size and finite and abs(numpy.linalg.slogdet(normalized).sign) == 1.0)

    return basis(config, working).filter_with(invertible, lambda values: Fault.of(Reason.INVALID, working, values, member="positive luminance and invertible white-normalized RGB geometry"))


def luma(config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float64]]:
    """Returns luminance coefficients (the Y row of the RGB-to-XYZ D65 matrix) of explicit `working`."""
    return basis(config, working).map(lambda values: values[1])


def chromaticities(config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float64]]:
    """Returns float64 CIE xy rows of red, green, blue, and white for `working`."""
    probes = numpy.vstack((numpy.eye(3, dtype=numpy.float32), numpy.ones((1, 3), dtype=numpy.float32)))
    return xyz(config, working).bind(lambda tx: converted(config, tx, probes)).map(coordinates)


def rgb(config: PyOpenColorIO.Config, working: WorkingSpace | str, tristimulus: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
    """Returns linear RGB rows in `working` of XYZ `tristimulus` rows, or `FAILED` fault for a singular basis."""

    @catch(exception=numpy.linalg.LinAlgError)
    def solved(values: NDArray[numpy.float64]) -> NDArray[numpy.float64]:
        return numpy.asarray(numpy.linalg.solve(values, tristimulus.reshape(-1, 3).T).T.reshape(tristimulus.shape), dtype=numpy.float64)

    return basis(config, working).bind(lambda values: solved(values).map_error(partial(Fault.of, Reason.FAILED, working)))


def matching(config: PyOpenColorIO.Config, working: WorkingSpace | str, tristimulus: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
    """Returns signed RGB matching weights of observer `tristimulus` rows in `working`, each channel integrating to one."""

    @numpy.errstate(all="ignore")
    def normalized(weights: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        integral = weights.sum(axis=0)
        held = numpy.isfinite(weights).all() and numpy.isfinite(integral).all() and (integral != 0.0).all()
        return Ok(weights / integral) if held else Error(Fault.of(Reason.INVALID, working, integral, member="finite spectral weights with nonzero finite RGB integrals"))

    return rgb(config, working, tristimulus).bind(normalized)


def interop_space(config: PyOpenColorIO.Config, identifier: str, /) -> Option[PyOpenColorIO.ColorSpace]:
    """Resolves a declared Color Interop ID using the preferred OCIO alias or a unique matching space."""
    standard = identifier.removeprefix("blender:")
    identities = {identifier, standard, f"blender:{standard}"} if ":" not in standard else {identifier}

    def declared() -> Option[PyOpenColorIO.ColorSpace]:
        matches = tuple(space for space in config.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL) if space.getInteropID() in identities)
        match tuple(space for space in matches if space.getInteropID() == identifier) or matches:
            case (unique,):
                return Some(unique)
            case _:
                return NOTHING

    match identifier:
        case "" | "NONE":
            return NOTHING
        case _:
            return (
                option
                .of_optional(config.getColorSpace(identifier))
                .filter(lambda space: space.getInteropID() in identities)
                .or_else_with(lambda: option.of_optional(config.getColorSpace(standard)).filter(lambda space: space.getInteropID() in identities))
                .or_else_with(declared)
            )


def named_space(config: PyOpenColorIO.Config, name: str, /, *, interop_id: str | None = None) -> Option[PyOpenColorIO.ColorSpace]:
    """Resolves a native OCIO name, alias or role, falling back to an explicit interoperability ID."""
    return option.of_optional(config.getColorSpace(name)).or_else_with(lambda: interop_space(config, name if interop_id is None else interop_id))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "GRAY",
    "REC709_SCENE",
    "Stops",
    "WorkingSpace",
    "basis",
    "bracketed",
    "chromaticities",
    "color_space",
    "converted",
    "curve_transform",
    "first_transform",
    "hdr",
    "interop_space",
    "lin_to_log",
    "luma",
    "matching",
    "matrix",
    "named_space",
    "ocio_call",
    "optimized_group",
    "pq",
    "processor",
    "rendering_basis",
    "rgb",
    "space_processor",
    "xyz",
]
