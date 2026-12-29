"""Compositor groups where they run: an effect of a scene, a strip or a layer, and a stack of layers, with every value read and written by the key of its control."""

from abc import abstractmethod
from collections import Counter
from collections.abc import Callable, Collection, Mapping
from contextlib import AbstractContextManager, ExitStack
from enum import Enum
from functools import partial
from types import GenericAlias
from typing import Final, override, Protocol, Self

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Entry
from rasm.compositing.effects.graphs import CameraFrame, effect_group, GroupContext
from rasm.compositing.operations.blending import Blend
from rasm.datablocks.animation import animate, animated_paths, Animation, clear_animation, copy_animation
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
from rasm.nodes.trees.editing import copy_tree
from rasm.nodes.trees.keys import GroupUser, KeyedTree
from rasm.nodes.trees.links import endpoints, links_of, socket_at
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.processors import ocio_call
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import commit, marked, unwrap
from rasm.render.compositor_effects import Enabled
from rasm.render.resolution.framing import stated_rasters

# --- [VALUES] ---------------------------------------------------------------------------

VIEWER: Final[Identifier] = "viewer"
_STAGED: Final = Counter[int]()

# --- [TYPES] ----------------------------------------------------------------------------


class _Definition[R: CompositorRecord](Protocol):
    """Builds a group within the scope that places it."""

    def __call__(self, effect: CompositorEffect[R], entry: Entry[R], context: GroupContext, /, *, scope: ExitStack) -> Outcome[NodeGroup]: ...


class Toward(Enum):
    """One step through an ordered sequence, valued by the index change it makes."""

    UP = -1
    DOWN = 1

    def stepped(self, index: int, count: int) -> int:
        """Returns the index one step from `index`, held inside a sequence of `count` items."""
        return min(max(index + self.value, 0), count - 1)


class Pinned(msgspec.Struct, frozen=True, kw_only=True):
    """Group that keeps the start of the stack, or its end where it comes `last`, outside the order of the effects."""

    ownership: Ownership[bpy.types.CompositorNodeTree]
    last: bool = False
    title: str | None = None
    enables: frozenset[Enabled] = frozenset(Enabled)
    conditions: tuple[Condition, ...] = ()

    @property
    def named(self) -> str:
        """Name of the scene effect that runs the group."""
        return bpy.path.display_name(self.ownership.key) if self.title is None else self.title

    def checked(self, context: bpy.types.Context, effect: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        """Checks every condition the group needs against the effect that runs it."""
        return accumulated(condition.check(context, effect) for condition in self.conditions).map(lambda _: None)


class Placed[T, O: GroupUser | bpy.types.CompositorNodeGroup = GroupUser | bpy.types.CompositorNodeGroup](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """A compositor group in use, with the struct that holds its input values.

    The group keeps the record that shapes it, every control at its default, as its structure. An edit answers with a fault that leaves
    everything as it was, and a `scope` undoes a success too when it closes. `key` leads every input of what shares its group with others.
    """

    scene: bpy.types.Scene
    owner: O
    namespace: str
    key: str = ""

    # --- [KIND]

    @property
    @abstractmethod
    def ownership(self) -> Ownership[bpy.types.CompositorNodeTree]:
        """Groups of this kind where they run."""

    @property
    @abstractmethod
    def codec(self) -> RecordProperty[T]:
        """Structure on the group."""

    @abstractmethod
    def definition(self, structure: T, context: GroupContext, tree: bpy.types.NodeTree, /, *, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
        """Returns the group a structure needs, `tree` being the one in use."""

    @abstractmethod
    def refresh(self, evaluated: bpy.types.Scene | None = None, /) -> Outcome[bool]:
        """Writes the hidden inputs the scene decides, from an evaluated copy of it when one is given, answering whether one changed."""

    @abstractmethod
    def _shown(self, structure: T, /) -> Outcome[Collection[Identifier]]:
        """Keys of the inputs a structure has."""

    @abstractmethod
    def _filled(self, structure: T, values: Mapping[Identifier, Value | EditorSettings], /) -> Outcome[T]: ...

    @abstractmethod
    def _planned(self, wanted: T, prior: T, /) -> Outcome[tuple[T, Mapping[Identifier, Value | EditorSettings]]]:
        """Structure a record needs in place of the prior one, and the values it states."""

    @abstractmethod
    def _shared(self, tree: bpy.types.NodeTree, /) -> bool:
        """Whether something else runs the group as well."""

    def _entered(self, _wanted: T, values: Mapping[Identifier, Value | EditorSettings], scope: ExitStack, /) -> Outcome[bool]:
        return self.enter(values, scope=scope)

    def at(self, scene: bpy.types.Scene, /) -> Self:
        """Returns the same group in an evaluated copy of its scene, one of a strip or inside another group as it is."""
        return msgspec.structs.replace(self, scene=scene, owner=scene.compositor_effects[self.owner.name] if isinstance(self.owner, bpy.types.SceneCompositorEffect) else self.owner)

    # --- [VALUES]

    def keyed(self, key: Identifier, /) -> Identifier:
        """Returns the key an input has in the group."""
        return item_key(self.key, key) if self.key else key

    @property
    def group(self) -> Outcome[bpy.types.NodeTree]:
        """Node group in use."""
        return KeyedTree.used_by(self.owner, self.namespace).map(lambda keys: keys.tree)

    def structure(self) -> Outcome[T]:
        """Reads what shapes the group, every control at its default."""
        codec = self.codec
        return self.group.bind(lambda tree: codec.read(tree).bind(lambda found: present(tree, codec.name, found)))

    def values(self, structure: T | None = None, /) -> Outcome[Mapping[Identifier, Value | EditorSettings]]:
        """Reads every control by key, a curve or ramp as a record."""
        shown = (self.structure() if structure is None else Ok(structure)).bind(self._shown)
        return combined(shown, KeyedTree.used_by(self.owner, self.namespace)).bind(
            lambda held, keys: accumulated(keys.value(self.owner, self.keyed(key)).map(lambda value, key=key: (key, value)) for key in held).map(dict[Identifier, Value | EditorSettings])
        )

    def enter(self, values: Mapping[Identifier, Value | bpy.types.ID | EditorSettings], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Writes input values by key, answering whether one changed."""
        return KeyedTree.used_by(self.owner, self.namespace).bind(lambda keys: keys.write(self.owner, {self.keyed(key): value for key, value in values.items()}, scope=scope))

    def read(self) -> Outcome[T]:
        """Reads the record as the artist left it."""
        return self.structure().bind(lambda held: self.values(held).bind(partial(self._filled, held)))

    def write(self, wanted: T, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Gives the group the values of a record, built again where the record needs another.

        What keeps its key keeps its keyframes and the nodes an artist put beside it. What goes takes its keyframes along, unless a scope can still bring it back.

        Returns:
            Whether anything changed.
        """

        def revised(prior: T, before: Mapping[Identifier, Value | EditorSettings], plan: tuple[T, Mapping[Identifier, Value | EditorSettings]]) -> Outcome[bool]:
            with ExitStack() as rollback:
                rollback.callback(lambda: unwrap(self.enter(before)))
                changed = (
                    (Ok(False) if plan[0] == prior else self.rebuild(plan[0], scope=rollback))
                    .bind(lambda rebuilt: self._entered(wanted, plan[1], rollback).map(lambda entered: rebuilt or entered))
                    .bind(lambda wrote: self.refresh().map(lambda derived: wrote or derived))
                )
                return commit(changed, rollback, scope).bind(lambda wrote: self.pruned(scope=scope).map(lambda _: wrote))

        return self.structure().bind(lambda prior: combined(self.values(prior), self._planned(wanted, prior)).bind(partial(revised, prior)))

    def pruned(self, *, scope: ExitStack | None = None) -> Outcome[Self]:
        """Removes animation of inputs lost by a committed edit once no scope can bring them back."""
        if scope is not None or isinstance(self.owner, bpy.types.CompositorNodeGroup):
            return Ok(self)
        gone = animated_paths(self.owner).map(lambda paths: tuple(path for path in paths if catch(self.owner.path_resolve, exception=ValueError)(path).is_error()))
        return gone.bind(lambda paths: clear_animation(self.owner, paths, shared=False)).map(lambda _: self)

    def copy_keyframes[V, P: GroupUser | bpy.types.CompositorNodeGroup](self, source: "Placed[V, P]", leads: Mapping[Identifier, Identifier], /) -> Outcome[None]:
        """Copies the keyframes and drivers of another one's inputs, in this scene or another. `leads` gives each key there, or what several start with, the one it has here."""

        def copied(theirs: KeyedTree, ours: KeyedTree) -> Outcome[None]:
            named = {source.keyed(old): self.keyed(new) for old, new in leads.items()}
            pairs = ((key, new + key.removeprefix(old)) for key in theirs.sockets.inputs for old, new in named.items() if key == old or key.startswith(f"{old}_"))
            return accumulated(combined(theirs.bound(source.owner, key), ours.bound(self.owner, other)).bind(copy_animation) for key, other in pairs).map(lambda _: None)

        return combined(KeyedTree.used_by(source.owner, source.namespace), KeyedTree.used_by(self.owner, self.namespace)).bind(copied)

    # --- [GROUPS]

    def rebuild(self, structure: T | None = None, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Builds the group again from the structure it stores, or from another, keeping every input value and every node an artist added."""

        def built(tree: bpy.types.NodeTree, held: T, rollback: ExitStack) -> Outcome[bool]:
            wanted = held if structure is None else structure
            rollback.callback(lambda: unwrap(self.codec.write(tree, held)))
            return (
                group_context(self.scene, self.namespace)
                .bind(lambda context: self.definition(wanted, context, tree, scope=rollback))
                .bind(lambda group: reconcile_tree(viewed(group, tree, self.namespace), tree, self.namespace, scope=rollback))
                .bind(lambda changed: self.codec.write(tree, wanted).map(lambda _: changed or wanted != held))
            )

        with ExitStack() as rollback:
            return commit(self.isolate(scope=rollback).bind(lambda tree: self.structure().bind(lambda held: built(tree, held, rollback))), rollback, scope)

    def isolate(self, *, scope: ExitStack | None = None) -> Outcome[bpy.types.NodeTree]:
        """Returns the group after giving its user a copy of its own where another one shares it or a library holds it."""

        def separated(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            if tree.is_editable and not self._shared(tree):
                return Ok(tree)
            with ExitStack() as rollback:
                made = copy_tree(tree).bind(partial(typed, bpy.types.CompositorNodeTree, tree))
                owned = made.bind(lambda copy: self.ownership.adopt(self.namespace, copy, source=self.scene, scope=rollback))
                return commit(owned.bind(lambda copy: write(self.owner, {"node_group": copy}, scope=rollback).map(lambda _: copy)), rollback, scope)

        return self.group.bind(separated)


class PlacedEffect[R: CompositorRecord = CompositorRecord](Placed[Entry[R]], frozen=True, kw_only=True):
    """An effect in use. Its `key` is empty where it has a group of its own, and that of its entry inside a layer stack."""

    effect: CompositorEffect[R]

    # --- [KIND]

    @property
    @override
    def ownership(self) -> Ownership[bpy.types.CompositorNodeTree]:
        return self.effect.ownership

    @property
    @override
    def codec(self) -> RecordProperty[Entry[R]]:
        return entry_codec(self.namespace, self.effect)

    @override
    def definition(self, structure: Entry[R], context: GroupContext, _tree: bpy.types.NodeTree, /, *, scope: ExitStack | None = None) -> Outcome[NodeGroup]:
        return effect_group(self.effect, structure, context, scope=scope)

    @override
    def _shown(self, structure: Entry[R], /) -> Outcome[Collection[Identifier]]:
        return Ok(self.effect.controls(structure))

    @override
    def _filled(self, structure: Entry[R], values: Mapping[Identifier, Value | EditorSettings], /) -> Outcome[Entry[R]]:
        return combined(self.effect.filled(structure, values), self.enabled()).map(lambda entry, enables: msgspec.structs.replace(entry, enables=enables))

    @override
    def _planned(self, wanted: Entry[R], prior: Entry[R], /) -> Outcome[tuple[Entry[R], Mapping[Identifier, Value | EditorSettings]]]:
        structure = self.effect.structure(msgspec.structs.replace(wanted, blend=prior.blend if wanted.blend is None else wanted.blend, key=prior.key))
        return Ok((structure, self.effect.values(wanted)))

    @override
    def _shared(self, tree: bpy.types.NodeTree, /) -> bool:
        return tree.users - tree.use_fake_user != 1

    @override
    def _entered(self, wanted: Entry[R], values: Mapping[Identifier, Value | EditorSettings], scope: ExitStack, /) -> Outcome[bool]:
        return combined(self.enter(values, scope=scope), self.enable(wanted.enables, scope=scope)).map(lambda *changes: any(changes))

    # --- [CONTROLS]

    def input(self, control: Callable[[Entry[R]], object] | Identifier, /) -> Outcome[BpyStruct]:
        """Returns the live input of a control, whose `value` takes keyframes and drivers.

        Args:
            control: Function that picks the control, as `lambda entry: entry.record.veil.size`, or the key of an input no record shows.

        Returns:
            The input, or an `ABSENT` fault where the group has none.
        """
        key = Ok(control) if isinstance(control, str) else self.structure().map(lambda held: self.effect.key(held, control))
        return key.bind(lambda found: KeyedTree.used_by(self.owner, self.namespace).bind(lambda keys: keys.bound(self.owner, self.keyed(found))))

    def change(self, edit: Callable[[R], Outcome[R]], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Edits the controls the effect has now, and leaves its blend, masks and flags."""
        return self.read().bind(lambda held: edit(held.record)).bind(lambda record: self.write(Entry(record), scope=scope))

    def copy_mask(self, source: "PlacedEffect", mask: str, /, *, scope: ExitStack | None = None) -> Outcome[str]:
        """Adds a mask of another effect after the ones here, with its values, keyframes and drivers. The other one can run in another scene, on a strip or in a layer.

        Returns:
            Key of the mask here.
        """

        def copied(theirs: Entry, held: Entry[R]) -> Outcome[str]:
            origin, blend = theirs.blend or Blend(), held.blend or Blend()
            found = next((item for item in origin.masks if item.key == mask), None)
            if found is None:
                return Error(Fault.of(Reason.ABSENT, source.owner, member=mask))
            grown = msgspec.structs.replace(blend, masks=(*blend.masks, msgspec.structs.replace(found, key="")))
            made = grown.masks[-1].key
            leads = {item_key(Entry.blend, Blend.masks, mask): item_key(Entry.blend, Blend.masks, made)}
            with ExitStack() as rollback:
                wrote = self.write(msgspec.structs.replace(held, blend=grown), scope=rollback).bind(lambda _: self.copy_keyframes(source, leads))
                return commit(wrote.map(lambda _: made), rollback, scope)

        return combined(source.read(), self.read()).bind(copied)

    # --- [EVALUATIONS]

    def enabled(self) -> Outcome[frozenset[Enabled] | None]:
        """Reads the evaluations that run the effect, `None` on a strip, which runs in all of them."""
        return Ok(Enabled.read(self.owner) if isinstance(self.owner, bpy.types.SceneCompositorEffect) else None)

    def enable(self, enables: frozenset[Enabled] | None, /, *, scope: ExitStack | None = None) -> Outcome[bool]:
        """Runs the effect in these evaluations alone, or leaves them while `None`."""
        owner = self.owner
        if enables is None or not isinstance(owner, bpy.types.SceneCompositorEffect):
            return Ok(False)
        with ExitStack() as rollback:
            return commit(Enabled.write(owner, enables, scope=rollback), rollback, scope)

    # --- [SCENE]

    def check(self) -> Outcome[None]:
        """Checks what the effect needs of its scene."""
        return Ok(None) if self.effect.check is None else typed(PlacedEffect, self.owner, self).bind(self.effect.check)

    @override
    def refresh(self, evaluated: bpy.types.Scene | None = None, /) -> Outcome[bool]:
        """Writes the hidden inputs the scene decides, read from an evaluated copy of the scene when one is given, as a frame change gives.

        Returns:
            Whether one changed. Keyframes are written on an edit alone.
        """
        source = self if evaluated is None else self.at(evaluated)

        def keyed() -> Outcome[bool]:
            tracks = typed(PlacedEffect, self.owner, self).bind(lambda held: accumulated(part.keyframes(held) for part in self.effect.derives if part.keyframes is not None))
            rows = tracks.bind(lambda parts: accumulated(self.input(key).map(lambda held, keys=keys: (held, Animation(path="value", source=keys))) for part in parts for key, keys in part.items()))
            return rows.bind(animate)

        derived = typed(PlacedEffect, self.owner, source).bind(lambda held: accumulated(part.of(held) for part in self.effect.derives if part.of is not None))
        inputs = combined(derived, source.frame())
        entered = self.check().bind(lambda _: inputs.bind(lambda parts, frame: self.enter({key: value for part in (*parts, frame) for key, value in part.items()})))
        return entered if evaluated is not None else entered.bind(lambda changed: keyed().map(lambda wrote: changed or wrote))

    def frame(self) -> Outcome[Mapping[Identifier, Value]]:
        """Values of the hidden camera frame inputs."""
        return CameraFrame.of(self.scene, self.namespace).map(lambda frame: frame.values)


# --- [OPERATIONS] -----------------------------------------------------------------------


def staged(*scenes: bpy.types.Scene) -> AbstractContextManager[None]:
    """Leaves the effects of scenes as a render sets them for the scope, so no update brings them back in step with their scene, on the thread that renders neither."""
    return marked(_STAGED, *(scene.session_uid for scene in scenes))


def is_staged(scene: bpy.types.Scene, /) -> bool:
    """Whether a render sets the effects of a scene itself."""
    return _STAGED[scene.session_uid] > 0


def group_context(scene: bpy.types.Scene, namespace: str, /) -> Outcome[GroupContext]:
    """Returns the context groups of a scene are built in, under the open color configuration and the grids the scene states."""
    return combined(ocio_call(PyOpenColorIO.GetCurrentConfig, scene), stated_rasters(scene, namespace)).map(
        lambda config, rasters: GroupContext(scene=scene, namespace=namespace, config=config, rasters=rasters)
    )


def entry_codec[R: CompositorRecord](namespace: str, effect: CompositorEffect[R], /) -> RecordProperty[Entry[R]]:
    """Structure kept on a group before a scene or strip can read its inputs."""
    return RecordProperty.of(namespace, "entry", msgspec.msgpack.Decoder(GenericAlias(Entry, (effect.record,))))


def place_group[R: CompositorRecord](
    effect: CompositorEffect[R],
    entry: Entry[R],
    scene: bpy.types.Scene,
    namespace: str,
    attach: Callable[[bpy.types.NodeTree, ExitStack], Outcome[PlacedEffect[R]]],
    /,
    *,
    define: _Definition[R] = effect_group,
    scope: ExitStack | None = None,
) -> Outcome[PlacedEffect[R]]:
    """Builds a group for an effect by `define`, hands it to `attach` for what runs it, and enters the values of the entry."""
    structure = effect.structure(entry)

    def entered(held: PlacedEffect[R]) -> Outcome[PlacedEffect[R]]:
        return held.enter(effect.values(entry)).bind(lambda _: held.refresh()).map(lambda _: held)

    with ExitStack() as rollback:
        placed = (
            group_context(scene, namespace)
            .bind(lambda context: define(effect, structure, context, scope=rollback))
            .bind(lambda group: group.install(namespace, source=scene, scope=rollback))
            .bind(lambda tree: entry_codec(namespace, effect).write(tree, structure).bind(lambda _: attach(tree, rollback)))
            .bind(entered)
        )
        return commit(placed, rollback, scope)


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
