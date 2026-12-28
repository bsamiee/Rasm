"""Surfaces ready to draw: what forms one or holds it, its physical extent and texels, what a worker draws of it and what the renderer found."""

from collections.abc import Iterator, Mapping, Sequence
from functools import partial
from itertools import starmap
from pathlib import Path
from typing import Final

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO

from rasm.mahak.subjects.captures import Provenance
from rasm.mahak.subjects.maps import Maps
from rasm.mahak.views.frames import Frame, Scale
from rasm.mahak.views.windows import Window
from rasm.rasters.analysis.texture import relief
from rasm.records.faults import accumulated, completed, Fault, Outcome, Reason
from rasm.records.hashes import content_hash, file_hash
from rasm.textures.materials.channels import MapKind

# --- [VALUES] ---------------------------------------------------------------------------

TRUSTED: Final = 0.5
MEASURED: Final = 2048

# --- [TYPES] ----------------------------------------------------------------------------


class Relief(msgspec.Struct, frozen=True):
    """Meters the full range of a height map stands for, 0 for false relief, and the level from 0 to 1 most of it lies under."""

    meters: float = 0.0
    datum: float = 1.0


class Job(msgspec.Struct, frozen=True, kw_only=True):
    """One window a worker draws, of the surface formed by the files beside it, or of the maps beside it with their relief and the meters they cover from its corner."""

    window: Window
    relief: Relief | None = None
    covered: tuple[float, float] | None = None


class Report(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a renderer found while it drew a window.

    `refused` says why nothing was drawn and `faults` why what was drawn is void. `motion` is what moves as the
    camera does, in shares of the mean color and in Oklab lightness. `whites` is the linear Rec.709 a white card in
    the plane reads in the light of each picture.
    """

    refused: tuple[str, ...] = ()
    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}
    whites: Mapping[str, tuple[float, float, float]] = {}
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}


class Drawing(msgspec.Struct, frozen=True, kw_only=True):
    """A surface with a physical extent, whatever formed it: files a worker forms it from, a `build.sh` among them run first, or the maps that hold it.

    `name` identifies all its pixels follow from. `bounds` are the meters it spans, none for a surface without an
    end, and `native` the texels its least detailed map has over them.
    """

    name: str
    provenance: Provenance
    files: Mapping[str, bytes | Path] = {}
    maps: Maps | None = None
    bounds: tuple[float, float] | None = None
    native: tuple[int, int] | None = None
    relief: Relief | None = None

    @property
    def texel(self) -> float:
        """Largest native spacing in meters, zero for a surface formed at any scale."""
        return max((meters / pixels for meters, pixels in zip(self.bounds or (), self.native or (), strict=False)), default=0.0)

    def job(self, window: Window, /) -> Job:
        """States what a worker needs to draw a window, beside the files or maps themselves."""
        match self.maps, self.bounds:
            case Maps(), (wide, high):
                covered = min(window.across, wide - window.origin[0]), min(window.across, high - window.origin[1])
                return Job(window=window, relief=self.relief or Relief(), covered=covered)
            case _:
                return Job(window=window)

    def cut(self, windows: Sequence[Window], scratch: Path, /) -> Outcome[tuple[Mapping[str, Path], ...]]:
        """Cuts the area each window covers out of every map, each map read once and no area enlarged."""
        match self.maps, self.bounds:
            case Maps(files=files), (_, _) as bounds:
                pass
            case _:
                return Ok(({},) * len(windows))

        def areas(file: Path, /) -> Iterator[Outcome[Path]]:
            image = OpenImageIO.ImageBuf(str(file))

            def written(at: int, window: Window, /) -> Outcome[Path]:
                area = sampled(image, window, bounds)
                target = scratch / f"{at}" / f"{file.stem}.tif"
                target.parent.mkdir(exist_ok=True)
                return Ok(target) if area.write(str(target)) else Error(Fault.of(Reason.UNREADABLE, file, area.geterror() or image.geterror()))

            return starmap(written, enumerate(windows))

        return completed(outcome for file in files for outcome in areas(file)).map(
            lambda held: tuple({f"maps/{target.name}": target for target in held[at :: len(windows)]} for at in range(len(windows)))
        )

    def shown(self, window: Window, frame: Frame, size: tuple[int, int], white: tuple[float, float, float] | None, /) -> Frame:
        """States a drawn picture by its real size, where on the maps it lies, how many of their texels it holds and the exposure it was taken at."""
        columns, rows = size
        scale = Scale.ASSUMED if self.maps is not None and self.maps.width is None else frame.scale
        drawn = msgspec.structs.replace(frame, columns=columns, rows=rows, resolution=min(columns, rows), white=white or frame.white, scale=scale)
        match self.bounds, self.native:
            case (dx, dy), (across, down):
                left, top, wide, high = window.region((across, down), (dx, dy))
                held = min(columns, rows, round(min(wide, high) * (frame.width or window.across) / window.across))
                match frame.origin:
                    case (_, _) if columns == rows:
                        return msgspec.structs.replace(drawn, resolution=held, origin=(left * dx / across, top * dy / down), width=wide * dx / across)
                    case _:
                        return msgspec.structs.replace(drawn, resolution=held)
            case _:
                return drawn


# --- [OPERATIONS] -----------------------------------------------------------------------


def sampled(image: OpenImageIO.ImageBuf, window: Window, bounds: tuple[float, float], /) -> OpenImageIO.ImageBuf:
    """Samples the area a window covers at its own texels, or at those of the map where the map has fewer."""
    spec = image.spec()
    x, y, width, height = window.region((spec.width, spec.height), bounds)
    left, top = spec.x + x, spec.y + y
    part = OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + width, top, top + height))
    size = tuple(min(count, max(1, round(window.texels * count * span / (total * window.across)))) for count, span, total in zip((width, height), bounds, (spec.width, spec.height), strict=True))
    return part if size == (width, height) else OpenImageIO.ImageBufAlgo.resize(part, roi=OpenImageIO.ROI(0, size[0], 0, size[1]))


def mapped(maps: Maps, /) -> Outcome[Drawing]:
    """Measures a map set: its extent, the texels of its least detailed map and the relief its heights stand for."""
    channels = maps.channels
    color = channels.get(MapKind.BASE_COLOR, next(iter(maps.files), None))
    match color:
        case None:
            return Error(Fault.of(Reason.ABSENT, maps.folder, member="material maps"))
        case Path():
            images = {path: OpenImageIO.ImageBuf(str(path)) for path in dict.fromkeys((color, *channels.values()))}
            sizes = {path: (image.spec().width, image.spec().height) for path, image in images.items()}
    match next((path for path, size in sizes.items() if min(size) < 1), None):
        case None:
            columns, rows = sizes[color]
        case unread:
            return Error(Fault.of(Reason.UNREADABLE, unread, images[unread].geterror()))
    span = (maps.width or 1.0) / min(columns, rows)
    bounds = maps.size or (span * columns, span * rows)
    native = min(size[0] for size in sizes.values()), min(size[1] for size in sizes.values())
    texel = max(bounds[0] / native[0], bounds[1] / native[1])
    across = min(*bounds, MEASURED * texel)
    sample = Window(across=across, texels=max(1, round(across / texel)), origin=(0.0, 0.0), frames=())

    def plane(file: Path, /) -> NDArray[numpy.float32]:
        return numpy.asarray(sampled(images[file], sample, bounds).get_pixels(OpenImageIO.FLOAT), numpy.float32)

    def measured(level: NDArray[numpy.float32], /) -> Relief:
        match channels:
            case {MapKind.NORMAL: facing} if sample.texels > 1:
                meters, agreement = relief(level, plane(facing)[..., :2], across)
            case {MapKind.NORMAL_DX: facing} if sample.texels > 1:
                meters, agreement = relief(level, numpy.abs(plane(facing)[..., :2] - (0.0, 1.0)), across)
            case _:
                meters, agreement = 0.0, 1.0
        stated = meters if maps.relief is None else maps.relief
        return Relief(meters=stated if agreement > TRUSTED else 0.0, datum=float(numpy.percentile(level, 99.8)))

    def drawing(depth: Relief, hashes: tuple[bytes, ...], /) -> Drawing:
        return Drawing(
            name=content_hash(Drawing, bounds, depth, tuple(zip((file.name for file in maps.files), hashes, strict=True))).hex(),
            provenance=maps.provenance,
            maps=maps,
            bounds=bounds,
            native=native,
            relief=depth,
        )

    try:
        depth = measured(plane(channels[MapKind.DISPLACEMENT])[..., 0]) if MapKind.DISPLACEMENT in channels else Relief()
    except (IndexError, ValueError) as error:
        return Error(Fault.of(Reason.UNREADABLE, maps.folder, error))
    return accumulated(map(file_hash, maps.files)).map(partial(drawing, depth))
