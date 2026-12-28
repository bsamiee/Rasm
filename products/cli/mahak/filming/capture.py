"""Clips of a stated event or look, solved and drawn by the native libraries of a Mac, with the manifest a comparison reads."""

from collections.abc import AsyncGenerator, Callable, Iterable, Mapping, Sequence
from functools import partial
from itertools import chain
import math
from pathlib import Path
import platform
import sys
from typing import override

from anyio import to_thread
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.bindings.metal import Queue, Texture
from rasm.mahak.filming.events import Burning, Camera, Event, Film, Flow, Footage, Grade, Ground, Haze, Rain, Risen, Setting, Take
from rasm.mahak.filming.native import burnt, depth_view, disc, falling, filmed, floor_middle, flowing, fluid, hazy, read_fields, volume_scene
from rasm.mahak.subjects.captures import Capture, Captures, Provenance, Route
from rasm.mahak.subjects.catalog import MANIFEST
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied, Coding, Depth, reduced, srgb_curve
from rasm.rasters.files.clips import write_clips
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.files import atomic_write, RecordFile
from rasm.records.hashes import file_hash
from rasm.solvers.library import SolverLibrary
from rasm.solvers.simulations import Frame, Simulation, Solver
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Operation, Stream

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]
type Grounds = Callable[[int], Outcome[tuple[Texture, ...]]]
type Drawn = Callable[[int], Outcome[tuple[Plane, ...]]]


class Clips(msgspec.Struct, frozen=True, kw_only=True):
    """The clips of one take over each of its grounds, by the manifest that names them."""

    subject: str
    take: str
    manifest: Path
    clips: int
    pictures: int

    @override
    def __str__(self) -> str:
        return f"{self.manifest} ({self.subject} {self.take}, {self.clips} clips of {self.pictures} pictures)"


class Stage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The device of this Mac with the library that draws and the one that solves, on one queue."""

    queue: Queue
    effects: EffectLibrary
    solvers: SolverLibrary

    @classmethod
    def open(cls) -> "Outcome[Stage]":
        """Opens both libraries without a window."""
        return Queue.open().bind(lambda queue: combined(EffectLibrary.open(queue), SolverLibrary.open(queue)).map(lambda effects, solvers: cls(queue=queue, effects=effects, solvers=solvers)))

    def shown(self, operations: Iterable[Operation], white: float, /) -> Outcome[tuple[Plane, ...]]:
        """Draws finished pictures and reads them back in linear light with white at 1."""
        return self.effects.draw(*operations).map(lambda results: tuple(numpy.divide(result["picture"].read()[..., :3], white, dtype=numpy.float32) for result in results))

    def lit(self, scene: Mapping[str, object], size: tuple[int, int], white: float, grounds: tuple[Texture, ...], /) -> Outcome[tuple[Plane, ...]]:
        """Lights a volume once and lays it over every ground."""
        light = Operation(name="effect_volume", record=scene, size=size, outputs=("light", "transmission", "deflection"))
        return self.effects.draw(light).bind(
            lambda results: self.shown((Operation(name="effect_volume", record=scene, size=size, inputs={**results[0], "scene": ground}) for ground in grounds), white)
        )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GROUNDS]


def grounded(stage: Stage, take: Take, folder: Path, grounds: Iterable[Ground], white: float, /) -> Outcome[Grounds]:
    """Uploads grounds in linear Rec.709 with their white at a luminance, footage as each picture asks for it and all else once."""
    (columns, rows), config = take.size, PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
    shine = numpy.array([white, white, white, 1.0], numpy.float32)

    def covering(plane: Plane, /) -> Outcome[Plane]:
        height, width = plane.shape[:2]
        part = min(width / columns, height / rows)
        across, down = part * columns, part * rows
        return reduced(plane, (0.5 * (width - across), 0.5 * (height - down), across, down), take.size)

    def read(name: str, /) -> Outcome[Texture]:
        image = read_file(folder / name, config)
        linear = image.bind(lambda image: space_processor(config, image.colorspace, REC709_SCENE).map(lambda convert: image.transformed(convert, REC709_SCENE).rgba()))
        return linear.bind(covering).bind(lambda plane: stage.queue.upload(plane * shine))

    def standing(ground: Ground, /) -> Outcome[Callable[[int], Outcome[Texture]]]:
        match ground:
            case Footage():
                return read(ground.picture(take.count - 1)).map(lambda _: lambda index: read(ground.picture(index)))
            case str():
                held = read(ground)
            case level:
                held = stage.queue.upload(numpy.full((rows, columns, 4), (level, level, level, 1.0), numpy.float32) * shine)
        return held.map(lambda texture: lambda _: Ok(texture))

    return accumulated(map(standing, grounds)).map(lambda held: lambda index: accumulated(ground(index) for ground in held))


# --- [EVENTS]


def drawn(stage: Stage, event: Event, take: Take, folder: Path, piece: int, /) -> Outcome[Drawn]:
    """Prepares one piece of an event and answers how each of its pictures is drawn over every ground."""
    behind = partial(grounded, stage, take, folder, take.behind(piece))

    def overlaid(name: str, record: Callable[[int], Mapping[str, object]], white: float, streams: tuple[Stream | None, ...], grounds: Grounds, /) -> Drawn:
        def pictured(index: int, held: tuple[Texture, ...], /) -> Outcome[tuple[Plane, ...]]:
            operation = partial(Operation, name=name, record=record(index), size=take.size)
            return stage.shown((operation(inputs={"scene": ground}, stream=stream) for ground, stream in zip(held, streams, strict=True)), white)

        return lambda index: grounds(index).bind(partial(pictured, index))

    def remembered(kept: object, /) -> Outcome[tuple[Stream | None, ...]]:
        return Ok((None,) * len(take.grounds)) if kept is None else accumulated(stage.effects.create_stream() for _ in take.grounds)

    match event, take.camera, take.distance:
        case Film(), _, _:
            return combined(remembered(event.stuck), behind(1.0)).map(partial(overlaid, "imaging_film", lambda index: filmed(event, take, index, piece), 1.0))
        case Burning(), _, _ if take.width is not None:
            page = grounded(stage, take, folder, (event.picture,), 1.0)
            return combined(page, behind(1.0)).map(partial(burning, stage, event, take, take.width, piece))
        case Flow(), Camera() as camera, float(distance):
            return behind(camera.white).bind(partial(solved, stage, event, take, camera, distance, piece))
        case Haze(), Camera() as camera, float(distance):
            origin = floor_middle(event.box)
            scene = partial(volume_scene, lighting=event.lighting, camera=depth_view(camera, take, distance, origin), origin=origin, samples=256, shadows=take.shadows)
            return behind(camera.white).map(lambda grounds: lambda index: grounds(index).bind(partial(stage.lit, scene(hazy(event, take.moment(index), piece), index=index), take.size, camera.white)))
        case Rain(), Camera() as camera, float(distance):
            view = depth_view(camera, take, distance, (0.0, 0.0, 0.0))
            return combined(remembered(None), behind(camera.white)).map(partial(overlaid, "effect_precipitation", lambda index: falling(event, view, take.moment(index), piece), camera.white))
        case _:
            return Error(Fault.of(Reason.UNMET, "the take", member="width_m" if isinstance(event, Burning) else "width_m and a camera"))


def solved(stage: Stage, flow: Flow, take: Take, camera: Camera, distance: float, piece: int, grounds: Grounds, /) -> Outcome[Drawn]:
    """Starts a flow, runs it to the moment a take begins and answers how each later picture is solved and drawn."""
    origin, quantities = floor_middle(flow.box), read_fields(flow)
    scene = partial(volume_scene, lighting=flow.lighting, camera=depth_view(camera, take, distance, origin), origin=origin, samples=max(flow.cells), shadows=take.shadows)

    def pictured(solver: Solver, index: int, frame: Frame, /) -> Outcome[tuple[Plane, ...]]:
        fields = accumulated(frame.field(solver, quantity) for quantity in quantities.values())
        volume = fields.map(lambda held: scene(flowing(flow, dict(zip(quantities, held, strict=True))), index=index))
        return combined(volume, grounds(index)).bind(lambda volume, held: stage.lit(volume, take.size, camera.white, held))

    def started(simulation: Simulation, solver: Solver, /) -> Outcome[Drawn]:
        begun = risen(simulation, solver, flow, take.begins.height, take.step) if isinstance(take.begins, Risen) else Ok(0.0)
        return begun.map(lambda began: lambda index: simulation.advance(began + take.moment(index)).bind(partial(pictured, solver, index)))

    prepared = combined(stage.queue.upload(disc()), stage.solvers.start(frame=take.step, history=0))
    return prepared.bind(lambda opening, simulation: simulation.add("fluid", **fluid(flow, opening, piece)).bind(partial(started, simulation)))


def risen(simulation: Simulation, solver: Solver, flow: Flow, height: float, step: float, /) -> Outcome[float]:
    """Runs a flow until a hundredth of the smoke its sources give stands at a height, and answers the seconds that took."""
    least = 0.01 * max(getattr(source, "smoke", 0.0) for source in flow.sources)
    row = math.floor(height / flow.box[1] * flow.cells[1])
    last = math.ceil(max(source.active[1] for source in flow.sources) / step)

    def reached(index: int, /) -> Outcome[bool]:
        smoke = simulation.advance(index * step).bind(lambda frame: frame.field(solver, "smoke")).map(lambda field: field.read())
        return smoke.map(lambda values: bool(numpy.any(values[:, row:] > least)))

    for index in range(1, last + 1):
        match reached(index):
            case Error(faults):
                return Error(faults)
            case Ok(found):
                if found:
                    return Ok(index * step)
    return Error(Fault.of(Reason.ABSENT, f"{last * step:g} s of the flow", member=f"smoke {height:g} m above the floor"))


def burning(stage: Stage, event: Burning, take: Take, width: float, piece: int, page: Grounds, behind: Grounds, /) -> Drawn:
    """Answers how far a page has burned at each picture, and what it uncovers."""

    def pictured(index: int, sheets: tuple[Texture, ...], grounds: tuple[Texture, ...], /) -> Outcome[tuple[Plane, ...]]:
        operation = partial(Operation, name="effect_transition", record=burnt(event, take, width, index, piece), size=take.size)
        return stage.shown((operation(inputs={"first": sheets[0], "second": ground}) for ground in grounds), 1.0)

    return lambda index: combined(page(index), behind(index)).bind(partial(pictured, index))


# --- [FILES]


def corrected(grade: Grade | None, plane: Plane, /) -> Plane:
    """Applies the correction a take states, by the formula of the ASC, without a limit at white or black."""
    if grade is None:
        return plane
    stated = PyOpenColorIO.CDLTransform(slope=grade.slope, offset=grade.offset, power=grade.power, sat=grade.saturation)
    stated.setStyle(PyOpenColorIO.CDL_NO_CLAMP)
    return applied(PyOpenColorIO.Config.CreateRaw().getProcessor(stated).getDefaultCPUProcessor(), plane)


def recorded(stage: Stage, event: Event, source: Path, take: Take, manifest: Captures, folder: Path, /) -> Outcome[Path]:
    """Writes a clip of each piece over each ground, the stills a take keeps in linear light and the manifest with all of them named."""
    kept, config = frozenset(round(seconds * take.rate) for seconds in take.stills), PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
    encode = srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE)

    def pictured(paths: tuple[Path, ...], piece: int, draw: Drawn, index: int, /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
        if index % round(take.rate) == 0:
            sys.stderr.write(f"{manifest.name}, piece {piece} of {take.pieces}: {index} of {take.count} pictures\n")

        def coded(plane: Plane, /) -> NDArray[numpy.uint8]:
            codes = Coding.ROUNDED.coded(applied(encode, corrected(take.grade, plane)), Depth.UINT8)
            codes[codes.shape[0] - take.foot :] = 0
            return codes

        def finished(planes: tuple[Plane, ...], /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
            stills = completed(
                ImageFile(pixels=plane, colorspace=REC709_SCENE).written(path.with_suffix(f".{index:04d}.exr"), Storage(depth=Depth.HALF), {}, config)
                for path, plane in zip(paths, planes, strict=True)
                if index in kept
            )
            return stills.map(lambda _: tuple(map(coded, planes)))

        return draw(index).bind(finished)

    def clipped(piece: int, /) -> Outcome[tuple[Capture, ...]]:
        paths = tuple(folder / f"{ground}.{piece}.mkv" for ground in take.grounds)
        shared = Capture(file=MANIFEST, view=take.view, specimen=f"{manifest.name}, piece {piece}", rate=take.rate, slowdown=take.slowdown, width=take.width, distance=take.distance)
        captures = tuple(msgspec.structs.replace(shared, file=path.name, setting=ground) for path, ground in zip(paths, take.grounds, strict=True))
        written = drawn(stage, event, take, source.parent, piece).bind(lambda draw: write_clips(paths, take.size, take.rate, map(partial(pictured, paths, piece, draw), range(take.count))))
        return written.map(lambda _: captures)

    ledger = RecordFile(path=folder / MANIFEST, decoder=msgspec.json.Decoder(Captures))
    return completed(map(clipped, range(1, take.pieces + 1))).bind(lambda pieces: ledger.write(msgspec.structs.replace(manifest, captures=tuple(chain.from_iterable(pieces)))))


def taken(stage: Stage, source: Path, setting: Setting, named: str, take: Take, output: Path, revision: str, /) -> Outcome[Clips]:
    """Captures one take whole, or leaves what stood there before."""
    folder = output.resolve() / named

    def told(identity: str, digest: bytes, /) -> Captures:
        origin = Provenance(
            route=Route.GPU,
            producer="rasm-graphics and rasm-simulation",
            revision=revision or identity,
            specimen=setting.name if take.width is None else f"{setting.name}, {take.width:g} m wide",
            input=f"{source.name} {digest.hex()[:24]}",
            renderer=f"{stage.queue.name}, macOS {platform.mac_ver()[0]}",
            output_transform="sRGB" if take.grade is None else f"ASC CDL {msgspec.json.encode(take.grade).decode()}, then sRGB",
            settings={"libraries": identity, "white": "1" if take.camera is None else f"{take.camera.white:g} cd/m2", "tone mapping": "none", "dither": "none"},
        )
        reference = (source.parent / take.reference).resolve().relative_to(folder, walk_up=True).as_posix() if take.reference else ""
        return Captures(name=setting.name, medium=setting.medium, provenance=origin, reference=reference)

    def written(manifest: Captures, event: Event, /) -> Outcome[Path]:
        return atomic_write(folder, lambda held: _within(held, partial(recorded, stage, event, source, take, manifest)))

    identity = combined(stage.effects.identity, stage.solvers.identity).map(lambda effects, solvers: f"{effects.hex()[:12]}-{solvers.hex()[:12]}")
    event = setting.happening(source).filter_with(
        lambda event: take.pieces == 1 or not isinstance(event, Flow | Haze) or event.varied,
        lambda _: Fault.of(Reason.UNMET, f"{take.pieces} pieces of {setting.name}", member="eddies or a variation that tells them apart"),
    )
    captured = combined(combined(identity, file_hash(source)).map(told), event).bind(written)
    return captured.map(lambda _: Clips(subject=setting.name, take=named, manifest=folder / MANIFEST, clips=take.pieces * len(take.grounds), pictures=take.count))


def _within(folder: Path, write: Callable[[Path], Outcome[Path]], /) -> Outcome[Path]:
    folder.mkdir()
    return write(folder)


async def capture(*settings: Path, take: tuple[str, ...] = (), output: Path | None = None, revision: str = "") -> AsyncGenerator[Outcome[Clips]]:
    """Solve and draw stated events and looks on this Mac, and write a clip over each ground with the manifest of the take.

    Args:
        settings: Settings files, each stating one event or look and its takes.
        take: Takes to capture, every one of a file without them.
        output: Folder the takes go to, the one of each settings file by default. A take fills a folder of its name.
        revision: Revision the libraries were built from. The manifest holds a hash of both libraries either way.

    Yields:
        Each take once its clips are whole, or the faults that left it undone.
    """
    match await to_thread.run_sync(Stage.open):
        case Error(faults):
            yield Error(faults)
            return
        case Ok(stage):
            pass
    for source in settings:
        match Setting.read(source):
            case Error(faults):
                yield Error(faults)
            case Ok(setting):
                for named, stated in setting.takes.items():
                    if not take or named in take:
                        yield await to_thread.run_sync(taken, stage, source, setting, named, stated, output or source.parent, revision)
