"""Apply and restore native render camera settings over their scene scope."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack

import bpy
from expression import Ok

from rasm.datablocks.rna.conditions import Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.records.faults import completed, Fault, Outcome
from rasm.records.transactions import unwrap
from rasm.render.cameras.views import render_cameras

# --- [OPERATIONS] -----------------------------------------------------------------------


def camera_type(*accepted: str) -> Equals:
    """Returns condition on scene camera type."""
    return Equals(descriptor=Descriptor(root=bpy.types.Scene, owner=("camera", "data"), prop=bpy.types.Camera.bl_rna.properties["type"]), accepted=accepted)


def required(values: Snapshot, scene: bpy.types.Scene, namespace: str, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], None] = unwrap) -> Outcome[None]:
    """Writes values to every camera a scene renders through, keeping what each held before the first write.

    With a scope, the undo steps stay there and `report` receives those Blender refuses.

    Returns:
        Nothing, or the faults of a failed write with those of undoing it.
    """
    return render_cameras(scene).bind(lambda cameras: _recovered(cameras, namespace, scope, report, values)) if values.tree.rows else Ok(None)


def released(namespace: str, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], None] = unwrap) -> Outcome[None]:
    """Gives every camera its prior values back, apart from those edited since. `scope` and `report` work as in `required`."""
    return _recovered(bpy.data.cameras, namespace, scope, report)


def _recovered(cameras: Iterable[bpy.types.Camera], namespace: str, scope: ExitStack | None, report: Callable[[Outcome[None]], None], values: Snapshot | None = None) -> Outcome[None]:
    recovery = Recovery.before_after(namespace, "camera_prior")
    refused: list[Fault] = []

    def written(camera: bpy.types.Camera, held: ExitStack, reported: Callable[[Outcome[None]], None]) -> Outcome[None]:
        done = recovery.reverted(camera, scope=held, report=reported) if values is None else recovery.recorded(camera, ((camera, values),), lambda ends: ends, scope=held, report=reported)
        return done.map(lambda _: None)

    with ExitStack() as rollback:
        held, reported = (rollback, lambda answer: refused.extend(answer.swap().default_value(()))) if scope is None else (scope, report)
        done = completed(written(camera, held, reported) for camera in cameras).map(lambda _: None)
        if done.is_ok():
            rollback.pop_all()
    return done.map_error(lambda faults: (faults[0], *faults[1:], *refused))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["camera_type", "released", "required"]
