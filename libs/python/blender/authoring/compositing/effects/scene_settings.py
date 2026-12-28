"""Scene and camera settings effects hold while they are in use, given back once the last of them is gone."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from itertools import starmap

import bpy
from expression import Ok, Some
import msgspec

from rasm.datablocks.rna.values import Value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.transactions import commit, unwrap
from rasm.render.cameras import views

# --- [TYPES] ----------------------------------------------------------------------------


class Holds(msgspec.Struct, frozen=True, kw_only=True):
    """Settings an effect needs on its scene and on the cameras that scene renders, stated or read from the scene."""

    scene: Snapshot | Callable[[bpy.types.Scene], Outcome[Snapshot]] = Snapshot.of(bpy.types.Scene, {})
    cameras: Snapshot = Snapshot.of(bpy.types.Camera, {})

    def needed(self, scene: bpy.types.Scene, /) -> Outcome[Snapshot]:
        """Returns the scene settings the effect needs."""
        return Ok(self.scene) if isinstance(self.scene, Snapshot) else self.scene(scene)


class HeldSetting(msgspec.Struct, frozen=True, kw_only=True):
    """Setting effects hold: what they asked for, and what the scene held before and after the write."""

    path: str
    wanted: Value
    before: Value
    after: Value


# --- [OPERATIONS] -----------------------------------------------------------------------


def hold_settings(scene: bpy.types.Scene, namespace: str, holds: Iterable[Holds], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Brings the settings held on a scene to what the effects in use need.

    A setting nothing needs anymore returns to its earlier value. One a person changed meanwhile stays as they left it, held or not.

    Returns:
        Whether a setting changed.
    """
    store = RecordProperty.of(namespace, "held_settings", msgspec.msgpack.Decoder(tuple[HeldSetting, ...]))

    def read(paths: Iterable[str]) -> Outcome[dict[str, Value]]:
        return Snapshot.capture(scene, Some(Snapshot.of(bpy.types.Scene, dict.fromkeys(paths, None)).selection(scene)), inactive=True).map(lambda held: held.values)

    def stored(held: tuple[HeldSetting, ...]) -> Outcome[None]:
        return store.write(scene, held) if held else store.remove(scene).map(lambda _: None)

    def settled(needs: tuple[Snapshot, ...], prior: tuple[HeldSetting, ...]) -> Outcome[bool]:
        wanted = {path: value for need in needs for path, value in need.values.items()}
        held = {setting.path: setting for setting in prior}

        def write(live: dict[str, Value]) -> Outcome[bool]:
            untouched = frozenset(path for path, setting in held.items() if live.get(path) == setting.after)
            returned = {path: setting.before for path, setting in held.items() if path not in wanted and path in untouched}
            asked = {path: value for path, value in wanted.items() if path in live and (path not in held or (held[path].wanted != value and path in untouched))}
            if not returned and not asked and held.keys() <= wanted.keys():
                return Ok(False)

            def kept(after: dict[str, Value]) -> tuple[HeldSetting, ...]:
                fresh = (HeldSetting(path=path, wanted=value, before=held[path].before if path in held else live[path], after=after[path]) for path, value in asked.items())
                return (*fresh, *(setting for path, setting in held.items() if path in wanted and path not in asked))

            with ExitStack() as rollback:
                rollback.callback(lambda: unwrap(combined(Snapshot.of(bpy.types.Scene, live).apply(scene).outcome, stored(prior)).map(lambda *_: None)))
                written = Snapshot.of(bpy.types.Scene, returned | asked).apply(scene).outcome
                return commit(written.bind(lambda _: read(asked)).bind(lambda after: stored(kept(after))).map(lambda _: True), rollback, scope)

        return read((*held, *wanted)).bind(write) if held or wanted else Ok(False)

    needs = accumulated(hold.needed(scene) for hold in holds)
    return combined(needs, store.read(scene).map(lambda found: found.default_value(()))).bind(settled)


def hold_cameras(namespace: str, holds: Mapping[bpy.types.Scene, Iterable[Holds]], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Brings the settings held on cameras to what the effects of every scene need, all together, as scenes share cameras.

    Returns:
        Whether the needs changed.
    """
    store = RecordProperty.of(namespace, "held_cameras", msgspec.msgpack.Decoder(Snapshot))
    needs = {scene: Snapshot.of(bpy.types.Camera, {path: value for hold in held for path, value in hold.cameras.values.items()}) for scene, held in holds.items()}

    def stored(scene: bpy.types.Scene, need: Snapshot | None) -> Outcome[None]:
        return store.remove(scene).map(lambda _: None) if need is None or not need.tree.rows else store.write(scene, need)

    def applied(prior: tuple[Snapshot | None, ...]) -> Outcome[bool]:
        if all((need.tree.rows == () and held is None) or need == held for need, held in zip(needs.values(), prior, strict=True)):
            return Ok(False)
        with ExitStack() as rollback:
            rollback.callback(lambda: unwrap(accumulated(starmap(stored, zip(needs, prior, strict=True)))))
            required = views.released(namespace, scope=rollback).bind(lambda _: accumulated(views.required(need, scene, namespace, scope=rollback) for scene, need in needs.items()))
            return commit(required.bind(lambda _: accumulated(starmap(stored, needs.items()))).map(lambda _: True), rollback, scope)

    return accumulated(store.read(scene).map(lambda found: found.to_optional()) for scene in needs).bind(applied)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Holds"]
