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

from .formats import OutputFormat, storage_depth
from .paths import frame_file, frame_views, image_path, view_path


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

    @classmethod
    def of(
        cls, path: str, settings: bpy.types.ImageFormatSettings, output: Output, channels: Mapping[str, str], layer: Option[str], passes: Map[str, str], *, view: Option[str] = NOTHING
    ) -> Option[Self]:
        """Returns written file when native depth maps to a storage depth, `channels` renaming one-channel source passes for a downstream reader."""
        return storage_depth(settings).map(lambda held: cls(path=path, output=output, format=OutputFormat.stored(settings), depth=held, layer=layer, channels=channels, passes=passes, view=view))

    @classmethod
    def scene(cls, scene: bpy.types.Scene, paths: tuple[tuple[Path, Option[str]], ...]) -> tuple[Self, ...]:
        """Records caller-owned scene output paths with the native format and camera-view ownership."""
        return tuple(file for path, view in paths for file in cls.of(str(path), scene.render.image_settings, Output.PREVIEW, MappingProxyType({}), NOTHING, Map.empty(), view=view).to_list())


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
        lambda text: Written.scene(scene, tuple((Path(view_path(scene, text, view)), view.map(lambda held: held.name)) for view in frame_views(render)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Written", "animation_files", "still_files"]
