"""Clips of a stated scene, solved and drawn by the native libraries of a Mac, with the manifest a comparison reads."""

from collections.abc import AsyncGenerator, Callable, Mapping, Sequence
from functools import cache, partial, reduce
from itertools import chain, starmap
import math
from pathlib import Path
import platform
import sys
from typing import Annotated, override

from anyio import to_thread
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.bindings.library import Progress
from rasm.bindings.metal import Queue, Texture, Volume
from rasm.mahak.filming.shoots import Camera, filled, Footage, Ground, Reached, Shoot, Take, Transfer
from rasm.mahak.subjects.captures import Capture, MANIFEST
from rasm.mahak.subjects.designs import Entry
from rasm.mahak.subjects.sources import Provenance, Route
from rasm.rasters.color.processors import REC709_SCENE, space_processor
from rasm.rasters.files.buffers import applied, Coding, Depth, reduced, srgb_curve
from rasm.rasters.files.clips import write_clips
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, completed, converted_value, Fault, keyed, Outcome, Reason
from rasm.records.files import atomic_write, RecordFile
from rasm.records.hashes import file_hash
from rasm.solvers.library import SolverLibrary
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.scenes import changed, Layer, Playback, Scene, SolverField

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]
type Grounds = Callable[[int], Outcome[dict[str, Texture]]]


class Clips(msgspec.Struct, frozen=True, kw_only=True):
    """The clips of one take, by the manifest that names them."""

    subject: str
    take: str
    manifest: Path
    clips: int
    pictures: int

    @override
    def __str__(self) -> str:
        return f"{self.manifest} ({self.subject} {self.take}, {self.clips} clips of {self.pictures} pictures)"


class Libraries(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """The device of this Mac with the library that draws and the one that solves, on one queue. A scene without solvers needs the first alone. `progress` stops both from any thread."""

    queue: Queue
    effects: EffectLibrary
    solvers: Outcome[SolverLibrary]
    progress: Progress = msgspec.field(default_factory=Progress)

    @classmethod
    def open(cls) -> "Outcome[Libraries]":
        """Opens both libraries without a window."""
        return Queue.open().bind(lambda queue: EffectLibrary.open(queue).map(lambda effects: cls(queue=queue, effects=effects, solvers=SolverLibrary.open(queue))))


class Run(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One run of a take as one scene that draws all its clips, with what stands behind them by name and each clip beside the picture that ends it."""

    scene: Scene
    solvers: SolverLibrary | None
    grounds: Mapping[str, Ground]
    clips: tuple[tuple[Capture, str], ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SCENES]


def run_of(libraries: Libraries, shoot: Shoot, take: Take, folder: Path, piece: int, /) -> Outcome[Run]:
    """States one run of a take: its layers once for each camera and ground, as a scene draws alike layers once."""
    stems = {".".join(filter(None, (name, key, str(piece)))): (camera, key, ground) for name, camera in take.cameras.items() for key, ground in take.behind(camera, piece).items()}
    grounds = {msgspec.json.encode(ground).decode(): ground for _, _, ground in stems.values()}
    supplies: Mapping[str, Outcome[object]] = {"piece": Ok(piece), **{name: Ok(value) for name, value in take.clock.items()}}
    files = (path for ground in grounds.values() for path in ((ground,) if isinstance(ground, str) else map(ground.picture, range(take.count)) if isinstance(ground, Footage) else ()))
    lacking = next((path for name in files if not (path := folder / name).is_file()), None)

    def clip(layers: tuple[Layer, ...], stem: str, camera: Camera, ground: Ground, /) -> Outcome[tuple[Layer, ...]]:
        own = {**supplies, "camera": camera.view(take.size, take.pixel_shape), "ground": Ok({"supplied": msgspec.json.encode(ground).decode()})}

        def placed(index: int, layer: Layer, /) -> Outcome[Layer]:
            outputs = layer.outputs or (("picture",) if index == len(layers) - 1 else ())
            stated = combined(filled(layer.record, own, f"layers[{index}]", stem), filled(layer.inputs, own, f"layers[{index}].inputs", stem))
            return stated.map(
                lambda record, inputs: msgspec.structs.replace(layer, name=f"{stem}/{layer.name or index}", record=record, inputs=inputs if index else {"scene": None, **inputs}, outputs=outputs)
            )

        return accumulated(starmap(placed, enumerate(layers)))

    def shown(stem: str, camera: Camera, key: str, last: Layer, /) -> tuple[Capture, str]:
        width, distance, specimen = camera.width, camera.distance(take.size[0]), f"{shoot.name}, piece {piece}"
        return Capture(file=f"{stem}.mkv", view=take.view, setting=key, specimen=specimen, rate=take.rate, slowdown=take.slowdown, width=width, distance=distance), f"{last.name}.{last.outputs[0]}"

    def read(scene: dict[str, object], solvers: dict[str, object], clips: tuple[tuple[Layer, ...], ...], solving: SolverLibrary | None, /) -> Outcome[Run]:
        document = {"history": 0, **scene, "solvers": solvers, "layers": tuple(chain.from_iterable(clips)), "size": take.size, "rate": take.rate * take.slowdown}
        endings = tuple(shown(stem, camera, key, layers[-1]) for (stem, (camera, key, _)), layers in zip(stems.items(), clips, strict=True))
        made = Scene.read(document, libraries.effects.catalog, None if solving is None else solving.native.records, folder=folder)
        return made.map(lambda scene: Run(scene=scene, solvers=solving, grounds=grounds, clips=endings))

    def played(scene: dict[str, object], /) -> Outcome[Run]:
        solvers = converted_value(dict[str, object], "solvers", scene.get("solvers", {})).bind(lambda solvers: filled(solvers, supplies, "solvers"))
        layers = converted_value(Annotated[tuple[Layer, ...], msgspec.Meta(min_length=1)], "layers", scene.get("layers", ()))
        clips = layers.bind(lambda layers: accumulated(clip(layers, stem, camera, ground) for stem, (camera, _, ground) in stems.items()))
        return combined(solvers, clips, libraries.solvers if scene.get("solvers") else Ok(None)).bind(partial(read, scene))

    return changed(shoot.scene, take.changes).bind(played) if lacking is None else Error(Fault.of(Reason.ABSENT, lacking.parent, member=lacking.name))


def began(playback: Playback, take: Take, progress: Progress, /) -> Outcome[float]:
    """Solves a scene to the moment a take begins, in seconds."""
    if not isinstance(take.begins, Reached):
        return Ok(take.begins)
    reached = take.begins

    def passed(volume: Volume, /) -> bool:
        box, values = volume.native, volume.read()
        first = math.floor((reached.height - box.place.origin.y) / box.extent.y * values.shape[1])
        return bool(numpy.any(values[:, max(first, 0) :] > reached.level))

    def sought(index: int, /) -> Outcome[float] | None:
        outcome = playback.field(index * take.step, SolverField(solver=reached.solver, field=reached.field), progress=progress).map(passed)
        return outcome.map(lambda _: index * take.step) if outcome.default_with(bool) else None

    absent = Fault.of(Reason.ABSENT, f"{reached.within:g} s of {reached.solver}", member=f"{reached.field} over {reached.level:g} above {reached.height:g} m")
    return next(filter(None, map(sought, range(1, math.ceil(reached.within / take.step) + 1))), Error(absent))


# --- [GROUNDS]


@cache
def color_config() -> PyOpenColorIO.Config:
    """Reads the color spaces a picture can be tagged with once."""
    return PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")


def light_of(path: Path, /) -> Outcome[Plane]:
    """Reads a picture in linear Rec.709."""
    config = color_config()
    return read_file(path, config).bind(lambda image: space_processor(config, image.colorspace, REC709_SCENE).map(lambda convert: image.transformed(convert, REC709_SCENE).rgba()))


def grounded(libraries: Libraries, take: Take, folder: Path, grounds: Mapping[str, Ground], /) -> Outcome[Grounds]:
    """Uploads what stands behind a scene with its white at the luminance of the take, footage as each picture asks for it and all else once."""
    (columns, rows), shine = take.size, numpy.array([take.white, take.white, take.white, 1.0], numpy.float32)

    def covering(plane: Plane, /) -> Outcome[Plane]:
        height, width = plane.shape[:2]
        shown = columns * take.pixel_shape, rows
        across, down = (min(width / shown[0], height / shown[1]) * side for side in shown)
        return reduced(plane, (0.5 * (width - across), 0.5 * (height - down), across, down), take.size)

    def uploaded(ground: float | str, /) -> Outcome[Texture]:
        level = Ok(numpy.full((rows, columns, 4), (ground, ground, ground, 1.0), numpy.float32)) if not isinstance(ground, str) else light_of(folder / ground).bind(covering)
        return level.bind(lambda plane: libraries.queue.upload(plane * shine))

    footage = {name: ground for name, ground in grounds.items() if isinstance(ground, Footage)}
    still = keyed((name, uploaded(ground)) for name, ground in grounds.items() if not isinstance(ground, Footage))
    return still.map(lambda still: lambda index: keyed((name, uploaded(ground.picture(index))) for name, ground in footage.items()).map(lambda moving: {**still, **moving}))


# --- [FILES]


def coding(take: Take, /) -> Callable[[Plane], NDArray[numpy.uint8]]:
    """Answers how a picture becomes the codes of a clip: light by the correction the take states and the sRGB curve, with no limit at white or black before them, and a signal as it is."""
    grade, (columns, rows), (left, top) = take.grade, take.size, take.inset
    stated = PyOpenColorIO.CDLTransform() if grade is None else PyOpenColorIO.CDLTransform(slope=grade.slope, offset=grade.offset, power=grade.power, sat=grade.saturation)
    stated.setStyle(PyOpenColorIO.CDL_NO_CLAMP)
    steps = (PyOpenColorIO.Config.CreateRaw().getProcessor(stated).getDefaultCPUProcessor(), srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE)) if take.transfer is Transfer.LIGHT else ()

    def coded(plane: Plane, /) -> NDArray[numpy.uint8]:
        held = Coding.ROUNDED.coded(reduce(lambda shown, step: applied(step, shown), steps, plane), Depth.UINT8)[: rows - top, : columns - left]
        codes = numpy.zeros((rows, columns, 3), numpy.uint8)
        codes[top : top + held.shape[0], left : left + held.shape[1]] = held
        codes[rows - take.foot :] = 0
        return codes

    return coded


def recorded(libraries: Libraries, take: Take, source: Path, folder: Path, run: Run, /) -> Outcome[tuple[Capture, ...]]:
    """Plays one run and writes its clips side by side, with the stills the take keeps in linear light."""
    paths = tuple(folder / capture.file for capture, _ in run.clips)
    kept, code = frozenset(round(seconds * take.rate) for seconds in take.stills), coding(take)

    def finished(index: int, pictures: Mapping[str, Texture], /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
        planes = tuple(numpy.divide(pictures[ending].read()[..., :3], take.white, dtype=numpy.float32) for _, ending in run.clips)
        stills = (
            ImageFile(pixels=plane, colorspace=REC709_SCENE).written(path.with_suffix(f".{index:04d}.exr"), Storage(depth=Depth.HALF), {}, color_config())
            for path, plane in zip(paths, planes, strict=True)
            if index in kept
        )
        return completed(stills).map(lambda _: tuple(map(code, planes)))

    def pictured(playback: Playback, grounds: Grounds, start: float, index: int, /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
        if index % math.ceil(take.rate) == 0:
            sys.stderr.write(f"{run.clips[0][0].specimen}: {index} of {take.count} pictures\n")
        return grounds(index).bind(lambda supplied: playback.at(start + index * take.step, supplied=supplied, progress=libraries.progress)).bind(partial(finished, index))

    def written(playback: Playback, grounds: Grounds, /) -> Outcome[tuple[Path, ...]]:
        started = began(playback, take, libraries.progress).map(lambda start: map(partial(pictured, playback, grounds, start), range(take.count)))
        return started.bind(lambda pictures: write_clips(paths, take.size, take.rate, pictures, pixel_shape=take.pixel_shape))

    prepared = combined(run.scene.play(libraries.effects, run.solvers, light_of), grounded(libraries, take, source, run.grounds))
    return prepared.bind(written).map(lambda _: tuple(capture for capture, _ in run.clips))


def taken(libraries: Libraries, source: Path, shoot: Shoot, named: str, take: Take, output: Path, revision: str, /) -> Outcome[Clips]:
    """Captures one take whole, or leaves what stood there before. Every run is read before the first is drawn."""
    folder = output.resolve() / named

    def told(identity: str, digest: bytes, run: Run, /) -> Entry:
        light = "sRGB" if take.grade is None else f"ASC CDL {msgspec.json.encode(take.grade).decode()}, then sRGB"
        origin = Provenance(
            route=Route.GPU,
            producer=", ".join(dict.fromkeys((*(str(solver.get("kind")) for solver in run.scene.document.solvers.values()), *(layer.operation for layer in run.scene.document.layers)))),
            revision=revision or identity,
            specimen=", ".join((shoot.name, *dict.fromkeys(f"{capture.width:g} m wide" for capture, _ in run.clips if capture.width is not None))),
            input=f"{source.name} {digest.hex()[:24]}",
            renderer=f"{libraries.queue.name}, macOS {platform.mac_ver()[0]}",
            output_transform=light if take.transfer is Transfer.LIGHT else "none, the codes of a signal",
            settings={"libraries": identity, "white": f"{take.white:g} cd/m2", "tone mapping": "none", "dither": "none"},
        )
        reference = (source.parent / take.reference).resolve().relative_to(folder, walk_up=True).as_posix() if take.reference else ""
        return Entry(name=shoot.name, medium=shoot.medium, provenance=origin, reference=reference)

    def written(digest: bytes, runs: tuple[Run, ...], /) -> Outcome[Clips]:
        def whole(held: Path, /) -> Outcome[Path]:
            held.mkdir()
            ledger = RecordFile(path=held / MANIFEST, decoder=msgspec.json.Decoder(Entry))
            pieces = completed(map(partial(recorded, libraries, take, source.parent, held), runs))
            return combined(identity, pieces).bind(lambda identity, pieces: ledger.write(msgspec.structs.replace(told(identity, digest, runs[0]), captures=tuple(chain.from_iterable(pieces)))))

        used = filter(None, (libraries.effects, runs[0].solvers))
        identity = accumulated(library.native.identity for library in used).map(lambda hashes: "-".join(held.hex()[:12] for held in hashes))
        return atomic_write(folder, whole).map(lambda path: Clips(subject=shoot.name, take=named, manifest=path / MANIFEST, clips=sum(len(run.clips) for run in runs), pictures=take.count))

    runs = (
        Ok(shoot)
        .filter_with(lambda shoot: not shoot.waits, lambda shoot: Fault.of(Reason.UNMET, shoot.name, member=shoot.waits))
        .filter_with(
            lambda shoot: take.pieces == 1 or shoot.varied(take), lambda shoot: Fault.of(Reason.UNMET, f"{take.pieces} pieces of {shoot.name}", member="a place that takes the number of the piece")
        )
        .bind(lambda shoot: accumulated(run_of(libraries, shoot, take, source.parent, piece) for piece in range(1, take.pieces + 1)))
    )
    return combined(file_hash(source), runs).bind(written)


async def capture(*shoots: Path, take: tuple[str, ...] = (), output: Path | None = None, revision: str = "") -> AsyncGenerator[Outcome[Clips]]:
    """Solve and draw stated scenes on this Mac, and write a clip by each camera over each ground with the manifest of the take.

    Args:
        shoots: Files that each state one scene and its takes.
        take: Takes to capture, every one of a file without them.
        output: Folder the takes go to, the one of each shoot by default. A take fills a folder of its name.
        revision: Revision the libraries were built from. The manifest holds a hash of them either way.

    Yields:
        Each take once its clips are whole, or the faults that left it undone.
    """
    match await to_thread.run_sync(Libraries.open):
        case Error(faults):
            yield Error(faults)
            return
        case Ok(libraries):
            pass
    try:
        for source in shoots:
            match RecordFile(path=source, decoder=msgspec.json.Decoder(Shoot)).read():
                case Error(faults):
                    yield Error(faults)
                case Ok(shoot):
                    for named, stated in shoot.takes.items():
                        if not take or named in take:
                            yield await to_thread.run_sync(taken, libraries, source, shoot, named, stated, output or source.parent, revision)
    finally:
        libraries.progress.cancel()
