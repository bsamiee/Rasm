"""Member bindings rooted at an owner type or an attachment, resolved on the root type or a live root and located at the drawing holder or context."""

from collections.abc import Callable, Mapping
from functools import partial
from typing import Generic, overload, TypeVar

import bpy
from expression import NOTHING, Nothing, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Outcome

from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Declaration
from ...data.rna.conditions import Scoped
from ...data.rna.descriptors import Descriptor, Value
from ...data.rna.paths import Native, rna_definition, RnaPath, Struct
from ...settings.attachments import Attachment

# --- [TYPES] ----------------------------------------------------------------------------

R_co = TypeVar("R_co", bound=type[Struct] | Attachment[bpy.types.PropertyGroup], covariant=True, default=type[Struct] | Attachment[bpy.types.PropertyGroup])

type At = tuple[Native, str]
type Reach = Callable[[bpy.types.Context], Option[Struct]]
type LocatedMembers = tuple[tuple[Descriptor, At], ...]

# --- [MODELS] ---------------------------------------------------------------------------


class ResolvedMember[P: bpy.types.Property = bpy.types.Property](msgspec.Struct, frozen=True, kw_only=True):
    """RNA definition with the reach of its owner's root, the drawing holder or the context root while no reach is stated."""

    descriptor: Descriptor[P]
    reach: Option[Reach] = NOTHING

    def at(self, holder: Struct, context: bpy.types.Context) -> Option[At]:
        """Locates the property owner through the reach, the drawing holder, or the context root."""
        descriptor = self.descriptor
        owner = self.reach.map(lambda reach: reach(context).bind(descriptor.owner_of)).default_with(lambda: descriptor.owner_of(context, Some(holder)))
        return owner.map(lambda found: (found, descriptor.prop.identifier))


class Member(msgspec.Struct, Generic[R_co], frozen=True, kw_only=True):  # ruff: ignore[non-pep695-generic-class]
    """Property path rooted at its owner type, or at the form group an attachment holds on its owner, reached through context when the owner is no drawing holder."""

    root: R_co
    path: RnaPath
    reach: Option[Reach] = NOTHING
    scope: Option[Scoped] = NOTHING

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachment the root names."""
        return (self.root,) if isinstance(self.root, Attachment) else ()

    @overload
    def located[M: Member[type[Struct]]](self: M, identity: Identity, /) -> Outcome[M]: ...

    @overload
    def located(self, identity: Identity, /) -> "Outcome[Member[type[Struct]]]": ...

    def located(self, identity: Identity, /) -> "Outcome[Member]":
        """Roots an attachment member under its registered pointer, retaining its type and fields; native members return unchanged."""
        match self.root:
            case Attachment() as attachment:
                return attachment.bound(identity).map(lambda attached: msgspec.structs.replace(self, root=attached.owner, path=(attached.name, *self.path)))
            case _:
                return Ok(self)

    @overload
    def resolved(self: "Member[type[Struct]]", *, root: Option[Struct] = NOTHING) -> Outcome[ResolvedMember]: ...

    @overload
    def resolved[P: bpy.types.Property](self: "Member[type[Struct]]", kind: type[P], *, root: Option[Struct] = NOTHING) -> Outcome[ResolvedMember[P]]: ...

    def resolved(self: "Member[type[Struct]]", kind: type[bpy.types.Property] = bpy.types.Property, *, root: Option[Struct] = NOTHING) -> Outcome[ResolvedMember]:
        """Resolves metadata on the native root type or live `root`."""
        return Descriptor.resolve(root.default_value(self.root), self.path, kind).map(lambda descriptor: ResolvedMember(descriptor=descriptor, reach=self.reach))

    @overload
    def realized(self, identity: Identity, /) -> Outcome[ResolvedMember]: ...

    @overload
    def realized[P: bpy.types.Property](self, identity: Identity, kind: type[P], /) -> Outcome[ResolvedMember[P]]: ...

    def realized(self, identity: Identity, kind: type[bpy.types.Property] = bpy.types.Property, /) -> Outcome[ResolvedMember]:
        """Locates the member under the extension's pointers, then resolves its metadata on the root type within `kind`."""
        return self.located(identity).bind(lambda found: found.resolved(kind))

    def bound[M: Member[type[Struct]]](self: M) -> Outcome[ResolvedMember | M]:  # ruff: ignore[custom-type-var-for-self]
        """Resolves a member with no reach once, a reached member staying to resolve on its live root each draw."""
        match self.reach:
            case Some():
                return Ok(self)
            case _:
                return self.resolved()

    def labelled(self, setting: Descriptor, context: bpy.types.Context) -> Outcome[Mapping[str, str | bool]]:
        """Mixed label keywords of the setting across the scope's owners, none without a scope or while the owners agree."""
        return (
            self.scope
            .map(lambda scope: scope.owners(context).bind(partial(marked, setting)))
            .default_value(Ok(NOTHING))
            .map(lambda mixed: mixed.map(lambda text: dict[str, str | bool](text=text, translate=False)).default_value(dict[str, str | bool]()))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [IDENTITY]


def owner_key(struct: Native) -> str:
    """Stable non-pointer identifier per native owner using ID `session_uid` and RNA path."""
    match struct:
        case bpy.types.bpy_prop_collection(data=bpy.types.bpy_struct() as holder):
            return owner_key(holder)
        case bpy.types.ID(session_uid=uid):
            return str(uid)
        case bpy.types.bpy_struct():
            owner = struct.id_data
            prefix = str(owner.session_uid) if isinstance(owner, bpy.types.ID) else rna_definition(struct).identifier
            try:
                path = struct.path_from_id()
            except ValueError:
                path = rna_definition(struct).identifier
            return f"{prefix}:{path}" if path else prefix
        case _:
            raise TypeError(struct)


# --- [LABELS]


def marked(setting: Descriptor, owners: tuple[Struct, ...], /) -> Outcome[Option[str]]:
    """Translated name of a setting marked as mixed while owner values differ, comparing `Descriptor.read` and `Descriptor.equal` directly."""
    if len(owners) < 2:
        return Ok(NOTHING)

    def read_at(root: Struct) -> Option[Value]:
        return setting.owner_of(root).map(setting.read)

    def same(left: Option[Value], right: Option[Value]) -> bool:
        match left, right:
            case Nothing(), Nothing():
                return True
            case Some(first), Some(other):
                return setting.equal(first, other)
            case _:
                return False

    first = read_at(owners[0])
    mixed = any(not same(first, read_at(other)) for other in owners[1:])
    prop = setting.prop
    return Ok(Some(f"{bpy.app.translations.pgettext_iface(prop.name, prop.translation_context)} —") if mixed else NOTHING)


# --- [BINDING]


def resolved_at(member: Member[type[Struct]] | ResolvedMember, holder: Struct, context: bpy.types.Context, /) -> Outcome[Option[tuple[Descriptor, At]]]:
    """Returns metadata and owner from one reach, nothing for an absent root or owner, or faults from resolving metadata."""
    match member:
        case ResolvedMember():
            return Ok(member.at(holder, context).map(lambda at: (member.descriptor, at)))
        case _ if isinstance(member.reach, Some):
            return (
                member.reach
                .value(context)
                .map(lambda root: member.resolved(root=Some(root)).map(lambda found: found.descriptor.owner_of(root).map(lambda owner: (found.descriptor, (owner, found.descriptor.prop.identifier)))))
                .default_value(Ok(NOTHING))
            )
        case _:
            return member.resolved().bind(lambda found: resolved_at(found, holder, context))


def bound(
    identity: Identity, members: tuple[Member[type[Struct]], ...], place: Callable[[LocatedMembers, bpy.types.UILayout, Struct, bpy.types.Context], None], /
) -> Outcome[Callable[[bpy.types.UILayout, Struct, bpy.types.Context], None]]:
    """Resolves fixed members once and reached members each draw, drawing over the located owners while every one is found."""

    def drawn(held: tuple[ResolvedMember | Member[type[Struct]], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws over present owners, logging every refusal."""
        current = identity.telemetry.settled(accumulated(resolved_at(each, holder, context) for each in held))
        located = current.map(lambda found: tuple(member for each in found for member in each.to_list()))
        seq.iter(lambda found: place(found, layout, holder, context))(located.filter(lambda found: len(found) == len(held)).to_list())

    return accumulated(member.bound() for member in members).map(lambda held: partial(drawn, held))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["At", "LocatedMembers", "Member", "Reach", "ResolvedMember", "bound", "marked", "owner_key", "resolved_at"]
