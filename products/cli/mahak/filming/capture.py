"""Clips of a stated scene, solved and drawn by the native libraries of a Mac, with the manifest a comparison reads."""

from collections.abc import AsyncGenerator, Callable, Iterable, Mapping, Sequence
from functools import lru_cache, partial, reduce
from itertools import accumulate, chain, pairwise, starmap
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
from rasm.bindings.listing import named
from rasm.bindings.metal import Queue, Texture, Volume
from rasm.mahak.filming.shoots import Camera, filled, Gate, Ground, Reached, Reel, Shoot, Take, Transfer
from rasm.mahak.subjects.captures import Capture, MANIFEST
from rasm.mahak.subjects.designs import Entry
from rasm.mahak.subjects.sources import Provenance, Route
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files.buffers import applied, Coding, Depth, reduced, srgb_curve
from rasm.rasters.files.clips import write_clips
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, completed, converted_value, Fault, keyed, Outcome, Reason
from rasm.records.files import atomic_write, RecordFile
from rasm.records.hashes import file_hash
from rasm.solvers.simulations import SolverLibrary
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.operations import Catalog
from rasm.visual_effects.scenes import changed, Layer, Playback, Scene, SolverField, Supplied

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]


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
    """The device of this Mac with the library that draws and the one that solves, which a scene without solvers does not need, on one queue. `progress` stops both from any thread, and `config` names the spaces of a picture."""

    queue: Queue
    config: PyOpenColorIO.Config
    effects: EffectLibrary
    solvers: Outcome[SolverLibrary]
    progress: Progress = msgspec.field(default_factory=Progress)

    @classmethod
    def open(cls) -> "Outcome[Libraries]":
        """Opens both libraries without a window."""
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        return Queue.open().bind(lambda queue: EffectLibrary.open(queue).map(lambda effects: cls(queue=queue, config=config, effects=effects, solvers=SolverLibrary.open(queue))))

    def light(self, path: Path, /) -> Outcome[Plane]:
        """Reads a picture in linear Rec.709."""
        return read_file(path, self.config).bind(lambda image: image.converted(self.config, REC709_SCENE)).map(ImageFile.rgba)


class Stage(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Layers drawn together, over reels and pictures of earlier stages at the `moment` what they show was taken."""

    scene: Scene
    moment: Callable[[float], float]


class Run(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One run of a take as the stages that draw all its clips, each clip beside the picture that ends it."""

    stages: tuple[Stage, ...]
    solvers: SolverLibrary | None
    clips: tuple[tuple[Capture, str], ...]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SCENES]


def run_of(libraries: Libraries, shoot: Shoot, take: Take, folder: Path, piece: int, /) -> Outcome[Run]:
    """States one run of a take: its layers once for each camera and ground, as a scene draws alike layers once."""
    catalog = libraries.effects.catalog
    stems = {".".join(filter(None, (name, key, str(piece)))): (camera, key, ground) for name, camera in take.cameras.items() for key, ground in take.behind(camera, piece).items()}
    supplies: Mapping[str, Outcome[object]] = {"piece": Ok(piece), **{name: Ok(value) for name, value in take.clock.items()}}
    reels = dict.fromkeys(reel for _, _, ground in stems.values() for reel in take.running(ground).values())
    files = dict.fromkeys(shown for index in range(take.count) for reel in reels if isinstance(shown := reel.shown(index), str))
    lacking = next((path for name in files if not (path := folder / name).is_file()), None)

    def clip(layers: tuple[object, ...], stem: str, camera: Camera, ground: Ground, /) -> Outcome[tuple[Layer, ...]]:
        running = {name: Ok({"supplied": msgspec.json.encode(reel).decode()}) for name, reel in take.running(ground).items()}
        own = {**supplies, "camera": camera.view(take.size, take.pixel_shape), **running}

        def placed(index: int, stated: object, /) -> Outcome[Layer]:
            place = f"layers[{index}]"
            read = filled(stated, own, place, stem).bind(partial(converted_value, Layer, place))
            return read.map(lambda layer: msgspec.structs.replace(layer, name=f"{stem}/{layer.name or index}"))

        return accumulated(starmap(placed, enumerate(layers)))

    def shown(stem: str, camera: Camera, key: str, last: Layer, /) -> tuple[Capture, str]:
        width, distance, specimen = camera.width, camera.distance(take.size[0]), f"{shoot.name}, piece {piece}"
        capture = Capture(file=f"{stem}.mkv", view=take.view, setting=key, specimen=specimen, rate=take.rate, slowdown=take.slowdown, width=width, distance=distance)
        return capture, f"{last.name}.{(last.outputs or (last.picture,))[0]}"

    def read(scene: dict[str, object], solvers: object, solving: SolverLibrary | None, clips: tuple[tuple[Layer, ...], ...], gates: tuple[Gate | None, ...], /) -> Outcome[Run]:
        turned = {index for index, layer in enumerate(clips[0]) if index and any(isinstance(value, dict) and value.keys() & {"light", "codes"} for value in layer.inputs.values())}
        filmed = {index for index, gate in enumerate(gates) if gate is not None}
        bounds = pairwise(sorted({0, len(gates), *turned, *filmed, *(index + 1 for index in filmed)}))

        def stage(first: int, end: int, /) -> Outcome[Stage]:
            layers = tuple(chain.from_iterable(handed(catalog, held, first, end) for held in clips))
            solved = solvers if b'"solver":' in msgspec.json.encode(layers) else {}
            document = {"history": 0, **scene, "solvers": solved, "layers": layers, "size": take.size, "rate": take.rate * take.slowdown}
            made, gate = Scene.read(document, catalog, None if solving is None else solving.native.records, folder=folder), gates[first]
            return made.map(lambda held: Stage(scene=held, moment=float if gate is None else gate.moment))

        endings = tuple(shown(stem, camera, key, layers[-1]) for (stem, (camera, key, _)), layers in zip(stems.items(), clips, strict=True))
        return accumulated(starmap(stage, bounds)).map(lambda stages: Run(stages=stages, solvers=solving, clips=endings))

    def played(scene: dict[str, object], /) -> Outcome[Run]:
        layers = converted_value(Annotated[tuple[object, ...], msgspec.Meta(min_length=1)], "layers", scene.get("layers", ()))
        clips = layers.bind(lambda layers: accumulated(clip(layers, stem, camera, ground) for stem, (camera, _, ground) in stems.items()))
        gates = clips.bind(lambda clips: accumulated(gate_of(libraries, layer) for layer in clips[0]))
        return combined(filled(scene.get("solvers", {}), supplies, "solvers"), libraries.solvers if scene.get("solvers") else Ok(None), clips, gates).bind(partial(read, scene))

    return changed(shoot.scene, take.changes).bind(played) if lacking is None else Error(Fault.of(Reason.ABSENT, lacking.parent, member=lacking.name))


def gate_of(libraries: Libraries, layer: Layer, /) -> Outcome[Gate | None]:
    """Finds the film a layer runs through a gate, by the numbers its record and the presets it names state."""
    catalog = libraries.effects.catalog
    kind = catalog.records.listing.interface.records.get(catalog.operations.get(layer.operation, ""))
    if kind is None or not {"gauge", "stop"} <= {member.name for member in kind.fields}:
        return Ok(None)

    def stated(record: str, name: str, /) -> Outcome[object]:
        held = layer.record.get(name) or {}
        return catalog.records.record(record, {"base": held} if isinstance(held, str) else converted_value(dict[str, object], name, held).default_value({}), f"{layer.name}.record.{name}")

    stop = stated("imaging_film_stop", "stop").map(lambda held: {"start": held.start, "length": held.length}) if layer.record.get("stop") else Ok({})
    return combined(stated("Film_gauge", "gauge"), stop).map(lambda gauge, stood: Gate(rate=abs(gauge.rate), **stood))


def handed(catalog: Catalog, layers: tuple[Layer, ...], first: int, end: int, /) -> Iterable[Layer]:
    """Cuts the layers of one stage out of those of a clip, a picture from outside it one its caller supplies. The last hands back what it ends in."""
    held = layers[first:end]
    inside = {layer.name for layer in held}

    def given(value: object, /) -> object:
        match value:
            case {"layer": str(name)} if name in inside:
                return value
            case {"layer": _} | {"light": _} | {"codes": _}:
                return {"supplied": msgspec.json.encode(value).decode()}
            case list() | tuple():
                return tuple(map(given, value))
            case _:
                return value

    below = {"scene": given({"layer": layers[first - 1].name, "output": layers[first - 1].picture}) if first and "scene" in catalog.roles(held[0].operation) else None}
    for index, layer in enumerate(held):
        outputs = layer.outputs or ((layer.picture,) if index == len(held) - 1 else ())
        yield msgspec.structs.replace(layer, inputs={**(below if index == 0 else {}), **{role: given(value) for role, value in layer.inputs.items()}}, outputs=outputs)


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


# --- [REELS]


def supplier(libraries: Libraries, take: Take, folder: Path, run: Run, /) -> Callable[[Mapping[str, Texture], int, str], Outcome[Texture]]:
    """Answers how a stage gets the picture a statement names, from those drawn before it and the number of the one of the clip. A reel has its white at the luminance of the take."""
    (columns, rows), shine = take.size, numpy.array([take.white, take.white, take.white, 1.0], numpy.float32)

    def covering(plane: Plane, /) -> Outcome[Plane]:
        height, width = plane.shape[:2]
        shown = columns * take.pixel_shape, rows
        across, down = (min(width / shown[0], height / shown[1]) * side for side in shown)
        return reduced(plane, (0.5 * (width - across), 0.5 * (height - down), across, down), take.size)

    @lru_cache(maxsize=2 * sum(len(stage.scene.references) for stage in run.stages))
    def uploaded(shown: float | str, /) -> Outcome[Texture]:
        level = libraries.light(folder / shown).bind(covering) if isinstance(shown, str) else Ok(numpy.full((rows, columns, 4), (shown, shown, shown, 1.0), numpy.float32))
        return level.bind(lambda plane: libraries.queue.upload(plane * shine))

    def supplied(before: Mapping[str, Texture], index: int, statement: str, /) -> Outcome[Texture]:
        def inner(held: object, /) -> Outcome[Plane]:
            return supplied(before, index, msgspec.json.encode(held).decode()).map(lambda texture: numpy.divide(texture.read(), shine, dtype=numpy.float32))

        match msgspec.json.decode(statement):
            case {"supplied": str(reel)}:
                return supplied(before, index, reel)
            case {"layer": str(name), **rest}:
                return named(before, f"{name}.{rest.get('output', 'picture')}", "the pictures drawn before it")
            case {"light": held}:
                return inner(held).bind(lambda codes: libraries.queue.upload(applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), codes) * shine))
            case {"codes": held}:
                return inner(held).bind(lambda light: libraries.queue.upload(applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE), light)))
            case reel:
                return uploaded(msgspec.convert(reel, Reel).shown(index))

    return supplied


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
    kept, code, supply = frozenset(round(seconds * take.rate) for seconds in take.stills), coding(take), supplier(libraries, take, source, run)

    def finished(index: int, pictures: Mapping[str, Texture], /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
        planes = tuple(numpy.divide(pictures[ending].read()[..., :3], take.white, dtype=numpy.float32) for _, ending in run.clips)
        stills = (
            ImageFile(pixels=plane, colorspace=REC709_SCENE).written(path.with_suffix(f".{index:04d}.exr"), Storage(depth=Depth.HALF), {}, libraries.config)
            for path, plane in zip(paths, planes, strict=True)
            if index in kept
        )
        return completed(stills).map(lambda _: tuple(map(code, planes)))

    def pictured(playbacks: tuple[Playback, ...], start: float, index: int, /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
        """Draws the stages from the lowest up, each at the moment the one over it shows."""
        if index % math.ceil(take.rate) == 0:
            sys.stderr.write(f"{run.clips[0][0].specimen}: {index} of {take.count} pictures\n")
        times = tuple(accumulate(reversed(run.stages), lambda time, stage: stage.moment(time), initial=start + index * take.step))[::-1]

        def drawn(before: Mapping[str, Texture], playback: Playback, below: float, time: float, /) -> Outcome[Mapping[str, Texture]]:
            wanted = (held.supplied for held in playback.scene.references if isinstance(held, Supplied))
            given = keyed((statement, supply(before, round((below - start) / take.step), statement)) for statement in wanted)
            return given.bind(lambda supplied: playback.at(time, supplied=supplied, progress=libraries.progress)).map(lambda made: {**before, **made})

        nothing: Outcome[Mapping[str, Texture]] = Ok({})
        return reduce(lambda held, row: held.bind(lambda before: drawn(before, *row)), zip(playbacks, times[:-1], times[1:], strict=True), nothing).bind(partial(finished, index))

    def written(playbacks: tuple[Playback, ...], /) -> Outcome[tuple[Path, ...]]:
        solving = next((playback for playback in playbacks if playback.scene.solvers), playbacks[0])
        started = began(solving, take, libraries.progress).map(lambda start: map(partial(pictured, playbacks, start), range(take.count)))
        return started.bind(lambda pictures: write_clips(paths, take.size, take.rate, pictures, pixel_shape=take.pixel_shape))

    opened = accumulated(stage.scene.play(libraries.effects, run.solvers, libraries.light) for stage in run.stages)
    return opened.bind(written).map(lambda _: tuple(capture for capture, _ in run.clips))


def taken(libraries: Libraries, source: Path, shoot: Shoot, named: str, take: Take, output: Path, revision: str, /) -> Outcome[Clips]:
    """Captures one take whole, or leaves what stood there before. Every run is read before the first is drawn."""
    folder = output.resolve() / named

    def told(identity: str, digest: bytes, run: Run, /) -> Entry:
        scenes = tuple(stage.scene.document for stage in run.stages)
        light = "sRGB" if take.grade is None else f"ASC CDL {msgspec.json.encode(take.grade).decode()}, then sRGB"
        origin = Provenance(
            route=Route.GPU,
            producer=", ".join(dict.fromkeys((*(str(solver.get("kind")) for held in scenes for solver in held.solvers.values()), *(layer.operation for held in scenes for layer in held.layers)))),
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
        identity = accumulated(library.identity for library in used).map(lambda hashes: "-".join(held.hex()[:12] for held in hashes))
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
                    for name, stated in shoot.takes.items():
                        if not take or name in take:
                            yield await to_thread.run_sync(taken, libraries, source, shoot, name, stated, output or source.parent, revision)
    finally:
        libraries.progress.cancel()
