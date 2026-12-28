"""Display viewing pipelines and image-file color conversion across OCIO configurations."""

from functools import partial
from itertools import chain
import math
from typing import override, Self

from expression import fst, NOTHING, Ok, Option, option, Some
from expression.collections import Seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.rasters.color.colorimetry import bradford_matrix, Rgb, WhitePoint
from rasm.rasters.color.processors import basis, called, color_space, curve_transform, matrix, optimized_group, processor, Stops, WorkingSpace
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Name, NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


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

    def luma(self, config: PyOpenColorIO.Config, working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[NDArray[numpy.float64]]:
        """Returns the luminance coefficients of `working` seen under the view's white balance."""
        white = self.white_balance
        return basis(config, working).map(lambda matrix: matrix[1] if white is None else bradford_matrix(white.xyz, matrix.sum(axis=1))[1] @ matrix)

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
        return combined(self._curves(), viewing).bind(lambda stages, native: processor(PyOpenColorIO.Config.CreateRaw(), PyOpenColorIO.GroupTransform([*stages, native.createGroupTransform()])))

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
            return combined(self.curve_processor(), self._processor(config, source, curves=False)).map(
                lambda curve, view: applied(view.getDefaultCPUProcessor(), applied(curve.getDefaultCPUProcessor(), values, straight=True))
            )
        return self._processor(config, source).map(lambda built: applied(built.getDefaultCPUProcessor(), values))

    def image(self, config: PyOpenColorIO.Config, values: NDArray[numpy.float32], working: WorkingSpace | str = PyOpenColorIO.ROLE_SCENE_LINEAR) -> Outcome[ImageFile]:
        """Forms and tags color images with the view space, retaining the original tag for data images."""

        def tagged(source: PyOpenColorIO.ColorSpace) -> Outcome[ImageFile]:
            target = Some(source) if source.isData() else self.colorspace(config)
            return combined(self._form(config, values, source), target.to_result_with(lambda: Fault.of(Reason.ABSENT, config.getName() or config, member=f"{self.display}/{self.view}"))).map(
                lambda pixels, colorspace: ImageFile(pixels=pixels, colorspace=colorspace.getName())
            )

        return color_space(config, working).bind(tagged)


# --- [OPERATIONS] -----------------------------------------------------------------------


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DisplayView", "captured_scene_source", "converted_image"]
