"""Drawing: the views a material's kit lacks, each view of each side one job for a Linux sandbox, sent and fetched through `boatparty` and kept by content."""

from collections.abc import Callable, Iterator, Mapping
from functools import partial
import glob
import io
import os
from pathlib import Path
import shlex
import subprocess
import tarfile
import tempfile
from typing import Final

import anyio
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak import kits
from rasm.mahak.chains import Headers, resolved, Step
from rasm.mahak.grading import Channel, CROP, Kind, Light, Rig, View
from rasm.mahak.kits import CACHE, digest, Frame, framed, held, Kit, READER, Side
from rasm.mahak.sets import cut, Map, planes_of, Set
from rasm.mahak.subjects import Material
from rasm.mahak.tasks import amap
from rasm.rasters.color.colorimetry import srgb_oetf
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SAMPLES: Final = 64
PLANE: Final = 1024
PLANES: Final = "planes.npz"
CARD: Final = 0.01
MESSAGE: Final = 1200
ROUTE: Final = "shader source on a Linux processor, lit by Cycles"
SHADERS: Final = Path("libs/cpp/graphics")
SCENE: Final = Path(__file__).with_name("scene.py")
BUILD: Final = Path("tests/support/cpp/plates/build.sh")
BUILT: Final = Path(".artifacts/plates")
DRAWN: Final = (SHADERS, BUILD.parent, BUILD.parent.with_name("msl"))
BUILDS: Final = "mkdir -p values; cp -r $job/values/. values/ 2>/dev/null || true; flakenv exec -- bash {build} {folders}; "
LINE: Final = (
    "set -e; export PATH=$HOME/.nix-profile/bin:$HOME/.local/bin:$PATH; job=$(mktemp -d); trap 'rm -rf values' EXIT; tar -x -C $job; "
    '{{ {builds}flakenv exec -- bash -c \'exec "$BLENDER_BIN" -b --factory-startup --python-exit-code 1 --python "$1/scene.py" -- "$1/job.json"\' draw $job; }} 1>&2; '
    "tar -c -C $job/out ."
)

# --- [TYPES] ----------------------------------------------------------------------------


class Render(msgspec.Struct, frozen=True, kw_only=True):
    """One picture of a patch: the file it is written to, its light with the rig, the camera's height and the meters and pixels its frame spans, whole or the part `border` names."""

    file: str
    light: Light
    rig: Rig
    mirrored: float | None = None
    elevation: float
    across: float
    pixels: int
    border: tuple[float, float, float, float] | None = None


class Patch(msgspec.Struct, frozen=True, kw_only=True):
    """One square of a surface: its meters across, its corner in the material and its texels, drawn from the chain or from the `maps` of a set with its relief in meters."""

    across: float
    origin: tuple[float, float] = (0.0, 0.0)
    texels: int
    maps: Mapping[Map, str] | None = None
    relief: float | None = None
    planes: str | None = None
    renders: tuple[Render, ...] = ()


class Drawn(msgspec.Struct, frozen=True):
    """What the scene found while it drew one patch: the void causes of its bake and what a gray card showed under each light."""

    faults: tuple[str, ...] = ()
    cards: Mapping[Light, float] = {}


class Facts(msgspec.Struct, frozen=True):
    """What one sandbox reports beside its pictures: the Blender build that drew them and a row for each patch."""

    blender: str
    patches: tuple[Drawn, ...]


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """What one sandbox draws."""

    library: str = str(BUILT / "libplates.so")
    channels: str = str(BUILT / "channels.json")
    out: str = "out"
    samples: int = SAMPLES
    steps: tuple[Step, ...] = ()
    patches: tuple[Patch, ...]


class Chain(msgspec.Struct, frozen=True, kw_only=True):
    """A surface the shaders form: its steps, the unit that makes its changed records and the folders its build needs."""

    name: str
    steps: tuple[Step, ...]
    unit: str | None
    folders: tuple[str, ...]


class Plan(msgspec.Struct, frozen=True, kw_only=True):
    """What a kit takes: the commit it is drawn on, the source of each side, the patches and frames of each view a side shows, and the folder each view is kept in."""

    head: str
    sources: Mapping[Side, Chain | Set]
    shots: Mapping[tuple[Side, View], tuple[tuple[Patch, tuple[Frame, ...]], ...]]
    kept: Mapping[tuple[Side, View], Path]

    def staged(self, place: tuple[Side, View], /) -> Path:
        """Folder the cuts of a set are kept in for one view."""
        return CACHE / "references" / self.kept[place].name


# --- [OPERATIONS] -----------------------------------------------------------------------


def shots(side: Side, view: View, seed: int, /, *, lights: tuple[Light, ...], pixels: int | None) -> Iterator[tuple[Patch, tuple[Frame, ...]]]:
    """Yields the patches of one view with the frames each gives, one frame a light.

    A view from the front is the whole at half its pixels beside crops at full size, each crop a
    patch evaluated at its own texel size at a place drawn by seed, or the whole alone where its
    still fits a reader. A view along the plane is one patch twice as wide as the view, whole and
    in crops cut out of the full still.
    """
    shot, draw = view.shot, numpy.random.default_rng([seed, tuple(View).index(view)])
    still, lit = pixels or shot.pixels, tuple(light for light in shot.lights if light in lights)
    front, fits = shot.elevation >= numpy.pi / 2, still <= READER
    whole = still if fits else still // 2
    share = CROP / still

    def rendered(frame: Frame, across: float, pixels: int, border: tuple[float, float, float, float] | None, /) -> tuple[Render, ...]:
        return tuple(
            Render(
                file=msgspec.structs.replace(frame, light=light).file,
                light=light,
                rig=light.rig,
                mirrored=shot.elevation if shot.mirrored else None,
                elevation=shot.elevation,
                across=across,
                pixels=pixels,
                border=border,
            )
            for light in lit
        )

    def framed_by(frame: Frame, /) -> tuple[Frame, ...]:
        return tuple(msgspec.structs.replace(frame, light=light) for light in lit)

    first = Frame(side=side, view=view, reduced=not fits, columns=whole, width=shot.across)
    crops = tuple(Frame(side=side, view=view, crop=at, columns=CROP, width=shot.across * share) for at in range(1, 1 + 4 * (not fits)))
    places = draw.random((len(crops), 2))
    if front:
        yield Patch(across=shot.across, texels=whole, renders=rendered(first, shot.across, whole, None)), framed_by(first)
        yield from (
            (Patch(across=frame.width or 0.0, origin=tuple((place * (1.0 - share) * shot.across).tolist()), texels=CROP, renders=rendered(frame, frame.width or 0.0, CROP, None)), framed_by(frame))
            for frame, place in zip(crops, places, strict=True)
        )
    else:
        borders = tuple((left, low, left + share, low + share) for left, low in (0.1 + place * (0.55, 0.3) + (0.0, 0.25) for place in places))
        renders = (
            *rendered(first, shot.across, whole, None),
            *(render for frame, border in zip(crops, borders, strict=True) for render in rendered(frame, shot.across, still, tuple(map(float, border)))),
        )
        yield (
            Patch(across=2.0 * shot.across, origin=(-0.5 * shot.across, -0.5 * shot.across), texels=2 * PLANE, renders=renders),
            (*framed_by(first), *(lit for frame in crops for lit in framed_by(frame))),
        )


def shaders(root: Path, commit: str, /) -> tuple[str, str]:
    """Returns the commit whose shaders are drawn and the name of their content.

    Without a named commit the working tree is drawn as it stands, on `HEAD`, and its shaders
    are named through a private index, which leaves the checkout's own index untouched.
    """

    def git(*words: str, index: Path | None = None) -> str:
        return subprocess.run(("git", *words), cwd=root, capture_output=True, text=True, check=True, env=None if index is None else {**os.environ, "GIT_INDEX_FILE": str(index)}).stdout.strip()

    def standing(scratch: str, /) -> str:
        index = Path(scratch) / "index"
        git("read-tree", "HEAD", index=index)
        git("add", "--all", "--", *map(str, DRAWN), index=index)
        return git("write-tree", index=index)

    with tempfile.TemporaryDirectory() as scratch:
        tree = git("rev-parse", f"{commit}^{{tree}}") if commit else standing(scratch)
    return git("rev-parse", commit or "HEAD"), digest(*(git("rev-parse", f"{tree}:{path}") for path in DRAWN))


def packed(job: Job, files: Mapping[str, bytes], /) -> bytes:
    """Packs a job with the scene that draws it and the files it reads."""
    held = io.BytesIO()
    with tarfile.open(fileobj=held, mode="w") as archive:
        for name, content in {"job.json": msgspec.json.encode(job), SCENE.name: SCENE.read_bytes(), **files}.items():
            entry = tarfile.TarInfo(name)
            entry.size = len(content)
            archive.addfile(entry, io.BytesIO(content))
    return held.getvalue()


def unpacked(pictures: bytes, target: Path, /) -> Outcome[Path]:
    """Unpacks what a sandbox returned into the folder its view is kept in."""

    def extracted() -> Path:
        target.mkdir(parents=True, exist_ok=True)
        with tarfile.open(fileobj=io.BytesIO(pictures)) as archive:
            archive.extractall(target, filter="data")
        return target

    return catch(extracted, exception=(tarfile.TarError, OSError))().map_error(partial(Fault.of, Reason.UNREADABLE, target))


async def sent(root: Path, commit: str, job: Job, files: Mapping[str, bytes], folders: tuple[str, ...], limiter: anyio.CapacityLimiter, target: Path, /) -> Outcome[Path]:
    """Sends one job to a sandbox holding the working tree or a commit and keeps the pictures it returns in `target`."""
    line = LINE.format(builds=BUILDS.format(build=BUILD, folders=shlex.join(folders)) if job.steps else "")
    load = await anyio.to_thread.run_sync(packed, job, files)
    async with limiter:
        run = await anyio.run_process(("boatparty", "run", *(("--commit", commit) if commit else ()), "--sh", line), input=load, cwd=root, check=False, stderr=subprocess.PIPE)
    if run.returncode:
        return Error(Fault.of(Reason.FAILED, f"drawing of {', '.join(render.file for patch in job.patches for render in patch.renders)}", run.stderr.decode(errors="replace")[-MESSAGE:]))
    kept: Outcome[Path] = await anyio.to_thread.run_sync(unpacked, run.stdout, target)
    return kept


def planned(material: Material, root: Path, /, *, views: tuple[View, ...], lights: tuple[Light, ...], pixels: int | None, sets: Path | None, commit: str, seed: int) -> Plan:
    """Plans the kit of a material: what each side is drawn from, the patches of every view each side can show, and the folder each view is kept in by its content."""
    headers = Headers(root / SHADERS)
    head, content = shaders(root, commit)
    steps, unit = resolved(material.name, material.chain or "", material.values, headers)
    ours = Set.of(material.maps, material.width) if material.maps is not None else Chain(name=material.name, steps=steps, unit=unit, folders=headers.within(frozenset(step.stage for step in steps)))
    found = None if sets is None or not material.title else next(iter(sets.glob(f"**/{glob.escape(material.title)}/")), None)
    sources = {Side.OURS: ours, **({} if found is None else {Side.REFERENCE: Set.of(found, material.width)})}
    names = {side: digest(content, msgspec.json.encode(source)) if isinstance(source, Chain) else digest(str(source.folder), str(source.span)) for side, source in sources.items()}
    shown = {
        (side, view): tuple(shots(side, view, seed, lights=lights, pixels=pixels))
        for side, source in sources.items()
        for view in views
        if view.still and (isinstance(source, Chain) or (source.span is not None and view.shot.across <= source.span))
    }
    return Plan(
        head=head, sources=sources, shots=shown, kept={(side, view): CACHE / "views" / digest(names[side], side, view, *lights, str(pixels), SCENE, str(SAMPLES), str(seed)) for side, view in shown}
    )


async def drawn(
    material: Material, root: Path, /, *, views: tuple[View, ...], lights: tuple[Light, ...], pixels: int | None, sets: Path | None, commit: str, seed: int, limiter: anyio.CapacityLimiter
) -> Outcome[Kit]:
    """Draws the kit of a material: ours from its chain or its maps and the set it is judged against from its maps, each view a sandbox of its own, with nothing drawn that the cache holds."""
    if material.document is not None:
        return Error(Fault.of(Reason.UNMET, material.document, member="a processor build that reads design documents, so state its chain"))
    plan = await anyio.to_thread.run_sync(partial(planned, material, root, views=views, lights=lights, pixels=pixels, sets=sets, commit=commit, seed=seed))
    key = digest(*(folder.name for folder in plan.kept.values()))
    if (kit := await anyio.to_thread.run_sync(held, key)) is not None:
        return Ok(kit)

    async def one(place: tuple[Side, View], /) -> Outcome[Path]:
        patches, target = tuple(patch for patch, _ in plan.shots[place]), plan.kept[place]
        if await anyio.Path(target / "facts.json").exists():
            return Ok(target)
        match plan.sources[place[0]]:
            case Chain() as chain:
                whole = msgspec.structs.replace(patches[0], planes=PLANES)
                files = {f"values/{digest(chain.name)}.cpp": chain.unit.encode()} if chain.unit else {}
                return await sent(root, commit, Job(steps=chain.steps, patches=(whole, *patches[1:])), files, chain.folders, limiter, target)
            case Set() as maps:
                cuts = await anyio.to_thread.run_sync(mapped, maps, patches, plan.staged(place))
                return await cuts.abind(lambda held_cuts: sent(root, commit, Job(patches=held_cuts[0]), held_cuts[1], (), limiter, target))

    jobs = await amap(one, plan.shots)
    frames = tuple((frame, plan.kept[place] / frame.file) for place, patches in plan.shots.items() for _, lit in patches for frame in lit)
    kit = Kit(subject=material.name, kind=Kind.MATERIAL, digest=key, source=material.token, route=ROUTE, commit=plan.head, frames=tuple(frame for frame, _ in frames))
    arms = {
        side: ((plan.staged if isinstance(source, Set) else plan.kept.__getitem__)((side, View.ARM)) / PLANES, plan.shots[side, View.ARM][0][0])
        for side, source in plan.sources.items()
        if (side, View.ARM) in plan.shots
    }
    return await anyio.to_thread.run_sync(lambda: completed(jobs).bind(lambda _: assembled(kit, tuple(path for _, path in frames), arms, seed)))


def mapped(maps: Set, patches: tuple[Patch, ...], staged: Path, /) -> Outcome[tuple[tuple[Patch, ...], Mapping[str, bytes]]]:
    """Cuts the maps of a set for each patch into a folder and returns the patches naming their cuts with the files a sandbox reads, the planes of the first patch kept beside them."""
    staged.mkdir(parents=True, exist_ok=True)
    span, found = maps.span or 1.0, maps.maps
    cuts = completed(
        cut(file, staged / f"{at}-{kind}.tif", tuple(numpy.divide(patch.origin, span).clip(0.0, 1.0).tolist()), patch.across / span, patch.texels)
        for at, patch in enumerate(patches)
        for kind, file in found.items()
    )
    named = tuple(msgspec.structs.replace(patch, maps={kind: f"{at}-{kind}.tif" for kind in found}, relief=maps.relief) for at, patch in enumerate(patches))

    def read(written: tuple[Path, ...], /) -> tuple[tuple[Patch, ...], Mapping[str, bytes]]:
        numpy.savez_compressed(staged / PLANES, **planes_of(staged))
        return named, {file.name: file.read_bytes() for file in written}

    return cuts.map(read)


def assembled(kit: Kit, paths: tuple[Path, ...], arms: Mapping[Side, tuple[Path, Patch]], seed: int, /) -> Outcome[Kit]:
    """Joins the frames every sandbox returned into one kit, with the middle of the planes each side's arm view left, beside the patch they span, as its planes and their pictures as its maps view."""
    kit.folder.mkdir(parents=True, exist_ok=True)
    facts = tuple(msgspec.json.decode(folder.joinpath("facts.json").read_bytes(), type=Facts) for folder in dict.fromkeys(path.parent for path in paths))
    cards = {light: seen for fact in facts for patch in fact.patches for light, seen in patch.cards.items()}
    uneven = tuple(
        f"gray card differs between pictures under {light}"
        for light in dict.fromkeys(light for fact in facts for patch in fact.patches for light, seen in patch.cards.items() if abs(seen - cards[light]) > CARD)
    )
    shown: Mapping[Channel, Callable[[NDArray[numpy.float64]], NDArray[numpy.float64]]] = {
        Channel.COLOR: lambda plane: srgb_oetf(numpy.clip(plane, 0.0, 1.0)),
        Channel.ROUGHNESS: lambda plane: numpy.repeat(numpy.clip(plane, 0.0, 1.0)[..., None], 3, -1),
        Channel.HEIGHT: lambda plane: numpy.repeat(numpy.clip((plane - numpy.percentile(plane, 0.5)) / max(float(numpy.ptp(numpy.percentile(plane, (0.5, 99.5)))), 1e-12), 0.0, 1.0)[..., None], 3, -1),
    }

    def middle(side: Side, planes: Path, /) -> Mapping[Channel, NDArray[numpy.float64]]:
        stored = {Channel(name): plane for name, plane in numpy.load(planes).items()} if planes.exists() else {}
        held_planes = {channel: plane[tuple(slice((extent - min(extent, PLANE)) // 2, (extent + min(extent, PLANE)) // 2) for extent in plane.shape[:2])] for channel, plane in stored.items()}
        numpy.savez_compressed(kit.folder / f"planes-{side}.npz", **held_planes)
        return held_planes

    maps = tuple(
        (Frame(side=side, view=View.MAPS, channel=channel, columns=plane.shape[1], width=patch.across * plane.shape[1] / patch.texels), (255.0 * shown[channel](plane)).round().astype(numpy.uint8))
        for side, (planes, patch) in arms.items()
        for channel, plane in middle(side, planes).items()
    )
    whole = msgspec.structs.replace(
        kit, frames=(*kit.frames, *(frame for frame, _ in maps)), faults=(*dict.fromkeys(fault for fact in facts for patch in fact.patches for fault in patch.faults), *uneven)
    )
    return completed(map(kits.read, paths)).bind(lambda pictures: framed(whole, (*pictures, *(codes for _, codes in maps)), seed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ROUTE", "Chain", "Job", "Patch", "Plan", "Render", "drawn", "planned", "shots"]
