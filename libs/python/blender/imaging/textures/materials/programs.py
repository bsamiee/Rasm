"""Compiled designs, the texels they lie on, and the surface properties read from those whole, in windows or in steps."""

from collections.abc import Callable, Collection, Generator, Iterable, Mapping
import ctypes
from functools import cached_property
import math
from queue import Empty, LifoQueue
from types import MappingProxyType
from typing import Literal, override, Self, Unpack

from expression import Error, Ok, Result
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from typing_extensions import TypedDict

from rasm.bindings.library import Handle
from rasm.bindings.metal import Texture
from rasm.records.faults import accumulated, combined, Fault, keyed, named, Outcome, Reason
from rasm.records.progress import run_steps
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Channel, Listing, Plane, Transform
from rasm.textures.materials.maps import COVERAGE, in_bands, MaterialMaps, Window

# --- [TYPES] ----------------------------------------------------------------------------

type Members = Mapping[str, float | str | tuple[float, ...] | Members | None]

# --- [DOMAINS]


class Supply(msgspec.Struct, frozen=True, eq=False, weakref=True):
    """What is known of a surface before a design forms it, in place of what a raster finds by itself, over its domain at any size. Where it holds no number, or 0 for a name, nothing is known.

    - `plane`: Lanes of the properties beside each other, at most four, whole numbers for names
    - `properties`: What they hold, by the names files use. `coverage` is the share of the place the others hold on. `height` is the face of the surface, and `geometry_normal`, y up
      and alone in its plane, gives the relief where no height does. A name such as `element` or `region` takes one lane and stands beside names alone. `sky` with `visibility`,
      `convexity`, `dustfall` and `rain` stand for what a raster measures
    - `radius`: Meters a convexity or a sky was measured within, 0 for no size. A stage reads between two, and from the last past it, so an object is measured at the `radii` of the
      program. Of two for one property and radius the later lies over the earlier
    - `basis`: The `finished` surface, whose height is the face itself, or the `object` alone, which the relief of the design starts from
    """

    plane: NDArray[numpy.float32 | numpy.uint32]
    properties: tuple[str, ...]
    radius: float = 0.0
    basis: Literal["finished", "object"] = "finished"


class Domain(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True, weakref=True):
    """Texels a surface is formed on, with what is `given` of it, whose arrays stay as they are while it is in use."""

    given: tuple[Supply, ...] = ()

    @property
    def planes(self) -> Mapping[str, NDArray[numpy.float32 | numpy.uint32]]:
        """What says where its texels lie, by the names the library gives them, nothing for a plane."""
        return {}


class Tile(Domain, frozen=True, eq=False, dict=True, weakref=True):
    """A plane of texels that repeats on all sides, unless an edge says otherwise.

    - `texels`: Side, or rows and columns
    - `width`, `pitch`: Meters the columns span, or each texel. Without either the tile spans the width at which a design shows
    - `across`, `down`: What lies past the left and right and past the top and bottom edges, `periodic`, `mirror`, `clamp` or `black`.
      `clamp` on both cuts a window from a surface without end, the same texel at the same place in every window
    - `overlap`: Meters along a repeating edge within which stages that do not repeat are cut, as many as the design is usually given where unstated and 0 for none
    - `feather`: Meters the two sides of that cut blend over, as many as usual where unstated
    - `stretch`: Largest share a regular spacing may change by to come round on a repeating edge. A pattern past it is cut there, and at 1 every one closes
    """

    texels: int | tuple[int, int] = 2048
    width: float | None = None
    pitch: float | None = None
    across: str = "periodic"
    down: str = "periodic"
    overlap: float | None = None
    feather: float | None = None
    stretch: float = 1.0

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        return (self.texels, self.texels) if isinstance(self.texels, int) else self.texels

    @property
    def uv_map(self) -> str | None:
        """UV layer its maps follow, none where they repeat on all sides."""
        return None if all(self.repeats) else "UVMap"

    @property
    def repeats(self) -> tuple[bool, bool]:
        """Whether its rows, and its columns, go on at the opposite side."""
        return self.down == "periodic", self.across == "periodic"

    @property
    def span(self) -> float | None:
        """Meters the columns span, none where the design decides."""
        return self.width if self.pitch is None else self.pitch * self.shape[1]

    def texel(self, usual: float, /) -> float:
        """Returns the meters of one texel, `usual` the width of a design seen whole."""
        return (usual if self.span is None else self.span) / self.shape[1]

    def reduced(self, step: int, /) -> Self:
        """Returns the same plane at one texel for each square of `step`, for a draft."""
        rows, columns = self.shape
        across = max(1, round(columns / step))
        return msgspec.structs.replace(self, texels=(max(1, round(rows * across / columns)), across), width=self.span, pitch=None)


class Atlas(Domain, frozen=True, eq=False, dict=True, weakref=True):
    """Texels of an unwrapped object.

    - `positions`: Point of each texel in meters, its coverage in a fourth lane or every texel covered without one
    - `charts`: Number of the chart each texel lies in or past the border of, as `MeshAtlas.sites` gives it. Its top bit is set where the picture lies mirrored over the
      surface, seen from outside, and tells which side is out
    - `slots`: Material slot of each texel, for a raster of one `slot` alone
    - `pitch`: Meters of one texel, measured where unstated
    - `uv_map`: UV layer the texels follow
    - `padding`: Texels the edge of a chart extends into the gutter, in every property but coverage
    """

    positions: Plane
    charts: NDArray[numpy.uint32] | None = None
    pitch: float | None = None
    uv_map: str = "UVMap"
    padding: int = 0
    slots: NDArray[numpy.uint32] | None = None

    @property
    def shape(self) -> tuple[int, int]:
        """Rows and columns."""
        rows, columns = self.positions.shape[:2]
        return rows, columns

    @property
    def repeats(self) -> tuple[bool, bool]:
        """Whether its rows, and its columns, go on at the opposite side, which those of an object never do."""
        return False, False

    @property
    @override
    def planes(self) -> Mapping[str, NDArray[numpy.float32 | numpy.uint32]]:
        """Its positions, charts and slots, those it has."""
        return {name: plane for name, plane in (("positions", self.positions), ("charts", self.charts), ("slots", self.slots)) if plane is not None}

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
        every = max(1, math.isqrt(rows * columns // 2**20))
        first, second, both = slice(None, -1, every), slice(1, None, every), slice(None, None, every)
        charts = numpy.broadcast_to(numpy.uint32(1), self.shape) if self.charts is None else self.charts.reshape(self.shape)

        def distances(
            near: "tuple[slice[int | None, int | None, int], slice[int | None, int | None, int]]", far: "tuple[slice[int | None, int | None, int], slice[int | None, int | None, int]]", /
        ) -> Plane:
            start, end = self.positions[near], self.positions[far]
            joined = (charts[near] == charts[far]) & (charts[near] > 0) & _covered(start) & _covered(end)
            return numpy.asarray(numpy.linalg.vector_norm(end[joined, :3] - start[joined, :3], axis=-1), numpy.float32)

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
            slots=None if self.slots is None else self.slots.reshape(self.shape)[picked],
            pitch=self.texel * step,
            padding=math.ceil(self.padding / step),
            given=tuple(msgspec.structs.replace(held, plane=held.plane[picked]) if held.plane.shape[:2] == self.shape else held for held in self.given),
        )


# --- [RASTERS]


class RasterOptions(TypedDict, total=False, closed=True):
    """Where a design lies on a domain and how it is formed there.

    - `origin`, `turn`: Point of the material in meters under the first corner, or under the origin of an atlas, and its rotation as a quaternion x, y, z, w
    - `slot`: Number in the `slots` of an atlas whose texels it forms, every covered one without it
    - `object`, `instance`, `face`: Numbers of what wears it, from which everything random starts, so two walls of one design differ
    - `pictures`: Images in place of the design's own, by their places in it, so many surfaces share one program
    - `passes`: What is found from the relief below the wear, by the members of `material_passes`. `exposure`, `weathering`, `wash`, `grouping` and `outline` take
      the members of their own records, 0 leaving a length or count to the raster and `None` the pass out. `cycles`, as `(4,)`, is how often heights found from
      normals are settled, and `finest` the meters of the smallest features wear tells apart
    - `memory`: Share of the free memory it may hold, a quarter where unstated
    - `pace`: Seconds per command, share of the GPU and patience, by `command`, `share` and `timeout`
    """

    origin: tuple[float, float] | tuple[float, float, float]
    turn: tuple[float, float, float, float]
    slot: int
    object: int
    instance: int
    face: int
    pictures: Mapping[str, Plane]
    passes: Members
    memory: float
    pace: Mapping[str, float]


class Cost(msgspec.Struct, frozen=True, kw_only=True):
    """What reading a whole surface takes.

    - `bytes`, `least`, `allowed`: Memory it holds beside the planes read, the least it can do with, and what it may hold
    - `seconds`: Time at its pace, none until every stage has run once
    - `parts`: Parts it is formed in, one after another
    """

    bytes: int
    least: int
    allowed: int
    seconds: float | None
    parts: int


class Raster(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A surface over the texels of one domain, read whole, in windows or in steps.

    `read` forms some properties over a window, each output texel the mean of a square of `reduction`
    texels. It yields the share done after each step and returns their planes by name, one texel for a
    property that is the same everywhere. A raster over several surfaces is one more such function.
    `cost` tells what a whole reading takes, where that is known. `repeats` states whether the rows, and
    the columns, go on at the opposite side. `edited` lays the program of a changed design over the same
    texels with what is known of the surface now, `domain.given` where nothing moved, and goes on from what
    the stages before the change found, which this raster finds anew if it is read again.
    """

    listing: Listing
    shape: tuple[int, int]
    texel: float
    uv_map: str | None = None
    repeats: tuple[bool, bool] = (True, True)
    read: Callable[[Mapping[str, Channel], Window, int], Generator[float, None, Outcome[Mapping[str, Plane]]]]
    cost: Callable[[], Cost] | None = None
    edited: Callable[["Program", tuple[Supply, ...]], Outcome["Raster"]] | None = None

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
        match combined(accumulated(map(self.listing.channel, dict.fromkeys((*names, COVERAGE)))), placed).outcome:
            case Ok((found, held)):
                planes = yield from self.read({channel.exchange: channel for channel in found}, held, reduction)
                shape = (held.height // reduction, held.width // reduction)
                repeats = (self.repeats[0] and held.height == rows, self.repeats[1] and held.width == columns)
                return planes.map(lambda values: MaterialMaps(self.listing, values, shape, pitch=self.texel * reduction, uv_map=self.uv_map, repeats=repeats))
            case Error(faults):
                return Error(faults)

    def maps(self, channels: str | Iterable[str] | None = None, /, *, window: Window | None = None, reduction: int = 1) -> Outcome[MaterialMaps]:
        """Reads what `reading` reads without stopping between its steps."""
        return run_steps(self.reading(channels, window=window, reduction=reduction))


# --- [PATTERNS]


class Spacing(msgspec.Struct, frozen=True, kw_only=True):
    """A regular pattern of a design, and what repeating it on a tile does to it.

    - `place`, `pattern`: Record that lays it, as an edit takes it, and its number there, which name it after an edit too
    - `steps`, `angle`: Two steps in meters after which it comes round as designed, right and down in its own frame, and the radians that frame is turned by
    - `spacing`: Share the distances between its lines change by, across and along them, below 0 for closer
    - `lean`: Radians those lines turn
    - `change`: Both as the one share the `stretch` of a tile is compared with, under 0.0001 where the pattern closes as designed
    - `cuts`: Sides where the tile cuts the pattern instead, `across` or `down`
    - `edits`: Number nearest the stated one that closes the pattern and the `change` it leaves, for the place of each length or angle that moves it
    """

    place: str
    pattern: int
    steps: tuple[tuple[float, float], tuple[float, float]]
    angle: float
    spacing: tuple[float, float]
    lean: tuple[float, float]
    change: float
    cuts: frozenset[str]
    edits: Mapping[str, tuple[float, float]]


class Closing(msgspec.Struct, frozen=True, kw_only=True):
    """What repeating a design on a tile does to its regular patterns.

    - `widths`, `heights`: Nearest shorter and longer side in meters that every pattern closes on, `None` where there is none within 64 times the side asked for
    """

    patterns: tuple[Spacing, ...]
    widths: tuple[float | None, float | None]
    heights: tuple[float | None, float | None]


# --- [PROGRAMS]


class _Bake(msgspec.Struct, frozen=True, eq=False):
    """A native bake, which one window holds at a time, with the planes and pictures it reads in place.

    `lying` is how it lies on its domain, which another program has to share to go on with it, and `around` what is known and found of the surface there. `begun` holds the textures of a window that was stopped, as the bake would go
    on with that window if those of the next one took their addresses.
    """

    handle: Handle
    lying: Mapping[str, object]
    planes: Mapping[str, Texture]
    around: Mapping[str, object]
    pictures: Mapping[str, Texture]
    begun: Mapping[str, Texture] = MappingProxyType({})


class Program(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A compiled design, whose rasters several threads can read at a time.

    - `name`: Stage that gives the material its substance
    - `width`: Meters across which a picture shows it
    - `places`: Places of its images in the design, in the order it was compiled with them
    - `pictures`: Images it shows, shared with every other program that shows one of them
    - `native`: The compiled program, which a record that shows it takes
    """

    library: MaterialLibrary
    name: str
    width: float
    places: tuple[str, ...]
    pictures: tuple[Texture, ...]
    native: Handle

    @property
    def radii(self) -> tuple[float, ...]:
        """Meters within which the design reads convexity, the least first, so an object is measured at those alone."""
        read = self.library.native.functions["material_program_radii_read"]
        count = msgspec.convert(read(self.native, None, 0), int)
        radii = (ctypes.c_float * count)()
        read(self.native, radii, count)
        return tuple(radii)

    def raster(self, domain: Tile | Atlas, /, **options: Unpack[RasterOptions]) -> Outcome[Raster]:
        """Lays the design over a domain, whose planes the device takes once for as long as the domain lives.

        What the whole domain decides, such as where water runs or a tile is cut, is found once for every
        window read from it. Several readings can go on at a time, each finding that for itself.

        Returns:
            The surface, or a fault for an option, member or case nothing has, for a plane of another size and for a domain the design cannot be laid on.
        """
        return self._over(domain, domain.given, options, LifoQueue())

    def _spacing(self, domain: Tile | Atlas, /) -> tuple[float, Mapping[str, object]]:
        native, (rows, columns) = self.library.native, domain.shape
        match domain:
            case Tile():
                usual = native.read("material_program_domain_read", self.native, domain.span or 0.0, columns, rows)
                overlap, feather = (held if stated is None else stated for held, stated in ((usual.overlap, domain.overlap), (usual.feather, domain.feather)))
                texel, edges = usual.placement.texel, {"across": domain.across, "down": domain.down, "overlap": overlap, "feather": feather, "stretch": domain.stretch}
            case Atlas():
                texel, edges = domain.texel, {"across": "clamp", "down": "clamp", "padding": domain.padding}
        return texel, edges

    def _supplies(self, given: tuple[Supply, ...], /) -> Outcome[tuple[Mapping[str, object], ...]]:
        def supplied(held: Supply, /) -> Outcome[Mapping[str, object]]:
            def stated(textures: Mapping[str, Texture], channels: tuple[Channel, ...], /) -> Mapping[str, object]:
                lanes = tuple({"property": term.property, "lane": lane} for term in channels for lane in range(1 if term.transform is Transform.IDENTITY else term.lanes))
                return {"texture": textures["plane"], "lanes": lanes, "radius": held.radius, "basis": held.basis}

            return combined(self.library.held(held, {"plane": held.plane}), accumulated(map(self.library.listing.channel, held.properties))).map(stated)

        return accumulated(map(supplied, given))

    def _over(self, domain: Tile | Atlas, given: tuple[Supply, ...], options: RasterOptions, idle: LifoQueue[_Bake], /) -> Outcome[Raster]:
        """Lays the design over a domain, going on with an idle bake that lies on it the same way."""
        native, (rows, columns), pictures = self.library.native, domain.shape, options.get("pictures", {})

        def laid(planes: Mapping[str, Texture], shown: Mapping[str, Texture], supplies: tuple[Mapping[str, object], ...], /) -> Outcome[Raster]:
            texel, edges = self._spacing(domain)
            record = native.records.record
            placement = {"origin": options.get("origin", (0.0, 0.0)), "texel": texel, "turn": options.get("turn", (0.0, 0.0, 0.0, 1.0))}
            lying = {"placement": placement, "width": columns, "height": rows, **edges, "slot": options.get("slot", 0)}
            texels = {name: planes[name] for name in domain.planes if name != "slots" or "slot" in options}
            worn = {"textures": tuple(map(shown.get, self.places)), **{name: number for name, number in options.items() if name in {"object", "instance", "face"}}}
            around = {"supplies": supplies, "passes": options.get("passes", {})}

            def baked(instance: ctypes.Structure, area: ctypes.Structure, environment: ctypes.Structure, pace: ctypes.Structure, /) -> Outcome[Raster]:
                def created() -> Outcome[_Bake]:
                    made = native.create("material_bake_create", self.name, self.native, *map(ctypes.byref, (instance, area, environment)), options.get("memory", 0.0), pace)
                    return made.map(lambda handle: _Bake(handle, lying, planes, around, shown))

                match _taken(idle):
                    case Ok(held) if held.lying == lying:
                        moved = None if held.around == around else ctypes.byref(environment)
                        changed = native.call("material_bake_edit", self.name, held.handle, self.native, ctypes.byref(instance), moved)
                        first = changed.map(lambda _: msgspec.structs.replace(held, around=around, pictures=shown))
                    case Ok(held):
                        idle.put(held)
                        first = created()
                    case _:
                        first = created()
                return first.map(lambda bake: self._laid(domain, options, texel, bake, created))

            return combined(
                record("material_instance", worn), record("material_domain", {**lying, **texels}), record("material_environment", around), record("scheduling_pace", options.get("pace", {}), "pace")
            ).bind(baked)

        def uploaded() -> Outcome[Raster]:
            shown = keyed((place, self.library.uploaded(plane)) for place, plane in pictures.items())
            return combined(self.library.held(domain, domain.planes), shown, self._supplies(given)).bind(laid)

        strays = ((name, plane.shape[:2]) for name, plane in domain.planes.items() if plane.shape[:2] != domain.shape)
        known = (
            *(named("raster", name, RasterOptions.__annotations__) for name in options),
            *(Error(Fault.of(Reason.OUTSIDE, name, size, member=f"planes of {rows} rows and {columns} columns")) for name, size in strays),
            *(named("design", place, dict.fromkeys(self.places)) for place in pictures),
        )
        return accumulated(known).bind(lambda _: uploaded())

    def _laid(self, domain: Tile | Atlas, options: RasterOptions, texel: float, bake: _Bake, created: Callable[[], Outcome[_Bake]], /) -> Raster:
        """Reads from one bake, a window that is formed while another holds it taking one of its own."""
        native, idle = self.library.native, LifoQueue[_Bake]()
        idle.put(bake)

        def read(properties: Mapping[str, Channel], window: Window, reduction: int, /) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
            texels = 4 * sum(4 if channel.lanes == 3 else channel.lanes for channel in properties.values()) * (window.width // reduction)
            return stepped(lambda part: self._formed(idle, created, properties, part, reduction), window, reduction, rows=2**30 // texels)

        def cost() -> Cost:
            found = native.read("material_bake_cost_read", bake.handle)
            return Cost(bytes=found.bytes, least=found.least, allowed=found.allowed, seconds=None if math.isnan(found.seconds) else found.seconds, parts=found.parts)

        def edited(program: Program, given: tuple[Supply, ...], /) -> Outcome[Raster]:
            return program._over(domain, given, options, idle if program.library is self.library else LifoQueue())

        return Raster(listing=self.library.listing, shape=domain.shape, texel=texel, uv_map=domain.uv_map, repeats=domain.repeats, read=read, cost=cost, edited=edited)

    def _formed(
        self, idle: LifoQueue[_Bake], created: Callable[[], Outcome[_Bake]], properties: Mapping[str, Channel], window: Window, reduction: int, /
    ) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
        native, shape = self.library.native, (window.height // reduction, window.width // reduction)

        def begun(outputs: Mapping[str, Texture], /) -> Outcome[tuple[Mapping[str, Texture], ctypes.Structure, _Bake]]:
            planes = tuple({"texture": texture, "lanes": ({"property": properties[name].property},), "lane_count": 0} for name, texture in outputs.items())
            record = native.records.record("material_window", {"planes": planes, "first": {"x": window.left, "y": window.top}, "reduction": reduction})
            return record.bind(lambda held: _taken(idle).or_else_with(lambda _: created()).map(lambda bake: (outputs, held, bake)))

        match keyed((name, self.library.create((*shape, channel.lanes))) for name, channel in properties.items()).bind(begun):
            case Error(faults):
                return Error(faults)
            case Ok((outputs, record, bake)):
                share = ctypes.c_double()
                try:
                    while share.value < 1.0:
                        match native.call("material_bake_write", self.name, bake.handle, ctypes.byref(record), None, 1, None, ctypes.byref(share)):
                            case Error(faults):
                                return Error(faults)
                            case Ok(_):
                                yield share.value
                finally:
                    idle.put(msgspec.structs.replace(bake, begun=outputs if share.value < 1.0 else {}))
                return Ok({name: numpy.ascontiguousarray(texture.read()[..., : properties[name].lanes], numpy.float32) for name, texture in outputs.items()})

    def picture(
        self,
        pixels: int | tuple[int, int] = 512,
        /,
        *,
        form: str = "plane",
        toward: tuple[float, float, float] = (0.0, 0.0, 1.0),
        distance: float = 0.0,
        share: float = 1.0,
        depth: float = 1.0,
        method: str = "traced",
        samples: int | None = None,
        pace: Mapping[str, float] = MappingProxyType({}),
    ) -> Generator[float, None, Outcome[Plane]]:
        """Draws the material in the light the library shows its looks in, on a machine with a GPU.

        Args:
            pixels: Side of the picture, or its rows and columns.
            form: `plane`, `sphere` or `cube`, as large as a picture shows the material.
            toward: Direction from the middle of the form to the camera, z out of the plane.
            distance: Radii of the form from there to the camera, 0 without perspective.
            share: Part of the form the picture shows around its middle.
            depth: Scale of relief and its shadows, 1 as baked and 0 for a flat face.
            method: `traced` for the paths of light, `shaded` for filtered light with local shadows, or `formed` for the same with the surface sharp at every pixel.
            samples: Samples of each pixel, as many as usual without it.
            pace: Seconds per command, share of the GPU and patience, by `command`, `share` and `timeout`.

        Returns:
            Linear Rec.709 with coverage in a fourth lane, the top row first.

        Yields:
            Share of the samples drawn.
        """
        native, (rows, columns), batch = self.library.native, (pixels, pixels) if isinstance(pixels, int) else pixels, 8
        record, methods = native.records.record, native.records.listing.interface.cases["material_method"]
        prepared = combined(
            native.create(
                "material_scene_create", self.name, native.handle, shapes=[{"surfaces": ({"program": self, "depth": numpy.array([depth], numpy.float32)},), "form": form}], count=1, cancelled=None
            ),
            record("material_view", {"toward": toward, "distance": distance, "share": share}),
            self.library.create((rows, columns, 4)).bind(lambda texture: record("material_picture", {"radiance": texture}).map(lambda target: (texture, target))),
            record("scheduling_pace", pace, "pace"),
            named("picture", method, methods),
        )
        match prepared.outcome:
            case Error(faults):
                return Error(faults)
            case Ok((scene, view, drawn, paced, way)):
                texture, target = drawn
                shot = native.read("material_scene_shot_read", scene, view, columns / rows)
                total, shot.sampling.method = int(shot.sampling.samples) if samples is None else samples, way
                for start in range(0, total, batch):
                    shot.sampling.samples = min(batch, total - start)
                    match native.call("material_scene_render", self.name, scene, None, ctypes.byref(shot), 1, ctypes.byref(target), paced, None):
                        case Error(faults):
                            return Error(faults)
                        case Ok(_):
                            yield min(start + batch, total) / total
                return Ok(numpy.ascontiguousarray(texture.read(), numpy.float32))

    def closing(self, tile: Tile, /, *, places: Collection[str] | None = None) -> Outcome[Closing]:
        """Tells what a tile does to the regular patterns of the design, with the sizes and the numbers that close them.

        For example, `design.edited({place: number})` closes a pattern by one of its `edits`. The first call
        forms each pattern on the device and later ones take what it found, so a slider can ask as it moves.

        Args:
            tile: Tile that repeats, its `stretch` the most a pattern may change by.
            places: Records whose patterns the sizes have to close, all of them where unstated.

        Returns:
            Every pattern with the nearest sizes, or a fault where one cannot be formed.
        """
        native = self.library.native
        structure, sides = native.records.structure, native.records.listing.interface.cases["shading_pattern_side_flags"]
        texel, (rows, columns), (down, across) = tile.texel(self.width), tile.shape, tile.repeats
        ends = structure("material_tile")(width=columns * texel * across, height=rows * texel * down, stretch=tile.stretch)
        laid, count = ctypes.POINTER(structure("material_spacing"))(), ctypes.c_size_t()

        def pattern(row: ctypes.Structure, /) -> Spacing:
            fit, steps = native.read("material_spacing_fit_read", row.steps, ends), row.steps
            moved = ((control.place.decode(), native.read("material_spacing_value_read", steps, control.number, ends)) for control in row.controls[: row.control_count])
            return Spacing(
                place=row.place.decode(),
                pattern=row.pattern,
                steps=((steps.along.x, steps.along.y), (steps.up.x, steps.up.y)),
                angle=steps.angle,
                spacing=(fit.spacing.x, fit.spacing.y),
                lean=(fit.lean.x, fit.lean.y),
                change=fit.change,
                cuts=frozenset(name for name, side in sides.items() if fit.cuts & side),
                edits={place: (found.value, found.change) for place, found in moved},
            )

        def told(_: None, /) -> Closing:
            patterns = tuple(laid[: count.value])
            chosen = tuple(row.steps for row in patterns if places is None or row.place.decode() in places)
            rows = (structure("shading_pattern_steps") * len(chosen))(*chosen)
            near = (native.read(name, rows, len(rows), ends) for name in ("material_spacings_across_read", "material_spacings_down_read"))
            widths, heights = ((found.shorter or None, found.longer or None) for found in near)
            return Closing(patterns=tuple(map(pattern, patterns)), widths=widths, heights=heights)

        return native.call("material_program_spacings_read", self.name, self.native, ctypes.byref(laid), ctypes.byref(count)).map(told)

    def identities(
        self, point: tuple[float, float, float], domain: Tile, /, *, origin: tuple[float, float, float] = (0.0, 0.0, 0.0), turn: tuple[float, float, float, float] = (0.0, 0.0, 0.0, 1.0)
    ) -> Outcome[dict[str, int]]:
        """Finds the stage and every other identity at a material point in meters. The plane prepares relief and wear at the pitch and placement of the surface.

        Returns:
            Whole keys, split lanes joined by the sampler, or a fault where the surface cannot be formed.
        """
        native, (rows, columns) = self.library.native, domain.shape
        texel, edges = self._spacing(domain)
        area = {"width": columns, "height": rows, "placement": {"origin": origin, "texel": texel, "turn": turn}, **edges}
        channels = {channel.name: channel.property for channel in self.library.listing.properties if channel.transform is Transform.IDENTITY}
        opened = self._supplies(domain.given).bind(
            lambda supplies: native.create("material_sampler_create", self.name, self.native, instance=None, domain=area, environment={"supplies": supplies}, memory=0, pace={})
        )
        places = self.library.uploaded(numpy.array([[(*point, 1.0)]], numpy.float32))
        steps = self.library.uploaded(numpy.array([[(texel, 0.0, 0.0, texel)]], numpy.float32))
        outputs = self.library.device.bind(lambda device: keyed((name, device.create((1, 1, 1), numpy.uint32)) for name in channels))

        def sampled(sampler: Handle, positions: Texture, spread: Texture, into: Mapping[str, Texture], /) -> Outcome[dict[str, int]]:
            planes = tuple({"texture": texture, "lanes": ({"property": channels[name]},), "lane_count": 1} for name, texture in into.items())
            read = native.call(
                "material_sampler_write",
                self.name,
                sampler,
                points={"places": positions, "steps": spread},
                planes=planes,
                plane_count=len(planes),
                rows=None,
                row_mask=0,
                parts=0,
                cancelled=None,
                share=None,
                measure=None,
                mean=None,
            )
            return read.map(lambda _: {name: int(texture.read().item()) for name, texture in into.items()})

        return combined(opened, places, steps, outputs).bind(sampled)

    def sample(self, points: Plane, channel: str, /, *, footprint: float) -> Outcome[Plane]:
        """Evaluates one property at `(count, 3)` points in meters, each covering `footprint` meters.

        Returns:
            `(count, lanes)` values, or a fault naming what was refused.
        """
        places = numpy.ascontiguousarray(points, numpy.float32)
        if places.ndim != 2 or places.shape[1] != 3:
            return Error(Fault.of(Reason.OUTSIDE, "points", places.shape, member="rows of x, y and z in meters"))

        def sampled(held: Channel, /) -> Outcome[Plane]:
            values = numpy.empty((len(places), 4), numpy.float32)
            stated = {"points": places, "count": len(places), "footprint": footprint, "property": held.property, "values": values}
            return self.library.native.call("material_program_sample", self.name, self.native, **stated).map(lambda _: values[:, : held.lanes])

        return self.library.listing.channel(channel).bind(sampled)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _taken(idle: LifoQueue[_Bake], /) -> Result[_Bake, Empty]:
    return catch(idle.get_nowait, exception=Empty)()


def _covered(positions: Plane, /) -> NDArray[numpy.bool_]:
    return positions[..., 3] > 0.0 if positions.shape[-1] > 3 else numpy.ones(positions.shape[:2], numpy.bool_)


def stepped(form: Callable[[Window], Generator[float, None, Outcome[Mapping[str, Plane]]]], window: Window, reduction: int, /, *, rows: int) -> Generator[float, None, Outcome[Mapping[str, Plane]]]:
    """Forms a window in bands of at most `rows` output rows, a plane allocated once its property varies and filled in place.

    Returns:
        Plane of each property, or the fault of the first band refused.

    Yields:
        Share of the window done.
    """
    height, width = window.height // reduction, window.width // reduction

    def laid(held: dict[str, Plane], band: Window, /) -> Generator[float, None, Outcome[dict[str, Plane]]]:
        def filled(formed: Mapping[str, Plane], /) -> dict[str, Plane]:
            for name, plane in formed.items():
                whole = held[name] if name in held else plane[:1, :1].copy()
                if whole.shape[:2] == (1, 1) and (plane != whole).any():
                    expanded = plane if band.height == height else numpy.empty((height, width, plane.shape[-1]), numpy.float32)
                    expanded[: band.top] = whole
                    whole = expanded
                if whole.shape[:2] != (1, 1) and whole is not plane:
                    whole[band.top : band.top + band.height] = plane
                held[name] = whole
            return held

        return (yield from form(Window(window.left, window.top + band.top * reduction, window.width, band.height * reduction))).map(filled)

    return (yield from in_bands((height, width), Ok(dict[str, Plane]()), laid, texels=max(1, rows) * width))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Atlas", "Closing", "Program", "Raster", "RasterOptions", "Supply", "Tile"]
