"""Receipts describing native render paths and file encoding."""

from collections.abc import Mapping
from pathlib import Path
from types import MappingProxyType
from typing import Self

import bpy
from expression import NOTHING, Ok, Option
from expression.collections import Map
import msgspec
import OpenImageIO

from rasm.imaging.files.buffers import Depth
from rasm.records.faults import accumulated, Outcome
from rasm.rendering.outputs import Output

from ...scene.cameras import render_views
from .formats import OutputFormat, storage_depth
from .paths import frame_file, frame_views, image_path, path_suffix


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
