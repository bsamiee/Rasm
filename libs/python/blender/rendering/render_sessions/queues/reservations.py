"""Version allocation for queued outputs and temporal deliveries."""

from collections.abc import Mapping
import copy
from functools import partial
from itertools import product
from pathlib import Path
from types import MappingProxyType

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import portalocker

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.render_jobs.outputs import NumberKey, OutputName, TextKey
from rasm.render_jobs.queues.leases import leased
from rasm.render_outputs.paths.templates import OutputPath, Pathed
from rasm.render_outputs.view_layers.selection import used
from rasm.render_sessions.queues.plans import cameras_of, JobScope, Plan, scene_of

# --- [TYPES] ----------------------------------------------------------------------------


class VersionReservations(msgspec.Struct, frozen=True, kw_only=True):
    """Next unclaimed takes by output name and fixed template fields."""

    next: Mapping[str, int] = MappingProxyType({})


# --- [OPERATIONS] -----------------------------------------------------------------------


def reserved(plan: Plan, pathed: Pathed, *, source: Option[Path] = NOTHING) -> Outcome[Plan]:
    """Reserves each queued take and its temporal companion before writing snapshots."""
    day = plan.moment.astimezone().date()

    def claimed(scope: JobScope, scene: bpy.types.Scene, path: OutputPath) -> Outcome[Option[int]]:
        keys = path.name.keys

        def written_ledger(ledger: RecordFile[VersionReservations], found: VersionReservations) -> Outcome[Option[int]]:
            fixed = keys - {TextKey.DATE}
            layers = tuple(layer.name for layer in used(scene)) if scope.layer is None else (scope.layer,)
            varied = (tuple((key, name) for name in names) for key, names in ((TextKey.CAMERA, cameras_of(scope.camera)), (TextKey.LAYER, layers)) if names and key in keys)
            selections = tuple(copy.replace(path.fields, texts={**path.fields.texts, **dict(row)}) for row in product(*varied))
            ledger_keys = tuple(content_hash(OutputName, path.name, tuple(sorted((key, value) for key, value in fields.texts.items() if key in fixed))).hex() for fields in selections)
            floor = scope.version if scope.version is not None else path.fields.numbers.get(NumberKey.VERSION, 1)
            version = max(floor, path.next_version(scene, selections=selections), *(found.next.get(key, 1) for key in ledger_keys))
            return ledger.written(VersionReservations(next={**found.next, **dict.fromkeys(ledger_keys, version + 1 + bool(scope.raw_frames))})).map(lambda _: Some(version))

        match NumberKey.VERSION in keys, scope.raw_frames:
            case True, _:
                ledger = RecordFile(path=path.base.resolve() / "snapshots" / ".versions.json", decoder=msgspec.json.Decoder(VersionReservations))
                return leased(
                    ledger.path.with_suffix(".lock"),
                    lambda: ledger.found().map(lambda held: held.default_with(VersionReservations)).bind(partial(written_ledger, ledger)),
                    flags=portalocker.LockFlags.EXCLUSIVE,
                )
            case _, ():
                return Ok(NOTHING)
            case _:
                return Error(Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))

    return (
        Ok(plan.scopes)
        .filter_with(
            lambda scopes: {scope.raw_source for scope in scopes} <= {None, *(index for index, scope in enumerate(scopes) if scope.raw_frames)},
            lambda _: Fault.of(Reason.INVALID, plan, member="temporal producer position"),
        )
        .bind(
            lambda scopes: accumulated(
                scene_of(scope.scene).bind(lambda scene: pathed.path(scene, day, source).bind(partial(claimed, scope, scene))) if scope.raw_source is None else Ok(NOTHING) for scope in scopes
            )
        )
        .map(
            lambda takes: copy.replace(
                plan,
                scopes=tuple(
                    takes[source].map(lambda take: copy.replace(scope, version=take + (source != index))).default_value(scope)
                    for index, scope in enumerate(plan.scopes)
                    for source in (index if scope.raw_source is None else scope.raw_source,)
                ),
            )
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
