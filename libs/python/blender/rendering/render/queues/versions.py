"""Version allocation for queued outputs and temporal deliveries."""

from collections.abc import Mapping
import copy
from functools import partial, reduce
from itertools import chain, product, starmap
from pathlib import Path
from types import MappingProxyType
from typing import Self

import bpy
from expression import Error, NOTHING, Ok, Option
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.hashes import content_hash
from rasm.records.iterables import grouped
from rasm.render.paths.templates import OutputPath, Pathed
from rasm.render.queues.plans import JobScope, Plan, scene_of
from rasm.render.view_layers.selection import used
from rasm.render_jobs.outputs import NumberKey, OutputName, TextKey

# --- [TYPES] ----------------------------------------------------------------------------


class VersionReservations(msgspec.Struct, frozen=True, kw_only=True):
    """Next unclaimed takes by output name and fixed template fields."""

    next: Mapping[str, int] = MappingProxyType({})


class _Claim(msgspec.Struct, frozen=True, kw_only=True):
    """What a scope needs of the versions under its output folder: names its paths take without number and date, and the first number free on disk."""

    index: int
    template: tuple[Path, OutputName]
    keys: tuple[str, ...]
    step: int
    free: int

    @classmethod
    def of(cls, index: int, scope: JobScope, scene: bpy.types.Scene, path: OutputPath, /) -> Self:
        """Reads the paths a scope writes, one for each camera and layer its template tells apart."""
        keys, fixed = path.name.keys, path.name.keys - {TextKey.DATE}
        layers = tuple(layer.name for layer in used(scene)) if scope.layer is None else (scope.layer,)
        varied = (tuple((key, name) for name in names) for key, names in ((TextKey.CAMERA, scope.camera.names), (TextKey.LAYER, layers)) if names and key in keys)
        selections = tuple(copy.replace(path.fields, texts={**path.fields.texts, **dict(row)}) for row in product(*varied))
        return cls(
            index=index,
            template=(path.base.resolve(), path.name),
            keys=tuple(content_hash(OutputName, path.name, tuple(sorted((key, value) for key, value in fields.texts.items() if key in fixed))).hex() for fields in selections),
            step=1 + bool(scope.raw_frames),
            free=max(scope.version if scope.version is not None else path.fields.numbers.get(NumberKey.VERSION, 1), path.next_version(scene, selections=selections)),
        )

    def needed(self, held: VersionReservations, /) -> int:
        """Returns the first number nobody took."""
        return max(self.free, *(held.next.get(key, 1) for key in self.keys))


# --- [OPERATIONS] -----------------------------------------------------------------------


def reserved(plan: Plan, pathed: Pathed, *, source: Option[Path] = NOTHING) -> Outcome[Plan]:
    """Gives every scope of a plan its version before any file is written, one number for all that share a template.

    That is the highest one any of them needs, so views rendered together are delivered together. Scopes whose paths would be the same take numbers after it, and a job
    that reads the frames of another takes the one after that job's.

    Returns:
        The plan with its versions, or the faults of a scene, a template or the record of taken numbers.
    """
    day = plan.moment.astimezone().date()

    def claimed(index: int, scope: JobScope) -> Outcome[tuple[_Claim, ...]]:
        def read(scene: bpy.types.Scene, path: OutputPath) -> Outcome[tuple[_Claim, ...]]:
            match NumberKey.VERSION in path.name.keys, scope.raw_frames:
                case True, _:
                    return Ok((_Claim.of(index, scope, scene, path),))
                case _, ():
                    return Ok(())
                case _:
                    return Error(Fault.of(Reason.ABSENT, scene, member="version field in temporal output template"))

        return scene_of(scope.scene).bind(lambda scene: pathed.path(scene, day, source).bind(partial(read, scene))) if scope.raw_source is None else Ok(())

    def numbered(claims: tuple[tuple[_Claim, ...], ...]) -> Outcome[Plan]:
        shared = grouped((claim.template, claim) for held in claims for claim in held)
        return accumulated(starmap(_reserve, ((base, tuple(held)) for (base, _), held in shared.items()))).map(lambda found: _with_versions(plan, dict(chain.from_iterable(found))))

    return (
        Ok(plan.scopes)
        .filter_with(
            lambda scopes: {scope.raw_source for scope in scopes} <= {None, *(index for index, scope in enumerate(scopes) if scope.raw_frames)},
            lambda _: Fault.of(Reason.INVALID, plan, member="temporal producer position"),
        )
        .bind(lambda scopes: accumulated(starmap(claimed, enumerate(scopes))))
        .bind(numbered)
    )


def _reserve(base: Path, claims: tuple[_Claim, ...], /) -> Outcome[tuple[tuple[int, int], ...]]:
    ledger = RecordFile(path=base / "snapshots" / ".versions.json", decoder=msgspec.json.Decoder(VersionReservations))

    def placed(taken: tuple[Mapping[str, int], tuple[int, ...]], claim: _Claim) -> tuple[Mapping[str, int], tuple[int, ...]]:
        """Puts a claim after the ones before it that would write the same paths."""
        ends, offsets = taken
        offset = max((ends.get(key, 0) for key in claim.keys), default=0)
        return {**ends, **dict.fromkeys(claim.keys, offset + claim.step)}, (*offsets, offset)

    initial: tuple[Mapping[str, int], tuple[int, ...]] = ({}, ())
    ends, offsets = reduce(placed, claims, initial)

    def reserve(held: VersionReservations) -> Outcome[VersionReservations]:
        first = max(claim.needed(held) for claim in claims)
        return Ok(VersionReservations(next={**held.next, **{key: first + end for key, end in ends.items()}}))

    key, end = next(iter(ends.items()))
    return ledger.update(reserve, initial=VersionReservations()).map(lambda update: tuple((claim.index, update.after.next[key] - end + offset) for claim, offset in zip(claims, offsets, strict=True)))


def _with_versions(plan: Plan, versions: Mapping[int, int], /) -> Plan:
    def numbered(index: int, scope: JobScope) -> JobScope:
        source = index if scope.raw_source is None else scope.raw_source
        return copy.replace(scope, version=versions[source] + (source != index)) if source in versions else scope

    return copy.replace(plan, scopes=tuple(starmap(numbered, enumerate(plan.scopes))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
