"""Drawing: the views a material's kit lacks, each view of each side one job for a Linux sandbox, sent and fetched through `boatparty` and kept by content."""

import asyncio
from collections.abc import Iterator, Mapping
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
import OpenImageIO

from rasm.mahak.chains import Headers, resolved, Step
from rasm.mahak.grading import Channel, CROP, Kind, Light, Rig, STILL, View
from rasm.mahak.kits import CACHE, digest, Frame, framed, held, Kit, read, READER, Side
from rasm.mahak.subjects import Material
from rasm.rasters.color.colorimetry import srgb_eotf, srgb_oetf
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SAMPLES: Final = 64
CROPS: Final = 4
PLANE: Final = 1024
PLANES: Final = "planes.npz"
CARD: Final = 0.01
ROUTE: Final = "shader source on a Linux processor, lit by Cycles"
SHADERS: Final = Path("libs/cpp/graphics")
SCENE: Final = Path(__file__).with_name("scene.py")
BUILD: Final = Path("tests/support/cpp/plates/build.sh")
BUILT: Final = Path(".artifacts/plates")
MAPS: Final[Mapping[str, tuple[str, ...]]] = {
    "base": ("basecolor", "albedo", "diffuse", "color"),
    "rough": ("rough",),
    "gloss": ("gloss",),
    "metal": ("metallic", "metalness"),
    "normal": ("normal",),
    "height": ("displacement", "height"),
}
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
    maps: Mapping[str, str] | None = None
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


class Stated(msgspec.Struct, frozen=True):
    """What a set of maps states of itself in the `source.json` beside them."""

    size_m: tuple[float, float] | None = None
    height_scale_m: float | None = None


class Chain(msgspec.Struct, frozen=True, kw_only=True):
    """A surface the shaders form: its steps, the unit that makes its changed records and the folders its build needs."""

    name: str
    steps: tuple[Step, ...]
    unit: str | None
    folders: tuple[str, ...]


class Set(msgspec.Struct, frozen=True, kw_only=True):
    """A surface a folder of maps holds, with the meters it spans and its relief in meters where stated."""

    folder: Path
    span: float | None = None
    relief: float | None = None

    @classmethod
    def of(cls, folder: Path, width: float | None, /) -> "Set":
        """Reads a set with what its `source.json` states, `width` standing for a span it leaves out."""
        record = folder / "source.json"
        stated = msgspec.json.decode(record.read_bytes(), type=Stated) if record.exists() else Stated()
        return cls(folder=folder, span=width or (min(stated.size_m) if stated.size_m else None), relief=stated.height_scale_m)


# --- [OPERATIONS] -----------------------------------------------------------------------


def shots(side: Side, view: View, seed: int, /) -> Iterator[tuple[Patch, tuple[Frame, ...]]]:
    """Yields the patches of one view with the frames each gives, one frame a light.

    A view from the front is the whole at half its pixels beside crops at full size, each crop a
    patch evaluated at its own texel size at a place drawn by seed, or the whole alone where its
    still fits a reader. A view along the plane is one patch twice as wide as the view, whole and
    in crops cut out of the full still.
    """
    shot, draw = view.shot, numpy.random.default_rng([seed, tuple(View).index(view)])
    front, fits = shot.elevation >= numpy.pi / 2, shot.pixels <= READER
    whole = shot.pixels if fits else shot.pixels // 2
    share = CROP / shot.pixels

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
            for light in shot.lights
        )

    def framed_by(frame: Frame, /) -> tuple[Frame, ...]:
        return tuple(msgspec.structs.replace(frame, light=light) for light in shot.lights)

    first = Frame(side=side, view=view, reduced=not fits, columns=whole, width=shot.across)
    crops = tuple(Frame(side=side, view=view, crop=at, columns=CROP, width=shot.across * share) for at in range(1, 1 + CROPS * (not fits)))
    places = draw.random((len(crops), 2))
    if front:
        yield Patch(across=shot.across, texels=whole, renders=rendered(first, shot.across, whole, None)), framed_by(first)
        yield from (
            (Patch(across=frame.width or 0.0, origin=tuple((place * (1.0 - share) * shot.across).tolist()), texels=CROP, renders=rendered(frame, frame.width or 0.0, CROP, None)), framed_by(frame))
            for frame, place in zip(crops, places, strict=True)
        )
    else:
        borders = tuple((left, low, left + share, low + share) for left, low in (0.1 + place * (0.55, 0.3) + (0.0, 0.25) for place in places))
        renders = (*rendered(first, shot.across, whole, None), *(render for frame, border in zip(crops, borders, strict=True) for render in rendered(frame, shot.across, shot.pixels, tuple(map(float, border)))))
        yield (
            Patch(across=2.0 * shot.across, origin=(-0.5 * shot.across, -0.5 * shot.across), texels=2 * PLANE, renders=renders),
            (*framed_by(first), *(lit for frame in crops for lit in framed_by(frame))),
        )


def maps_of(folder: Path, /) -> Mapping[str, Path]:
    """Finds the map of each kind in a set by the word its file name holds."""
    files = sorted(file for file in folder.iterdir() if file.is_file() and not file.stem.casefold().startswith("preview"))
    found = {kind: next((file for word in words for file in files if word in file.stem.casefold().replace(" ", "").replace("_", "")), None) for kind, words in MAPS.items()}
    return {kind: file for kind, file in found.items() if file is not None}


def cut(source: Path, target: Path, origin: tuple[float, float], share: float, texels: int, /) -> Outcome[Path]:
    """Cuts the square of a map that starts at `origin` and spans `share` of its width into a file of at most `texels` a side, never enlarged."""
    image = OpenImageIO.ImageBuf(str(source))
    width, height = image.spec().width, image.spec().height
    side = max(8, min(width, height, round(width * share)))
    left, top = (round(place * (extent - side)) for place, extent in zip(origin, (width, height), strict=True))
    part = OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + side, top, top + side))
    sized = OpenImageIO.ImageBufAlgo.resize(part, roi=OpenImageIO.ROI(0, texels, 0, texels)) if side > texels else part
    return Ok(target) if sized.write(str(target)) else Error(Fault.of(Reason.UNWRITABLE, target, sized.geterror() or image.geterror()))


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


async def sent(root: Path, commit: str, job: Job, files: Mapping[str, bytes], folders: tuple[str, ...], limiter: anyio.CapacityLimiter, target: Path, /) -> Outcome[Path]:
    """Sends one job to a sandbox holding the working tree or a commit, with the scene and the files it reads, and unpacks the pictures it returns into `target`."""
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode="w") as archive:
        for name, content in {"job.json": msgspec.json.encode(job), SCENE.name: SCENE.read_bytes(), **files}.items():
            entry = tarfile.TarInfo(name)
            entry.size = len(content)
            archive.addfile(entry, io.BytesIO(content))
    line = LINE.format(builds=BUILDS.format(build=BUILD, folders=shlex.join(folders)) if job.steps else "")
    async with limiter:
        run = await anyio.run_process(("boatparty", "run", *(("--commit", commit) if commit else ()), "--sh", line), input=packed.getvalue(), cwd=root, check=False, stderr=subprocess.PIPE)
    if run.returncode:
        return Error(Fault.of(Reason.FAILED, f"drawing of {', '.join(render.file for patch in job.patches for render in patch.renders)}", run.stderr.decode(errors="replace")[-1200:]))
    target.mkdir(parents=True, exist_ok=True)
    return catch(lambda: tarfile.open(fileobj=io.BytesIO(run.stdout)).extractall(target, filter="data"), exception=(tarfile.TarError, OSError))().map(lambda _: target).map_error(partial(Fault.of, Reason.UNREADABLE, target))


async def drawn(material: Material, root: Path, /, *, views: tuple[View, ...], sets: Path | None, commit: str, seed: int, limiter: anyio.CapacityLimiter) -> Outcome[Kit]:
    """Draws the kit of a material: ours from its chain or its maps and the set it is judged against from its maps, each view a sandbox of its own, with nothing drawn that the cache holds."""
    if material.document is not None:
        return Error(Fault.of(Reason.UNMET, material.document, member="a processor build that reads design documents, so state its chain"))
    headers = Headers(root / SHADERS)
    head, content = await anyio.to_thread.run_sync(shaders, root, commit)
    steps, unit = resolved(material.name, material.chain or "", material.values, headers)
    ours = Set.of(material.maps, material.width) if material.maps is not None else Chain(name=material.name, steps=steps, unit=unit, folders=headers.within(frozenset(step.stage for step in steps)))
    found = None if sets is None or not material.title else next(iter(sets.glob(f"**/{glob.escape(material.title)}/")), None)
    sources = {Side.OURS: ours, **({} if found is None else {Side.REFERENCE: Set.of(found, material.width)})}
    names = {side: digest(content, msgspec.json.encode(source)) if isinstance(source, Chain) else digest(str(source.folder), str(source.span)) for side, source in sources.items()}
    plan = {
        (side, view): tuple(shots(side, view, seed))
        for side, source in sources.items()
        for view in views
        if view.still and (isinstance(source, Chain) or (source.span is not None and view.shot.across <= source.span))
    }
    key = digest(*names.values(), *(f"{side}-{view}" for side, view in plan), SCENE, root / "flake.lock", str(SAMPLES), str(seed))
    if (kit := held(key)) is not None:
        return Ok(kit)

    def kept(side: Side, view: View, /) -> Path:
        return CACHE / "views" / digest(names[side], side, view, SCENE, root / "flake.lock", str(SAMPLES), str(seed))

    async def one(side: Side, view: View, /) -> Outcome[Path]:
        target, patches = kept(side, view), tuple(patch for patch, _ in plan[side, view])
        match sources[side]:
            case _ if (target / "facts.json").exists():
                return Ok(target)
            case Chain() as chain:
                whole = msgspec.structs.replace(patches[0], planes=PLANES)
                files = {f"values/{digest(chain.name)}.cpp": chain.unit.encode()} if chain.unit else {}
                return await sent(root, commit, Job(steps=chain.steps, patches=(whole, *patches[1:])), files, chain.folders, limiter, target)
            case Set() as held_set:
                staged = CACHE / "references" / digest(names[side], view, str(seed))
                staged.mkdir(parents=True, exist_ok=True)
                span = held_set.span or 1.0
                cuts = completed(
                    cut(file, staged / f"{at}-{kind}.tif", tuple(numpy.divide(patch.origin, span).clip(0.0, 1.0).tolist()), patch.across / span, patch.texels)
                    for at, patch in enumerate(patches)
                    for kind, file in maps_of(held_set.folder).items()
                )
                mapped = tuple(msgspec.structs.replace(patch, maps={kind: f"{at}-{kind}.tif" for kind in maps_of(held_set.folder)}, relief=held_set.relief) for at, patch in enumerate(patches))
                match cuts:
                    case Ok(written):
                        answer = await sent(root, commit, Job(patches=mapped), {file.name: file.read_bytes() for file in written}, (), limiter, target)
                        return answer.map(lambda folder: (numpy.savez_compressed(folder / PLANES, **planes_of(staged)), folder)[1])
                    case Error(faults):
                        return Error(faults)

    async with asyncio.TaskGroup() as group:
        jobs = tuple(group.create_task(one(side, view)) for side, view in plan)
    frames = tuple((frame, kept(side, view) / frame.file) for (side, view), patches in plan.items() for _, lit in patches for frame in lit)
    kit = Kit(subject=material.name, kind=Kind.MATERIAL, digest=key, source=material.token, route=ROUTE, commit=head, frames=tuple(frame for frame, _ in frames))
    arms = {side: kept(side, View.ARM) for side in sources if (side, View.ARM) in plan}
    return completed(job.result() for job in jobs).bind(lambda _: assembled(kit, tuple(path for _, path in frames), arms, seed))


def planes_of(staged: Path, /) -> Mapping[str, NDArray[numpy.float64]]:
    """Reads the linear color, roughness and height of the first patch cut from a set, as far as the set holds them."""

    def plane(kind: str, /) -> NDArray[numpy.float64] | None:
        file = staged / f"0-{kind}.tif"
        return OpenImageIO.ImageBuf(str(file)).get_pixels(OpenImageIO.DOUBLE) if file.exists() else None

    base, rough, gloss, height = (plane(kind) for kind in ("base", "rough", "gloss", "height"))
    roughness = rough if rough is not None else None if gloss is None else 1.0 - gloss
    found = {Channel.COLOR: None if base is None else srgb_eotf(base[..., :3]), Channel.ROUGHNESS: None if roughness is None else roughness[..., 0], Channel.HEIGHT: None if height is None else height[..., 0]}
    return {channel: held_plane for channel, held_plane in found.items() if held_plane is not None}


def assembled(kit: Kit, paths: tuple[Path, ...], arms: Mapping[Side, Path], seed: int, /) -> Outcome[Kit]:
    """Joins the frames every sandbox returned into one kit, with the middle of each side's arm view as its planes and their pictures as its maps view."""
    kit.folder.mkdir(parents=True, exist_ok=True)
    facts = tuple(msgspec.json.decode(folder.joinpath("facts.json").read_bytes(), type=Facts) for folder in dict.fromkeys(path.parent for path in paths))
    cards = {light: seen for fact in facts for patch in fact.patches for light, seen in patch.cards.items()}
    uneven = tuple(f"gray card differs between pictures under {light}" for light in dict.fromkeys(light for fact in facts for patch in fact.patches for light, seen in patch.cards.items() if abs(seen - cards[light]) > CARD))
    shown = {
        Channel.COLOR: lambda plane: srgb_oetf(numpy.clip(plane, 0.0, 1.0)),
        Channel.ROUGHNESS: lambda plane: numpy.repeat(numpy.clip(plane, 0.0, 1.0)[..., None], 3, -1),
        Channel.HEIGHT: lambda plane: numpy.repeat(numpy.clip((plane - numpy.percentile(plane, 0.5)) / max(float(numpy.ptp(numpy.percentile(plane, (0.5, 99.5)))), 1e-12), 0.0, 1.0)[..., None], 3, -1),
    }

    def middle(side: Side, folder: Path, /) -> Mapping[Channel, NDArray[numpy.float64]]:
        stored = {Channel(name): plane for name, plane in numpy.load(folder / PLANES).items()} if (folder / PLANES).exists() else {}
        held_planes = {channel: plane[tuple(slice((extent - min(extent, PLANE)) // 2, (extent + min(extent, PLANE)) // 2) for extent in plane.shape[:2])] for channel, plane in stored.items()}
        numpy.savez_compressed(kit.folder / f"planes-{side}.npz", **held_planes)
        return held_planes

    texel = View.ARM.shot.across / (View.ARM.shot.pixels // 2)
    maps = tuple(
        (Frame(side=side, view=View.MAPS, channel=channel, columns=plane.shape[1], width=texel * plane.shape[1]), (255.0 * shown[channel](plane)).round().astype(numpy.uint8))
        for side, folder in arms.items()
        for channel, plane in middle(side, folder).items()
    )
    whole = msgspec.structs.replace(kit, frames=(*kit.frames, *(frame for frame, _ in maps)), faults=(*dict.fromkeys(fault for fact in facts for patch in fact.patches for fault in patch.faults), *uneven))
    return completed(map(read, paths)).bind(lambda pictures: framed(whole, (*pictures, *(codes for _, codes in maps)), seed))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ROUTE", "Chain", "Job", "Patch", "Render", "Set", "drawn", "maps_of", "shots"]
