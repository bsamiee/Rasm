"""Property writes by data path, what each member held before, and what Blender reset beside them."""

from base64 import b64encode
from collections.abc import Callable, Iterable, Iterator, Mapping
from contextlib import ExitStack, nullcontext
import copy
from functools import cache, partial
from types import MappingProxyType
from typing import Final, final, Protocol, Self

import bpy
from expression import Error, Ok, Option, Some
from expression.extra.result import catch
from idprop.types import IDPropertyArray, IDPropertyGroup
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import contents, Descriptor
from rasm.datablocks.rna.paths import beneath, custom_key, item, item_paths, joined, steps
from rasm.datablocks.rna.structs import BpyStruct, is_collection, path_from_id, rna_definition, RnaOwner, struct_at, target_type
from rasm.datablocks.rna.values import custom_read, scalar_value, Value
from rasm.records.faults import accumulated, converted_value, Fault, Faults, Outcome, Reason
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap

# --- [VALUES] ---------------------------------------------------------------------------

RESETS: Final[Mapping[bpy.types.Property, tuple[tuple[str, ...], tuple[str, ...]]]] = MappingProxyType({
    struct.bl_rna.properties[name]: (within, beside)
    for struct, name, within, beside in (
        (bpy.types.ImageFormatSettings, "media_type", ("linear_colorspace_settings",), ("ffmpeg",)),
        (bpy.types.ImageFormatSettings, "file_format", ("linear_colorspace_settings",), ("ffmpeg",)),
        (bpy.types.ImageFormatSettings, "color_management", ("display_settings", "view_settings", "linear_colorspace_settings"), ()),
        (bpy.types.FFmpegSettings, "codec", (), ("image_settings",)),
        (bpy.types.ColorManagedDisplaySettings, "display_device", (), ("view_settings",)),
        (bpy.types.LayerCollection, "exclude", ("children",), ()),
        (bpy.types.Object, "data", ("material_slots",), ()),
        (bpy.types.Scene, "use_preview_range", ("frame_preview_start", "frame_preview_end"), ()),
        (bpy.types.HookModifier, "object", ("matrix_inverse",), ()),
    )
})
"""Members a setting resets outside its own struct, in what that struct holds and in what holds it."""

# --- [TYPES] ----------------------------------------------------------------------------

type Assignable = Value | bytes | BpyStruct
type Held = Assignable | Items
type Address = tuple[RnaOwner, str]


@final
class Items(msgspec.Struct, frozen=True):
    """What a collection holds, by path from the collection, its own length under the empty path."""

    values: Mapping[str, Assignable]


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
            kept=tuple(path for report in held for path in report.kept),
            skipped=tuple(path for report in held for path in report.skipped),
            outcome=accumulated(report.outcome for report in held).map(lambda _: None),
        )

    def beneath(self, owner: str) -> "WriteReport":
        """Returns the report with each path reached from where the owner's path starts."""
        place = partial(joined, owner)
        return WriteReport(
            prior=MappingProxyType({place(path): value for path, value in self.prior.items()}), kept=tuple(map(place, self.kept)), skipped=tuple(map(place, self.skipped)), outcome=self.outcome
        )

    def required(self, subject: object) -> Outcome[None]:
        """Returns the outcome with a fault for every path the subject lacks."""
        return accumulated((self.outcome, *(Error(Fault.of(Reason.ABSENT, subject, member=path)) for path in self.skipped))).map(lambda _: None)


@final
class CustomProperty(msgspec.Struct, frozen=True):
    """Property a person or a script added to a struct, `["ik"]` in a data path."""

    key: str

    @property
    def name(self) -> str:
        """Path of the property from the struct holding it."""
        return item(self.key)

    def live(self, holder: RnaOwner, /) -> Value | BpyStruct:
        """Returns the value, an array as a tuple and bytes in base64, as a descriptor reads a byte string."""
        held: object = holder.get(self.key)
        match held:
            case IDPropertyArray() as array:
                return tuple(array.to_list())
            case bytes() as raw:
                return b64encode(raw).decode("ascii")
            case bpy.types.ID() as block:
                return block
            case _:
                return scalar_value(held)

    @staticmethod
    def equal(held: Value | BpyStruct, desired: object, /) -> bool:
        """Compares exactly, a data-block with the name a record keeps of it, and bytes with their base64."""
        match held, desired:
            case bpy.types.ID() as block, IdName():
                return IdName.of(block) == desired
            case str(), bytes() as raw:
                return held == b64encode(raw).decode("ascii")
            case _:
                return held == desired

    def write(self, holder: RnaOwner, value: Assignable, /) -> Outcome[Option[Value | BpyStruct]]:
        """Writes a number in the type the property has, and has what a driver reads from it evaluated again."""
        prior = self.live(holder)

        def prepared() -> Outcome[object]:
            match holder.get(self.key), value:
                case bytes(), str() as encoded:
                    return converted_value(bytes, self.name, encoded)
                case bpy.types.ID() as block, IdName() as identity:
                    return identity.resolve(type(block)).to_result_with(lambda: Fault.of(Reason.ABSENT, type(block), member=identity.name))
                case _:
                    return Ok(value)

        def placed(native: object) -> Outcome[None]:
            if is_collection(holder):
                return Error(Fault.of(Reason.ABSENT, holder, member=self.key))
            try:
                holder[self.key] = type(prior)(native) if isinstance(prior, int | float) and isinstance(native, int | float) else native
                if (block := holder.id_data) is not None:
                    block.update_tag()
            except (KeyError, OverflowError, RuntimeError, TypeError, ValueError) as error:
                return Error(Fault.of(BlenderReason.REFUSED, holder, error, member=self.key))
            return Ok(None)

        return prepared().bind(placed).map(lambda _: Some(prior))


class Reading(msgspec.Struct, frozen=True):
    """What a member holds, whether that is the value to write, and when a pass writes it: lengths first, then settings, as both decide what else exists."""

    held: Value | BpyStruct
    same: bool
    rank: int


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEMBERS]


def write(owner: RnaOwner, values: Mapping[str, Assignable], /, *, scope: ExitStack | None = None) -> Outcome[Mapping[str, Value | BpyStruct]]:
    """Writes members by data path, a collection by its length, and returns what each one it changed held before.

    The order of the mapping is free, as a member another one resets, or keeps from being written, is written again once that one stands. A missing path is a fault beside those of refused
    values, and every other member is still written. A scope puts back what the write changed, together with what Blender reset beside it.

    Returns:
        What each member the write changed held before, by the path it was given.
    """
    report = scoped(owner, values, scope)
    return report.required(owner).map(lambda _: report.prior)


def differing[V: Assignable](owner: RnaOwner, values: Mapping[str, V]) -> dict[str, V]:
    """Returns the members whose live value is another, a missing path among them."""
    return {path: value for path, value in values.items() if reading(owner, path, value).filter(lambda found: found.same).is_none()}


def scoped(owner: RnaOwner, values: Mapping[str, Assignable], scope: ExitStack | None, /) -> WriteReport:
    """Writes members and has the scope put back all that moved."""
    if scope is None:
        return written(owner, values)
    report, before = traced(owner, values)
    if report.prior:
        scope.callback(lambda: unwrap(put(before).outcome))
    return report


def put(values: Mapping[Address, Held], /) -> WriteReport:
    """Writes values back where they were read, then what that reset beside them, as a rotation turns to other angles when its mode returns.

    Returns:
        What went back by full data path, with what is gone or can no longer hold its value under `skipped`.
    """

    def owners(held: Mapping[Address, Held]) -> Iterable[tuple[RnaOwner, tuple[tuple[str, Held], ...]]]:
        return grouped((owner, (path, value)) for (owner, path), value in held.items()).items()

    done = tuple((owner, *traced(owner, dict(rows))) for owner, rows in owners(values))
    moved = {at: value for *_, before in done for at, value in before.items() if at not in values}
    lost = tuple(fault.subject for owner, rows in owners(moved) for faults in written(owner, dict(rows)).outcome.swap().to_option().to_list() for fault in faults)
    report = WriteReport.join(answer.beneath(repr(owner)) for owner, answer, _ in done)
    return copy.replace(report, skipped=(*report.skipped, *lost))


# --- [PASSES]


def written(owner: RnaOwner, values: Mapping[str, Held], /) -> WriteReport:
    """Writes members in passes until each holds its value or a pass leaves them as an earlier one did."""
    rows = dict(flattened(values))

    def read() -> dict[str, Reading]:
        live = recast(owner)
        return {path: found for path, value in rows.items() for found in reading(live, path, value).to_list()}

    def pending(state: Mapping[str, Reading], /) -> dict[str, Value | BpyStruct]:
        return {path: found.held if found is not None else None for path in rows for found in (state.get(path),) if found is None or not found.same}

    def settled(state: dict[str, Reading], passes: tuple[dict[str, Value | BpyStruct], ...], /) -> tuple[dict[str, Reading], dict[str, Faults]]:
        if not passes[-1]:
            return state, {}
        refused = attempted(owner, rows, sorted(passes[-1], key=lambda path: state[path].rank if path in state else 3))
        later = read() if len(rows) > 1 else state
        left = pending(later)
        if left in passes:
            return later | state, {path: faults for path, faults in refused.items() if path in left}
        seen, faults = settled(later, (*passes, left))
        return seen | state, faults

    try:
        first = read()
        seen, faults = settled(first, (pending(first),))
    except ReferenceError as error:
        return lost(owner, error)
    return WriteReport(
        prior=MappingProxyType({path: seen[path].held for path in rows if path in seen and not seen[path].same and path not in faults}),
        skipped=tuple(path for path in rows if path not in seen and not within(path, faults)),
        outcome=accumulated(map(Error, faults.values())).map(lambda _: None),
    )


def lost(owner: RnaOwner, error: ReferenceError, /) -> WriteReport:
    """Reports a struct Blender has freed."""
    return WriteReport(outcome=Error(Fault.of(BlenderReason.REFUSED, owner, error)))


def attempted(owner: RnaOwner, rows: Mapping[str, Assignable], order: Iterable[str], /) -> dict[str, Faults]:
    """Writes members once each in order, leaving alone what lies in a collection Blender would not resize.

    An update function takes the scene of the context, so the scene written stands in for another one there.

    Returns:
        The refusals by path.
    """
    refused: dict[str, Faults] = {}
    curves: dict[bpy.types.CurveMapping | bpy.types.CurveProfile, None] = {}
    block = owner.id_data

    with bpy.context.temp_override(scene=block) if isinstance(block, bpy.types.Scene) and block != bpy.context.scene else nullcontext():
        for path in order:
            for holder, member in member_at(recast(owner), path).to_list() if not within(path, refused) else ():
                match member:
                    case Descriptor(prop=bpy.types.CollectionProperty() as prop):
                        answer = converted_value(int, prop, rows[path]).bind(partial(resized, getattr(holder, prop.identifier), prop, item_paths(path, rows)))
                    case _:
                        answer = member.write(holder, rows[path]).map(lambda _: None)
                for first, *rest in answer.swap().to_option().to_list():
                    refused[path] = named(owner, path, (first, *rest))
                curves |= dict.fromkeys(holding_curves(holder))
        for curve in curves:
            curve.update()
    return refused


def named(owner: RnaOwner, path: str, faults: Faults, /) -> Faults:
    """Returns faults over the full data path they concern."""
    first, *rest = (copy.replace(fault, subject=joined(repr(owner), path)) for fault in faults)
    return (first, *rest)


def resized(items: Elements, prop: bpy.types.CollectionProperty, places: tuple[str, ...], wanted: int, /) -> Outcome[None]:
    """Gives a collection its length. Later writes fill the new items, each named as its path is."""
    size = length(items)

    @catch(exception=RuntimeError)
    def resize(add: Callable[[int], object], last: Callable[[], object]) -> None:
        for index in range(size, wanted):
            add(index)
        for _ in range(size - wanted):
            items.remove(last())

    def name(index: int) -> str:
        match steps(places[index]).default_value(())[-1:] if index < len(places) else ():
            case ((str(key),),):
                return key
            case _:
                return rna_definition(bpy.types.FreestyleLineSet).name

    match target_type(prop):
        case bpy.types.CurveMapPoint:
            answer = resize(lambda _: items.new(0.0, 0.0), lambda: items[-1])
        case bpy.types.CurveProfilePoint:
            answer = resize(lambda _: items.add(0.0, 0.0), lambda: items[-1])
        case bpy.types.ColorRampElement:
            answer = resize(lambda _: items.new(0.0), lambda: items[-1])
        case bpy.types.FreestyleLineSet:
            answer = resize(lambda index: items.new(name(index)), lambda: items[-1])
        case kind if kind is not None and prop.is_runtime and issubclass(kind, bpy.types.PropertyGroup):
            answer = resize(lambda _: items.add(), lambda: len(items) - 1)
        case _:
            return Error(Fault.of(Reason.OUTSIDE, prop, wanted, member=size))
    return answer.map_error(partial(Fault.of, BlenderReason.REFUSED, prop))


# --- [TRACES]


def traced(owner: RnaOwner, values: Mapping[str, Held], /) -> tuple[WriteReport, Mapping[Address, Held]]:
    """Writes members and returns, beside the report, what they and all that Blender reset beside them held before, by data-block and path."""
    rows = dict(flattened(values))
    try:
        root, prefix = anchor(owner)
        own = replaced(owner, rows)
        changing = tuple(joined(prefix, path) for path in differing(owner, rows))
        beside = surroundings(root, changing)
        report = written(owner, rows)
        after = surroundings(root, changing)
    except ReferenceError as error:
        return lost(owner, error), {}
    paths = tuple(path for _, path in own)
    return report, own | {(root, path): held for path, held in beside.items() if path not in paths and not within(path, paths) and (path not in after or after[path] != held)}


def replaced(owner: RnaOwner, paths: Iterable[str], /) -> dict[Address, Held]:
    """Reads what a write to the paths replaces, by data-block and path, a collection with all that its items hold."""
    root, prefix = anchor(owner)
    found = {path: held for path in paths for held in held_at(owner, path).to_list()}
    whole = tuple(path for path, held in found.items() if isinstance(held, Items))
    return {(root, joined(prefix, path)): held for path, held in found.items() if not within(path, whole)}


def surroundings(root: RnaOwner, paths: Iterable[str], /) -> dict[str, Held]:
    """Reads what writes to the paths can move beside them, so that what they did move is what reads otherwise after them.

    Blender declares no such link. A setting can move anything in its struct, a number the numbers of its type.

    Returns:
        Values by path from the root.
    """
    structs: dict[tuple[str, type[bpy.types.Property]], None] = {}
    members: dict[str, None] = {}
    for path in paths:
        for _, descriptor in Descriptor.located(root, path).to_option().to_list():
            structs[descriptor.owner, type(descriptor.prop)] = None
            within_struct, beside_struct = RESETS.get(descriptor.prop, ((), ()))
            for place in (*(joined(descriptor.owner, name) for name in within_struct), *(joined(descriptor.owner.rpartition(".")[0], name) for name in beside_struct)):
                if struct_at(root, place, bpy.types.bpy_struct).is_some():
                    structs[place, bpy.types.EnumProperty] = None
                else:
                    members[place] = None
    return {
        joined(place, sibling.member): held
        for place, kind in structs
        for struct in struct_at(root, place, bpy.types.bpy_struct).to_list()
        for sibling in movable(type(struct), kind)
        for held in sibling.restorable(struct).to_list()
    } | {place: held for place in members for held in held_at(root, place).to_list()}


@cache
def movable(kind: type[BpyStruct], prop: type[bpy.types.Property], /) -> tuple[Descriptor, ...]:
    """Returns the members a write to a property of this type can move, without what Blender computes from others or grows: float arrays no keyframe can hold, and arrays of no set length."""

    def moves(descriptor: Descriptor) -> bool:
        match prop, descriptor.prop:
            case bpy.types.EnumProperty, bpy.types.FloatProperty(is_array=True, is_animatable=animatable) as array:
                return animatable and bool(Descriptor.dimensions(array))
            case bpy.types.EnumProperty, _:
                return True
            case _, bpy.types.IntProperty(is_array=False) | bpy.types.FloatProperty(is_array=False) as number:
                return type(number) is prop
            case _:
                return False

    return tuple(descriptor for descriptor in Descriptor.saved(kind, inactive=True) if descriptor.valued() and moves(descriptor))


# --- [READING]


def flattened(values: Mapping[str, Held], /) -> Iterator[tuple[str, Assignable]]:
    """Yields each value by its whole path, what a collection holds beneath the path of the collection."""
    for path, value in values.items():
        yield from (((joined(path, rest), held) for rest, held in value.values.items()) if isinstance(value, Items) else ((path, value),))


def member_at(owner: RnaOwner, path: str, /) -> Option[tuple[RnaOwner, Descriptor | CustomProperty]]:
    """Finds the struct a path reaches and its member there, a custom property among them."""

    def custom(place: str, key: str) -> Option[tuple[BpyStruct, CustomProperty]]:
        return (
            struct_at(owner, place, bpy.types.bpy_struct)
            .filter(lambda holder: not isinstance(custom_read(holder, key).default_value(None), IDPropertyGroup | list | None))
            .map(lambda holder: (holder, CustomProperty(key)))
        )

    return Descriptor.located(owner, path).to_option().or_else_with(lambda: custom_key(path).bind(lambda at: custom(*at)))


def reading(owner: RnaOwner, path: str, value: Held, /) -> Option[Reading]:
    """Reads the member at a path beside the value to write."""

    def read(holder: RnaOwner, member: Descriptor | CustomProperty) -> Reading:
        match member:
            case Descriptor(prop=bpy.types.CollectionProperty(identifier=name)):
                size = length(getattr(holder, name))
                return Reading(size, size == value, 0)
            case Descriptor(prop=bpy.types.EnumProperty()):
                rank = 1
            case _:
                rank = 2
        held = member.live(holder)
        return Reading(held, member.equal(held, value), rank)

    return member_at(owner, path).map(lambda found: read(*found))


def held_at(owner: RnaOwner, path: str, /) -> Option[Held]:
    """Reads what a write to a path would replace, a collection with all that its items hold."""

    def held(holder: RnaOwner, member: Descriptor | CustomProperty) -> Option[Held]:
        match member:
            case Descriptor(prop=bpy.types.CollectionProperty()):
                return Some(Items({at.removeprefix(path): value for at, value in contents(owner, (member,), inactive=True, indexed=True).items()}))
            case Descriptor():
                return member.restorable(holder)
            case _:
                return Some(member.live(holder))

    return member_at(owner, path).bind(lambda found: held(*found))


def length(items: Iterable[object], /) -> int:
    """Counts the items of a collection, empty slots left out."""
    return sum(item is not None for item in items)


# --- [PLACES]


def within(path: str, roots: Iterable[str], /) -> bool:
    """Whether a path reaches through one of the roots."""
    return any(path != root and beneath(path, root) for root in roots)


def recast(owner: RnaOwner, /) -> RnaOwner:
    """Returns a struct in the class its type setting gives it now."""
    return owner if is_collection(owner) else owner.type_recast()


def anchor(owner: RnaOwner, /) -> Address:
    """Returns the data-block holding a struct and the path between them, as an edit can move a struct in memory, or the struct itself where none holds it."""
    match owner.id_data, catch(owner.path_from_id, exception=ValueError)().to_option() if is_collection(owner) else path_from_id(owner):
        case bpy.types.ID() as block, Some(path):
            return block, path
        case _:
            return owner, ""


def holding_curves(struct: RnaOwner, /) -> Iterator[bpy.types.CurveMapping | bpy.types.CurveProfile]:
    """Yields the curve a struct is or belongs to, whose table Blender builds again only when told."""
    if isinstance(struct, bpy.types.CurveMapping | bpy.types.CurveProfile | bpy.types.CurveMap | bpy.types.CurveMapPoint | bpy.types.CurveProfilePoint):
        yield from (held for held in (*struct.rna_ancestors(), struct) if isinstance(held, bpy.types.CurveMapping | bpy.types.CurveProfile))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["WriteReport", "differing", "write"]
