"""Effects where they run: on a scene, on a strip or in a layer, with every value read and written by the key of its control."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from contextvars import ContextVar
from enum import auto, Enum
from functools import partial
from types import GenericAlias
from typing import Final, Self

import bpy
from expression import Ok, Some
import msgspec
import PyOpenColorIO

from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry
from rasm.compositing.effects.graphs import CameraFrame, effect_group, GroupContext
from rasm.datablocks.animation.curves import animate, Animation
from rasm.datablocks.ids.ownership import Ownership, OwnershipTag
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.nodes.groups.definitions import NodeGroup
from rasm.nodes.groups.graphs import End, INPUTS, Link, Node, OUTPUTS
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.keys import GroupUser, KeyedTree
from rasm.nodes.trees.links import endpoints, links_of, socket_at
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.processors import called
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit, unwrap
from rasm.render.compositor_effects import add_effect, drop_lost_curves, Enabled
from rasm.render.resolution.overscan import stated_rasters

# --- [VALUES] ---------------------------------------------------------------------------

VIEWER: Final[Identifier] = "viewer"
_STAGED: Final = ContextVar[frozenset[int]](f"{__name__}_staged", default=frozenset())

# --- [TYPES] ----------------------------------------------------------------------------


class StackEnd(Enum):
    """End of the scene's stack a pinned group keeps."""

    HEAD = auto()
    TAIL = auto()


class Toward(Enum):
    """One step through an ordered sequence, valued by the index change it makes."""

    UP = -1
    DOWN = 1

    def stepped(self, index: int, count: int) -> int:
        """Returns the index one step from `index`, held inside a sequence of `count` items."""
        return min(max(index + self.value, 0), count - 1)


class Pinned(msgspec.Struct, frozen=True, kw_only=True):
    """Group that keeps an end of the stack, outside the order of the effects."""

    ownership: Ownership[bpy.types.CompositorNodeTree]
    edge: StackEnd
    title: str | None = None
    enables: frozenset[Enabled] = frozenset(Enabled)
    conditions: tuple[Condition, ...] = ()

    @property
    def named(self) -> str:
        """Name of the scene effect that runs the group."""
        return bpy.path.display_name(self.ownership.key) if self.title is None else self.title

    def checked(self, context: bpy.types.Context, effect: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        """Checks every condition the group needs against the effect that runs it."""
        return accumulated(condition.check(context, Some(effect)) for condition in self.conditions).map(lambda _: None)


class PlacedEffect[R: CompositorRecord = CompositorRecord](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """An effect in use, with the struct that holds its input values.

    `key` leads every input an effect has inside a layer stack, and is empty for one with a group of its own.
    """

    effect: CompositorEffect[R]
    scene: bpy.types.Scene
    owner: GroupUser | bpy.types.CompositorNodeGroup
    namespace: str
    key: str = ""

    @property
    def ownership(self) -> Ownership[bpy.types.CompositorNodeTree]:
        """Groups of the effect where it runs."""
        return self.effect.ownership

    @property
    def group(self) -> Outcome[bpy.types.NodeTree]:
        """Node group the effect runs."""
        return KeyedTree.used_by(self.owner, self.namespace).map(lambda keys: keys.tree)

    @staticmethod
    def stored[T: CompositorRecord](namespace: str, kind: type[T], /) -> RecordProperty[Entry[T]]:
        """Structure of an entry on its own group."""
        return RecordProperty.of(namespace, "entry", msgspec.msgpack.Decoder(GenericAlias(Entry, (kind,))))

    # --- [VALUES]

    def _keyed(self, key: Identifier, /) -> Identifier:
        return item_key(self.key, key) if self.key else key

    def input(self, control: Callable[[Entry[R]], object] | Identifier, /) -> Outcome[BpyStruct]:
        """Returns the live input of a control, whose `value` takes keyframes and drivers.

        Args:
            control: Function that picks the control, as `lambda entry: entry.record.veil.size`, or the key of an input no record shows.

        Returns:
            The input, or an `ABSENT` fault where the group has none.
        """
        key = Ok(control) if isinstance(control, str) else self.structure().map(lambda held: self.effect.key(held, control))
        return key.bind(lambda found: KeyedTree.used_by(self.owner, self.namespace).bind(lambda keys: keys.bound(self.owner, self._keyed(found))))

    def values(self) -> Outcome[Mapping[Identifier, Value | EditorSettings]]:
        """Reads every control of the effect, its blend and its masks by key, a curve or ramp as a record."""
        return self.structure().bind(self._values)

    def _values(self, structure: Entry[R], /) -> Outcome[Mapping[Identifier, Value | EditorSettings]]:
        shown = self.effect.controls(structure)
        return KeyedTree.used_by(self.owner, self.namespace).bind(
            lambda keys: accumulated(keys.value(self.owner, self._keyed(key)).map(lambda value: (key, value)) for key in shown).map(dict[Identifier, Value | EditorSettings])
        )

    def enter(self, values: Mapping[Identifier, Value | bpy.types.ID | EditorSettings], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Writes input values by key, answering whether one changed. A fault puts every one back, as does the scope when it closes."""
        return KeyedTree.used_by(self.owner, self.namespace).bind(lambda keys: keys.write(self.owner, {self._keyed(key): value for key, value in values.items()}, scope=scope))

    # --- [RECORDS]

    def structure(self) -> Outcome[Entry[R]]:
        """Reads what shapes the group, every control at its default."""
        codec = self.stored(self.namespace, self.effect.record)
        return self.group.bind(lambda tree: codec.read(tree).bind(lambda found: found.to_result_with(partial(Fault.of, Reason.ABSENT, tree, member=codec.name))))

    def read(self) -> Outcome[Entry[R]]:
        """Reads the effect as the artist left it: controls, blend, masks, and the evaluations that run it."""
        held = self.structure().bind(lambda found: self._values(found).bind(partial(self.effect.filled, found)))
        return combined(held, self.enabled()).map(lambda entry, enables: msgspec.structs.replace(entry, enables=enables))

    def enabled(self) -> Outcome[frozenset[Enabled] | None]:
        """Reads the evaluations that run the effect, `None` on a strip, which runs in all of them."""
        return Ok(Enabled.read(self.owner) if isinstance(self.owner, bpy.types.SceneCompositorEffect) else None)

    def write(self, entry: Entry[R], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives the effect the values of an entry, in a group built again where the entry needs another.

        Its keyframes stay, except those of a mask the entry leaves out, which go unless a scope can still bring it back.

        Returns:
            Whether anything changed. A fault leaves the effect as it was, as does the scope when it closes.
        """

        def revised(held: Entry[R], before: Mapping[Identifier, Value | EditorSettings]) -> Outcome[bool]:
            wanted = self.effect.structure(msgspec.structs.replace(entry, blend=held.blend if entry.blend is None else entry.blend, key=held.key))
            with ExitStack() as rollback:
                rollback.callback(lambda: unwrap(self.enter(before)))
                steps = (Ok(False) if wanted == held else self.rebuild(wanted, scope=rollback)).bind(
                    lambda rebuilt: combined(self.enter(self.effect.values(entry), scope=rollback), self.enable(entry.enables, scope=rollback)).map(lambda *changes: rebuilt or any(changes))
                )
                return commit(steps.bind(lambda changed: self.refresh().map(lambda derived: changed or derived)), rollback, scope).bind(settled)

        def settled(changed: bool) -> Outcome[bool]:  # ruff: ignore[boolean-annotated-positional-parameter]
            lost = drop_lost_curves(self.scene, self.owner) if scope is None and isinstance(self.owner, bpy.types.SceneCompositorEffect) else Ok(None)
            return lost.map(lambda _: changed)

        return self.structure().bind(lambda held: self._values(held).bind(partial(revised, held)))

    def change(self, edit: Callable[[R], Outcome[R]], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Edits the controls the effect has now, and leaves its blend, masks and flags."""
        return self.read().bind(lambda held: edit(held.record)).bind(lambda record: self.write(Entry(record), scope=scope))

    def enable(self, enables: frozenset[Enabled] | None, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Runs the effect in these evaluations alone, or leaves them while `None`."""
        owner = self.owner
        if enables is None or not isinstance(owner, bpy.types.SceneCompositorEffect):
            return Ok(False)
        before = Enabled.read(owner)
        with ExitStack() as rollback:
            rollback.callback(lambda: unwrap(Enabled.write(owner, before)))
            return commit(Enabled.write(owner, enables), rollback, scope)

    # --- [SCENE]

    def check(self) -> Outcome[None]:
        """Checks what the effect needs of its scene."""
        return Ok(None) if self.effect.check is None else self.effect.check(self)

    def refresh(self, evaluated: bpy.types.Scene | None = None, /) -> Outcome[bool]:
        """Writes the hidden inputs the scene decides, read from an evaluated copy of the scene when one is given, as a frame change gives.

        Returns:
            Whether one changed. The keyframes `animates` states are written on an edit alone.
        """
        source = self if evaluated is None else self.at(evaluated)

        def keyed(changed: bool) -> Outcome[bool]:  # ruff: ignore[boolean-annotated-positional-parameter]
            if self.effect.animates is None or evaluated is not None:
                return Ok(changed)
            rows = self.effect.animates(self).bind(lambda found: accumulated(self.input(key).map(lambda held, keys=keys: (held, Animation(path="value", source=keys))) for key, keys in found.items()))
            return rows.bind(animate).map(lambda wrote: changed or wrote)

        derived = accumulated(part.of(source) for part in self.effect.derives if part.of is not None)
        return self.check().bind(lambda _: combined(derived, source.frame())).bind(lambda parts, frame: self.enter({key: value for part in (*parts, frame) for key, value in part.items()})).bind(keyed)

    def frame(self) -> Outcome[Mapping[Identifier, Value]]:
        """Values of the hidden camera frame inputs."""
        return CameraFrame.of(self.scene, self.namespace).map(lambda frame: frame.values)

    def at(self, scene: bpy.types.Scene, /) -> Self:
        """Returns the same effect in an evaluated copy of its scene."""
        return msgspec.structs.replace(self, scene=scene, owner=scene.compositor_effects[self.owner.name]) if isinstance(self.owner, bpy.types.SceneCompositorEffect) else self

    # --- [GROUPS]

    def definition(self, structure: Entry[R], context: GroupContext, /, *, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
        """Returns the group a structure needs where the effect runs."""
        return effect_group(self.effect, structure, context, scope=scope)

    def rebuild(self, structure: Entry[R] | None = None, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Builds the group again from the structure it stores, or from another, keeping every input value and every node an artist added."""
        codec = self.stored(self.namespace, self.effect.record)

        def built(tree: bpy.types.NodeTree, held: Entry[R], rollback: ExitStack) -> Outcome[bool]:
            wanted = held if structure is None else structure
            rollback.callback(lambda: unwrap(codec.write(tree, held)))
            return (
                group_context(self.scene, self.namespace)
                .bind(lambda context: self.definition(wanted, context, scope=rollback))
                .bind(lambda group: reconcile_tree(viewed(group, tree, self.namespace), tree, self.namespace, scope=rollback))
                .bind(lambda changed: codec.write(tree, wanted).map(lambda _: changed or wanted != held))
            )

        with ExitStack() as rollback:
            return commit(self.isolate(scope=rollback).bind(lambda tree: self.structure().bind(lambda held: built(tree, held, rollback))), rollback, scope)

    def isolate(self, *, scope: ExitStack | None = None) -> Outcome[bpy.types.NodeTree]:
        """Returns the group of the effect after giving it a copy of its own where another user shares it or a library holds it."""

        def separated(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            if tree.is_editable and tree.users - tree.use_fake_user == 1:
                return Ok(tree)
            with ExitStack() as rollback:
                copy = typed(bpy.types.CompositorNodeTree, tree, tree.copy()).bind(
                    lambda made: self.ownership.adopt(self.namespace, made, source=self.scene, scope=rollback).bind(
                        lambda held: write(self.owner, {"node_group": held}, scope=rollback).map(lambda _: held)
                    )
                )
                return commit(copy, rollback, scope)

        return self.group.bind(separated)


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def staged(*scenes: bpy.types.Scene) -> Generator[None]:
    """Leaves the effects of scenes as a render sets them for the scope, so no update brings them back in step with their scene."""
    token = _STAGED.set(_STAGED.get() | {scene.session_uid for scene in scenes})
    try:
        yield
    finally:
        _STAGED.reset(token)


def is_staged(scene: bpy.types.Scene, /) -> bool:
    """Whether a render sets the effects of a scene itself."""
    return scene.session_uid in _STAGED.get()


def group_context(scene: bpy.types.Scene, namespace: str, /) -> Outcome[GroupContext]:
    """Returns the context groups of a scene are built in, under the open color configuration and the grids the scene states."""
    return combined(called(PyOpenColorIO.GetCurrentConfig, scene), stated_rasters(scene, namespace)).map(
        lambda config, rasters: GroupContext(scene=scene, namespace=namespace, config=config, rasters=rasters)
    )


def add_group[R: CompositorRecord](
    effect: CompositorEffect[R], entry: Entry[R], scene: bpy.types.Scene, namespace: str, /, *, name: str | None = None, index: int | None = None, scope: ExitStack | None = None
) -> Outcome[PlacedEffect[R]]:
    """Adds an effect to a scene with a group and values of its own, wherever the index says."""
    structure = effect.structure(entry)
    codec = PlacedEffect.stored(namespace, effect.record)
    with ExitStack() as rollback:
        placed = (
            group_context(scene, namespace)
            .bind(lambda context: effect_group(effect, structure, context, scope=rollback))
            .bind(lambda group: group.install(namespace, of=Some(scene), scope=rollback))
            .bind(lambda tree: codec.write(tree, structure).map(lambda _: tree))
            .bind(lambda tree: add_effect(scene, tree, name=effect.title if name is None else name, index=index, enables=effect.enables if entry.enables is None else entry.enables, scope=rollback))
            .map(lambda owner: PlacedEffect(effect=effect, scene=scene, owner=owner, namespace=namespace))
        )
        return commit(placed.bind(lambda held: held.enter(effect.values(entry)).bind(lambda _: held.refresh()).map(lambda _: held)), rollback, scope)


def placed_effects[R: CompositorRecord](scene: bpy.types.Scene, effect: CompositorEffect[R], namespace: str, /) -> tuple[PlacedEffect[R], ...]:
    """Returns the effects of one kind a scene runs itself, in stack order."""
    return tuple(PlacedEffect(effect=effect, scene=scene, owner=owner, namespace=namespace) for owner, tag in tagged(scene, namespace).items() if tag.key == effect.kind)


def tagged(scene: bpy.types.Scene, namespace: str, /) -> dict[bpy.types.SceneCompositorEffect, OwnershipTag]:
    """Returns the scene effects whose groups carry a tag of the namespace, in stack order."""
    return {effect: tag for effect in scene.compositor_effects if effect.node_group is not None for tag in OwnershipTag.read(namespace, effect.node_group).to_list()}


def viewed(group: NodeGroup, tree: bpy.types.NodeTree, namespace: str, /) -> NodeGroup:
    """Returns the group with the Viewer node a command put in its tree, on the node it shows."""
    keys = {node: tag.key for node in tree.nodes for tag in OwnershipTag.read(namespace, node).to_list()}
    viewers = tuple(node for node, key in keys.items() if key == VIEWER)
    if not viewers:
        return group
    sockets = KeyedTree.of(tree, namespace).sockets
    semantic = {identifier: key for side in (sockets.inputs, sockets.outputs) for key, identifier in side.items()}

    def endpoint(node: bpy.types.Node, socket: bpy.types.NodeSocket) -> End:
        return End(node=keys[node], socket=semantic.get(socket.identifier, socket.identifier) if keys[node] in {INPUTS, OUTPUTS} else socket.identifier)

    links = (
        Link(source=endpoint(source, outlet), target=endpoint(target, inlet))
        for viewer in viewers
        for socket in socket_at(viewer.inputs, "Image").to_option().to_list()
        for link in links_of(socket)
        for source, outlet, target, inlet in (endpoints(link),)
        if keys.get(source) in group.graph.nodes
    )
    graph = msgspec.structs.replace(group.graph, nodes={**group.graph.nodes, VIEWER: Node(kind=bpy.types.CompositorNodeViewer)}, links=(*group.graph.links, *links))
    return msgspec.structs.replace(group, graph=graph)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PlacedEffect", "Toward", "placed_effects"]
