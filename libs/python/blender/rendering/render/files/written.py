"""Render file paths, encoding, and pass ownership."""

from collections.abc import Mapping
from functools import partial
from itertools import chain
from pathlib import Path
from types import MappingProxyType
from typing import Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Map
import msgspec
import OpenImageIO

from rasm.nodes.trees.traversal import nested
from rasm.rasters.files.buffers import Depth
from rasm.records.faults import accumulated, combined, Outcome
from rasm.render.cameras.views import render_views
from rasm.render.files.nodes import FileItems, FileLabels
from rasm.render.formats import file_format_owner, OutputFormat
from rasm.render.paths.images import file_output_path, frame_file, frame_views, image_path, path_suffix
from rasm.render_jobs.outputs import Output

# --- [TYPES] ----------------------------------------------------------------------------


class Written(msgspec.Struct, frozen=True, kw_only=True):
    """File a render wrote, how it is stored, and what it holds where that is known.

    `node` names the File Output node that wrote it, `None` for the scene's own output. A node nobody labeled has no `output`.
    """

    path: str
    output: Output | None
    format: OutputFormat
    layer: Option[str]
    node: str | None = None
    channels: Mapping[str, str] = MappingProxyType({})
    passes: Map[str, str] = Map.empty()
    display: Option[OpenImageIO.ROI] = NOTHING
    view: Option[str] = NOTHING
    views: tuple[str, ...] = ()
    save_as_render: bool | None = None

    @classmethod
    def scene(cls, scene: bpy.types.Scene, paths: tuple[tuple[Path, Option[str]], ...]) -> tuple[Self, ...]:
        """Record caller-owned paths for the scene's output format."""
        views = tuple(camera.name for camera in render_views(scene.render))
        settings = scene.render.image_settings
        return tuple(
            cls(path=str(path), output=Output.PREVIEW, format=form, layer=NOTHING, view=view, views=tuple(view.to_list()) or views, save_as_render=True)
            for form in (OutputFormat.stored(settings),)
            for path, view in paths
        )

    @property
    def depth(self) -> Depth | None:
        """Storage of a channel, `None` for a movie."""
        return self.format.depth

    def placed(self, folder: str, /) -> Self:
        """Returns the file where it belongs, out of a folder of this name it was written aside to."""
        return msgspec.structs.replace(self, path=str(Path(*(part for part in Path(self.path).parts if part != folder))))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _scene_files(scene: bpy.types.Scene, path: str | Path) -> tuple[Written, ...]:
    render = scene.render
    cameras = render_views(render)
    views = tuple(map(Some, cameras)) if len(cameras) > 1 and render.image_settings.views_format == "INDIVIDUAL" else (NOTHING,)
    return Written.scene(scene, tuple((Path(path_suffix(str(path), view.map(lambda camera: camera.file_suffix).default_value(""))), view.map(lambda camera: camera.name)) for view in views))


def native_files(scene: bpy.types.Scene, *, animation: bool, frame: int | None = None) -> Outcome[tuple[Written, ...]]:
    """Returns the files the scene's own output writes for a frame, the current one unless given, one per camera view where it splits them."""
    render = scene.render
    path = (
        frame_file(render, scene.frame_current if frame is None else frame)
        if animation
        else image_path(scene, render.filepath, render.file_extension, NOTHING, use_extension=render.use_file_extension)
    )
    return path.map(partial(_scene_files, scene))


def movie_files(scene: bpy.types.Scene) -> Outcome[tuple[Written, ...]]:
    """Returns the movies the scene's own output writes over its frame range, one per camera view where it splits them."""
    return accumulated(
        frame_file(scene.render, scene.frame_start, view=view).map(lambda path, view=view: Written.scene(scene, ((path, view.map(lambda camera: camera.name)),))) for view in frame_views(scene.render)
    ).map(lambda groups: tuple(chain.from_iterable(groups)))


def node_files(scene: bpy.types.Scene, namespace: str, *, animation: bool) -> Outcome[tuple[Written, ...]]:
    """Returns the files every linked, unmuted File Output node of a scene's render effects writes for the current frame, with the layer and passes that `namespace` labels them by."""
    groups = (effect.node_group for effect in scene.compositor_effects if effect.enable_for_render and effect.node_group is not None) if scene.render.use_compositing else ()
    nodes = (node for tree in nested(groups, muted=False) for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))
    return accumulated(_node_files(scene, node, namespace, animation=animation) for node in nodes).map(lambda groups: tuple(chain.from_iterable(groups)))


def frame_files(scene: bpy.types.Scene, namespace: str, /, *, animation: bool, own: bool | None = None) -> Outcome[tuple[Written, ...]]:
    """Returns every file a render writes for the current frame, movies apart: the scene's own output where `own` or else its settings ask for one, then those of its File Output nodes."""
    settings = scene.render
    wanted = settings.save_output if own is None else own
    native = native_files(scene, animation=animation) if wanted and not (animation and settings.is_movie_format) else Ok(())
    return combined(native, node_files(scene, namespace, animation=animation)).map(lambda first, routed: (*first, *routed))


def _node_files(scene: bpy.types.Scene, live: bpy.types.CompositorNodeOutputFile, namespace: str, *, animation: bool) -> Outcome[tuple[Written, ...]]:
    cameras = render_views(scene.render)
    views = tuple(camera.name for camera in cameras)

    def written_at(labels: FileLabels | None, item: bpy.types.NodeCompositorFileOutputItem | None, passes: Map[str, str]) -> Outcome[tuple[Written, ...]]:
        owner = file_format_owner(live, item)
        settings = owner.format
        pass_file = item is None or (settings.file_format == "OPEN_EXR" and (settings.views_format != "STEREO_3D" or len(cameras) != 2))
        individual = settings.views_format == "INDIVIDUAL" or (item is None and settings.views_format != "MULTIVIEW")

        def file(view: Option[bpy.types.SceneRenderView], path: Path) -> Written:
            suffix = view.map(lambda camera: camera.file_suffix).default_value("") if not pass_file else ""
            named = view.map(lambda camera: camera.name)
            return Written(
                path=path_suffix(str(path), suffix),
                output=None if labels is None else labels.output,
                format=OutputFormat.stored(settings),
                layer=NOTHING if labels is None else Some(labels.layer),
                node=live.name,
                channels=MappingProxyType({}) if labels is None else labels.channels,
                passes=passes,
                view=named,
                views=tuple(named.to_list()) or views,
                save_as_render=pass_file or owner.save_as_render,
            )

        return accumulated(
            file_output_path(scene, live, scene.frame_current, animation=Some(animation), item=option.of_optional(item), view=view if pass_file else NOTHING).map(partial(file, view))
            for view in frame_views(scene.render, individual=individual)
        )

    def files(held: tuple[FileLabels | None, tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]]) -> Outcome[tuple[Written, ...]]:
        match held:
            case _, ():
                return Ok(())
            case labels, items if live.format.file_format == "OPEN_EXR_MULTILAYER":
                return written_at(labels, None, Map.of_seq((item.name, name) for item, name in items))
            case labels, items:
                return accumulated(written_at(labels, item, Map.of_seq((("", name),))) for item, name in items).map(lambda groups: tuple(chain.from_iterable(groups)))

    return FileItems.read(live, namespace).bind(files)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Written"]
