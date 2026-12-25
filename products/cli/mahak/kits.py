"""Kits: the pictures of one subject at full size with the pairs judges answer blind, cut from a picture on disk or drawn, each kept in a folder named by its content."""

from collections.abc import Iterable, Iterator, Mapping
from enum import auto, StrEnum
from functools import partial
import hashlib
from itertools import combinations, islice, starmap
from pathlib import Path
from typing import Final

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import platformdirs

from rasm.mahak.grading import Channel, CROP, Kind, Light, STILL, View
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.rasters.files.images import read_codes
from rasm.records.faults import completed, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

CACHE: Final = platformdirs.user_cache_path("mahak")
READER: Final = 2000
BLACK: Final = 0.01
FLAT: Final = 0.002
MARK: Final = 480

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]


class Side(StrEnum):
    """Whose picture a frame holds."""

    OURS = auto()
    REFERENCE = auto()
    PHOTOGRAPH = auto()


class Half(StrEnum):
    """One half of a pair."""

    LEFT = auto()
    RIGHT = auto()


class Role(StrEnum):
    """What a pair asks of a judge: the answer that counts, the same pair with its halves exchanged, two real pictures, or a real one beside a known bad one."""

    BLIND = auto()
    EXCHANGED = auto()
    PHOTOGRAPHS = auto()
    BAD = auto()


class Frame(msgspec.Struct, frozen=True, kw_only=True):
    """One picture of a kit at one pixel for each pixel a judge sees.

    A frame without a view is a picture as its file holds it, one with a `channel` a map, `crop`
    counts the crops at full size from 1, and `reduced` marks a whole that was made smaller to
    reach a judge. `columns` counts its pixels across and `width` the meters they span where known.
    """

    side: Side
    view: View | None = None
    light: Light | None = None
    channel: Channel | None = None
    crop: int = 0
    reduced: bool = False
    row: int = 0
    columns: int = 0
    width: float | None = None

    @property
    def file(self) -> str:
        """Name of the picture inside its kit."""
        return f"{'-'.join(filter(None, (self.side, self.view, self.light, self.channel, f'crop{self.crop}' * (self.crop > 0), f'row{self.row}' * (self.row > 0), 'whole' * self.reduced)))}.png"

    @property
    def place(self) -> tuple[View | None, Light | None, int]:
        """What the frame shows, whoever made it."""
        return self.view, self.light, self.crop


class Pair(msgspec.Struct, frozen=True, kw_only=True):
    """Two frames side by side under a neutral name, `made` the half that is ours or spoiled and `twin` the pair it exchanges."""

    file: str
    role: Role
    left: str
    right: str
    made: Half | None = None
    twin: str = ""


class Kit(msgspec.Struct, frozen=True, kw_only=True):
    """Everything a judge is given of one subject, with what drew it and why it may be void."""

    subject: str
    kind: Kind
    digest: str
    source: str
    route: str = ""
    commit: str = ""
    frames: tuple[Frame, ...]
    pairs: tuple[Pair, ...] = ()
    faults: tuple[str, ...] = ()

    @property
    def folder(self) -> Path:
        """Folder holding the kit's pictures."""
        return CACHE / self.digest

    @property
    def missing(self) -> tuple[View, ...]:
        """Views a grade of a material asks for that the kit lacks."""
        shown = {frame.view for frame in self.frames}
        return tuple(view for view in View if view not in shown) if self.kind is Kind.MATERIAL else ()

    def planes(self, side: Side, /) -> Mapping[Channel, NDArray[numpy.float64]]:
        """Reads the linear color, roughness and height of one side, from its map frames where no measured planes lie beside them."""
        stored = self.folder / f"planes-{side}.npz"
        shown = ((frame.channel, read(self.folder / frame.file)) for frame in self.frames if frame.side is side and frame.channel is not None)
        return (
            {Channel(name): plane for name, plane in numpy.load(stored).items()}
            if stored.exists()
            else {channel: srgb_eotf(held.ok / 255.0) if channel is Channel.COLOR else held.ok[..., 0] / 255.0 for channel, held in shown if isinstance(held, Ok)}
        )

    def colors(self, side: Side, /) -> Iterator[NDArray[numpy.float64]]:
        """Yields the display-linear color of each lit frame of one side at full size."""
        lit = (frame for frame in self.frames if frame.side is side and frame.channel is None and not frame.reduced)
        return (srgb_eotf(held.ok / 255.0) for frame in lit for held in (read(self.folder / frame.file),) if isinstance(held, Ok))


_KIT: Final = msgspec.json.Decoder(Kit)

# --- [OPERATIONS] -----------------------------------------------------------------------


def digest(*parts: bytes | str | Path) -> str:
    """Hashes files by their bytes and everything else by its text into the name a kit, a view or an answer is kept under."""
    held = hashlib.sha256(b"\0".join(part.read_bytes() if isinstance(part, Path) else part if isinstance(part, bytes) else part.encode() for part in parts))
    return held.hexdigest()[:24]


def kept(kit: Kit, /) -> Outcome[Kit]:
    """Writes a kit's record beside its pictures."""
    return (
        catch(Path.write_bytes, exception=OSError)(kit.folder / "kit.json", msgspec.json.format(msgspec.json.encode(kit)))
        .map(lambda _: kit)
        .map_error(partial(Fault.of, Reason.UNWRITABLE, kit.folder))
    )


def held(name: str, /) -> Kit | None:
    """Returns the kit kept under a digest, `None` where nothing was cut or drawn yet."""
    return catch(Path.read_bytes, exception=OSError)(CACHE / name / "kit.json").map(_KIT.decode).default_value(None)


def pictured(path: Path, name: str, kind: Kind, /, *, panels: tuple[View | Channel, ...] = (), across: tuple[float, ...] = (), seed: int = 0) -> Outcome[Kit]:
    """Cuts a picture on disk into a kit.

    Without `panels` the picture is one frame. With them it is a sheet of square panels, one
    column a view or a map and one row a side: ours, the reference, then photographs. `across`
    states the meters each column spans. Frames wider than an agent's reader arrive as the whole
    reduced and crops at full size at places drawn by seed.

    Returns:
        Kit, the one already kept where this picture was cut before, or the fault of a file that holds no picture of 8 or 16 bits.
    """
    key = digest(path, *panels, *map(str, across), kind, str(seed), str(CROP))

    def cut(codes: Codes, /) -> Outcome[Kit]:
        rows, columns = (codes.shape[0] // (codes.shape[1] // len(panels)), len(panels)) if panels else (1, 1)
        height, width = codes.shape[0] // rows, codes.shape[1] // columns
        whole = (
            (
                Frame(
                    side=tuple(Side)[min(row, len(Side) - 1)],
                    view=View.MAPS if isinstance(panel, Channel) else panel,
                    channel=panel if isinstance(panel, Channel) else None,
                    row=max(row - len(Side) + 1, 0),
                    width=next(islice(across, column, None), None),
                ),
                codes[row * height : (row + 1) * height, column * width : (column + 1) * width],
            )
            for row in range(rows)
            for column, panel in enumerate(panels or (None,))
        )
        made = tuple(
            (
                numpy.ascontiguousarray(part),
                msgspec.structs.replace(frame, crop=crop, reduced=reduced, columns=part.shape[1], width=None if frame.width is None else frame.width * part.shape[1] * step / panel.shape[1]),
            )
            for frame, panel in whole
            for crop, reduced, step, part in parts(panel, key)
        )
        return framed(Kit(subject=name, kind=kind, digest=key, source=str(path), frames=tuple(frame for _, frame in made)), (part for part, _ in made), seed)

    return Ok(found) if (found := held(key)) is not None else read(path).bind(cut)


def framed(kit: Kit, pictures: Iterable[Codes], seed: int, /) -> Outcome[Kit]:
    """Writes the frames of a kit, checks them for void causes, lays out its pairs and keeps it."""
    codes = dict(zip((frame.file for frame in kit.frames), pictures, strict=True))
    kit.folder.mkdir(parents=True, exist_ok=True)
    pairs = tuple(paired(kit.frames, numpy.random.default_rng([seed, int(kit.digest, 16)])))

    def joined(pair: Pair, /) -> Outcome[Path]:
        halves = {Half.LEFT: codes[pair.left], Half.RIGHT: codes[pair.right]}
        shown = {half: spoiled(picture) if pair.role is Role.BAD and half is pair.made else picture for half, picture in halves.items()}
        return _written(kit.folder / pair.file, numpy.concatenate((shown[Half.LEFT], shown[Half.RIGHT]), 1))

    written = completed((*starmap(_written, ((kit.folder / name, picture) for name, picture in codes.items())), *map(joined, pairs)))
    return written.bind(lambda _: kept(msgspec.structs.replace(kit, pairs=pairs, faults=(*kit.faults, *faults(kit.frames, codes)))))


def parts(panel: Codes, key: str, /) -> Iterator[tuple[int, bool, float, Codes]]:
    """Yields a panel as it is, or reduced whole beside crops at full size where an agent's reader would shrink it, each with its crop number, whether it was reduced and by how much."""
    height, width = panel.shape[:2]
    if max(height, width) <= READER:
        yield 0, False, 1.0, panel
        return
    step = -(-max(height, width) // (STILL // 2))
    whole = OpenImageIO.ImageBufAlgo.resize(OpenImageIO.ImageBuf(numpy.ascontiguousarray(panel)), roi=OpenImageIO.ROI(0, width // step, 0, height // step))
    yield 0, True, float(step), numpy.asarray(whole.get_pixels(OpenImageIO.UINT8), numpy.uint8)
    draw = numpy.random.default_rng(int(key, 16))
    tops, lefts = (draw.integers(0, side - min(side, CROP) + 1, 4) for side in (height, width))
    yield from ((at, False, 1.0, panel[top : top + CROP, left : left + CROP]) for at, (top, left) in enumerate(zip(tops, lefts, strict=True), 1))


def paired(frames: tuple[Frame, ...], draw: numpy.random.Generator, /) -> Iterator[Pair]:
    """Lays out the blind round: ours beside the reference at one place, two pairs of two real pictures and one real picture beside a spoiled one among them, then the same pairs exchanged in a new order."""
    lit = {side: {frame.place: frame.file for frame in frames if frame.side is side and frame.channel is None and not frame.reduced} for side in Side}
    shared = [place for place in lit[Side.OURS] if place in lit[Side.REFERENCE]]
    real = [*lit[Side.REFERENCE].values(), *lit[Side.PHOTOGRAPH].values()]
    blind = [(Role.BLIND, lit[Side.OURS][shared[at]], lit[Side.REFERENCE][shared[at]], bool(draw.integers(2))) for at in sorted(draw.permutation(len(shared))[:8])]
    checks = [*((Role.PHOTOGRAPHS, *both, False) for both in islice(combinations(real, 2), 2)), *((Role.BAD, real[-1], real[0], bool(draw.integers(2))) for _ in real[:1])] if blind else []
    exchanged = [(Role.EXCHANGED, *blind[at][1:3], not blind[at][3]) for at in draw.permutation(len(blind))]
    rounds = [*blind, *(checks[at] for at in draw.permutation(len(checks))), *exchanged]
    names = {(role, made, other): f"pair-{at:02}.png" for at, (role, made, other, _) in enumerate(rounds, 1)}
    return (
        Pair(
            file=names[role, made, other],
            role=role,
            left=other if swapped else made,
            right=made if swapped else other,
            made=None if role is Role.PHOTOGRAPHS else Half.RIGHT if swapped else Half.LEFT,
            twin=names[Role.BLIND, made, other] if role is Role.EXCHANGED else "",
        )
        for role, made, other, swapped in rounds
    )


def spoiled(codes: Codes, /) -> Codes:
    """Returns a known bad picture: every block of 6 pixels one flat tone in 8 steps, as a coarse map without filtering draws."""
    block = codes[::6, ::6] // 32 * 32 + 16
    return numpy.asarray(numpy.repeat(numpy.repeat(block, 6, 0), 6, 1)[: codes.shape[0], : codes.shape[1]], dtype=numpy.uint8)


def faults(frames: tuple[Frame, ...], codes: Mapping[str, Codes], /) -> Iterator[str]:
    """Yields the void causes a program finds in our frames: a black sheet, or one flat color without relief."""
    ours = {frame: codes[frame.file] / 255.0 for frame in frames if frame.side is Side.OURS}
    flat = {frame.channel: float(picture.std()) < FLAT for frame, picture in ours.items()}
    yield from (f"{frame.file} is black" for frame, picture in ours.items() if float(picture.mean()) < BLACK and frame.channel in {None, Channel.COLOR})
    yield from (f"{Channel.COLOR} and {Channel.HEIGHT} are flat" for _ in range(flat.get(Channel.COLOR, False) and flat.get(Channel.HEIGHT, False)))


def marked(kit: Kit, picture: str, at: tuple[int, int], across: int, target: Path, /) -> Outcome[Path]:
    """Writes the crop of a picture around a place at full size, with a ring around the place."""

    def ringed(codes: Codes, /) -> Outcome[Path]:
        (x, y), reach = at, max(across // 2 + 8, 16)
        top, left = (int(numpy.clip(center - MARK // 2, 0, max(side - MARK, 0))) for center, side in ((y, codes.shape[0]), (x, codes.shape[1])))
        crop = codes[top : top + MARK, left : left + MARK].copy()
        rows, columns = numpy.ogrid[top : top + crop.shape[0], left : left + crop.shape[1]]
        crop[numpy.abs(numpy.hypot(columns - x, rows - y) - reach) < 1.5] = (255, 0, 255)
        return _written(target, crop)

    return read(kit.folder / picture).bind(ringed)


def read(path: Path, /) -> Outcome[Codes]:
    """Reads a picture as 8 bits of red, green and blue a pixel, as stored."""

    def bytes_of(codes: NDArray[numpy.uint8 | numpy.uint16], /) -> Codes:
        wide = codes.astype(numpy.uint16) >> 8 * (codes.dtype.itemsize - 1)
        return (wide[..., :3] if wide.shape[-1] >= 3 else numpy.repeat(wide[..., :1], 3, -1)).astype(numpy.uint8)

    return read_codes(path).bind(lambda found: found.map(bytes_of).to_result(Fault.of(Reason.OUTSIDE, path, member="a picture of 8 or 16 bits a channel")))


def _written(path: Path, codes: Codes, /) -> Outcome[Path]:
    buffer = OpenImageIO.ImageBuf(numpy.ascontiguousarray(codes))
    return Ok(path) if buffer.write(str(path)) else Error(Fault.of(Reason.UNWRITABLE, path, buffer.geterror()))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CACHE", "READER", "Frame", "Half", "Kit", "Pair", "Role", "Side", "digest", "framed", "held", "kept", "marked", "pictured", "read"]
