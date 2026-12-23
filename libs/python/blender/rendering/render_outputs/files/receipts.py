"""Render file paths, encoding, and pass ownership."""

from collections.abc import Mapping
from functools import partial
from itertools import chain
from pathlib import Path
from types import MappingProxyType
from typing import Self

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import Map
import msgspec
import OpenImageIO

from rasm.rasters.files.buffers import Depth
from rasm.records.faults import accumulated, Outcome
from rasm.render_jobs.outputs import Output
from rasm.render_outputs.files.nodes import FileItems, FileLabels
from rasm.render_outputs.formats.images import file_format_owner, OutputFormat, storage_depth
from rasm.render_outputs.paths.images import file_output_path, frame_file, frame_views, image_path, path_suffix
from rasm.scene_editing.cameras.views import render_views

# --- [TYPES] ----------------------------------------------------------------------------


class Written(msgspec.Struct, frozen=True, kw_only=True):
    """Path and native encoding of a render output, with layer and pass names when known."""

    path: str
    output: Output
    format: OutputFormat
    depth: Depth
    layer: Option[str]
    channels: Mapping[str, str] = MappingProxyType({})
    passes: Map[str, str] = Map.empty()
    display: Option[OpenImageIO.ROI] = NOTHING
    view: Option[str] = NOTHING
    views: tuple[str, ...] = ()
    save_as_render: bool | None = None

    @classmethod
    def of(
        cls,
        path: str,
        settings: bpy.types.ImageFormatSettings,
        output: Output,
        channels: Mapping[str, str],
        layer: Option[str],
        passes: Map[str, str],
        *,
        view: Option[str] = NOTHING,
        views: tuple[str, ...] = (),
        save_as_render: bool | None = None,
    ) -> Option[Self]:
        """Record one written file with its configured encoding and pass labels."""
        return storage_depth(settings).map(
            lambda depth: cls(
                path=path,
                output=output,
                format=OutputFormat.stored(settings),
                depth=depth,
                layer=layer,
                channels=channels,
                passes=passes,
                view=view,
                views=tuple(view.to_list()) or views,
                save_as_render=save_as_render,
            )
        )

    @classmethod
    def scene(cls, scene: bpy.types.Scene, paths: tuple[tuple[Path, Option[str]], ...]) -> tuple[Self, ...]:
        """Record caller-owned paths for the scene's output format."""
        views = tuple(camera.name for camera in render_views(scene.render))
        settings = scene.render.image_settings
        return tuple(
            cls(path=str(path), output=Output.PREVIEW, format=form, depth=depth, layer=NOTHING, view=view, views=tuple(view.to_list()) or views, save_as_render=True)
            for depth in storage_depth(settings).to_list()
            for form in (OutputFormat.stored(settings),)
            for path, view in paths
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _scene_files(scene: bpy.types.Scene, path: str | Path) -> tuple[Written, ...]:
    render = scene.render
    cameras = render_views(render)
    views = tuple(map(Some, cameras)) if len(cameras) > 1 and render.image_settings.views_format == "INDIVIDUAL" else (NOTHING,)
    return Written.scene(scene, tuple((Path(path_suffix(str(path), view.map(lambda camera: camera.file_suffix).default_value(""))), view.map(lambda camera: camera.name)) for view in views))


def animation_files(scene: bpy.types.Scene) -> Outcome[tuple[Written, ...]]:
    """Record independently written views of the current animation frame."""
    render = scene.render
    return Ok(()) if render.is_movie_format else frame_file(render, scene.frame_current).map(partial(_scene_files, scene))


def still_files(scene: bpy.types.Scene) -> Outcome[tuple[Written, ...]]:
    """Record independently written views of a still render."""
    render = scene.render
    return image_path(scene, render.filepath, render.file_extension, NOTHING, use_extension=render.use_file_extension).map(partial(_scene_files, scene))


def node_files(scene: bpy.types.Scene, live: bpy.types.CompositorNodeOutputFile, frame: int, namespace: str, animation: Option[bool]) -> Outcome[tuple[Written, ...]]:
    """Record outputs of a linked, unmuted File Output node using the effective format per file."""
    cameras = render_views(scene.render)
    views = tuple(camera.name for camera in cameras)

    def written_at(labels: FileLabels, item: Option[bpy.types.NodeCompositorFileOutputItem], passes: Map[str, str]) -> Outcome[tuple[Written, ...]]:
        owner = file_format_owner(live, item.to_optional())
        settings = owner.format
        pass_file = item.is_none() or (settings.file_format == "OPEN_EXR" and (settings.views_format != "STEREO_3D" or len(cameras) != 2))
        individual = settings.views_format == "INDIVIDUAL" or (item.is_none() and settings.views_format != "MULTIVIEW")

        def receipt(view: Option[bpy.types.SceneRenderView], path: Path) -> Option[Written]:
            suffix = view.map(lambda camera: camera.file_suffix).default_value("") if not pass_file else ""
            return Written.of(
                path_suffix(str(path), suffix),
                settings,
                labels.output,
                labels.channels,
                Some(labels.layer),
                passes,
                view=view.map(lambda camera: camera.name),
                views=views,
                save_as_render=pass_file or owner.save_as_render,
            )

        return accumulated(
            file_output_path(scene, live, frame, animation=animation, item=item, view=view if pass_file else NOTHING).map(partial(receipt, view))
            for view in frame_views(scene.render, individual=individual)
        ).map(lambda files: tuple(file for result in files for file in result.to_list()))

    def files(held: tuple[FileLabels | None, tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]]) -> Outcome[tuple[Written, ...]]:
        match held:
            case (None, _) | (_, ()):
                return Ok(())
            case labels, items if live.format.file_format == "OPEN_EXR_MULTILAYER":
                return written_at(labels, NOTHING, Map.of_seq((item.name, name) for item, name in items))
            case labels, items:
                return accumulated(written_at(labels, Some(item), Map.of_seq((("", name),))) for item, name in items).map(lambda groups: tuple(chain.from_iterable(groups)))

    return FileItems.read(live, namespace).bind(files)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Written", "animation_files", "node_files", "still_files"]
