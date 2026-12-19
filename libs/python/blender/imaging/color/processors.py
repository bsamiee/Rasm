"""Explicit OCIO 2.5 working spaces, display viewing pipelines with white balance and tone curves, colorspace transforms, and linear RGB geometry."""

from collections.abc import Callable
from copy import deepcopy
from functools import cache, partial
from itertools import chain
import math
from typing import Annotated, Final, override, Self

from expression import Error, fst, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import Block, Seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.interpolate import make_interp_spline
from scipy.linalg import block_diag

from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Name, NonNegative

from ..errors import ImagingReason
from ..files.buffers import applied
from ..files.images import ImageFile
from .colorimetry import bradford_matrix, coordinates, Rgb, WhitePoint
from .identifiers import interop_space, named_space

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
        """Resolves a name, alias, role, or interop ID into a portable working space."""
        return color_space(config, space).map(lambda cs: cls(name=cs.getName(), interop_id=Some(cs.getInteropID()).filter(bool).to_optional()))

    def resolved(self, config: PyOpenColorIO.Config) -> Outcome[PyOpenColorIO.ColorSpace]:
        """Resolves this working space against `config`, matching `interop_id` before canonical name fallback, or `INVALID_SPACE` fault."""
        by_interop = option.of_optional(self.interop_id).bind(lambda identifier: interop_space(config, identifier))
        return by_interop.or_else_with(lambda: option.of_optional(config.getColorSpace(self.name))).to_result_with(
            lambda: Fault.of(ImagingReason.INVALID_SPACE, config.getName() or config, member=self.interop_id or self.name)
        )

    def space_name(self, config: PyOpenColorIO.Config) -> Outcome[str]:
        """Returns the resolved canonical OCIO colorspace name in `config`, or `INVALID_SPACE` fault."""
        return self.resolved(config).map(PyOpenColorIO.ColorSpace.getName)


class DisplayView(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Scene-linear formation through Blender 5.4 / OCIO viewing order: Optional curve LUT, Bradford white balance, exposure, look, display view, and display gamma."""

    display: Name
    view: Name
    looks_override: str | None = None
    exposure: Stops = 0.0
    gamma: NonNegative = 1.0
    white_balance: WhitePoint | None = None
    curve_levels: tuple[Rgb, Rgb] | None = None
    curve_preserves_hue: bool = False
    curve_lut: NDArray[numpy.float32] | None = None

    def __post_init__(self) -> None:
        """Marks an attached curve table read-only."""
        match self.curve_lut:
            case numpy.ndarray() as curve:
                curve.setflags(write=False)
            case None:
                pass

    @override
    def __eq__(self, other: object) -> bool:
        """Compares viewing parameters and exact curve table identity."""
        match other:
            case DisplayView():
                return self.content_key == other.content_key
            case _:
                return NotImplemented

    @override
    def __hash__(self) -> int:
        """Hashes the same viewing parameters and curve samples used for equality."""
        return hash(self.content_key)

    @property
    def content_key(self) -> tuple[object, ...]:
        """Portable viewing settings and exact curve samples in a serializable tuple."""
        return tuple((value.shape, value.tobytes()) if isinstance(value, numpy.ndarray) else value for value in msgspec.structs.astuple(self))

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

    def _curves(self) -> Outcome[tuple[PyOpenColorIO.Transform, ...]]:
        def ranged(table: PyOpenColorIO.Lut1DTransform) -> tuple[PyOpenColorIO.Transform, ...]:
            match self.curve_levels:
                case None:
                    return (table,)
                case black, white:
                    scale = 1.0 / numpy.maximum(numpy.subtract(white, black), 1e-5)
                    return (PyOpenColorIO.MatrixTransform(matrix=numpy.diag([*scale, 1.0]).ravel().tolist(), offset=[*(-scale * black), 0.0]), table)

        hue = PyOpenColorIO.HUE_DW3 if self.curve_preserves_hue else PyOpenColorIO.HUE_NONE
        return Ok(()) if self.curve_lut is None else curve_transform(self.curve_lut, hue=hue).map(ranged)

    def curve_processor(self) -> Outcome[PyOpenColorIO.Processor]:
        """Compiles the curve and its input levels without applying display color management."""
        return self._curves().bind(lambda stages: processor(PyOpenColorIO.Config.CreateRaw(), PyOpenColorIO.GroupTransform(list(stages))))

    def processor(self, config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[PyOpenColorIO.Processor]:
        """Returns the viewing pipeline processor from explicit `working` space, applying curves before Bradford white balance, exposure, look, view, and gamma."""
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

        def assembled(space_name: str, linear: tuple[PyOpenColorIO.Transform, ...], curve: tuple[PyOpenColorIO.Transform, ...]) -> Outcome[PyOpenColorIO.Processor]:
            """Composes resolved transforms in a fresh config because OCIO cache keys omit in-memory LUT samples."""
            built = PyOpenColorIO.LegacyViewingPipeline()
            built.setDisplayViewTransform(PyOpenColorIO.DisplayViewTransform(src=space_name, display=self.display, view=self.view))
            built.setLooksOverrideEnabled(self.looks_override is not None)
            built.setLooksOverride(self.looks_override or "")
            built.setDisplayCC(PyOpenColorIO.ExponentTransform([self.inverse_gamma] * 3 + [1.0]) if self.gamma != 1.0 else PyOpenColorIO.GroupTransform())
            pre_stages: tuple[PyOpenColorIO.Transform, ...] = (*curve, *linear)
            viewing = called(built.getProcessor, self, config)
            match pre_stages:
                case ():
                    return viewing
                case _:
                    compiler = PyOpenColorIO.Config.CreateRaw() if curve else config
                    return viewing.bind(lambda proc: called(compiler.getProcessor, self, PyOpenColorIO.GroupTransform([*pre_stages, proc.createGroupTransform()])))

        return joined(assembled, color_space(config, working).map(PyOpenColorIO.ColorSpace.getName), linear_stage(), self._curves())

    def form(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float32]]:
        """Returns associated display colors of associated `values` in explicit `working` space."""
        if self.curve_lut is not None and values.shape[-1] >= 4:
            return combined(
                lambda curve, view: applied(view.getDefaultCPUProcessor(), applied(curve.getDefaultCPUProcessor(), values, straight=True)),
                self.curve_processor(),
                msgspec.structs.replace(self, curve_lut=None).processor(config, working),
            )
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
    """Resolves a stored working space or an OCIO name, role, alias, or fallback interop ID."""
    match space:
        case WorkingSpace():
            return space.resolved(config)
        case str():
            return named_space(config, space).to_result_with(lambda: Fault.of(ImagingReason.INVALID_SPACE, config.getName() or config, member=space))


def space_processor(config: PyOpenColorIO.Config, source: WorkingSpace | str, target: WorkingSpace | str, /) -> Outcome[PyOpenColorIO.CPUProcessor]:
    """Compiles a conversion between resolved OCIO color spaces."""
    return (
        paired(color_space(config, source), color_space(config, target)).bind(lambda spaces: called(config.getProcessor, (source, target), *spaces)).map(PyOpenColorIO.Processor.getDefaultCPUProcessor)
    )


def curve_transform(lut: NDArray[numpy.float32], *, hue: PyOpenColorIO.Lut1DHueAdjust = PyOpenColorIO.HUE_NONE) -> Outcome[PyOpenColorIO.Lut1DTransform]:
    """Builds a half-domain 1D OCIO LUT with linear tangent extrapolation outside `[0, 1]` from a finite `(N,)` master or `(N, 3)` RGB table (`N >= 2`)."""
    match lut.shape:
        case (size,) | (size, 3) if size >= 2 and bool(numpy.isfinite(lut).all()):
            samples = numpy.broadcast_to(lut.reshape(size, -1), (size, 3))
            interpolate = make_interp_spline(numpy.linspace(0.0, 1.0, size), samples, k=1, axis=0, check_finite=False)
            half = numpy.arange(numpy.iinfo(numpy.uint16).max + 1, dtype=numpy.uint16).view(numpy.float16)
            finite = numpy.isfinite(half)
            result = numpy.full((half.size, 3), numpy.nan, dtype=numpy.float32)
            result[numpy.isposinf(half)] = numpy.inf
            result[numpy.isneginf(half)] = -numpy.inf
            result[finite] = interpolate(half[finite])
            table = PyOpenColorIO.Lut1DTransform(length=half.size, inputHalfDomain=True, hueAdjust=hue)
            table.setData(result.reshape(-1))
            return Ok(table)
        case shape:
            return Error(Fault.of(ImagingReason.SHAPE_MISMATCH, curve_transform, shape, member="finite curve with at least two RGB triplets or scalar samples"))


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
    match transform, working:
        case WorkingSpace(name=name), None:
            return Error(Fault.of(ImagingReason.INVALID_SPACE, name, member="source working space"))
        case WorkingSpace() as target, source:
            built = space_processor(config, source, target)
        case operation, None:
            built = processor(config, operation).map(PyOpenColorIO.Processor.getDefaultCPUProcessor)
        case operation, source:
            built = color_space(config, source).bind(lambda space: processor(config, grounded_transform(operation, space.getName()))).map(PyOpenColorIO.Processor.getDefaultCPUProcessor)
    return built.map(lambda cpu: applied(cpu, values))


def grounded_transform(transform: PyOpenColorIO.Transform, space_name: str) -> PyOpenColorIO.Transform:
    """Fills an empty `src` on a `ColorSpaceTransform` or `DisplayViewTransform` with `space_name`, leaving other transforms unchanged."""
    match transform:
        case PyOpenColorIO.ColorSpaceTransform() | PyOpenColorIO.DisplayViewTransform() if not transform.getSrc():
            grounded = deepcopy(transform)
            grounded.setSrc(space_name)
            return grounded
        case _:
            return transform


def captured_scene_source(config: PyOpenColorIO.Config, space: str) -> Outcome[Option[PyOpenColorIO.Processor]]:
    """Returns captured source-to-scene-interchange processor, absence for data, or `FAILED` faults."""

    def captured(resolved: PyOpenColorIO.ColorSpace) -> PyOpenColorIO.Processor:
        built = config.getProcessor(resolved.getName(), PyOpenColorIO.ROLE_INTERCHANGE_SCENE)
        return PyOpenColorIO.Config().getProcessor(built.createGroupTransform()).getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_NO_DYNAMIC_PROPERTIES)

    return color_space(config, space).bind(lambda resolved: Ok(NOTHING) if resolved.isData() else called(captured, space, resolved).map(Some))


def converted_image(config: PyOpenColorIO.Config, target: str, file: ImageFile, *, source: Option[PyOpenColorIO.Processor]) -> Outcome[ImageFile]:
    """Converts captured color to canonical `target`, retaining captured Data unchanged and native target failures."""

    def transformed(captured: PyOpenColorIO.Processor, space: PyOpenColorIO.ColorSpace, /) -> ImageFile:
        name = space.getName()
        if space.isData():
            return msgspec.structs.replace(file, colorspace=name)
        stages = [captured.createGroupTransform(), PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_INTERCHANGE_SCENE, dst=name)]
        built = config.getProcessor(PyOpenColorIO.GroupTransform(stages)).getDefaultCPUProcessor()
        return file.transformed(built, name)

    return source.map(lambda captured: color_space(config, target).bind(lambda space: called(transformed, target, captured, space))).default_value(Ok(file))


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
    "space_processor",
    "staged",
    "xyz",
]
