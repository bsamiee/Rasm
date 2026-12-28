"""Scene and camera member snapshots held while compositor entries are installed."""

from collections.abc import Callable
from contextlib import ExitStack

import bpy
from expression import NOTHING, Ok, Option, Some
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier
from rasm.records.transactions import commit
from rasm.scene_editing.cameras import settings

# --- [TYPES] ----------------------------------------------------------------------------

type Held = Snapshot | tuple[Snapshot, Snapshot, int]


class Holds(msgspec.Struct, frozen=True, kw_only=True):
    """Scene and camera values held while an entry exists, the scene values stated or derived from the scene, the prior scene values restored once the last entry goes."""

    scene: Snapshot | Callable[[bpy.types.Scene], Outcome[Snapshot]] = Snapshot.of(bpy.types.Scene, {})
    cameras: Snapshot = Snapshot.of(bpy.types.Camera, {})

    def held(self, scene: bpy.types.Scene, /) -> Outcome[Snapshot]:
        """Returns the scene values held over `scene`, stated or derived."""
        return Ok(self.scene) if isinstance(self.scene, Snapshot) else self.scene(scene)


# --- [OPERATIONS] -----------------------------------------------------------------------


def holding(identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[RecordProperty[dict[Identifier, Held]], Option[dict[Identifier, Held]]]]:
    """Scene hold receipts, including prior-only receipts saved by earlier versions."""
    store = RecordProperty.of(identity.manifest.id, "held", msgspec.msgpack.Decoder(dict[Identifier, Held]))
    return store.read(scene).map(lambda values: (store, values))


def hold(identity: Identity, scene: bpy.types.Scene, key: Identifier, holds: Holds, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Installs scene and camera requirements with reversible writes under the caller's placement scope."""

    def applied(store: RecordProperty[dict[Identifier, Held]], stored: Option[dict[Identifier, Held]]) -> Outcome[None]:
        previous = stored.default_value({})
        position = 1 + max((receipt[2] for receipt in previous.values() if not isinstance(receipt, Snapshot)), default=0)
        with ExitStack() as rollback:

            def changed(wanted: Snapshot) -> Outcome[None]:
                selection = Some(wanted.selection(scene))

                def written(prior: Snapshot) -> Outcome[None]:
                    rollback.callback(lambda: identity.telemetry.faulted(prior.apply(scene).outcome))
                    rollback.callback(lambda: identity.telemetry.faulted(stored.map(lambda value: store.write(scene, value)).default_with(lambda: store.remove(scene).map(lambda _: None))))
                    return (
                        wanted
                        .apply(scene)
                        .outcome.bind(lambda _: Snapshot.capture(scene, selection, inactive=True))
                        .bind(lambda values: store.write(scene, previous | {key: (prior, values, position)}))
                    )

                return Snapshot.capture(scene, selection, inactive=True).bind(written)

            scene_values = Ok(None) if key in previous else holds.held(scene).bind(changed)
            return commit(scene_values.bind(lambda _: settings.required(holds.cameras, scene, identity, scope=Some(rollback))), rollback, scope)

    return Ok(None) if holds == Holds() else holding(identity, scene).bind(lambda pair: applied(*pair))


def release(identity: Identity, scene: bpy.types.Scene, key: Identifier, /, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Releases a scene hold, carrying prior values into later owners and preserving subsequent edits."""

    def values(snapshot: Snapshot) -> dict[RnaPath, Value]:
        return {(*path, *member): value for path, owner in snapshot.tree.rows for member, value in owner.rows}

    def removed(store: RecordProperty[dict[Identifier, Held]], receipts: dict[Identifier, Held], held: Held) -> Outcome[None]:
        prior, installed, position = (held, None, 0) if isinstance(held, Snapshot) else held
        before = values(prior)
        after = values(installed) if installed is not None else {}
        remaining = {owner: receipt for owner, receipt in receipts.items() if owner != key}
        later = tuple(
            (owner, receipt, values(receipt[0]))
            for owner, receipt in sorted(remaining.items(), key=lambda item: 0 if isinstance(item[1], Snapshot) else item[1][2])
            if not isinstance(receipt, Snapshot) and receipt[2] > position
        )
        successors = {path: owner for owner, _, held_before in reversed(later) for path in held_before if path in before}
        updated: dict[Identifier, Held] = remaining | {
            owner: (
                Snapshot.of(bpy.types.Scene, held_before | {path: before[path] for path in held_before if successors.get(path) == owner and held_before[path] == after.get(path, held_before[path])}),
                receipt[1],
                receipt[2],
            )
            for owner, receipt, held_before in later
        }

        def restored(current: Snapshot) -> Outcome[None]:
            actual = values(current)
            change = Snapshot.of(
                bpy.types.Scene, {path: value for path, value in before.items() if path not in successors and (installed is None or (path in after and path in actual and actual[path] == after[path]))}
            )
            with ExitStack() as rollback:
                rollback.callback(lambda: identity.telemetry.faulted(current.apply(scene).outcome))
                rollback.callback(lambda: identity.telemetry.faulted(store.write(scene, receipts)))
                return commit(change.apply(scene).outcome.bind(lambda _: store.write(scene, updated)), rollback, scope)

        return Snapshot.capture(scene, Some(prior.selection(scene)), inactive=True).bind(restored)

    return holding(identity, scene).bind(lambda pair: pair[1].map(lambda receipts: removed(pair[0], receipts, receipts[key]) if key in receipts else Ok(None)).default_value(Ok(None)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Holds"]
