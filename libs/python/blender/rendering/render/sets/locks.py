"""Setting and compositor entry locks on scenes, view layers, and effects."""

from collections.abc import Mapping
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import NOTHING, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.compositing.effects.entries import COLOR_INPUT, Enabled
from rasm.compositing.effects.inputs import input_sockets
from rasm.datablocks.rna.paths import parsed_path, rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.editors.interface.buttons import Button
from rasm.editors.interface.items import Content, Layout
from rasm.editors.interface.panels import Panel
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------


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
        return Operator.of(LockRequest, key=f"{self.key}_toggle")(self.lock_toggle)

    def stored(self, addon: Addon) -> RecordProperty[Locks]:
        """Binds the per-scene lock store."""
        return RecordProperty.of(addon.manifest.id, self.key, self.decoder)

    def read(self, addon: Addon, scene: bpy.types.Scene) -> Outcome[Locks]:
        """Reads a scene's locks, none before the first lock."""
        return locked_store(self.stored(addon), scene)

    def lock_toggle(self, call: Call[LockRequest]) -> Outcome[Finished]:
        """Toggles a key's lock on the holder its button drew, in the holder scene's lock store."""
        store, pointer = self.stored(call.addon), call.addon.identifier(self.owner)
        return (
            combined(held_owner(getattr(call.context, pointer, None)).to_result_with(partial(Fault.of, Reason.ABSENT, "bpy.context", member=pointer)), parsed_path(call.properties.key))
            .bind(lambda owner, path: locked_store(store, owner[0]).bind(lambda locks: store.write(owner[0], locks.toggled(owner[1], path))))
            .map(lambda _: Finished())
        )

    def draw_toggle(self, key: RnaPath, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        """Draws the button that locks or unlocks a key of the scene, view layer or compositor entry drawn over."""
        for scene, holder in held_owner(data).to_list():
            for locks in addon.log.to_option(self.read(addon, scene)).to_list():
                layout.context_pointer_set(addon.identifier(self.owner), data)
                Button(OperatorCall(self.operator, {"key": rna(key)}), text="", emboss=False, icon="LOCKED" if key in locks.of(holder) else "UNLOCKED").draw(layout, context, addon)

    def row(self, key: RnaPath) -> Content:
        """Lock toggle of a key on the drawn holder with its command."""
        return Layout(partial(self.draw_toggle, key), prerequisites=(self.operator,))


SETTING_LOCKS: Final = Locking(key="render_setup_locks")
ENTRY_LOCKS: Final = Locking(key="entry_locks")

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


def draw_entry_locks(layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
    """Draws the lock of each enable flag and visible input of a compositor entry, inputs named under their panel."""

    def named(item: bpy.types.NodeTreeInterfaceSocket) -> str:
        match item.parent:
            case bpy.types.NodeTreeInterfacePanel(name=str(panel)) if panel:
                return f"{panel} > {item.name}"
            case _:
                return item.name

    match data:
        case bpy.types.SceneCompositorEffect() as entry:
            for sockets in addon.log.to_option(InterfaceKeys.of_owner(entry, addon.manifest.id).map(input_sockets)).to_list():
                for name, key in (
                    *((descriptor.prop.name, descriptor.path) for enabled in Enabled for descriptor in (enabled.descriptor,)),
                    *((named(item), (key,)) for key, item in sockets.items() if key != COLOR_INPUT.key and not item.hide_in_modifier),
                ):
                    line = layout.row(align=True)
                    line.label(text=name)
                    ENTRY_LOCKS.draw_toggle(key, line, context, entry, addon)
        case _:
            pass


# --- [COMPOSITION] ----------------------------------------------------------------------

ENTRY_LOCK_PANEL: Final = Panel(key=ENTRY_LOCKS.key, items=(Layout(draw_entry_locks, prerequisites=(ENTRY_LOCKS.operator,)),), default_closed=True)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ENTRY_LOCKS", "ENTRY_LOCK_PANEL", "SETTING_LOCKS", "LockRequest", "Locking", "Locks"]
