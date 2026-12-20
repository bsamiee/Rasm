"""Apply and restore native render camera settings over their scene scope."""

from collections.abc import Iterable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import NOTHING, Ok, Option, Some

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.ids.blocks import retained
from rasm.datablocks.rna.conditions import Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.records.faults import accumulated, Outcome
from rasm.scene_editing.cameras.views import render_cameras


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

        def edited(camera: bpy.types.Camera, prior: Option[BeforeAfter]) -> Outcome[None]:
            def applied(previous: Snapshot) -> Outcome[None]:
                rollback.callback(lambda: identity.telemetry.faulted(previous.apply(camera).outcome))
                rollback.callback(restore_receipt)
                return change().map(lambda _: None)

            def restore_receipt() -> None:
                identity.telemetry.faulted(prior.map(partial(recovery.stored.write, camera)).default_with(lambda: recovery.stored.removed(camera).map(lambda _: None)))

            match values, prior:
                case Snapshot() as wanted, _:
                    selection = wanted.selection(camera)
                    change = partial(recovery.recorded, camera, ((camera, wanted),), lambda ends: ends)
                case None, Some(receipt):
                    selection = tuple(
                        descriptor
                        for _, owner in receipt.before.rows
                        for name, ((root, path), _) in owner.rows
                        if root == camera
                        for descriptor in Descriptor.resolve(camera, (*path, *name), bpy.types.Property).to_option().to_list()
                    )
                    change = partial(recovery.reverted, camera)
                case _:
                    return Ok(None)
            return Snapshot.capture(camera, Some(selection), inactive=True).bind(applied)

        return retained(accumulated(recovery.stored.read(camera).bind(lambda prior: edited(camera, prior)) for camera in cameras).map(lambda _: None), rollback, scope)


__all__ = ["camera_type", "released", "required"]
