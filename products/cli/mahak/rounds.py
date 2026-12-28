"""Runs captured or drawn evidence through one comparison pipeline."""

from collections.abc import Mapping
from datetime import datetime, UTC
from functools import partial
from itertools import starmap
from pathlib import Path

import anyio
from anyio import to_thread
from expression import Error, Ok
import msgspec

from rasm.mahak.comparisons.comparison import assembled, Comparison
from rasm.mahak.comparisons.measurements import measured
from rasm.mahak.comparisons.pictures import acquired
from rasm.mahak.judges import consulted, Judge, Judged
from rasm.mahak.record import Grade, grade
from rasm.mahak.rendering.drawings import Drawing, mapped
from rasm.mahak.rendering.shaders import designed, Shaders
from rasm.mahak.rendering.workers import Renderer
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Captures, Evidence
from rasm.mahak.subjects.catalog import Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.mahak.views.windows import planned
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class Study(msgspec.Struct, frozen=True, kw_only=True):
    """The study settings and acquisition resources shared by its comparisons."""

    shaders: Shaders | None
    views: tuple[View, ...]
    lights: frozenset[Light]
    pixels: int | None
    seed: int
    identifier: str
    judges: Mapping[Judge, tuple[str, anyio.CapacityLimiter]]
    history: tuple[Grade, ...]
    cache: Path
    renderer: Renderer | None


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ACQUISITION]


async def compare(plan: Study, subject: Subject, reference: Subject | None, /) -> Outcome[Grade]:
    """Compares captured and drawn sources using the conditions each can actually supply."""
    sources = {side: item for side, item in ((Side.CANDIDATE, subject), (Side.REFERENCE, reference)) if item is not None}
    stated = dict.fromkeys(item.medium for item in sources.values() if item.medium is not None)
    match tuple(stated):
        case (medium,):
            kind = medium
        case ():
            return Error(Fault.of(Reason.UNMET, subject.name, member=f"--medium, one of {', '.join(Medium)}"))
        case several:
            return Error(Fault.of(Reason.INVALID, subject.name, f"One side is {several[0]} and the other {several[1]}"))

    def prepared(item: Subject, /) -> Outcome[Captures | Drawing]:
        match item.source:
            case Captures() as source:
                return Ok(source)
            case Maps() as source if kind is Medium.MATERIAL:
                return mapped(source)
            case Design() as source if plan.shaders is not None and kind is Medium.MATERIAL:
                return designed(source, plan.shaders, item.name)
            case _:
                return Error(Fault.of(Reason.UNMET, subject.name, member=f"a comparable {kind} reference"))

    async def acquire(group: tuple[Captures | Drawing, ...], /) -> Outcome[Comparison]:
        drawings = tuple(source for source in group if isinstance(source, Drawing))
        domains = tuple(source.bounds for source in drawings if source.bounds is not None)
        bounds = (min(size[0] for size in domains), min(size[1] for size in domains)) if domains else None
        paired = len(drawings) == len(Side)
        shots = {side: await to_thread.run_sync(acquired, side, source) for side, source in zip(sources, group, strict=True) if isinstance(source, Captures)}

        async def exposed(side: Side, source: Captures | Drawing, /) -> Outcome[Evidence]:
            match source:
                case Captures():
                    return shots[side]
                case Drawing() if plan.renderer is None:
                    return Error(Fault.of(Reason.UNMET, subject.name, member="a place to draw"))
                case Drawing():
                    windows = planned(
                        side,
                        plan.views,
                        plan.seed,
                        lights=plan.lights,
                        bounds=bounds,
                        texel=max(surface.texel for surface in drawings) if paired else 0.0,
                        pixels=plan.pixels,
                        opposite=(frame for held in shots.values() if isinstance(held, Ok) for frame, _ in held.ok.frames),
                    )
                    return await plan.renderer.drawn(source, windows)

        evidence = completed(await gathered(*starmap(exposed, zip(sources, group, strict=True))))
        return await to_thread.run_sync(
            lambda: evidence.bind(
                lambda sides: assembled(subject.name, kind, plan.identifier, plan.seed, dict(zip(sources, sides, strict=True)), cache=plan.cache, anchor=subject.anchor, missing=subject.missing)
            )
        )

    ready = completed(await gathered(*(to_thread.run_sync(prepared, source) for source in sources.values())))
    kit = await ready.abind(acquire)
    return await kit.abind(partial(judged, plan, subject))


# --- [JUDGMENT]


async def judged(plan: Study, subject: Subject, kit: Comparison, /) -> Outcome[Grade]:
    """Releases numerical measurements only after the anonymous judgments are complete."""

    def scored(judges: tuple[Judged, ...], /) -> Outcome[Grade]:
        match measured(kit):
            case Ok(numbers):
                measures, values = numbers
                return grade(kit, subject.word, subject.families, judges, measures, values, at=datetime.now(UTC))
            case Error() as refused:
                return refused

    responses = await consulted(kit, plan.judges)
    return await to_thread.run_sync(responses.bind, scored)
