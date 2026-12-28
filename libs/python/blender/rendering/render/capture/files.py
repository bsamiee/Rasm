"""Saves native render results and transfers canonical EXR captures to consumers."""

from collections import Counter
from collections.abc import Callable, Mapping
from functools import partial
import os
from pathlib import Path
from shutil import copyfile

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm.addons.addon import Addon
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import ContentHash
from rasm.render.capture.frames import CanonicalCapture, Consume, FrameCapture, header_metadata, picture_hash, stable_metadata_key
from rasm.render.files.written import Written
from rasm.render.formats.images import Colorspace, OutputFormat
from rasm.render.paths.templates import Pathed

# --- [OPERATIONS] -----------------------------------------------------------------------


def exr_format(space: str | None = None, *, layered: bool = False) -> OutputFormat:
    """Lossless RGBA capture, in native working space or an explicit linear encoding."""
    return OutputFormat(
        media_type="MULTI_LAYER_IMAGE" if layered else "IMAGE",
        file_format="OPEN_EXR_MULTILAYER" if layered else "OPEN_EXR",
        color_mode="RGBA",
        color_depth="32",
        exr_codec="ZIP",
        use_exr_interleave=False,
        use_preview=False,
        views_format="MULTIVIEW",
        color_management="FOLLOW_SCENE" if space is None else "OVERRIDE",
        linear_colorspace_settings=msgspec.UNSET if space is None else Colorspace(name=space),
    )


def file_output(directory: Path, name: str, format_: OutputFormat) -> Mapping[RnaPath, Value]:
    """Scope Blender File Output to a literal directory and base name."""
    folder, stem = (os.fsdecode(bpy.path.template_escape(value)) for value in (os.fspath(directory), name))
    return {Pathed.directory.path: folder, Pathed.file_name.path: stem, **format_.members(("format",))}


def save_render(scene: bpy.types.Scene, path: Path) -> Outcome[Path]:
    """Writes the picture in the slot a scene's Render Result shows, in the scene's output format."""
    match scene.render_image:
        case bpy.types.Image() as image:
            return catch(image.save_render, exception=RuntimeError)(str(path), scene=scene).map_error(partial(Fault.of, BlenderReason.REFUSED, image)).map(lambda _: path)
        case None:
            return Error(Fault.of(Reason.ABSENT, scene, member="render_image"))


def _copied(file: Written, path: Path) -> Outcome[Path]:
    return catch(copyfile, exception=OSError)(file.path, path).map_error(partial(Fault.of, Reason.UNREADABLE, file.path)).map(lambda _: path)


def write_codes_file(
    scene: bpy.types.Scene, folder: Path, save: Callable[[Path], Outcome[Path]], finish: Callable[[tuple[Written, ...]], Outcome[None]], files: tuple[Written, ...]
) -> Outcome[Path | None]:
    """Returns the integer file a frame was written to, or writes one in the scene's format, `None` for a movie."""
    render = scene.render
    match files:
        case (file,):
            return _copied(file, folder / f"codes{Path(file.path).suffix}")
        case (_, _, *_):
            return Error(Fault.of(Reason.UNMET, scene, tuple(file.view for file in files), member="one native camera-view code receipt"))
        case _ if render.is_movie_format:
            return Ok(None)
        case _ if render.use_multiview and render.image_settings.views_format == "INDIVIDUAL":
            return Error(Fault.of(Reason.UNMET, scene, member="explicit individual camera-view preview receipt"))
        case _:
            return save(folder / f"preview{render.file_extension}").bind(lambda path: finish(Written.scene(scene, ((path, NOTHING),))).map(lambda _: path))


def save_canonical(settings: bpy.types.ImageFormatSettings, save: Callable[[Path], Outcome[Path]], path: Path, files: tuple[Written, ...]) -> Outcome[Path]:
    """Save a full-precision EXR and restore the scene's output settings."""
    match files:
        case (file,) if (
            file.format.layered
            and file.depth is Depth.FLOAT
            and file.format.exr_codec == "ZIP"
            and file.format.use_exr_interleave is False
            and file.format.color_management == "FOLLOW_SCENE"
            and file.view.is_none()
            and Path(file.path).is_file()
        ):
            return _copied(file, path)
        case _:
            with exr_format(layered=True).held(settings) as formatted:
                return formatted.bind(lambda _: save(path))


def consume_capture(
    frame: FrameCapture, consumers: tuple[Outcome[Consume], ...], known: Callable[[int, ContentHash], object], codes: Outcome[Path | None], written: tuple[Written, ...], exr: Outcome[Path]
) -> Outcome[Option[str]]:
    """Hands the saved frame to its readers, once `known` has the hash of its picture."""

    def ready(file: Multilayer) -> Outcome[Option[str]]:
        def delivered(digest: ContentHash, picture: ContentHash) -> Outcome[Option[str]]:
            known(frame.number, picture)
            capture = CanonicalCapture(path=file.path, digest=digest, metadata=header_metadata(file), ephemeral=True)
            held = frame.completed(file, picture, codes=codes, capture=Some(capture), written=written)
            return accumulated(consumer.bind(lambda run: run(held)) for consumer in consumers).map(lambda notes: Some(", ".join(note for item in notes for note in item.to_list())).filter(bool))

        return combined(file.fingerprint(stable_metadata_key), picture_hash(file, frame.finished_layer(file))).bind(delivered)

    return exr.bind(Multilayer.read).bind(ready)


def rewrite_exr(_scene: bpy.types.Scene, file: Written, _addon: Addon) -> Outcome[None]:
    """Rewrite the output channels with their requested names and precision."""

    def channels(names: tuple[str, ...]) -> tuple[str, ...]:
        layers = tuple(name.rpartition(".")[0] for name in names)
        counts = Counter(layers)
        return tuple(
            file.passes
            .try_find(layer)
            .bind(lambda source: option.of_optional(file.channels.get(source)))
            .filter(lambda _: counts[layer] == 1)
            .map(lambda channel: f"{layer}.{channel}" if layer else channel)
            .default_value(name)
            for name, layer in zip(names, layers, strict=True)
        )

    return Multilayer.rewritten(Path(file.path), file.display, channels).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["rewrite_exr", "save_canonical", "save_render"]
