"""Capture and restore native object configuration and ordered stacks."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import partial
from itertools import accumulate, chain
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from mathutils import Matrix
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.writes import WriteReport, written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Step = Callable[[], Outcome[None]]


class StackEntry[K: str | None](msgspec.Struct, frozen=True, kw_only=True):
    """Desired modifier, constraint, or shader effect."""

    kind: K
    values: Option[Snapshot] = NOTHING


class ObjectState(msgspec.Struct, frozen=True, kw_only=True):
    """Desired object state, each field unchanged when `Nothing`."""

    data: Option[IdReference[bpy.types.ID] | None] = NOTHING
    parent: Option[IdReference[bpy.types.Object] | None] = NOTHING
    material_slots: Option[tuple[Snapshot, ...]] = NOTHING
    values: Option[Snapshot] = NOTHING
    placement: Option[Matrix] = NOTHING
    hidden: Option[bool] = NOTHING
    selected: Option[bool] = NOTHING
    vertex_groups: Option[Mapping[str, StackEntry[None]]] = NOTHING
    modifiers: Option[Mapping[str, StackEntry["rna_enums.ObjectModifierTypeItems"]]] = NOTHING
    constraints: Option[Mapping[str, StackEntry["rna_enums.ConstraintTypeItems"]]] = NOTHING
    shader_effects: Option[Mapping[str, StackEntry["rna_enums.ObjectShaderfxTypeItems"]]] = NOTHING

    def _stacks(self, item: bpy.types.Object) -> tuple[Outcome[tuple[Step, ...]], ...]:
        """Plans collection changes before any object writes."""
        groups, modifiers, constraints, effects = item.vertex_groups, item.modifiers, item.constraints, item.shader_effects
        return (
            *(
                restacked(
                    groups,
                    entries,
                    groups.remove,
                    lambda name, _: groups.new(name=name),
                    Ok(partial(vertex_group_moved, item)).filter_with(
                        lambda _: not (isinstance(item.data, bpy.types.Lattice) and item.mode == "EDIT"),
                        lambda _: Fault.of(Reason.OUTSIDE, f"{item!r}.mode", item.mode, member="Object Mode for lattice vertex-group reordering"),
                    ),
                )
                for entries in self.vertex_groups.to_list()
            ),
            *(
                restacked(modifiers, entries, modifiers.remove, lambda name, kind: modifiers.new(name, type=kind), Ok(partial(modifier_moved, modifiers)), pinned=True)
                for entries in self.modifiers.to_list()
            ),
            *(
                restacked(
                    constraints,
                    entries,
                    constraints.remove,
                    lambda name, kind: constraints.new(kind, name=name),
                    Ok(lambda name, index: catch(constraints.move, exception=RuntimeError)(constraints.find(name), index).map_error(partial(Fault.of, BlenderReason.REFUSED, constraints))),
                )
                for entries in self.constraints.to_list()
            ),
            *(restacked(effects, entries, effects.remove, lambda name, kind: effects.new(name, type=kind), Ok(partial(shader_effect_moved, item))) for entries in self.shader_effects.to_list()),
        )

    def prepared(self) -> Outcome[Callable[[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], Outcome[WriteReport]]]:
        """Resolves state handles once and reconciles the authored object in its parent frame."""
        framed = self.placement.map(
            lambda matrix: Snapshot.of(
                bpy.types.Object,
                {
                    ("matrix_parent_inverse",): tuple(component for row in Matrix.Identity(4) for component in row),
                    ("matrix_basis",): tuple(component for row in matrix.transposed() for component in row),
                },
            )
        )

        def live[T: bpy.types.ID](handle: Option[IdReference[T] | None]) -> Outcome[Option[T | None]]:
            return handle.map(lambda held: Ok(Some(None)) if held is None else held.resolve().map(Some)).default_value(Ok(NOTHING))

        def each(found: tuple[Option[bpy.types.ID | None], Option[bpy.types.Object | None]], source: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...]) -> Outcome[WriteReport]:
            item = original if isinstance(original := source.original, bpy.types.Object) else source

            def applied() -> Outcome[WriteReport]:
                pairs = chain(
                    ((item, values) for values in (*self.values.to_list(), *framed.to_list())),
                    (pair for slots in self.material_slots.to_list() for pair in zip(item.material_slots, slots)),
                    (
                        (stack[name], values)
                        for stack, wanted in (
                            (item.vertex_groups, self.vertex_groups),
                            (item.modifiers, self.modifiers),
                            (item.constraints, self.constraints),
                            (item.shader_effects, self.shader_effects),
                        )
                        for entries in wanted.to_list()
                        for name, entry in entries.items()
                        for values in entry.values.to_list()
                    ),
                )
                return accumulated(report.outcome.map(lambda _: report) for owner, values in pairs for report in (values.apply(owner),)).map(WriteReport.join)

            data, parent = found
            pointed = tuple((path, block) for path, held in ((("data",), data), (("parent",), parent)) for block in held.to_list())

            refused = partial(Fault.of, BlenderReason.REFUSED, item)
            unchanged: Outcome[tuple[Step, ...]] = Ok(())

            def resized(slots: tuple[Snapshot, ...]) -> Outcome[tuple[Step, ...]]:
                def steps(materials: bpy.types.IDMaterials) -> tuple[Step, ...]:
                    delta = len(slots) - len(materials)
                    change = partial(materials.append, None) if delta > 0 else materials.pop

                    @catch(exception=RuntimeError)
                    def sized() -> None:
                        for _ in range(abs(delta)):
                            change()

                    return (lambda: sized().map_error(refused),) if delta else ()

                block = data.default_value(item.data)
                return (
                    option
                    .of_optional(block)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, item, member="data.materials"))
                    .bind(lambda block: Descriptor.resolve(block, ("materials",), bpy.types.CollectionProperty).map(lambda member: getattr(block, member.prop.identifier)))
                    .map(steps)
                )

            def layered(layer: bpy.types.ViewLayer) -> tuple[Step, ...]:
                def wrote(write: Callable[[bool], None], /, *, value: bool) -> Outcome[None]:
                    return catch(write, exception=RuntimeError)(value).map_error(refused)

                writes = (
                    (partial(item.hide_set, view_layer=layer), self.hidden.filter(lambda hide: item.hide_get(view_layer=layer) != hide)),
                    (partial(item.select_set, view_layer=layer), self.selected.filter(lambda select: item.select_get(view_layer=layer) != select)),
                )
                return tuple(partial(wrote, write, value=value) for write, wanted in writes for value in wanted.to_list())

            def parenting(block: bpy.types.Object | None, /) -> Outcome[tuple[Step, ...]]:
                match block:
                    case bpy.types.Object() if block == item or block in item.children_recursive:
                        return Error(Fault.of(Reason.OUTSIDE, f"{item!r}.parent", block, member="objects outside its own hierarchy"))
                    case _:
                        return unchanged

            plan = accumulated((
                *data.map(
                    lambda block: unchanged.filter_with(
                        lambda _: item.data == block or item.mode != "EDIT",
                        lambda _: Fault.of(Reason.OUTSIDE, f"{item!r}.mode", item.mode, member="a mode other than Edit Mode, where data writes drop"),
                    )
                ).to_list(),
                *self.material_slots.map(resized).to_list(),
                *parent.map(parenting).to_list(),
                Ok(tuple(chain.from_iterable(map(layered, layers)))),
                *self._stacks(item),
            )).map(lambda parts: tuple(chain.from_iterable(parts)))
            return (
                plan
                .bind(lambda planned: completed(written(item, path, block) for path, block in pointed).map(lambda _: planned))
                .bind(lambda planned: completed(step() for step in planned))
                .bind(lambda _: applied())
            )

        return combined(live(self.data), live(self.parent)).map(lambda *found: partial(each, found))

    def apply(self, item: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...] = (), /) -> Outcome[WriteReport]:
        """Applies the object state and returns its native writes."""
        return self.prepared().bind(lambda write: write(item, layers))


# --- [OPERATIONS] -----------------------------------------------------------------------


def vertex_group_moved(item: bpy.types.Object, name: str, index: int) -> Outcome[None]:
    """Moves a vertex group through the stock operator, preserving weights and active group."""
    groups = item.vertex_groups
    before = groups.find(name)

    override = bpy.context.temp_override(object=item, active_object=item)
    direction = "UP" if index < before else "DOWN"

    with ExitStack() as scope, override:
        return (
            option
            .of_optional(groups.active)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, groups, member="active"))
            .bind(lambda active: written(groups, ("active_index",), before).map(lambda _: scope.callback(setattr, groups, "active", active)))
            .bind(lambda _: completed(call_operator(bpy.ops.object.vertex_group_move, {"direction": direction}) for _ in range(abs(index - before))))
            .map(lambda _: None)
        )


def shader_effect_moved(item: bpy.types.Object, name: str, index: int) -> Outcome[None]:
    """Moves a shader effect through the stock operator, preserving effect data."""
    return call_operator(bpy.ops.object.shaderfx_move_to_index, {"shaderfx": name, "index": index}, override=Some(bpy.context.temp_override(object=item, active_object=item))).map(lambda _: None)


def modifier_moved(stack: bpy.types.ObjectModifiers, name: str, index: int) -> Outcome[None]:
    """Moves a modifier within its live pinned segment, reporting the boundary Blender refuses without an error."""
    before = stack.find(name)
    modifier = stack[before]
    pinned = modifier.use_pin_to_last
    blocked = tuple(held for held in stack[min(before, index) : max(before, index) + 1] if held.use_pin_to_last != pinned)
    return (
        Error(Fault.of(Reason.OUTSIDE, modifier, blocked, member="its pinned modifier segment"))
        if blocked
        else catch(stack.move, exception=RuntimeError)(before, index).map_error(partial(Fault.of, BlenderReason.REFUSED, stack))
    )


def restacked[T: bpy.types.VertexGroup | bpy.types.Modifier | bpy.types.Constraint | bpy.types.ShaderFx, K: str | None](
    stack: "bpy.types.bpy_prop_collection[T]",
    entries: Mapping[str, StackEntry[K]],
    remove: Callable[[T], None],
    create: Callable[[str, K], T | None],
    move: Outcome[Callable[[str, int], Outcome[None]]],
    /,
    *,
    pinned: bool = False,
) -> Outcome[tuple[Step, ...]]:
    """Reuses matching entries, validates types and schedules changes in target order."""
    rejected = partial(Fault.of, BlenderReason.REFUSED, stack)
    current = {row.name: row.type if isinstance(row, bpy.types.Modifier | bpy.types.Constraint | bpy.types.ShaderFx) else None for row in stack}
    kept = {name: None for name, kind in current.items() if (entry := entries.get(name)) is not None and entry.kind == kind}
    leaving = (name for name in current if name not in kept)
    adding = tuple(name for name in entries if name not in kept)
    ranks = {name: index for index, name in enumerate(chain(kept, adding))}
    minima = tuple(accumulate((ranks[name] for name in reversed(tuple(entries))), min))
    moves = tuple((name, index) for index, name in enumerate(entries) if (adding and pinned) or ranks[name] != minima[-1 - index])
    choices = tuple(choice.identifier for prop in rna_definition(stack).functions["new"].parameters if isinstance(prop, bpy.types.EnumProperty) and not prop.is_output for choice in prop.enum_items)
    kinds = accumulated(Ok(entry.kind).filter_with(choices.__contains__, partial(Fault.of, Reason.OUTSIDE, stack, member=", ".join(choices))) for entry in entries.values() if entry.kind is not None)

    def removed(name: str) -> Outcome[None]:
        return catch(remove, exception=RuntimeError)(stack[name]).map_error(rejected)

    def added(name: str) -> Outcome[None]:
        return (
            catch(create, exception=RuntimeError)(name, entries[name].kind)
            .map_error(rejected)
            .filter_with(lambda made: made is not None, lambda _: Fault.of(Reason.ABSENT, stack, member=name))
            .map(lambda _: None)
        )

    planned = (*(partial(removed, name) for name in leaving), *(partial(added, name) for name in adding))

    def reordered(mover: Callable[[str, int], Outcome[None]]) -> tuple[Step, ...]:
        return (*planned, *(partial(mover, name, index) for name, index in moves))

    return combined(kinds, move.map(reordered) if moves else Ok(planned)).map(lambda _, second: second)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ObjectState", "StackEntry"]
