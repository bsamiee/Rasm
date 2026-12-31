"""Locks that keep settings of a scene, its view layers and its compositor effects from setups."""

from collections.abc import Mapping
from functools import cached_property, partial
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Self

import bpy
from expression import NOTHING, Option, Some
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.items import Content, Layout
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import Outcome, present
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------


class LockRequest(bpy.types.PropertyGroup):
    """Lock key a lock button toggles on the holder it drew, as the text the host button shows."""

    key: Annotated[str, bpy.props.StringProperty(name="Identifier", description="Lock key the button toggles")]


class Locks(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """Keys each holder of one scene keeps from setups, a holder named by its name in the scene, the scene itself by the empty name."""

    held: Mapping[str, frozenset[str]] = MappingProxyType({})

    def of(self, holder: str = "") -> frozenset[str]:
        """Locked paths on the scene or named holder."""
        return self.held.get(holder, frozenset())

    def toggled(self, holder: str, path: str) -> Self:
        """Toggle one path, with the empty path locking the holder."""
        return msgspec.structs.replace(self, held={name: keys for name, keys in {**self.held, holder: self.of(holder) ^ {path}}.items() if keys})


class Locking(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Per-scene RNA path locks with their toggle command and button."""

    decoder: ClassVar[msgspec.msgpack.Decoder[Locks]] = msgspec.msgpack.Decoder(Locks)

    key: Identifier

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
        return self.stored(addon).read(scene).map(lambda held: held.default_with(Locks))

    def lock_toggle(self, call: Call[LockRequest]) -> Outcome[Finished]:
        """Toggles a key's lock on the holder its button drew, in the holder scene's lock store."""
        addon, pointer = call.addon, call.addon.identifier(self.owner)

        def toggled(owner: tuple[bpy.types.Scene, str]) -> Outcome[Finished]:
            scene, holder = owner
            return self.read(addon, scene).bind(lambda locks: self.stored(addon).write(scene, locks.toggled(holder, call.properties.key))).map(lambda _: Finished())

        return present("bpy.context", pointer, held_owner(getattr(call.context, pointer, None))).bind(toggled)

    def draw_toggle(self, key: str, layout: bpy.types.UILayout, context: bpy.types.Context, data: BpyStruct, addon: Addon) -> None:
        """Draws the button that locks or unlocks a key of the scene, view layer or compositor entry drawn over."""
        match held_owner(data).bind(lambda owner: addon.log.to_option(self.read(addon, owner[0])).map(lambda locks: (owner[1], locks))):
            case Some((holder, locks)):
                layout.context_pointer_set(addon.identifier(self.owner), data)
                Button(OperatorCall(self.operator, {"key": key}), text="", emboss=False, icon="LOCKED" if key in locks.of(holder) else "UNLOCKED").draw(layout, context, addon)
            case _:
                return

    def row(self, key: str) -> Content:
        """Lock toggle of a key on the drawn holder with its command."""
        return Layout(partial(self.draw_toggle, key), prerequisites=(self.operator,))


# --- [OPERATIONS] -----------------------------------------------------------------------


def held_owner(holder: object) -> Option[tuple[bpy.types.Scene, str]]:
    """Returns the scene of a drawn scene, view layer, or compositor entry with the holder's name, the empty name for the scene itself."""
    match holder:
        case bpy.types.Scene() as scene:
            return Some((scene, ""))
        case bpy.types.ViewLayer(id_data=bpy.types.Scene() as scene, name=name) | bpy.types.SceneCompositorEffect(id_data=bpy.types.Scene() as scene, name=name):
            return Some((scene, name))
        case _:
            return NOTHING


# --- [COMPOSITION] ----------------------------------------------------------------------

SETTING_LOCKS: Final = Locking(key="render_setup_locks")

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Locking", "Locks"]
