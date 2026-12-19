"""In-memory OCIO CPU processor cache, Blender image pixel bridge (zero temp scenes, zero temp EXRs), illumination metering, and Image Editor view policy."""

from collections.abc import Callable
import hashlib
from pathlib import Path

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.analysis.lighting import Lighting, LightingReading
from rasm.imaging.color.processors import color_space, DisplayView, processor, WorkingSpace
from rasm.imaging.files.buffers import applied, premultiplied
from rasm.imaging.files.images import ImageFile, read_file
from rasm.records import combined, Fault, Outcome, paired, Reason

from ...data.ids.images import disk_path, ImageTag, pixels, read_pixels_into, straight_alpha
from ...data.rna.paths import rooted
from .spaces import file_colorspace, OcioConfigSource, viewed

# --- [MODELS] ---------------------------------------------------------------------------


class ProcessorKey(msgspec.Struct, frozen=True, kw_only=True):
    """Cache key for a compiled viewing `PyOpenColorIO.CPUProcessor` capturing full Blender 5.4 OCIO, white balance, and curve state."""

    ocio_config_source: OcioConfigSource
    ocio_config_path: str
    working_space_interop_id: str
    display: str
    view: str
    look: str | None
    exposure: float
    gamma: float
    wb_digest: bytes
    curve_digest: bytes
    config_cache_id: str = ""
    working_name: str = ""


class SpaceTransformKey(msgspec.Struct, frozen=True, kw_only=True):
    """Cache key for a compiled colorspace-to-colorspace `PyOpenColorIO.CPUProcessor`."""

    ocio_config_source: OcioConfigSource
    ocio_config_path: str
    working_space_interop_id: str
    config_cache_id: str
    source: str
    target: str


# --- [CACHES] ---------------------------------------------------------------------------

view_processors: dict[ProcessorKey, PyOpenColorIO.CPUProcessor] = {}
space_processors: dict[SpaceTransformKey, PyOpenColorIO.CPUProcessor] = {}
lut_processor_deps: dict[str, set[ProcessorKey | SpaceTransformKey]] = {}

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PROCESSORS]


def processor_key(config: PyOpenColorIO.Config, view: DisplayView, /, *, working_name: str = "") -> ProcessorKey:
    """Derives the full Blender 5.4 processor cache key for `view` under the active blend file colorspace and OCIO config."""
    file_space = file_colorspace()
    wb_digest = hashlib.blake2b(f"{view.white_balance.temperature:.9g}:{view.white_balance.duv:.9g}".encode(), digest_size=16).digest() if view.white_balance is not None else b""
    curve_digest = hashlib.blake2b(view.curve_lut.tobytes(), digest_size=16).digest() if view.curve_lut is not None else b""
    return ProcessorKey(
        ocio_config_source=file_space.ocio_config_source,
        ocio_config_path=file_space.ocio_config_path,
        working_space_interop_id=file_space.working_space_interop_id,
        display=view.display,
        view=view.view,
        look=view.looks_override,
        exposure=view.exposure,
        gamma=view.gamma,
        wb_digest=wb_digest,
        curve_digest=curve_digest,
        config_cache_id=config.getCacheID(),
        working_name=working_name,
    )


def viewing_processor(config: PyOpenColorIO.Config, view: DisplayView, /, *, working: WorkingSpace | str | None = None, lut_paths: tuple[str, ...] = ()) -> Outcome[PyOpenColorIO.CPUProcessor]:
    """Returns a cached `PyOpenColorIO.CPUProcessor` for `view` from `working`, never mutating or copying `config`."""
    resolved_working: WorkingSpace | str = working if working is not None else file_colorspace().working

    def compiled(space_name: str) -> Outcome[PyOpenColorIO.CPUProcessor]:
        key = processor_key(config, view, working_name=space_name)
        cached = view_processors.get(key)
        if cached is not None:
            return Ok(cached)

        def store(built: PyOpenColorIO.Processor) -> PyOpenColorIO.CPUProcessor:
            cpu = built.getDefaultCPUProcessor()
            view_processors[key] = cpu
            _ = tuple(lut_processor_deps.setdefault(path, set()).add(key) for path in lut_paths)
            return cpu

        return view.processor(config, space_name).map(store)

    return color_space(config, resolved_working).map(PyOpenColorIO.ColorSpace.getName).bind(compiled)


def space_processor(config: PyOpenColorIO.Config, source: WorkingSpace | str, target: WorkingSpace | str, /, *, lut_paths: tuple[str, ...] = ()) -> Outcome[PyOpenColorIO.CPUProcessor]:
    """Returns a cached `PyOpenColorIO.CPUProcessor` converting between `source` and `target` colorspaces."""
    file_space = file_colorspace()

    def compiled(src_name: str, dst_name: str) -> Outcome[PyOpenColorIO.CPUProcessor]:
        key = SpaceTransformKey(
            ocio_config_source=file_space.ocio_config_source,
            ocio_config_path=file_space.ocio_config_path,
            working_space_interop_id=file_space.working_space_interop_id,
            config_cache_id=config.getCacheID(),
            source=src_name,
            target=dst_name,
        )
        cached = space_processors.get(key)
        if cached is not None:
            return Ok(cached)

        def store(built: PyOpenColorIO.Processor) -> PyOpenColorIO.CPUProcessor:
            cpu = built.getDefaultCPUProcessor()
            space_processors[key] = cpu
            _ = tuple(lut_processor_deps.setdefault(path, set()).add(key) for path in lut_paths)
            return cpu

        return processor(config, PyOpenColorIO.ColorSpaceTransform(src=src_name, dst=dst_name)).map(store)

    return paired(color_space(config, source).map(PyOpenColorIO.ColorSpace.getName), color_space(config, target).map(PyOpenColorIO.ColorSpace.getName)).bind(lambda pair: compiled(*pair))


def invalidate_processor_cache(*, path: str | None = None, predicate: Callable[[ProcessorKey | SpaceTransformKey], bool] | None = None) -> int:
    """Evicts targeted cached CPU processors by modified LUT `path` or predicate."""
    targets: set[ProcessorKey | SpaceTransformKey] = set()
    if path is not None:
        targets.update(lut_processor_deps.pop(path, set()))
        targets.update(key for key in view_processors if key.ocio_config_path == path)
        targets.update(key for key in space_processors if key.ocio_config_path == path)
    if predicate is not None:
        targets.update(key for key in view_processors if predicate(key))
        targets.update(key for key in space_processors if predicate(key))
    if path is None and predicate is None:
        total = len(view_processors) + len(space_processors)
        view_processors.clear()
        space_processors.clear()
        lut_processor_deps.clear()
        return total
    removed_views = sum(1 for key in targets if isinstance(key, ProcessorKey) and view_processors.pop(key, None) is not None)
    removed_spaces = sum(1 for key in targets if isinstance(key, SpaceTransformKey) and space_processors.pop(key, None) is not None)
    return removed_views + removed_spaces


# --- [IMAGES]


def read(image: bpy.types.Image, colorspace: str, /) -> Outcome[ImageFile]:
    """Reads associated float32 pixels top-row-first directly in memory via `data.ids.images.pixels` with zero temp files."""
    return pixels(image).map(lambda plane: numpy.ascontiguousarray(plane[::-1])).map(lambda plane: ImageFile(pixels=premultiplied(plane) if straight_alpha(image) else plane, colorspace=colorspace))


def normalized(image: bpy.types.Image, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[ImageFile]:
    """Reads an ordinary Blender image into explicit working space strictly in memory, returning `is_data` images unconverted and refusing `VIEWER` or `MULTILAYER` images."""
    match image:
        case bpy.types.Image(source="VIEWER") | bpy.types.Image(type="MULTILAYER"):
            return Error(Fault.of(Reason.UNMET, image, member="render encoding colorspace"))
        case _:
            pass

    def convert(tag: ImageTag) -> Outcome[ImageFile]:
        declared_space = (
            color_space(config, tag.interop_id).to_option().map(PyOpenColorIO.ColorSpace.getName).default_value(tag.colorspace) if tag.interop_id and tag.interop_id != "NONE" else tag.colorspace
        )
        width, height, channels = int(image.size[0]), int(image.size[1]), image.channels
        loaded_in_host = width > 0 and height > 0 and channels > 0

        def unassociated_options() -> Option[OpenImageIO.ImageSpec]:
            spec = OpenImageIO.ImageSpec()
            spec.attribute("oiio:UnassociatedAlpha", 1)
            return Some(spec)

        if tag.is_data:
            if loaded_in_host:
                return read(image, tag.colorspace)
            return (
                disk_path(image)
                .map(lambda path: read_file(path, config, colorspace=Some(declared_space), options=unassociated_options()))
                .default_with(lambda: Error(Fault.of(Reason.ABSENT, image, member=image.filepath)))
            )

        target_outcome = (
            WorkingSpace.of(config, working)
            if isinstance(working, str)
            else Ok(working)
            if working is not None
            else WorkingSpace.of(config, tag.working_space_interop_id or tag.working_space).or_else_with(lambda _: WorkingSpace.of(config))
        )

        def convert_loaded(target_name: str) -> Outcome[ImageFile]:
            src: WorkingSpace | str = (tag.working_space_interop_id or tag.working_space or PyOpenColorIO.ROLE_SCENE_LINEAR) if image.is_float else declared_space
            buf = numpy.empty((height, width, channels), dtype=numpy.float32)

            def apply_to_plane(raw_bottom_first: NDArray[numpy.float32], cpu: PyOpenColorIO.CPUProcessor) -> ImageFile:
                top_first = numpy.ascontiguousarray(raw_bottom_first[::-1], dtype=numpy.float32)
                is_straight = straight_alpha(image)
                if cpu.isNoOp():
                    return ImageFile(pixels=premultiplied(top_first) if is_straight else top_first, colorspace=target_name)
                if is_straight:
                    return ImageFile(pixels=premultiplied(apply_straight_cpu(cpu, top_first)), colorspace=target_name)
                return ImageFile(pixels=applied(cpu, top_first), colorspace=target_name)

            return paired(read_pixels_into(image, buf), space_processor(config, src, target_name)).map(lambda parts: apply_to_plane(*parts))

        def convert_disk(path: Path, target_name: str) -> Outcome[ImageFile]:
            unassociated_mode = tag.alpha_mode in {"CHANNEL_PACKED", "NONE"}
            read_options = unassociated_options() if unassociated_mode else NOTHING
            return read_file(path, config, colorspace=Some(declared_space), options=read_options).bind(
                lambda loaded_file: space_processor(config, loaded_file.colorspace, target_name).map(
                    lambda cpu: ImageFile(
                        pixels=loaded_file.pixels if cpu.isNoOp() else apply_straight_cpu(cpu, loaded_file.pixels) if unassociated_mode else applied(cpu, loaded_file.pixels),
                        colorspace=target_name,
                        header=loaded_file.header,
                    )
                )
            )

        def converted_for(target_name: str) -> Outcome[ImageFile]:
            if loaded_in_host:
                return convert_loaded(target_name)
            return disk_path(image).map(lambda path: convert_disk(path, target_name)).default_with(lambda: Error(Fault.of(Reason.ABSENT, image, member=image.filepath)))

        return target_outcome.bind(lambda target: target.space_name(config)).bind(converted_for)

    return ImageTag.of(image).bind(convert)


def lighting(image: bpy.types.Image | None, config: PyOpenColorIO.Config, /, *, working: WorkingSpace | str | None = None) -> Outcome[Option[LightingReading]]:
    """Measures subject lighting directly from an ordinary Blender image in working space with zero temp scenes or temp EXRs."""
    return (
        option
        .of_optional(image)
        .map(lambda held: normalized(held, config, working=working).bind(lambda file: Lighting().read(config, file.pixels, working=file.colorspace)))
        .default_value(Ok(NOTHING))
    )


def editor_view(context: bpy.types.Context, image: bpy.types.Image, config: PyOpenColorIO.Config) -> Outcome[DisplayView]:
    """Returns the Image Editor's live OCIO view policy for its shown image."""

    def selected(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor) -> DisplayView:
        view = viewed(scene)
        return (
            view
            if space.display_channels not in {"ALPHA", "Z_BUFFER"} and image.source != "GENERATED" and image.use_view_as_render
            else DisplayView(display=view.display, view=config.getDefaultView(view.display))
        )

    return combined(selected, rooted(bpy.types.Scene, context), rooted(bpy.types.SpaceImageEditor, context))


# --- [HELPERS]


def apply_straight_cpu(cpu: PyOpenColorIO.CPUProcessor, values: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
    """Applies `cpu` directly to straight-alpha float32 pixels without unassociating, preserving bit-exact alpha."""
    out = numpy.array(values, dtype=numpy.float32, copy=True, order="C")
    if out.size == 0:
        return out
    channels = out.shape[-1]
    if channels < 4:
        cpu.applyRGB(out)
        return out
    alpha = values[..., 3]
    if channels == 4:
        cpu.applyRGBA(out)
    else:
        rgba_slice = numpy.ascontiguousarray(out[..., :4])
        cpu.applyRGBA(rgba_slice)
        out[..., :4] = rgba_slice
    out[..., 3] = alpha
    return out


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ProcessorKey", "SpaceTransformKey", "editor_view", "invalidate_processor_cache", "lighting", "normalized", "processor_key", "read", "space_processor", "viewing_processor"]
