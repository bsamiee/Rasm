"""Pictures of node outputs, each under a hash of what it is drawn from, kept on disk between sessions: geometry in clay, a field as a swatch."""

from collections import Counter
from collections.abc import Hashable, Mapping
from contextlib import ExitStack, nullcontext
from functools import cache, partial, reduce
from itertools import chain, islice
import os
from pathlib import Path
from typing import Final, override

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import gpu
from mathutils import Vector
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.drawing.textures import uploaded
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.rectangles import Rect
from rasm.addons.screens.areas import view_rect
from rasm.addons.theme import Metrics
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.image_data.color import display_view, working_space
from rasm.nodes.expressions.values import Expr
from rasm.nodes.groups.graphs import Graph
from rasm.nodes.trees.editing import active_output, group_tree, new_node, set_group_tree, tree_of
from rasm.nodes.trees.links import endpoints, new_link, socket_at
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import remove_file
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.execution.render import private
from rasm.render.node_previews.targets import Editor, NODE_PREVIEWS, node_views, NodePreviews, NodeView, PreviewTarget, RenderKind, targets
from rasm.render.previews.compositor import Staging
from rasm.render.previews.feeds import PreviewPriority
from rasm.render.previews.fingerprints import content_fingerprint, REVISIONS
from rasm.render.previews.scene import PreviewScene, Readback
from rasm.render.previews.studio import PreviewLighting
from rasm.render.view_layers.overrides import Clay

# --- [VALUES] ---------------------------------------------------------------------------

CLAY: Final = Ownership(kind=bpy.types.Material, key="preview_clay", persistence=Persistence.RUNTIME)
SWATCH: Final = Ownership(kind=bpy.types.Material, key="preview_swatch", persistence=Persistence.RUNTIME)

SUFFIX: Final = ".exr"
CLAY_AIM: Final = Vector((0.3, -0.6, 0.9)).normalized().to_track_quat("Z", "Y").to_euler()

# --- [TYPES] ----------------------------------------------------------------------------

type Picture = tuple[gpu.types.GPUTexture, Option[float]]
type Row = tuple[Cell, int, bpy.types.Scene, tuple[bpy.types.Node, ...]]


class Cell(msgspec.Struct, frozen=True, kw_only=True):
    """Place beside a node that shows one of its outputs."""

    target: PreviewTarget
    label: str
    rank: PreviewPriority


class Thumbnail(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Picture of one output, the same as another under one hash of everything both are drawn from."""

    key: Hashable
    size: int
    revision: int
    lighting: PreviewLighting
    view: DisplayView

    @override
    def __eq__(self, other: object, /) -> bool:
        return isinstance(other, Thumbnail) and other.key == self.key

    @override
    def __hash__(self) -> int:
        return hash(self.key)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [REQUESTS]


def wanted_pictures(addon: Addon, preview: PreviewScene, shown: Mapping[Cell, Thumbnail], /) -> Outcome[Mapping[Cell, Thumbnail]]:
    """Returns what the node editors on screen show, those already `shown` while an animation plays that the settings do not follow."""
    manager, config = bpy.context.window_manager, PyOpenColorIO.GetCurrentConfig()
    playing = manager is not None and any(window.screen.is_animation_playing for window in manager.windows)

    def asked(settings: NodePreviews) -> Outcome[Mapping[Cell, Thumbnail]]:
        if playing and not settings.frames:
            return Ok(shown)
        contents, metrics, revisions = CONTENTS[addon], Metrics.read(), REVISIONS[addon]
        host = bpy.app.version, bpy.app.build_hash, config.getCacheID(config.getCurrentContext()), working_space()

        @cache
        def light(kind: RenderKind) -> Outcome[tuple[PreviewLighting, tuple[str, int] | None]]:
            """Reads the light of a kind, with the file of its picture."""
            lighting = lighting_for(kind, settings.lighting)
            return lighting.image().map(lambda image: (lighting, None if image is None else _stamped(image)))

        @cache
        def scened(scene: bpy.types.Scene) -> Outcome[tuple[Snapshot, DisplayView, tuple[float, ...]]]:
            return preview.engine(scene).map(lambda engine: (engine, display_view(scene), (scene.frame_current_final, scene.render.fps, scene.render.fps_base) if settings.frames else ()))

        @cache
        def upstream(editor: Editor) -> Outcome[Option[ContentHash]]:
            """Hashes the object as it enters the previewed modifier."""
            return editor.item.resolve().bind(lambda item: content_fingerprint(item, before_modifier=Some(editor.modifier)))

        def read(rows: tuple[Row, ...]) -> Outcome[None]:
            """Hashes what new targets are drawn from, and those of a scene that changed where the settings follow it."""
            fresh = tuple(row for row in rows if (held := contents.get(row[0].target)) is None or (settings.automatic and held[0] != revisions.revision(row[2])))
            nodes = tuple(dict.fromkeys(node for *_, row_nodes in fresh for node in row_nodes))

            def digest(keys: tuple[Option[ContentHash], ...]) -> Hashable:
                """Joins the hashes, or marks content no hash covers so only its next read replaces the picture."""
                known = tuple(key for found in keys for key in found.to_list())
                return content_hash(PreviewTarget, known) if len(known) == len(keys) else object()

            def kept(hashes: tuple[Option[ContentHash], ...], sources: tuple[Option[ContentHash], ...]) -> None:
                by_node = dict(zip(nodes, hashes, strict=True))
                latest = {cell.target: (revisions.revision(scene), digest((*map(by_node.__getitem__, held), source))) for (cell, _, scene, held), source in zip(fresh, sources, strict=True)}
                current = {cell.target: latest.get(cell.target) or contents[cell.target] for cell, *_ in rows}
                contents.clear()
                contents.update(current)

            return combined(content_fingerprint(nodes), accumulated(upstream(row[0].target.editor) for row in fresh)).map(kept)

        def pictured(row: Row) -> Outcome[tuple[Cell, Thumbnail]]:
            (cell, size, scene, _), (revision, content) = row, contents[row[0].target]

            def keyed(basis: tuple[Snapshot, DisplayView, tuple[float, ...]], lit: tuple[PreviewLighting, tuple[str, int] | None]) -> tuple[Cell, Thumbnail]:
                (engine, view, frame), (lighting, image) = basis, lit
                drawn = content_hash(PreviewTarget, cell.target.kind, cell.target.socket, engine, size, lighting, image, view.content_key, frame, *host)
                key: Hashable = content_hash(Thumbnail, drawn, content) if isinstance(content, bytes) else (drawn, content)
                return cell, Thumbnail(key=key, size=size, revision=revision, lighting=lighting, view=view)

            return combined(scened(scene), light(cell.target.kind)).map(keyed)

        views = node_views(addon) if settings.enabled else {}
        found = accumulated(_cells(addon, settings, metrics, editor, view) for editor, view in views.items())
        rows = found.map(lambda parts: tuple(sorted(chain.from_iterable(parts), key=lambda row: row[0].rank))[: settings.limit])
        return rows.bind(lambda held: read(held).bind(lambda _: accumulated(map(pictured, held)))).map(dict[Cell, Thumbnail])

    return NODE_PREVIEWS.read(addon).bind(asked)


def _cells(addon: Addon, settings: NodePreviews, metrics: Metrics, editor: Editor, view: NodeView, /) -> Outcome[tuple[Row, ...]]:
    """Sizes the outputs one editor shows to their frames, ranking edited nodes before visible ones and those before the rest, each with the nodes its picture depends on."""
    parents = tuple(parent.nodes[name] for item, name in zip(view.space.path, editor.groups) if (parent := item.node_tree) is not None)
    visible = tuple(Rect(0.0, 0.0, region.width, region.height) for region in view.regions)
    longest = max((max(rect.width, rect.height) for rect in visible), default=0.0)

    def ranked(node: bpy.types.Node, frame: Rect) -> PreviewPriority:
        if node.select or node == view.tree.nodes.active:
            return PreviewPriority.ACTIVE
        overlaps = (placed.intersection(window) for region, window in zip(view.regions, visible, strict=True) for placed in view_rect(region, frame).to_list())
        return PreviewPriority.SHOWN if any(min(part.width, part.height) > 0.0 for part in overlaps) else PreviewPriority.REST

    def sized(found: tuple[tuple[bpy.types.Node, bpy.types.NodeSocket, PreviewTarget], ...]) -> tuple[Row, ...]:
        counts = Counter(target.node for _, _, target in found)
        return tuple(
            (Cell(target=target, label=socket.name, rank=ranked(node, frame)), max(1, round(min(side, longest))), view.scene, (node, *parents))
            for node, socket, target in found
            for frame, side in (settings.placed(node, counts[target.node], metrics),)
        )

    return targets(addon, editor, view.tree, settings).map(sized)


def _stamped(image: bpy.types.Image, /) -> tuple[str, int]:
    path = Path(bpy.path.abspath(image.filepath, library=image.library))
    return str(path), catch(path.stat, exception=OSError)().map(lambda found: found.st_mtime_ns).default_value(0)


# --- [PICTURES]


def draw_picture(addon: Addon, preview: PreviewScene, cell: Cell, picture: Thumbnail, /) -> Outcome[Picture]:
    """Reads a picture from its file, else renders it, and stores it while the scene is as it was when its content was hashed."""
    config, name, revisions = PyOpenColorIO.GetCurrentConfig(), addon.identifier(PreviewScene.value), REVISIONS[addon]
    path = picture_path(addon, picture)

    def stored(read: Readback, target: Path) -> Outcome[None]:
        header = OpenImageIO.ImageSpec()
        seq.iter(lambda value: header.attribute(name, value))(read.uniform.to_list())
        written = ImageFile(pixels=read.plane, colorspace=read.colorspace, header=header).written(target, Storage(depth=Depth.HALF), {}, config)
        return (
            combined(written, NODE_PREVIEWS.read(addon)).bind(lambda _, settings: picture_files(addon).bind(lambda files: accumulated(map(remove_file, files[: -settings.limit])))).map(lambda _: None)
        )

    def drawn() -> Outcome[Picture]:
        def shown(read: Readback) -> Outcome[Picture]:
            unchanged = cell.target.editor.scene.resolve().map(lambda scene: revisions.revision(scene) == picture.revision).default_value(value=False)
            if path is not None and unchanged:
                addon.log.faults(stored(read, path))
            return uploaded(read.plane).map(lambda texture: (texture, read.uniform))

        return rendered(addon, preview, cell.target, picture.size, picture.lighting, picture.view).bind(shown)

    def restored(image: ImageFile) -> Outcome[Picture]:
        if path is not None:
            addon.log.faults(catch(os.utime, exception=OSError)(path).map_error(partial(Fault.of, Reason.UNWRITABLE, path)))
        return uploaded(image.pixels).map(lambda texture: (texture, option.of_optional(try_downcast(float, image.header.getattribute(name)))))

    held = NOTHING if path is None or not path.is_file() else read_file(path, config).to_option()
    return held.map(restored).default_with(drawn)


def picture_path(addon: Addon, picture: Thumbnail, /) -> Path | None:
    """Returns the file of a picture, `None` for one drawn from content no hash covers."""
    return addon.folder / NODE_PREVIEWS.key / f"{picture.key.hex()}{SUFFIX}" if isinstance(picture.key, bytes) else None


def picture_files(addon: Addon, /) -> Outcome[tuple[Path, ...]]:
    """Lists the stored pictures, oldest use first."""
    folder = addon.folder / NODE_PREVIEWS.key

    def listed() -> tuple[Path, ...]:
        return tuple(sorted((path for path in folder.iterdir() if path.suffix == SUFFIX), key=lambda path: path.stat().st_mtime))

    return catch(listed, exception=OSError)().map_error(partial(Fault.of, Reason.UNREADABLE, folder)) if folder.is_dir() else Ok(())


# --- [RENDERS]


def lighting_for(kind: RenderKind, requested: PreviewLighting) -> PreviewLighting:
    """Returns field lighting or clay's fixed ambient strength and key light."""
    return msgspec.structs.replace(requested, strength=0.25, key=4.0, aim=(CLAY_AIM.x, CLAY_AIM.y, CLAY_AIM.z)) if kind is RenderKind.GEOMETRY_CLAY else requested


def _node(tree: bpy.types.NodeTree, name: str) -> Outcome[bpy.types.Node]:
    """Reads one native node, retaining its missing-key cause."""
    return option.of_optional(tree.nodes.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, tree.nodes, member=name))


def _copied[T: bpy.types.ID](addon: Addon, block: T, copies: ExitStack) -> Outcome[T]:
    """Copies a block under the preview route ownership for the copies' scope."""
    refused = partial(Fault.of, BlenderReason.REFUSED, block)

    def built() -> Outcome[T]:
        return catch(block.copy, exception=RuntimeError)().map_error(refused).bind(lambda copied: option.of_optional(copied).to_result_with(refused))

    return Ownership(kind=type(block), key="preview_route", persistence=Persistence.RUNTIME, single=False).acquire(addon.manifest.id, built, scope=copies)


def rendered(addon: Addon, preview: PreviewScene, target: PreviewTarget, size: int, lighting: PreviewLighting, view: DisplayView) -> Outcome[Readback]:
    """Renders a geometry or field target through routed copies in the preview scene, as the view shows it."""

    def sourced(scene: bpy.types.Scene) -> Outcome[Readback]:
        with private(scene), ExitStack() as copies:
            match target.kind:
                case RenderKind.GEOMETRY_CLAY:
                    staging = _clayed(addon, copies, target).map(lambda subject: Staging(source=scene, input=(size, size), lighting=lighting, viewpoint=subject))
                case RenderKind.FIELD_SWATCH:
                    staging = _swatched(addon, target).map(lambda material: Staging(source=scene, input=(size, size), lighting=lighting, material=material, value=target.valued))
            return staging.bind(partial(preview.rendered, addon))

    return target.editor.scene.resolve().bind(sourced).bind(lambda read: read.formed(view, PyOpenColorIO.GetCurrentConfig()))


def _swatched(addon: Addon, target: PreviewTarget) -> Outcome[bpy.types.Material]:
    editor = target.editor
    aov = Some(addon.identifier(PreviewScene.value)) if target.valued else NOTHING

    def graph(source: bpy.types.Node) -> Outcome[Graph]:
        own: Mapping[str, Value] = {
            member.path: member.read(source) for member in Descriptor.saved(source, lambda prop: not prop.is_readonly and prop.identifier not in bpy.types.Node.bl_rna.properties)
        }
        coordinates = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector, key=Some("coordinates"))
        inputs = tuple(
            (item.identifier, coordinates if item.type == "VECTOR" else found.read(item))
            for item in source.inputs
            if not item.is_linked
            for found in Descriptor.resolve(item, "default_value", bpy.types.Property).to_option().to_list()
        )
        field = Expr(kind=type(source), inputs=inputs, members=own, socket=target.socket, key=Some("field"))
        emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", field),), socket="Emission", key=Some("emission"))
        return Graph.of(
            bpy.types.ShaderNodeTree,
            Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", emission),), members={"target": "ALL"}, key=Some("output")),
            *(Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=(("Value", field),), members={"aov_name": name}, key=Some("aov")) for name in aov.to_list()),
        )

    desired = editor.held().bind(lambda root: editor.tree(root).to_result_with(partial(Fault.of, Reason.ABSENT, editor, member=target.node))).bind(partial(_node, name=target.node)).bind(graph)
    return combined(SWATCH.acquire(addon.manifest.id, lambda: bpy_call("Swatch", bpy.data.materials.new, "Swatch")), desired).bind(
        lambda material, graph: tree_of(material).bind(lambda tree: reconcile_tree(graph, tree, addon.manifest.id)).map(lambda _: material)
    )


def _clayed(addon: Addon, copies: ExitStack, target: PreviewTarget) -> Outcome[bpy.types.Object]:
    editor = target.editor

    def material_set(group: bpy.types.NodeTree, upstream: bpy.types.NodeSocket, material: bpy.types.Material) -> Outcome[None]:
        def connected(output: bpy.types.NodeGroupOutput, node: bpy.types.Node) -> Outcome[None]:
            return accumulated((
                socket_at(node.inputs, "Geometry").bind(lambda socket: new_link(group, upstream, socket)),
                socket_at(node.outputs, "Geometry").bind(lambda socket: new_link(group, socket, output.inputs[0])),
                socket_at(node.inputs, "Material").bind(lambda socket: write(socket, {"default_value": material})),
            )).map(lambda _: None)

        return combined(active_output(group), new_node(group, bpy.types.GeometryNodeSetMaterial)).bind(connected)

    def prepared(copied: bpy.types.Object, group: bpy.types.NodeTree, material: bpy.types.Material) -> Outcome[bpy.types.Object]:
        modifiers = copied.modifiers
        modifier = modifiers[editor.modifier]
        return accumulated((
            write(copied, {"hide_render": False, "hide_viewport": False}),
            write(modifier, {"node_group": group}),
            write(modifier, {"show_viewport": True, "show_render": True}),
            *(write(later, {"show_viewport": False, "show_render": False}) for later in islice(modifiers, modifiers.find(editor.modifier) + 1, None)),
            _exposed(addon, copies, target, group).bind(lambda socket: material_set(group, socket, material)),
        )).map(lambda _: copied)

    clay = CLAY.acquire(addon.manifest.id, lambda: bpy_call("Clay", bpy.data.materials.new, "Clay")).bind(lambda mat: Clay().install(addon.manifest.id, into=mat))
    return combined(editor.item.resolve().bind(lambda item: _copied(addon, item, copies)), editor.held().bind(lambda tree: _copied(addon, tree, copies)), clay).bind(prepared)


def _exposed(addon: Addon, copies: ExitStack, target: PreviewTarget, root: bpy.types.NodeTree) -> Outcome[bpy.types.NodeSocket]:
    def descended(state: tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]], name: str) -> Outcome[tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]]:
        tree, parents = state

        def entered(node: bpy.types.Node) -> Outcome[tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]]:
            return (
                group_tree(node)
                .to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))
                .bind(lambda inner: _copied(addon, inner, copies))
                .bind(lambda inner: set_group_tree(node, inner).map(lambda _: (inner, (node, *parents))))
            )

        return _node(tree, name).bind(entered)

    def lifted(source: bpy.types.NodeSocket, parent: bpy.types.Node) -> Outcome[bpy.types.NodeSocket]:
        def linked(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeSocket]:
            return (
                active_output(tree)
                .bind(lambda output: socket_at(output.inputs, "__extend__"))
                .bind(lambda socket: new_link(tree, source, socket, handle_dynamic_sockets=True))
                .bind(lambda link: socket_at(parent.outputs, endpoints(link)[3].identifier))
            )

        return group_tree(parent).to_result_with(partial(Fault.of, Reason.ABSENT, parent, member=bpy.types.NodeTree)).bind(linked)

    def outward(state: tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]) -> Outcome[bpy.types.NodeSocket]:
        tree, parents = state
        source = _node(tree, target.node).bind(lambda node: socket_at(node.outputs, target.socket))
        return reduce(lambda held, parent: held.bind(partial(lifted, parent=parent)), parents, source)

    initial: Outcome[tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]] = Ok((root, ()))
    return reduce(lambda held, name: held.bind(partial(descended, name=name)), target.editor.groups, initial).bind(outward)


# --- [COMPOSITION] ----------------------------------------------------------------------

CONTENTS: Final = Resource[dict[PreviewTarget, tuple[int, Hashable]]](made=lambda _addon: nullcontext({}), renewed=lambda _held: {})

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
