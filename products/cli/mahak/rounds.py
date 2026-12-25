"""Rounds: one subject drawn, told apart blind while the rest of it is drawn, searched view by view, measured and graded."""

from collections.abc import Iterator, Mapping, Sequence
from datetime import datetime, UTC
from fractions import Fraction
from functools import partial
import math
from pathlib import Path
import subprocess
from typing import Final

import anyio
from anyio import to_thread
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.mahak.drawing import designed, Drawing, drawn, mapped, measured, Shaders
from rasm.mahak.grading import CROP, Kind, Light, STILL, View
from rasm.mahak.judges import Blind, blinded, Judge, Judged, searched
from rasm.mahak.kits import BLIND, CACHE, Codes, digest, Kit, laid, read, written
from rasm.mahak.patches import beside, Facts, Frame, moments, MOMENTS, Patch, READER, Relief, Side, spotted, viewed
from rasm.mahak.record import decided, Grade
from rasm.mahak.subjects import Design, Maps, Pictures, Source, Subject
from rasm.mahak.tasks import both, gathered
from rasm.rasters.analysis.texture import multiples, Texture
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf, xyz_to_oklab
from rasm.records.faults import completed, Fault, Faults, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

MEASURED: Final = 4

# --- [TYPES] ----------------------------------------------------------------------------


class Studio(msgspec.Struct, frozen=True, kw_only=True):
    """What every round of a run shares: the checkout, the shaders it draws, how it draws them and who judges."""

    root: Path
    shaders: Shaders
    views: tuple[View, ...]
    lights: frozenset[Light]
    pixels: int | None
    seed: int
    kind: Kind | None
    judges: Mapping[Judge, anyio.CapacityLimiter]
    strays: Mapping[Judge, float]
    drawing: anyio.CapacityLimiter


# --- [OPERATIONS] -----------------------------------------------------------------------


async def rounded(studio: Studio, subject: Subject, reference: Source | None, /) -> Outcome[Grade]:
    """Grades one subject beside the real thing."""
    match subject.source, reference:
        case Pictures() as made, (Pictures() | None) as real:
            sides = {Side.OURS: made, **({Side.REFERENCE: real} if real is not None else {})}
            cut = await gathered(*(to_thread.run_sync(pictured, side, pictures, studio.seed) for side, pictures in sides.items()))
            kits = completed(cut).bind(lambda held: laid(kit_of(studio, subject, "pictures on disk", tuple(frame for frames in held for frame in frames)), studio.seed))
            return await kits.abind(partial(judged, studio, subject))
        case (Design() | Maps()) as made, (Maps() | None) as real:
            return await (await surfaced(studio, made, real)).abind(partial(surface, studio, subject))
        case _:
            return Error(Fault.of(Reason.UNMET, subject.name, member="a reference of its own kind: pictures beside pictures, a set of maps beside a surface"))


# --- [SURFACES]


class Surface(msgspec.Struct, frozen=True, kw_only=True):
    """A surface ready to draw, with the meters and texel size it is set beside the real thing at."""

    drawing: Drawing
    relief: Relief | None
    span: float
    texel: float


async def surfaced(studio: Studio, made: Design | Maps, real: Maps | None, /) -> Outcome[Mapping[Side, Surface]]:
    """Prepares both sides: a design resolved to what its sandboxes build, a set of maps with its texels and its relief."""

    def side(source: Design | Maps, /) -> Outcome[Surface]:
        match source:
            case Design():
                return designed(source, studio.shaders).map(lambda held: Surface(drawing=held, relief=None, span=1.0, texel=1.0 / STILL))
            case Maps():
                texels, relief = measured(source)
                span = source.width or 1.0
                return Ok(Surface(drawing=mapped(source), relief=relief, span=span, texel=span / max(texels, CROP)))

    sources = {Side.OURS: made, **({Side.REFERENCE: real} if real is not None else {})}
    return completed(await gathered(*(to_thread.run_sync(side, source) for source in sources.values()))).map(lambda held: dict(zip(sources, held, strict=True)))


async def surface(studio: Studio, subject: Subject, sides: Mapping[Side, Surface], /) -> Outcome[Grade]:
    """Draws a surface and has it judged: what stands beside the real thing first, told apart blind while the views are drawn, then the spots the judges asked for."""
    own, real = sides[Side.OURS], sides.get(Side.REFERENCE)
    pair = tuple(light for light in View.ARM.shot.lights if light in studio.lights) or (Light.OVERCAST,)
    lights = (pair * BLIND)[:BLIND]

    async def draw(patches: Sequence[Patch], side: Side = Side.OURS) -> Outcome[tuple[tuple[Frame, Path], ...]]:
        jobs = tuple(job for patch in patches for job in patch.jobs)
        folders = await drawn(studio.root, sides[side].drawing, jobs, sides[side].relief, studio.drawing)
        return folders.map(lambda held: tuple((render.frame, folder / render.frame.file) for job, folder in zip(jobs, held, strict=True) for render in job.renders))

    async def paired() -> Outcome[tuple[Kit, tuple[Outcome[Blind], ...]]]:
        shown = {side: tuple(beside(side, real.span, real.texel, studio.seed, lights=lights)) for side in sides} if real is not None else {}
        held = completed(await gathered(*(draw(patches, side) for side, patches in shown.items())))
        laying = held.bind(lambda frames: laid(kit_of(studio, subject, route(own), tuple(frame for side in frames for frame in side)), studio.seed))
        return await laying.abind(lambda kit: blindly(studio, kit))

    async def blindly(_: Studio, kit: Kit, /) -> Outcome[tuple[Kit, tuple[Outcome[Blind], ...]]]:
        asking = {} if kit.faults or not kit.frames else studio.judges
        return Ok((kit, tuple(await gathered(*(blinded(judge, kit, limiter) for judge, limiter in asking.items())))))

    limit = own.span if own.relief is not None else math.inf
    views = tuple(patch for view in studio.views if view.shot.across <= limit for patch in viewed(Side.OURS, view, studio.seed, lights=studio.lights, pixels=studio.pixels))
    first, seen = await both(paired(), draw(views))
    match first, seen:
        case Ok((kit, blind)), Ok(frames):
            spots = tuple(
                spotted(Side.OURS, real.span, (look.x / whole.columns, look.y / whole.columns), min(0.25, 0.25 * real.span), CROP, 5 + nth, pair[0], View.ARM)
                for nth, answer in enumerate(blind)
                if real is not None and isinstance(answer, Ok)
                for look in answer.ok.looks
                for at, whole in enumerate((frame for frame in kit.frames if not frame.crop), 1)
                if look.picture == f"still-{at}.png" and whole.side is Side.OURS
            )
            closer = await draw(spots)
            whole = closer.bind(lambda more: laid(kit_of(studio, subject, route(own), (*((frame, kit.path(frame.file)) for frame in kit.frames), *frames, *more)), studio.seed))
            return await whole.abind(partial(judged, studio, subject))
        case Error() as refused, _:
            return refused
        case _, Error() as refused:
            return refused


def route(own: Surface, /) -> str:
    """States what drew the pictures of a surface."""
    return "maps of a set, lit by Cycles" if own.relief is not None else "shader source on a Linux processor, lit by Cycles"


def kit_of(studio: Studio, subject: Subject, way: str, held: tuple[tuple[Frame, Path], ...], /) -> Kit:
    """Joins drawn frames into one kit with what the scene found while it drew them."""
    facts = tuple(msgspec.json.decode(file.read_bytes(), type=Facts) for folder in dict.fromkeys(path.parent for _, path in held) if (file := folder / "facts.json").exists())
    return Kit(
        subject=subject.name,
        kind=studio.kind or subject.kind,
        commit=studio.shaders.commit,
        route=way,
        folders={frame.file: path.parent.name for frame, path in held},
        frames=tuple(frame for frame, _ in held),
        faults=tuple(dict.fromkeys(fault for fact in facts for fault in fact.faults)),
        motion={name: max(fact.motion.get(name, 0.0) for fact in facts) for name in dict.fromkeys(name for fact in facts for name in fact.motion)},
    )


# --- [PICTURES]


def pictured(side: Side, pictures: Pictures, seed: int, /) -> Outcome[tuple[tuple[Frame, Path], ...]]:
    """Cuts a picture into its whole and crops at places drawn by seed, or a film into wholes and one place at moments over its length, each beside the frame that follows."""
    stamps = (f"{file} {file.stat().st_size} {file.stat().st_mtime_ns}" for file in pictures.files)
    folder, draw = CACHE / "views" / digest(side, *stamps, str(seed), str(BLIND)), numpy.random.default_rng([seed, len(View)])
    places = draw.random((BLIND, 2)).tolist()

    def cropped(codes: Codes, at: tuple[float, float], /) -> Codes:
        size = min(CROP, *codes.shape[:2])
        top, left = (round(share * (extent - size)) for share, extent in zip(at, codes.shape[:2], strict=True))
        return codes[top : top + size, left : left + size]

    def whole(codes: Codes, /) -> Codes:
        step = -(-max(codes.shape[:2]) // READER)
        height, width = (extent // step for extent in codes.shape[:2])
        sized = OpenImageIO.ImageBufAlgo.resize(OpenImageIO.ImageBuf(numpy.ascontiguousarray(codes)), roi=OpenImageIO.ROI(0, width, 0, height))
        return codes if step == 1 else numpy.asarray(sized.get_pixels(OpenImageIO.UINT8), numpy.uint8)

    def kept(frame: Frame, codes: Codes, /) -> Outcome[tuple[Frame, Path]]:
        named = msgspec.structs.replace(frame, columns=codes.shape[1])
        return written(folder / named.file, codes).map(lambda path: (named, path))

    def still(codes: Codes, /) -> Outcome[tuple[tuple[Frame, Path], ...]]:
        crops = (kept(Frame(side=side, crop=nth), cropped(codes, at)) for nth, at in enumerate(places, 1))
        return completed((kept(Frame(side=side), whole(codes)), *crops))

    def moving(clip: tuple[tuple[float, float, Codes, Codes], ...], /) -> Outcome[tuple[tuple[Frame, Path], ...]]:
        lightness = [[xyz_to_oklab(srgb_eotf(cropped(codes, places[0]) / 255.0) @ BT709_RGB_TO_XYZ.T)[..., 0] for codes in pair] for _, _, *pair in clip]
        folder.mkdir(parents=True, exist_ok=True)
        folder.joinpath("facts.json").write_bytes(msgspec.json.encode(Facts(motion={"change": float(numpy.mean([numpy.abs(one - other).mean() for one, other in lightness]))})))
        frames = (
            kept(frame, codes)
            for nth, (time, after, *pair) in enumerate(clip, 1)
            for frame, codes in (
                *((Frame(side=side, time=time), whole(pair[0])) for _ in range(nth in {1, MOMENTS // 2, MOMENTS})),
                (Frame(side=side, crop=nth, time=time), cropped(pair[0], places[0])),
                (Frame(side=side, crop=nth, time=after), cropped(pair[1], places[0])),
            )
        )
        return completed(frames)

    return filmed(pictures).bind(moving) if pictures.film else read(pictures.files[0]).bind(still)


def filmed(pictures: Pictures, /) -> Outcome[tuple[tuple[float, float, Codes, Codes], ...]]:
    """Reads a film at moments over its length, each with the frame that follows it."""

    class Stream(msgspec.Struct, frozen=True):
        width: int
        height: int
        avg_frame_rate: str
        duration: str

    class Probe(msgspec.Struct, frozen=True):
        streams: tuple[Stream, ...]

    def called(*command: str) -> Outcome[bytes]:
        done = subprocess.run(command, capture_output=True, check=False)
        return Ok(done.stdout) if done.returncode == 0 else Error(Fault.of(Reason.UNREADABLE, pictures.files[0], done.stderr.decode(errors="replace")[-300:]))

    def clip(probe: Probe, /) -> Outcome[tuple[tuple[float, float, Codes, Codes], ...]]:
        stream = probe.streams[0]
        shape, rate = (2, stream.height, stream.width, 3), float(Fraction(stream.avg_frame_rate))

        def both(time: float, after: float, /) -> Outcome[tuple[float, float, Codes, Codes]]:
            raw = called("ffmpeg", "-v", "error", "-ss", f"{time:.4f}", "-i", file, "-frames:v", "2", "-f", "rawvideo", "-pix_fmt", "rgb24", "-")
            return raw.map(lambda held: numpy.frombuffer(held, numpy.uint8).reshape(shape)).map(lambda pair: (time, after, pair[0], pair[1]))

        return completed(both(*times) for times in moments(float(stream.duration) - 2.0 / rate, round(rate)))

    file = str(pictures.files[0])
    if len(pictures.files) > 1:
        starts = numpy.linspace(0, len(pictures.files) - 2, MOMENTS).round().astype(int).tolist()
        return completed(completed((read(pictures.files[at]), read(pictures.files[at + 1]))).map(lambda pair, at=at: (at / 24.0, (at + 1) / 24.0, *pair)) for at in dict.fromkeys(starts))
    probed = called("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height,avg_frame_rate,duration", "-of", "json", file)
    return probed.bind(lambda raw: catch(msgspec.json.Decoder(Probe).decode, exception=msgspec.DecodeError)(raw).map_error(partial(Fault.of, Reason.UNREADABLE, file))).bind(clip)


# --- [JUDGING]


async def judged(studio: Studio, subject: Subject, kit: Kit, /) -> Outcome[Grade]:
    """Has a whole kit searched by every judge while it is measured, and decides the round."""

    async def one(judge: Judge, limiter: anyio.CapacityLimiter, /) -> Judged:
        blind, search = await both(blinded(judge, kit, limiter), searched(judge, kit, limiter))
        match blind, search:
            case Ok(told), Ok(found):
                return Judged(judge=judge, blind=told, rows=found.rows, keep=found.keep)
            case _:
                faults: Iterator[Faults] = (outcome.error for outcome in (blind, search) if isinstance(outcome, Error))
                return Judged(judge=judge, replaced="; ".join(fault.message for held in faults for fault in held))

    asking = {} if kit.faults else studio.judges
    (apart, held), judges = await both(to_thread.run_sync(statistics, kit), gathered(*(one(judge, limiter) for judge, limiter in asking.items())))
    return Ok(decided(kit, subject.token, subject.families, tuple(judges), apart, held, studio.strays, at=datetime.now(UTC)))


def statistics(kit: Kit, /) -> tuple[Mapping[str, float], Mapping[str, float]]:
    """Measures the crops that stand beside each other: ours against the reference in multiples of what tells its own crops apart, and what ours holds by itself."""

    def texture(frame: Frame, /) -> Texture | None:
        path = kit.path(frame.file)
        stored = path.with_name("planes.npz")
        planes: Mapping[str, NDArray[numpy.float32]] = dict(numpy.load(stored).items()) if stored.exists() else {}
        color = planes.get("color")
        lit = read(path).map(lambda codes: srgb_eotf(codes / 255.0)).default_value(None) if color is None else color
        return None if lit is None else Texture.of(lit, roughness=planes.get("roughness"), height=planes.get("height"))

    crops = {side: [frame for frame in kit.frames if frame.side is side and frame.view is None and frame.crop and not frame.place][:MEASURED] for side in Side}
    made, real = (tuple(filter(None, map(texture, crops[side]))) for side in Side)
    apart = multiples(made, real) if made and real else {}
    own = {"fine detail": [held.fine for held in made], "tone range": [held.tone for held in made], "hue spread": [held.hue for held in made]}
    return {str(measure): value for measure, value in apart.items()}, {name: float(numpy.median(values)) for name, values in own.items() if values}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Studio", "rounded"]
