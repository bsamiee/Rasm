"""Scene and camera member snapshots held while compositor entries are installed."""

from collections.abc import Callable

import bpy
from expression import Ok, Some
import msgspec

from rasm.records.faults import Outcome

from ...data.lifecycle.identity import Identity, Key
from ...data.rna.snapshots import Snapshot
from ...scene import cameras
from ...settings.storage import Stored

# --- [MODELS] ---------------------------------------------------------------------------


class Holds(msgspec.Struct, frozen=True, kw_only=True):
    """Scene and camera values held while an entry exists, the scene values stated or derived from the scene, the prior scene values restored once the last entry goes."""

    scene: Snapshot | Callable[[bpy.types.Scene], Outcome[Snapshot]] = Snapshot.of(bpy.types.Scene, {})
    cameras: Snapshot = Snapshot.of(bpy.types.Camera, {})

    def held(self, scene: bpy.types.Scene, /) -> Outcome[Snapshot]:
        """Returns the scene values held over `scene`, stated or derived."""
        return Ok(self.scene) if isinstance(self.scene, Snapshot) else self.scene(scene)


# --- [OPERATIONS] -----------------------------------------------------------------------


def holding(identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[Stored[dict[Key, Snapshot]], dict[Key, Snapshot]]]:
    """Store of the scene values each holding effect captured before its first entry, by effect key."""
    store = Stored.keyed(identity, "held", msgspec.msgpack.Decoder(dict[Key, Snapshot]))
    return store.read(scene).map(lambda values: (store, values.default_value({})))


def hold(identity: Identity, scene: bpy.types.Scene, key: Key, holds: Holds) -> Outcome[None]:
    """Captures the scene members an effect's holds assign and applies its scene holds once, then applies its camera holds."""

    def applied(store: Stored[dict[Key, Snapshot]], values: dict[Key, Snapshot]) -> Outcome[None]:
        return (
            Ok(None)
            if key in values
            else holds.held(scene).bind(
                lambda wanted: Snapshot.capture(scene, Some(wanted.selection(scene))).bind(lambda prior: store.write(scene, values | {key: prior})).bind(lambda _: wanted.apply(scene).outcome)
            )
        ).bind(lambda _: cameras.required(holds.cameras, scene, identity))

    return Ok(None) if holds == Holds() else holding(identity, scene).bind(lambda pair: applied(*pair))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["Holds", "hold", "holding"]
