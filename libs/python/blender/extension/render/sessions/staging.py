"""CPU compositor stages with captured inputs, prepared groups, replayed passes, and interface-locked frame_change_pre rollback."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import cache, lru_cache, partial, reduce
from itertools import accumulate, chain, starmap
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import networkx
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.imaging.files.buffers import checked, pixels
from rasm.imaging.files.images import emitted, ImageFile, Subimage
from rasm.imaging.files.multilayer import Layer, Multilayer
from rasm.imaging.geometry.frames import Raster, Region
from rasm.imaging.sampling.integration import Estimate, Precision
from rasm.records.faults import accumulated, Fault, joined, Outcome, paired, Reason
from rasm.records.stores import content_hash
from rasm.records.trees import reached

from ...commands.native import called
from ...data.ids.images import loaded, Tag
from ...data.ids.ownership import Saved, tracked
from ...data.ids.references import IdName
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Declaration, SceneHandler
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.snapshots import assigned, Snapshot
from ...nodes import groups
from ...nodes.addressing import InterfaceKeys, owned, OwnedNodes
from ...nodes.graph import INPUTS, member_paths, Members
from ...nodes.interface import Interface
from ...nodes.reconcile import made, NodeGroup
from ...nodes.sockets import base_socket, DATA_TYPES, socket_at
from ...nodes.terms import Expr, group_input, rgba, vector
from ...nodes.trees import created, endpoints, group_set, group_tree, linked_sockets, links_of, nested
from ..compositor.catalog import OfferedEffects
from ..compositor.color_ops import COLOR_INPUT, COLOR_RESULT
from ..compositor.coordinates import dimensions, FrameSpace
from ..compositor.effects import CompositorEffect, Prepared, Stage
from ..compositor.entries import EXECUTING
from ..compositor.inputs import CameraFrame, captured, grouped, inputs_of, interface_input, restored, value, valued
from ..compositor.masks import relayed
from ..compositor.stacks import LayerStackService, stacked_by, StageTarget
from ..layers.passes import used
from ..outputs.file_nodes import FileItem, FileItems
from ..outputs.formats import OutputFormat
from ..outputs.frames import SceneSample
from ..outputs.framing import FrameSize, Framing
from ..outputs.paths import Pathed
from ..outputs.results import intermediate, INTERMEDIATES, RENDER_ORIGINS
from .capture import capture_format, capture_passes
from .engine import Engine, engined, Tile
from .execution import native, reads_render, render_scope, RenderCall, temporary

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Owner = bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup

# --- [MODELS] ---------------------------------------------------------------------------


class Authored(msgspec.Struct, frozen=True, kw_only=True):
    """Compositor entry with its group and input snapshot, the state each frame and scope exit assign."""

    entry: bpy.types.SceneCompositorEffect
    group: bpy.types.NodeTree | None
    inputs: Snapshot

    @classmethod
    def of(cls, entry: bpy.types.SceneCompositorEffect) -> Outcome[Self]:
        """Reads an entry's group and inputs."""
        return inputs_of(entry).bind(Snapshot.capture).map(lambda inputs: cls(entry=entry, group=entry.node_group, inputs=inputs))

    def assigned(self) -> Outcome[None]:
        """Points the entry at the group, then applies the input snapshot."""
        return written(self.entry, ("node_group",), self.group).bind(lambda _: inputs_of(self.entry)).bind(lambda found: self.inputs.apply(found).outcome)


# --- [SERVICES] -------------------------------------------------------------------------


class StagedJob:
    """Staged render of one scene owning its capture files, replay tiles, prepared groups, and interface locks until scope exit."""

    # --- [STATE]

    __slots__ = ("config", "identity", "images", "precision", "prepared", "rasters", "replay", "scene", "scope", "sources")

    def __init__(self, identity: Identity, scene: bpy.types.Scene, precision: Precision, rasters: Option[tuple[Raster, Raster]] = NOTHING) -> None:
        """Holds the current OCIO config, the scene, and every scene its render-enabled groups read through unmuted Render Layers or render Cryptomatte nodes, each once."""
        self.identity, self.scene, self.precision, self.rasters = identity, scene, precision, rasters
        self.config = PyOpenColorIO.GetCurrentConfig()
        self.scope = ExitStack()
        self.replay: dict[tuple[SceneSample, int], Callable[[str], Outcome[tuple[Tile, ...]]]] = {}
        self.prepared: dict[int, tuple[Authored, ...]] = {}
        self.images: dict[SceneSample, list[bpy.types.Image]] = {}

        @cache
        def inputs(owner: bpy.types.Scene) -> tuple[bpy.types.Scene, ...]:
            return (
                tuple(
                    source
                    for tree in nested((entry.node_group for entry in owner.compositor_effects if entry.enable_for_render and entry.node_group is not None), muted=False)
                    for live in tree.nodes
                    if not live.mute and reads_render(live) and (source := live.scene) is not None
                )
                if owner.render.use_compositing
                else ()
            )

        graph = networkx.from_dict_of_lists({source: inputs(source) for source in reached((scene,), inputs)}, create_using=networkx.DiGraph)
        self.sources = tuple(chain.from_iterable(networkx.bfs_layers(graph, scene)))

    # --- [CAPTURE]

    def copied(self, scope: ExitStack, selected: frozenset[bpy.types.SceneCompositorEffect] | None = None) -> Outcome[Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]]:
        """Swaps render-enabled groups for native copies until the scope exits."""
        entries = tuple(
            (entry, tree)
            for source in self.sources
            for entry in source.compositor_effects
            if entry.enable_for_render and (selected is None or entry in selected) and isinstance(tree := entry.node_group, bpy.types.CompositorNodeTree)
        )

        def applied(pairs: tuple[tuple[bpy.types.NodeTree, bpy.types.CompositorNodeTree], ...]) -> Outcome[Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]]:
            copies = dict(pairs)

            def swapped(authored: Authored, group: bpy.types.CompositorNodeTree) -> Outcome[None]:
                scope.callback(self.identity.telemetry.reported(authored.assigned))
                return msgspec.structs.replace(authored, group=group).assigned()

            return (
                accumulated(
                    group_set(live, clone) for tree in copies.values() for live in tree.nodes for child in group_tree(live).to_list() for clone in option.of_optional(copies.get(child)).to_list()
                )
                .bind(lambda _: accumulated(Authored.of(entry).bind(lambda authored: swapped(authored, copies[tree])) for entry, tree in entries))
                .map(lambda _: copies)
            )

        return accumulated(copied_group(scope, tree).map(lambda clone: (tree, clone)) for tree in nested(tree for _, tree in entries)).bind(applied)

    def isolated(self, scope: ExitStack) -> Outcome[Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]]:
        """Copies render-enabled groups and mutes their output nodes for an isolated capture."""

        def muted(copies: Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]) -> Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]:
            def silenced(node: bpy.types.Node) -> None:
                node.mute = True

            seq.iter(silenced)(live for tree in copies.values() for live in tree.nodes if isinstance(live, bpy.types.CompositorNodeOutputFile | bpy.types.CompositorNodeViewer))
            return copies

        return self.copied(scope).map(muted)

    def captured(self, path: Path, source: bpy.types.Scene, sample: SceneSample) -> Outcome[None]:
        """Holds the capture's pass inventory and reads only the layer the engine requests."""
        framing = Framing.of(source.render)
        return Multilayer.read(path).map(
            lambda file: self.replay.update({(sample, source.session_uid): lambda layer: Tile.replayed(file, source, layer_name=layer, framing=framing).map(lambda found: found.get(layer, ()))})
        )

    def remember(self, path: Path, source: bpy.types.Scene, sample: SceneSample, tiles: Mapping[str, tuple[Tile, ...]], *, spill: bool) -> Outcome[None]:
        """Retains supplied tiles in memory for one sample or on disk for a render range."""
        key = sample, source.session_uid
        match spill:
            case False:
                self.replay[key] = lambda layer: Ok(tiles.get(layer, ()))
                return Ok(None)
            case True:
                pass

        rows = tuple((layer, tile) for layer, found in tiles.items() for tile in found)
        offsets = tuple(accumulate((len(tile.planes) for _, tile in rows), initial=0))
        names = {
            layer: tuple((offsets[index], tile.x, tile.y, tile.view, tile.stamps, tuple(pass_ for pass_, _ in tile.planes)) for index, (owner, tile) in enumerate(rows) if owner == layer)
            for layer in tiles
        }

        def loaded(layer: str) -> tuple[Tile, ...]:
            with numpy.load(path, allow_pickle=False) as saved:
                return tuple(
                    Tile(x=x, y=y, view=view, stamps=stamps, planes=((first, saved[f"arr_{offset}"]), *((pass_, saved[f"arr_{column}"]) for column, pass_ in enumerate(rest, offset + 1))))
                    for offset, x, y, view, stamps, passes in names.get(layer, ())
                    for first, *rest in (passes,)
                )

        planes = tuple(plane for _, tile in rows for _, plane in tile.planes)
        return (
            catch(numpy.savez, exception=OSError)(path, *planes, allow_pickle=False)
            .map_error(partial(Fault.of, Reason.UNWRITABLE, path))
            .map(lambda _: self.replay.update({key: lambda layer: catch(loaded, exception=OSError)(layer).map_error(partial(Fault.of, Reason.UNREADABLE, path))}))
        )

    def passes(self, tree: bpy.types.NodeTree, paths: Mapping[bpy.types.Scene, Path]) -> Outcome[None]:
        """Connects the capture group's actual render-pass sockets to source-owned native multi-part EXR files."""

        def recorded(source: bpy.types.Scene) -> Outcome[None]:
            sockets = {
                f"{node.layer}.{Engine.combined.name if socket.identifier == 'Image' else socket.identifier}": socket
                for node in tree.nodes
                for socket in node.outputs
                if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == source and socket.enabled and not socket.is_unavailable and socket.identifier != "Alpha"
            }

            def item(key: Key, socket: bpy.types.NodeSocket) -> Outcome[tuple[Key, FileItem]]:
                declared = FileItem(name=key, socket_type=DATA_TYPES[base_socket(type(socket))])
                return (
                    Descriptor.resolve(socket, ("default_value",), bpy.types.FloatProperty).map(
                        lambda descriptor: (key, msgspec.structs.replace(declared, vector_socket_dimensions=descriptor.prop.array_length))
                    )
                    if socket.type == "VECTOR"
                    else Ok((key, declared))
                )

            def wrote(content: FileItems, output: bpy.types.Node) -> Outcome[None]:
                path = paths[source]
                output_format = capture_format(self.config, layered=True)
                return (
                    content
                    .write(output, self.identity)
                    .bind(lambda _: assigned(output, member_paths(capture_members(path.parent, path.stem, output_format))))
                    .bind(lambda _: accumulated(linked_sockets(tree, sockets[key], output.inputs[identifier]) for key, identifier in content.sockets(output, self.identity).items()))
                    .map(lambda _: None)
                )

            return accumulated(starmap(item, sockets.items())).bind(lambda items: created(tree, bpy.types.CompositorNodeOutputFile).bind(partial(wrote, FileItems(items=dict(items)))))

        return accumulated(map(recorded, self.sources)).map(lambda _: None)

    def output(self, name: str, raster: Expr, directory: Path, frame: CameraFrame, *, demand: bool) -> tuple[Expr, ...]:
        """Captures realized input pixels and native coordinate bounds in the same multiview render."""
        realized = Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", raster),), socket="Image", socket_type=bpy.types.NodeSocketColor)
        location = dimensions(realized).at("Location", bpy.types.NodeSocketVector)
        neutral = Expr(kind=bpy.types.CompositorNodeTranslate, inputs=(("Image", realized), ("X", -location["X"]), ("Y", -location["Y"])), socket="Image", socket_type=bpy.types.NodeSocketColor)
        space = FrameSpace.of(realized, frame.aspect, frame.scale)
        pitch = vector("DIVIDE", (1.0, 1.0, 0.0), space.scale)
        minimum, maximum = (
            tuple(Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", space.point), ("Channel", channel)), socket=socket) for channel in ("Red", "Green")) for socket in ("Minimum", "Maximum")
        )
        terms: Mapping[Key, Expr] = {
            "carrier": Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", (2, 1)),), socket="Image", socket_type=bpy.types.NodeSocketColor),
            "bounds": rgba(
                minimum[0] + (location["X"] - 0.5) * pitch["X"],
                minimum[1] + (location["Y"] - 0.5) * pitch["Y"],
                maximum[0] + (location["X"] + 0.5) * pitch["X"],
                maximum[1] + (location["Y"] + 0.5) * pitch["Y"],
            ),
        }
        output = capture_format(self.config, layered=True, role=PyOpenColorIO.ROLE_DATA)
        layers = (
            Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(source), "layer": layer.name}, socket="Image", socket_type=bpy.types.NodeSocketColor)
            for source in (self.sources if demand else ())
            for layer in used(source)
        )
        return (
            Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=(("image", neutral),),
                members=capture_members(directory, "", capture_format(self.config)),
                content=Some(FileItems(items={"image": FileItem(name=name, socket_type="RGBA")})),
            ).keyed("capture_file"),
            Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple(terms.items()),
                members=capture_members(directory, f"{name}_geometry", output),
                content=Some(FileItems(items={key: FileItem(name=key, socket_type="RGBA") for key in terms})),
            ).keyed("capture_file_geometry"),
            *layers,
        )

    # --- [PREPARATION]

    @staticmethod
    def resolved(entry: bpy.types.SceneCompositorEffect, path: tuple[bpy.types.CompositorNodeGroup, ...]) -> Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]]:
        """Resolves an instance path against the entry's current job-owned copies."""

        def step(done: Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]], original: bpy.types.CompositorNodeGroup) -> Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]]:
            def entered(found: tuple[tuple[Owner, ...], bpy.types.NodeTree]) -> Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]]:
                owners, tree = found
                return (
                    option
                    .of_optional(try_downcast(bpy.types.CompositorNodeGroup, tree.nodes.get(original.name)))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, tree, member=original.name))
                    .bind(lambda node: group_tree(node).to_result_with(partial(Fault.of, Reason.ABSENT, node, member="node_tree")).map(lambda inner: ((*owners, node), inner)))
                )

            return done.bind(entered)

        return reduce(step, path, grouped(entry).map(lambda tree: ((entry,), tree)))

    def active(self, staged: tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...]) -> Outcome[tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...]]:
        """Selects the targets whose parent execution controls and preparation gate hold in evaluated native inputs."""

        def enabled(target: tuple[bpy.types.SceneCompositorEffect, StageTarget]) -> Outcome[bool]:
            entry, (path, _, record, _, gates) = target
            gate = record.record.prepared_when

            def tested() -> Outcome[bool]:
                with bpy.context.temp_override(scene=self.scene):
                    evaluated = self.scene.evaluated_get(bpy.context.evaluated_depsgraph_get())
                reading = evaluated.compositor_effects[entry.name]

                def at(owner: tuple[bpy.types.CompositorNodeGroup, ...]) -> Outcome[Mapping[Key, Value]]:
                    return self.resolved(entry, owner).bind(lambda found: self.values(found[0], reading, found[1]))

                outcomes = (at(owner).bind(lambda values: accumulated(value(values, bool, key) for key in keys).map(all)) for owner, keys in gates.items())
                return option.of_optional(next((held for held in outcomes if held != Ok(True)), None)).default_with(
                    lambda: Ok(True) if gate is None else at(path).bind(lambda values: value(values, bool, gate))
                )

            return tested() if gates or gate is not None else Ok(True)

        return accumulated(enabled(target).map(lambda held: (target,) if held else ()) for target in staged).map(lambda found: tuple(chain.from_iterable(found)))

    def values(self, owners: tuple[Owner, ...], reading: bpy.types.SceneCompositorEffect, tree: bpy.types.NodeTree) -> Outcome[Mapping[Key, Value]]:
        """Reads target sockets through their native group-input ancestry to evaluated entry values."""
        target = owners[-1]

        def default(socket: bpy.types.NodeSocket) -> Outcome[Value]:
            return Descriptor.resolve(socket, ("default_value",), bpy.types.Property).map(lambda descriptor: descriptor.read(socket))

        def followed(socket: bpy.types.NodeSocket | Outcome[Value], owner: Owner) -> bpy.types.NodeSocket | Outcome[Value]:
            match socket:
                case bpy.types.NodeSocket() if links := links_of(socket):
                    match endpoints(links[0]):
                        case bpy.types.NodeGroupInput(), outlet, _, _:
                            return (
                                interface_input(reading, outlet.identifier).bind(lambda held: Descriptor.resolve(held, ("value",), bpy.types.Property).map(lambda descriptor: descriptor.read(held)))
                                if isinstance(owner, bpy.types.SceneCompositorEffect)
                                else owner.inputs[outlet.identifier]
                            )
                        case source, _, _, _:
                            return Error(Fault.of(Reason.OUTSIDE, source.name, member="CPU scalar input"))
                case bpy.types.NodeSocket():
                    return default(socket)
                case _:
                    return socket

        def read(socket: bpy.types.NodeSocket) -> Outcome[Value]:
            held = reduce(followed, reversed(owners[:-1]), socket)
            return default(held) if isinstance(held, bpy.types.NodeSocket) else held

        match target:
            case bpy.types.SceneCompositorEffect():
                return captured(self.identity, reading).map(valued)
            case bpy.types.CompositorNodeGroup():
                sockets = {socket.identifier: socket for socket in target.inputs}
                return accumulated(
                    read(socket).map(lambda val: (key, val))
                    for key, identifier in InterfaceKeys.of(tree, self.identity).sockets.items()
                    if key != COLOR_INPUT.key and (socket := sockets.get(identifier)) is not None
                ).map(dict[Key, Value])

    def image(self, path: Path, buffers: tuple[tuple[str, OpenImageIO.ImageBuf], ...]) -> Outcome[bpy.types.Image]:
        """Writes prepared pixels as one EXR part per view and loads them as one premultiplied data image, multiview across views."""
        views = tuple(name for name, _ in buffers)
        headed = len(views) > 1

        def parts(_output: OpenImageIO.ImageOutput) -> tuple[Subimage, ...]:
            return tuple(
                Subimage(
                    spec=buffer.spec(),
                    attributes=(("view", OpenImageIO.TypeString, name), ("multiView", OpenImageIO.TypeDesc(f"string[{len(views)}]"), views)) if headed else (),
                    pixels=partial(pixels, buffer),
                )
                for name, buffer in buffers
            )

        def tagged(live: bpy.types.Image) -> Outcome[bpy.types.Image]:
            self.scope.callback(bpy.data.images.remove, live)
            self.images.setdefault(SceneSample.of(self.scene), []).append(live)
            return (assigned(live, {("use_multiview",): True, ("views_format",): "INDIVIDUAL"}) if headed else Ok(None)).map(lambda _: live)

        return emitted(path, parts).bind(lambda held: loaded(str(held), Tag(space=Some(self.config.getColorSpace(PyOpenColorIO.ROLE_DATA).getName()), alpha=Some("PREMUL")))).bind(tagged)

    def stage(self, target: tuple[bpy.types.SceneCompositorEffect, StageTarget], path: Path, camera: Raster) -> Outcome[Authored]:
        """Runs the entry's CPU step per view over the captured pixels, its evaluated input values, and its camera frame."""
        with bpy.context.temp_override(scene=self.scene):
            evaluated = self.scene.evaluated_get(bpy.context.evaluated_depsgraph_get())
        entry, (nodes, _, _, prepare, _) = target
        reading = evaluated.compositor_effects[entry.name]
        key = content_hash(Stage, entry.name, tuple(node.name for node in nodes)).hex()
        prepared_path = path.with_stem(f"{path.stem}_{key}_prepared")

        def views(file: Multilayer, geometry: Multilayer, owners: tuple[Owner, ...], values: Mapping[Key, Value]) -> Outcome[Authored]:
            by_view = {geometry.parts[layer.part].get_string_attribute("view"): layer for layer in geometry.layers if layer.name == "bounds"}

            def view(layer: Layer) -> Outcome[tuple[str, Option[Prepared], tuple[Raster, Raster]]]:
                spec = file.parts[layer.part]
                name = spec.get_string_attribute("view")

                def prepared(image: OpenImageIO.ImageBuf, bounds: NDArray[numpy.float32]) -> Outcome[tuple[str, Option[Prepared], tuple[Raster, Raster]]]:
                    left, bottom, right, top = bounds[0, 0]
                    region = Region(left=float(left), bottom=float(bottom), right=float(right), top=float(top))

                    def projected(source: Region) -> Region:
                        factor = max(source.right - source.left, source.top - source.bottom)
                        return Region(
                            left=source.left + region.left * factor, bottom=source.bottom + region.bottom * factor, right=source.left + region.right * factor, top=source.bottom + region.top * factor
                        )

                    covered = self.rasters.map(lambda pair: projected(pair[0].bounds)).default_value(region)
                    rasters = (Raster(bounds=covered, shape=(spec.height, spec.width)), camera)
                    return prepare(Stage(identity=self.identity, values=values, config=self.config, image=image, rasters=rasters, scene=evaluated, precision=self.precision)).map(
                        lambda held: (name, held, rasters)
                    )

                bounds = (
                    option
                    .of_optional(by_view.get(name))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, geometry.path, name, member="bounds"))
                    .bind(lambda metadata: geometry.plane(metadata, ("R", "G", "B", "A")))
                )
                return joined(prepared, checked(OpenImageIO.ImageBuf(str(path), layer.part, 0)), bounds)

            return accumulated(map(view, file.layers)).bind(lambda found: self.published(prepared_path, target, owners[-1], found))

        def ready(found: tuple[tuple[Owner, ...], bpy.types.NodeTree]) -> Outcome[Authored]:
            owners, tree = found
            return self.values(owners, reading, tree).bind(
                lambda values: joined(lambda frame, geometry: views(frame, geometry, owners, values), Multilayer.read(path), Multilayer.read(path.with_stem(f"{path.stem}_geometry")))
            )

        return self.resolved(target[0], target[1][0]).bind(ready)

    def published(
        self, path: Path, target: tuple[bpy.types.SceneCompositorEffect, StageTarget], owner: Owner, views: tuple[tuple[str, Option[Prepared], tuple[Raster, Raster]], ...]
    ) -> Outcome[Authored]:
        """Enters measured values into the entry, or builds and assigns its job-owned group over the prepared image, answering the group and inputs each frame assigns."""
        entry, (_, row, record, _, _) = target

        def staged(name: str, prepared: Option[Prepared], rasters: tuple[Raster, Raster]) -> tuple[OpenImageIO.ImageBuf | None, tuple[Raster, Raster], Mapping[Key, Value]]:
            match prepared.to_optional():
                case OpenImageIO.ImageBuf() as image:
                    return image, rasters, {}
                case Estimate(value=OpenImageIO.ImageBuf() as image, standard_error=error):
                    self.identity.telemetry.logger.debug("Staged estimate", entry=entry.name, view=name, standard_error=float(numpy.max(error, initial=0.0)))
                    return image, rasters, {}
                case (Raster() as data, Raster() as camera):
                    return None, (data, camera), {}
                case Mapping() as members:
                    return None, rasters, members
                case _:
                    return None, rasters, {}

        plan = tuple((name, *staged(name, prepared, rasters)) for name, prepared, rasters in views)
        images = tuple((name, image) for name, image, _, _ in plan if image is not None)

        def owned_tree(group: bpy.types.NodeTree) -> bpy.types.NodeTree:
            def release(tree: bpy.types.NodeTree) -> None:
                self.scope.callback(bpy.data.node_groups.remove, tree)

            seq.iter(release)(tree for tree in nested((group,)) if tree.is_runtime_data)
            return group

        def grouped_tree(image: Option[bpy.types.Image]) -> Outcome[bpy.types.NodeTree]:
            def view(name: str, buffer: OpenImageIO.ImageBuf | None, rasters: tuple[Raster, Raster]) -> Outcome[NodeGroup]:
                return row.grouped(
                    self.identity,
                    self.scene,
                    record,
                    self.config,
                    entry=Some(entry) if isinstance(owner, bpy.types.SceneCompositorEffect) else NOTHING,
                    staged=NOTHING if buffer is None else image.map(IdName.of),
                    rasters=Some(rasters),
                ).map(lambda group: msgspec.structs.replace(group, key=f"{group.key}_{name}", name=f"{group.name} {name}", single=False, saved=Saved.NEVER))

            def composed(render_groups: tuple[NodeGroup, ...]) -> Outcome[bpy.types.NodeTree]:
                outputs = tuple(
                    (name, groups.placed(group, {**relayed(group_input, group.interface), **members}, COLOR_RESULT.key)) for (name, _, _, members), group in zip(plan, render_groups, strict=True)
                )
                result = outputs[0][1] if len(outputs) == 1 else Expr(kind=bpy.types.CompositorNodeSwitchView, inputs=outputs, socket="Image", socket_type=bpy.types.NodeSocketColor)
                return (
                    groups
                    .built(row.ownership(record).key, render_groups[0].interface, {COLOR_RESULT.key: result}, bpy.types.CompositorNodeTree, name=Some(row.title))
                    .map(lambda group: msgspec.structs.replace(group, single=False, saved=Saved.NEVER))
                    .bind(lambda group: made(group, self.identity, of=Some(self.scene)))
                    .map(owned_tree)
                    .bind(lambda tree: row.stored(self.identity, row.record).write(tree, record).map(lambda _: tree))
                )

            with bpy.context.temp_override(scene=self.scene):
                return accumulated(view(name, buffer, rasters) for name, buffer, rasters, _ in plan).bind(composed)

        def placed(tree: bpy.types.NodeTree) -> Outcome[Authored]:
            wrote = (
                captured(self.identity, owner).bind(lambda values: written(owner, ("node_group",), tree).bind(lambda _: restored(self.identity, owner, values)).map(lambda _: None))
                if isinstance(owner, bpy.types.SceneCompositorEffect)
                else group_set(owner, tree)
            )
            return wrote.bind(lambda _: Authored.of(entry))

        return (self.image(path, images).map(Some) if images else Ok(NOTHING)).bind(grouped_tree).bind(placed)

    # --- [LIFECYCLE]

    @contextmanager
    def held(self, *, private: bool = False) -> Generator[ExitStack]:
        """Retains execution flags and temporary native data across all contributing scenes."""
        with self.scope as scope:

            def locked(scene: bpy.types.Scene) -> None:
                executing(scope, self.identity, scene)
                temporary(scope, scene.render, use_lock_interface=True)
                match private:
                    case True:
                        scope.enter_context(intermediate(self.identity, scene))
                    case False:
                        pass

            seq.iter(locked)(self.sources)
            yield scope

    @staticmethod
    def restored(groups: tuple[Authored, ...]) -> Outcome[None]:
        """Assigns entry groups and inputs."""
        return accumulated(held.assigned() for held in groups).map(lambda _: None)

    def selected(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Assigns the current frame's prepared groups and inputs from `frame_change_pre` only while `use_lock_interface` protects main-thread state."""
        match scene.session_uid == self.scene.session_uid, self.prepared.get(scene.frame_current, ()), scene.render.use_lock_interface:
            case True, (first, *rest), True:
                return self.restored((first, *rest))
            case True, (first, *_), False:
                return Error(Fault.of(Reason.UNMET, scene, first.entry.name, member="use_lock_interface"))
            case _:
                return Ok(None)

    def freed(self, scene: bpy.types.Scene) -> Outcome[None]:
        """Releases decoded staged buffers while keeping their EXR sources available."""
        seq.iter(lambda image: image.buffers_free())(self.images.get(SceneSample.of(scene), ()) if scene.session_uid == self.scene.session_uid else ())
        return Ok(None)

    def frame(
        self,
        directory: Path,
        sample: SceneSample,
        engine: str,
        original: tuple[Authored, ...],
        staged: tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...],
        call: RenderCall,
        *,
        spill: bool,
    ) -> Outcome[None]:
        """Captures the frame render once under the authored groups and engines, then prepares each staged entry from its replayed prefix."""
        path = directory / f"{sample.frame}_entering.exr"
        passes = {source: directory / f"{sample.frame}_{source.session_uid}_passes.exr" for source in self.sources}
        raster = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)

        def prefixed(target: tuple[bpy.types.SceneCompositorEffect, StageTarget], camera: CameraFrame, *, demand: bool) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with ExitStack() as capture, bpy.context.temp_override(scene=self.scene):
                at = tuple(self.scene.compositor_effects).index(target[0])

                def isolated(source: bpy.types.Scene) -> None:
                    capture.enter_context(intermediate(self.identity, source))
                    temporary(capture, source.render, use_render_cache=False, use_lock_interface=True)

                seq.iter(lambda entry: temporary(capture, entry, enable_for_render=False))(tuple(self.scene.compositor_effects)[at + 1 :])
                seq.iter(isolated)(self.sources)

                def attached(tree: bpy.types.NodeTree) -> Outcome[None]:
                    source = socket_at(owned(tree, self.identity)[INPUTS].outputs, COLOR_INPUT.key, InterfaceKeys.of(tree, self.identity).sockets)
                    roots = self.output(path.stem, raster, path.parent, camera, demand=demand)
                    built = groups.built("stage_capture", Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: raster.keeping(*roots)}, bpy.types.CompositorNodeTree)

                    def placed(source_socket: bpy.types.NodeSocket, group: bpy.types.NodeTree) -> Outcome[None]:
                        capture.callback(bpy.data.node_groups.remove, group)
                        edges = links_of(source_socket)

                        def connected(node: bpy.types.CompositorNodeGroup) -> Outcome[None]:
                            keys = InterfaceKeys.of(group, self.identity).sockets

                            def routed(outlet: bpy.types.NodeSocket, link: bpy.types.NodeLink) -> Outcome[None]:
                                _, _, _, inlet = endpoints(link)

                                def replaced(made_link: bpy.types.NodeLink) -> None:
                                    match inlet:
                                        case bpy.types.NodeSocket(is_multi_input=True):
                                            made_link.swap_multi_input_sort_id(link)
                                        case _:
                                            pass
                                    tree.links.remove(link)

                                return linked_sockets(tree, outlet, inlet, verify_limits=False).map(replaced)

                            return (
                                group_set(node, group)
                                .bind(lambda _: paired(socket_at(node.inputs, COLOR_INPUT.key, keys), socket_at(node.outputs, COLOR_RESULT.key, keys)))
                                .bind(lambda pair: linked_sockets(tree, source_socket, pair[0]).bind(lambda _: accumulated(routed(pair[1], link) for link in edges)).map(lambda _: None))
                            )

                        return (self.passes(group, passes) if demand else Ok(None)).bind(lambda _: created(tree, bpy.types.CompositorNodeGroup).bind(connected))

                    return joined(placed, source, built.map(lambda group: msgspec.structs.replace(group, single=False, saved=Saved.NEVER)).bind(lambda group: made(group, self.identity)))

                def selected(found: tuple[tuple[Owner, ...], bpy.types.NodeTree]) -> Outcome[None]:
                    owners, tree = found
                    owner = owners[-1]

                    def copied(copy: bpy.types.NodeTree) -> Outcome[None]:
                        swapped = (
                            Authored.of(owner).bind(lambda before: msgspec.structs.replace(before, group=copy).assigned())
                            if isinstance(owner, bpy.types.SceneCompositorEffect)
                            else group_set(owner, copy)
                        )
                        return swapped.bind(lambda _: attached(copy))

                    return copied_group(capture, tree).bind(copied)

                return self.isolated(capture).bind(lambda _: self.resolved(target[0], target[1][0])).bind(selected).bind(lambda _: called(bpy.ops.render.render, {"write_still": False}))

        def body(targets: tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...], camera: CameraFrame, rasters: tuple[Raster, Raster], *, cached: bool) -> Outcome[None]:
            head, *tail = targets

            def appended(completed: Outcome[tuple[Authored, ...]], held: tuple[bpy.types.SceneCompositorEffect, StageTarget]) -> Outcome[tuple[Authored, ...]]:
                return completed.bind(lambda ready: prefixed(held, camera, demand=False).bind(lambda _: self.stage(held, path, rasters[1])).map(lambda entry: (*ready, entry)))

            captured_frame = (
                engined(self.sources, engine, lambda: prefixed(head, camera, demand=False)).map(lambda _: None)
                if cached
                else prefixed(head, camera, demand=True).bind(lambda _: accumulated(self.captured(path, source, sample) for source, path in passes.items())).map(lambda _: None)
            )
            first: Outcome[tuple[Authored, ...]] = captured_frame.bind(lambda _: self.stage(head, path, rasters[1])).map(lambda entry: (entry,))
            return first.bind(lambda ready: engined(self.sources, engine, lambda: reduce(appended, tail, Ok(ready))) if tail else Ok(ready)).map(
                lambda completed: self.prepared.update({sample.frame: tuple({held.entry: held for held in (*original, *completed)}.values())})
            )

        def started(_: None) -> Outcome[None]:
            seq.iter(sample.apply)(self.sources)

            def selected(targets: tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...], *, cached: bool) -> Outcome[None]:
                match targets:
                    case ():
                        result = (
                            Ok(None)
                            if cached
                            else reduce(
                                lambda done, source: done.bind(
                                    lambda _: capture_passes(self.identity, source, sample.frame, passes[source], self.config, subframe=sample.subframe).bind(
                                        lambda _: self.captured(passes[source], source, sample)
                                    )
                                ),
                                self.sources,
                                Ok(None),
                            )
                        )
                        return result.map(lambda _: self.prepared.update({sample.frame: original}))
                    case _:
                        reference = self.rasters.map(Ok).default_with(lambda: FrameSize().bound(self.identity).bind(lambda framed: framed.rasters(self.scene)))
                        return (
                            self
                            .copied(self.scope, frozenset(entry for entry, target in targets if target[0]))
                            .bind(lambda _: paired(CameraFrame.of(self.identity, self.scene), reference))
                            .bind(
                                lambda held: body(
                                    targets,
                                    msgspec.structs.replace(held[0], aspect=float(held[1][0].step[0] / held[1][0].step[1]), scale=1.0) if self.rasters.is_some() else held[0],
                                    held[1],
                                    cached=cached,
                                )
                            )
                        )

            raw = call.raw if sample.subframe == 0.0 else None
            sourced = (
                Ok(())
                if raw is None
                else accumulated(raw(source, sample.frame).bind(lambda tiles: self.remember(passes[source].with_suffix(".npz"), source, sample, tiles, spill=spill)) for source in self.sources)
            )
            return sourced.bind(lambda _: self.active(staged).bind(lambda targets: selected(targets, cached=raw is not None)) if call.animation else selected(staged, cached=raw is not None))

        return self.restored(original).bind(started)

    def rendered(self, call: RenderCall, staged: tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Prepares the requested frames, then replays them through the native render under one scoped engine."""
        scene = self.scene
        subframe = 0.0 if call.animation else scene.frame_subframe

        @lru_cache(maxsize=1)
        def loaded(reader: Callable[[str], Outcome[tuple[Tile, ...]]], layer: str) -> Outcome[tuple[Tile, ...]]:
            return reader(layer)

        def read(source: bpy.types.Scene, layer: bpy.types.ViewLayer) -> Outcome[tuple[Tile, ...]]:
            sample = SceneSample.of(scene)
            reader = self.replay.get((sample, source.session_uid))
            return Ok(()) if reader is None else loaded(reader, layer.name)

        def prepared(frames: range, authored: tuple[Authored, ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with self.held() as scope, Engine.replayed(self.identity, "staged_render", read) as engine:
                directory = Path(scope.enter_context(TemporaryDirectory(dir=bpy.app.tempdir)))
                seq.iter(lambda source: SceneSample.preserve(scope, source))(self.sources)
                scope.callback(self.identity.telemetry.reported(self.restored), authored)

                def completed() -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                    def framed(_: tuple[None, None]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                        seq.iter(SceneSample(frames[0], subframe).apply)(self.sources)
                        return native(self.identity, scene, call)

                    return paired(
                        scope.enter_context(SceneHandler(handlers=bpy.app.handlers.frame_change_pre, body=self.selected).held(self.identity)),
                        scope.enter_context(SceneHandler(handlers=bpy.app.handlers.render_post, body=self.freed).held(self.identity)),
                    ).bind(framed)

                def delivered(name: str) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
                    def stage(frame: int) -> Outcome[None]:
                        return self.frame(directory, SceneSample(frame, subframe), name, authored, staged, call, spill=len(frames) > 1).bind(lambda _: self.freed(scene))

                    result = reduce(lambda done, frame: done.bind(lambda _: stage(frame)), frames, Ok(None))
                    loaded.cache_clear()
                    return result.bind(lambda _: engined(self.sources, name, completed))

                return engine.bind(delivered)

        return joined(prepared, call.frames(scene), accumulated(Authored.of(entry) for entry in dict.fromkeys(target[0] for target in staged)))


class StagedRender(msgspec.Struct, frozen=True, kw_only=True):
    """Renders through the CPU step of each render-enabled entry an effect of `rows` owns, each step over the image the entries before it render, natively while compositing is off or no entry stages.

    Each step's image enters its entry's group in place of the entry input, measured values enter its inputs, and `precision` bounds each estimate a step samples.
    """

    rows: OfferedEffects
    stacks: Option[Callable[[Identity], Outcome[LayerStackService]]] = NOTHING
    precision: Precision = Precision()

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Rows the render reads entries through, the scenes it hides from completed-image consumers, and the productions it records."""
        return (self.rows, INTERMEDIATES, RENDER_ORIGINS)

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Acquires nothing of its own, its prerequisites holding what it reads."""
        return ()

    def rendered(self, identity: Identity, scene: bpy.types.Scene, call: RenderCall, *, rasters: Option[tuple[Raster, Raster]] = NOTHING) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Renders a scene through its staged entries, else natively."""

        def targets(stacks: Option[LayerStackService]) -> Outcome[tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...]]:
            direct = {held.entry: held.row for held in self.rows.owned(identity, scene)}

            def entry(held: bpy.types.SceneCompositorEffect) -> Outcome[tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...]]:
                match direct.get(held), stacks:
                    case CompositorEffect() as row, _:
                        return row.read(identity, held).map(lambda record: tuple((held, ((), row, record, prepare, {})) for prepare in option.of_optional(record.record.prepared).to_list()))
                    case _, Some(stack):
                        return stacked_by(identity, held.node_group).map(lambda tree: stack.stages(tree).map(lambda found: tuple((held, target) for target in found))).default_value(Ok(()))
                    case _:
                        return Ok(())

            return accumulated(entry(held) for held in scene.compositor_effects if held.enable_for_render).map(lambda found: tuple(target for entries in found for target in entries))

        def rendered_targets(staged: tuple[tuple[bpy.types.SceneCompositorEffect, StageTarget], ...]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            job = StagedJob(identity, scene, self.precision, rasters)
            return (
                job.rendered(call, staged)
                if (call.raw is not None and (call.animation or scene.frame_subframe == 0.0)) or (call.animation and staged)
                else job.active(staged).bind(lambda selected: job.rendered(call, selected) if selected else native(identity, scene, call))
            )

        def scoped(layer: Option[bpy.types.ViewLayer]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
            with render_scope(scene, layer):
                return self.stacks.map(lambda bind: bind(identity).map(Some)).default_value(Ok(NOTHING)).bind(targets).bind(rendered_targets) if scene.render.use_compositing else rendered_targets(())

        return call.selected_layer(scene).bind(scoped)


# --- [OPERATIONS] -----------------------------------------------------------------------


def executing(scope: ExitStack, identity: Identity, source: bpy.types.Scene) -> None:
    """Marks a scene as executing until the scope exits."""
    active_set, uid = EXECUTING[identity], source.session_uid
    match uid in active_set:
        case False:
            active_set.add(uid)
            scope.callback(active_set.discard, uid)
        case True:
            pass


def copied_group[T: bpy.types.NodeTree](scope: ExitStack, tree: T) -> Outcome[T]:
    """Keeps a native node tree copy alive through the caller's scope."""
    copy = tree.copy
    failed = partial(Fault.of, Reason.FAILED, copy)
    return tracked(scope, bpy.data.node_groups.remove, catch(copy, exception=RuntimeError)().map_error(failed).bind(lambda clone: option.of_optional(clone).to_result_with(failed)))


def capture_members(directory: Path, name: str, output_format: OutputFormat) -> Members:
    """Native File Output properties for one literal capture destination and format."""
    folder, stem = (os.fsdecode(bpy.path.template_escape(text)) for text in (os.fspath(directory), name))
    return {Pathed.directory.path: folder, Pathed.file_name.path: stem, **output_format.members(("format",))}


def captured_input(identity: Identity, scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, original: bpy.types.NodeTree, space: str) -> Outcome[ImageFile]:
    """Renders the entry input of the original group through isolated groups into an owned EXR in its captured encoding."""
    with ExitStack() as selected, TemporaryDirectory(dir=bpy.app.tempdir) as directory, bpy.context.temp_override(scene=scene):
        entries = tuple(scene.compositor_effects)
        selected_at = entries.index(entry)
        seq.iter(lambda pair: temporary(selected, pair[1], enable_for_render=pair[1].enable_for_preview if pair[0] < selected_at else pair[1] == entry))(enumerate(entries))
        job = StagedJob(identity, scene, Precision())
        scope = selected.enter_context(job.held(private=True))
        path = Path(directory, "entering.exr")

        def captured_tree(copies: Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]) -> Outcome[None]:
            def output(tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, target: bpy.types.Node) -> Outcome[None]:
                return (
                    FileItems(items={path.stem: FileItem(name=path.stem, socket_type="RGBA")})
                    .write(target, identity)
                    .bind(lambda _: assigned(target, member_paths(capture_members(path.parent, "", capture_format(job.config)))))
                    .bind(lambda _: socket_at(target.inputs, 0))
                    .bind(lambda inlet: linked_sockets(tree, socket, inlet))
                    .map(lambda _: None)
                )

            tree = copies[original]
            return OwnedNodes.of(tree, identity).socket(INPUTS, COLOR_INPUT.key, output=True).bind(lambda socket: created(tree, bpy.types.CompositorNodeOutputFile).bind(partial(output, tree, socket)))

        def read(_: object) -> Outcome[ImageFile]:
            image = OpenImageIO.ImageBuf(str(path))
            return pixels(image).map(lambda values: ImageFile(pixels=values, colorspace=space, header=image.spec()))

        return job.isolated(scope).bind(captured_tree).bind(lambda _: called(bpy.ops.render.render, {"write_still": False})).bind(read)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StagedRender", "captured_input"]
