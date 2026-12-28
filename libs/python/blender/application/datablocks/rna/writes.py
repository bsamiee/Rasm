"""Property writes in the order Blender needs them, alone, as a set or as a whole tree, with a report per path."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
import copy
from functools import partial
from itertools import starmap
from types import MappingProxyType
from typing import Final, Protocol, Self, TypeIs

import bpy
from expression import Error, identity, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna, RnaPath, Step
from rasm.datablocks.rna.structs import BpyStruct, defined, is_collection, path_from_id, rna_definition, RnaOwner, struct_at, target_type
from rasm.datablocks.rna.values import Value
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.transactions import unwrap
from rasm.records.traversal import grouped
from rasm.records.trees import Node, Tree

# --- [VALUES] ---------------------------------------------------------------------------

LEADING: Final[Mapping[bpy.types.Property, int]] = MappingProxyType({
    struct.bl_rna.properties[name]: rank
    for rank, (struct, name) in enumerate((
        (bpy.types.RenderSettings, "engine"),
        (bpy.types.ImageFormatSettings, "media_type"),
        (bpy.types.ImageFormatSettings, "file_format"),
        (bpy.types.ImageFormatSettings, "color_management"),
        (bpy.types.ColorManagedInputColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedSequencerColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedDisplaySettings, "display_device"),
        (bpy.types.ColorManagedViewSettings, "view_transform"),
        (bpy.types.UnitSettings, "system"),
        (bpy.types.DriverTarget, "id_type"),
    ))
})
MAX_DEPTH: Final = 64

# --- [TYPES] ----------------------------------------------------------------------------


class Elements(Protocol):
    """Struct collection the host grows and shrinks through its own calls."""

    def __len__(self) -> int: ...

    def __getitem__(self, index: int, /) -> object: ...

    def __iter__(self) -> Iterator[object]: ...

    def add(self, *values: object) -> object: ...

    def new(self, *values: object) -> object: ...

    def remove(self, item: object, /) -> object: ...


class WriteReport(msgspec.Struct, frozen=True, kw_only=True):
    """Snapshot write outcome per path."""

    written: tuple[RnaPath, ...] = ()
    unchanged: tuple[RnaPath, ...] = ()
    skipped: tuple[RnaPath, ...] = ()
    outcome: Outcome[None] = Ok(None)

    @classmethod
    def join(cls, outcomes: Iterable[Self]) -> Self:
        """Concatenates each path category in operation order."""
        held = tuple(outcomes)
        return cls(
            written=tuple(path for outcome in held for path in outcome.written),
            unchanged=tuple(path for outcome in held for path in outcome.unchanged),
            skipped=tuple(path for outcome in held for path in outcome.skipped),
            outcome=accumulated(outcome.outcome for outcome in held).map(lambda _: None),
        )

    @classmethod
    def refused(cls, faults: Faults) -> Self:
        """Returns outcome failing with faults."""
        return cls(outcome=Error(faults))

    @classmethod
    def reported(cls, path: RnaPath, answer: Outcome[Option[Value | BpyStruct]]) -> Self:
        """Classifies one member write as written, unchanged, or refused, each fault naming the member by its full path."""
        return answer.map(lambda prior: cls(written=(path,)) if prior.is_some() else cls(unchanged=(path,))).default_with(lambda faults: cls.refused(at_path(path, faults)))

    def required(self, subject: object) -> Outcome[None]:
        """Returns the outcome with a fault for every path the subject lacks."""
        return accumulated((self.outcome, *(Error(Fault.of(Reason.ABSENT, subject, member=rna(path))) for path in self.skipped))).map(lambda _: None)

    def then(self, step: Callable[[], Self]) -> Self:
        """Joins the outcome of a step that runs once this one holds."""
        return type(self).join((self, step())) if self.outcome.is_ok() else self


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PROPERTIES]


def differing[K: RnaPath | Descriptor](root: RnaOwner, members: Mapping[K, Value]) -> dict[K, Value]:
    """Find members whose owners are absent or whose native values differ from the requested ones."""
    return {
        key: value
        for key, value in members.items()
        if not any(
            descriptor.equal(descriptor.read(owner), value)
            for owner, descriptor in (((holder, key) for holder in struct_at(root, key.owner).to_list()) if isinstance(key, Descriptor) else Descriptor.located(root, key).to_option().to_list())
        )
    }


def written(struct: RnaOwner, path: RnaPath, value: Value | bytes | BpyStruct) -> Outcome[Option[Value | BpyStruct]]:
    """Writes member at path through `Descriptor.write`."""
    return Descriptor.located(struct, path).bind(lambda found: found[1].write(found[0], value))


def sequenced[W](writes: Iterable[tuple[RnaPath, RnaOwner, Descriptor, W]]) -> tuple[tuple[RnaPath, RnaOwner, Descriptor, W], ...]:
    """Apply controlling properties first, then order dependents by owner path, declaration and array index."""

    def order(write: tuple[RnaPath, RnaOwner, Descriptor, W]) -> tuple[int, tuple[tuple[int, Step], ...], int, tuple[int, ...]]:
        path, owner, descriptor, _ = write
        steps = tuple((0 if isinstance(step, str) else 1 if isinstance(step, int) else 2, step) for step in path)
        return LEADING.get(descriptor.prop, len(LEADING)), steps, rna_definition(owner).properties.find(descriptor.prop.identifier), descriptor.coordinates

    return tuple(sorted(writes, key=order))


def assigned(root: BpyStruct, members: Mapping[RnaPath, Value | BpyStruct]) -> Outcome[None]:
    """Applies RNA members in host order and reports missing paths alongside refused writes."""

    def flat() -> WriteReport:
        report = written_members(root, (), tuple(members.items()), lambda holder, _, descriptor, value: WriteReport.reported(descriptor.path, descriptor.write(holder, value)))
        match report.outcome, report.skipped:
            case Ok(), ():
                updated_curve(root)
            case _:
                pass
        return report

    if not members:
        return Ok(None)
    try:
        written = flat() if all(len(path) == 1 and isinstance(path[0], str) for path in members) else applied_tree(root, owned_tree(members), identity)
        return written.required(root)
    except ReferenceError as error:
        return Error(Fault.of(BlenderReason.REFUSED, root, error))


def edited(scope: ExitStack, owner: BpyStruct, members: Mapping[str, Value | BpyStruct], /, *coupled: str) -> Outcome[None]:
    """Restores requested and coupled properties when the edit scope closes."""
    prior = values_of(owner, (*members, *coupled))
    scope.callback(lambda: unwrap(assigned(owner, prior)))
    return assigned(owner, {(name,): value for name, value in members.items()})


def values_of(owner: BpyStruct, names: Iterable[str], /) -> dict[RnaPath, Value | BpyStruct]:
    """Reads the requested properties present on the current RNA type."""
    properties = rna_definition(owner).properties
    return {(name,): getattr(owner, name) for name in names if name in properties}


# --- [TREES]


def owned_tree[P: RnaPath, W](values: Mapping[P, W], /) -> Tree[W, RnaPath, RnaPath]:
    """Places each member value under the owner path its last identifier names, shallow owners first."""
    lasts = (max((index for index, step in enumerate(path) if isinstance(step, str)), default=0) for path in values)
    rows = grouped((path[:last], (path[last:], value)) for (path, value), last in zip(values.items(), lasts, strict=True))
    owners = tuple(sorted(rows, key=len))
    return Tree(roots=owners, rows=tuple((owner, Node[W, RnaPath, RnaPath](rows=rows[owner])) for owner in owners))


def applied_tree[W](owner: RnaOwner, tree: Tree[W, RnaPath, RnaPath], projected: Callable[[W], Value | BpyStruct | Tree[W, RnaPath, RnaPath]]) -> WriteReport:
    """Apply an RNA tree in host dependency order."""

    def application(target_owner: RnaOwner, target_tree: Tree[W, RnaPath, RnaPath], depth: int) -> WriteReport:
        if depth >= MAX_DEPTH:
            return WriteReport()
        owners = target_tree.nodes
        completed: set[tuple[RnaPath, RnaPath]] = set()

        def current(struct: RnaOwner) -> RnaOwner:
            match struct:
                case bpy.types.bpy_struct(id_data=bpy.types.ID() as block):
                    return path_from_id(struct).bind(lambda path: struct_at(block, path)).default_value(struct)
                case _:
                    return struct

        def member(struct: RnaOwner, key: RnaPath, descriptor: Descriptor, value: W) -> WriteReport:
            desired = projected(value)
            holder = current(struct)
            return application(holder, desired, depth + 1) if is_compound(desired) else WriteReport.reported((*key, *descriptor.path), descriptor.write(holder, desired))

        def resized(struct: RnaOwner, path: RnaPath, prop: bpy.types.CollectionProperty, kind: type[BpyStruct], children: tuple[RnaPath, ...], /) -> WriteReport:
            items: Elements = getattr(struct, prop.identifier)
            subject = f"{struct!r}.{prop.identifier}"

            def value(at: RnaPath, name: str, default: object = None) -> object:
                match owners[at].values:
                    case held if (name,) in held:
                        return projected(held[name,])
                    case _:
                        return default

            @catch(exception=RuntimeError)
            def resize(add: Callable[[RnaPath], object], remove_last: Callable[[], object]) -> WriteReport:
                size = len(items)
                for at in children[size:]:
                    add(at)
                for _ in range(size - len(children)):
                    items.remove(remove_last())
                return WriteReport(written=(path,) if size != len(children) else ())

            match kind:
                case bpy.types.CurveMapPoint | bpy.types.CurveProfilePoint:
                    create = items.new if kind is bpy.types.CurveMapPoint else items.add
                    result = resize(lambda at: create(*numpy.asarray(value(at, "location"), dtype=numpy.float64)), lambda: items[-1])
                case bpy.types.ColorRampElement | bpy.types.FreestyleLineSet:
                    parameter = next(param for param in rna_definition(items).functions["new"].parameters if not param.is_output)

                    def create_element(at: RnaPath) -> object:
                        match parameter, at[-1]:
                            case bpy.types.StringProperty(), (str(key),):
                                return items.new(key)
                            case bpy.types.StringProperty(default=default), _:
                                return items.new(str(value(at, parameter.identifier, default)))
                            case bpy.types.FloatProperty(default=default), _:
                                return items.new(value(at, parameter.identifier, default))
                            case _:
                                raise TypeError(parameter)

                    result = resize(create_element, lambda: items[-1])
                case _ if prop.is_runtime and issubclass(kind, bpy.types.PropertyGroup):
                    result = resize(lambda _: items.add(), lambda: len(items) - 1)
                case _:
                    present = sum(item is not None for item in items)
                    return WriteReport() if present == len(children) else WriteReport.refused(Fault.of(Reason.OUTSIDE, subject, len(children), member=present))
            return result.map_error(partial(Fault.of, BlenderReason.REFUSED, subject)).default_with(WriteReport.refused)

        def wrote(struct: RnaOwner, key: RnaPath, node_depth: int) -> WriteReport:
            report = written_members(struct, key, tuple((name, value) for name, value in owners[key].values.items() if (key, name) not in completed), member, node_depth)
            refined = current(struct)
            result = report.then(
                lambda: WriteReport.join(
                    resized(refined, path, prop, kind, owners[path].children)
                    for held in defined(refined).to_list()
                    for prop in held.properties
                    if isinstance(prop, bpy.types.CollectionProperty) and (kind := target_type(prop)) is not None and not issubclass(kind, bpy.types.ID)
                    for path in ((*key, prop.identifier),)
                    if path in owners
                )
            )
            child_outcomes = tuple(located(child, node_depth + 1) for child in (owners[key].children if result.outcome.is_ok() and node_depth < MAX_DEPTH else ()))
            updated_curve(refined)
            return WriteReport.join((result, *child_outcomes))

        def located(key: RnaPath, node_depth: int) -> WriteReport:
            match struct_at(target_owner, key):
                case Some(struct):
                    return wrote(struct, key, node_depth)
                case _:
                    return WriteReport(skipped=(key,))

        def phases() -> Iterator[WriteReport]:
            leading = frozenset((prop.identifier,) for prop in LEADING)
            rows = grouped((name, (key, value)) for key, held in owners.items() for name, value in held.rows if name in leading)
            for prop in LEADING:
                name: RnaPath = (prop.identifier,)
                leads = tuple(
                    (struct, key, Descriptor(root=type(struct), prop=prop), value)
                    for key, value in rows.get(name, ())
                    for struct in struct_at(target_owner, key, bpy.types.bpy_struct).to_list()
                    if try_downcast(bpy.types.Property, rna_definition(struct).properties.get(prop.identifier)) == prop
                )
                completed.update((key, name) for _, key, _, _ in leads)
                report = WriteReport.join(starmap(member, leads))
                yield report
                if report.outcome.is_error():
                    return
            yield from (located(key, depth) for key in target_tree.roots)

        try:
            return WriteReport.join(phases())
        except ReferenceError as error:
            return WriteReport.refused(Fault.of(BlenderReason.REFUSED, target_owner, error))

    return application(owner, tree, 0)


def is_compound[W](value: Value | BpyStruct | Tree[W, RnaPath, RnaPath], /) -> TypeIs[Tree[W, RnaPath, RnaPath]]:
    """Distinguishes a captured subtree from the scalar or struct held at a leaf."""
    return isinstance(value, Tree)


def written_members[W](struct: RnaOwner, key: RnaPath, rows: tuple[tuple[RnaPath, W], ...], apply: Callable[[RnaOwner, RnaPath, Descriptor, W], WriteReport], depth: int = 0, /) -> WriteReport:
    """Apply members in RNA dependency order and report any unresolved paths, numbers a second time where a later write moved the limits that clamped them."""
    schema = defined(struct).to_optional()

    def locate(path: RnaPath) -> Option[tuple[RnaOwner, Descriptor]]:
        match path:
            case (str(name),) if schema is not None:
                return option.of_optional(try_downcast(bpy.types.Property, schema.properties.get(name))).map(lambda prop: (struct, Descriptor(root=type(struct), prop=prop)))
            case _:
                return Descriptor.located(struct, path).to_option()

    resolved = tuple((path, value, locate(path)) for path, value in rows)
    ordered = sequenced((descriptor.owner, holder, descriptor, value) for _, value, found in resolved for holder, descriptor in found.to_list())
    remaining = tuple((path, value) for path, value, found in resolved if found.is_none())
    first = tuple(apply(holder, key, descriptor, value) for _, holder, descriptor, value in ordered)
    second = WriteReport.join(
        apply(holder, key, descriptor, value)
        for (_, holder, descriptor, value), report in zip(ordered, first, strict=True)
        if report.written and isinstance(descriptor.prop, bpy.types.IntProperty | bpy.types.FloatProperty)
    )
    written = WriteReport.join((*first, WriteReport(outcome=second.outcome)))
    match remaining:
        case ():
            return written
        case _ if written.outcome.is_ok() and ordered and depth < MAX_DEPTH:
            return WriteReport.join((written, written_members(struct.type_recast() if not is_collection(struct) else struct, key, remaining, apply, depth + 1)))
        case _:
            return copy.replace(written, skipped=(*written.skipped, *((*key, *path) for path, _ in remaining)))


def updated_curve(holder: RnaOwner, /) -> None:
    """Refresh the lookup table after editing a curve mapping or profile."""
    match holder:
        case bpy.types.CurveMapping() | bpy.types.CurveProfile():
            holder.update()
        case _:
            pass


def at_path(path: RnaPath, faults: Faults, /) -> Faults:
    """Identify the RNA path that produced each fault."""
    subject = rna(path)
    first, *rest = faults
    return (copy.replace(first, subject=subject), *(copy.replace(fault, subject=subject) for fault in rest))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WriteReport", "assigned", "differing", "edited", "sequenced", "values_of", "written"]
