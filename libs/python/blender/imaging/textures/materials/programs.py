"""Compiled designs, the texels they lie on, and the surface properties read from those whole, in windows or in steps."""

from collections.abc import Callable, Generator, Iterable, Mapping
import ctypes
from functools import cached_property
import math
from types import MappingProxyType
from typing import Final, Self, Unpack

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
from typing_extensions import TypedDict

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.textures.materials.devices import Texture
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Channel, Listing, named, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialMaps, Window
from rasm.textures.materials.progress import run_steps

# --- [VALUES] ---------------------------------------------------------------------------

STEP: Final = 2**20
_MEASURED: Final = 2**20

# --- [TYPES] ----------------------------------------------------------------------------

type Planes = Mapping[str, NDArray[numpy.float32 | numpy.uint32]]
type Members = Mapping[str, float | str | tuple[float, ...] | Plane | Members]

# --- [DOMAINS]


class Domain(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True, weakref=True):
    """Texels a surface is formed on, whose arrays stay as they are while it is in use.

    `given` holds what is measured or drawn at each of them, by name:
    - `relief`: Heights in meters the first stage starts from
    - `normals`: Normal map, y up, to find those heights from
    - `sky`, `curvature`: Bent normal with visibility, and largest and smallest convexity in 1/m, in place of those a raster measures
    - `ground`, `runoff`: Bed, loose matter and water in meters, and direction and amount of water leaving a texel
    - `regions`: Region numbers
    - `hardness`, `supply`: Shares from 0 to 1 that slow or feed the erosion
    - `mesh`: Largest and smallest mesh convexity in 1/m, open fraction of sky, and an unused lane. These combine with the relief
    """

    given: Planes = MappingProxyType({})


class Tile(Domain, frozen=True, eq=False, dict=True, weakref=True):
    """A plane of texels that repeats on all sides, unless an edge says otherwise.

    - `texels`: Side, or rows and columns
    - `width`, `pitch`: Meters the columns span, or each texel. Without either the tile spans the width at which a design shows
    - `across`, `down`: What lies past the left and right and past the top and bottom edges, `periodic`, `mirror`, `clamp` or `black`.
      `clamp` on both cuts a window from a surface without end, the same texel at the same place in every window
    - `overlap`: Meters along a repeating edge within which stages that do not repeat are cut, an eighth of the shorter side where unstated and 0 for none
    - `feather`: Meters the two sides of that cut blend over
    - `stretch`: Largest share a regular spacing may change by to come round on a repeating edge. A pattern past it is cut there, and at 1 every one closes
    """

    texels: int | tuple[int, int] = 2048
    width: float | None = None
    pitch: float | None = None
    across: str = "periodic"
    down: str = "periodic"
    overlap: float | None = None
    feather: float = 0.0
    stretch: float = 1.0

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        return (self.texels, self.texels) if isinstance(self.texels, int) else self.texels

    @property
    def uv_map(self) -> str | None:
        """UV layer its maps follow, none where they repeat on all sides."""
        return None if self.across == self.down == "periodic" else "UVMap"

    @property
    def cut(self) -> bool:
        """Whether an edge that repeats is closed by a cut found along the whole of it."""
        return self.overlap != 0.0 and "periodic" in {self.across, self.down}

    def texel(self, usual: float, /) -> float:
        """Returns the meters of one texel, `usual` the width of a design seen whole."""
        return self.pitch if self.pitch is not None else (self.width if self.width is not None else usual) / self.shape[1]

    def reduced(self, step: int, /) -> Self:
        """Returns the same plane at one texel for each square of `step`, for a draft."""
        rows, columns = self.shape
        across = max(1, round(columns / step))
        down = max(1, round(rows * across / columns))
        width = self.width if self.pitch is None else self.pitch * columns
        middles = numpy.ix_(*(((numpy.arange(count) + 0.5) * size / count).astype(numpy.intp) for count, size in ((down, rows), (across, columns))))
        return msgspec.structs.replace(self, texels=(down, across), width=width, pitch=None, given={name: plane[middles] for name, plane in self.given.items()})


class Atlas(Domain, frozen=True, eq=False, dict=True, weakref=True):
    """Texels of an unwrapped object.

    - `positions`: Point of each texel in meters, its coverage in a fourth lane or every texel covered without one
    - `charts`: Chart of each texel counted from 1
    - `pitch`: Meters of one texel, measured where unstated
    - `uv_map`: UV layer the texels follow
    - `padding`: Texels the edge of a chart extends into the gutter, in every property but coverage
    """

    positions: Plane
    charts: NDArray[numpy.uint32] | None = None
    pitch: float | None = None
    uv_map: str = "UVMap"
    padding: int = 0

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        rows, columns = self.positions.shape[:2]
        return rows, columns

    @property
    def covered(self) -> NDArray[numpy.bool_]:
        """Texels the object lies under."""
        return _covered(self.positions)

    @cached_property
    def texel(self) -> float:
        """Meters of one texel, the usual distance between neighbors of one chart where none is stated."""
        if self.pitch is not None:
            return self.pitch
        rows, columns = self.shape
        every = max(1, math.isqrt(rows * columns // _MEASURED))
        first, second, both = slice(None, -1, every), slice(1, None, every), slice(None, None, every)
        charts = None if self.charts is None else self.charts.reshape(self.shape)

        def sampled(at: tuple[slice, slice], /) -> tuple[Plane, "NDArray[numpy.integer]"]:
            points = self.positions[at]
            return points[..., :3], numpy.where(_covered(points), 1 if charts is None else charts[at], 0)

        def distances(near: tuple[slice, slice], far: tuple[slice, slice], /) -> Plane:
            (start, chart), (end, other) = sampled(near), sampled(far)
            joined = (chart == other) & (chart > 0)
            return numpy.linalg.vector_norm(end[joined] - start[joined], axis=-1)

        steps = numpy.concatenate((distances((first, both), (second, both)), distances((both, first), (both, second))))
        usable = steps[numpy.isfinite(steps) & (steps > 0.0)]
        return float(numpy.median(usable)) if usable.size else 0.0

    def reduced(self, step: int, /) -> Self:
        """Returns the same object at one texel for each square of `step`, the covered one nearest its middle, for a draft."""
        rows, columns = self.shape
        down, across = -(-rows // step), -(-columns // step)
        squares = numpy.pad(self.covered, ((0, down * step - rows), (0, across * step - columns))).reshape(down, step, across, step).swapaxes(1, 2).reshape(down, across, -1)
        order = numpy.argsort(((numpy.indices((step, step)) - 0.5 * (step - 1)) ** 2).sum(axis=0), axis=None, stable=True)
        offsets = order[squares[..., order].argmax(axis=-1)]
        picked = (numpy.minimum(numpy.arange(down)[:, None] * step + offsets // step, rows - 1), numpy.minimum(numpy.arange(across) * step + offsets % step, columns - 1))
        return msgspec.structs.replace(
            self,
            positions=self.positions[picked],
            charts=None if self.charts is None else self.charts.reshape(self.shape)[picked],
            pitch=self.texel * step,
            padding=math.ceil(self.padding / step),
            given={name: plane[picked] for name, plane in self.given.items()},
        )


# --- [RASTERS]


class ReliefPasses(TypedDict, total=False, closed=True):
    """What a raster finds from the relief below the wear, each the members of its native record, 0 leaving a length or count to the raster and `None` the pass out.

    - `relaxation`: Passes over heights found from normals
    - `exposure`: Search for the sky, by default within a sixteenth of the domain
    - `weathering`: Erosion and deposition
    - `wash`: Matter water carries down the relief, `property` naming it
    - `grouping`: Connected areas of a `property` that become regions
    - `outline`: Drawn units every stage finds as its own
    - `finest`: Meters of the smallest features wear tells apart, with three sizes of 4 times the last each
    """

    relaxation: Members | None
    exposure: Members | None
    weathering: Members | None
    wash: Members | None
    grouping: Members | None
    outline: Members | None
    finest: float


class RasterOptions(TypedDict, total=False, closed=True):
    """Where a design lies on a domain and how it is formed there.

    - `origin`, `turn`: Point of the material in meters under the first corner, or under the origin of an atlas, and its rotation as a quaternion x, y, z, w
    - `passes`: What is found from the relief
    - `pace`: Seconds per command, share of the GPU and patience, by `command`, `share` and `timeout`
    """

    origin: tuple[float, float] | tuple[float, float, float]
    turn: tuple[float, float, float, float]
    passes: ReliefPasses
    pace: Mapping[str, float]


class Raster(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A surface over the texels of one domain, read whole, in windows or in steps.

    `read` forms some properties over a window, each output texel the mean of a square of `reduction`
    texels. It yields the share done after each step and returns their planes by name, one texel for a
    property that is the same everywhere. A raster over several surfaces is one more such function.
    """

    listing: Listing
    shape: tuple[int, int]
    texel: float
    uv_map: str | None = None
    read: Callable[[Mapping[str, Channel], Window, int], Generator[float, None, Outcome[Mapping[str, Plane]]]]

    def reading(self, channels: str | Iterable[str] | None = None, /, *, window: Window | None = None, reduction: int = 1) -> Generator[float, None, Outcome[MaterialMaps]]:
        """Reads properties by the names files use, by default all a texel stores, with the coverage beside them.

        `window` counts texels of the domain. Closing the generator between two steps forms nothing more.

        Returns:
            Property planes, or a fault for a name the listing lacks, a window outside the domain or a surface that cannot be formed.

        Yields:
            Share done.
        """
        rows, columns = self.shape
        area = Window(0, 0, columns, rows) if window is None else window
        names = self.listing.stored if channels is None else (channels,) if isinstance(channels, str) else channels
        ends = ((area.left, area.width, columns), (area.top, area.height, rows))
        fits = reduction > 0 and all(first >= 0 and 0 < size <= most - first and size % reduction == 0 for first, size, most in ends)
        placed = Ok(area) if fits else Error(Fault.of(Reason.OUTSIDE, "window", area, member=f"multiples of {reduction} texels within {columns} by {rows}"))
        match combined(accumulated(map(self.listing.channel, dict.fromkeys((*names, COVERAGE)))), placed).map(lambda found, held: (found, held)):
            case Ok((found, held)):
                planes = yield from self.read({channel.exchange: channel for channel in found}, held, reduction)
                shape = (held.height // reduction, held.width // reduction)
                return planes.map(lambda values: MaterialMaps(self.listing, values, shape, pitch=self.texel * reduction, uv_map=self.uv_map))
            case Error(faults):
                return Error(faults)

    def maps(self, channels: str | Iterable[str] | None = None, /, *, window: Window | None = None, reduction: int = 1) -> Outcome[MaterialMaps]:
        """Reads what `reading` reads without stopping between its steps."""
        return run_steps(self.reading(channels, window=window, reduction=reduction))


# --- [PROGRAMS]


class Program(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A compiled design, whose rasters several threads can read at a time.

    - `name`: Stage that gives the material its substance
    - `width`: Meters across which a picture shows it
    - `worn`: Whether wear follows the relief measured below it
    - `gathers`: Whether a texel reads the surface around it
    - `pictures`: Images it shows, shared with every other program that shows one of them
    """

    library: MaterialLibrary
    name: str
    width: float
    worn: bool
    gathers: bool
    pictures: tuple[Texture, ...]
    handle: "ctypes._Pointer[ctypes.Structure]"

    def raster(self, domain: Tile | Atlas, /, **options: Unpack[RasterOptions]) -> Outcome[Raster]:
        """Lays the design over a domain, whose planes the device takes once for as long as the domain lives.

        A reading takes one step for about a million texels. It takes a single one for its window where a
        texel reads the surface around it or an edge is closed by a cut, as each step would find those again.

        Returns:
            The surface, or a fault for an option, member or case nothing has and for a plane of another size.
        """
        match domain:
            case Tile():
                supplied: Planes = {}
                texel, joined, margin = domain.texel(self.width), domain.cut, 0
                overlap = texel * min(domain.shape) / 8.0 if domain.overlap is None else domain.overlap
                edges = {"across": domain.across, "down": domain.down, "overlap": overlap, "feather": domain.feather}
            case Atlas(positions=positions, charts=charts):
                texel, joined, margin = domain.texel, False, domain.padding
                supplied = {"positions": positions} if charts is None else {"positions": positions, "charts": charts}
                edges = {"across": "clamp", "down": "clamp", "padding": margin}
        rows, columns = domain.shape
        passes = options.get("passes", {})
        searched: ReliefPasses = {"exposure": {}, "finest": texel * min(rows, columns) / 1024.0} if self.worn else {}
        step = None if joined or self.gathers or passes or domain.given else STEP

        def laid(planes: Mapping[str, Texture], /) -> Outcome[Raster]:
            placement = {"origin": options.get("origin", (0.0, 0.0)), "texel": texel, "turn": options.get("turn", (0.0, 0.0, 0.0, 1.0))}
            members = {
                "domain": {"placement": placement, "width": columns, "height": rows, **edges, **{name: planes[name] for name in supplied}},
                "environment": {"given": {name: planes[name] for name in domain.given}, "passes": self.library.bound({**searched, **passes})},
                "pace": options.get("pace", {}),
            }

            def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
                return stepped(lambda part: self._formed(members, properties, part, reduction), window, reduction, step=step, margin=margin)

            return self.library.record("material_bake", members, "raster").map(lambda _: Raster(listing=self.library.listing, shape=domain.shape, texel=texel, uv_map=domain.uv_map, read=read))

        planes = {**supplied, **domain.given}
        strays = ((name, plane.shape[:2]) for name, plane in planes.items() if plane.shape[:2] != domain.shape)
        refused = (Error(Fault.of(Reason.OUTSIDE, name, size, member=f"planes of {rows} rows and {columns} columns")) for name, size in strays)
        known = (named(RasterOptions.__annotations__, name, "raster") for name in options)
        return accumulated((*known, *refused)).bind(lambda _: laid(self.library.uploaded(domain, planes)))

    def _formed(self, members: Mapping[str, object], properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Outcome[Mapping[str, Plane]]:
        library = self.library
        outputs = {name: library.device.made((window.height // reduction, window.width // reduction), channel.lanes) for name, channel in properties.items()}
        planes = tuple({"texture": texture, "property": properties[name].property} for name, texture in outputs.items())
        stated = library.record("material_bake", {**members, "planes": planes, "plane_count": len(planes), "first": {"x": window.left, "y": window.top}, "reduction": reduction}, "raster")
        baked = stated.bind(lambda bake: library.native.called("program_bake", self.name, self.handle, ctypes.byref(bake)))
        return baked.map(lambda _: {name: texture.read() for name, texture in outputs.items()})

    def sample(self, points: Plane, channel: str, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates one property at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, lanes)` values, or a fault naming what was refused.
        """
        library = self.library
        places = numpy.ascontiguousarray(points, numpy.float32)
        if places.ndim != 2 or places.shape[1] != 3:
            return Error(Fault.of(Reason.OUTSIDE, "points", places.shape, member="rows of x, y and z in meters"))

        def sampled(listed: Channel, /) -> Outcome[Plane]:
            values = numpy.empty((len(places), 4), numpy.float32)
            positions, output = (array.ctypes.data_as(ctypes.POINTER(library.native.structure(kind))) for array, kind in ((places, "packed_float3"), (values, "packed_float4")))
            return library.native.called("program_sample", self.name, self.handle, positions, len(places), footprint, listed.property, output).map(lambda _: values[:, : listed.lanes])

        return library.listing.channel(channel).bind(sampled)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _covered(positions: Plane, /) -> NDArray[numpy.bool_]:
    return positions[..., 3] > 0.0 if positions.shape[-1] > 3 else numpy.ones(positions.shape[:2], numpy.bool_)


def stepped(form: Callable[[Window], Outcome[Mapping[str, Plane]]], window: Window, reduction: int, /, *, step: int | None, margin: int = 0) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
    """Forms a window in bands of about `step` texels, or all at once without one.

    Bands are formed with `margin` rows more on each side, which are dropped. A plane is allocated once its
    property varies and takes each band in place.

    Returns:
        Plane of each property, or the fault of the first band refused.

    Yields:
        Share of the window done.
    """
    height, width = window.height // reduction, window.width // reduction
    rows = height if step is None else min(height, max(1, 4 * margin, step // (window.width * reduction)))
    first, planes = dict[str, Plane](), dict[str, Plane]()
    for band in Window.cut((height, width), (rows, width)):
        top, bottom = max(0, band.top - margin), min(height, band.top + band.height + margin)
        match form(Window(window.left, window.top + top * reduction, window.width, (bottom - top) * reduction)):
            case Error(faults):
                return Error(faults)
            case Ok(formed):
                for name, plane in formed.items():
                    part = plane[band.top - top :][: band.height]
                    even = first.setdefault(name, part[:1, :1].copy())
                    if name not in planes and (part != even).any():
                        planes[name] = plane if rows == height else numpy.empty((height, width, plane.shape[-1]), numpy.float32)
                        planes[name][: band.top] = even
                    if name in planes and planes[name] is not plane:
                        planes[name][band.top :][: band.height] = part
        yield (band.top + band.height) / height
    return Ok({**first, **planes})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Atlas", "Domain", "Program", "Raster", "RasterOptions", "ReliefPasses", "Tile"]
