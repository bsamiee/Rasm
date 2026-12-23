"""Apply and restore native render camera settings over their scene scope."""

from collections.abc import Iterable
from contextlib import ExitStack

import bpy
from expression import NOTHING, Ok, Option

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.rna.conditions import Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.records.faults import completed, Outcome
from rasm.scene_editing.cameras.views import render_cameras

# --- [OPERATIONS] -----------------------------------------------------------------------


def camera_type(*accepted: str) -> Setting:
    """Returns condition on scene camera type."""
    return Setting(descriptor=Descriptor(root=bpy.types.Scene, owner=("camera", "data"), prop=bpy.types.Camera.bl_rna.properties["type"]), accepted=accepted)


def required(values: Snapshot, scene: bpy.types.Scene, identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Applies requirements to render cameras, recording earliest prior and final values."""
    return render_cameras(scene).bind(lambda cameras: _recovered(cameras, identity, scope, values)) if values.tree.rows else Ok(None)


def released(identity: Identity, *, scope: Option[ExitStack] = NOTHING) -> Outcome[None]:
    """Restores prior camera values unless later edits changed them."""
    return _recovered(bpy.data.cameras, identity, scope)


def _recovered(cameras: Iterable[bpy.types.Camera], identity: Identity, scope: Option[ExitStack], values: Snapshot | None = None) -> Outcome[None]:
    recovery = Recovery.before_after(identity.manifest.id, "camera_prior")
    with ExitStack() as rollback:
        changes = (
            (
                recovery.reverted(camera, scope=rollback, report=identity.telemetry.faulted)
                if values is None
                else recovery.recorded(camera, ((camera, values),), lambda ends: ends, scope=rollback, report=identity.telemetry.faulted)
            ).map(lambda _: None)
            for camera in cameras
        )
        return retained(completed(changes).map(lambda _: None), rollback, scope)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["camera_type", "released", "required"]
