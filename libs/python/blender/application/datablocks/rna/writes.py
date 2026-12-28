"""Property writes in the order Blender needs them, from one member to a whole captured tree, with what each held before."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack
import copy
from functools import partial
from itertools import starmap
from types import MappingProxyType
from typing import Final, Protocol, Self

import bpy
from expression import Error, Ok, Option, option, try_downcast
from expression.extra.result import catch
import msgspec
import numpy

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.availability import effective
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.limits import is_limit
from rasm.datablocks.rna.paths import indexed, joined, split, steps
from rasm.datablocks.rna.structs import BpyStruct, defined, is_collection, path_from_id, rna_definition, RnaOwner, struct_at, target_type
from rasm.datablocks.rna.values import Value
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason
from rasm.records.mappings import grouped
from rasm.records.transactions import unwrap
from rasm.records.trees import Node, Tree

# --- [VALUES] ---------------------------------------------------------------------------

GOVERNING: Final[Mapping[bpy.types.Property, int]] = MappingProxyType({
    struct.bl_rna.properties[name]: rank
    for rank, (struct, name) in enumerate((
        (bpy.types.RenderSettings, "engine"),
        (bpy.types.ImageFormatSettings, "media_type"),
        (bpy.types.ImageFormatSettings, "file_format"),
        (bpy.types.ImageFormatSettings, "color_management"),
        (bpy.types.FFmpegSettings, "format"),
        (bpy.types.FFmpegSettings, "codec"),
        (bpy.types.ColorManagedInputColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedSequencerColorspaceSettings, "interop_id"),
        (bpy.types.ColorManagedDisplaySettings, "display_device"),
        (bpy.types.ColorManagedViewSettings, "view_transform"),
        (bpy.types.UnitSettings, "system"),
        (bpy.types.Scene, "frame_start"),
        (bpy.types.Scene, "frame_end"),
        (bpy.types.Scene, "frame_preview_start"),
        (bpy.types.Scene, "frame_preview_end"),
        (bpy.types.DriverTarget, "id_type"),
        (bpy.types.MaterialSlot, "link"),
        (bpy.types.BlenderProject, "ocio_config"),
        (bpy.types.Light, "type"),
        (bpy.types.NodeTreeInterfaceSocket, "socket_type"),
    ))
})
GOVERNING_NAMES: Final = frozenset(prop.identifier for prop in GOVERNING)
RESETS: Final[Mapping[bpy.types.Property, tuple[str, ...]]] = MappingProxyType({
    bpy.types.ImageFormatSettings.bl_rna.properties["media_type"]: ("linear_colorspace_settings", "ffmpeg"),
    bpy.types.ImageFormatSettings.bl_rna.properties["file_format"]: ("linear_colorspace_settings", "ffmpeg"),
    bpy.types.FFmpegSettings.bl_rna.properties["codec"]: ("image_settings",),
    bpy.types.ColorManagedDisplaySettings.bl_rna.properties["display_device"]: ("view_settings",),
})
"""Structs beside or within a setting's own whose members its change resets too."""
MAX_DEPTH: Final = 64

# --- [TYPES] ----------------------------------------------------------------------------

type Held = Value | bytes | BpyStruct | Tree[Held, str, str]
type Beside = tuple[tuple[Callable[[], RnaOwner], Mapping[str, Value | BpyStruct]], ...]


class Elements(Protocol):
    """Struct collection the host grows and shrinks through its own calls."""

    def __len__(self) -> int: ...

    def __getitem__(self, index: int, /) -> object: ...

    def __iter__(self) -> Iterator[object]: ...

    def add(self, *values: object) -> object: ...

    def new(self, *values: object) -> object: ...

    def remove(self, item: object, /) -> object: ...


class WriteReport(msgspec.Struct, frozen=True, kw_only=True):
    """What a write did, by data path."""

    prior: Mapping[str, Value | BpyStruct] = MappingProxyType({})
    unchanged: tuple[str, ...] = ()
    kept: tuple[str, ...] = ()
    skipped: tuple[str, ...] = ()
    outcome: Outcome[None] = Ok(None)

    @property
    def written(self) -> tuple[str, ...]:
        """Paths whose value the write changed, `prior` holding what each was."""
        return tuple(self.prior)

    @classmethod
    def join(cls, reports: Iterable[Self]) -> Self:
        """Concatenates reports in operation order, a path written twice keeping the value it held first."""
        held = tuple(reports)
        rows = tuple(row for report in held for row in report.prior.items())
        return cls(
            prior=MappingProxyType({**dict(rows), **dict(reversed(rows))}),
            unchanged=tuple(path for report in held for path in report.unchanged),
            kept=tuple(path for report in held for path in report.kept),
            skipped=tuple(path for report in held for path in report.skipped),
            outcome=accumulated(report.outcome for report in held).map(lambda _: None),
        )

    @classmethod
    def refused(cls, faults: Faults) -> Self:
        """Returns a report failing with faults."""
        return cls(outcome=Error(faults))

    def beneath(self, owner: str) -> "WriteReport":
        """Returns the report with each path reached from where the owner's path starts."""
        place = partial(joined, owner)
        return WriteReport(
            prior=MappingProxyType({place(path): value for path, value in self.prior.items()}),
            unchanged=tuple(map(place, self.unchanged)),
            kept=tuple(map(place, self.kept)),
            skipped=tuple(map(place, self.skipped)),
            outcome=self.outcome,
        )

    def required(self, subject: object) -> Outcome[None]:
        """Returns the outcome with a fault for every path the subject lacks."""
        return accumulated((self.outcome, *(Error(Fault.of(Reason.ABSENT, subject, member=path)) for path in self.skipped))).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEMBERS]


def write(owner: RnaOwner, values: Mapping[str, Value | bytes | BpyStruct], /, *, scope: ExitStack | None = None) -> Outcome[Mapping[str, Value | BpyStruct]]:
    """Writes members by data path in the order Blender needs and returns what each one it changed held before.

    A missing path is a fault beside those of refused values, and every other member is still written. A scope puts the values back when it closes, together with
    what a setting reset as it changed (`file_format` its color depth, `display_device` the view transform), finding each struct again by its ID and path.

    Returns:
        What each member the write changed held before, by the path it was given.
    """
    try:
        own, beside = ({}, ()) if scope is None else (present(owner, values), held_beside(owner, values))
        match tuple(values.items()):
            case ((path, value),):
                report = written_one(owner, path, value)
            case rows if all(map(str.isidentifier, values)):
                report = written_flat(owner, rows)
            case _:
                report = written_tree(owner, owned_tree(values))
        if scope is not None and report.prior:
            scope.callback(restore, relocated(owner), own, beside)
        return report.required(owner).map(lambda _: report.prior)
    except ReferenceError as error:
        return Error(Fault.of(BlenderReason.REFUSED, owner, error))


def differing[V: Value](owner: RnaOwner, values: Mapping[str, V]) -> dict[str, V]:
    """Returns the members whose live value is another, a missing path among them."""
    return {
        path: value for path, value in values.items() if Descriptor.located(owner, path).map(lambda found, value=value: not found[1].equal(found[1].read(found[0]), value)).default_value(value=True)
    }


def present(owner: RnaOwner, paths: Iterable[str], /) -> Mapping[str, Value | BpyStruct]:
    """Reads the paths the owner holds, an enum on no item left out as no write brings that back."""
    return MappingProxyType({path: value for path in paths for holder, descriptor in Descriptor.located(owner, path).to_option().to_list() for value in descriptor.restorable(holder).to_list()})


def governed(owner: RnaOwner, paths: Iterable[str], /) -> Iterator[tuple[RnaOwner, tuple[str, ...]]]:
    """Yields each struct a setting among the paths resets members of, with those members."""
    structs = dict.fromkeys(
        struct
        for path in paths
        for parts in split(path).to_list()
        if parts[1] in GOVERNING_NAMES
        for holder, descriptor in Descriptor.located(owner, path).to_option().to_list()
        if descriptor.prop in GOVERNING
        for near in ((holder, *(() if is_collection(holder) else holder.rna_ancestors()[-1:])),)
        for struct in (*(found for name in RESETS.get(descriptor.prop, ()) for held in near for found in struct_at(held, name).to_list() if not is_collection(found) and effective(found)), holder)
    )
    return ((struct, tuple(sibling.path for sibling in Descriptor.saved(struct, inactive=True) if sibling.valued())) for struct in structs)


def held_beside(owner: RnaOwner, paths: Iterable[str], /) -> Beside:
    """Reads what the settings among the paths would reset."""
    return tuple((relocated(struct), present(struct, names)) for struct, names in governed(owner, paths))


def restore(found: Callable[[], RnaOwner], own: Mapping[str, Held], beside: Beside, /) -> None:
    """Takes a write back, then what it reset, raising the faults of either."""
    unwrap(accumulated((written_tree(found(), owned_tree(own)).outcome, *(write(find(), values).map(lambda _: None) for find, values in beside))))


def relocated(owner: RnaOwner, /) -> Callable[[], RnaOwner]:
    """Returns a lookup of the owner by its ID and path in the class its type setting gives it, as an edit beside it can move it in memory."""
    block = owner.id_data
    match owner:
        case bpy.types.ID():
            return owner.type_recast
        case _ if not isinstance(block, bpy.types.ID):
            return lambda: owner
        case bpy.types.bpy_prop_collection():
            path = catch(owner.path_from_id, exception=ValueError)().to_option()
        case _:
            path = path_from_id(owner)

    def found(at: str) -> RnaOwner:
        return struct_at(block, at).map(lambda held: held if is_collection(held) else held.type_recast()).default_value(owner)

    return path.map(lambda at: partial(found, at)).default_value(lambda: owner)


# --- [ORDER]


def sequenced[W](writes: Iterable[tuple[str, RnaOwner, Descriptor, W]]) -> tuple[tuple[str, RnaOwner, Descriptor, W], ...]:
    """Orders settings that reset others first, then limits, then the rest by owner path, declaration and array index."""

    def order(row: tuple[str, RnaOwner, Descriptor, W]) -> tuple[int, tuple[tuple[int, object], ...], bool, int, tuple[int, ...]]:
        path, owner, descriptor, _ = row
        typed = tuple((0 if isinstance(step, str) else 1 if isinstance(step, int) else 2, step) for step in steps(path).default_value(()))
        return GOVERNING.get(descriptor.prop, len(GOVERNING)), typed, not is_limit(owner, descriptor.prop), rna_definition(owner).properties.find(descriptor.prop.identifier), descriptor.coordinates

    return tuple(sorted(writes, key=order))


# --- [TREES]


def owned_tree[H](values: Mapping[str, H], /) -> Tree[H, str, str]:
    """Places each value under the owner its path names, shallow owners first, a path naming no property under the root."""
    rows = grouped(split(path).map(lambda parts, value=value: (parts[0], (indexed(parts[1], parts[2]), value))).default_value(("", (path, value))) for path, value in values.items())
    owners = tuple(sorted(rows, key=lambda path: len(steps(path).default_value(()))))
    return Tree(roots=owners, rows=tuple((owner, Node[H, str, str](rows=rows[owner])) for owner in owners))


def written_one(owner: RnaOwner, path: str, value: Value | bytes | BpyStruct, /) -> WriteReport:
    """Writes a lone member, which has no order to keep and nothing beside it to move it."""

    def member(holder: RnaOwner, descriptor: Descriptor) -> WriteReport:
        report = reported(owner, path, descriptor.write(holder, value))
        updated_curve(holder)
        return report

    return Descriptor.located(owner, path).map(lambda found: member(*found)).default_with(lambda _: WriteReport(skipped=(path,)))


def written_flat(owner: RnaOwner, rows: tuple[tuple[str, Held], ...], /) -> WriteReport:
    """Writes properties of one struct, sparing the lookups a tree of owners needs."""
    report = written_members(owner, "", rows, lambda holder, _, descriptor, value: reported(owner, descriptor.path, descriptor.write(holder, value)))
    updated_curve(owner)
    return report


def written_tree(owner: RnaOwner, tree: Tree[Held, str, str] | Tree[Value, str, str], /) -> WriteReport:
    """Writes a tree of values by owner path, settings that reset others first and collections resized before their items.

    A refused value leaves the rest to be written. Items of a collection Blender would not resize are left alone.

    Returns:
        What the write did, by path from the owner.
    """

    def application(target_owner: RnaOwner, target_tree: Tree[Held, str, str] | Tree[Value, str, str], depth: int) -> WriteReport:
        if depth >= MAX_DEPTH:
            return WriteReport()
        nodes = target_tree.nodes
        completed: set[tuple[str, str]] = set()

        def member(struct: RnaOwner, key: str, descriptor: Descriptor, value: Held) -> WriteReport:
            if isinstance(value, Tree):
                return application(struct, value, depth + 1).beneath(key)
            return reported(target_owner, joined(key, descriptor.path), descriptor.write(struct, value))

        def resized(struct: RnaOwner, path: str, prop: bpy.types.CollectionProperty, kind: type[BpyStruct], children: tuple[str, ...], /) -> WriteReport:
            items: Elements = getattr(struct, prop.identifier)
            subject = joined(repr(target_owner), path)

            def value(at: str, name: str, default: object = None) -> object:
                held = nodes[at].values
                return held.get(name, default)

            @catch(exception=RuntimeError)
            def resize(add: Callable[[str], object], remove_last: Callable[[], object]) -> WriteReport:
                size = len(items)
                for at in children[size:]:
                    add(at)
                for _ in range(size - len(children)):
                    items.remove(remove_last())
                return WriteReport(prior=MappingProxyType({path: size} if size != len(children) else {}))

            match kind:
                case bpy.types.CurveMapPoint | bpy.types.CurveProfilePoint:
                    create = items.new if kind is bpy.types.CurveMapPoint else items.add
                    result = resize(lambda at: create(*numpy.asarray(value(at, "location"), dtype=numpy.float64)), lambda: items[-1])
                case bpy.types.ColorRampElement | bpy.types.FreestyleLineSet:
                    parameter = next(param for param in rna_definition(items).functions["new"].parameters if not param.is_output)

                    def create_element(at: str) -> object:
                        match parameter, steps(at).default_value(())[-1:]:
                            case bpy.types.StringProperty(), ((str(key),),):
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
                    held = sum(entry is not None for entry in items)
                    return WriteReport() if held == len(children) else WriteReport.refused(Fault.of(Reason.OUTSIDE, subject, len(children), member=held))
            return result.map_error(partial(Fault.of, BlenderReason.REFUSED, subject)).default_with(WriteReport.refused)

        def wrote(struct: RnaOwner, key: str, node_depth: int) -> WriteReport:
            find = relocated(struct)
            report = written_members(find(), key, tuple((name, value) for name, value in nodes[key].values.items() if (key, name) not in completed), member)
            live = find()
            sized = WriteReport.join(
                resized(live, path, prop, kind, nodes[path].children)
                for held in defined(live).to_list()
                for prop in held.properties
                if isinstance(prop, bpy.types.CollectionProperty) and (kind := target_type(prop)) is not None and not issubclass(kind, bpy.types.ID)
                for path in (joined(key, prop.identifier),)
                if path in nodes
            )
            children = tuple(located(child, node_depth + 1) for child in (nodes[key].children if sized.outcome.is_ok() and node_depth < MAX_DEPTH else ()))
            updated_curve(live)
            return WriteReport.join((report, sized, *children))

        def located(key: str, node_depth: int) -> WriteReport:
            return struct_at(target_owner, key).map(lambda struct: wrote(struct, key, node_depth)).default_with(lambda: WriteReport(skipped=absent(key)))

        def absent(key: str) -> tuple[str, ...]:
            held = nodes[key]
            return tuple(joined(key, name) for name in held.values) or (key,)

        def phases() -> Iterator[WriteReport]:
            rows = grouped((name, (key, value)) for key, held in nodes.items() for name, value in held.rows if name in GOVERNING_NAMES)
            for prop in GOVERNING if rows else ():
                leads = tuple(
                    (struct, key, Descriptor(root=type(struct), prop=prop), value)
                    for key, value in rows.get(prop.identifier, ())
                    for struct in struct_at(target_owner, key, bpy.types.bpy_struct).to_list()
                    if try_downcast(bpy.types.Property, rna_definition(struct).properties.get(prop.identifier)) == prop
                )
                completed.update((key, prop.identifier) for _, key, _, _ in leads)
                yield from starmap(member, leads)
            yield from (located(key, depth) for key in target_tree.roots)

        try:
            return WriteReport.join(phases())
        except ReferenceError as error:
            return WriteReport.refused(Fault.of(BlenderReason.REFUSED, target_owner, error))

    return application(owner, tree, 0)


def written_members(struct: RnaOwner, key: str, rows: tuple[tuple[str, Held], ...], apply: Callable[[RnaOwner, str, Descriptor, Held], WriteReport], /) -> WriteReport:
    """Writes the members of one struct once each, in order.

    Settings that reset others go alone, and the class they leave the struct in decides the rest. A number is written again only where a later write moved it.

    Returns:
        What the writes did, by path from where the struct's own starts.
    """
    schema = defined(struct).to_optional()

    def locate(path: str) -> Option[tuple[RnaOwner, Descriptor]]:
        if schema is not None and path.isidentifier():
            return option.of_optional(try_downcast(bpy.types.Property, schema.properties.get(path))).map(lambda prop: (struct, Descriptor(root=type(struct), prop=prop)))
        return Descriptor.located(struct, path).to_option()

    found = {path: (*held, value) for path, value in rows for held in locate(path).to_list()}
    leading = {path for path, (_, descriptor, _) in found.items() if descriptor.prop in GOVERNING}
    now = leading or found.keys()
    ordered = sequenced((descriptor.owner, holder, descriptor, value) for path, (holder, descriptor, value) in found.items() if path in now)
    reports = tuple(apply(holder, key, descriptor, value) for _, holder, descriptor, value in ordered)
    moved = WriteReport.join(
        apply(holder, key, descriptor, value)
        for (_, holder, descriptor, value), report in zip(ordered, reports, strict=True)
        if report.outcome.is_ok() and isinstance(descriptor.prop, bpy.types.IntProperty | bpy.types.FloatProperty) and not descriptor.equal(descriptor.read(holder), value)
    )
    written = WriteReport.join((*reports, WriteReport(outcome=moved.outcome)))
    later = tuple((path, value) for path, value in rows if path not in now)
    match later:
        case ():
            return written
        case _ if (leading or written.prior) and not is_collection(struct):
            return WriteReport.join((written, written_members(struct.type_recast(), key, later, apply)))
        case _:
            return copy.replace(written, skipped=tuple(joined(key, path) for path, _ in later))


def reported(owner: RnaOwner, path: str, answer: Outcome[Option[Value | BpyStruct]], /) -> WriteReport:
    """Classifies the write of one member, a fault naming the owner and data path that refused it."""

    def refused(faults: Faults) -> WriteReport:
        subject = joined(repr(owner), path)
        first, *rest = faults
        return WriteReport.refused((copy.replace(first, subject=subject), *(copy.replace(fault, subject=subject) for fault in rest)))

    return answer.map(lambda prior: WriteReport(prior=MappingProxyType({path: prior.value})) if prior.is_some() else WriteReport(unchanged=(path,))).default_with(refused)


def updated_curve(holder: RnaOwner, /) -> None:
    """Refreshes the lookup table after an edit to a curve mapping or profile."""
    if isinstance(holder, bpy.types.CurveMapping | bpy.types.CurveProfile):
        holder.update()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WriteReport", "differing", "write"]
