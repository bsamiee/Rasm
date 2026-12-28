"""Record a take on Metal and publish its clips with their capture manifest."""

from collections.abc import AsyncGenerator, Callable, Mapping, Sequence
from functools import lru_cache, partial, reduce
from itertools import chain, starmap
import math
from pathlib import Path
import platform
import sys
from typing import Annotated, override, Self

from anyio import to_thread
from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.bindings.library import Progress
from rasm.bindings.metal import Queue, Texture, Volume
from rasm.mahak.filming.shoots import Camera, ColorDecision, Ground, Reel, resolve_scene, Shoot, StartTrigger, Take, Transfer
from rasm.mahak.subjects.captures import Capture, CAPTURE_MANIFEST, Entry
from rasm.mahak.subjects.sources import Provenance, Route
from rasm.rasters.color.processors import REC709_SCENE
from rasm.rasters.files.buffers import applied, Coding, Depth, reduced, srgb_curve
from rasm.rasters.files.clips import write_clips
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import ImageFile, read_file
from rasm.records.faults import accumulated, combined, completed, converted_value, Fault, Outcome, Reason
from rasm.records.files import atomic_write, RecordFile
from rasm.records.hashes import file_hash
from rasm.solvers.simulations import SolverLibrary
from rasm.visual_effects.library import EffectLibrary
from rasm.visual_effects.scenes import edited_document, Layer, Playback, Scene, SolverField

# --- [TYPES] ----------------------------------------------------------------------------


class _CaptureResult(msgspec.Struct, frozen=True, kw_only=True):
    subject: str
    take: str
    manifest: Path
    clips: int
    pictures: int

    @override
    def __str__(self) -> str:
        return f"{self.manifest} ({self.subject} {self.take}, {self.clips} clips of {self.pictures} pictures)"


class _CaptureSession(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    queue: Queue
    config: PyOpenColorIO.Config
    effects: EffectLibrary
    solvers: Outcome[SolverLibrary]
    progress: Progress = msgspec.field(default_factory=Progress)

    @classmethod
    def open(cls) -> Outcome[Self]:
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        return Queue.open().bind(lambda queue: EffectLibrary.open(queue).map(lambda effects: cls(queue=queue, config=config, effects=effects, solvers=SolverLibrary.open(queue))))

    def read_linear_rgba(self, path: Path, /) -> Outcome[NDArray[numpy.float32]]:
        return read_file(path, self.config).bind(lambda image: image.converted(self.config, REC709_SCENE)).map(ImageFile.rgba)


class _Recording(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    scene: Scene
    solvers: SolverLibrary | None
    clips: tuple[tuple[Capture, str], ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


async def capture(*shoots: Path, take: tuple[str, ...] = (), output: Path | None = None, revision: str = "") -> AsyncGenerator[Outcome[_CaptureResult]]:
    """Solve and draw stated scenes on this Mac, and write a clip by each camera over each ground with the manifest of the take.

    Args:
        shoots: Files that each state one scene and its takes.
        take: Takes to capture, every one of a file without them.
        output: Folder the takes go to, the one of each shoot by default. A take fills a folder of its name.
        revision: Revision the libraries were built from. The manifest holds a hash of them either way.

    Yields:
        Each take once its clips are whole, or the faults that left it undone.
    """
    opened = await to_thread.run_sync(_CaptureSession.open)
    if isinstance(opened, Error):
        yield opened
        return
    libraries = opened.ok
    try:
        for source in shoots:
            match RecordFile(path=source, decoder=msgspec.json.Decoder(Shoot)).read():
                case Error() as refused:
                    yield refused
                case Ok(shoot):
                    names = (name for name in shoot.takes if not take or name in take)
                    for name in names:
                        yield await to_thread.run_sync(_capture_take, libraries, source, shoot, name, output or source.parent, revision)
    finally:
        libraries.progress.cancel()


# --- [SCENES]


def _scene(libraries: _CaptureSession, shoot: Shoot, take: Take, folder: Path, piece: int, /) -> Outcome[_Recording]:
    stems = {".".join(filter(None, (name, key, str(piece)))): (camera, key, ground) for name, camera in take.cameras.items() for key, ground in take.grounds_for(camera, piece).items()}
    supplies: Mapping[str, Outcome[object]] = {"piece": Ok(piece), **{name: Ok(value) for name, value in take.clock.items()}}
    reels = dict.fromkeys(reel for _, _, ground in stems.values() for reel in take.reels_for(ground).values())
    files = dict.fromkeys(shown for index in range(take.count) for reel in reels if isinstance(shown := reel.source_at(index), str))
    lacking = next((path for name in files if not (path := folder / name).is_file()), None)

    def clip_layers(layers: tuple[object, ...], stem: str, camera: Camera, ground: Ground, /) -> Outcome[tuple[Layer, ...]]:
        running = {name: Ok({"supplied": msgspec.json.encode(reel).decode()}) for name, reel in take.reels_for(ground).items()}
        own = {**supplies, "camera": camera.scene_view(take.size, take.pixel_shape), **running}

        def scene_layer(index: int, stated: object, /) -> Outcome[Layer]:
            place = f"layers[{index}]"
            read = resolve_scene(stated, own, place, stem).bind(partial(converted_value, Layer, place))
            ending = ("picture",) * (index == len(layers) - 1)
            return read.map(
                lambda layer: msgspec.structs.replace(layer, name=f"{stem}/{layer.name or index}", inputs=layer.inputs if index else {"scene": None, **layer.inputs}, outputs=layer.outputs or ending)
            )

        return accumulated(starmap(scene_layer, enumerate(layers)))

    def assemble(scene: dict[str, object], solvers: object, solving: SolverLibrary | None, clips: tuple[tuple[Layer, ...], ...], /) -> Outcome[_Recording]:
        document = {"history": 0, **scene, "solvers": solvers, "layers": tuple(chain.from_iterable(clips)), "size": take.size, "rate": take.rate * take.slowdown}
        stated = partial(Capture, view=take.view, specimen=f"{shoot.name}, piece {piece}", rate=take.rate, slowdown=take.slowdown)
        captures = (stated(file=f"{stem}.mkv", setting=key, width=camera.width, distance=camera.distance(take.size[0])) for stem, (camera, key, _) in stems.items())
        endings = (f"{last.name}.{last.outputs[0]}" for *_, last in clips)
        made = Scene.read(document, libraries.effects.catalog, None if solving is None else solving.records, folder=folder)
        return made.map(lambda held: _Recording(scene=held, solvers=solving, clips=tuple(zip(captures, endings, strict=True))))

    def resolve(scene: dict[str, object], /) -> Outcome[_Recording]:
        layers = converted_value(Annotated[tuple[object, ...], msgspec.Meta(min_length=1)], "layers", scene.get("layers", ()))
        clips = layers.bind(lambda rows: accumulated(clip_layers(rows, stem, camera, ground) for stem, (camera, _, ground) in stems.items()))
        return combined(resolve_scene(scene.get("solvers", {}), supplies, "solvers"), libraries.solvers if scene.get("solvers") else Ok(None), clips).bind(partial(assemble, scene))

    return edited_document(shoot.scene, take.changes).bind(resolve) if lacking is None else Error(Fault.of(Reason.ABSENT, lacking.parent, member=lacking.name))


def _start_time(playback: Playback, take: Take, progress: Progress, /) -> Outcome[float]:
    match take.begins:
        case StartTrigger() as trigger:

            def exceeds_threshold(volume: Volume, /) -> bool:
                box, values = volume.native, volume.read()
                first = math.floor((trigger.height - box.place.origin.y) / box.extent.y * values.shape[1])
                return bool(numpy.any(values[:, max(first, 0) :] > trigger.level))

            field = SolverField(solver=trigger.solver, field=trigger.field)
            for index in range(1, math.ceil(trigger.within / take.step) + 1):
                moment = index * take.step
                match playback.field(moment, field, progress=progress):
                    case Error() as refused:
                        return refused
                    case Ok(volume) if not exceeds_threshold(volume):
                        continue
                    case Ok():
                        return Ok(moment)
            return Error(Fault.of(Reason.ABSENT, f"{trigger.within:g} s of {trigger.solver}", member=f"{trigger.field} over {trigger.level:g} above {trigger.height:g} m"))
        case start:
            return Ok(float(start))


# --- [REELS]


def _reel_loader(libraries: _CaptureSession, take: Take, folder: Path, run: _Recording, start: float, /) -> Callable[[str, float], Outcome[Texture]]:
    (columns, rows), shine = take.size, numpy.array([take.white, take.white, take.white, 1.0], numpy.float32)

    def fit_aspect(plane: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
        height, width = plane.shape[:2]
        shown = columns * take.pixel_shape, rows
        across, down = (min(width / shown[0], height / shown[1]) * side for side in shown)
        return reduced(plane, (0.5 * (width - across), 0.5 * (height - down), across, down), take.size)

    @lru_cache(maxsize=2 * len(run.scene.references))
    def upload(shown: float | str, /) -> Outcome[Texture]:
        level = libraries.read_linear_rgba(folder / shown).bind(fit_aspect) if isinstance(shown, str) else Ok(numpy.full((rows, columns, 4), (shown, shown, shown, 1.0), numpy.float32))
        return level.bind(lambda plane: libraries.queue.upload(plane * shine))

    plate = lru_cache(maxsize=len(run.scene.references))(msgspec.json.Decoder(Reel).decode)
    return lambda reel, moment: upload(plate(reel).source_at(round((moment - start) / take.step)))


# --- [RECORDING]


def _frame_encoder(take: Take, /) -> Callable[[NDArray[numpy.float32]], NDArray[numpy.uint8]]:
    grade, (columns, rows), (left, top) = take.grade, take.size, take.inset
    cdl = PyOpenColorIO.CDLTransform(slope=grade.slope, offset=grade.offset, power=grade.power, sat=grade.saturation)
    cdl.setStyle(PyOpenColorIO.CDL_NO_CLAMP)
    steps = (PyOpenColorIO.Config.CreateRaw().getProcessor(cdl).getDefaultCPUProcessor(), srgb_curve(PyOpenColorIO.TRANSFORM_DIR_INVERSE)) if take.transfer is Transfer.LIGHT else ()

    def encode(plane: NDArray[numpy.float32], /) -> NDArray[numpy.uint8]:
        held = Coding.ROUNDED.coded(reduce(lambda shown, step: applied(step, shown), steps, plane), Depth.UINT8)
        codes = numpy.zeros((rows, columns, 3), numpy.uint8)
        picture = codes[top : max(0, rows - take.foot), left:]
        picture[:] = held[: picture.shape[0], : picture.shape[1]]
        return codes

    return encode


def _record(libraries: _CaptureSession, take: Take, source: Path, folder: Path, run: _Recording, /) -> Outcome[tuple[Capture, ...]]:
    paths = tuple(folder / capture.file for capture, _ in run.clips)
    kept, encode = frozenset(round(seconds * take.rate) for seconds in take.stills), _frame_encoder(take)

    def encode_frame(index: int, pictures: Mapping[str, Texture], /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
        planes = tuple(numpy.divide(pictures[ending].read()[..., :3], take.white, dtype=numpy.float32) for _, ending in run.clips)
        stills = (
            ImageFile(pixels=plane, colorspace=REC709_SCENE).written(path.with_suffix(f".{index:04d}.exr"), Storage(depth=Depth.HALF), {}, libraries.config)
            for path, plane in zip(paths, planes, strict=True)
            if index in kept
        )
        return completed(stills).map(lambda _: tuple(map(encode, planes)))

    def record_clips(playback: Playback, start: float, /) -> Outcome[tuple[Path, ...]]:
        loader = _reel_loader(libraries, take, source, run, start)

        def render_frame(index: int, /) -> Outcome[Sequence[NDArray[numpy.uint8]]]:
            if index % math.ceil(take.rate) == 0:
                sys.stderr.write(f"{run.clips[0][0].specimen}: {index} of {take.count} pictures\n")
            return playback.at(start + index * take.step, supplied=loader, progress=libraries.progress).bind(partial(encode_frame, index))

        return write_clips(paths, take.size, take.rate, map(render_frame, range(take.count)), pixel_shape=take.pixel_shape)

    opened = run.scene.play(libraries.effects, run.solvers, libraries.read_linear_rgba)
    return opened.bind(lambda playback: _start_time(playback, take, libraries.progress).bind(partial(record_clips, playback))).map(lambda _: tuple(capture for capture, _ in run.clips))


def _capture_take(libraries: _CaptureSession, source: Path, shoot: Shoot, name: str, output: Path, revision: str, /) -> Outcome[_CaptureResult]:
    take, folder = shoot.takes[name], output.resolve() / name

    def manifest(identity: str, digest: bytes, run: _Recording, recorded: tuple[tuple[Capture, ...], ...], /) -> Entry:
        scene = run.scene.document
        graded = f"ASC CDL {msgspec.json.encode(take.grade).decode()}, then " * (take.grade != ColorDecision())
        origin = Provenance(
            route=Route.GPU,
            producer=", ".join(dict.fromkeys((*(str(solver.get("kind")) for solver in scene.solvers.values()), *(layer.operation for layer in scene.layers)))),
            revision=revision or identity,
            specimen=", ".join((shoot.name, *dict.fromkeys(f"{capture.width:g} m wide" for capture, _ in run.clips if capture.width is not None))),
            input=f"{source.name} {digest.hex()[:24]}",
            renderer=f"{libraries.queue.name}, macOS {platform.mac_ver()[0]}",
            output_transform=f"{graded}sRGB" if take.transfer is Transfer.LIGHT else "none, the codes of a signal",
            settings={"libraries": identity, "white": f"{take.white:g} cd/m2", "tone mapping": "none", "dither": "none"},
        )
        reference = (source.parent / take.reference).resolve().relative_to(folder, walk_up=True).as_posix() if take.reference else ""
        return Entry(name=shoot.name, medium=shoot.medium, provenance=origin, reference=reference, captures=tuple(chain.from_iterable(recorded)))

    def write_take(digest: bytes, runs: tuple[_Recording, ...], /) -> Outcome[_CaptureResult]:
        def populate(stage: Path, /) -> Outcome[Path]:
            stage.mkdir()
            ledger = RecordFile(path=stage / CAPTURE_MANIFEST, decoder=msgspec.json.Decoder(Entry))
            pieces = completed(map(partial(_record, libraries, take, source.parent, stage), runs))
            return combined(identity, pieces).map(lambda revision, recorded: manifest(revision, digest, runs[0], recorded)).bind(ledger.write)

        used = filter(None, (libraries.effects, runs[0].solvers))
        identity = accumulated(library.identity for library in used).map(lambda hashes: "-".join(held.hex()[:12] for held in hashes))
        return atomic_write(folder, populate).map(
            lambda path: _CaptureResult(subject=shoot.name, take=name, manifest=path / CAPTURE_MANIFEST, clips=sum(len(run.clips) for run in runs), pictures=take.count)
        )

    if shoot.waits:
        return Error(Fault.of(Reason.UNMET, shoot.name, member=shoot.waits))
    if take.pieces > 1 and not shoot.varies_per_piece(take):
        return Error(Fault.of(Reason.UNMET, f"{take.pieces} pieces of {shoot.name}", member="a place that takes the number of the piece"))
    return combined(file_hash(source), accumulated(_scene(libraries, shoot, take, source.parent, piece) for piece in range(1, take.pieces + 1))).bind(write_take)
