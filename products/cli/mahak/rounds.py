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
import OpenImageIO

from rasm.mahak.comparisons.comparison import assembled, Comparison
from rasm.mahak.comparisons.pictures import acquired
from rasm.mahak.drawing import CACHE, designed, Drawing, drawn, mapped, Shaders
from rasm.mahak.judges import consulted, Judge, Judged
from rasm.mahak.record import Grade, grade
from rasm.mahak.rendering.drawings import Report
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.captures import Captures, Evidence, Scale
from rasm.mahak.subjects.catalog import Subject
from rasm.mahak.subjects.designs import Design
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.tasks import gathered
from rasm.mahak.views.frames import Frame, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import View
from rasm.mahak.views.windows import planned, Window
from rasm.records.faults import completed, Fault, Outcome, Reason
from rasm.records.files import RecordFile

# --- [TYPES] ----------------------------------------------------------------------------


class Study(msgspec.Struct, frozen=True, kw_only=True):
    """The study settings and acquisition resources shared by its comparisons."""

    root: Path
    pins: tuple[Path, ...]
    shaders: Shaders | None
    views: tuple[View, ...]
    lights: frozenset[Light]
    pixels: int | None
    seed: int
    identifier: str
    judges: Mapping[Judge, tuple[str, anyio.CapacityLimiter]]
    history: tuple[Grade, ...]
    drawing: anyio.CapacityLimiter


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
                    folders = await drawn(plan.root, plan.pins, source, windows, plan.drawing)
                    return folders.bind(partial(rendered, source, windows))

        evidence = completed(await gathered(*starmap(exposed, zip(sources, group, strict=True))))
        return await to_thread.run_sync(
            lambda: evidence.bind(
                lambda sides: assembled(subject.name, kind, plan.identifier, plan.seed, dict(zip(sources, sides, strict=True)), cache=CACHE, anchor=subject.anchor, missing=subject.missing)
            )
        )

    ready = completed(await gathered(*(to_thread.run_sync(prepared, source) for source in sources.values())))
    kit = await ready.abind(acquire)
    return await kit.abind(partial(judged, plan, subject))


def rendered(source: Drawing, windows: tuple[Window, ...], folders: tuple[Path, ...], /) -> Outcome[Evidence]:
    """Combines the renderer's account with the actual raster sizes and native map windows."""
    requested = tuple((window, frame, folder / frame.file) for window, folder in zip(windows, folders, strict=True) for frame in window.frames)
    present = {file for _, _, file in requested if file.is_file()}

    def measured(window: Window, frame: Frame, file: Path, /) -> Frame:
        spec = OpenImageIO.ImageBuf(str(file)).spec()
        sampled = source.sampled(window, frame)
        return msgspec.structs.replace(sampled, rows=spec.height, columns=spec.width, resolution=min(spec.width, spec.height, sampled.resolution or 0))

    def produced(facts: tuple[Report, ...], /) -> Evidence:
        origin = source.provenance
        metadata = {key: ", ".join(sorted({fact.settings[key] for fact in facts if key in fact.settings})) for key in dict.fromkeys(key for fact in facts for key in fact.settings)}
        settings = {**origin.settings, **metadata, **({"source renderer": origin.renderer, "source transform": origin.output_transform} if origin.renderer or origin.output_transform else {})}
        return Evidence(
            frames=tuple((measured(window, frame, file), file) for window, frame, file in requested if file in present),
            omitted=(*(f"missing render {frame.file}" for _, frame, file in requested if file not in present), *dict.fromkeys(item for fact in facts for item in fact.omitted)),
            identity=source.name,
            faults=tuple(dict.fromkeys(fault for fact in facts for fault in fact.faults)),
            motion={name: max(fact.motion.get(name, 0.0) for fact in facts) for name in dict.fromkeys(name for fact in facts for name in fact.motion)},
            provenance=msgspec.structs.replace(
                origin,
                scale=Scale.ASSUMED if source.maps is not None and source.maps.width is None else origin.scale,
                renderer=", ".join(dict.fromkeys(fact.renderer for fact in facts)),
                output_transform=", ".join(dict.fromkeys(fact.output_transform for fact in facts)),
                settings=settings,
            ),
        )

    return completed(RecordFile(path=folder / "facts.json", decoder=msgspec.json.Decoder(Report)).read() for folder in folders).map(produced)


# --- [JUDGMENT]


async def judged(plan: Study, subject: Subject, kit: Comparison, /) -> Outcome[Grade]:
    """Releases numerical measurements only after the anonymous judgments are complete."""

    def scored(judges: tuple[Judged, ...], /) -> Outcome[Grade]:
        match kit.measured():
            case Ok(numbers):
                measures, values = numbers
                return grade(kit, subject.word, subject.families, judges, measures, values, at=datetime.now(UTC))
            case Error() as refused:
                return refused

    responses = await consulted(kit, plan.judges)
    return await to_thread.run_sync(responses.bind, scored)
