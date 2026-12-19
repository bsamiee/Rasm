"""Geometry node thumbnails, their editor controls, and rendered image storage."""

from collections import Counter
from collections.abc import Callable, Hashable, Mapping
from contextlib import nullcontext
from enum import auto, Enum
from functools import cache, cached_property, partial, reduce
import itertools
from itertools import groupby
import math
import os
from pathlib import Path
from typing import Annotated, ClassVar, Final

from bl_ui.space_node import NODE_MT_context_menu
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.color.processors import DisplayView, WorkingSpace
from rasm.imaging.files.buffers import Depth
from rasm.imaging.files.formats import Format, Storage
from rasm.imaging.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, Reason
from rasm.records.fields import Retention
from rasm.records.stores import content_hash, ContentHash, removed

from ...commands.invocations import Save
from ...commands.keymaps import Chord, Keymap
from ...commands.operators import Answer, Call, Done, Empty, Operator, tallied, Unchanged
from ...commands.placements import Placement
from ...data.ids.images import loaded, Tag
from ...data.ids.references import Handle
from ...data.lifecycle.events import updated
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, DepsgraphHandler, Resource, UnitHandler
from ...data.rna.conditions import Present, Setting
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.enums import case_choices, choices, enum_choices
from ...data.rna.paths import rooted
from ...data.rna.snapshots import Snapshot
from ...nodes.graph import Graph
from ...ui.drawing.canvas import Align, Canvas, DrawType, FontStyle, Rect
from ...ui.drawing.handlers import Drawing, Overlay, Signal
from ...ui.elements.menus import Append
from ...ui.elements.panels import Preference
from ...ui.layout.members import Member
from ...ui.layout.rows import Layout, OperatorButton, Property, Row
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from ...ui.resources.previews import Textures
from ...ui.resources.theme import display_color, Metrics, Spacing
from ...ui.screens.areas import AreaQuery, areas, Located, view_scale
from ..color.spaces import viewed, working_space
from ..compositor.motion import rate
from ..outputs.results import INTERMEDIATES
from ._nodes import CLAY, lighting_for, rendered, SWATCH
from ._targets import Editor, enclosing, PreviewScope, PreviewTarget, RenderKind, SETTING, targets
from .capture import Readback
from .fingerprints import fingerprinted
from .queue import Job, Latest, PreviewFeed, PreviewQueue, Rank
from .runtime import Ambient, PreviewLighting, PreviewMesh, PreviewScene, Studio

# --- [TYPES] ----------------------------------------------------------------------------


class Position(Enum):
    """Side of a node its thumbnails sit on."""

    ABOVE = auto()
    BELOW = auto()
    LEFT = auto()
    RIGHT = auto()


# --- [CONSTANTS] ------------------------------------------------------------------------

SURFACES: Final = choices(item for item in Descriptor.of(bpy.types.Material, ("preview_render_type",), bpy.types.EnumProperty).prop.enum_items if item.identifier in PreviewMesh.__members__)
THUMBNAIL_SUFFIX: Final = ".exr"
THUMBNAIL_SUFFIXES: Final[tuple[str, *tuple[str, ...]]] = (THUMBNAIL_SUFFIX, *(suffix for row in Format.writable() for suffix in row.suffixes))
ACTIVE_NODE: Final = Member(root=bpy.types.SpaceNodeEditor, path=("edit_tree", "nodes", "active"))

# --- [MODELS] ---------------------------------------------------------------------------


DEFAULT_LIGHTING: Final = PreviewLighting()


class NodePreviews(bpy.types.PropertyGroup):
    """Node preview settings of extension preferences, the previews rendering under their lighting and drawing by their thumbnail members."""

    enabled: Annotated[bool, bpy.props.BoolProperty(name="Show Previews", description="Thumbnails over node editor nodes", default=True)]
    automatic: Annotated[bool, bpy.props.BoolProperty(name="Auto Update", description="Changed nodes render again", default=True)]
    scope: Annotated[str, bpy.props.EnumProperty(name="Scope", description="Nodes that take a thumbnail", items=enum_choices(PreviewScope))]
    every: Annotated[bool, bpy.props.BoolProperty(name="All Linked Outputs", description="Every linked output side by side")]
    frames: Annotated[bool, bpy.props.BoolProperty(name="Follow Frame", description="Render again on frame change and during playback")]
    fields: Annotated[bool, bpy.props.BoolProperty(name="Field Nodes", description="Shader nodes of geometry trees as swatches", default=True)]
    surface: Annotated[str, bpy.props.EnumProperty(name="Surface", description="Shader preview surface", items=SURFACES, default=DEFAULT_LIGHTING.surface.name)]
    ambient: Annotated[str, bpy.props.EnumProperty(name="Ambient", description="Shader preview ambient light", items=case_choices(Ambient), default=Studio.__name__)]
    world: Annotated[str, bpy.props.StringProperty(name="World", description="Studio light environment", default=Studio().name)]
    strength: Annotated[float, bpy.props.FloatProperty(name="World Light", description="Ambient light strength", min=0.0, max=10.0, default=DEFAULT_LIGHTING.strength)]
    key: Annotated[float, bpy.props.FloatProperty(name="Key Light", description="Key sun strength", min=0.0, max=20.0, default=DEFAULT_LIGHTING.key)]
    scale: Annotated[float, bpy.props.FloatProperty(name="Thumbnail Size", description="Share of node width", subtype="FACTOR", min=0.25, max=3.0, default=1.0)]
    position: Annotated[str, bpy.props.EnumProperty(name="Position", description="Node side holding thumbnail", items=enum_choices(Position))]
    use_enlarge: Annotated[bool, bpy.props.BoolProperty(name="Enlarge Active Node", description="Active node thumbnail larger on top")]
    enlarge: Annotated[float, bpy.props.FloatProperty(name="Enlarge", description="Active node scale while enlarged", min=1.25, max=6.0, default=2.5)]
    checker: Annotated[bool, bpy.props.BoolProperty(name="Checkerboard", description="Theme checker behind thumbnails")]
    show_values: Annotated[bool, bpy.props.BoolProperty(name="Show Values", description="Number on uniform swatches", default=True)]
    limit: Annotated[int, bpy.props.IntProperty(name="Cached Thumbnails", description="Thumbnails kept in GPU memory and on disk", min=16, max=4096, default=256)]

    @property
    def lighting(self) -> PreviewLighting:
        """Shader preview lighting."""
        ambient = msgspec.convert({"kind": self.ambient, "name": self.world}, Ambient.__value__)
        return PreviewLighting(surface=PreviewMesh[self.surface], ambient=ambient, strength=self.strength, key=self.key)


NODE_PREVIEWS: Final = Preference(key="node_previews", form=NodePreviews)


class Cell(msgspec.Struct, frozen=True, kw_only=True):
    """Node thumbnail cell."""

    node: str
    key: Hashable
    label: str
    value: Option[float] = NOTHING


class ThumbnailSettings(msgspec.Struct, frozen=True, kw_only=True):
    """Settings a thumbnail's content hash covers."""

    kind: RenderKind
    socket: str
    engine: Snapshot
    size: int
    lighting: PreviewLighting
    view: DisplayView
    frame: tuple[float, ...]
    host: tuple[tuple[int, ...], bytes]
    config: str
    working: WorkingSpace


class ThumbnailExport(bpy.types.PropertyGroup):
    """Exported thumbnail size and image load after write."""

    size: Annotated[int, bpy.props.IntProperty(name="Size", description="Image side in pixels", subtype="PIXEL", min=256, max=2048, default=512)]
    opened: Annotated[bool, bpy.props.BoolProperty(name="Open Image", description="Load written image", default=True)]


class NodeState:
    """Per-package target demands and editor cells."""

    __slots__ = ("cells", "demands")

    def __init__(self) -> None:
        """Holds no demand or cell."""
        self.demands: Latest[PreviewTarget, Hashable, None] = Latest()
        self.cells: dict[Editor, tuple[Cell, ...]] = {}


NODE_STATES: Final = Resource[NodeState](made=lambda _identity: nullcontext(NodeState()), renewed=Some(lambda _held: NodeState()))
NODE_TEXTURES: Final = Resource[Textures[Option[float]]](made=lambda _identity: nullcontext(Textures()))


class NodeThumbnails(msgspec.Struct, frozen=True, kw_only=True):
    """Drawn part placing cells beside nodes."""

    draw_type: ClassVar[DrawType] = "POST_VIEW"
    identity: Identity

    def read(self, _metrics: Metrics, /) -> Outcome[Option[tuple[NodePreviews, tuple[Cell, ...]]]]:
        """Reads the node preview preference and editor cells while previews show."""
        match bpy.context.space_data, bpy.context.scene:
            case bpy.types.SpaceNodeEditor() as space, bpy.types.Scene() as scene:
                return NODE_PREVIEWS.read(self.identity).bind(
                    lambda settings: (
                        Editor.of(space, scene).map(lambda editor: editor.map(lambda found: (settings, NODE_STATES[self.identity].cells.get(found, ())))) if settings.enabled else Ok(NOTHING)
                    )
                )
            case _:
                return Ok(NOTHING)

    def drawn(self, state: tuple[NodePreviews, tuple[Cell, ...]], canvas: Canvas) -> None:
        """Draws cells beside nodes, active node grid last."""
        (settings, shown), metrics = state, canvas.metrics
        theme, style = metrics.preferences.themes[0], metrics.preferences.ui_styles[0].widget
        cache_tex, points, pad, gap, checker = NODE_TEXTURES[self.identity], metrics.font(style), metrics.spaced(Spacing.BUTTON_Y), metrics.spaced(Spacing.TEMPLATE), metrics.checker()
        position = Position[settings.position]

        def cell(item: Cell, rect: Rect, *, labeled: bool, view: bpy.types.View2D) -> None:
            inner = Rect(x=rect.x + pad, y=rect.y + pad, width=rect.width - 2 * pad, height=rect.height - 2 * pad)
            center = (rect.x + rect.width / 2, rect.y + rect.height / 2)
            canvas.frame(rect, fill=display_color(theme.node_editor.node_backdrop), edge=display_color(theme.node_editor.wire), radius=0.0)
            match settings.checker:
                case True:
                    canvas.checkered(inner, checker)
                case False:
                    pass
            seq.iter(lambda held: canvas.picture(held[0], inner, blend="ALPHA_PREMULT"))(cache_tex.shown(item.key).to_list())
            seq.iter(lambda text: canvas.label(text, at=center, color=canvas.theme.text_hi, style=FontStyle(size=style, align=Align.CENTER)))(
                item.value.filter(lambda _: settings.show_values).map(lambda value: f"{value:.4g}").filter(lambda text: canvas.measured(text, FontStyle(size=points))[0] <= inner.width).to_list()
            )
            match labeled:
                case True:
                    canvas.clipped(rect, lambda: canvas.label(item.label, at=(inner.x, inner.y), color=canvas.theme.text, style=FontStyle(size=points)), view=Some(view))
                case False:
                    pass

        def grid(node: bpy.types.Node, cells: tuple[Cell, ...], grown: float, view: bpy.types.View2D) -> None:
            columns, scale = 2 if len(cells) > 1 else 1, metrics.scale
            left, top = node.location_absolute[0] * scale, node.location_absolute[1] * scale
            side = node.width * scale * settings.scale * grown / columns
            width, height = side * columns, side * math.ceil(len(cells) / columns)
            match position:
                case Position.ABOVE:
                    x, y = left, top + gap
                case Position.BELOW:
                    x, y = left, top - node.dimensions[1] - gap - height
                case Position.LEFT:
                    x, y = left - gap - width, top - height
                case Position.RIGHT:
                    x, y = left + node.dimensions[0] + gap, top - height
            seq.iter(lambda pair: cell(pair[0], pair[1], labeled=columns > 1, view=view))(
                (item, Rect(x=x + (index % columns) * side, y=y + height - (index // columns + 1) * side, width=side, height=side)) for index, item in enumerate(cells)
            )

        match canvas.space, bpy.context.region:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree), bpy.types.Region() as region:
                pass
            case _:
                return

        def name(item: Cell) -> str:
            return item.node

        cells = {node: tuple(items) for node, items in groupby(sorted(shown, key=name), key=name)}
        active = tuple(option.of_optional(tree.nodes.active).filter(lambda _: settings.use_enlarge).to_list())
        seq.iter(lambda node: grid(node, cells[node.name], settings.enlarge if node in active else 1.0, region.view2d))(
            node for node in (*tuple(node for node in tree.nodes if node not in active), *active) if node.name in cells and node.width * metrics.scale >= metrics.unit / 2
        )


class NodePreview(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Per-node preview controls and drawing for Geometry Nodes editors."""

    # --- [STATE]

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING
    preview: PreviewScene = PreviewScene()
    signal: Signal = msgspec.field(default_factory=Signal)
    key: ClassVar[Key] = NODE_PREVIEWS.key
    condition: ClassVar[Setting] = Setting(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("tree_type",), bpy.types.EnumProperty), accepted=(bpy.types.GeometryNodeTree.__name__,))

    # --- [COMMANDS]

    @cached_property
    def toggle(self) -> Operator[Empty]:
        """Command toggling node editor thumbnails."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.toggle_node_previews)

    @cached_property
    def enlarge(self) -> Operator[Empty]:
        """Command toggling the larger active node thumbnail."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.enlarge_node_preview)

    @cached_property
    def refresh(self) -> Operator[Empty]:
        """Command rendering every thumbnail again."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.refresh_node_previews)

    @cached_property
    def clear(self) -> Operator[Empty]:
        """Command removing cached and stored thumbnails."""
        return Operator(form=Empty, options=frozenset(), condition=Some(self.condition), run=self.clear_node_previews)

    @cached_property
    def export(self) -> Operator[ThumbnailExport]:
        """Command writing the active node thumbnail to an image file."""
        active = Present(descriptor=Descriptor.of(ACTIVE_NODE.root, ACTIVE_NODE.path, bpy.types.PointerProperty))
        return Operator(form=ThumbnailExport, options=frozenset(), condition=Some(self.condition & active), invoke=Some(Save(extensions=lambda _: THUMBNAIL_SUFFIXES)), run=self.export_node_preview)

    def flipped(self, call: Call[Empty], change: Callable[[NodePreviews], Outcome[object]]) -> Outcome[Answer]:
        """Writes the change into the preference and refreshes thumbnails."""
        return NODE_PREVIEWS.read(call.identity).bind(change).bind(lambda _: self.signal.fired()).map(lambda _: PreviewQueue.invalidate(call.identity, feed=self.jobs)).map(lambda _: Done())

    def toggle_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Toggle node editor thumbnails."""
        return self.flipped(call, lambda held: written(held, ("enabled",), not held.enabled))

    def enlarge_node_preview(self, call: Call[Empty]) -> Outcome[Answer]:
        """Toggle the larger active node thumbnail on top."""
        return self.flipped(call, lambda held: written(held, ("use_enlarge",), not held.use_enlarge))

    def refresh_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Render every thumbnail again."""
        return self.rerendered(call.identity).map(lambda _: Done())

    def clear_node_previews(self, call: Call[Empty]) -> Outcome[Answer]:
        """Empty texture cache, held values, and previews folder, then render every thumbnail again."""
        return thumbnail_paths(call.identity).bind(lambda files: self.rerendered(call.identity, Some(files)).map(lambda _: Done(notes=(("INFO", f"Removed {len(files)} stored thumbnails"),))))

    def export_node_preview(self, call: Call[ThumbnailExport]) -> Outcome[Answer]:
        """Write the active node thumbnail to an image file in the scene display space."""
        shown = joined(
            lambda space_node_editor, scene: Editor.of(space_node_editor, scene).bind(
                lambda editor: editor.bind(
                    lambda held: option.of_optional(space_node_editor.edit_tree).bind(lambda tree: option.of_optional(tree.nodes.active).map(lambda node: (held, tree, node)))
                ).to_result_with(partial(Fault.of, Reason.ABSENT, "SpaceNodeEditor.edit_tree.nodes", member="active"))
            ),
            rooted(bpy.types.SpaceNodeEditor, call.context),
            rooted(bpy.types.Scene, call.context),
        )

        def chosen(editor: Editor, tree: bpy.types.NodeTree, node: bpy.types.Node, settings: NodePreviews) -> Outcome[PreviewTarget]:
            return targets(call.identity, editor, tree, settings).bind(
                lambda found: option.of_optional(next((target for source, _socket, target in found if source == node), None)).to_result_with(
                    partial(Fault.of, Reason.ABSENT, tree.nodes, member=node.name)
                )
            )

        def wrote(target: PreviewTarget, settings: NodePreviews) -> Outcome[Path]:
            path = call.paths[0]
            lighting = lighting_for(target.kind, settings.lighting)
            config = PyOpenColorIO.GetCurrentConfig()

            def staged(scene: bpy.types.Scene, world: Graph, depth: Format) -> Outcome[Path]:
                view = viewed(scene)
                return (
                    rendered(call.identity, self.preview, target, call.properties.size, lighting, world)
                    .bind(lambda readback: readback.formed(view, config))
                    .bind(lambda readback: ImageFile(pixels=readback.plane, colorspace=readback.colorspace).written(path, Storage(depth=depth.depths[-1]), {}, config))
                )

            return joined(lambda scene, prepared, depth: staged(scene, prepared[0], depth), target.editor.scene.resolve(), lighting.prepared(), Format.of(path))

        return (
            joined(lambda shown_parts, node_previews: chosen(*shown_parts, node_previews).bind(lambda target: wrote(target, node_previews)), shown, NODE_PREVIEWS.read(call.identity))
            .bind(lambda name: loaded(str(name), Tag()).map(lambda _: name) if call.properties.opened else Ok(name))
            .map(lambda name: Done.wrote((name,)))
        )

    # --- [THUMBNAILS]

    def thumbnailed(
        self,
        identity: Identity,
        target: PreviewTarget,
        demand: Hashable,
        token: object,
        size: int,
        kept: frozenset[Hashable],
        limit: int,
        lighting: PreviewLighting,
        world: Graph,
        config: PyOpenColorIO.Config,
        view: DisplayView,
    ) -> Outcome[None]:
        """Renders a target into texture cache and previews folder, its uniform value held and stored as a typed header attribute."""
        state = NODE_STATES[identity]

        def pruned() -> Outcome[None]:
            return (
                thumbnail_paths(identity)
                .bind(
                    lambda paths: catch(lambda: sorted(paths, key=lambda path: path.stat().st_mtime), exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, thumbnail_folder(identity)))
                )
                .bind(lambda found: accumulated(removed(path) for path in found[:-limit]))
                .map(lambda _: None)
            )

        def stored(readback: Readback, name: str) -> Outcome[None]:
            number = readback.uniform

            def written_file(digest: ContentHash) -> Outcome[None]:
                header = OpenImageIO.ImageSpec()
                seq.iter(lambda held: header.attribute(name, held))(number.to_list())
                return (
                    ImageFile(pixels=readback.plane, colorspace=readback.colorspace, header=header)
                    .written(thumbnail_file(identity, digest), Storage(depth=Depth.HALF), {}, config)
                    .bind(lambda _: pruned())
                )

            return (
                NODE_TEXTURES[identity]
                .stored(demand, readback.plane, limit, kept, metadata=number)
                .bind(lambda _: written_file(demand) if isinstance(demand, bytes) else Ok(None))
                .bind(lambda _: self.signal.fired())
                if state.demands.published(target, token, None)
                else Ok(None)
            )

        return (
            rendered(identity, self.preview, target, size, lighting, world)
            .bind(lambda readback: readback.formed(view, config))
            .bind(lambda readback: stored(readback, identity.identifier(PreviewScene.value)))
        )

    # --- [FEED]

    def jobs(self, identity: Identity, context: bpy.types.Context) -> Outcome[tuple[Job, ...]]:
        """Writes editor cells and returns a job per target key neither cache nor folder holds."""
        state, metrics = NODE_STATES[identity], Metrics.read()
        inventory = cache(lambda: thumbnail_paths(identity).map(frozenset[Path]))
        views: dict[Editor, tuple[bpy.types.Scene, bpy.types.SpaceNodeEditor, bpy.types.NodeTree, list[Located]]] = {}

        def located(found: Located) -> Outcome[None]:
            match found.area.spaces.active:
                case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree) as space if self.condition.holds(context, Some(space)):

                    def kept(editors: Option[Editor]) -> None:
                        seq.iter(lambda at: seq.iter(lambda editor: views.setdefault(editor, (found.window.scene, space, tree, []))[3].append(at))(editors.to_list()))(
                            found.within().to_option().to_list()
                        )

                    return Editor.of(space, found.window.scene).map(kept)
                case _:
                    return Ok(None)

        @cache
        def source(item: Handle[bpy.types.Object], modifier: str) -> Outcome[Option[ContentHash]]:
            """Reads each source's upstream content once in this feed."""
            return item.resolve().bind(lambda held: fingerprinted(held, before_modifier=Some(modifier)))

        def keyed(
            node: bpy.types.Node,
            target: PreviewTarget,
            basis: ThumbnailSettings,
            nested_nodes: tuple[bpy.types.Node, ...],
            images: tuple[bpy.types.Image, ...],
            hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]],
        ) -> Outcome[Option[ContentHash]]:
            return source(target.editor.item, target.editor.modifier).map(
                lambda upstream: reduce(
                    lambda own, key: own.map2(lambda held, current: content_hash(PreviewTarget, held, current), key),
                    (*tuple(hashes[parent] for parent in nested_nodes), *tuple(hashes[image] for image in images), upstream),
                    hashes[node].map(lambda own: content_hash(PreviewTarget, basis, own)),
                )
            )

        def restored_file(key: ContentHash, path: Path, config: PyOpenColorIO.Config, name: str, limit: int, kept: frozenset[Hashable]) -> Outcome[None]:
            def cached(image: ImageFile) -> Outcome[None]:
                number = option.of_optional(try_downcast(float, image.header.getattribute(name)))
                return (
                    NODE_TEXTURES[identity]
                    .stored(key, image.pixels, limit, kept, metadata=number)
                    .bind(lambda _: catch(os.utime, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))
                    .map(lambda _: None)
                )

            return read_file(path, config).bind(cached)

        def planned(settings: NodePreviews, config: PyOpenColorIO.Config, name: str) -> Outcome[tuple[Job, ...]]:
            host, cache_id, working = (bpy.app.version, bpy.app.build_hash), config.getCacheID(config.getCurrentContext()), working_space()
            scale = settings.scale

            @cache
            def prepared(kind: RenderKind) -> Outcome[tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]]:
                lighting = lighting_for(kind, settings.lighting)
                return lighting.prepared().map(lambda found: (lighting, *found))

            @cache
            def scene_values(scene: bpy.types.Scene) -> Outcome[tuple[Snapshot, DisplayView, tuple[float, ...]]]:
                """Reads the native rendering basis once per source scene."""
                return self.preview.engine(scene).map(lambda engine: (engine, viewed(scene), (scene.frame_current_final, rate(scene)) if settings.frames else ()))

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
                    basis = ThumbnailSettings(
                        kind=target.kind, socket=target.socket, engine=engine, size=size, lighting=lighting[0], view=view, frame=frame, host=host, config=cache_id, working=working
                    )
                    return keyed(node, target, basis, nested_nodes, lighting[2], hashes).map(lambda found: (found.default_with(object), view))

                return scene_values(scene).bind(encoded)

            def viewed_in(
                editor: Editor, scene: bpy.types.Scene, space: bpy.types.SpaceNodeEditor, tree: bpy.types.NodeTree, locations: list[Located]
            ) -> Outcome[tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank], ...]]:
                def rows(
                    nested_nodes: tuple[bpy.types.Node, ...], found: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget], ...]
                ) -> tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank], ...]:
                    counts, active = Counter(target.node for _node, _socket, target in found), tree.nodes.active

                    def each(
                        node: bpy.types.Node, socket: bpy.types.NodeSocket, target: PreviewTarget
                    ) -> tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank]:
                        size = round(node.width * metrics.scale * scale / (2 if counts[target.node] > 1 else 1))
                        location = node.location_absolute
                        rank = (
                            Rank.ACTIVE
                            if node.select or node == active
                            else Rank.SHOWN
                            if any(
                                0 <= column < region.width and 0 <= row < region.height
                                for at in locations
                                for region in at.region.to_list()
                                for factor in (view_scale(at.area),)
                                for column, row in (map(int, region.view2d.view_to_region(location.x * factor, location.y * factor, clip=False)),)
                            )
                            else Rank.REST
                        )
                        return node, socket, target, size, nested_nodes, scene, rank

                    return tuple(itertools.starmap(each, found))

                return combined(rows, enclosing(space), targets(identity, editor, tree, settings))

            def hashed(candidates: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget, int, tuple[bpy.types.Node, ...], bpy.types.Scene, Rank], ...]) -> Outcome[tuple[Job, ...]]:
                roots = tuple(dict.fromkeys(root for node, _socket, _target, _size, nested_nodes, _scene, _rank in candidates for root in (node, *nested_nodes)))

                def ready(
                    lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]], hashes: Mapping[bpy.types.Node | bpy.types.Image, Option[ContentHash]]
                ) -> Outcome[tuple[Job, ...]]:
                    return accumulated(
                        demanded(node, target, size, nested_nodes, scene, lighting[target.kind], hashes).map(lambda found: (socket, target, size, found[0], rank, found[1]))
                        for node, socket, target, size, nested_nodes, scene, rank in candidates
                    ).bind(partial(scheduled, lighting))

                def read(lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]]) -> Outcome[tuple[Job, ...]]:
                    subjects: tuple[bpy.types.Node | bpy.types.Image, ...] = (*roots, *tuple(dict.fromkeys(image for _lighting, _world, images in lighting.values() for image in images)))
                    return fingerprinted(subjects).bind(lambda digests: ready(lighting, dict(zip(subjects, digests))))

                return accumulated(prepared(kind).map(lambda found: (kind, found)) for kind in dict.fromkeys(target.kind for _node, _socket, target, _size, _nested, _scene, _rank in candidates)).bind(
                    lambda lighting: read(dict(lighting))
                )

            def scheduled(
                lighting: Mapping[RenderKind, tuple[PreviewLighting, Graph, tuple[bpy.types.Image, ...]]],
                plans: tuple[tuple[bpy.types.NodeSocket, PreviewTarget, int, Hashable, Rank, DisplayView], ...],
            ) -> Outcome[tuple[Job, ...]]:
                wanted = {target: demand for _socket, target, _size, demand, _rank, _view in plans}
                seq.iter(state.demands.held.__delitem__)(state.demands.held.keys() - wanted.keys())
                tokens = {target: state.demands.wanting(target, demand)[1] for target, demand in wanted.items()}
                kept = frozenset(demand for _socket, _target, _size, demand, held, _view in plans if held is not Rank.REST)

                def shown(ready: frozenset[Hashable]) -> Outcome[tuple[Job, ...]]:
                    cells = {
                        editor: tuple(
                            Cell(node=target.node, key=demand, label=socket.name, value=option.of_optional(NODE_TEXTURES[identity].held.get(demand)).bind(lambda held: held[1]))
                            for socket, target, _size, demand, _rank, _view in group
                        )
                        for editor, group in itertools.groupby(plans, key=lambda plan: plan[1].editor)
                    }
                    changed, state.cells = cells != state.cells, cells
                    return self.signal.fired(changed=changed).map(
                        lambda _: tuple(
                            Job(
                                place=target,
                                key=demand,
                                rank=rank,
                                run=partial(self.thumbnailed, identity, target, demand, tokens[target], size, kept, settings.limit, light, world, config, view),
                                playback=settings.frames,
                            )
                            for _socket, target, size, demand, rank, view in plans
                            if demand not in ready
                            for light, world, _images in (lighting[target.kind],)
                        )
                    )

                return (
                    accumulated(
                        Ok(Some(key))
                        if key in NODE_TEXTURES[identity].held
                        else (
                            inventory().bind(
                                lambda files: restored_file(key, path, config, name, settings.limit, kept).map(lambda _: Some(key)) if (path := thumbnail_file(identity, key)) in files else Ok(NOTHING)
                            )
                            if isinstance(key, bytes)
                            else Ok(NOTHING)
                        )
                        for key in dict.fromkeys(wanted.values())
                    )
                    .map(lambda parts: frozenset(key for part in parts for key in part.to_list()))
                    .bind(shown)
                )

            return accumulated(viewed_in(editor, *sources) for editor, sources in views.items()).map(lambda parts: tuple(itertools.chain.from_iterable(parts))).bind(hashed)

        return NODE_PREVIEWS.read(identity).bind(
            lambda settings: (
                rooted(bpy.types.WindowManager, context).bind(lambda manager: accumulated(map(located, areas(manager.windows)))).map(lambda _: None) if settings.enabled else Ok(None)
            ).bind(lambda _: planned(settings, PyOpenColorIO.GetCurrentConfig(), identity.identifier(PreviewScene.value)))
        )

    # --- [SECTIONS]

    def section(self, header: tuple[Row, ...] = ()) -> Section:
        """Returns node previews section: the commands and the active node settings."""

        def enabled(identity: Identity) -> Outcome[tuple[Property, ...]]:
            member = Member(root=NodePreviews, path=("enabled",), reach=Some(lambda _context: NODE_PREVIEWS.read(identity).to_option()))
            return Ok((Property(target=member),))

        return Section(
            key=self.key,
            header=header,
            opened=True,
            rows=(
                Layout(builder=Some(enabled)),
                *(OperatorButton(target=row) for row in (self.refresh, self.clear, self.export)),
                Section(
                    key=f"{self.key}_active",
                    title=Some("Active Node"),
                    holder=Some(ACTIVE_NODE),
                    store=Some(
                        Store(attachment=SETTING, retention=self.retention, fields={"output": lambda member: Property(target=member, search=Some(Member(root=bpy.types.Node, path=("outputs",))))})
                    ),
                ),
            ),
        )

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns preview declarations, state, resources, overlay, and event-driven handlers."""

        def forgotten(switch: Callable[[NodePreviews], bool]) -> Outcome[None]:
            def cleared(_settings: NodePreviews) -> None:
                NODE_STATES[identity].demands.cleared()
                PreviewQueue.invalidate(identity, feed=self.jobs)

            return NODE_PREVIEWS.read(identity).map(lambda settings: Some(settings).filter(switch).map(cleared).default_value(None))

        def dropped(scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
            return Ok(None) if scene.session_uid in INTERMEDIATES[identity] else forgotten(lambda settings: settings.automatic)

        area = AreaQuery(space=bpy.types.SpaceNodeEditor, shows=Some(self.condition))
        overlay = Overlay(drawing=Drawing(area=area, part=NodeThumbnails(identity=identity), refreshes=(self.signal,)))
        keymap = Keymap(
            keymap="Node Editor",
            bindings=((Chord(type="P", ctrl=1, alt=1), Placement(self.toggle)), (Chord(type="Z", ctrl=1, alt=1), Placement(self.enlarge)), (Chord(type="R", ctrl=1, alt=1), Placement(self.refresh))),
        )
        return (
            self.preview,
            INTERMEDIATES,
            SETTING,
            NODE_STATES,
            NODE_PREVIEWS,
            keymap,
            CLAY,
            SWATCH,
            NODE_TEXTURES,
            PreviewFeed(feed=self.jobs),
            self.toggle,
            self.enlarge,
            self.refresh,
            self.clear,
            mark_node_previews,
            self.export,
            Append(
                target=NODE_MT_context_menu, rows=(OperatorButton(target=mark_node_previews), OperatorButton(target=self.export), OperatorButton(target=self.refresh)), condition=Some(self.condition)
            ),
            overlay,
            DepsgraphHandler(handlers=bpy.app.handlers.depsgraph_update_post, body=partial(updated, (bpy.types.ID,), dropped)),
            UnitHandler(handlers=bpy.app.handlers.frame_change_post, body=lambda: forgotten(lambda settings: settings.frames)),
        )

    def rerendered(self, identity: Identity, paths: Option[tuple[Path, ...]] = NOTHING) -> Outcome[None]:
        """Removes held textures, failures, and demand files, or supplied files, for a fresh render."""
        state = NODE_STATES[identity]
        dropped = state.demands.held.copy()
        state.demands.cleared()
        PreviewQueue.forced(identity, dropped)
        NODE_TEXTURES[identity].cleared()
        files = paths.default_with(lambda: tuple(thumbnail_file(identity, key) for key in dict.fromkeys(key for key, _, _ in dropped.values()) if isinstance(key, bytes)))
        return accumulated(removed(path) for path in files).bind(lambda _: self.signal.fired())


# --- [OPERATIONS] -----------------------------------------------------------------------


def thumbnail_folder(identity: Identity) -> Path:
    """Folder holding an extension's stored thumbnails."""
    return identity.folder / NodePreview.key


def thumbnail_paths(identity: Identity) -> Outcome[tuple[Path, ...]]:
    """Stored thumbnail files of an extension."""
    folder = thumbnail_folder(identity)
    return catch(lambda: tuple(path for path in folder.iterdir() if path.suffix == THUMBNAIL_SUFFIX), exception=OSError)().or_else_with(
        lambda error: Ok(()) if isinstance(error, FileNotFoundError) else Error(Fault.of(Reason.UNREADABLE, folder, error))
    )


def thumbnail_file(identity: Identity, key: ContentHash) -> Path:
    """File storing the thumbnail of a content hash."""
    return thumbnail_folder(identity) / f"{key.hex()}{THUMBNAIL_SUFFIX}"


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Empty, condition=Some(NodePreview.condition & Setting(descriptor=Descriptor.of(bpy.types.SpaceNodeEditor, ("edit_tree", "is_editable"), bpy.types.BoolProperty))))
def mark_node_previews(call: Call[Empty]) -> Outcome[Answer]:
    """Toggle the node preview each selected node shows under the Marked scope."""
    match tuple(call.context.selected_nodes):
        case ():
            return Ok(Unchanged(reason="No node selected"))
        case nodes:
            edits = tuple(written(node, ("show_preview",), not node.show_preview) for node in nodes)
            return tallied(edits, (("INFO", f"Toggled {sum(edit.is_ok() for edit in edits)} node marks"),))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["NodePreview", "ThumbnailExport", "mark_node_previews"]
