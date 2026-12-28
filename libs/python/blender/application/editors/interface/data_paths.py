"""Find properties of an extension's settings and of Blender's data from what a layout draws."""

from collections.abc import Callable
from dataclasses import dataclass
from typing import Final, overload

import bpy
from expression import Option, Some
from expression.extra.result import catch

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Declaration
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import parsed_path, RnaPath
from rasm.datablocks.rna.structs import BpyStruct, rna_definition, RnaOwner
from rasm.records.faults import combined, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type OwnerLookup = Callable[[Identity, bpy.types.Context], Option[BpyStruct]]
type Place = tuple[RnaOwner, str]
type Finder = Callable[[bpy.types.Context, BpyStruct], Option[tuple[Descriptor, RnaOwner]]]


@dataclass(frozen=True, slots=True)
class ResolvedPath[P: bpy.types.Property = bpy.types.Property]:
    """Property definition a data path leads to for one extension."""

    descriptor: Descriptor[P]
    identity: Identity
    owner: OwnerLookup | None

    def at(self, context: bpy.types.Context, data: BpyStruct) -> Option[Place]:
        """Returns the live struct holding the property and the property's name."""
        found = self.descriptor.owner_of(context, Some(data)) if self.owner is None else self.owner(self.identity, context).bind(self.descriptor.owner_of)
        return found.map(lambda held: (held, self.descriptor.prop.identifier))


class DataPath:
    """Property by its data path from a Blender type or an attached form.

    The drawn data is the root when it has that type, otherwise the context member of that type is. `owner` finds the root where neither holds it.
    """

    __slots__ = ("owner", "path", "root")

    def __init__(self, root: type[BpyStruct] | Attachment, path: str, /, *, owner: OwnerLookup | None = None) -> None:
        """State the type or form holding the path."""
        self.root: Final = root
        self.path: Final = path
        self.owner: Final = owner

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Attached form the path starts at."""
        return (self.root,) if isinstance(self.root, Attachment) else ()

    @overload
    def resolved(self, identity: Identity, /) -> Outcome[ResolvedPath]: ...
    @overload
    def resolved[P: bpy.types.Property](self, identity: Identity, kind: type[P], /) -> Outcome[ResolvedPath[P]]: ...
    def resolved(self, identity: Identity, kind: type[bpy.types.Property] = bpy.types.Property, /) -> Outcome[ResolvedPath]:
        """Reads the definition from the root type, refusing a property of another kind."""
        return self._rooted(identity).bind(lambda found: Descriptor.resolve(*found, kind)).map(lambda descriptor: ResolvedPath(descriptor, identity, self.owner))

    def finder(self, identity: Identity, /) -> Outcome[Finder]:
        """Returns the lookup of the definition and its live owner each redraw, logging a refusal.

        A definition the root type lacks is read from the root `owner` finds.
        """
        owner, resolved = self.owner, self.resolved(identity)

        def fixed(found: ResolvedPath) -> Finder:
            return lambda context, data: found.at(context, data).map(lambda place: (found.descriptor, place[0]))

        def live(lookup: OwnerLookup, steps: RnaPath) -> Finder:
            def located(root: BpyStruct) -> Option[tuple[Descriptor, RnaOwner]]:
                return identity.telemetry.settled(Descriptor.located(root, steps)).bind(lambda pair: pair[1].owner_of(root).map(lambda held: (pair[1], held)))

            return lambda context, _data: lookup(identity, context).bind(located)

        if owner is None or resolved.is_ok():
            return resolved.map(fixed)
        return self._rooted(identity).map(lambda found: live(owner, found[1]))

    def _rooted(self, identity: Identity, /) -> Outcome[tuple[type[BpyStruct], RnaPath]]:
        steps = parsed_path(self.path)
        match self.root:
            case Attachment() as attachment:
                return combined(attachment.bound(identity), steps).map(lambda attached, inner: (attached.owner, (attached.name, *inner)))
            case root:
                return steps.map(lambda inner: (root, inner))


# --- [OPERATIONS] -----------------------------------------------------------------------


def mixed_label(setting: Descriptor, owners: tuple[BpyStruct, ...], /) -> str | None:
    """Returns the translated property name marked as mixed while the owners hold different values."""
    held = tuple(setting.owner_of(owner).map(setting.read) for owner in owners)
    same = all(first.map2(setting.equal, other).default_value(first.is_none() and other.is_none()) for first in held[:1] for other in held[1:])
    prop = setting.prop
    return None if same else f"{bpy.app.translations.pgettext_iface(prop.name, prop.translation_context)} —"


def owner_key(struct: RnaOwner, /) -> str:
    """Returns text naming a live struct by its ID's session number and data path, stable across undo."""
    match struct:
        case bpy.types.bpy_prop_collection(data=bpy.types.bpy_struct() as holder):
            return owner_key(holder)
        case bpy.types.ID(session_uid=uid):
            return str(uid)
        case bpy.types.bpy_struct():
            kind = rna_definition(struct).identifier
            prefix = str(owner.session_uid) if isinstance(owner := struct.id_data, bpy.types.ID) else kind
            path = catch(struct.path_from_id, exception=ValueError)().default_with(lambda _: kind)
            return f"{prefix}:{path}" if path else prefix
        case _:
            raise TypeError(struct)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["DataPath"]
