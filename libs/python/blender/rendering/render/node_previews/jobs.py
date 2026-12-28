"""Thumbnails the nodes on screen lack, drawn once and kept in GPU memory and on disk under a hash of what they were drawn from."""

from collections import Counter
from collections.abc import Hashable, Mapping
from contextlib import nullcontext
from functools import cache, partial
from itertools import chain
import os
from pathlib import Path
from typing import Final, Self

import bpy
from expression import Error, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.overlays import RedrawSignal
from rasm.addons.drawing.textures import TextureCache
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.rectangles import Rect
from rasm.addons.screens.areas import EditorArea, view_rect
from rasm.addons.theme import Metrics
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color.management import display_view, working_space
from rasm.nodes.groups.graphs import Graph
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import remove_file
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.iterables import grouped
from rasm.render.node_previews.rendering import lighting_for, rendered
from rasm.render.node_previews.targets import Editor, NODE_EDITORS, NODE_PREVIEWS, NodePreviews, PreviewTarget, RenderKind, targets
from rasm.render.previews.fingerprints import content_fingerprint
from rasm.render.previews.pending import PreviewJob, PreviewPriority
from rasm.render.previews.readback import Readback
from rasm.render.previews.revisions import REVISIONS
from rasm.render.previews.scene import PreviewScene
from rasm.render.previews.studio import PreviewLighting

# --- [TYPES] ----------------------------------------------------------------------------

type Light = tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]


class NodeView(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Node tree being edited and the window regions showing it."""

    scene: bpy.types.Scene
    space: bpy.types.SpaceNodeEditor
    tree: bpy.types.NodeTree
    regions: tuple[bpy.types.Region, ...]


class Wanted(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Output to draw, with the live nodes its picture depends on. One read of the editors makes and drops it."""

    target: PreviewTarget
    label: str
    size: int
    rank: PreviewPriority
    scene: bpy.types.Scene
    nodes: tuple[bpy.types.Node, ...]


class Thumbnail(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Picture of one output under the hash of everything it is drawn from."""

    target: PreviewTarget
    size: int
    key: Hashable
    revision: int
    lighting: PreviewLighting
    world: Graph
    view: DisplayView


class Cell(msgspec.Struct, frozen=True, kw_only=True):
    """Thumbnail drawn beside a node, with the name of the output it shows."""

    node: str
    key: Hashable
    label: str


class ThumbnailCache:
    """Pictures of one registration, what each editor on screen shows, and the content every target was last read with."""

    __slots__ = ("cells", "contents", "environments", "folder", "textures")

    def __init__(self, folder: Path) -> None:
        """Starts with the files an earlier session left in the folder."""
        self.folder = folder
        self.textures: TextureCache[Option[float]] = TextureCache()
        self.cells: dict[Editor, tuple[Cell, ...]] = {}
        self.contents: dict[PreviewTarget, tuple[int, Hashable]] = {}
        self.environments: dict[IdReference[bpy.types.Image], Option[ContentHash]] = {}

    def reset(self) -> Self:
        """Drops what named blocks of the previous file, keeping every picture."""
        self.cells, self.contents, self.environments = {}, {}, {}
        return self

    def environment(self, image: bpy.types.Image) -> Outcome[Option[ContentHash]]:
        """Hashes a studio light image once per file."""
        handle = IdReference.of(image)
        match self.environments.get(handle):
            case None:
                return content_fingerprint(image).map(lambda key: self.environments.setdefault(handle, key))
            case key:
                return Ok(key)

    # --- [FILES]

    def path(self, key: ContentHash) -> Path:
        """Returns the file a content hash is stored in."""
        return self.folder / f"{key.hex()}{THUMBNAIL_SUFFIX}"

    def paths(self) -> Outcome[tuple[Path, ...]]:
        """Lists the stored files, oldest use first."""

        def listed() -> tuple[Path, ...]:
            return tuple(sorted((path for path in self.folder.iterdir() if path.suffix == THUMBNAIL_SUFFIX), key=lambda path: path.stat().st_mtime))

        return catch(listed, exception=OSError)().or_else_with(lambda error: Ok(()) if isinstance(error, FileNotFoundError) else Error(Fault.of(Reason.UNREADABLE, self.folder, error)))

    def trimmed(self, limit: int) -> Outcome[None]:
        """Removes the files used longest ago past a limit."""
        return self.paths().bind(lambda paths: accumulated(map(remove_file, paths[:-limit]))).map(lambda _: None)


# --- [VALUES] ---------------------------------------------------------------------------

THUMBNAIL_SUFFIX: Final = ".exr"

# --- [OPERATIONS] -----------------------------------------------------------------------


def schedule_thumbnails(addon: Addon, preview: PreviewScene, signal: RedrawSignal, /) -> Outcome[tuple[PreviewJob, ...]]:
    """Updates what each editor shows and returns a job for every picture the cache lacks."""
    held, metrics, config = THUMBNAILS[addon], Metrics.read(), PyOpenColorIO.GetCurrentConfig()

    def planned(settings: NodePreviews) -> Outcome[tuple[PreviewJob, ...]]:
        host = bpy.app.version, bpy.app.build_hash, config.getCacheID(config.getCurrentContext()), working_space()

        @cache
        def lit(kind: RenderKind) -> Outcome[Light]:
            lighting = lighting_for(kind, settings.lighting)
            return lighting.prepared().map(lambda found: (lighting, *found))

        @cache
        def scened(scene: bpy.types.Scene) -> Outcome[tuple[Snapshot, DisplayView, tuple[float, ...]]]:
            return preview.engine(scene).map(lambda engine: (engine, display_view(scene), (scene.frame_current_final, scene.render.fps, scene.render.fps_base) if settings.frames else ()))

        @cache
        def upstream(editor: Editor) -> Outcome[Option[ContentHash]]:
            """Hashes the object as it enters the previewed modifier."""
            return editor.item.resolve().bind(lambda item: content_fingerprint(item, before_modifier=Some(editor.modifier)))

        def read(rows: tuple[Wanted, ...]) -> Outcome[None]:
            """Hashes what new targets are drawn from, leaving the rest as last read."""
            fresh = tuple(row for row in rows if row.target not in held.contents)
            nodes = tuple(dict.fromkeys(node for row in fresh for node in row.nodes))

            def digest(keys: tuple[Option[ContentHash], ...]) -> Hashable:
                """Joins the hashes, or marks content no hash covers so only its next read replaces the picture."""
                known = tuple(key for found in keys for key in found.to_list())
                return content_hash(PreviewTarget, known) if len(known) == len(keys) else object()

            def kept(hashes: Mapping[bpy.types.Node, Option[ContentHash]], sources: tuple[tuple[Option[ContentHash], ...], ...]) -> None:
                contents = held.contents | {
                    row.target: (REVISIONS[addon].revision(row.scene), digest((*(hashes[node] for node in row.nodes), *others))) for row, others in zip(fresh, sources, strict=True)
                }
                held.contents = {row.target: contents[row.target] for row in rows}

            sources = accumulated(
                combined(upstream(row.target.editor), lit(row.target.kind).bind(lambda light: accumulated(map(held.environment, light[2])))).map(lambda source, images: (source, *images))
                for row in fresh
            )
            return combined(content_fingerprint(nodes).map(lambda keys: dict(zip(nodes, keys, strict=True))), sources).map(kept)

        def thumbnail(row: Wanted) -> Outcome[Thumbnail]:
            revision, content = held.contents[row.target]

            def keyed(basis: tuple[Snapshot, DisplayView, tuple[float, ...]], light: Light) -> Thumbnail:
                (engine, view, frame), (lighting, world, _) = basis, light
                drawn = content_hash(PreviewTarget, row.target.kind, row.target.socket, engine, row.size, lighting, view.content_key, frame, *host)
                key: Hashable = content_hash(Thumbnail, drawn, content) if isinstance(content, bytes) else (drawn, content)
                return Thumbnail(target=row.target, size=row.size, key=key, revision=revision, lighting=lighting, world=world, view=view)

            return combined(scened(row.scene), lit(row.target.kind)).map(keyed)

        def queued(rows: tuple[Wanted, ...], pictures: tuple[Thumbnail, ...]) -> Outcome[tuple[PreviewJob, ...]]:
            cells = grouped((row.target.editor, Cell(node=row.target.node, key=picture.key, label=row.label)) for row, picture in zip(rows, pictures, strict=True))
            changed, held.cells = cells != held.cells, cells
            pinned = frozenset(picture.key for row, picture in zip(rows, pictures, strict=True) if row.rank is not PreviewPriority.REST)
            draw = partial(draw_thumbnail, addon, preview, signal, config, settings.limit, pinned)
            return signal.fired(changed=changed).map(
                lambda _: tuple(
                    PreviewJob(place=row.target, key=picture.key, rank=row.rank, run=partial(draw, picture), playback=settings.frames)
                    for row, picture in zip(rows, pictures, strict=True)
                    if picture.key not in held.textures.held
                )
            )

        views = node_views(addon) if settings.enabled else {}
        return (
            accumulated(wanted(addon, settings, metrics, editor, view) for editor, view in views.items())
            .map(lambda parts: tuple(chain.from_iterable(parts)))
            .bind(lambda rows: read(rows).bind(lambda _: accumulated(map(thumbnail, rows))).bind(partial(queued, rows)))
        )

    return NODE_PREVIEWS.read(addon).bind(planned)


def node_views(addon: Addon, /) -> Mapping[Editor, NodeView]:
    """Finds the previewed node editors on screen, logging one whose modifier or group path is ambiguous."""

    def read(at: EditorArea) -> tuple[tuple[Editor, NodeView], ...]:
        match at.area.spaces.active:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree) as space:
                scene = at.window.scene
                editors = addon.log.to_option(Editor.of(space, scene)).to_list()
                return tuple(
                    (editor, NodeView(scene=scene, space=space, tree=tree, regions=(region,))) for found in editors for editor in found.to_list() for region in at.region_of().to_option().to_list()
                )
            case _:
                return ()

    shown = grouped(chain.from_iterable(map(read, NODE_EDITORS.areas())))
    return {editor: msgspec.structs.replace(views[0], regions=tuple(region for view in views for region in view.regions)) for editor, views in shown.items()}


def wanted(addon: Addon, settings: NodePreviews, metrics: Metrics, editor: Editor, view: NodeView, /) -> Outcome[tuple[Wanted, ...]]:
    """Sizes the outputs one editor shows to their frames, ranking edited nodes before visible ones and those before the rest."""
    parents = tuple(parent.nodes[name] for item, name in zip(view.space.path, editor.groups) if (parent := item.node_tree) is not None)
    visible = tuple(Rect(0.0, 0.0, region.width, region.height) for region in view.regions)
    longest = max((max(rect.width, rect.height) for rect in visible), default=0.0)

    def ranked(node: bpy.types.Node, frame: Rect) -> PreviewPriority:
        overlaps = (placed.intersection(window) for region, window in zip(view.regions, visible, strict=True) for placed in view_rect(region, frame).to_list())
        return (
            PreviewPriority.ACTIVE if node.select or node == view.tree.nodes.active else PreviewPriority.SHOWN if any(min(part.width, part.height) > 0.0 for part in overlaps) else PreviewPriority.REST
        )

    def sized(found: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget], ...]) -> tuple[Wanted, ...]:
        counts = Counter(target.node for _, _, target in found)
        return tuple(
            Wanted(target=target, label=socket.name, size=max(1, round(min(side, longest))), rank=ranked(node, frame), scene=view.scene, nodes=(node, *parents))
            for node, socket, target in found
            for frame, side in (settings.placed(node, counts[target.node], metrics),)
        )

    return targets(addon, editor, view.tree, settings).map(sized)


def draw_thumbnail(addon: Addon, preview: PreviewScene, signal: RedrawSignal, config: PyOpenColorIO.Config, limit: int, pinned: frozenset[Hashable], picture: Thumbnail, /) -> Outcome[None]:
    """Shows a picture from its file, else renders it and stores the file."""
    held, name = THUMBNAILS[addon], addon.identifier(PreviewScene.value)

    def shown(plane: NDArray[numpy.float32], value: Option[float]) -> Outcome[None]:
        return held.textures.stored(picture.key, plane, limit, pinned, metadata=value).bind(lambda _: signal.fired())

    def stored(read: Readback) -> Outcome[None]:
        """Keeps a file only while the scene is as it was when its content was hashed."""
        unchanged = picture.target.editor.scene.resolve().map(lambda scene: REVISIONS[addon].revision(scene) == picture.revision).default_value(value=False)
        match picture.key:
            case bytes() as key if unchanged:
                header = OpenImageIO.ImageSpec()
                seq.iter(lambda value: header.attribute(name, value))(read.uniform.to_list())
                file = ImageFile(pixels=read.plane, colorspace=read.colorspace, header=header)
                return file.written(held.path(key), Storage(depth=Depth.HALF), {}, config).bind(lambda _: held.trimmed(limit))
            case _:
                return Ok(None)

    def restored(path: Path, image: ImageFile) -> Outcome[None]:
        value = option.of_optional(try_downcast(float, image.header.getattribute(name)))
        return shown(image.pixels, value).bind(lambda _: catch(os.utime, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))

    def drawn() -> Outcome[None]:
        return (
            rendered(addon, preview, picture.target, picture.size, picture.lighting, picture.world)
            .bind(lambda read: read.formed(picture.view, config))
            .bind(lambda read: shown(read.plane, read.uniform).bind(lambda _: stored(read)))
        )

    match picture.key:
        case key if key in held.textures.held:
            return Ok(None)
        case bytes() as key if (path := held.path(key)).is_file():
            return read_file(path, config).to_option().map(partial(restored, path)).default_with(drawn)
        case _:
            return drawn()


# --- [COMPOSITION] ----------------------------------------------------------------------

THUMBNAILS: Final = Resource[ThumbnailCache](made=lambda addon: nullcontext(ThumbnailCache(addon.folder / NODE_PREVIEWS.key)), renewed=ThumbnailCache.reset)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
