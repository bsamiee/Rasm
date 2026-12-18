"""Display formation, colorspace transforms and readings, and RGB geometry."""

from collections.abc import Callable
from itertools import chain
from typing import Annotated, Final, Self

from expression import Error, fst, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import Block, Seq
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy.linalg import block_diag

from rasm.records import accumulated, combined, Fault, Name, NonNegative, Outcome, paired, Reason

from ..files.buffers import applied
from ..files.images import ImageFile

# --- [TYPES] ----------------------------------------------------------------------------

type Stops = Annotated[float, msgspec.Meta(ge=-float(numpy.finfo(numpy.float32).maxexp), le=float(numpy.finfo(numpy.float32).maxexp))]

# --- [CONSTANTS] ------------------------------------------------------------------------

GRAY: Final = 0.18
REC709_SCENE: Final = "lin_rec709_scene"

# --- [MODELS] ---------------------------------------------------------------------------


class DisplayView(msgspec.Struct, frozen=True, kw_only=True):
    """Scene-linear formation through OCIO's viewing pipeline: exposure, look, display view, and display gamma, an absent looks override keeping the view's own looks."""

    display: Name
    view: Name
    looks_override: str | None = None
    exposure: Stops = 0.0
    gamma: NonNegative = 1.0

    @classmethod
    def for_encoding(cls, config: PyOpenColorIO.Config, display: str, view: Option[str] = NOTHING) -> Outcome[Option[tuple[Self, PyOpenColorIO.Processor]]]:
        """Returns first lookless matrix-only scene view with its processor, absent when none qualifies."""
        return accumulated(
            paired(processor(config, request).map(lambda built: built.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform()), Ok(candidate), candidate.processor(config))
            for candidate in (cls(display=display, view=name) for name in view.to_list() or config.getViews(display))
            for native in option.of_optional(config.getViewTransform(config.getDisplayViewTransformName(display, candidate.view))).to_list()
            if native.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_SCENE and not config.getDisplayViewLooks(display, candidate.view)
            for space in candidate.colorspace(config).to_list()
            if space.getReferenceSpaceType() == PyOpenColorIO.REFERENCE_SPACE_DISPLAY and not space.isData()
            for request in Seq
            .of_iterable(((PyOpenColorIO.VIEWTRANSFORM_DIR_FROM_REFERENCE, PyOpenColorIO.TRANSFORM_DIR_FORWARD), (PyOpenColorIO.VIEWTRANSFORM_DIR_TO_REFERENCE, PyOpenColorIO.TRANSFORM_DIR_INVERSE)))
            .try_pick(lambda side: option.of_optional(native.getTransform(side[0])).map(lambda source: PyOpenColorIO.GroupTransform([source], direction=side[1])))
            .to_list()
        ).map(lambda found: Block.of_seq((candidate, built) for operations, candidate, built in found if all(isinstance(op, PyOpenColorIO.MatrixTransform) for op in operations)).try_head())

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

    def processor(self, config: PyOpenColorIO.Config, source: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[PyOpenColorIO.Processor]:
        """Returns the viewing pipeline processor from `source`, or `FAILED` fault."""
        built = PyOpenColorIO.LegacyViewingPipeline()
        built.setDisplayViewTransform(PyOpenColorIO.DisplayViewTransform(src=source, display=self.display, view=self.view))
        built.setLooksOverrideEnabled(self.looks_override is not None)
        built.setLooksOverride(self.looks_override or "")
        built.setLinearCC(PyOpenColorIO.MatrixTransform.Scale([2.0**self.exposure] * 3 + [1.0]))
        built.setDisplayCC(PyOpenColorIO.ExponentTransform([self.inverse_gamma] * 3 + [1.0]) if self.gamma != 1.0 else PyOpenColorIO.GroupTransform())
        return called(built.getProcessor, self, config)

    def form(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], source: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float32]]:
        """Returns associated display colors of associated `values` in `source`."""
        return self.processor(config, source).map(lambda built: applied(built.getDefaultCPUProcessor(), values))

    def image(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], source: str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[ImageFile]:
        """Returns associated `values` in `source` formed into an image tagged with the view colorspace."""
        return combined(
            lambda pixels, colorspace: ImageFile(pixels=pixels, colorspace=colorspace),
            self.form(config, values, source),
            self.colorspace(config).map(PyOpenColorIO.ColorSpace.getName).to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"{self.display}/{self.view}")),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TRANSFORMS]


def bracketed(space: str, operation: PyOpenColorIO.Transform) -> PyOpenColorIO.GroupTransform:
    """Returns `operation` run in `space` between scene-linear conversions."""
    return PyOpenColorIO.GroupTransform([
        PyOpenColorIO.ColorSpaceTransform(src=PyOpenColorIO.ROLE_SCENE_LINEAR, dst=space),
        operation,
        PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_SCENE_LINEAR),
    ])


def xyz(config: PyOpenColorIO.Config, space: str) -> PyOpenColorIO.Transform:
    """Returns `space` conversion to CIE XYZ D65 through interchange roles."""
    match option.of_optional(config.getColorSpace(space)).map(PyOpenColorIO.ColorSpace.getReferenceSpaceType):
        case Some(PyOpenColorIO.REFERENCE_SPACE_DISPLAY):
            return PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY)
        case _:
            return PyOpenColorIO.GroupTransform([
                PyOpenColorIO.ColorSpaceTransform(src=space, dst=PyOpenColorIO.ROLE_INTERCHANGE_SCENE),
                PyOpenColorIO.BuiltinTransform(style="UTILITY - ACES-AP0_to_CIE-XYZ-D65_BFD"),
            ])


def matrix(values: NDArray[numpy.float64]) -> PyOpenColorIO.MatrixTransform:
    """Returns OCIO transform of 3 by 3 color matrix, alpha passed through."""
    return PyOpenColorIO.MatrixTransform(matrix=block_diag(values, [1.0]).ravel().tolist())


def lin_to_log() -> PyOpenColorIO.LogCameraTransform:
    """Returns OCIO's GRADING_LIN stop axis as a forward log camera transform."""
    shift = -0.000157849851665374
    slope = 1.0 / (GRAY + shift)
    return PyOpenColorIO.LogCameraTransform(linSideBreak=[0.0041318374739483946] * 3, linSideSlope=[slope] * 3, linSideOffset=[shift * slope] * 3)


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


def converted(config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform, values: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
    """Applies `transform` to associated colors through its CPU processor, or `FAILED` fault."""
    return processor(config, transform).map(lambda built: applied(built.getDefaultCPUProcessor(), values))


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


def basis(config: PyOpenColorIO.Config, space: str) -> Outcome[NDArray[numpy.float64]]:
    """Returns linear RGB-to-XYZ D65 matrix of `space`, or `FAILED` and `INVALID` faults."""

    def held(group: PyOpenColorIO.GroupTransform) -> Outcome[NDArray[numpy.float64]]:
        match tuple(group):
            case ():
                return Ok(numpy.eye(3))
            case (PyOpenColorIO.MatrixTransform() as op,) if not any(op.getOffset()) and numpy.isfinite(values := numpy.asarray(op.getMatrix(), dtype=numpy.float64).reshape(4, 4)[:3, :3]).all():
                return Ok(values)
            case _:
                return Error(Fault.of(Reason.INVALID, space, group, member="linear RGB geometry"))

    return processor(config, xyz(config, space)).map(lambda built: built.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform()).bind(held)


def rendering_basis(config: PyOpenColorIO.Config, space: str) -> Outcome[NDArray[numpy.float64]]:
    """Returns the RGB-to-XYZ basis of `space` when its primaries hold positive luminance and one white sign with an invertible white-normalized matrix, else `FAILED` or `INVALID` fault."""

    @numpy.errstate(all="ignore")
    def invertible(values: NDArray[numpy.float64]) -> bool:
        sums = values.sum(axis=0)
        normalized = values / sums
        finite = numpy.isfinite([sums.sum(), *values.sum(axis=1), *normalized.flat]).all()
        return bool((values[1] > 0.0).all() and abs(numpy.sign(sums).sum()) == sums.size and finite and abs(numpy.linalg.slogdet(normalized).sign) == 1.0)

    return basis(config, space).filter_with(invertible, lambda values: Fault.of(Reason.INVALID, space, values, member="positive luminance and invertible white-normalized RGB geometry"))


def luma(config: PyOpenColorIO.Config) -> Outcome[NDArray[numpy.float64]]:
    """Returns scene-linear luminance coefficients, the Y row of its RGB-to-XYZ matrix, or `FAILED` and `INVALID` faults."""
    return basis(config, PyOpenColorIO.ROLE_SCENE_LINEAR).map(lambda matrix: matrix[1])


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
    "basis",
    "bracketed",
    "called",
    "captured_scene_source",
    "converted",
    "converted_image",
    "hdr",
    "lin_to_log",
    "luma",
    "matrix",
    "pq",
    "processor",
    "rendering_basis",
    "staged",
    "xyz",
]
