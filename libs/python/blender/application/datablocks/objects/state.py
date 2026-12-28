"""An object brought to a stated condition: its members, material slots, visibility and ordered stacks."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import accumulate, chain
from types import MappingProxyType
from typing import TYPE_CHECKING

import bpy
from expression import Error, Ok, option
from mathutils import Matrix
import msgspec

from rasm.datablocks.animation.curves import clear_animation
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna import paths
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.iterables import reachable

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Step = Callable[[], Outcome[object]]


class StackEntry[K: str](msgspec.Struct, frozen=True, kw_only=True):
    """A modifier, constraint or shader effect of a type, with the members to set on it by data path."""

    kind: K
    values: Mapping[str, Value | BpyStruct] = MappingProxyType({})


class ObjectState(msgspec.Struct, frozen=True, kw_only=True):
    """What an object should be, whatever it holds now. A part at `None` stays as it is.

    `values` are members by data path, `data` and `parent` among them. `placement` is the matrix in the parent's space. Slots and stacks list everything the object should have, in order.
    An entry of the same name and type stays, and any other goes with its animation, which Blender would hand to the next entry of that name.
    """

    values: Mapping[str, Value | BpyStruct] = MappingProxyType({})
    placement: Matrix | None = None
    hidden: bool | None = None
    selected: bool | None = None
    material_slots: tuple[Mapping[str, Value | BpyStruct], ...] | None = None
    vertex_groups: Mapping[str, Mapping[str, Value | BpyStruct]] | None = None
    modifiers: Mapping[str, StackEntry["rna_enums.ObjectModifierTypeItems"]] | None = None
    constraints: Mapping[str, StackEntry["rna_enums.ConstraintTypeItems"]] | None = None
    shader_effects: Mapping[str, StackEntry["rna_enums.ObjectShaderfxTypeItems"]] | None = None

    def apply(self, item: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...] = (), /) -> Outcome[Mapping[str, Value | BpyStruct]]:
        """Brings an object to this state, hidden and selected in the layers given. What Blender would refuse or drop is a fault before the first write.

        Returns:
            What each member it changed held before, by data path from the object.
        """
        target = original if isinstance(original := item.original, bpy.types.Object) else item

        def stated(steps: tuple[tuple[Step, ...], ...]) -> Outcome[Mapping[str, Value | BpyStruct]]:
            def finished(before: Mapping[str, Value | BpyStruct]) -> Outcome[Mapping[str, Value | BpyStruct]]:
                done = completed(step() for step in chain.from_iterable(steps))
                return done.bind(lambda _: write(target, self._entries())).map(lambda after: MappingProxyType({**after, **before}))

            return write(target, self.values).bind(finished)

        return accumulated((self._reachable(target), *self._slots(target), Ok(self._layered(target, layers)), *self._stacks(target))).bind(stated)

    def _reachable(self, item: bpy.types.Object, /) -> Outcome[tuple[Step, ...]]:
        """Refuses the two pointers Blender clears or drops without an error."""
        parent = self.values.get("parent")
        loops = isinstance(parent, bpy.types.Object) and item in reachable((parent,), lambda held: () if held.parent is None else (held.parent,))
        drops = item.mode == "EDIT" and self.values.get("data", item.data) != item.data
        return accumulated((
            Error(Fault.of(Reason.OUTSIDE, f"{item!r}.parent", parent, member="objects outside its own hierarchy")) if loops else Ok(None),
            Error(Fault.of(Reason.OUTSIDE, f"{item!r}.mode", item.mode, member="a mode other than Edit Mode, where data writes drop")) if drops else Ok(None),
        )).map(lambda _: ())

    def _slots(self, item: bpy.types.Object, /) -> tuple[Outcome[tuple[Step, ...]], ...]:
        """Sizes the materials of the data the object will have, as its slots follow them."""
        if self.material_slots is None:
            return ()
        count, stated = len(self.material_slots), self.values.get("data")

        def sized(materials: bpy.types.IDMaterials) -> tuple[Step, ...]:
            def resize() -> None:
                for _ in range(count - len(materials)):
                    materials.append(None)
                for _ in range(len(materials) - count):
                    materials.pop()

            return (partial(bpy_call, item, resize),) if len(materials) != count else ()

        return (
            option
            .of_optional(stated if isinstance(stated, bpy.types.ID) else item.data)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, item, member="data.materials"))
            .bind(lambda block: Descriptor.resolve(block, "materials", bpy.types.CollectionProperty).map(lambda member: sized(getattr(block, member.prop.identifier)))),
        )

    def _layered(self, item: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...], /) -> tuple[Step, ...]:
        def changed(change: Callable[[], None], /) -> Step:
            return lambda: bpy_call(item, change)

        return tuple(
            changed(partial(change, wanted, view_layer=layer))
            for layer in layers
            for wanted, read, change in ((self.hidden, item.hide_get, item.hide_set), (self.selected, item.select_get, item.select_set))
            if wanted is not None and read(view_layer=layer) != wanted
        )

    def _stacks(self, item: bpy.types.Object, /) -> tuple[Outcome[tuple[Step, ...]], ...]:
        groups, modifiers, constraints, effects = item.vertex_groups, item.modifiers, item.constraints, item.shader_effects
        regroup: Outcome[Callable[[str, int], Outcome[object]]] = Ok(partial(_move_vertex_group, item)).filter_with(
            lambda _: not (isinstance(item.data, bpy.types.Lattice) and item.mode == "EDIT"),
            lambda _: Fault.of(Reason.OUTSIDE, f"{item!r}.mode", item.mode, member="Object Mode for lattice vertex-group reordering"),
        )
        named = None if self.vertex_groups is None else dict.fromkeys(self.vertex_groups)
        return (
            _restacked(groups, named, groups.remove, lambda name, _: groups.new(name=name), regroup),
            _restacked(modifiers, _kinds(self.modifiers), modifiers.remove, lambda name, kind: modifiers.new(name, type=kind), Ok(partial(_move_modifier, modifiers)), pinned=True),
            _restacked(
                constraints,
                _kinds(self.constraints),
                constraints.remove,
                lambda name, kind: constraints.new(kind, name=name),
                Ok(lambda name, index: bpy_call(constraints, constraints.move, constraints.find(name), index)),
            ),
            _restacked(effects, _kinds(self.shader_effects), effects.remove, lambda name, kind: effects.new(name, type=kind), Ok(partial(_move_shader_effect, item))),
        )

    def _entries(self) -> dict[str, Value | BpyStruct]:
        """Lists what is left to write once the slots and stacks stand, by data path from the object, with the placement in the parent's space."""
        stacks: dict[str, Mapping[str, Mapping[str, Value | BpyStruct]]] = {
            "vertex_groups": self.vertex_groups or {},
            "modifiers": _values(self.modifiers),
            "constraints": _values(self.constraints),
            "shader_effects": _values(self.shader_effects),
        }
        frames = {} if self.placement is None else {"matrix_parent_inverse": Matrix.Identity(4), "matrix_basis": self.placement}
        return {
            **{name: tuple(component for row in matrix.transposed() for component in row) for name, matrix in frames.items()},
            **{paths.joined(f"material_slots{paths.item(index)}", path): value for index, values in enumerate(self.material_slots or ()) for path, value in values.items()},
            **{paths.joined(f"{stack}{paths.item(name)}", path): value for stack, entries in stacks.items() for name, values in entries.items() for path, value in values.items()},
        }


# --- [OPERATIONS] -----------------------------------------------------------------------


def _values[K: str](entries: Mapping[str, StackEntry[K]] | None, /) -> dict[str, Mapping[str, Value | BpyStruct]]:
    return {name: entry.values for name, entry in (entries or {}).items()}


def _kinds[K: str](entries: Mapping[str, StackEntry[K]] | None, /) -> dict[str, K] | None:
    return None if entries is None else {name: entry.kind for name, entry in entries.items()}


# --- [STACKS]


def _restacked[T: bpy.types.VertexGroup | bpy.types.Modifier | bpy.types.Constraint | bpy.types.ShaderFx, K: str | None](
    stack: "bpy.types.bpy_prop_collection[T]",
    wanted: Mapping[str, K] | None,
    remove: Callable[[T], object],
    create: Callable[[str, K], T | None],
    move: Outcome[Callable[[str, int], Outcome[object]]],
    /,
    *,
    pinned: bool = False,
) -> Outcome[tuple[Step, ...]]:
    """Plans the fewest removals, additions and moves that leave the wanted entries in order, refusing a type the stack does not make. Without wanted entries the stack stays."""
    if wanted is None:
        return Ok(())
    current = {row.name: row.type if isinstance(row, bpy.types.Modifier | bpy.types.Constraint | bpy.types.ShaderFx) else None for row in stack}
    kept = tuple(name for name, kind in current.items() if name in wanted and wanted[name] == kind)
    adding = tuple(name for name in wanted if name not in kept)
    ranks = {name: index for index, name in enumerate((*kept, *adding))}
    lowest = tuple(accumulate((ranks[name] for name in reversed(tuple(wanted))), min))
    moves = tuple((name, index) for index, name in enumerate(wanted) if (adding and pinned) or ranks[name] != lowest[-1 - index])
    makes = frozenset(choice.identifier for prop in rna_definition(stack).functions["new"].parameters if isinstance(prop, bpy.types.EnumProperty) and not prop.is_output for choice in prop.enum_items)

    def removed(name: str) -> Outcome[object]:
        row = stack[name]
        return clear_animation(row, shared=False).bind(lambda _: bpy_call(stack, remove, row))

    def added(name: str) -> Outcome[object]:
        return bpy_call(stack, create, name, wanted[name]).filter_with(lambda made: made is not None, lambda _: Fault.of(Reason.ABSENT, stack, member=name))

    kinds = accumulated(
        Ok(kind).filter_with(makes.__contains__, partial(Fault.of, Reason.OUTSIDE, stack, member=", ".join(sorted(makes)))) for kind in map(wanted.__getitem__, adding) if kind is not None
    )
    changes = (*(partial(removed, name) for name in current if name not in kept), *(partial(added, name) for name in adding))
    ordered = move.map(lambda mover: (*changes, *(partial(mover, name, index) for name, index in moves))) if moves else Ok(changes)
    return combined(kinds, ordered).map(lambda _, steps: steps)


def _move_vertex_group(item: bpy.types.Object, name: str, index: int) -> Outcome[object]:
    """Moves a vertex group with its weights through Blender's operator, the active group staying active."""
    groups = item.vertex_groups
    before, active = groups.find(name), groups.active
    override = bpy.context.temp_override(object=item, active_object=item)
    with ExitStack() as scope, override:
        scope.callback(setattr, groups, "active", active)
        return write(groups, {"active_index": before}).bind(
            lambda _: completed(call_operator(bpy.ops.object.vertex_group_move, {"direction": "UP" if index < before else "DOWN"}) for _ in range(abs(index - before)))
        )


def _move_shader_effect(item: bpy.types.Object, name: str, index: int) -> Outcome[object]:
    """Moves a shader effect through Blender's operator, as its collection has no move."""
    return call_operator(bpy.ops.object.shaderfx_move_to_index, {"shaderfx": name, "index": index}, override=bpy.context.temp_override(object=item, active_object=item))


def _move_modifier(stack: bpy.types.ObjectModifiers, name: str, index: int) -> Outcome[object]:
    """Moves a modifier, a fault where one pinned last is in the way, as Blender refuses that without an error."""
    before = stack.find(name)
    modifier = stack[before]
    blocked = tuple(held for held in stack[min(before, index) : max(before, index) + 1] if held.use_pin_to_last != modifier.use_pin_to_last)
    return Error(Fault.of(Reason.OUTSIDE, modifier, blocked, member="its pinned modifier segment")) if blocked else bpy_call(stack, stack.move, before, index)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ObjectState", "StackEntry"]
