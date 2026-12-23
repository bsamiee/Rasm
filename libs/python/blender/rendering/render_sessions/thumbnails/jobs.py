"""Discovers visible nodes and schedules thumbnail renders."""

from collections import Counter
from collections.abc import Hashable, Mapping
from functools import cache, partial
import itertools

import bpy
from expression import NOTHING, Ok, Option, Some
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.operations.motion import rate
from rasm.datablocks.ids.references import Handle
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.drawing.handlers import Signal
from rasm.editors.resources.theme import Metrics
from rasm.editors.screens.areas import areas, Located
from rasm.editors.screens.regions import view_scale
from rasm.image_data.color.views import viewed, working_space
from rasm.nodes.graphs.topology import Graph
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import accumulated, Outcome
from rasm.records.stores import content_hash, ContentHash
from rasm.render_sessions.previews.fingerprints import content_fingerprint
from rasm.render_sessions.previews.lighting import PreviewLighting
from rasm.render_sessions.previews.pending import PreviewJob, PreviewPriority
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.thumbnails.cache import cache_thumbnail, Cell, NODE_STATES, NODE_TEXTURES
from rasm.render_sessions.thumbnails.nodes import lighting_for
from rasm.render_sessions.thumbnails.settings import NODE_EDITOR, NODE_PREVIEWS, NodePreviews
from rasm.render_sessions.thumbnails.targets import Editor, PreviewTarget, RenderKind, targets

# --- [OPERATIONS] -----------------------------------------------------------------------


def schedule_thumbnails(identity: Identity, context: bpy.types.Context, preview: PreviewScene, signal: Signal) -> Outcome[tuple[PreviewJob, ...]]:
    """Updates editor cells and returns render jobs for missing thumbnail textures."""
    state, metrics = NODE_STATES[identity], Metrics.read()
    views: dict[Editor, tuple[bpy.types.Scene, bpy.types.SpaceNodeEditor, bpy.types.NodeTree, list[Located]]] = {}

    def located(found: Located) -> Outcome[None]:
        match found.area.spaces.active:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree) as space if NODE_EDITOR.holds(context, Some(space)):

                def kept(editors: Option[Editor]) -> None:
                    for editor in editors.to_list():
                        locations = found.within().to_option().to_list()
                        if locations:
                            views.setdefault(editor, (found.window.scene, space, tree, []))[3].extend(locations)

                return Editor.of(space, found.window.scene).map(kept)
            case _:
                return Ok(None)

    @cache
    def source(item: Handle[bpy.types.Object], modifier: str) -> Outcome[Option[ContentHash]]:
        """Reads each source's upstream content once in this feed."""
        return item.resolve().bind(lambda held: content_fingerprint(held, before_modifier=Some(modifier)))

    def keyed(
        node: bpy.types.Node,
        target: PreviewTarget,
        basis: ContentHash,
        nested_nodes: tuple[bpy.types.Node, ...],
        images: tuple[bpy.types.Image, ...],
        hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]],
    ) -> Outcome[Option[ContentHash]]:
        def joined_key(upstream: Option[ContentHash]) -> Option[ContentHash]:
            dependencies = (*(hashes[subject] for subject in (node, *nested_nodes, *images)), upstream)
            keys = tuple(key for held in dependencies for key in held.to_list())
            return Some(content_hash(PreviewTarget, basis, keys)) if len(keys) == len(dependencies) else NOTHING

        return source(target.editor.item, target.editor.modifier).map(joined_key)

    def planned(settings: NodePreviews, config: PyOpenColorIO.Config) -> Outcome[tuple[PreviewJob, ...]]:
        host, cache_id, working = (bpy.app.version, bpy.app.build_hash), config.getCacheID(config.getCurrentContext()), working_space()
        scale = settings.scale

        @cache
        def prepared(kind: RenderKind) -> Outcome[tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]]:
            lighting = lighting_for(kind, settings.lighting)
            return lighting.prepared().map(lambda found: (lighting, *found))

        @cache
        def scene_values(scene: bpy.types.Scene) -> Outcome[tuple[Snapshot, DisplayView, tuple[float, ...]]]:
            """Reads the native rendering basis once per source scene."""
            return preview.engine(scene).map(lambda engine: (engine, viewed(scene), (scene.frame_current_final, rate(scene)) if settings.frames else ()))

        def demanded(
            node: bpy.types.Node,
            target: PreviewTarget,
            size: int,
            nested_nodes: tuple[bpy.types.Node, ...],
            scene: bpy.types.Scene,
            lighting: tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]],
            hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]],
        ) -> Outcome[tuple[Hashable, DisplayView]]:
            def encoded(values: tuple[Snapshot, DisplayView, tuple[float, ...]]) -> Outcome[tuple[Hashable, DisplayView]]:
                engine, view, frame = values
                basis = content_hash(PreviewTarget, target.kind, target.socket, engine, size, lighting[0], view.content_key, frame, host, cache_id, working)
                return keyed(node, target, basis, nested_nodes, lighting[2], hashes).map(lambda found: (found.default_with(object), view))

            return scene_values(scene).bind(encoded)

        def viewed_in(
            editor: Editor, scene: bpy.types.Scene, space: bpy.types.SpaceNodeEditor, tree: bpy.types.NodeTree, locations: list[Located]
        ) -> Outcome[tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, PreviewPriority], ...]]:
            def rows(
                nested_nodes: tuple[bpy.types.Node, ...], found: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget], ...]
            ) -> tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, PreviewPriority], ...]:
                counts, active = Counter(target.node for _node, _socket, target in found), tree.nodes.active

                def each(
                    node: bpy.types.Node, socket: bpy.types.NodeSocket, target: PreviewTarget
                ) -> tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, PreviewPriority]:
                    size = round(node.width * metrics.scale * scale / (2 if counts[target.node] > 1 else 1))
                    location = node.location_absolute
                    rank = (
                        PreviewPriority.ACTIVE
                        if node.select or node == active
                        else PreviewPriority.SHOWN
                        if any(
                            0 <= column < region.width and 0 <= row < region.height
                            for at in locations
                            for region in at.region.to_list()
                            for factor in (view_scale(at.area),)
                            for column, row in (map(int, region.view2d.view_to_region(location.x * factor, location.y * factor, clip=False)),)
                        )
                        else PreviewPriority.REST
                    )
                    return node, socket, target, size, nested_nodes, scene, rank

                return tuple(itertools.starmap(each, found))

            parents = tuple(parent.nodes[name] for item, name in zip(space.path, editor.groups) if (parent := item.node_tree) is not None)
            return targets(identity, editor, tree, settings).map(lambda found: rows(parents, found))

        def hashed(
            candidates: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, PreviewPriority], ...],
        ) -> Outcome[tuple[PreviewJob, ...]]:
            roots = tuple(dict.fromkeys(root for node, _socket, _target, _size, nested_nodes, _scene, _rank in candidates for root in (node, *nested_nodes)))

            def ready(
                lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]], hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]]
            ) -> Outcome[tuple[PreviewJob, ...]]:
                return accumulated(
                    demanded(node, target, size, nested_nodes, scene, lighting[target.kind], hashes).map(lambda found: (socket, target, size, found[0], rank, found[1]))
                    for node, socket, target, size, nested_nodes, scene, rank in candidates
                ).bind(partial(scheduled, lighting))

            def read(lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]]) -> Outcome[tuple[PreviewJob, ...]]:
                subjects: tuple[bpy.types.Node | bpy.types.Image, ...] = (*roots, *tuple(dict.fromkeys(image for _lighting, _world, images in lighting.values() for image in images)))
                return content_fingerprint(subjects).bind(lambda digests: ready(lighting, dict(zip(subjects, digests))))

            return accumulated(prepared(kind).map(lambda found: (kind, found)) for kind in dict.fromkeys(target.kind for _node, _socket, target, _size, _nested, _scene, _rank in candidates)).bind(
                lambda lighting: read(dict(lighting))
            )

        def scheduled(
            lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]],
            plans: tuple[tuple[bpy.types.NodeSocket, PreviewTarget, int, Hashable, PreviewPriority, DisplayView], ...],
        ) -> Outcome[tuple[PreviewJob, ...]]:
            state.demands = {target: demand for _socket, target, _size, demand, _rank, _view in plans}
            kept = frozenset(demand for _socket, _target, _size, demand, held, _view in plans if held is not PreviewPriority.REST)
            cells = {
                editor: tuple(Cell(node=target.node, key=demand, label=socket.name) for socket, target, _size, demand, _rank, _view in group)
                for editor, group in itertools.groupby(plans, key=lambda plan: plan[1].editor)
            }
            changed, state.cells = cells != state.cells, cells
            textures = NODE_TEXTURES[identity]
            return signal.fired(changed=changed).map(
                lambda _: tuple(
                    PreviewJob(
                        place=target,
                        key=demand,
                        rank=rank,
                        run=partial(cache_thumbnail, preview, signal, identity, target, demand, size, kept, settings.limit, light, world, config, view),
                        playback=settings.frames,
                    )
                    for _socket, target, size, demand, rank, view in plans
                    if demand not in textures.held
                    for light, world, _images in (lighting[target.kind],)
                )
            )

        return accumulated(viewed_in(editor, *sources) for editor, sources in views.items()).map(lambda parts: tuple(itertools.chain.from_iterable(parts))).bind(hashed)

    return NODE_PREVIEWS.read(identity).bind(
        lambda settings: (rooted(bpy.types.WindowManager, context).bind(lambda manager: accumulated(map(located, areas(manager.windows)))).map(lambda _: None) if settings.enabled else Ok(None)).bind(
            lambda _: planned(settings, PyOpenColorIO.GetCurrentConfig())
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
