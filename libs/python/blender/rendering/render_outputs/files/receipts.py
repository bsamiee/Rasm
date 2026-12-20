"""Receipts describing native render paths and file encoding."""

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
from rasm.render_outputs.formats.images import OutputFormat, storage_depth
from rasm.render_outputs.paths.images import file_output_path, frame_file, frame_views, image_path, path_suffix
from rasm.scene_editing.cameras.views import render_views


class Written(msgspec.Struct, frozen=True, kw_only=True):
    """Written file with its stored format and depth, pass names, and display window."""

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
        """Returns written file when native depth maps to a storage depth, `channels` renaming one-channel source passes for a downstream reader."""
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
        """Records caller-owned scene output paths with the native format and camera-view ownership."""
        views = tuple(camera.name for camera in render_views(scene.render))
        settings = scene.render.image_settings
        return tuple(
            cls(path=str(path), output=Output.PREVIEW, format=form, depth=depth, layer=NOTHING, view=view, views=tuple(view.to_list()) or views, save_as_render=True)
            for depth in storage_depth(settings).to_list()
            for form in (OutputFormat.stored(settings),)
            for path, view in paths
        )


def animation_files(scene: bpy.types.Scene) -> Outcome[tuple[Written, ...]]:
    """Reads native animation paths, preserving each configured individual camera view."""
    render = scene.render
    return (
        Ok(())
        if render.is_movie_format
        else accumulated(frame_file(render, scene.frame_current, view=view).map(lambda path: (path, view.map(lambda camera: camera.name))) for view in frame_views(render)).map(
            lambda paths: Written.scene(scene, paths)
        )
    )


def still_files(scene: bpy.types.Scene) -> Outcome[tuple[Written, ...]]:
    """Reads native still-write paths under the actual format and configured camera views."""
    render = scene.render
    return image_path(scene, render.filepath, render.file_extension, NOTHING, use_extension=render.use_file_extension).map(
        lambda text: Written.scene(
            scene, tuple((Path(view.map(lambda camera: path_suffix(text, camera.file_suffix)).default_value(text)), view.map(lambda camera: camera.name)) for view in frame_views(render))
        )
    )


def node_files(scene: bpy.types.Scene, live: bpy.types.CompositorNodeOutputFile, frame: int, namespace: str, animation: Option[bool]) -> Outcome[tuple[Written, ...]]:
    """Reads an owned File Output node's paths, native item identities, views, and encoding."""
    cameras = render_views(scene.render)
    views = tuple(camera.name for camera in cameras)

    def written_at(labels: FileLabels, item: Option[bpy.types.NodeCompositorFileOutputItem], passes: Map[str, str]) -> Outcome[tuple[Written, ...]]:
        settings, render_color = item.filter(lambda held: held.override_node_format).map(lambda held: (held.format, held.save_as_render)).default_value((live.format, live.save_as_render))
        passes_in_exr = item.is_none() or (settings.file_format == "OPEN_EXR" and (settings.views_format != "STEREO_3D" or len(cameras) != 2))
        split = settings.views_format == "INDIVIDUAL" or (item.is_none() and settings.views_format != "MULTIVIEW")

        def receipt(view: Option[bpy.types.SceneRenderView], path: Path) -> Option[Written]:
            text = str(path) if passes_in_exr else view.map(lambda camera: path_suffix(str(path), camera.file_suffix)).default_value(str(path))
            return Written.of(
                text, settings, labels.output, labels.channels, Some(labels.layer), passes, view=view.map(lambda camera: camera.name), views=views, save_as_render=passes_in_exr or render_color
            )

        return accumulated(
            file_output_path(scene, live, settings, frame, animation=animation, item=item, view=view if passes_in_exr else NOTHING).map(partial(receipt, view))
            for view in (tuple(map(Some, cameras)) if scene.render.use_multiview and split else (NOTHING,))
        ).map(lambda files: tuple(chain.from_iterable(result.to_list() for result in files)))

    def files(labels: FileLabels | None, items: tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]) -> Outcome[tuple[Written, ...]]:
        if labels is None or not items:
            return Ok(())
        if live.format.file_format == "OPEN_EXR_MULTILAYER":
            return written_at(labels, NOTHING, Map.of_seq((item.name, name) for item, name in items))
        return accumulated(written_at(labels, Some(item), Map.of_seq((("", name),))) for item, name in items).map(lambda groups: tuple(chain.from_iterable(groups)))

    return FileItems.read(live, namespace).bind(lambda held: files(*held))


__all__ = ["Written", "animation_files", "node_files", "still_files"]
