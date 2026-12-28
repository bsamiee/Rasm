"""Finds the nodes on screen and draws the thumbnails they lack."""

from collections import Counter
from collections.abc import Hashable, Mapping
from functools import cache, partial
from itertools import chain
import os
from pathlib import Path

import bpy
from expression import Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO
from rasm.editors.drawing.handlers import Signal
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.resources.theme import Metrics
from rasm.editors.screens.regions import from_view

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.screens.areas import Located, windows
from rasm.image_data.color.views import viewed, working_space
from rasm.nodes.graphs.topology import Graph
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, ContentHash
from rasm.records.traversal import grouped
from rasm.render_sessions.previews.capture import Readback
from rasm.render_sessions.previews.fingerprints import content_fingerprint
from rasm.render_sessions.previews.lighting import PreviewLighting
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.revisions import REVISIONS
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.thumbnails.cache import Cell, THUMBNAILS
from rasm.render_sessions.thumbnails.nodes import lighting_for, rendered
from rasm.render_sessions.thumbnails.settings import NODE_EDITORS, NODE_PREVIEWS, NodePreviews
from rasm.render_sessions.thumbnails.targets import Editor, PreviewTarget, RenderKind, targets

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


# --- [OPERATIONS] -----------------------------------------------------------------------


def schedule_thumbnails(identity: Identity, preview: PreviewScene, signal: Signal, /) -> Outcome[tuple[PreviewJob, ...]]:
    """Updates what each editor shows and returns a job for every picture the cache lacks."""
    held, metrics, config = THUMBNAILS[identity], Metrics.read(), PyOpenColorIO.GetCurrentConfig()

    def planned(settings: NodePreviews) -> Outcome[tuple[PreviewJob, ...]]:
        host = bpy.app.version, bpy.app.build_hash, config.getCacheID(config.getCurrentContext()), working_space()

        @cache
        def lit(kind: RenderKind) -> Outcome[Light]:
            lighting = lighting_for(kind, settings.lighting)
            return lighting.prepared().map(lambda found: (lighting, *found))

        @cache
        def scened(scene: bpy.types.Scene) -> Outcome[tuple[Snapshot, DisplayView, tuple[float, ...]]]:
            return preview.engine(scene).map(lambda engine: (engine, viewed(scene), (scene.frame_current_final, scene.render.fps, scene.render.fps_base) if settings.frames else ()))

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
                    row.target: (REVISIONS[identity].revision(row.scene), digest((*(hashes[node] for node in row.nodes), *others))) for row, others in zip(fresh, sources, strict=True)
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
            draw = partial(draw_thumbnail, identity, preview, signal, config, settings.limit, pinned)
            return signal.fired(changed=changed).map(
                lambda _: tuple(
                    PreviewJob(place=row.target, key=picture.key, rank=row.rank, run=partial(draw, picture), playback=settings.frames)
                    for row, picture in zip(rows, pictures, strict=True)
                    if picture.key not in held.textures.held
                )
            )

        views = node_views(identity) if settings.enabled else {}
        return (
            accumulated(wanted(identity, settings, metrics, editor, view) for editor, view in views.items())
            .map(lambda parts: tuple(chain.from_iterable(parts)))
            .bind(lambda rows: read(rows).bind(lambda _: accumulated(map(thumbnail, rows))).bind(partial(queued, rows)))
        )

    return NODE_PREVIEWS.read(identity).bind(planned)


def node_views(identity: Identity, /) -> Mapping[Editor, NodeView]:
    """Finds the previewed node editors on screen, logging one whose modifier or group path is ambiguous."""

    def read(at: Located) -> tuple[tuple[Editor, NodeView], ...]:
        match at.area.spaces.active:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree) as space:
                scene = at.window.scene
                editors = identity.telemetry.settled(Editor.of(space, scene)).to_list()
                return tuple(
                    (editor, NodeView(scene=scene, space=space, tree=tree, regions=(region,))) for found in editors for editor in found.to_list() for region in at.region_of().to_option().to_list()
                )
            case _:
                return ()

    shown = grouped(chain.from_iterable(map(read, NODE_EDITORS.located(windows()))))
    return {editor: msgspec.structs.replace(views[0], regions=tuple(region for view in views for region in view.regions)) for editor, views in shown.items()}


def wanted(identity: Identity, settings: NodePreviews, metrics: Metrics, editor: Editor, view: NodeView, /) -> Outcome[tuple[Wanted, ...]]:
    """Sizes the outputs one editor shows to their frames, ranking edited nodes before visible ones and those before the rest."""
    parents = tuple(parent.nodes[name] for item, name in zip(view.space.path, editor.groups) if (parent := item.node_tree) is not None)
    visible = tuple(Rect(x=0.0, y=0.0, width=region.width, height=region.height) for region in view.regions)
    longest = max((max(rect.width, rect.height) for rect in visible), default=0.0)

    def ranked(node: bpy.types.Node, frame: Rect) -> PreviewPriority:
        overlaps = (placed.intersection(window) for region, window in zip(view.regions, visible, strict=True) for placed in from_view(region, frame).to_list())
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

    return targets(identity, editor, view.tree, settings).map(sized)


def draw_thumbnail(identity: Identity, preview: PreviewScene, signal: Signal, config: PyOpenColorIO.Config, limit: int, pinned: frozenset[Hashable], picture: Thumbnail, /) -> Outcome[None]:
    """Shows a picture from its file, else renders it and stores the file."""
    held, name = THUMBNAILS[identity], identity.identifier(PreviewScene.value)

    def shown(plane: NDArray[numpy.float32], value: Option[float]) -> Outcome[None]:
        return held.textures.stored(picture.key, plane, limit, pinned, metadata=value).bind(lambda _: signal.fired())

    def stored(read: Readback) -> Outcome[None]:
        """Keeps a file only while the scene is as it was when its content was hashed."""
        unchanged = picture.target.editor.scene.resolve().map(lambda scene: REVISIONS[identity].revision(scene) == picture.revision).default_value(value=False)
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
            rendered(identity, preview, picture.target, picture.size, picture.lighting, picture.world)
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
