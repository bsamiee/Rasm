"""Object state, stacks, owned objects, mesh geometry, bounds, and scoped writes."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import partial, reduce
from itertools import chain, repeat, starmap
from typing import Annotated, Final

import bpy
from expression import Error, NOTHING, Ok, Option, option, snd, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import accumulated, combined, Fault, Outcome, paired, Reason, typed

from ..commands.operators import Answer, answered, Call, called, Operator
from ..data._ids.ownership import kept_block, Ownership, retained
from ..data._ids.store import Handle
from ..data._lifecycle.identity import Identity
from ..data._lifecycle.reports import Refusal
from ..data._rna.conditions import chosen, Objects, Scenes, Scope, scope_choice, SCOPE_COLLECTION, Selection, ViewLayers
from ..data._rna.descriptors import Descriptor, written
from ..data._rna.paths import rna_definition, rooted
from ..data._rna.properties import redeclared
from ..data._rna.snapshots import Applied, Snapshot
from ._collections import relinked

# --- [TYPES] ----------------------------------------------------------------------------

type _Entries = Mapping[str, Option[Snapshot] | StackEntry]
type _Stack = bpy.types.VertexGroups | bpy.types.ObjectModifiers | bpy.types.ObjectConstraints | bpy.types.ObjectShaderFx
type _Mover = Callable[[str, int], Outcome[None]]
type _Step = Callable[[], Outcome[None]]

# --- [CONSTANTS] ------------------------------------------------------------------------

VERTEX: Final = Descriptor.of(bpy.types.MeshVertex, ("co",), bpy.types.FloatProperty).prop

# --- [MODELS] ---------------------------------------------------------------------------


class StackEntry(msgspec.Struct, frozen=True, kw_only=True):
    """Desired modifier, constraint, or shader effect."""

    kind: str
    values: Option[Snapshot] = NOTHING


class ObjectState(msgspec.Struct, frozen=True, kw_only=True):
    """Desired object state, each field unchanged when `Nothing`."""

    data: Option[Handle[bpy.types.ID]] = NOTHING
    parent: Option[Handle[bpy.types.Object]] = NOTHING
    material_slots: Option[tuple[Snapshot, ...]] = NOTHING
    values: Option[Snapshot] = NOTHING
    placement: Option[Matrix] = NOTHING
    hidden: Option[bool] = NOTHING
    selected: Option[bool] = NOTHING
    vertex_groups: Option[Mapping[str, Option[Snapshot]]] = NOTHING
    modifiers: Option[Mapping[str, StackEntry]] = NOTHING
    constraints: Option[Mapping[str, StackEntry]] = NOTHING
    shader_effects: Option[Mapping[str, StackEntry]] = NOTHING

    def stacks(self, item: bpy.types.Object) -> tuple[tuple[_Stack, Outcome[_Mover], Option[_Entries]], ...]:
        """Returns object stacks with their reorder call and desired entries."""
        return (
            (
                item.vertex_groups,
                Ok(partial(_vertex_group_moved, item)).filter_with(
                    lambda _: not (isinstance(item.data, bpy.types.Lattice) and item.mode == "EDIT"),
                    lambda _: Fault.of(Reason.OUTSIDE, f"{item!r}.mode", item.mode, member="Object Mode for lattice vertex-group reordering"),
                ),
                self.vertex_groups,
            ),
            (item.modifiers, Ok(partial(_modifier_moved, item.modifiers)), self.modifiers),
            (
                item.constraints,
                Ok(lambda name, index: catch(item.constraints.move, exception=RuntimeError)(item.constraints.find(name), index).map_error(partial(Fault.of, Refusal.REFUSED, item.constraints))),
                self.constraints,
            ),
            (item.shader_effects, Ok(partial(_shader_effect_moved, item)), self.shader_effects),
        )


class LevelEdit(bpy.types.PropertyGroup):
    """Viewport and render subdivision levels within Subsurf bounds and the objects they write."""

    levels: Annotated[int, redeclared(Descriptor.of(bpy.types.SubsurfModifier, ("levels",), bpy.types.IntProperty).prop)]
    render_levels: Annotated[int, redeclared(Descriptor.of(bpy.types.SubsurfModifier, ("render_levels",), bpy.types.IntProperty).prop)]
    scope: Annotated[str, scope_choice(Selection)]
    collection: Annotated[str, SCOPE_COLLECTION]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [READS]


def active_object(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Object]:
    """Returns active object of view layer, `absent` when none is active."""
    objects = view_layer.objects
    return option.of_optional(objects.active).to_result_with(lambda: Fault.of(Reason.ABSENT, objects, member="active"))


def descendants(item: bpy.types.Object, view_layer: bpy.types.ViewLayer) -> tuple[bpy.types.Object, ...]:
    """Returns descendants of object the view layer holds, at any depth."""
    held = frozenset(view_layer.objects)
    return tuple(child for child in item.children_recursive if child in held)


def bound_corners(items: Iterable[bpy.types.Object], depsgraph: bpy.types.Depsgraph) -> NDArray[numpy.float64]:
    """Returns native evaluated bounding-box corners in world space, shaped (corners, 3), including zero corners at an object's origin."""
    evaluated = tuple(item.evaluated_get(depsgraph) for item in items)
    boxes = numpy.asarray([held.bound_box for held in evaluated], dtype=numpy.float64).reshape(-1, 8, 3)
    matrices = numpy.asarray([held.matrix_world for held in evaluated], dtype=numpy.float64).reshape(-1, 4, 4)
    return (boxes @ matrices[:, :3, :3].transpose(0, 2, 1) + matrices[:, None, :3, 3]).reshape(-1, 3)


# --- [CREATION]


def spawned(name: str, data: Option[bpy.types.ID], collection: bpy.types.Collection) -> Outcome[bpy.types.Object]:
    """Creates object linked into collection, removing it on fault."""
    return kept_block(
        catch(bpy.data.objects.new, exception=RuntimeError)(name, data.to_optional()).map_error(partial(Fault.of, Refusal.REFUSED, name)),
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
    """Reuses or builds the owned object of a row, a built object holding new data owned under the data row.

    Args:
        rows: Object row, then the row owning its data.
        name: Name of a built object and its data.
        created: Host call creating the data of a built object.
        collection: Collection a built object links into.
        identity: Identity marking object and data.
        of: Data-block both serve.
        slot: Slot telling apart the objects one source keeps.
        scope: Stack removing the built object and data on unwind.
        seeded: Fill of newly created data alone.

    Returns:
        Object with its data, or refusal, ownership, and data type faults.
    """
    held, owner = rows

    with ExitStack() as rollback:

        def built() -> Outcome[bpy.types.Object]:
            return (
                catch(created, exception=RuntimeError)()
                .map_error(partial(Fault.of, Refusal.REFUSED, name))
                .bind(lambda block: owner.owned(identity, block, of=of, filled=seeded, scope=Some(rollback)))
                .bind(lambda block: spawned(name, Some(block), collection))
            )

        return retained(
            held.made(identity, built, of=of, slot=slot, scope=Some(rollback)).bind(lambda item: typed(owner.kind, f"{item!r}.data", item.data).map(lambda block: (item, block))), rollback, scope
        )


# --- [CHANGES]


def _vertex_group_moved(item: bpy.types.Object, name: str, index: int) -> Outcome[None]:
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


def _shader_effect_moved(item: bpy.types.Object, name: str, index: int) -> Outcome[None]:
    """Moves a shader effect through the stock operator, preserving effect data."""
    return called(bpy.ops.object.shaderfx_move_to_index, {"shaderfx": name, "index": index}, override=Some(bpy.context.temp_override(object=item, active_object=item))).map(lambda _: None)


def _modifier_moved(stack: bpy.types.ObjectModifiers, name: str, index: int) -> Outcome[None]:
    """Moves a modifier within its live pinned segment, reporting the boundary Blender refuses without an error."""
    before = stack.find(name)
    modifier = stack[before]
    pinned = modifier.use_pin_to_last
    blocked = tuple(held for held in stack[min(before, index) : max(before, index) + 1] if held.use_pin_to_last != pinned)
    return (
        Error(Fault.of(Reason.OUTSIDE, modifier, blocked, member="its pinned modifier segment"))
        if blocked
        else catch(stack.move, exception=RuntimeError)(before, index).map_error(partial(Fault.of, Refusal.REFUSED, stack))
    )


def reconciler(state: ObjectState) -> Outcome[Callable[[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], Outcome[Applied]]]:
    """Resolves state handles once, returning per-object reconcile writing placement in parent frame."""
    framed = state.placement.map(
        lambda matrix: Snapshot.of(
            bpy.types.Object, {("matrix_parent_inverse",): tuple(numpy.eye(4).ravel().tolist()), ("matrix_basis",): tuple(numpy.asarray(matrix, numpy.float64).T.ravel().tolist())}
        )
    )

    def live[T: bpy.types.ID](handle: Option[Handle[T]]) -> Outcome[Option[T]]:
        return handle.map(lambda held: held.resolve().map(Some)).default_value(Ok(NOTHING))

    def each(found: tuple[Option[bpy.types.ID], Option[bpy.types.Object]], item: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...]) -> Outcome[Applied]:
        def applied(_: None) -> Outcome[Applied]:
            pairs = chain(
                ((item, values) for values in (*state.values.to_list(), *framed.to_list())),
                (pair for slots in state.material_slots.to_list() for pair in zip(item.material_slots, slots)),
                (
                    (stack[name], values)
                    for stack, _, wanted in state.stacks(item)
                    for entries in wanted.to_list()
                    for name, entry in entries.items()
                    for values in (entry.values if isinstance(entry, StackEntry) else entry).to_list()
                ),
            )
            return accumulated(report.outcome.map(lambda _: report) for owner, values in pairs for report in (values.apply(owner),)).map(Applied.join)

        data, parent = found
        pointed = tuple((path, block) for path, held in ((("data",), data), (("parent",), parent)) for block in held.to_list())

        def restacked(stack: _Stack, move: Outcome[_Mover], entries: _Entries) -> Outcome[tuple[_Step, ...]]:
            new = rna_definition(stack).functions["new"]
            choices = {
                parameter.identifier: tuple(choice.identifier for choice in parameter.enum_items)
                for parameter in new.parameters
                if not parameter.is_output and isinstance(parameter, bpy.types.EnumProperty)
            }
            named = "name" in new.parameters
            rows = tuple((name, {"type": entry.kind} if isinstance(entry, StackEntry) else {}) for name, entry in entries.items())
            parameters = dict(rows)
            leaving = tuple(entry.name for entry in stack if parameters.get(entry.name) != {key: getattr(entry, key) for key in choices})
            kept = tuple(entry.name for entry in stack if entry.name not in leaving)
            adding = tuple(key for key, _ in rows if key not in kept)
            rank = {key: position for position, key in enumerate((*kept, *adding))}
            moves = tuple((key, index) for index, (key, _) in enumerate(rows) if (adding and stack == item.modifiers) or rank[key] != min(rank[later] for later, _ in rows[index:]))
            rejected = partial(Fault.of, Refusal.REFUSED, stack)

            def removed(key: str) -> Outcome[None]:
                return catch(stack.remove, exception=RuntimeError)(stack[key]).map_error(rejected)  # ty: ignore[invalid-argument-type]

            def added(key: str) -> Outcome[None]:
                return (
                    catch(stack.new, exception=RuntimeError)(**({"name": key} if named else {}), **parameters[key])  # ty: ignore[invalid-argument-type]
                    .map_error(rejected)
                    .bind(lambda made: option.of_optional(try_downcast(bpy.types.bpy_struct, made)).to_result_with(lambda: Fault.of(Reason.ABSENT, stack, member=key)))
                    .bind(lambda made: Ok(None) if named else written(made, ("name",), key).map(lambda _: None))
                )

            planned = (*(partial(removed, key) for key in leaving), *(partial(added, key) for key in adding))
            return paired(
                accumulated(
                    Ok(value).filter_with(choices[key].__contains__, partial(Fault.of, Reason.OUTSIDE, stack, member=", ".join(choices[key]))) for _, held in rows for key, value in held.items()
                ),
                move.map(lambda mover: (*planned, *starmap(partial, ((mover, *indices) for indices in moves)))) if moves else Ok(planned),
            ).map(snd)

        refused = partial(Fault.of, Refusal.REFUSED, item)
        unchanged: Outcome[tuple[_Step, ...]] = Ok(())

        def resized(slots: tuple[Snapshot, ...]) -> Outcome[tuple[_Step, ...]]:
            def sized(materials: bpy.types.IDMaterials) -> None:
                delta = len(slots) - len(materials)
                change = partial(materials.append, None) if delta > 0 else materials.pop

                def resize_slot(_: int) -> None:
                    change()

                seq.iter(resize_slot)(range(abs(delta)))

            return (
                data
                .or_else(option.of_optional(item.data))
                .to_result_with(lambda: Fault.of(Reason.ABSENT, item, member="data.materials"))
                .bind(lambda block: Descriptor.resolve(block, ("materials",), bpy.types.CollectionProperty).map(lambda member: getattr(block, member.prop.identifier)))
                .map(lambda materials: (lambda: catch(sized, exception=RuntimeError)(materials).map_error(refused),) if len(materials) != len(slots) else ())
            )

        def layered(layer: bpy.types.ViewLayer) -> tuple[_Step, ...]:
            def wrote(write: Callable[[bool], None], /, *, value: bool) -> Outcome[None]:
                return catch(write, exception=RuntimeError)(value).map_error(refused)

            writes = (
                (partial(item.hide_set, view_layer=layer), state.hidden.filter(lambda hide: item.hide_get(view_layer=layer) != hide)),
                (partial(item.select_set, view_layer=layer), state.selected.filter(lambda select: item.select_get(view_layer=layer) != select)),
            )
            return tuple(partial(wrote, write, value=value) for write, wanted in writes for value in wanted.to_list())

        plan = accumulated((
            *data.map(
                lambda block: unchanged.filter_with(
                    lambda _: item.data == block or item.mode != "EDIT", lambda _: Fault.of(Reason.OUTSIDE, f"{item!r}.mode", item.mode, member="a mode other than Edit Mode, where data writes drop")
                )
            ).to_list(),
            *state.material_slots.map(resized).to_list(),
            *parent.map(
                lambda block: unchanged.filter_with(
                    lambda _: item.parent == block or not (block == item or block in item.children_recursive),
                    lambda _: Fault.of(Reason.OUTSIDE, f"{item!r}.parent", block.name, member="objects outside its own hierarchy"),
                )
            ).to_list(),
            Ok(tuple(chain.from_iterable(map(layered, layers)))),
            *(restacked(stack, move, entries) for stack, move, wanted in state.stacks(item) for entries in wanted.to_list()),
        )).map(lambda parts: tuple(chain.from_iterable(parts)))
        return (
            plan
            .bind(lambda planned: accumulated(written(item, path, block) for path, block in pointed).map(lambda _: planned))
            .bind(lambda planned: reduce(lambda done, step: done.bind(lambda _: step()), planned, Ok(None)))
            .bind(applied)
        )

    return paired(live(state.data), live(state.parent)).map(lambda found: partial(each, found))


def reconciled(state: ObjectState, item: bpy.types.Object, layers: tuple[bpy.types.ViewLayer, ...]) -> Outcome[Applied]:
    """Reconciles object to state, returning its value writes."""
    return reconciler(state).bind(lambda each: each(item, layers))


# --- [GEOMETRY]


def shaped(mesh: bpy.types.Mesh, vertices: NDArray[numpy.float32], faces: NDArray[numpy.int64]) -> Outcome[None]:
    """Writes mesh vertices and faces when they differ from live geometry.

    Args:
        mesh: Mesh to write.
        vertices: Vertex positions as float32, one row per vertex.
        faces: Corner vertex indices, one row per face of equal corner count.

    Returns:
        `Ok` once geometry matches, or `refused` fault.
    """
    live, loops, starts = numpy.empty(len(mesh.vertices) * 3, numpy.float32), numpy.empty(len(mesh.loops), numpy.int32), numpy.empty(len(mesh.polygons), numpy.int32)
    mesh.vertices.foreach_get("co", live)
    mesh.loops.foreach_get("vertex_index", loops)
    mesh.polygons.foreach_get("loop_start", starts)
    current = (
        numpy.array_equal(live.view(numpy.uint32), vertices.ravel().view(numpy.uint32))
        and numpy.array_equal(loops, faces.ravel())
        and numpy.array_equal(starts, numpy.arange(0, faces.size, faces.shape[1]))
    )

    @catch(exception=RuntimeError)
    def filled() -> None:
        mesh.clear_geometry()
        mesh.vertices.add(len(vertices))
        mesh.loops.add(faces.size)
        mesh.polygons.add(len(faces))
        mesh.vertices.foreach_set("co", vertices.ravel())
        mesh.polygons.foreach_set("loop_start", numpy.arange(0, faces.size, faces.shape[1], dtype=numpy.int32))
        mesh.polygons.foreach_set("vertices", faces.ravel().astype(numpy.int32))
        mesh.update(calc_edges=True)
        mesh.shade_flat()

    return Ok(None) if current else filled().map_error(partial(Fault.of, Refusal.REFUSED, mesh))


# --- [SCOPES]


def targets(scope: Scope, context: bpy.types.Context) -> Outcome[tuple[tuple[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], ...]]:
    """Returns scope objects once with their view layers."""

    def reaching(layers: tuple[bpy.types.ViewLayer, ...]) -> tuple[tuple[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], ...]:
        held = tuple((layer, frozenset(layer.objects)) for layer in layers)
        return tuple((item, tuple(layer for layer, members in held if item in members)) for item in dict.fromkeys(item for layer in layers for item in layer.objects))

    match scope:
        case Scenes(names=names) | ViewLayers(scenes=names):
            return ViewLayers(scenes=names).owners(context).map(reaching)
        case Selection() | Objects():
            return combined(lambda owners, view_layer: tuple((item, (view_layer,)) for item in owners), scope.owners(context), rooted(bpy.types.ViewLayer, context))


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(LevelEdit, options=frozenset({"PRESET", "UNDO"}))
def subdivision_levels(call: Call[LevelEdit]) -> Outcome[Answer]:
    """Writes subdivision levels to the modifiers in scope."""
    snapshots = {kind: Snapshot.of(kind, {("levels",): call.properties.levels, ("render_levels",): call.properties.render_levels}) for kind in (bpy.types.SubsurfModifier, bpy.types.MultiresModifier)}
    return (
        chosen(call.properties)
        .bind(lambda scope: targets(scope, call.context))
        .bind(
            lambda reached: answered(
                Applied.join(tuple(snapshot.apply(entry) for item, _ in reached for entry in item.modifiers for kind, snapshot in snapshots.items() if isinstance(entry, kind))),
                "No Subsurf or Multires modifier in scope takes new levels",
            )
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "VERTEX",
    "LevelEdit",
    "ObjectState",
    "StackEntry",
    "active_object",
    "bound_corners",
    "descendants",
    "owned_object",
    "reconciled",
    "reconciler",
    "shaped",
    "spawned",
    "subdivision_levels",
    "targets",
]
