"""Compiled designs, the surfaces they form over a tile or an unwrapped object, and the planes read from those."""

from collections.abc import Callable, Generator, Iterable, Iterator, Mapping
import ctypes
from functools import cached_property
from typing import TypedDict, Unpack

from expression import Ok
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Outcome
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Channel, found, Listing, Plane, Stage
from rasm.textures.materials.maps import COVERAGE, MaterialMaps, PITCH

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DOMAINS]


class Tile(msgspec.Struct, frozen=True):
    """A plane of texels that repeats on all sides, unless its raster says what lies past an edge.

    `texels` is its side, or its rows and columns. The columns span `width` meters, or `pitch` meters
    each, or without either the width at which the design shows.
    """

    texels: int | tuple[int, int] = 2048
    width: float | None = None
    pitch: float | None = None

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        return (self.texels, self.texels) if isinstance(self.texels, int) else self.texels

    def texel(self, usual: float, /) -> float:
        """Returns the meters of one texel, `usual` the width of a design seen whole."""
        return self.pitch if self.pitch is not None else (self.width if self.width is not None else usual) / self.shape[1]


class Atlas(msgspec.Struct, frozen=True, eq=False, dict=True):
    """Texels of an unwrapped object, each at its point in meters with its coverage in a fourth lane, `charts` numbering the chart of each from 1."""

    positions: Plane
    charts: NDArray[numpy.uint32] | None = None
    pitch: float | None = None

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        rows, columns = self.positions.shape[:2]
        return rows, columns

    @cached_property
    def texel(self) -> float:
        """Meters of one texel, the usual distance between neighbors of one chart where none is stated."""
        if self.pitch is not None:
            return self.pitch
        coverage = self.positions[..., 3] > 0.0
        numbers = coverage if self.charts is None else numpy.where(coverage, self.charts.reshape(coverage.shape), 0)
        points = self.positions[..., :3]
        steps = numpy.concatenate(
            tuple(
                numpy.linalg.vector_norm(numpy.diff(places, axis=0), axis=-1)[(chart[1:] == chart[:-1]) & (chart[1:] > 0)] for places, chart in ((points, numbers), (points.swapaxes(0, 1), numbers.T))
            )
        )
        usable = steps[numpy.isfinite(steps) & (steps > 0.0)]
        return float(numpy.median(usable)) if usable.size else 0.0


# --- [RASTERS]


class GivenPlanes(TypedDict, total=False):
    """Geometry, weather inputs and replacements for individual relief passes.

    - `relief`: Heights in meters the first stage starts from
    - `normals`: Normal map, y up, to find those heights from
    - `sky`, `curvature`: Bent normal with visibility, and largest and smallest convexity in 1/m
    - `ground`, `runoff`: Bed, loose matter and water in meters, and direction and amount of water leaving a texel
    - `regions`: Region numbers
    - `hardness`, `supply`: Shares from 0 to 1 that slow or feed the erosion
    - `mesh`: Largest and smallest mesh convexity in 1/m, open fraction of sky, and an unused lane. These combine with the relief
    """

    relief: Plane
    normals: Plane
    sky: Plane
    curvature: Plane
    ground: Plane
    runoff: Plane
    regions: NDArray[numpy.uint32]
    hardness: Plane
    supply: Plane
    mesh: Plane


class ReliefPasses(TypedDict, total=False):
    """What a raster finds from the relief below the wear, each the members of its native record, 0 leaving a length or count to the raster and `None` the pass out.

    - `relaxation`: Passes over heights found from normals
    - `exposure`: Search for the sky, by default within a sixteenth of the domain
    - `weathering`: Erosion and deposition
    - `wash`: Matter water carries down the relief, `property` naming it
    - `grouping`: Connected areas of a `property` that become regions
    - `outline`: Drawn units every stage finds as its own
    - `finest`: Meters of the smallest features wear tells apart, with three sizes of 4 times the last each
    """

    relaxation: Mapping[str, object] | None
    exposure: Mapping[str, object] | None
    weathering: Mapping[str, object] | None
    wash: Mapping[str, object] | None
    grouping: Mapping[str, object] | None
    outline: Mapping[str, object] | None
    finest: float


class RasterOptions(TypedDict, total=False):
    """Choices of a raster, planes of its shape and lengths in meters. Text names a case of the listing.

    - `origin`, `turn`: Place in the material, the turn a quaternion x, y, z, w
    - `across`, `down`: What lies past the left and right and past the top and bottom edges
    - `overlap`, `feather`: Where a tile may be cut for stages that do not repeat, and the blend along that cut
    - `padding`: Texels every plane but coverage carries the edge of a chart past the atlas
    - `given`: Planes measured or drawn elsewhere
    - `passes`: What is found from the relief
    - `pace`: Seconds per command, share of the GPU and patience
    """

    origin: tuple[float, float, float]
    turn: tuple[float, float, float, float]
    across: str
    down: str
    overlap: float
    feather: float
    padding: int
    given: GivenPlanes
    passes: ReliefPasses
    pace: Mapping[str, float]


class Raster(msgspec.Struct, frozen=True, eq=False):
    """A surface over one domain, read whole or in windows.

    `write` fills the planes of some properties over a window of left, top, width and height, each
    texel the mean of a square of `reduction` texels, and yields the share done between its steps.
    """

    listing: Listing
    shape: tuple[int, int]
    texel: float
    write: Callable[[Mapping[str, Channel], tuple[int, int, int, int], int], Generator[float, None, Outcome[Iterator[tuple[str, Plane]]]]]

    def reading(self, channels: Iterable[str] | None = None, /, *, window: tuple[int, int, int, int] | None = None, reduction: int = 1) -> Generator[float, None, Outcome[MaterialMaps]]:
        """Reads properties by the names files use, by default all a texel stores, with the coverage beside them.

        `window` takes left, top, width and height in texels of the domain. Closing the generator
        before its end cancels the rest.

        Returns:
            Property planes, or a fault identifying the rejected control, texture or limit.

        Yields:
            Share done.
        """
        rows, columns = self.shape
        properties = {name: found(self.listing.channels, name, "listing") for name in (*(self.listing.stored if channels is None else channels), COVERAGE)}
        planes = yield from self.write(properties, window if window is not None else (0, 0, columns, rows), reduction)
        return planes.map(lambda held: MaterialMaps.of(self.listing, held, metadata={PITCH: str(self.texel * reduction)}))

    def maps(self, channels: Iterable[str] | None = None, /, *, window: tuple[int, int, int, int] | None = None, reduction: int = 1) -> Outcome[MaterialMaps]:
        """Reads what `reading` reads without stopping between its steps."""
        steps = self.reading(channels, window=window, reduction=reduction)
        while True:
            try:
                next(steps)
            except StopIteration as finished:
                read: Outcome[MaterialMaps] = finished.value
                return read


# --- [PROGRAMS]


class Program(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A compiled design, `substance` the last stage that forms one and `worn` whether wear follows the relief it measures."""

    library: MaterialLibrary
    substance: Stage
    worn: bool
    handle: "ctypes._Pointer[ctypes.Structure]"

    def raster(self, domain: Tile | Atlas, /, **options: Unpack[RasterOptions]) -> Outcome[Raster]:
        """Lays the design over a domain. Wear reads the sky and curvature measured on the relief below it, over the whole domain whatever window is read.

        Returns:
            The surface, whose reading runs short commands that leave the screen responsive.
        """
        match domain:
            case Tile():
                texel, edge, overlap, points = domain.texel(self.substance.width), "periodic", min(domain.shape) / 8.0, {}
            case Atlas():
                texel, edge, overlap, points = domain.texel, "clamp", 0.0, {"positions": domain.positions, "charts": domain.charts}
        rows, columns = domain.shape
        searched: ReliefPasses = {"exposure": {}, "finest": texel * min(rows, columns) / 1024.0} if self.worn else {}
        members = self.library.bound({
            "domain": {
                "placement": {"origin": options.get("origin", (0.0, 0.0, 0.0)), "texel": texel, "turn": options.get("turn", (0.0, 0.0, 0.0, 1.0))},
                **points,
                "width": columns,
                "height": rows,
                "across": options.get("across", edge),
                "down": options.get("down", edge),
                "overlap": options.get("overlap", texel * overlap),
                "feather": options.get("feather", 0.0),
                "padding": options.get("padding", 0),
            },
            "environment": {"given": options.get("given", {}), "passes": {**searched, **options.get("passes", {})}},
            "pace": options.get("pace", {}),
        })

        def write(properties: Mapping[str, Channel], window: tuple[int, int, int, int], reduction: int, /) -> Generator[float, None, Outcome[Iterator[tuple[str, Plane]]]]:
            left, top, width, height = window
            outputs = {name: self.library.texture((height // reduction, width // reduction), "f", channel.lanes) for name, channel in properties.items()}
            planes = tuple({"texture": texture, "property": properties[name].property} for name, texture in outputs.items())
            bake = self.library.record("material_bake", {**members, "planes": planes, "plane_count": len(planes), "first": {"x": left, "y": top}, "reduction": reduction})
            baked = self.library.native.called("program_bake", self.substance.name, self.handle, ctypes.byref(bake))
            yield 1.0
            return baked.map(lambda _: ((name, outputs.pop(name).read()) for name in properties))

        return Ok(Raster(self.library.listing, domain.shape, texel, write))

    def sample(self, points: Plane, channel: str, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates one property at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, lanes)` values, or a fault naming what was refused.
        """
        listed = found(self.library.listing.channels, channel, "listing")
        places = numpy.ascontiguousarray(points, numpy.float32).reshape(len(points), 3)
        values = numpy.empty((len(places), 4), numpy.float32)
        positions, output = (array.ctypes.data_as(ctypes.POINTER(self.library.native.structure(kind))) for array, kind in ((places, "packed_float3"), (values, "packed_float4")))
        sampled = self.library.native.called("program_sample", self.substance.name, self.handle, positions, len(places), footprint, listed.property, output)
        return sampled.map(lambda _: values[:, : listed.lanes])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Atlas", "GivenPlanes", "Program", "Raster", "RasterOptions", "ReliefPasses", "Tile"]
