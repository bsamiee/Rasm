"""OCIO working spaces, display transforms and linear RGB colorimetry."""

from collections.abc import Callable, Iterable
from copy import deepcopy
from functools import cache, partial
from itertools import chain
import math
from typing import Annotated, Final, override, Self

from expression import Error, fst, NOTHING, Ok, Option, option, Some
from expression.collections import Seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.interpolate import make_interp_spline
from scipy.linalg import block_diag

from rasm.records.faults import combined, Fault, joined, Outcome, paired, Reason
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
            lambda: Fault.of(ImagingReason.INVALID_SPACE, config.getName() or config, member=self.interop_id or self.name)
        )

    def space_name(self, config: PyOpenColorIO.Config) -> Outcome[str]:
        """Returns the resolved canonical OCIO colorspace name in `config`, or `INVALID_SPACE` fault."""
        return self.resolved(config).map(PyOpenColorIO.ColorSpace.getName)


class DisplayView(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Apply the curve, Bradford white balance, exposure, look, display view and gamma in Blender's viewing order."""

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
        absent: Outcome[Option[tuple[Self, PyOpenColorIO.Processor]]] = Ok(NOTHING)

        def selected(source: PyOpenColorIO.ColorSpace) -> Outcome[Option[tuple[Self, PyOpenColorIO.Processor]]]:
            candidates = (
                (candidate, operation, direction)
                for candidate in (cls(display=display, view=name) for name in view.to_list() or config.getViews(display))
                for native in option.of_optional(config.getViewTransform(config.getDisplayViewTransformName(display, candidate.view))).to_list()
                if native.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE and not config.getDisplayViewLooks(display, candidate.view)
                for space in candidate.colorspace(config).to_list()
                if space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_DISPLAY and not space.isData()
                for operation, direction in Seq
                .of_iterable((
                    (PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE, PyOpenColorIO.TRANSFORM_DIR_FORWARD),
                    (PyOpenColorIO.VIEWTRANSFORM_DIR_TO_REFERENCE, PyOpenColorIO.TRANSFORM_DIR_INVERSE),
                ))
                .try_pick(lambda side: option.of_optional(native.getTransform(side[0])).map(lambda stage: (stage, side[1])))
                .to_list()
            )

            def encoding(candidate: Self, operation: PyOpenColorIO.Transform, direction: PyOpenColorIO.TransformDirection) -> Outcome[Option[tuple[Self, PyOpenColorIO.Processor]]]:
                return (
                    processor(config, operation, direction=direction)
                    .map(optimized_group)
                    .bind(
                        lambda group: (
                            candidate._processor(config, source).map(lambda built: Some((candidate, built))) if all(isinstance(stage, PyOpenColorIO.MatrixTransform) for stage in group) else absent
                        )
                    )
                )

            return next((result for candidate in candidates if (result := encoding(*candidate)) != absent), absent)

        return color_space(config, PyOpenColorIO.ROLE_SCENE_LINEAR if working is None else working).bind(selected)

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

    def _processor(self, config: PyOpenColorIO.Config, source: PyOpenColorIO.ColorSpace, *, curves: bool = True) -> Outcome[PyOpenColorIO.Processor]:
        if source.isData():
            return processor(config, PyOpenColorIO.GroupTransform())

        scale = math.exp2(self.exposure)
        scene = PyOpenColorIO.ROLE_SCENE_LINEAR
        name = source.getName()

        def balanced(white: NDArray[numpy.float64], space_basis: NDArray[numpy.float64]) -> Outcome[PyOpenColorIO.MatrixTransform]:
            adapted = bradford_matrix(white, space_basis.sum(axis=1)) @ space_basis
            return (
                catch(numpy.linalg.solve, exception=numpy.linalg.LinAlgError)(space_basis, adapted)
                .map_error(partial(Fault.of, Reason.FAILED, self))
                .map(lambda balance: matrix(numpy.asarray(balance, dtype=numpy.float64) * scale))
            )

        def assembled(linear: PyOpenColorIO.MatrixTransform | None) -> Outcome[PyOpenColorIO.Processor]:
            prefix = () if linear is None else (PyOpenColorIO.ColorSpaceTransform(src=name, dst=scene), linear)
            gamma = () if self.gamma == 1.0 else (PyOpenColorIO.ExponentTransform([self.inverse_gamma] * 3 + [1.0]),)
            view = PyOpenColorIO.DisplayViewTransform(src=scene if prefix else name, display=self.display, view=self.view, looksBypass=self.looks_override is not None)

            def compiled(display: PyOpenColorIO.Transform) -> Outcome[PyOpenColorIO.Processor]:
                return processor(config, PyOpenColorIO.GroupTransform([*prefix, display, *gamma]))

            match self.looks_override:
                case None | "":
                    return compiled(view)
                case looks:
                    pipeline = PyOpenColorIO.LegacyViewingPipeline()
                    pipeline.setDisplayViewTransform(view)
                    pipeline.setLooksOverrideEnabled(True)
                    pipeline.setLooksOverride(looks)
                    viewing = called(pipeline.getProcessor, self, config)
                    return viewing.map(PyOpenColorIO.Processor.createGroupTransform).bind(compiled) if prefix or gamma else viewing

        correction: Outcome[PyOpenColorIO.MatrixTransform | None] = (
            basis(config, scene).bind(partial(balanced, white.xyz))
            if (white := self.white_balance) is not None
            else Ok(None if scale == 1.0 else PyOpenColorIO.MatrixTransform.Scale([scale, scale, scale, 1.0]))
        )
        viewing = correction.bind(assembled)
        if not curves or self.curve_lut is None:
            return viewing
        return joined(lambda stages, native: processor(PyOpenColorIO.Config.CreateRaw(), PyOpenColorIO.GroupTransform([*stages, native.createGroupTransform()])), self._curves(), viewing)

    def processor(self, config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[PyOpenColorIO.Processor]:
        """Compiles the configured view with white balance and exposure in scene-linear space. Data spaces pass through."""
        return color_space(config, working).bind(partial(self._processor, config))

    def form(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float32]]:
        """Returns associated display colors from `working`, preserving numeric data samples."""
        return color_space(config, working).bind(partial(self._form, config, values))

    def _form(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], source: PyOpenColorIO.ColorSpace) -> Outcome[NDArray[numpy.float32]]:
        if source.isData():
            return Ok(numpy.array(values, dtype=numpy.float32, copy=True, order="C"))
        if self.curve_lut is not None and values.shape[-1] >= 4:
            return combined(
                lambda curve, view: applied(view.getDefaultCPUProcessor(), applied(curve.getDefaultCPUProcessor(), values, straight=True)),
                self.curve_processor(),
                self._processor(config, source, curves=False),
            )
        return self._processor(config, source).map(lambda built: applied(built.getDefaultCPUProcessor(), values))

    def image(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[ImageFile]:
        """Forms and tags color images with the view space, retaining the original tag for data images."""

        def tagged(source: PyOpenColorIO.ColorSpace) -> Outcome[ImageFile]:
            target = Some(source) if source.isData() else self.colorspace(config)
            return combined(
                lambda pixels, colorspace: ImageFile(pixels=pixels, colorspace=colorspace.getName()),
                self._form(config, values, source),
                target.to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"{self.display}/{self.view}")),
            )

        return color_space(config, working).bind(tagged)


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


def processor(
    config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform, *, direction: PyOpenColorIO.TransformDirection = PyOpenColorIO.TRANSFORM_DIR_FORWARD
) -> Outcome[PyOpenColorIO.Processor]:
    """Compiles inline LUTs on isolated configs. OCIO cache keys omit interior table samples."""
    embedded = any(isinstance(stage, PyOpenColorIO.Lut1DTransform | PyOpenColorIO.Lut3DTransform) for stage in _stages(transform))
    compiler = deepcopy(config) if embedded else config
    return called(compiler.getProcessor, type(transform), transform, direction)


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

    def transformed(captured: PyOpenColorIO.Processor, space: PyOpenColorIO.ColorSpace, /) -> Outcome[ImageFile]:
        name = space.getName()
        if space.isData():
            return Ok(msgspec.structs.replace(file, colorspace=name))
        stages = [captured.createGroupTransform(), PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_INTERCHANGE_SCENE, dst=name)]
        return processor(config, PyOpenColorIO.GroupTransform(stages)).map(lambda built: file.transformed(built.getDefaultCPUProcessor(), name))

    return source.map(lambda captured: color_space(config, target).bind(partial(transformed, captured))).default_value(Ok(file))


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


def optimized_group(built: PyOpenColorIO.Processor) -> PyOpenColorIO.GroupTransform:
    return built.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform()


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


def hdr(space: PyOpenColorIO.ColorSpace) -> bool:
    """Whether a display colorspace's OCIO encoding is hdr-video or edr-video."""
    return space.getEncoding() in {"hdr-video", "edr-video"}


def pq(space: PyOpenColorIO.ColorSpace) -> bool:
    """Whether a display colorspace's interop ID names absolute PQ luminance."""
    return space.getInteropID().rpartition(":")[2].startswith("pq_")


def _stages(transform: PyOpenColorIO.Transform) -> Iterable[PyOpenColorIO.Transform]:
    return chain.from_iterable(map(_stages, transform)) if isinstance(transform, PyOpenColorIO.GroupTransform) else (transform,)


def staged[T: PyOpenColorIO.Transform](kind: type[T], transform: PyOpenColorIO.Transform, /) -> Option[T]:
    """First stage of `kind` in a transform, read depth-first through nested group transforms."""
    return option.of_optional(next((stage for stage in _stages(transform) if isinstance(stage, kind)), None))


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
