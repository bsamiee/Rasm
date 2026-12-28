"""Applies captured RNA values in native order, reporting writes by path."""

from collections.abc import Callable, Iterable, Iterator, Mapping
import copy
from functools import partial
from itertools import starmap
from typing import Protocol, Self, TypeIs

import bpy
from expression import Error, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy

from rasm.datablocks.errors import HostReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import defined, id_path, is_collection, Native, rna, rna_definition, RnaPath, Struct, struct_at, target_type
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import LEADING, sequenced
from rasm.datablocks.snapshots.capture import MAX_DEPTH
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.traversal import grouped
from rasm.records.trees import Node, Tree

# --- [TYPES] ----------------------------------------------------------------------------


class Elements(Protocol):
    """Struct collection the host grows and shrinks through its own calls."""

    def __len__(self) -> int: ...

    def __getitem__(self, index: int, /) -> object: ...

    def __iter__(self) -> Iterator[object]: ...

    def add(self, *values: object) -> object: ...

    def new(self, *values: object) -> object: ...

    def remove(self, item: object, /) -> object: ...


class Applied(msgspec.Struct, frozen=True, kw_only=True):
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
    def reported(cls, path: RnaPath, answer: Outcome[Option[Value | Struct]]) -> Self:
        """Classifies one member write as written, unchanged, or refused, each fault naming the member by its full path."""
        return answer.map(lambda prior: cls(written=(path,)) if prior.is_some() else cls(unchanged=(path,))).default_with(lambda faults: cls.refused(at_path(path, faults)))

    def required(self, subject: object) -> Outcome[None]:
        """Returns the outcome with a fault for every path the subject lacks."""
        return accumulated((self.outcome, *(Error(Fault.of(Reason.ABSENT, subject, member=rna(path))) for path in self.skipped))).map(lambda _: None)

    def then(self, step: Callable[[], Self]) -> Self:
        """Joins the outcome of a step that runs once this one holds."""
        return type(self).join((self, step())) if self.outcome.is_ok() else self


# --- [OPERATIONS] -----------------------------------------------------------------------


def owned_tree[P: RnaPath, W](values: Mapping[P, W], /) -> Tree[W, RnaPath, RnaPath]:
    """Places each member value under the owner path its last identifier names, shallow owners first."""
    lasts = (max((index for index, step in enumerate(path) if isinstance(step, str)), default=0) for path in values)
    rows = grouped((path[:last], (path[last:], value)) for (path, value), last in zip(values.items(), lasts, strict=True))
    owners = tuple(sorted(rows, key=len))
    return Tree(roots=owners, rows=tuple((owner, Node[W, RnaPath, RnaPath](rows=rows[owner])) for owner in owners))


def applied_tree[W](owner: Native, tree: Tree[W, RnaPath, RnaPath], projected: Callable[[W], Value | Struct | Tree[W, RnaPath, RnaPath]]) -> Applied:
    """Apply an RNA tree in host dependency order."""

    def application(target_owner: Native, target_tree: Tree[W, RnaPath, RnaPath], depth: int) -> Applied:
        if depth >= MAX_DEPTH:
            return Applied()
        owners = target_tree.nodes
        completed: set[tuple[RnaPath, RnaPath]] = set()

        def current(struct: Native) -> Native:
            match struct:
                case bpy.types.bpy_struct(id_data=bpy.types.ID() as block):
                    return id_path(struct).bind(lambda path: struct_at(block, path)).default_value(struct)
                case _:
                    return struct

        def member(struct: Native, key: RnaPath, descriptor: Descriptor, value: W) -> Applied:
            desired = projected(value)
            holder = current(struct)
            return application(holder, desired, depth + 1) if is_compound(desired) else Applied.reported((*key, *descriptor.path), descriptor.write(holder, desired))

        def resized(struct: Native, path: RnaPath, prop: bpy.types.CollectionProperty, kind: type[Struct], children: tuple[RnaPath, ...], /) -> Applied:
            items: Elements = getattr(struct, prop.identifier)
            subject = f"{struct!r}.{prop.identifier}"

            def value(at: RnaPath, name: str, default: object = None) -> object:
                match owners[at].values:
                    case held if (name,) in held:
                        return projected(held[name,])
                    case _:
                        return default

            @catch(exception=RuntimeError)
            def resize(add: Callable[[RnaPath], object], remove_last: Callable[[], object]) -> Applied:
                size = len(items)
                for at in children[size:]:
                    add(at)
                for _ in range(size - len(children)):
                    items.remove(remove_last())
                return Applied(written=(path,) if size != len(children) else ())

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
                    return Applied() if present == len(children) else Applied.refused(Fault.of(Reason.OUTSIDE, subject, len(children), member=present))
            return result.map_error(partial(Fault.of, HostReason.REFUSED, subject)).default_with(Applied.refused)

        def wrote(struct: Native, key: RnaPath, node_depth: int) -> Applied:
            report = written_members(struct, key, tuple((name, value) for name, value in owners[key].values.items() if (key, name) not in completed), member, node_depth)
            refined = current(struct)
            result = report.then(
                lambda: Applied.join(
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
            return Applied.join((result, *child_outcomes))

        def located(key: RnaPath, node_depth: int) -> Applied:
            match struct_at(target_owner, key):
                case Some(struct):
                    return wrote(struct, key, node_depth)
                case _:
                    return Applied(skipped=(key,))

        def phases() -> Iterator[Applied]:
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
                report = Applied.join(starmap(member, leads))
                yield report
                if report.outcome.is_error():
                    return
            yield from (located(key, depth) for key in target_tree.roots)

        try:
            return Applied.join(phases())
        except ReferenceError as error:
            return Applied.refused(Fault.of(HostReason.REFUSED, target_owner, error))

    return application(owner, tree, 0)


def is_compound[W](value: Value | Struct | Tree[W, RnaPath, RnaPath], /) -> TypeIs[Tree[W, RnaPath, RnaPath]]:
    """Distinguishes a captured subtree from the scalar or struct held at a leaf."""
    return isinstance(value, Tree)


def written_members[W](struct: Native, key: RnaPath, rows: tuple[tuple[RnaPath, W], ...], apply: Callable[[Native, RnaPath, Descriptor, W], Applied], depth: int = 0, /) -> Applied:
    """Apply members in RNA dependency order and report any unresolved paths, numbers a second time where a later write moved the limits that clamped them."""
    schema = defined(struct).to_optional()

    def locate(path: RnaPath) -> Option[tuple[Native, Descriptor]]:
        match path:
            case (str(name),) if schema is not None:
                return option.of_optional(try_downcast(bpy.types.Property, schema.properties.get(name))).map(lambda prop: (struct, Descriptor(root=type(struct), prop=prop)))
            case _:
                return Descriptor.located(struct, path).to_option()

    resolved = tuple((path, value, locate(path)) for path, value in rows)
    ordered = sequenced((descriptor.owner, holder, descriptor, value) for _, value, found in resolved for holder, descriptor in found.to_list())
    remaining = tuple((path, value) for path, value, found in resolved if found.is_none())
    first = tuple(apply(holder, key, descriptor, value) for _, holder, descriptor, value in ordered)
    second = Applied.join(
        apply(holder, key, descriptor, value)
        for (_, holder, descriptor, value), report in zip(ordered, first, strict=True)
        if report.written and isinstance(descriptor.prop, bpy.types.IntProperty | bpy.types.FloatProperty)
    )
    written = Applied.join((*first, Applied(outcome=second.outcome)))
    match remaining:
        case ():
            return written
        case _ if written.outcome.is_ok() and ordered and depth < MAX_DEPTH:
            return Applied.join((written, written_members(struct.type_recast() if not is_collection(struct) else struct, key, remaining, apply, depth + 1)))
        case _:
            return copy.replace(written, skipped=(*written.skipped, *((*key, *path) for path, _ in remaining)))


def updated_curve(holder: Native, /) -> None:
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

__all__ = ["Applied", "at_path"]
