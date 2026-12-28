"""Scene and camera settings effects hold while they are in use, given back once the last of them is gone."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack

import bpy
from expression import Ok, Option
import msgspec

from rasm.datablocks.rna.paths import joined
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.iterables import grouped
from rasm.records.transactions import commit
from rasm.render.cameras.views import render_cameras

# --- [TYPES] ----------------------------------------------------------------------------


class Holds(msgspec.Struct, frozen=True, kw_only=True):
    """Settings an effect needs on its scene and on the cameras that scene renders, stated or read from the scene."""

    scene: Snapshot | Callable[[bpy.types.Scene], Outcome[Snapshot]] = Snapshot.of(bpy.types.Scene, {})
    cameras: Snapshot = Snapshot.of(bpy.types.Camera, {})

    def needed(self, scene: bpy.types.Scene, /) -> Outcome[Snapshot]:
        """Returns the scene settings the effect needs."""
        return Ok(self.scene) if isinstance(self.scene, Snapshot) else self.scene(scene)


class Asked(msgspec.Struct, frozen=True, kw_only=True):
    """What the effects in use asked for by data-block and path, and which of it a person has changed since."""

    values: tuple[tuple[bpy.types.ID | None, str, Value], ...] = ()
    left: tuple[tuple[bpy.types.ID | None, str], ...] = ()


# --- [OPERATIONS] -----------------------------------------------------------------------


def hold_settings(scene: bpy.types.Scene, namespace: str, holds: Iterable[Holds], /, *, scope: ExitStack | None = None) -> Outcome[bool]:
    """Brings the settings held on a scene and the cameras it renders to what the effects in use need.

    A setting nothing needs anymore returns to its earlier value, or to what another tool or scene still holds it at. One a person changed meanwhile stays as they left it, held or not.

    Returns:
        Whether the needs changed.
    """
    edit, held = RevertibleEdit.of(namespace, "held_settings", Asked), tuple(holds)

    def settled(needs: tuple[Snapshot, ...], cameras: tuple[bpy.types.Camera, ...], found: Option[Asked]) -> Outcome[bool]:
        prior = found.default_with(Asked)
        earlier = {(block, path): value for block, path, value in prior.values}
        owners = ((scene, needs), *((camera, tuple(hold.cameras for hold in held)) for camera in cameras))
        wanted = {(owner, path): value for owner, snapshots in owners for snapshot in snapshots for path, value in snapshot.values.items()}
        if wanted == earlier:
            return Ok(False)

        def asked(report: WriteReport | None) -> Outcome[WriteReport]:
            changed = frozenset(() if report is None else report.kept)
            left = tuple(at for at, value in wanted.items() if earlier.get(at) == value and (at in prior.left or joined(repr(at[0]), at[1]) in changed))
            rows = grouped((owner, (path, value)) for (owner, path), value in wanted.items() if (owner, path) not in left)
            writes = ((owner, Snapshot.of(type(owner), dict(values))) for owner, values in rows.items())
            detail = Asked(values=tuple((*at, value) for at, value in wanted.items()), left=left)
            return edit.apply(scene, writes, detail=detail, scope=rollback) if wanted else Ok(WriteReport())

        with ExitStack() as rollback:
            return commit(edit.revert(scene, scope=rollback).bind(asked).map(lambda _: True), rollback, scope)

    cameras = render_cameras(scene) if any(hold.cameras.values for hold in held) else Ok(())
    return combined(accumulated(hold.needed(scene) for hold in held), cameras, edit.detail(scene)).bind(settled)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Holds"]
