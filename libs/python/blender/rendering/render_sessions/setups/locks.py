"""Setting and compositor entry locks on scenes, view layers, and effects."""

from collections.abc import Callable, Mapping
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.placements import Placement
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.compositing.effects.entries import COLOR_INPUT, Enabled
from rasm.compositing.effects.inputs import input_sockets
from rasm.datablocks.rna.paths import parsed_path, rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.editors.layout.buttons import operator_button
from rasm.editors.layout.rows import ConditionalRow, Layout, RowContent, RowDraw
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

# --- [TYPES] ----------------------------------------------------------------------------

type Toggle = Callable[[RnaPath, bpy.types.UILayout, BpyStruct, bpy.types.Context], None]


class LockRequest(bpy.types.PropertyGroup):
    """Lock key a lock button toggles on the holder it drew, as the text the host button shows."""

    key: Annotated[str, bpy.props.StringProperty(name="Identifier", description="Lock key the button toggles")]


class Locks(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Keys each holder of one scene keeps from setups, a holder named by its name in the scene, the scene itself by the empty name."""

    held: Mapping[str, frozenset[RnaPath]] = MappingProxyType({})

    def of(self, holder: str = "") -> frozenset[RnaPath]:
        """Locked paths on the scene or named holder."""
        return self.held.get(holder, frozenset())

    def toggled(self, holder: str, path: RnaPath) -> Self:
        """Toggle one path, with the empty path locking the holder."""
        return msgspec.structs.replace(self, held={name: keys for name, keys in {**self.held, holder: self.of(holder) ^ {path}}.items() if keys})


class Locking(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Per-scene RNA path locks with their toggle command and button."""

    key: Identifier
    decoder: ClassVar[msgspec.msgpack.Decoder[Locks]] = msgspec.msgpack.Decoder(Locks)

    @property
    def owner(self) -> Identifier:
        """Context pointer key a toggle button publishes its holder under."""
        return f"{self.key}_owner"

    @cached_property
    def operator(self) -> Operator[LockRequest]:
        """Toggle command keyed after the locks."""
        return Operator.of(LockRequest, named=Some(f"{self.key}_toggle"))(self.lock_toggle)

    def stored(self, identity: Identity) -> RecordProperty[Locks]:
        """Binds the per-scene lock store."""
        return RecordProperty.of(identity.manifest.id, self.key, self.decoder)

    def read(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[Locks]:
        """Reads a scene's locks, none before the first lock."""
        return locked_store(self.stored(identity), scene)

    def lock_toggle(self, call: Call[LockRequest]) -> Outcome[Done]:
        """Toggles a key's lock on the holder its button drew, in the holder scene's lock store."""
        store, pointer = self.stored(call.identity), call.identity.identifier(self.owner)
        return (
            combined(held_owner(getattr(call.context, pointer, None)).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=pointer)), parsed_path(call.properties.key))
            .bind(lambda owner, path: locked_store(store, owner[0]).bind(lambda locks: store.write(owner[0], locks.toggled(owner[1], path))))
            .map(lambda _: Done())
        )

    def toggles(self, identity: Identity) -> Toggle:
        """Binds the lock store once into the draw of any key's locked or unlocked toggle on the drawn holder."""
        name, store = identity.identifier(self.owner), self.stored(identity)

        def toggle(key: RnaPath, layout: bpy.types.UILayout, holder: BpyStruct, _context: bpy.types.Context) -> None:
            request = Placement(self.operator, {"key": rna(key)})

            def shown_button(scene: bpy.types.Scene, held: str) -> None:
                identity.telemetry.faulted(
                    locked_store(store, scene).bind(lambda locks: operator_button(layout, identity, request, {"text": "", "emboss": False, "icon": "LOCKED" if key in locks.of(held) else "UNLOCKED"}))
                )

            layout.context_pointer_set(name, holder)
            seq.iter(lambda draw: draw())(partial(shown_button, *found) for found in held_owner(holder).to_list())

        return toggle

    def drawn(self, key: RnaPath, identity: Identity) -> Outcome[RowDraw]:
        """Draws the toggle of a key's lock on the drawn holder."""
        return Ok(partial(self.toggles(identity), key))

    def row(self, key: RnaPath) -> RowContent:
        """Lock toggle of a key on the drawn holder with its command."""
        return Layout(builder=Some(lambda identity: self.drawn(key, identity).map(lambda draw: (draw,))), prerequisites=(self.operator,))


SETTING_LOCKS: Final = Locking(key="render_setup_locks")
ENTRY_LOCKS: Final = Locking(key="entry_locks")


class EntryLocks(ConditionalRow, frozen=True, kw_only=True):
    """Closed panel over a drawn compositor entry listing its enable flags and visible inputs, each beside the toggle of its entry lock."""

    @staticmethod
    def acquisitions(_identity: Identity, /) -> Acquisitions:
        """Acquires the entry lock command."""
        return (ENTRY_LOCKS.operator,)

    def drawn(self, identity: Identity, /) -> Outcome[RowDraw]:
        """Binds the entry lock store once into the panel draw."""
        return Ok(self.conditioned(partial(self.shown, identity, ENTRY_LOCKS.toggles(identity))))

    @staticmethod
    def shown(identity: Identity, toggle: Toggle, layout: bpy.types.UILayout, holder: object, context: bpy.types.Context) -> None:
        """Draws one line per lockable key of the entry, inputs named under their panel."""

        def named(item: bpy.types.NodeTreeInterfaceSocket) -> str:
            match item.parent:
                case bpy.types.NodeTreeInterfacePanel(name=str(panel)) if panel:
                    return f"{panel} > {item.name}"
                case _:
                    return item.name

        def listed(entry: bpy.types.SceneCompositorEffect, sockets: Mapping[Identifier, bpy.types.NodeTreeInterfaceSocket]) -> None:
            lockable = (
                *((descriptor.prop.name, descriptor.path) for enabled in Enabled for descriptor in (enabled.descriptor,)),
                *((named(item), (key,)) for key, item in sockets.items() if key != COLOR_INPUT.key and not item.hide_in_modifier),
            )
            header, body = layout.panel(f"{entry.name}_{ENTRY_LOCKS.key}", default_closed=True)
            header.label(text=label(ENTRY_LOCKS.key))

            def row(panel: bpy.types.UILayout, item: tuple[str, RnaPath]) -> None:
                name, key = item
                line = panel.row(align=True)
                line.label(text=name)
                toggle(key, line, entry, context)

            match body:
                case bpy.types.UILayout() as panel:
                    seq.iter(partial(row, panel))(lockable)
                case None:
                    pass

        match holder:
            case bpy.types.SceneCompositorEffect() as entry:
                identity.telemetry.faulted(InterfaceKeys.of_owner(entry, identity.manifest.id).map(input_sockets).map(partial(listed, entry)))
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def locked_store(store: RecordProperty[Locks], scene: bpy.types.Scene, /) -> Outcome[Locks]:
    """Reads a scene's locks from a store, none before the first lock."""
    return store.read(scene).map(lambda held: held.default_with(Locks))


def held_owner(holder: object) -> Option[tuple[bpy.types.Scene, str]]:
    """Returns the scene of a drawn scene, view layer, or compositor entry with the holder's name, the empty name for the scene itself."""
    match holder:
        case bpy.types.Scene() as scene:
            return Some((scene, ""))
        case bpy.types.ViewLayer(id_data=bpy.types.Scene() as scene, name=name) | bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name):
            return Some((scene, name))
        case _:
            return NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ENTRY_LOCKS", "SETTING_LOCKS", "EntryLocks", "LockRequest", "Locking", "Locks", "Toggle"]
