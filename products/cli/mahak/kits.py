"""Kits: the pictures of one subject at full size with the pairs judges answer blind, each kept in the cache by the content that forms it."""

from collections.abc import Iterable, Iterator, Mapping
from enum import auto, StrEnum
import hashlib
from itertools import islice
from pathlib import Path
import shutil
import time
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import platformdirs

from rasm.mahak.grading import CROP, Kind, Light, View
from rasm.mahak.patches import Frame, Side
from rasm.rasters.files.images import read_codes
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

CACHE: Final = platformdirs.user_cache_path("mahak", ensure_exists=True)
BLIND: Final = 8
DARK: Final = 0.1
MARK: Final = 480

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]


class Half(StrEnum):
    """One half of a pair."""

    LEFT = auto()
    RIGHT = auto()


class Role(StrEnum):
    """What a pair asks of a judge: the answer that counts, the same pair with its halves exchanged, two real pictures, or a real one beside a known bad one."""

    BLIND = auto()
    EXCHANGED = auto()
    REAL = auto()
    BAD = auto()


class Pair(msgspec.Struct, frozen=True, kw_only=True):
    """Two frames side by side under a neutral name, `made` the half that is ours or spoiled and `twin` the pair it exchanges."""

    file: str
    role: Role
    left: str
    right: str
    made: Half | None = None
    twin: str = ""


class Kit(msgspec.Struct, frozen=True, kw_only=True):
    """Everything judges are given of one subject: its frames with the folder of the cache each lies in, what drew them, why it may be void and what moves as the camera does."""

    subject: str
    kind: Kind
    commit: str
    route: str
    folders: Mapping[str, str]
    frames: tuple[Frame, ...]
    pairs: tuple[Pair, ...] = ()
    faults: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}

    @property
    def digest(self) -> str:
        """Name of its content: the folder of every frame."""
        return digest(self.subject, self.kind, *(f"{name}/{file}" for file, name in sorted(self.folders.items())))

    @property
    def folder(self) -> Path:
        """Folder of its pairs, its answers and its marked places."""
        return CACHE / "kits" / self.digest

    def path(self, file: str, /) -> Path:
        """Where one of its pictures lies."""
        return CACHE / "views" / self.folders[file] / file if file in self.folders else self.folder / file

    @property
    def missing(self) -> tuple[View, ...]:
        """Views a grade of a material asks for that the kit lacks."""
        shown = {frame.view for frame in self.frames}
        return tuple(view for view in View if view not in shown) if self.kind is Kind.MATERIAL else ()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STORE]


def digest(*parts: bytes | str | Path) -> str:
    """Hashes files by their bytes and everything else by its text into the name a view, a kit or an answer is kept under."""
    held = (part.read_bytes() if isinstance(part, Path) else part if isinstance(part, bytes) else part.encode() for part in parts)
    return hashlib.sha256(b"\0".join(held)).hexdigest()[:24]


def swept(kept: Iterable[str], /) -> None:
    """Drops every kit, view and scratch folder no kept kit reads, sparing what a run of the last day may still be forming."""
    kits = {name for name in kept if (CACHE / "kits" / name).exists()}
    views = {folder for name in kits for folder in msgspec.json.decode((CACHE / "kits" / name / "kit.json").read_bytes(), type=Kit).folders.values()}
    held = {CACHE / "kits", CACHE / "views", *(CACHE / "kits" / name for name in kits), *(CACHE / "views" / name for name in views)}
    stale = (entry for level in ("*", "kits/*", "views/*") for entry in CACHE.glob(level) if entry not in held and time.time() - entry.stat().st_mtime > 24 * 3600)
    for entry in tuple(stale):
        match entry.is_dir():
            case True:
                shutil.rmtree(entry)
            case False:
                entry.unlink()


def written(path: Path, codes: Codes, /) -> Outcome[Path]:
    """Writes a picture as it is."""
    path.parent.mkdir(parents=True, exist_ok=True)
    image = OpenImageIO.ImageBuf(numpy.ascontiguousarray(codes))
    return Ok(path) if image.write(str(path)) else Error(Fault.of(Reason.UNWRITABLE, path, image.geterror()))


def read(path: Path, /) -> Outcome[Codes]:
    """Reads a picture as 8 bits of red, green and blue a pixel, as stored."""

    def bytes_of(codes: NDArray[numpy.uint8 | numpy.uint16], /) -> Codes:
        wide = codes.astype(numpy.uint16) >> 8 * (codes.dtype.itemsize - 1)
        return (wide[..., :3] if wide.shape[-1] >= 3 else numpy.repeat(wide[..., :1], 3, -1)).astype(numpy.uint8)

    return read_codes(path).bind(lambda found: found.map(bytes_of).to_result(Fault.of(Reason.OUTSIDE, path, member="a picture of 8 or 16 bits a channel")))


# --- [PAIRS]


def laid(kit: Kit, seed: int, /) -> Outcome[Kit]:
    """Checks the frames of a kit for void causes, writes its pairs and keeps its record."""
    lit = tuple(frame for frame in kit.frames if frame.channel is None)

    def joined(codes: Mapping[str, Codes], /) -> Outcome[Kit]:
        pairs = tuple(paired(kit.frames, numpy.random.default_rng([seed, int(kit.digest, 16)])))

        def halves(pair: Pair, /) -> Codes:
            side = min(*codes[pair.left].shape[:2], *codes[pair.right].shape[:2])
            shown = ((half, codes[name][:side, :side]) for half, name in ((Half.LEFT, pair.left), (Half.RIGHT, pair.right)))
            return numpy.concatenate([spoiled(picture) if pair.role is Role.BAD and half is pair.made else picture for half, picture in shown], 1)

        whole = msgspec.structs.replace(kit, pairs=pairs, faults=(*kit.faults, *(fault for frame in lit for fault in void(frame, codes[frame.file]))))
        kit.folder.mkdir(parents=True, exist_ok=True)
        kit.folder.joinpath("kit.json").write_bytes(msgspec.json.encode(whole))
        return completed(written(kit.folder / pair.file, halves(pair)) for pair in pairs if not (kit.folder / pair.file).exists()).map(lambda _: whole)

    return completed(read(kit.path(frame.file)) for frame in lit).bind(lambda held: joined(dict(zip((frame.file for frame in lit), held, strict=True))))


def paired(frames: tuple[Frame, ...], draw: numpy.random.Generator, /) -> Iterator[Pair]:
    """Lays out the blind round: ours beside the reference, two pairs of two real pictures and one real picture beside a spoiled one among them, then the same pairs exchanged in a new order."""
    crops = {side: {frame.crop: frame.file for frame in reversed(frames) if frame.side is side and frame.view is None and frame.crop} for side in Side}
    shared = sorted(crops[Side.OURS].keys() & crops[Side.REFERENCE].keys())[:BLIND]
    real = [crops[Side.REFERENCE][crop] for crop in shared]
    blind = [(Role.BLIND, crops[Side.OURS][crop], crops[Side.REFERENCE][crop], bool(draw.integers(2))) for crop in shared]
    checks = [*((Role.REAL, one, other, False) for one, other in islice(zip(real, real[2:], strict=False), 2)), *((Role.BAD, real[-1], real[0], bool(draw.integers(2))) for _ in real[1:2])]
    exchanged = [(Role.EXCHANGED, *blind[at][1:3], not blind[at][3]) for at in draw.permutation(len(blind))]
    rounds = [*blind, *(checks[at] for at in draw.permutation(len(checks))), *exchanged]
    names = {(role, made, other): f"pair-{at:02}.png" for at, (role, made, other, _) in enumerate(rounds, 1)}
    return (
        Pair(
            file=names[role, made, other],
            role=role,
            left=other if swapped else made,
            right=made if swapped else other,
            made=None if role is Role.REAL else Half.RIGHT if swapped else Half.LEFT,
            twin=names[Role.BLIND, made, other] if role is Role.EXCHANGED else "",
        )
        for role, made, other, swapped in rounds
    )


def spoiled(codes: Codes, /) -> Codes:
    """Returns a known bad picture: every block of 6 pixels one flat tone in 8 steps, as a coarse map without filtering draws."""
    block = codes[::6, ::6] // 32 * 32 + 16
    return numpy.asarray(numpy.repeat(numpy.repeat(block, 6, 0), 6, 1)[: codes.shape[0], : codes.shape[1]], dtype=numpy.uint8)


def void(frame: Frame, codes: Codes, /) -> Iterator[str]:
    """Yields why a frame shows nothing to grade: too dark, one flat tone, or smaller than a crop. Light from behind alone leaves an opaque body dark by right."""
    low, high = (numpy.percentile(codes.max(-1), (1.0, 99.0)) / 255.0).tolist()
    yield from (f"{frame.file} is dark" for _ in range(high < DARK and frame.light is not Light.TRANSMITTED))
    yield from (f"{frame.file} is empty" for _ in range(high >= DARK and 255.0 * (high - low) < 4.0 and not frame.crop))
    yield from (f"{frame.file} holds fewer than {CROP} pixels a side" for _ in range(min(codes.shape[:2]) < CROP))


def marked(kit: Kit, file: str, at: tuple[int, int], across: int, target: Path, /) -> Outcome[Path]:
    """Writes the part of a picture around a place at full size, with a ring around the place."""

    def ringed(codes: Codes, /) -> Outcome[Path]:
        (x, y), reach = at, max(across // 2 + 8, 16)
        top, left = (int(numpy.clip(center - MARK // 2, 0, max(side - MARK, 0))) for center, side in ((y, codes.shape[0]), (x, codes.shape[1])))
        crop = codes[top : top + MARK, left : left + MARK].copy()
        rows, columns = numpy.ogrid[top : top + crop.shape[0], left : left + crop.shape[1]]
        crop[numpy.abs(numpy.hypot(columns - x, rows - y) - reach) < 1.5] = (255, 0, 255)
        return written(target, crop)

    return read(kit.path(file)).bind(ringed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CACHE", "Codes", "Half", "Kit", "Pair", "Role", "digest", "laid", "marked", "read", "swept", "written"]
