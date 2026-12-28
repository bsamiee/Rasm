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
import numpy
import OpenImageIO
from rasm.mahak.grading import Channel, Kind, Light, View
from rasm.mahak.patches import beside, Facts, Frame, Patch, Side, viewed
from rasm.mahak.tasks import gathered

from rasm.mahak.drawing import designed, Drawing, drawn, mapped, Shaders
from rasm.mahak.evidence import Capture, digest, Pictures, Provenance, Route
from rasm.mahak.judges import consulted, Judge, Judged
from rasm.mahak.kits import BLIND, Kit, publish, read
from rasm.mahak.media import capture_views, neighborhoods, Views
from rasm.mahak.record import Grade, grade
from rasm.mahak.subjects import Design, Maps, Subject
from rasm.rasters.analysis.texture import multiples, Texture
from rasm.rasters.color.colorimetry import srgb_eotf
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
    kind: Kind | None
    identifier: str
    judges: Mapping[Judge, tuple[str, anyio.CapacityLimiter]]
    history: tuple[Grade, ...]
    drawing: anyio.CapacityLimiter


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """One source and the native images acquired from it."""

    frames: Views
    identity: str
    provenance: Provenance
    captures: tuple[Capture, ...] = ()
    facts: tuple[Facts, ...] = ()
    omitted: tuple[str, ...] = ()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ACQUISITION]


async def compare(plan: Study, subject: Subject, reference: Subject | None, /) -> Outcome[Grade]:
    """Compares captured and drawn sources using the conditions each can actually supply."""
    sources = {side: item for side, item in ((Side.OURS, subject), (Side.REFERENCE, reference)) if item is not None}
    loose = isinstance(subject.source, Pictures) and subject.source.provenance.route is Route.PICTURE
    kind = plan.kind if loose and plan.kind is not None else subject.kind

    def prepared(item: Subject, /) -> Outcome[Pictures | Drawing]:
        match item.source:
            case Pictures() as source if source.kind is kind or source.provenance.route is Route.PICTURE:
                return Ok(source)
            case Maps() as source if kind is Kind.MATERIAL:
                return mapped(source)
            case Design() as source if plan.shaders is not None and kind is Kind.MATERIAL:
                return designed(source, plan.shaders, item.name)
            case _:
                return Error(Fault.of(Reason.UNMET, subject.name, member=f"a comparable {kind} reference"))

    async def acquire(group: tuple[Pictures | Drawing, ...], /) -> Outcome[Kit]:
        drawings = tuple(source for source in group if isinstance(source, Drawing))
        captures = tuple(capture for source in group if isinstance(source, Pictures) for capture in source.captures)
        domains = tuple(source.bounds for source in drawings if source.bounds is not None)
        bounds = (min(size[0] for size in domains), min(size[1] for size in domains)) if domains else None
        lights = tuple(light for light in View.ARM.shot.lights if light in plan.lights)
        paired = len(drawings) == len(Side) and bool(lights)

        async def exposed(side: Side, source: Pictures | Drawing, /) -> Outcome[Evidence]:
            match source:
                case Pictures():
                    return (await to_thread.run_sync(capture_views, side, source)).map(lambda held: Evidence(frames=held[1], identity=held[0], provenance=source.provenance, captures=source.captures))
                case Drawing():
                    spots = beside(side, min(bounds), max(surface.texel for surface in drawings), plan.seed, lights=(lights * BLIND)[:BLIND], bounds=bounds) if paired and bounds else ()
                    views = (
                        patch
                        for view in plan.views
                        if not captures or any(capture.view is view for capture in captures)
                        for patch in viewed(
                            side,
                            view,
                            plan.seed,
                            pixels=plan.pixels,
                            bounds=bounds,
                            lights=plan.lights.intersection(capture.light for capture in captures if capture.view is view and capture.light is not None) if captures else plan.lights,
                        )
                    )
                    patches = (*spots, *views)
                    folders = await drawn(plan.root, plan.pins, source, patches, plan.drawing)
                    return folders.bind(partial(rendered, source, patches))

        evidence = completed(await gathered(*starmap(exposed, zip(sources, group, strict=True))))
        return await to_thread.run_sync(lambda: evidence.bind(lambda sides: assemble(plan, subject, kind, dict(zip(sources, sides, strict=True)))))

    ready = completed(await gathered(*(to_thread.run_sync(prepared, source) for source in sources.values())))
    kit = await ready.abind(acquire)
    return await kit.abind(partial(judged, plan, subject))


def rendered(source: Drawing, patches: tuple[Patch, ...], folders: tuple[Path, ...], /) -> Outcome[Evidence]:
    """Combines the renderer's account with the actual raster sizes and native map windows."""
    requested = tuple((patch, frame, folder / frame.file) for patch, folder in zip(patches, folders, strict=True) for frame in patch.frames)
    present = {file for _, _, file in requested if file.is_file()}

    def measured(patch: Patch, frame: Frame, file: Path, /) -> Frame:
        spec = OpenImageIO.ImageBuf(str(file)).spec()
        sampled = source.sampled(patch, frame)
        return msgspec.structs.replace(sampled, rows=spec.height, columns=spec.width, resolution=min(spec.width, spec.height, sampled.resolution or 0))

    def produced(facts: tuple[Facts, ...], /) -> Evidence:
        origin = source.provenance
        metadata = {key: ", ".join(sorted({fact.settings[key] for fact in facts if key in fact.settings})) for key in dict.fromkeys(key for fact in facts for key in fact.settings)}
        settings = {
            **origin.settings,
            **metadata,
            **({"source renderer": origin.renderer, "source transform": origin.output_transform} if origin.renderer or origin.output_transform else {}),
            **({"physical scale": "assumed"} if source.maps is not None and source.maps.width is None else {}),
        }
        return Evidence(
            frames=tuple((measured(patch, frame, file), file) for patch, frame, file in requested if file in present),
            omitted=(*(f"missing render {frame.file}" for _, frame, file in requested if file not in present), *dict.fromkeys(item for fact in facts for item in fact.omitted)),
            identity=source.name,
            facts=facts,
            provenance=msgspec.structs.replace(
                origin, renderer=", ".join(dict.fromkeys(fact.renderer for fact in facts)), output_transform=", ".join(dict.fromkeys(fact.output_transform for fact in facts)), settings=settings
            ),
        )

    return completed(RecordFile(path=folder / "facts.json", decoder=msgspec.json.Decoder(Facts)).read() for folder in folders).map(produced)


def assemble(plan: Study, subject: Subject, kind: Kind, sources: Mapping[Side, Evidence], /) -> Outcome[Kit]:
    """Collects native originals and their crops with separate evidence and study identities."""
    origins = {side: source.provenance for side, source in sources.items()}
    facts = tuple(fact for source in sources.values() for fact in source.facts)
    commit = plan.shaders.commit if plan.shaders and isinstance(subject.source, Design) else origins[Side.OURS].revision

    def assembled(groups: tuple[Views, ...], /) -> Outcome[Kit]:
        frames = tuple(msgspec.structs.replace(frame, source=frame.source or sources[frame.side].identity, folder=path.parent.name, content=digest(path)) for group in groups for frame, path in group)
        match len(frames) - len({frame.file for frame in frames}):
            case 0:
                return publish(
                    Kit(
                        subject=subject.name,
                        kind=kind,
                        commit=commit,
                        study=plan.identifier,
                        seed=plan.seed,
                        anchor=subject.anchor,
                        missing=subject.missing,
                        frames=frames,
                        origins=origins,
                        sources={side: source.identity for side, source in sources.items()},
                        captures={side: source.captures for side, source in sources.items() if source.captures},
                        omitted=tuple(item for source in sources.values() for item in source.omitted),
                        faults=tuple(dict.fromkeys(fault for fact in facts for fault in fact.faults)),
                        motion={name: max(fact.motion.get(name, 0.0) for fact in facts) for name in dict.fromkeys(name for fact in facts for name in fact.motion)},
                    )
                )
            case _:
                return Error(Fault.of(Reason.INVALID, subject.name, "multiple captures use the same view, light, place, setting and time"))

    try:
        return completed(neighborhoods(frame, path, plan.seed) for source in sources.values() for frame, path in source.frames).bind(assembled)
    except OSError as error:
        return Error(Fault.of(Reason.UNREADABLE, subject.name, error))


# --- [JUDGMENT]


async def judged(plan: Study, subject: Subject, kit: Kit, /) -> Outcome[Grade]:
    """Releases numerical measurements only after the anonymous judgments are complete."""

    def scored(judges: tuple[Judged, ...], /) -> Outcome[Grade]:
        match statistics(kit):
            case Ok(numbers):
                measures, values = numbers
                return grade(kit, subject.token, subject.families, judges, measures, values, plan.history, at=datetime.now(UTC))
            case Error() as refused:
                return refused

    responses = await consulted(kit, plan.judges)
    return await to_thread.run_sync(responses.bind, scored)


def statistics(kit: Kit, /) -> Outcome[tuple[Mapping[str, float], Mapping[str, float]]]:
    """Measures comparable native material crops across all represented positions."""
    pairs = tuple((own, real) for own, real in kit.matched if kit.kind is Kind.MATERIAL and not kit.faults and own.crop and own.view is None and min(own.resolution or 0, real.resolution or 0) >= 64)

    def texture(frame: Frame, /) -> Outcome[Texture]:
        path = kit.path(frame.file)
        planes = {channel: numpy.load(file) for channel in Channel if (file := path.with_name(f"{channel}.npy")).is_file()}
        match planes:
            case {Channel.COLOR: color}:
                return Ok(Texture.of(color, roughness=planes.get(Channel.ROUGHNESS), height=planes.get(Channel.HEIGHT)))
            case _:
                return read(path).map(lambda codes: Texture.of(srgb_eotf(codes / 255.0)))

    def measured_crops(textures: tuple[Texture, ...], /) -> tuple[Mapping[str, float], Mapping[str, float]]:
        match textures:
            case ():
                return {}, {}
            case _:
                made, real = textures[::2], textures[1::2]
        apart = multiples(made, real)
        own = {"fine detail": [held.fine for held in made], "tone range": [held.tone for held in made], "hue spread": [held.hue for held in made]}
        return {str(measure): value for measure, value in apart.items()}, {name: float(numpy.median(values)) for name, values in own.items()}

    try:
        return completed(texture(frame) for pair in pairs for frame in pair).map(measured_crops)
    except (OSError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, kit.subject, error))


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
