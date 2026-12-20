"""Native compositor copies, evaluated inputs, and private prefix capture."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import cache, partial, reduce
import os
from pathlib import Path
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, Ok, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.color.transforms import COLOR_INPUT, COLOR_RESULT
from rasm.compositing.effects.camera_inputs import CameraFrame
from rasm.compositing.effects.entries import EXECUTING
from rasm.compositing.effects.inputs import captured, grouped, inputs_of, interface_input, value, valued
from rasm.compositing.operations.coordinates import dimensions, FrameSpace
from rasm.compositing.stacks.staging import StageTarget
from rasm.datablocks.ids.blocks import tracked
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.ownership import Saved
from rasm.datablocks.operators import called
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.restoration import temporary
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr, rgba, vector
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import INPUTS, Members
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import created, group_set, group_tree
from rasm.nodes.trees.links import endpoints, linked_sockets, links_of
from rasm.nodes.trees.ownership import OwnedNodes
from rasm.nodes.trees.reconciliation import install_group
from rasm.nodes.trees.traversal import nested
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.trees import reached
from rasm.render_outputs.files.nodes import FileItem, FileItems
from rasm.render_outputs.formats.images import OutputFormat
from rasm.render_outputs.paths.templates import Pathed
from rasm.render_sessions.capture.passes import capture_format
from rasm.render_sessions.capture.results import intermediate
from rasm.render_sessions.execution.render import reads_render

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


type Owner = bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup


type Preparation = tuple[bpy.types.SceneCompositorEffect, StageTarget]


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


class StagedScene:
    """Owns one scene and its render dependencies during compositor staging."""

    __slots__ = ("config", "identity", "scene", "scope", "sources")

    def __init__(self, identity: Identity, scene: bpy.types.Scene) -> None:
        """Track the authored scene and its temporary compositor groups."""
        self.identity, self.scene = identity, scene
        self.config = PyOpenColorIO.GetCurrentConfig()
        self.scope = ExitStack()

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

        self.sources = tuple(reached((scene,), inputs))

    def copied(
        self, scope: ExitStack, selected: frozenset[bpy.types.SceneCompositorEffect] | None = None, *, isolated: bool = False
    ) -> Outcome[Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]]:
        """Swaps render-enabled groups for native copies, muting file and Viewer outputs during private captures."""
        entries = tuple(
            (entry, tree)
            for source in self.sources
            for entry in source.compositor_effects
            if entry.enable_for_render and (selected is None or entry in selected) and isinstance(tree := entry.node_group, bpy.types.CompositorNodeTree)
        )

        def applied(pairs: tuple[tuple[bpy.types.NodeTree, bpy.types.CompositorNodeTree], ...]) -> Outcome[Mapping[bpy.types.NodeTree, bpy.types.CompositorNodeTree]]:
            copies = dict(pairs)
            seq.iter(lambda live: setattr(live, "mute", True))(
                live for tree in copies.values() for live in tree.nodes if isolated and isinstance(live, bpy.types.CompositorNodeOutputFile | bpy.types.CompositorNodeViewer)
            )

            def swapped(authored: Authored, group: bpy.types.CompositorNodeTree) -> Outcome[None]:
                if isolated:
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

    def output(self, name: str, raster: Expr, directory: Path, frame: CameraFrame) -> tuple[Expr, ...]:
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
        )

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

    def active(self, staged: tuple[Preparation, ...]) -> Outcome[tuple[Preparation, ...]]:
        """Selects the targets whose parent execution controls and preparation gate hold in evaluated native inputs."""

        @cache
        def evaluated() -> bpy.types.Scene:
            with bpy.context.temp_override(scene=self.scene):
                return self.scene.evaluated_get(bpy.context.evaluated_depsgraph_get())

        def enabled(target: Preparation) -> Outcome[bool]:
            entry, (path, _, record, gates) = target
            gate = record.record.prepared_when

            def at(owner: tuple[bpy.types.CompositorNodeGroup, ...]) -> Outcome[Mapping[Key, Value]]:
                return self.resolved(entry, owner).bind(lambda found: self.values(found[0], evaluated().compositor_effects[entry.name], found[1]))

            outcomes = (at(owner).bind(lambda values: accumulated(value(values, bool, key) for key in keys).map(all)) for owner, keys in gates.items())
            return option.of_optional(next((held for held in outcomes if held != Ok(True)), None)).default_with(
                lambda: Ok(True) if gate is None else at(path).bind(lambda values: value(values, bool, gate))
            )

        return accumulated(enabled(target) for target in staged).map(lambda enabled: tuple(target for target, held in zip(staged, enabled, strict=True) if held))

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
                    for key, identifier in InterfaceKeys.of(tree, self.identity.manifest.id).sockets.items()
                    if key != COLOR_INPUT.key and (socket := sockets.get(identifier)) is not None
                ).map(dict[Key, Value])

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

    def prefix(self, target: Preparation, path: Path, camera: CameraFrame, /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Render the passes needed to prepare the next compositor stage."""
        entry, (nodes, _, _, _) = target
        with ExitStack() as scope, bpy.context.temp_override(scene=self.scene):
            entries = tuple(self.scene.compositor_effects)
            seq.iter(lambda later: temporary(scope, later, enable_for_render=False))(entries[entries.index(entry) + 1 :])
            seq.iter(lambda source: scope.enter_context(intermediate(self.identity, source)))(self.sources)
            seq.iter(lambda source: temporary(scope, source.render, use_render_cache=False, use_lock_interface=True))(self.sources)

            def attach(found: tuple[tuple[Owner, ...], bpy.types.NodeTree]) -> Outcome[None]:
                owners, tree = found
                return copied_group(scope, tree).bind(lambda private: repointed(owners[-1], private).bind(lambda _: self.capture_link(scope, private, path, camera)))

            return self.copied(scope, isolated=True).bind(lambda _: self.resolved(entry, nodes)).bind(attach).bind(lambda _: called(bpy.ops.render.render, {}))

    def capture_link(self, scope: ExitStack, tree: bpy.types.NodeTree, path: Path, camera: CameraFrame, /) -> Outcome[None]:
        """Inserts the capture into existing links while preserving native multi-input ordering."""
        raster = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
        roots = self.output(path.stem, raster, path.parent, camera)
        group = build_group("stage_capture", Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: raster.keeping(*roots)}, bpy.types.CompositorNodeTree)

        def connect(source: bpy.types.NodeSocket, capture: bpy.types.NodeTree) -> Outcome[None]:
            keys = InterfaceKeys.of(capture, self.identity.manifest.id).sockets
            links = links_of(source)

            def wired(node: bpy.types.CompositorNodeGroup) -> Outcome[None]:
                def insert(inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket) -> Outcome[None]:
                    return linked_sockets(tree, source, inlet).bind(lambda _: accumulated(relinked(tree, outlet, link) for link in links)).map(lambda _: None)

                return group_set(node, capture).bind(lambda _: joined(insert, socket_at(node.inputs, COLOR_INPUT.key, keys), socket_at(node.outputs, COLOR_RESULT.key, keys)))

            return created(tree, bpy.types.CompositorNodeGroup).bind(wired)

        return joined(
            connect,
            OwnedNodes.of(tree, self.identity.manifest.id).socket(INPUTS, COLOR_INPUT.key, output=True),
            tracked(
                scope,
                bpy.data.node_groups.remove,
                group.map(lambda held: msgspec.structs.replace(held, single=False, saved=Saved.NEVER)).bind(lambda held: install_group(held, self.identity.manifest.id)),
            ),
        )


def repointed(owner: Owner, group: bpy.types.NodeTree, /) -> Outcome[None]:
    match owner:
        case bpy.types.SceneCompositorEffect():
            return Authored.of(owner).bind(lambda before: msgspec.structs.replace(before, group=group).assigned())
        case bpy.types.CompositorNodeGroup():
            return group_set(owner, group)


def relinked(tree: bpy.types.NodeTree, outlet: bpy.types.NodeSocket, link: bpy.types.NodeLink, /) -> Outcome[None]:
    _, _, _, inlet = endpoints(link)

    def replace(replacement: bpy.types.NodeLink) -> None:
        if inlet.is_multi_input:
            replacement.swap_multi_input_sort_id(link)
        tree.links.remove(link)

    return linked_sockets(tree, outlet, inlet, verify_limits=False).map(replace)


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


__all__ = ["Authored", "Owner", "Preparation", "StagedScene", "capture_members"]
