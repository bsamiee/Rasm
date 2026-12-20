"""Member bindings rooted at an owner type or an attachment, resolved on the root type or a live root and located at the drawing holder or context."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from typing import Final, overload

import bpy
from expression import NOTHING, Nothing, Ok, Option, Some
from expression.collections import seq
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Declaration
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.ids.scopes import Scoped
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import Native, rna_definition, RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.records.faults import accumulated, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Root = type[Struct] | Attachment
type At = tuple[Native, str]
type Reach = Callable[[bpy.types.Context], Option[Struct]]
type LocatedMembers = tuple[tuple[Descriptor, At], ...]

# --- [MODELS] ---------------------------------------------------------------------------


class ResolvedMember[P: bpy.types.Property = bpy.types.Property]:
    """RNA property resolved for a drawing context."""

    __slots__ = ("descriptor", "reach")

    def __init__(self, *, descriptor: Descriptor[P], reach: Option[Reach] = NOTHING) -> None:
        """Bind the property definition to an optional context lookup."""
        self.descriptor: Final = descriptor
        self.reach: Final = reach

    def at(self, holder: Struct, context: bpy.types.Context) -> Option[At]:
        """Locates the property owner through the reach, the drawing holder, or the context root."""
        descriptor = self.descriptor
        owner = self.reach.map(lambda reach: reach(context).bind(descriptor.owner_of)).default_with(lambda: descriptor.owner_of(context, Some(holder)))
        return owner.map(lambda found: (found, descriptor.prop.identifier))


class Member[R: Root = Root]:
    """An RNA path rooted at a native type or a registered form."""

    __slots__ = ("path", "reach", "root", "scope")

    def __init__(self, *, root: R, path: RnaPath, reach: Option[Reach] = NOTHING, scope: Option[Scoped] = NOTHING) -> None:
        """Locate the owner by type, a context lookup or a declared scope."""
        self.root: Final = root
        self.path: Final = path
        self.reach: Final = reach
        self.scope: Final = scope

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attachment the root names."""
        return (self.root,) if isinstance(self.root, Attachment) else ()

    @overload
    def located[M: Member[type[Struct]]](self: M, identity: Identity, /) -> Outcome[M]: ...

    @overload
    def located(self, identity: Identity, /) -> "Outcome[Member[type[Struct]]]": ...

    def located(self, identity: Identity, /) -> "Outcome[Member]":
        """Resolve the registered pointer path for a form or keep a native path unchanged."""
        match self.root:
            case Attachment() as attachment:
                return attachment.bound(identity).map(lambda attached: Member(root=attached.owner, path=(attached.name, *self.path), reach=self.reach, scope=self.scope))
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

    def bound(self: "Member[type[Struct]]") -> "Outcome[ResolvedMember | Member[type[Struct]]]":
        """Prepares fixed metadata now and defers metadata with an explicit reach until drawing."""
        return Ok(self) if self.reach.is_some() else self.resolved()

    def labelled(self, setting: Descriptor, context: bpy.types.Context) -> Outcome[Mapping[str, str | bool]]:
        """Mixed label keywords of the setting across the scope's owners, none without a scope or while the owners agree."""
        return (
            self.scope
            .map(lambda scope: scope.owners(context).map(partial(marked, setting)))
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
            path = catch(struct.path_from_id, exception=ValueError)().to_option().default_with(lambda: rna_definition(struct).identifier)
            return f"{prefix}:{path}" if path else prefix
        case _:
            raise TypeError(struct)


# --- [LABELS]


def marked(setting: Descriptor, owners: tuple[Struct, ...], /) -> Option[str]:
    """Returns the translated setting name marked as mixed while owner values differ."""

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

    values = map(read_at, owners)
    first = next(values, NOTHING)
    prop = setting.prop
    return Some(f"{bpy.app.translations.pgettext_iface(prop.name, prop.translation_context)} —") if any(not same(first, value) for value in values) else NOTHING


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
    identity: Identity, members: Iterable[Member], place: Callable[[LocatedMembers, bpy.types.UILayout, Struct, bpy.types.Context], None], /
) -> Outcome[Callable[[bpy.types.UILayout, Struct, bpy.types.Context], None]]:
    """Resolves fixed members once and reached members each draw, drawing over the located owners while every one is found."""

    def drawn(held: tuple[ResolvedMember | Member[type[Struct]], ...], layout: bpy.types.UILayout, holder: Struct, context: bpy.types.Context) -> None:
        """Draws over present owners, logging every refusal."""
        current = identity.telemetry.settled(accumulated(resolved_at(each, holder, context) for each in held))
        located = current.map(lambda found: tuple(member for each in found for member in each.to_list()))
        seq.iter(lambda found: place(found, layout, holder, context))(located.filter(lambda found: len(found) == len(held)).to_list())

    return accumulated(member.located(identity).bind(lambda found: found.bound()) for member in members).map(lambda held: partial(drawn, held))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["At", "LocatedMembers", "Member", "ResolvedMember", "bound", "marked", "owner_key", "resolved_at"]
