"""Explicit OCIO 2.5 working spaces, display viewing pipelines with white balance and tone curves, colorspace transforms, and linear RGB geometry."""

from collections.abc import Callable
from functools import cache, partial
from itertools import chain
import math
from typing import Annotated, Final, override, Self

from expression import Error, fst, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import Block, Seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.linalg import block_diag

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Name, NonNegative

from ..errors import ImagingReason
from ..files.buffers import applied
from ..files.images import ImageFile
from .colorimetry import bradford_matrix, coordinates, WhitePoint

# --- [TYPES] ----------------------------------------------------------------------------

type Stops = Annotated[float, msgspec.Meta(ge=-float(numpy.finfo(numpy.float32).maxexp), le=float(numpy.finfo(numpy.float32).maxexp))]

# --- [CONSTANTS] ------------------------------------------------------------------------

GRAY: Final = 0.18
REC709_SCENE: Final = "lin_rec709_scene"

# --- [MODELS] ---------------------------------------------------------------------------


class WorkingSpace(msgspec.Struct, frozen=True, kw_only=True):
    """Explicit linear working colorspace resolved via OCIO 2.5 `ColorSpace.getInteropID()` first with canonical name fallback."""

    name: Name
    interop_id: str | None = None

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, space: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[Self]:
        """Resolves `space` (by interop ID first, then canonical name/alias/role) into a `WorkingSpace`, or `INVALID_SPACE` fault."""
        return color_space(config, space).map(lambda cs: cls(name=cs.getName(), interop_id=Some(cs.getInteropID()).filter(bool).to_optional()))

    def resolved(self, config: PyOpenColorIO.Config) -> Outcome[PyOpenColorIO.ColorSpace]:
        """Resolves this working space against `config`, matching `interop_id` before canonical name fallback, or `INVALID_SPACE` fault."""
        by_interop = option.of_optional(self.interop_id).filter(bool).bind(lambda identifier: lookup_by_interop(config, identifier))
        return by_interop.or_else_with(lambda: option.of_optional(config.getColorSpace(self.name))).to_result_with(
            lambda: Fault.of(ImagingReason.INVALID_SPACE, config.getName() or config, member=self.interop_id or self.name)
        )

    def space_name(self, config: PyOpenColorIO.Config) -> Outcome[str]:
        """Returns the resolved canonical OCIO colorspace name in `config`, or `INVALID_SPACE` fault."""
        return self.resolved(config).map(PyOpenColorIO.ColorSpace.getName)


class DisplayView(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Scene-linear formation through Blender 5.4 / OCIO viewing order: Bradford white balance, exposure, optional curve LUT, look, display view, and display gamma."""

    display: Name
    view: Name
    looks_override: str | None = None
    exposure: Stops = 0.0
    gamma: NonNegative = 1.0
    white_balance: WhitePoint | None = None
    curve_lut: NDArray[numpy.float32] | None = None

    def __post_init__(self) -> None:
        """Marks an attached `curve_lut` array read-only."""
        if self.curve_lut is not None:
            self.curve_lut.setflags(write=False)

    @override
    def __eq__(self, other: object) -> bool:
        """Compares every scalar field and elementwise `curve_lut` equality."""
        if not isinstance(other, DisplayView):
            return NotImplemented
        same_scalars = (self.display, self.view, self.looks_override, self.exposure, self.gamma, self.white_balance) == (
            other.display,
            other.view,
            other.looks_override,
            other.exposure,
            other.gamma,
            other.white_balance,
        )
        if not same_scalars:
            return False
        if self.curve_lut is None or other.curve_lut is None:
            return self.curve_lut is other.curve_lut
        return numpy.array_equal(self.curve_lut, other.curve_lut)

    @override
    def __hash__(self) -> int:
        """Hashes scalar fields together with `curve_lut` shape and raw bytes."""
        lut_key = None if self.curve_lut is None else (self.curve_lut.shape, self.curve_lut.tobytes())
        return hash((self.display, self.view, self.looks_override, self.exposure, self.gamma, self.white_balance, lut_key))

    @classmethod
    def for_encoding(
        cls, config: PyOpenColorIO.Config, display: str, view: Option[str] = NOTHING, *, working: WorkingSpace | str | None = None
    ) -> Outcome[Option[tuple[Self, PyOpenColorIO.Processor]]]:
        """Returns first lookless matrix-only scene view with its processor, absent when none qualifies."""
        target_working = Ok(working) if working is not None else WorkingSpace.of(config)
        return target_working.bind(
            lambda resolved_working: accumulated(
                paired(
                    processor(config, request).map(lambda built: built.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform()),
                    Ok(candidate),
                    candidate.processor(config, resolved_working),
                )
                for candidate in (cls(display=display, view=name) for name in view.to_list() or config.getViews(display))
                for native in option.of_optional(config.getViewTransform(config.getDisplayViewTransformName(display, candidate.view))).to_list()
                if native.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE and not config.getDisplayViewLooks(display, candidate.view)
                for space in candidate.colorspace(config).to_list()
                if space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_DISPLAY and not space.isData()
                for request in Seq
                .of_iterable((
                    (PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE, PyOpenColorIO.TRANSFORM_DIR_FORWARD),
                    (PyOpenColorIO.VIEWTRANSFORM_DIR_TO_REFERENCE, PyOpenColorIO.TRANSFORM_DIR_INVERSE),
                ))
                .try_pick(lambda side: option.of_optional(native.getTransform(side[0])).map(lambda source: PyOpenColorIO.GroupTransform([source], direction=side[1])))
                .to_list()
            ).map(lambda found: Block.of_seq((candidate, built) for operations, candidate, built in found if all(isinstance(op, PyOpenColorIO.MatrixTransform) for op in operations)).try_head())
        )

    @classmethod
    def encoding(cls, config: PyOpenColorIO.Config, display: str) -> Outcome[str]:
        """Returns the colorspace name of a display's first lookless matrix-only scene view in native view order."""
        return cls.for_encoding(config, display).bind(
            lambda choice: (
                choice
                .map(fst)
                .bind(lambda view: view.colorspace(config))
                .map(PyOpenColorIO.ColorSpace.getName)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"display encoding {display}"))
            )
        )

    @classmethod
    def data(cls, config: PyOpenColorIO.Config, display: str) -> Option[Self]:
        """Returns the display's first view whose colorspace holds data, passing values through unformed, absent when the display offers none."""
        return Seq.of_iterable(config.getViews(display)).try_pick(
            lambda name: Some(cls(display=display, view=name)).filter(lambda view: view.colorspace(config).filter(PyOpenColorIO.ColorSpace.isData).is_some())
        )

    @property
    def inverse_gamma(self) -> float:
        """Exponent of the display gamma, a zero gamma held at the smallest float32 step."""
        return 1.0 / max(self.gamma, float(numpy.spacing(numpy.float32(1))))

    def exposed(self, stops: float, /) -> Self:
        """Returns the view brightened by `stops` beyond its own exposure."""
        return msgspec.structs.replace(self, exposure=self.exposure + stops)

    def colorspace(self, config: PyOpenColorIO.Config) -> Option[PyOpenColorIO.ColorSpace]:
        """Returns view colorspace, resolving shared view display-name token."""
        name = config.getDisplayViewColorSpaceName(self.display, self.view)
        return option.of_optional(config.getColorSpace(self.display if name == PyOpenColorIO.OCIO_VIEW_USE_DISPLAY_NAME else name))

    def display_colorspace(self, config: PyOpenColorIO.Config) -> Option[PyOpenColorIO.ColorSpace]:
        """Returns the view's display colorspace, or another configured view's display colorspace for untagged output."""
        return Seq.of_iterable(
            chain((self,), (msgspec.structs.replace(self, view=name) for kind in (PyOpenColorIO.VIEW_DISPLAY_DEFINED, PyOpenColorIO.VIEW_SHARED) for name in config.getViews(kind, self.display)))
        ).try_pick(lambda view: view.colorspace(config).filter(lambda space: space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_DISPLAY and not space.isData()))

    def processor(self, config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[PyOpenColorIO.Processor]:
        """Returns the viewing pipeline processor from explicit `working` space, applying Bradford white balance and exposure before curve LUT, look, view, and gamma."""
        scale = math.exp2(self.exposure)

        def linear_stage() -> Outcome[tuple[PyOpenColorIO.Transform, ...]]:
            def balanced(wb: WhitePoint, space_basis: NDArray[numpy.float64]) -> Outcome[tuple[PyOpenColorIO.Transform, ...]]:
                adapted = bradford_matrix(wb.xyz, space_basis.sum(axis=1)) @ space_basis
                return (
                    catch(numpy.linalg.solve, exception=numpy.linalg.LinAlgError)(space_basis, adapted)
                    .map_error(partial(Fault.of, Reason.FAILED, self))
                    .map(lambda wb_matrix: (matrix(numpy.asarray(wb_matrix, dtype=numpy.float64) * scale),))
                )

            match self.white_balance, self.exposure:
                case WhitePoint() as white_point, _:
                    return basis(config, working).bind(partial(balanced, white_point))
                case None, 0.0:
                    return Ok(())
                case _:
                    return Ok((PyOpenColorIO.MatrixTransform.Scale([scale, scale, scale, 1.0]),))

        curve_stage: Outcome[tuple[PyOpenColorIO.Transform, ...]] = curve_transform(self.curve_lut).map(lambda tx: (tx,)) if self.curve_lut is not None else Ok(())

        def assembled(space_name: str, linear: tuple[PyOpenColorIO.Transform, ...], curve: tuple[PyOpenColorIO.Transform, ...]) -> Outcome[PyOpenColorIO.Processor]:
            """Composes resolved transforms in a fresh config because OCIO cache keys omit in-memory LUT samples."""
            built = PyOpenColorIO.LegacyViewingPipeline()
            built.setDisplayViewTransform(PyOpenColorIO.DisplayViewTransform(src=space_name, display=self.display, view=self.view))
            built.setLooksOverrideEnabled(self.looks_override is not None)
            built.setLooksOverride(self.looks_override or "")
            built.setDisplayCC(PyOpenColorIO.ExponentTransform([self.inverse_gamma] * 3 + [1.0]) if self.gamma != 1.0 else PyOpenColorIO.GroupTransform())
            pre_stages: tuple[PyOpenColorIO.Transform, ...] = (*linear, *curve)
            viewing = called(built.getProcessor, self, config)
            match pre_stages:
                case ():
                    return viewing
                case _:
                    compiler = PyOpenColorIO.Config.CreateRaw() if curve else config
                    return viewing.bind(lambda proc: called(compiler.getProcessor, self, PyOpenColorIO.GroupTransform([*pre_stages, proc.createGroupTransform()])))

        return joined(assembled, color_space(config, working).map(PyOpenColorIO.ColorSpace.getName), linear_stage(), curve_stage)

    def form(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float32]]:
        """Returns associated display colors of associated `values` in explicit `working` space."""
        return self.processor(config, working).map(lambda built: applied(built.getDefaultCPUProcessor(), values))

    def image(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[ImageFile]:
        """Returns associated `values` in `working` formed into an image tagged with the view colorspace."""
        return combined(
            lambda pixels, colorspace: ImageFile(pixels=pixels, colorspace=colorspace),
            self.form(config, values, working),
            self.colorspace(config).map(PyOpenColorIO.ColorSpace.getName).to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"{self.display}/{self.view}")),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RESOLUTION]


def color_space(config: PyOpenColorIO.Config, space: WorkingSpace | str, /) -> Outcome[PyOpenColorIO.ColorSpace]:
    """Resolves a stored working space or an OCIO role, name, alias, or interop ID."""
    match space:
        case WorkingSpace():
            return space.resolved(config)
        case str():
            return (
                lookup_by_interop(config, space)
                .or_else_with(lambda: option.of_optional(config.getColorSpace(space)))
                .to_result_with(lambda: Fault.of(ImagingReason.INVALID_SPACE, config.getName() or config, member=space))
            )


def lookup_by_interop(config: PyOpenColorIO.Config, identifier: str) -> Option[PyOpenColorIO.ColorSpace]:
    """Finds the first colorspace in `config` whose OCIO 2.5 `getInteropID()` matches `identifier` directly or after its namespace colon."""
    spaces = config.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL)
    named = tuple((space, held) for space in spaces if (held := space.getInteropID()))
    suffix = identifier.rpartition(":")[2]
    return option.of_optional(next((space for space, held in named if held == identifier), None)).or_else_with(
        lambda: option.of_optional(next((space for space, held in named if held.rpartition(":")[2] == suffix), None))
    )


def curve_transform(lut: NDArray[numpy.float32]) -> Outcome[PyOpenColorIO.Lut1DTransform]:
    """Builds a half-domain 1D OCIO LUT with linear tangent extrapolation outside `[0, 1]` from a finite `(N,)` master or `(N, 3)` RGB table (`N >= 2`)."""
    valid_shape = (lut.ndim == 1 or (lut.ndim == 2 and lut.shape[1] == 3)) and lut.shape[0] >= 2
    if not valid_shape or not bool(numpy.isfinite(lut).all()):
        return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, curve_transform, lut.shape, member="finite 1D (N,) or 2D (N, 3) curve_lut with N >= 2"))
    y = (numpy.repeat(lut[:, None], 3, axis=1) if lut.ndim == 1 else lut).astype(numpy.float64, copy=False)
    x_grid = numpy.linspace(0.0, 1.0, y.shape[0], dtype=numpy.float64)
    step = 1.0 / (y.shape[0] - 1)
    low_slope = (y[1] - y[0]) / step
    high_slope = (y[-1] - y[-2]) / step
    with numpy.errstate(invalid="ignore"):
        raw = numpy.arange(65536, dtype=numpy.uint16).view(numpy.float16).astype(numpy.float64)
        finite = numpy.isfinite(raw)
        safe = numpy.where(finite, raw, 0.0)

        def channel_curve(channel: int) -> NDArray[numpy.float32]:
            interpolated = numpy.interp(safe, x_grid, y[:, channel])
            extrapolated = numpy.where(safe < 0.0, y[0, channel] + low_slope[channel] * safe, numpy.where(safe > 1.0, y[-1, channel] + high_slope[channel] * (safe - 1.0), interpolated))
            return numpy.where(finite, extrapolated, raw).astype(numpy.float32)

        data = numpy.ascontiguousarray(numpy.stack(tuple(map(channel_curve, range(3))), axis=-1), dtype=numpy.float32)
    table = PyOpenColorIO.Lut1DTransform(length=65536, inputHalfDomain=True, outputRawHalfs=False)
    table.setData(data.reshape(-1))
    return Ok(table)


# --- [TRANSFORMS]


def bracketed(
    config: PyOpenColorIO.Config, target: WorkingSpace | str, operation: PyOpenColorIO.Transform, *, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR
) -> Outcome[PyOpenColorIO.GroupTransform]:
    """Returns `operation` run in `target` bracketed by conversions from and back to `working`."""
    return paired(color_space(config, working).map(PyOpenColorIO.ColorSpace.getName), color_space(config, target).map(PyOpenColorIO.ColorSpace.getName)).map(
        lambda names: PyOpenColorIO.GroupTransform([PyOpenColorIO.ColorSpaceTransform(src=names[0], dst=names[1]), operation, PyOpenColorIO.ColorSpaceTransform(src=names[1], dst=names[0])])
    )


def xyz(config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[PyOpenColorIO.Transform]:
    """Returns `working` conversion to CIE XYZ D65 through OCIO interchange roles, or `INVALID_SPACE` fault."""

    def built(space: PyOpenColorIO.ColorSpace) -> PyOpenColorIO.Transform:
        name = space.getName()
        if space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_DISPLAY:
            return PyOpenColorIO.ColorSpaceTransform(src=name, dst=PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY)
        return PyOpenColorIO.GroupTransform([
            PyOpenColorIO.ColorSpaceTransform(src=name, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE),
            PyOpenColorIO.BuiltinTransform(style="UTILITY - ACES-AP0_to_CIE-XYZ-D65_BFD"),
        ])

    return color_space(config, working).map(built)


def matrix(values: NDArray[numpy.float64]) -> PyOpenColorIO.MatrixTransform:
    """Returns OCIO transform of 3 by 3 color matrix, alpha passed through."""
    return PyOpenColorIO.MatrixTransform(matrix=block_diag(values, [1.0]).ravel().tolist())


@cache
def grading_lin_parameters() -> tuple[float, float]:
    """Derives `(lin_side_break, lin_shift)` directly from OCIO 2.5 `GradingStyle.GRADING_LIN`."""
    raw = PyOpenColorIO.Config.CreateRaw()
    plus_one = PyOpenColorIO.GradingRGBCurveTransform(PyOpenColorIO.GradingStyle.GRADING_LIN)
    plus_one.setValue(PyOpenColorIO.GradingRGBCurve(master=PyOpenColorIO.GradingBSplineCurve([-7.0, -6.0, 0.0, 1.0, 7.0, 8.0])))
    probe_above = numpy.array([[0.005, 0.005, 0.005]], dtype=numpy.float32)
    raw.getProcessor(plus_one).getDefaultCPUProcessor().applyRGB(probe_above)
    shift = float(probe_above[0, 0]) - 2.0 * float(numpy.float32(0.005))

    delta = 0.01
    tiny_shift = PyOpenColorIO.GradingRGBCurveTransform(PyOpenColorIO.GradingStyle.GRADING_LIN)
    tiny_shift.setValue(PyOpenColorIO.GradingRGBCurve(master=PyOpenColorIO.GradingBSplineCurve([-7.0, -7.0 + delta, 0.0, delta, 7.0, 7.0 + delta])))
    probe_zero = numpy.array([[0.0, 0.0, 0.0]], dtype=numpy.float32)
    raw.getProcessor(tiny_shift).getDefaultCPUProcessor().applyRGB(probe_zero)
    linear_slope = delta / float(probe_zero[0, 0])
    lin_break = 1.0 / (linear_slope * math.log(2.0)) - shift
    return lin_break, shift


def lin_to_log() -> PyOpenColorIO.LogCameraTransform:
    """Returns OCIO 2.5's `GradingStyle.GRADING_LIN` stop axis as a forward `LogCameraTransform`."""
    lin_break, shift = grading_lin_parameters()
    slope = 1.0 / (GRAY + shift)
    return PyOpenColorIO.LogCameraTransform(linSideBreak=[lin_break] * 3, linSideSlope=[slope] * 3, linSideOffset=[shift * slope] * 3)


# --- [BUILDS]


def called[**P, T](call: Callable[P, T], subject: object, *args: P.args, **kwargs: P.kwargs) -> Outcome[T]:
    """Returns the value of one OCIO call, or `FAILED` fault naming `subject` for either OCIO exception class."""
    try:
        return Ok(call(*args, **kwargs))
    except (PyOpenColorIO.Exception, PyOpenColorIO.ExceptionMissingFile) as error:
        return Error(Fault.of(Reason.FAILED, subject, error))


def processor(config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform) -> Outcome[PyOpenColorIO.Processor]:
    """Returns processor, or `FAILED` fault."""
    return called(config.getProcessor, type(transform), transform)


def converted(
    config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform | WorkingSpace, values: NDArray[numpy.float32], *, working: WorkingSpace | str | None = None
) -> Outcome[NDArray[numpy.float32]]:
    """Applies `transform` (or converts from `working` to target `WorkingSpace`) on associated colors through its CPU processor."""
    match transform:
        case WorkingSpace() as target:
            if working is None:
                return Error(Fault.of(ImagingReason.INVALID_SPACE, target.name, member="source working space"))
            return paired(color_space(config, working).map(PyOpenColorIO.ColorSpace.getName), color_space(config, target).map(PyOpenColorIO.ColorSpace.getName)).bind(
                lambda names: processor(config, PyOpenColorIO.ColorSpaceTransform(src=names[0], dst=names[1])).map(lambda built: applied(built.getDefaultCPUProcessor(), values))
            )
        case _:
            if working is None:
                return processor(config, transform).map(lambda built: applied(built.getDefaultCPUProcessor(), values))
            return (
                color_space(config, working)
                .map(PyOpenColorIO.ColorSpace.getName)
                .bind(lambda space_name: processor(config, grounded_transform(transform, space_name)).map(lambda built: applied(built.getDefaultCPUProcessor(), values)))
            )


def grounded_transform(transform: PyOpenColorIO.Transform, space_name: str) -> PyOpenColorIO.Transform:
    """Fills an empty `src` on a `ColorSpaceTransform` or `DisplayViewTransform` with `space_name`, leaving other transforms unchanged."""
    if isinstance(transform, PyOpenColorIO.ColorSpaceTransform) and not transform.getSrc():
        return PyOpenColorIO.ColorSpaceTransform(src=space_name, dst=transform.getDst(), direction=transform.getDirection())
    if isinstance(transform, PyOpenColorIO.DisplayViewTransform) and not transform.getSrc():
        return PyOpenColorIO.DisplayViewTransform(
            src=space_name, display=transform.getDisplay(), view=transform.getView(), looksBypass=transform.getLooksBypass(), dataBypass=transform.getDataBypass(), direction=transform.getDirection()
        )
    return transform


def captured_scene_source(config: PyOpenColorIO.Config, space: str) -> Outcome[Option[PyOpenColorIO.Processor]]:
    """Returns captured source-to-scene-interchange processor, absence for data, or `FAILED` faults."""
    return called(
        lambda: (
            Some(config.getProcessor(space, PyOpenColorIO.ROLE_INTERCHANGE_SCENE))
            .filter(lambda _: not config.getColorSpace(space).isData())
            .map(lambda built: PyOpenColorIO.Config.CreateRaw().getProcessor(built.createGroupTransform()).getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_NO_DYNAMIC_PROPERTIES))
        ),
        space,
    )


def converted_image(config: PyOpenColorIO.Config, target: str, file: ImageFile, *, source: Option[PyOpenColorIO.Processor]) -> Outcome[ImageFile]:
    """Converts captured color to canonical `target`, retaining captured Data unchanged and native target failures."""

    def transformed() -> ImageFile:
        match source:
            case Nothing():
                return file
            case Some() if config.getColorSpace(target).isData():
                return msgspec.structs.replace(file, colorspace=config.getCanonicalName(target))
            case Some():
                stages = [source.value.createGroupTransform(), PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_INTERCHANGE_SCENE, dst=target)]
                built = config.getProcessor(PyOpenColorIO.GroupTransform(stages)).getDefaultCPUProcessor()
                return msgspec.structs.replace(file, pixels=file.pixels if built.isNoOp() else applied(built, file.pixels), colorspace=config.getCanonicalName(target))

    return called(transformed, target)


# --- [READS]


def basis(config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float64]]:
    """Returns linear RGB-to-XYZ D65 matrix of explicit `working`, or `INVALID_SPACE`, `FAILED`, and `INVALID` faults."""

    def held(group: PyOpenColorIO.GroupTransform) -> Outcome[NDArray[numpy.float64]]:
        match tuple(group):
            case ():
                return Ok(numpy.eye(3))
            case (PyOpenColorIO.MatrixTransform() as op,) if not any(op.getOffset()) and numpy.isfinite(values := numpy.asarray(op.getMatrix(), dtype=numpy.float64).reshape(4, 4)[:3, :3]).all():
                return Ok(values)
            case _:
                return Error(Fault.of(Reason.INVALID, working, group, member="linear RGB geometry"))

    return xyz(config, working).bind(lambda tx: processor(config, tx)).map(lambda built: built.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform()).bind(held)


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
        return numpy.asarray(numpy.linalg.solve(values, tristimulus.T).T, dtype=numpy.float64)

    return basis(config, working).bind(lambda values: solved(values).map_error(partial(Fault.of, Reason.FAILED, working)))


def matching(config: PyOpenColorIO.Config, working: WorkingSpace | str, tristimulus: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
    """Returns signed RGB matching weights of observer `tristimulus` rows in `working`, each channel integrating to one."""

    @numpy.errstate(all="ignore")
    def normalized(weights: NDArray[numpy.float64]) -> Outcome[NDArray[numpy.float64]]:
        integral = weights.sum(axis=0)
        held = numpy.isfinite(weights).all() and numpy.isfinite(integral).all() and (integral != 0.0).all()
        return Ok(weights / integral) if held else Error(Fault.of(Reason.INVALID, working, integral, member="finite spectral weights with nonzero finite RGB integrals"))

    return rgb(config, working, tristimulus).bind(normalized)


def hdr(space: PyOpenColorIO.ColorSpace) -> bool:
    """Whether a display colorspace's OCIO encoding is hdr-video or edr-video."""
    return space.getEncoding() in {"hdr-video", "edr-video"}


def pq(space: PyOpenColorIO.ColorSpace) -> bool:
    """Whether a display colorspace's interop ID names absolute PQ luminance."""
    return space.getInteropID().rpartition(":")[2].startswith("pq_")


def staged[T: PyOpenColorIO.Transform](kind: type[T], transform: PyOpenColorIO.Transform, /) -> Option[T]:
    """First stage of `kind` in a transform, read depth-first through nested group transforms."""
    match transform:
        case PyOpenColorIO.GroupTransform():
            return Seq.of_iterable(transform).try_pick(lambda stage: staged(kind, stage))
        case _:
            return option.of_optional(try_downcast(kind, transform))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "GRAY",
    "REC709_SCENE",
    "DisplayView",
    "Stops",
    "WorkingSpace",
    "basis",
    "bracketed",
    "called",
    "captured_scene_source",
    "chromaticities",
    "color_space",
    "converted",
    "converted_image",
    "hdr",
    "lin_to_log",
    "luma",
    "matching",
    "matrix",
    "pq",
    "processor",
    "rendering_basis",
    "rgb",
    "staged",
    "xyz",
]
