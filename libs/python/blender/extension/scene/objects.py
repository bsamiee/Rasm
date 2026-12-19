"""Object state, stacks, placement, owned objects, mesh geometry, and scoped targets."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import accumulate, chain, repeat
from typing import Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, snd, Some
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, combined, Fault, Outcome, paired, Reason, typed

from ..commands.native import called
from ..data.ids.ownership import kept_block, Ownership, retained
from ..data.ids.references import Handle
from ..data.lifecycle.identity import Identity
from ..data.rna.conditions import Objects, Scenes, Scope, Selection, ViewLayers
from ..data.rna.descriptors import Descriptor, written
from ..data.rna.paths import rna_definition, rooted
from ..data.rna.snapshots import Applied, Snapshot
from ..errors import HostReason
from .collections import relinked

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Step = Callable[[], Outcome[None]]

# --- [CONSTANTS] ------------------------------------------------------------------------

VERTEX: Final = Descriptor.of(bpy.types.MeshVertex, ("co",), bpy.types.FloatProperty).prop

# --- [MODELS] ---------------------------------------------------------------------------


class StackEntry[K: str | None](msgspec.Struct, frozen=True, kw_only=True):
    """Desired modifier, constraint, or shader effect."""

    kind: K
    values: Option[Snapshot] = NOTHING


class ObjectState(msgspec.Struct, frozen=True, kw_only=True):
    """Desired object state, each field unchanged when `Nothing`."""

    data: Option[Handle[bpy.types.ID] | None] = NOTHING
    parent: Option[Handle[bpy.types.Object] | None] = NOTHING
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
                    Ok(lambda name, index: catch(constraints.move, exception=RuntimeError)(constraints.find(name), index).map_error(partial(Fault.of, HostReason.REFUSED, constraints))),
                )
                for entries in self.constraints.to_list()
            ),
            *(restacked(effects, entries, effects.remove, lambda name, kind: effects.new(name, type=kind), Ok(partial(shader_effect_moved, item))) for entries in self.shader_effects.to_list()),
        )

    def prepared(self) -> Outcome[Callable[[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], Outcome[Applied]]]:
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

        def live[T: bpy.types.ID](handle: Option[Handle[T] | None]) -> Outcome[Option[T | None]]:
            return handle.map(lambda held: Ok(Some(None)) if held is None else held.resolve().map(Some)).default_value(Ok(NOTHING))

        def each(found: tuple[Option[bpy.types.ID | None], Option[bpy.types.Object | None]], source: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...]) -> Outcome[Applied]:
            item = original if isinstance(original := source.original, bpy.types.Object) else source

            def applied(_: None) -> Outcome[Applied]:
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
                return accumulated(report.outcome.map(lambda _: report) for owner, values in pairs for report in (values.apply(owner),)).map(Applied.join)

            data, parent = found
            pointed = tuple((path, block) for path, held in ((("data",), data), (("parent",), parent)) for block in held.to_list())

            refused = partial(Fault.of, HostReason.REFUSED, item)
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
                .bind(lambda planned: accumulated(written(item, path, block) for path, block in pointed).map(lambda _: planned))
                .bind(lambda planned: reduce(lambda done, step: done.bind(lambda _: step()), planned, Ok(None)))
                .bind(applied)
            )

        return paired(live(self.data), live(self.parent)).map(lambda found: partial(each, found))

    def apply(self, item: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...] = (), /) -> Outcome[Applied]:
        """Applies the object state and returns its native writes."""
        return self.prepared().bind(lambda write: write(item, layers))


# --- [OPERATIONS] -----------------------------------------------------------------------


def frame_delta(source: Matrix, destination: Matrix, /) -> Outcome[Matrix]:
    """Returns the transform carrying the source frame onto the destination in their shared space.

    Source and destination usually carry basis vectors as columns and a homogeneous origin.
    Left-compose the result with a pose or apply it to a point in the shared space.
    A singular source or incompatible matrix dimensions return Blender's refusal.
    """
    try:
        inverse: Matrix = source.inverted()
        return Ok(destination @ inverse)
    except ValueError as error:
        return Error(Fault.of(HostReason.REFUSED, Matrix.inverted, error))


# --- [READS]


def active_object(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Object]:
    """Returns active object of view layer, `absent` when none is active."""
    objects = view_layer.objects
    return option.of_optional(objects.active).to_result_with(lambda: Fault.of(Reason.ABSENT, objects, member="active"))


def descendants(item: bpy.types.Object, view_layer: bpy.types.ViewLayer) -> tuple[bpy.types.Object, ...]:
    """Returns descendants of object the view layer holds, at any depth."""
    held = frozenset(view_layer.objects)
    return tuple(child for child in item.children_recursive if child in held)


def bound_corners(items: Iterable[bpy.types.Object], depsgraph: bpy.types.Depsgraph, /, *, include_instances: bool = True) -> NDArray[numpy.float64]:
    """Copies evaluated world-space bounds of objects and, by default, instances they generate."""
    sources = dict.fromkeys(source for item in items for source in (item.original if item.is_evaluated else item,) if isinstance(source, bpy.types.Object))

    def has_points(item: bpy.types.Object, /) -> bool:
        match item.data:
            case bpy.types.Mesh(vertices=points) | bpy.types.PointCloud(points=points) | bpy.types.Curves(points=points) | bpy.types.Lattice(points=points) | bpy.types.Armature(bones=points):
                return bool(len(points))
            case bpy.types.Curve(splines=splines):
                return any(len(spline.points) or len(spline.bezier_points) for spline in splines)
            case _:
                return False

    direct = ((item, item.matrix_world) for item in (source.evaluated_get(depsgraph) for source in sources))
    instances = (
        (
            (item, instance.matrix_world)
            for instance in depsgraph.object_instances
            if instance.is_instance and instance.show_self
            for parent, item in ((instance.parent, instance.object),)
            if parent is not None and parent.original in sources and item is not None
        )
        if sources and include_instances
        else ()
    )
    evaluated = tuple(
        (box, numpy.asarray(matrix, dtype=numpy.float64)) for item, matrix in chain(direct, instances) if (box := numpy.asarray(item.bound_box, dtype=numpy.float64)).any() or has_points(item)
    )
    boxes = numpy.asarray([box for box, _ in evaluated], dtype=numpy.float64).reshape(-1, 8, 3)
    matrices = numpy.asarray([matrix for _, matrix in evaluated], dtype=numpy.float64).reshape(-1, 4, 4)
    return (boxes @ matrices[:, :3, :3].transpose(0, 2, 1) + matrices[:, None, :3, 3]).reshape(-1, 3)


# --- [CREATION]


def spawned(name: str, data: bpy.types.ID | None, collection: bpy.types.Collection) -> Outcome[bpy.types.Object]:
    """Creates object linked into collection, removing it on fault."""
    return kept_block(
        catch(bpy.data.objects.new, exception=RuntimeError)(name, data).map_error(partial(Fault.of, HostReason.REFUSED, name)),
        lambda item: relinked(collection, (item,), linked=True).map(lambda _: item),
    )


def owned_object[D: bpy.types.ID](
    rows: tuple[Ownership[bpy.types.Object], Ownership[D]],
    name: str,
    created: Callable[[], D],
    collection: bpy.types.Collection,
    identity: Identity,
    /,
    *,
    of: Option[bpy.types.ID] = NOTHING,
    slot: Option[int] = NOTHING,
    scope: Option[ExitStack] = NOTHING,
    seeded: Callable[[D], Outcome[D]] = Ok,
) -> Outcome[tuple[bpy.types.Object, D]]:
    """Reuses or builds the owned object of a row, a built object holding new data owned under the data row."""
    held, owner = rows

    with ExitStack() as rollback:

        def built() -> Outcome[bpy.types.Object]:
            return (
                catch(created, exception=RuntimeError)()
                .map_error(partial(Fault.of, HostReason.REFUSED, name))
                .bind(lambda block: owner.owned(identity, block, of=of, filled=seeded, scope=Some(rollback)))
                .bind(lambda block: spawned(name, block, collection))
            )

        return retained(
            held.made(identity, built, of=of, slot=slot, scope=Some(rollback)).bind(lambda item: typed(owner.kind, f"{item!r}.data", item.data).map(lambda block: (item, block))), rollback, scope
        )


# --- [CHANGES]


def vertex_group_moved(item: bpy.types.Object, name: str, index: int) -> Outcome[None]:
    """Moves a vertex group through the stock operator, preserving weights and active group."""
    groups = item.vertex_groups
    before = groups.find(name)

    def shifted(_: None) -> Outcome[None]:
        return called(bpy.ops.object.vertex_group_move, {"direction": "UP" if index < before else "DOWN"}, override=Some(bpy.context.temp_override(object=item, active_object=item))).map(
            lambda _: None
        )

    with ExitStack() as scope:
        return (
            option
            .of_optional(groups.active)
            .to_result_with(lambda: Fault.of(Reason.ABSENT, groups, member="active"))
            .bind(lambda active: written(groups, ("active_index",), before).map(lambda _: scope.callback(setattr, groups, "active", active)))
            .bind(lambda _: reduce(lambda held, step: held.bind(step), repeat(shifted, abs(index - before)), Ok(None)))
        )


def shader_effect_moved(item: bpy.types.Object, name: str, index: int) -> Outcome[None]:
    """Moves a shader effect through the stock operator, preserving effect data."""
    return called(bpy.ops.object.shaderfx_move_to_index, {"shaderfx": name, "index": index}, override=Some(bpy.context.temp_override(object=item, active_object=item))).map(lambda _: None)


def modifier_moved(stack: bpy.types.ObjectModifiers, name: str, index: int) -> Outcome[None]:
    """Moves a modifier within its live pinned segment, reporting the boundary Blender refuses without an error."""
    before = stack.find(name)
    modifier = stack[before]
    pinned = modifier.use_pin_to_last
    blocked = tuple(held for held in stack[min(before, index) : max(before, index) + 1] if held.use_pin_to_last != pinned)
    return (
        Error(Fault.of(Reason.OUTSIDE, modifier, blocked, member="its pinned modifier segment"))
        if blocked
        else catch(stack.move, exception=RuntimeError)(before, index).map_error(partial(Fault.of, HostReason.REFUSED, stack))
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
    rejected = partial(Fault.of, HostReason.REFUSED, stack)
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

    return paired(kinds, move.map(reordered) if moves else Ok(planned)).map(snd)


# --- [GEOMETRY]


def shaped(mesh: bpy.types.Mesh, vertices: NDArray[numpy.float32], faces: NDArray[numpy.int64]) -> Outcome[None]:
    """Writes mesh vertices and faces when they differ from live geometry."""
    live, loops, starts = numpy.empty(len(mesh.vertices) * 3, numpy.float32), numpy.empty(len(mesh.loops), numpy.int32), numpy.empty(len(mesh.polygons), numpy.int32)
    mesh.vertices.foreach_get("co", live)
    mesh.loops.foreach_get("vertex_index", loops)
    mesh.polygons.foreach_get("loop_start", starts)
    offsets = numpy.arange(len(faces), dtype=numpy.int32) * faces.shape[1]
    current = numpy.array_equal(live.view(numpy.uint32), vertices.ravel().view(numpy.uint32)) and numpy.array_equal(loops, faces.ravel()) and numpy.array_equal(starts, offsets)

    @catch(exception=RuntimeError)
    def filled() -> None:
        mesh.clear_geometry()
        mesh.vertices.add(len(vertices))
        mesh.loops.add(faces.size)
        mesh.polygons.add(len(faces))
        mesh.vertices.foreach_set("co", vertices.ravel())
        mesh.polygons.foreach_set("loop_start", offsets)
        mesh.loops.foreach_set("vertex_index", faces.ravel().astype(numpy.int32))
        mesh.update(calc_edges=True)
        mesh.shade_flat()

    return Ok(None) if current else filled().map_error(partial(Fault.of, HostReason.REFUSED, mesh))


# --- [SCOPES]


def targets(scope: Scope, context: bpy.types.Context) -> Outcome[tuple[tuple[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], ...]]:
    """Returns scope objects once with their view layers."""

    def reaching(layers: tuple[bpy.types.ViewLayer, ...]) -> tuple[tuple[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], ...]:
        held: defaultdict[bpy.types.Object, list[bpy.types.ViewLayer]] = defaultdict(list)
        seq.iter(lambda row: held[row[0]].append(row[1]))((item, layer) for layer in layers for item in layer.objects)
        return tuple((item, tuple(owners)) for item, owners in held.items())

    match scope:
        case Scenes(names=names) | ViewLayers(scenes=names):
            return ViewLayers(scenes=names).owners(context).map(reaching)
        case Selection() | Objects():
            return combined(lambda owners, view_layer: tuple((item, (view_layer,)) for item in owners), scope.owners(context), rooted(bpy.types.ViewLayer, context))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["VERTEX", "ObjectState", "StackEntry", "active_object", "bound_corners", "descendants", "frame_delta", "owned_object", "shaped", "spawned", "targets"]
